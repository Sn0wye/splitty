namespace Splitty.Service.Interfaces;

/// <summary>
/// The only way to ask for a group's balances to be derived from its money rows, and the
/// only reader of whether that derivation is outstanding. See <see cref="GroupLedger"/> for
/// the pending-generation protocol behind it.
/// </summary>
public interface IGroupLedger
{
    /// <summary>
    /// Runs <paramref name="write"/>, a save of the group's money rows, and requests the
    /// recomputation it needs. Every money write goes through here. The rows and the pending
    /// flag commit together, so no host can die leaving old balances shown as current; the
    /// message is queued after the commit, because the worker would skip one whose generation it
    /// cannot see yet. A <paramref name="write"/> that throws saves and requests nothing; one that
    /// returns without saving costs a replay that changes nothing.
    /// </summary>
    Task WriteAsync(int groupId, Func<Task> write, CancellationToken cancellationToken = default);

    /// <summary>
    /// Marks the group pending and queues its recomputation, in that order, for a caller that
    /// changed no money rows.
    /// </summary>
    Task RequestRecomputationAsync(int groupId, CancellationToken cancellationToken = default);

    /// <summary>
    /// Reads the pending flag, then runs <paramref name="read"/> over the derived rows. The
    /// flag goes first so a replay landing between the two reports fresh figures as pending,
    /// never stale figures as settled.
    /// </summary>
    Task<LedgerRead<T>> ReadAsync<T>(
        int groupId,
        Func<Task<T>> read,
        CancellationToken cancellationToken = default);

    /// <summary>
    /// The most <paramref name="payerId"/> may settle with <paramref name="payeeId"/> right
    /// now (invariant 5): the smaller of the payer's net debt and the payee's net credit, read
    /// from the group's money rows rather than its stored balances, so it is current even
    /// while the group is pending. An edited payment's own contribution is passed as
    /// <paramref name="excluding"/>.
    /// </summary>
    Task<decimal> SettlementCapAsync(
        int groupId,
        int payerId,
        int payeeId,
        decimal excluding = 0m,
        CancellationToken cancellationToken = default);

    /// <summary>
    /// Handles one queued request. Called only by the background worker, once per message it
    /// reads; a request superseded by a newer write returns without replaying. One that fails
    /// is queued again after a delay, and the failure is thrown for the worker to log.
    /// </summary>
    Task ProcessAsync(LedgerRequest request, CancellationToken cancellationToken = default);
}

/// <summary>
/// A queued recomputation: the group and the pending generation its request produced. Only
/// the ledger creates one, so the worker can hand the ledger nothing it did not queue.
/// </summary>
public sealed class LedgerRequest
{
    internal LedgerRequest(int groupId, int generation, int failures = 0)
    {
        GroupId = groupId;
        Generation = generation;
        Failures = failures;
    }

    public int GroupId { get; }
    public int Generation { get; }

    /// How many times this request has failed so far.
    internal int Failures { get; }
}

/// <param name="Value">What the read returned.</param>
/// <param name="Pending">Whether a recomputation was outstanding before the read began.</param>
public sealed record LedgerRead<T>(T Value, bool Pending);
