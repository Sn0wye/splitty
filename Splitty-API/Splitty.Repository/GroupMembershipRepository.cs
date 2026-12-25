using Microsoft.EntityFrameworkCore;
using Splitty.Domain.Entities;
using Splitty.Infrastructure;
using Splitty.Repository.Interfaces;

namespace Splitty.Repository;

public class GroupMembershipRepository(ApplicationDbContext context): IGroupMembershipRepository
{
    public async Task<GroupMembership?> GetGroupMembershipByUserIdAndGroupId(int userId, int groupId)
    {
        return await context.GroupMembership
            .FirstOrDefaultAsync(gm => gm.UserId == userId && gm.GroupId == groupId);
    }

    // Deleted in the database: when another removal of the member got there first there is
    // nothing to delete, which is an answer and not a failed save.
    public async Task<bool> DeleteAsync(GroupMembership groupMembership) =>
        await context.GroupMembership
            .Where(gm => gm.Id == groupMembership.Id)
            .ExecuteDeleteAsync() > 0;

    /// Live members only: a tombstone's row carries a balance, not a member, so a group
    /// left with nothing else counts as empty.
    public async Task<int> CountByGroupIdAsync(int groupId)
    {
        return await context.GroupMembership.CountAsync(gm => gm.GroupId == groupId && gm.User.DeletedAt == null);
    }

    /// <summary>
    /// Whether the two are in at least one group together. The membership boundary the
    /// peer profile route is gated on.
    /// </summary>
    public async Task<bool> SharesGroupAsync(int userId, int peerId)
    {
        var groupIds = context.GroupMembership
            .Where(gm => gm.UserId == userId)
            .Select(gm => gm.GroupId);

        return await context.GroupMembership
            .AnyAsync(gm => gm.UserId == peerId && groupIds.Contains(gm.GroupId));
    }

    public async Task<List<GroupMembership>> GetGroupMembershipsAsync(int groupId)
    {
        return await context.GroupMembership
            .Where(gm => gm.GroupId == groupId)
            .ToListAsync();
    }

    public Task<List<int>> GetGroupIdsByUserIdAsync(int userId) =>
        context.GroupMembership
            .Where(gm => gm.UserId == userId)
            .Select(gm => gm.GroupId)
            .ToListAsync();
}
