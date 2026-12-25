using Splitty.Domain.Entities;

namespace Splitty.Repository.Interfaces;

public interface IGroupMembershipRepository
{
    Task<GroupMembership?> GetGroupMembershipByUserIdAndGroupId(int userId, int groupId);
    Task<List<GroupMembership>> GetGroupMembershipsAsync(int groupId);
    Task<bool> SharesGroupAsync(int userId, int peerId);
    /// False when the membership was already gone.
    Task<bool> DeleteAsync(GroupMembership groupMembership);
    Task<int> CountByGroupIdAsync(int groupId);

    Task<List<int>> GetGroupIdsByUserIdAsync(int userId);
}