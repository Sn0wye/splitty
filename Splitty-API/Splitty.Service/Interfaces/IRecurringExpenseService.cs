namespace Splitty.Service.Interfaces;

/// <summary>
/// Adds the expenses recurring expenses have come due for, and ends recurring expenses
/// whose people leave. See docs/adr/0006-recurring-expenses-add-rows-on-group-read.md.
/// </summary>
public interface IRecurringExpenseService
{
    /// <summary>
    /// Adds every expense the group's recurring expenses came due for since they last added
    /// one, saves once, and requests a recomputation if anything was added. Returns whether
    /// anything was. Runs only on the routes ADR 0006 lists: two triggers on one screen
    /// would race to add the same expense. One that loses such a race, or crosses an edit or a
    /// delete, reads again and adds only what is still due. Never call it inside a transaction
    /// that has saved one of the group's recurring expenses: it saves the others too, and a
    /// catch-up elsewhere doing the same would deadlock with it.
    /// </summary>
    Task<bool> CatchUpAsync(int groupId);

    /// <summary>
    /// Deletes every recurring expense in the group that <paramref name="userId"/> pays for
    /// or shares in, so nothing is billed to someone outside the group. What they already
    /// added stays, as plain expenses.
    /// </summary>
    Task EndForMemberAsync(int groupId, int userId);
}
