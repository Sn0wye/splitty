using Splitty.Domain.Entities;
using Splitty.DTO.Internal;
using Splitty.Repository.Interfaces;
using Splitty.Service.Interfaces;

namespace Splitty.Service;

public class GroupService(
    IGroupRepository groupRepository,
    IGroupMembershipRepository groupMembershipRepository,
    IGroupReadModel readModel,
    IRecurringExpenseService recurringExpenseService,
    IGroupLedger groupLedger
) : IGroupService
{
    public async Task<GroupDTO> CreateAsync(
        int userId, string name, string? description, Currency currency, Guid? clientId)
    {
        if (clientId is { } id && await readModel.FindGroupByClientIdAsync(userId, id) is { } existing)
        {
            return await ReadAsync(existing);
        }

        EnsureListed(currency);
        EnsureTextFits(name, description);

        var group = new Group
        {
            Name = name,
            Description = description,
            Currency = currency,
            CreatedBy = userId,
            ClientId = clientId,
            // Saved with the group in one insert, so a resend never finds one without the other.
            Members = [new GroupMembership { UserId = userId }]
        };

        if (await groupRepository.CreateOnceAsync(group)) return await ReadAsync(group.Id);

        // A resend of the same create got there first; its group is the answer.
        return await ReadAsync((await readModel.FindGroupByClientIdAsync(userId, clientId!.Value))!.Value);

        async Task<GroupDTO> ReadAsync(int groupId) =>
            await readModel.GetGroupAsync(groupId, userId)
                ?? throw new KeyNotFoundException("Group not found");
    }

    public async Task<GroupDTO?> OpenAsync(int groupId, int userId)
    {
        if (!await IsMemberAsync(groupId, userId)) return null;

        await recurringExpenseService.CatchUpAsync(groupId);

        return await readModel.GetGroupAsync(groupId, userId);
    }

    public async Task<GroupDTO> UpdateAsync(int groupId, int userId, string? name, string? description, Currency? currency)
    {
        if (currency is { } listed) EnsureListed(listed);

        // An empty name keeps the stored one; one of only spaces is refused, as on create.
        if (!string.IsNullOrEmpty(name) && string.IsNullOrWhiteSpace(name))
        {
            throw new ArgumentException("Group name is required.");
        }

        EnsureTextFits(name, description);

        if (!await IsMemberAsync(groupId, userId))
        {
            if (!await readModel.GroupExistsAsync(groupId))
            {
                throw new KeyNotFoundException("Group not found");
            }

            throw new UnauthorizedAccessException("User is not a member of the group");
        }

        await groupRepository.RenameAsync(
            groupId,
            string.IsNullOrEmpty(name) ? null : name,
            description,
            currency);

        return await readModel.GetGroupAsync(groupId, userId)
            ?? throw new KeyNotFoundException("Group not found");
    }

    public async Task<MembershipRemovalStatus> LeaveAsync(int groupId, int userId)
    {
        return await RemoveMemberAsync(groupId, userId, userId);
    }

    public async Task<MembershipRemovalStatus> RemoveMemberAsync(int groupId, int actorId, int targetUserId)
    {
        if (!await readModel.GroupExistsAsync(groupId)) return MembershipRemovalStatus.GroupNotFound;

        if (!await IsMemberAsync(groupId, actorId)) return MembershipRemovalStatus.NotAMember;

        var membership = await groupMembershipRepository.GetGroupMembershipByUserIdAndGroupId(targetUserId, groupId);

        if (membership is null) return AlreadyOut();

        // A repeat that came due counts before anyone leaves, and makes the group pending,
        // which the check below then refuses until the replay has seen it.
        await recurringExpenseService.CatchUpAsync(groupId);

        var net = await groupLedger.ReadAsync(groupId, () => readModel.GetMemberNetAsync(groupId, targetUserId));

        if (net.Pending) return MembershipRemovalStatus.BalancesPending;

        // Flat permissions: any member may remove any settled member, including themselves.
        if (net.Value != 0) return MembershipRemovalStatus.OutstandingBalance;

        // Catch-up copies splits without checking membership, so nothing may keep billing
        // someone who is no longer in the group.
        await recurringExpenseService.EndForMemberAsync(groupId, targetUserId);
        if (!await groupMembershipRepository.DeleteAsync(membership)) return AlreadyOut();

        if (await groupMembershipRepository.CountByGroupIdAsync(groupId) == 0)
        {
            await groupRepository.DeleteAsync(groupId);
        }

        return MembershipRemovalStatus.Success;

        // Another request took them out since the first check. The answer is the one this would
        // get if it were sent now.
        MembershipRemovalStatus AlreadyOut() => actorId == targetUserId
            ? MembershipRemovalStatus.NotAMember
            : MembershipRemovalStatus.TargetNotAMember;
    }

    public Task<bool> IsMemberAsync(int groupId, int userId) =>
        readModel.IsMemberAsync(groupId, userId);

    private static void EnsureTextFits(string? name, string? description)
    {
        TextLength.Ensure(name, TextLimits.GroupName, "Group name");
        TextLength.Ensure(description, TextLimits.GroupDescription, "Group description");
    }

    /// The enum converter also binds bare integers, so a number outside the list reaches here.
    private static void EnsureListed(Currency currency)
    {
        if (!Enum.IsDefined(currency))
        {
            throw new ArgumentException("Unsupported currency.");
        }
    }
}
