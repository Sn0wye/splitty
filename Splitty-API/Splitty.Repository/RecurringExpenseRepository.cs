using Microsoft.EntityFrameworkCore;
using Splitty.Domain.Entities;
using Splitty.Infrastructure;
using Splitty.Repository.Interfaces;

namespace Splitty.Repository;

public class RecurringExpenseRepository(ApplicationDbContext context) : IRecurringExpenseRepository
{
    public Task<List<RecurringExpense>> GetByGroupAsync(int groupId) =>
        context.RecurringExpense
            .Include(r => r.Splits)
            .Where(r => r.GroupId == groupId)
            .ToListAsync();

    public Task<RecurringExpense?> GetForUpdateAsync(int id) =>
        context.RecurringExpense
            .Include(r => r.Splits)
            .FirstOrDefaultAsync(r => r.Id == id);

    public async Task SaveCatchUpAsync(List<Expense> added)
    {
        await context.Expense.AddRangeAsync(added);

        try
        {
            await context.SaveChangesAsync();
        }
        catch (Exception ex) when (ex.IsLostRace())
        {
            context.ChangeTracker.Clear();
            throw new ConcurrentEditException(ex);
        }
    }

    public async Task<int> DeleteForMemberAsync(int groupId, int userId)
    {
        try
        {
            return await context.RecurringExpense
                .Where(r => r.GroupId == groupId
                    && (r.PaidBy == userId || r.Splits.Any(s => s.UserId == userId)))
                .ExecuteDeleteAsync();
        }
        catch (Exception ex) when (ex.IsLostRace())
        {
            throw new ConcurrentEditException(ex);
        }
    }
}
