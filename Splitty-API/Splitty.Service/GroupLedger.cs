using System.Collections.Concurrent;
using System.Threading.Channels;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using Splitty.Repository;
using Splitty.Repository.Interfaces;
using Splitty.Service.Interfaces;

namespace Splitty.Service;

/// <summary>
/// Owns deriving balances from money rows, and the pending-generation protocol that says
/// when the derived rows are current. The whole protocol:
///
/// <list type="number">
/// <item>A money write marks the group pending and bumps its generation in the transaction that
/// saves its rows, then queues a message carrying the new generation. Committing first matters:
/// queueing first would let the worker skip a generation it cannot see yet, or clear a flag not
/// set yet, leaving the group pending with no message.</item>
/// <item>The worker hands each message to <see cref="ProcessAsync"/>. A message whose
/// generation is behind the group's was superseded by a newer write whose own message is
/// already queued, so it is skipped — a burst of writes costs the replay already running plus
/// one.</item>
/// <item>Otherwise the replay reads the rows (every write up to that generation has saved),
/// then writes balances, simplified debts and the clear in one transaction. The clear matches
/// only the message's generation, so a write landing mid-replay keeps the group pending for
/// its own message.</item>
/// <item>A message that fails is queued again after a delay that doubles from one second up to
/// five minutes, until it succeeds or a newer write supersedes it. The worker serves other
/// groups meanwhile.</item>
/// <item>The queue and the retries end with their host. Groups pending when a host starts are
/// re-requested then, and every running host queues a group that stays pending without one of
/// its own messages, which another host left behind.</item>
/// </list>
///
/// The replay is internal to this assembly and reached only through here, which is what keeps
/// it single-caller (invariant 4) without a unique index on the balance triple. Each API host
/// has its own queue and worker, so the replay also locks the group in the database.
/// </summary>
internal sealed class GroupLedger(
    ILedgerRepository ledgerRepository,
    LedgerQueue queue,
    IGroupReplay replay
) : IGroupLedger
{
    public async Task WriteAsync(int groupId, Func<Task> write, CancellationToken cancellationToken = default) =>
        Queue(groupId, await ledgerRepository.WriteAndMarkPendingAsync(groupId, write, cancellationToken));

    public async Task RequestRecomputationAsync(int groupId, CancellationToken cancellationToken = default) =>
        Queue(groupId, await ledgerRepository.MarkPendingAsync(groupId, cancellationToken));

    private void Queue(int groupId, int? generation)
    {
        // A deleted group has nothing left to derive.
        if (generation is null) return;

        queue.Add(new LedgerRequest(groupId, generation.Value));
    }

    public async Task<LedgerRead<T>> ReadAsync<T>(
        int groupId,
        Func<Task<T>> read,
        CancellationToken cancellationToken = default)
    {
        var pending = await ledgerRepository.IsPendingAsync(groupId, cancellationToken);
        return new LedgerRead<T>(await read(), pending);
    }

    public async Task<decimal> SettlementCapAsync(
        int groupId,
        int payerId,
        int payeeId,
        decimal excluding = 0m,
        CancellationToken cancellationToken = default)
    {
        // Read from the money rows with the replay's own query and math, not from the stored
        // balances, so a group that is still pending has a real cap instead of zero. Nothing
        // is written, so the replay keeps its single caller (invariant 4).
        // See docs/adr/0009-the-settlement-cap-reads-the-rows.md.
        var positions = await ledgerRepository.GetPositionsAsync(groupId, cancellationToken);
        var nets = LedgerCore.Nets(LedgerCore.Balances(positions));

        return LedgerCore.Cap(nets, payerId, payeeId, excluding);
    }

    public async Task ProcessAsync(LedgerRequest request, CancellationToken cancellationToken = default)
    {
        try
        {
            var current = await ledgerRepository.GetPendingGenerationAsync(request.GroupId, cancellationToken);

            // Superseded, or the group is gone.
            if (current != request.Generation) return;

            await replay.ReplayAsync(request.GroupId, request.Generation, cancellationToken);
        }
        catch when (!cancellationToken.IsCancellationRequested)
        {
            RetryLater(new LedgerRequest(request.GroupId, request.Generation, request.Failures + 1));
            throw;
        }
    }

    // The same generation, not a new request: a write that lands meanwhile supersedes the
    // retry like any other message, so a group never has more than one that will replay.
    private void RetryLater(LedgerRequest request) =>
        _ = Task.Delay(RetryDelay(request.Failures))
            .ContinueWith(_ => queue.Add(request), TaskScheduler.Default);

    internal static TimeSpan RetryDelay(int failures) =>
        TimeSpan.FromSeconds(Math.Min(Math.Pow(2, failures - 1), 300));

    /// <summary>Re-requests every group left pending, by a stop mid-replay or a migration backfill.</summary>
    public async Task RequeuePendingAsync(CancellationToken cancellationToken)
    {
        foreach (var groupId in (await ledgerRepository.GetPendingGenerationsAsync(cancellationToken)).Keys)
            await RequestRecomputationAsync(groupId, cancellationToken);
    }

    /// <summary>
    /// Queues every group still at the pending generation it had in <paramref name="before"/>,
    /// the last answer of this method, unless this host has queued that one already and is
    /// working on it or waiting to retry it. Marks nothing: if the host that has the message is
    /// only slow, its message stays good, and the replay's lock keeps the two apart. Returns
    /// the groups pending now.
    /// </summary>
    public async Task<Dictionary<int, int>> RequeueLeftBehindAsync(
        Dictionary<int, int> before,
        CancellationToken cancellationToken)
    {
        var pending = await ledgerRepository.GetPendingGenerationsAsync(cancellationToken);

        foreach (var (groupId, generation) in pending)
        {
            if (before.TryGetValue(groupId, out var last) && last == generation && !queue.HasHad(groupId, generation))
                queue.Add(new LedgerRequest(groupId, generation));
        }

        return pending;
    }
}

