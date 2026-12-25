using System.Threading.Channels;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Splitty.Repository;
using Splitty.Repository.Interfaces;
using Splitty.Service.Interfaces;

namespace Splitty.Service;

/// <summary>
/// Owns deriving balances from money rows, and the pending-generation protocol that says
/// when the derived rows are current. The whole protocol:
///
/// <list type="number">
/// <item>A request marks the group pending and bumps its generation in one statement, then
/// queues a message carrying the new generation. Marking first matters: queueing first would
/// let the worker clear a flag this request has not set yet, leaving the group pending
/// forever.</item>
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
/// <item>Groups still pending when the API stopped are re-requested on start.</item>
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
    public async Task RequestRecomputationAsync(int groupId, CancellationToken cancellationToken = default)
    {
        var generation = await ledgerRepository.MarkPendingAsync(groupId, cancellationToken);

        // A deleted group has nothing left to derive.
        if (generation is null) return;

        await queue.Writer.WriteAsync(new LedgerRequest(groupId, generation.Value), cancellationToken);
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
            .ContinueWith(_ => queue.Writer.TryWrite(request), TaskScheduler.Default);

    internal static TimeSpan RetryDelay(int failures) =>
        TimeSpan.FromSeconds(Math.Min(Math.Pow(2, failures - 1), 300));

    /// <summary>Re-requests every group left pending, by a stop mid-replay or a migration backfill.</summary>
    public async Task RequeuePendingAsync(CancellationToken cancellationToken)
    {
        foreach (var groupId in await ledgerRepository.GetPendingGroupIdsAsync(cancellationToken))
            await RequestRecomputationAsync(groupId, cancellationToken);
    }
}

/// <summary>
/// Requests queued for the worker. The writer stays in this assembly; the worker gets only
/// the reader.
/// </summary>
internal sealed class LedgerQueue
{
    private readonly Channel<LedgerRequest> _channel = Channel.CreateUnbounded<LedgerRequest>(
        new UnboundedChannelOptions
        {
            SingleReader = true,
            AllowSynchronousContinuations = false
        });

    public ChannelReader<LedgerRequest> Reader => _channel.Reader;
    public ChannelWriter<LedgerRequest> Writer => _channel.Writer;
}

/// <summary>
/// The ledger's hosted start. It runs after migrations, which are applied before the host
/// starts, so backfilled pending flags are picked up too.
/// </summary>
internal sealed class GroupLedgerRecovery(IServiceScopeFactory serviceScopeFactory) : IHostedService
{
    public async Task StartAsync(CancellationToken cancellationToken)
    {
        using var scope = serviceScopeFactory.CreateScope();
        await scope.ServiceProvider.GetRequiredService<GroupLedger>().RequeuePendingAsync(cancellationToken);
    }

    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;
}

public static class GroupLedgerServiceCollectionExtensions
{
    /// <summary>
    /// Registers the ledger, its repository, its queue and its startup recovery. They are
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
