using System.Diagnostics;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Splitty.Background;
using Splitty.Infrastructure;

namespace Splitty.API.Tests;

/// <summary>
/// Turns the worker's per-message completion signal into assertions that await a drain
/// instead of racing it.
/// </summary>
public static class WorkerHarness
{
    private static readonly TimeSpan DrainTimeout = TimeSpan.FromSeconds(15);

    // Only a failure ever waits this long, so it is set for a starved CI runner.
    private static readonly TimeSpan SettleTimeout = TimeSpan.FromSeconds(30);

    /// <summary>
    /// Waits until the worker has replayed everything <paramref name="groupId"/> is owed. A
    /// write marks its group pending before it answers, so this needs no count of messages
    /// and another group's replay cannot end the wait early, as the shared signal can.
    /// </summary>
    public static Task WaitForSettledAsync(this WebApplicationFactory<Program> factory, int groupId) =>
        WaitUntilAsync(
            () => factory.UseDbAsync(db => db.Group.AnyAsync(g => g.Id == groupId && !g.BalancesPending)),
            $"group {groupId} to have current balances");

    public static async Task WaitUntilAsync(Func<Task<bool>> condition, string what)
    {
        var waited = Stopwatch.StartNew();
        while (!await condition())
        {
            Assert.True(waited.Elapsed < SettleTimeout, $"Timed out waiting for {what}.");
            await Task.Delay(TimeSpan.FromMilliseconds(5));
        }
    }

    /// <summary>
    /// Consumes completions left over from earlier tests sharing this host, so a later
    /// wait counts only the messages the calling test enqueued.
    /// </summary>
    public static async Task DrainProcessedAsync(this WebApplicationFactory<Program> factory)
    {
        var signal = factory.Services.GetRequiredService<TransactionProcessedSignal>();
        while (await signal.WaitAsync(TimeSpan.Zero))
        {
        }
    }

    public static async Task WaitForProcessedAsync(this WebApplicationFactory<Program> factory, int count = 1)
    {
        var signal = factory.Services.GetRequiredService<TransactionProcessedSignal>();

        for (var i = 0; i < count; i++)
        {
            Assert.True(
                await signal.WaitAsync(DrainTimeout),
                $"Timed out waiting for message {i + 1} of {count} to be processed.");
        }
    }

    public static async Task<T> UseDbAsync<T>(
        this WebApplicationFactory<Program> factory,
        Func<ApplicationDbContext, Task<T>> query)
    {
        using var scope = factory.Services.CreateScope();
        return await query(scope.ServiceProvider.GetRequiredService<ApplicationDbContext>());
    }
}
