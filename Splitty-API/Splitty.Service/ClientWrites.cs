using Splitty.Domain.Entities;
using Splitty.DTO.Response;
using Splitty.Repository;
using Splitty.Repository.Interfaces;
using Splitty.Service.Interfaces;

namespace Splitty.Service;

/// <summary>
/// The checks a client that writes offline relies on: a resent create finds the row its
/// first send made, and a write made against a currency the group no longer has is refused
/// rather than relabelled. See docs/adr/0008-offline-writes.md.
/// </summary>
internal static class ClientWrites
{
    /// <summary>
    /// The id of the row the group already stores under <paramref name="clientId"/>, or null.
    /// A client id that names a row of the other type is a client bug, so it is refused. One
    /// whose row was deleted is refused too: a delete wins, so it is never made again.
    /// </summary>
    public static async Task<int?> ExistingAsync(
        IGroupReadModel readModel,
        int groupId,
        Guid? clientId,
        ExpenseType type)
    {
        if (clientId is not { } id) return null;

        if (await readModel.FindByClientIdAsync(groupId, id) is not { } row)
        {
            // Asked second, so a delete that lands between the two is seen.
            return await readModel.IsDeletedClientIdAsync(groupId, id) ? throw RefusalException.Deleted() : null;
        }

        if (row.Type != type)
        {
            throw new ArgumentException(type == ExpenseType.Payment
                ? "This clientId already names an expense, not a settlement."
                : "This clientId already names a settlement, not an expense.");
        }

        return row.Id;
    }

    /// <summary>
    /// Saves <paramref name="expense"/>, unless the group stores or has deleted a row under its
    /// client id. Returns whether it did; when not, <see cref="ExistingAsync"/> has the answer.
    /// </summary>
    public static async Task<bool> CreateOnceAsync(
        IGroupLedger groupLedger,
        IExpenseRepository expenseRepository,
        Expense expense)
    {
        var created = false;

        try
        {
            await groupLedger.WriteAsync(
                expense.GroupId, async () => created = await expenseRepository.CreateOnceAsync(expense));
        }
        catch (ConcurrentEditException)
        {
            // The first send's row was made and deleted meanwhile. This one was rolled back.
        }

        return created;
    }

    /// The row a create answers with, unless it was deleted just before this read.
    public static async Task<ExpenseResponse> AnswerAsync(IGroupReadModel readModel, int groupId, int id, int userId)
    {
        try
        {
            return await readModel.GetExpenseAsync(groupId, id, userId);
        }
        catch (KeyNotFoundException)
        {
            throw RefusalException.Deleted();
        }
    }

    public static async Task EnsureCurrencyAsync(IGroupReadModel readModel, int groupId, Currency? expected)
    {
        if (expected is not { } currency) return;

        var current = await readModel.GetCurrencyAsync(groupId);

        if (current != currency) throw RefusalException.CurrencyChanged(current);
    }
}