/// <summary>
/// Requests queued for the worker. Only this assembly can add one; the worker gets only the
/// reader.
/// </summary>
internal sealed class LedgerQueue
{
    private readonly Channel<LedgerRequest> _channel = Channel.CreateUnbounded<LedgerRequest>(
        new UnboundedChannelOptions
        {
            SingleReader = true,
            AllowSynchronousContinuations = false
        });

    // The newest generation queued for each group. A message is only done with once it succeeds
    // or is superseded, so this host still answers for the one here while the group is at it.
    private readonly ConcurrentDictionary<int, int> _newest = new();

    public ChannelReader<LedgerRequest> Reader => _channel.Reader;

    public void Add(LedgerRequest request)
    {
        _newest.AddOrUpdate(request.GroupId, request.Generation, (_, newest) => Math.Max(newest, request.Generation));
        // Unbounded and never completed, so this always succeeds.
        _channel.Writer.TryWrite(request);
    }

    public bool HasHad(int groupId, int generation) =>
        _newest.TryGetValue(groupId, out var newest) && newest >= generation;
}

/// <summary>
/// Requests the groups nobody else will. On start, every pending one: this runs after
/// migrations, which are applied before the host starts, so backfilled flags are picked up
/// too. Then, while the host runs, the ones another host left behind when it stopped.
/// </summary>
internal sealed class GroupLedgerRecovery(
    IServiceScopeFactory serviceScopeFactory,
    TimeProvider timeProvider,
    ILogger<GroupLedgerRecovery> logger
) : BackgroundService
{
    /// A group left behind is replayed at the second look that finds it, so within a minute.
    private static readonly TimeSpan Interval = TimeSpan.FromSeconds(30);

    public override async Task StartAsync(CancellationToken cancellationToken)
    {
        using (var scope = serviceScopeFactory.CreateScope())
            await scope.ServiceProvider.GetRequiredService<GroupLedger>().RequeuePendingAsync(cancellationToken);

        await base.StartAsync(cancellationToken);
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(Interval, timeProvider);
        Dictionary<int, int> pending = [];

        while (await timer.WaitForNextTickAsync(stoppingToken))
        {
            try
            {
                using var scope = serviceScopeFactory.CreateScope();
                pending = await scope.ServiceProvider.GetRequiredService<GroupLedger>()
                    .RequeueLeftBehindAsync(pending, stoppingToken);
            }
            // An exception that leaves here would stop the host.
            catch (Exception ex) when (!stoppingToken.IsCancellationRequested)
            {
                logger.LogError(ex, "Failed to look for groups left pending");
            }
        }
    }
}

public static class GroupLedgerServiceCollectionExtensions
{
    /// <summary>
    /// Registers the ledger, its repository, its queue and its recovery. They are
    /// internal, so <c>Program.cs</c> cannot name them. The worker that drains the
    /// queue reads <see cref="ChannelReader{T}"/> of <see cref="LedgerRequest"/>.
    /// </summary>
    public static IServiceCollection AddGroupLedger(this IServiceCollection services)
    {
        services.AddScoped<ILedgerRepository, LedgerRepository>();
        services.AddSingleton<LedgerQueue>();
        services.AddSingleton(provider => provider.GetRequiredService<LedgerQueue>().Reader);
        services.AddScoped<IGroupReplay, GroupReplay>();
        services.AddScoped<GroupLedger>();
        services.AddScoped<IGroupLedger>(provider => provider.GetRequiredService<GroupLedger>());
        services.AddHostedService<GroupLedgerRecovery>();
        return services;
    }
}
