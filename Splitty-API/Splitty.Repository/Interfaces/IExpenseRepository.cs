using Splitty.Domain.Entities;

namespace Splitty.Repository.Interfaces;

public interface IExpenseRepository
{
    Task<Expense> CreateAsync(Expense expense);

    /// <summary>
    /// Saves <paramref name="expense"/>, or returns false and saves nothing when the group
    /// already stores a row under its client id: a resent create lost a race to its first send.
    /// Throws <see cref="ConcurrentEditException"/> when that row was deleted. The expense is
    /// saved by then, so call it inside a transaction.
    /// </summary>
    Task<bool> CreateOnceAsync(Expense expense);
    Task<List<Expense>> CreateExpenses(List<Expense> expenses);
    Task<Expense?> GetForUpdateAsync(int id);

    /// Every expense <paramref name="recurringExpenseId"/> added, tracked, with their splits.
    Task<List<Expense>> GetAddedAsync(int recurringExpenseId);

    /// Throws <see cref="ConcurrentEditException"/> when the row's version moved since it was read.
    Task<Expense> UpdateAsync(Expense expense);

    /// Deletes the row even when an edit landed after it was read: a delete wins. Records its
    /// client id in a statement of its own, so call it inside a transaction.
    Task DeleteAsync(Expense expense);

    /// <summary>
    /// The expenses <paramref name="recurringExpenseId"/> added that are dated after
    /// <paramref name="after"/>, and any of <paramref name="orIds"/> whatever their date,
    /// tracked, with their splits.
    /// </summary>
    Task<List<Expense>> GetAddedAfterAsync(int recurringExpenseId, DateTime after, List<int>? orIds = null);

    /// <summary>
    /// Deletes <paramref name="removed"/>, recording their client ids, and
    /// <paramref name="stopped"/>, and saves every other tracked change. Several statements, so
    /// call it inside a transaction. Throws <see cref="ConcurrentEditException"/> when an expense
    /// changed since it was read, or when the recurring expense, edited or
    /// <paramref name="stopped"/>, has added one since: the caller may not have read that
    /// expense. One added between reading the expenses and reading the recurring expense goes
    /// unnoticed, so read the recurring expense first.
    /// </summary>
    Task SaveFollowingAsync(IReadOnlyCollection<Expense> removed, RecurringExpense? stopped);
}
