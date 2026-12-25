using Splitty.Domain.Entities;
using Splitty.DTO.Internal;

namespace Splitty.Service.Interfaces;

public enum MembershipRemovalStatus
{
    Success,
    GroupNotFound,
    NotAMember,
    TargetNotAMember,
    OutstandingBalance,
    /// The group's balances are being recomputed, so the zero-balance check cannot be trusted yet.
    BalancesPending
}

public interface IGroupService
{
    /// <summary>
    /// A new group with <paramref name="userId"/> in it, or the one they already made under
    /// <paramref name="clientId"/> as it is now (docs/adr/0008-offline-writes.md).
    /// </summary>
    Task<GroupDTO> CreateAsync(int userId, string name, string? description, Currency currency, Guid? clientId);
    /// <summary>
    /// The group as <paramref name="userId"/> sees it, after adding every expense its
    /// recurring expenses came due for. Null when the group does not exist or the user is
    /// not in it. The only read that catches up (ADR 0006).
    /// </summary>
    Task<GroupDTO?> OpenAsync(int groupId, int userId);
    Task<GroupDTO> UpdateAsync(int groupId, int userId, string? name, string? description, Currency? currency);
    Task<MembershipRemovalStatus> LeaveAsync(int groupId, int userId);
    Task<MembershipRemovalStatus> RemoveMemberAsync(int groupId, int actorId, int targetUserId);
    Task<bool> IsMemberAsync(int groupId, int userId);
}