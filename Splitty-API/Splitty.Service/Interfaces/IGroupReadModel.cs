using Splitty.Domain.Entities;
using Splitty.DTO.Internal;
using Splitty.DTO.Response;

namespace Splitty.Service.Interfaces;

public interface IGroupReadModel
{
    Task<List<GroupDTO>> GetGroupsByUserId(int userId);
    Task<GroupDTO?> GetGroupAsync(int groupId, int userId);
    Task<List<ExpenseResponse>> GetExpensesAsync(int groupId, int userId);
    Task<ExpenseResponse> GetExpenseAsync(int groupId, int expenseId, int userId);

    /// The group's active recurring expenses, soonest due first. Never catches up.
    Task<List<RecurringExpenseResponse>> GetRecurringExpensesAsync(int groupId, int userId);
    Task<bool> GroupExistsAsync(int groupId);
    Task<bool> IsMemberAsync(int groupId, int userId);
    Task<decimal> GetMemberNetAsync(int groupId, int userId);

    /// The group's currency. The group must exist.
    Task<Currency> GetCurrencyAsync(int groupId);

    /// The id and type of the row created in the group under a client id, or null.
    Task<(int Id, ExpenseType Type)?> FindByClientIdAsync(int groupId, Guid clientId);

    /// Whether the row created in the group under a client id was deleted.
    Task<bool> IsDeletedClientIdAsync(int groupId, Guid clientId);

    /// The id of the group a member created under a client id, or null.
    Task<int?> FindGroupByClientIdAsync(int creatorId, Guid clientId);
}
