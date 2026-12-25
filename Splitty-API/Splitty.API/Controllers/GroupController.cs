using System.Security.Claims;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Splitty.Domain.Entities;
using Splitty.DTO.Internal;
using Splitty.DTO.Request;
using Splitty.DTO.Response;
using Splitty.Service;
using Splitty.Service.Interfaces;

namespace Splitty.API.Controllers;

[ApiController]
[Route("group")]
[Authorize]
public class GroupController(
    IGroupService groupService,
    IGroupReadModel readModel,
    IExpenseService expenseService,
    IBalanceService balanceService,
    IInviteService inviteService,
    IGroupStatsService groupStatsService,
    IGroupLedger groupLedger
) : ControllerBase
{
    [HttpPost]
    public async Task<ActionResult<GroupDTO>> CreateGroup([FromBody] CreateGroupRequest request)
    {
        if (!ModelState.IsValid)
        {
            Console.WriteLine(ModelState);
            return BadRequest(ModelState);
        }

        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        var createdGroup = await groupService.CreateAsync(
            int.Parse(userId), request.Name, request.Description, request.Currency ?? Currency.USD, request.ClientId);

        return Ok(createdGroup);
    }

    [HttpGet]
    public async Task<ActionResult<List<GroupDTO>>> GetGroupsByUserId()
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        var groups = await readModel.GetGroupsByUserId(int.Parse(userId));

        return Ok(groups);
    }

    [HttpGet("{groupId}")]
    public async Task<ActionResult<GroupDTO>> GetGroupById(int groupId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        var group = await groupService.OpenAsync(groupId, int.Parse(userId));

        if (group is null) return NotFound(Error(404, "Group not found"));

        return Ok(group);
    }

    [HttpPut("{groupId}")]
    public async Task<ActionResult<GroupDTO>> UpdateGroup(int groupId, [FromBody] UpdateGroupRequest request)
    {
        if (request.Name is null && request.Description is null && request.Currency is null)
        {
            return BadRequest(Error(400, "At least one of the fields must be provided"));
        }

        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        var group = await groupService.UpdateAsync(
            groupId, int.Parse(userId), request.Name, request.Description, request.Currency);

        return Ok(group);
    }

    [HttpPost("{groupId}/invites")]
    public async Task<ActionResult<InviteResponse>> CreateInvite(int groupId, [FromBody] CreateInviteRequest? request)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        var result = await inviteService.CreateAsync(
            groupId,
            int.Parse(userId),
            request?.MaxUses,
            request?.ExpiresAt);

        return result.Status switch
        {
            CreateInviteStatus.Success => Ok(new InviteResponse
            {
                Code = result.Invite!.Code,
                GroupId = result.Invite.GroupId,
                CreatedAt = result.Invite.CreatedAt,
                ExpiresAt = result.Invite.ExpiresAt,
                MaxUses = result.Invite.MaxUses,
                UsedCount = result.Invite.UsedCount
            }),
            CreateInviteStatus.GroupNotFound => NotFound(Error(404, "Group not found")),
            CreateInviteStatus.NotAMember => StatusCode(403, Error(403, "You are not a member of this group")),
            CreateInviteStatus.InvalidExpiry => BadRequest(Error(400, "Expiration must be in the future")),
            CreateInviteStatus.InvalidMaxUses => BadRequest(Error(400, "MaxUses must be greater than zero")),
            CreateInviteStatus.CodeUnavailable => StatusCode(500, Error(500, "Could not allocate an invite code")),
            _ => StatusCode(500)
        };
    }

    [HttpPost("{groupId}/leave")]
    public async Task<ActionResult> LeaveGroup(int groupId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        return MapRemoval(await groupService.LeaveAsync(groupId, int.Parse(userId)), self: true);
    }

    [HttpDelete("{groupId}/members/{memberUserId}")]
    public async Task<ActionResult> RemoveMember(int groupId, int memberUserId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        var result = await groupService.RemoveMemberAsync(groupId, int.Parse(userId), memberUserId);

        return MapRemoval(result, self: memberUserId == int.Parse(userId));
    }

    private ActionResult MapRemoval(MembershipRemovalStatus status, bool self) => status switch
    {
        MembershipRemovalStatus.Success => NoContent(),
        MembershipRemovalStatus.GroupNotFound => NotFound(Error(404, "Group not found")),
        MembershipRemovalStatus.NotAMember => StatusCode(403, Error(403, "You are not a member of this group")),
        MembershipRemovalStatus.TargetNotAMember => NotFound(Error(404, "User is not a member of this group")),
        MembershipRemovalStatus.OutstandingBalance => Conflict(Error(409, self
            ? "Settle your balance before leaving the group"
            : "This member has an outstanding balance", ErrorCode.OutstandingBalance)),
        MembershipRemovalStatus.BalancesPending => Conflict(Error(409,
            "Balances are being recalculated. Try again in a moment.", ErrorCode.BalancesPending)),
        _ => StatusCode(500)
    };

    private static ErrorResponse Error(int statusCode, string message, ErrorCode? code = null) => new()
    {
        StatusCode = statusCode,
        Message = message,
        Code = code
    };

    [HttpGet("{groupId}/expenses")]
    public async Task<ActionResult<List<ExpenseResponse>>> GetExpensesByGroupId(int groupId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        var expenses = await readModel.GetExpensesAsync(groupId, int.Parse(userId));

        return Ok(expenses);
    }

    [HttpGet("{groupId}/expenses/{expenseId:int}")]
    public async Task<ActionResult<ExpenseResponse>> GetExpenseById(int groupId, int expenseId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        return Ok(await readModel.GetExpenseAsync(groupId, expenseId, int.Parse(userId)));
    }

    /// <summary>
    /// The group's active recurring expenses: not finished and not stopped. Does not catch
    /// up; only <c>GET group</c> does (ADR 0006).
    /// </summary>
    [HttpGet("{groupId}/recurring")]
    public async Task<ActionResult<List<RecurringExpenseResponse>>> GetRecurringExpenses(int groupId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        return Ok(await readModel.GetRecurringExpensesAsync(groupId, int.Parse(userId)));
    }

    [HttpPost("{groupId}/expenses")]
    public async Task<ActionResult<ExpenseResponse>> CreateExpense(
        [FromBody] CreateExpenseRequest request,
        int groupId
    )
    {
        if (!ModelState.IsValid)
        {
            return BadRequest(ModelState);
        }

        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        var dto = new CreateExpenseDTO
        {
            Amount = request.Amount,
            Description = request.Description,
            GroupId = groupId,
            PaidBy = request.PaidBy,
            Date = request.Date,
            Category = request.Category,
            SplitMode = request.SplitMode,
            ExpenseSplits = request.Splits,
            Repeat = request.Repeat,
            TimeZone = request.TimeZone,
            EndsOn = request.EndsOn,
            ClientId = request.ClientId,
            Currency = request.Currency
        };

        var expense = await expenseService.CreateAsync(dto, int.Parse(userId));

        return Ok(expense);
    }

    [HttpPut("{groupId}/expenses/{expenseId:int}")]
    public async Task<ActionResult<ExpenseResponse>> UpdateExpense(
        [FromBody] UpdateExpenseRequest request,
        int groupId,
        int expenseId,
        [FromQuery] ExpenseScope scope = ExpenseScope.This
    )
    {
        
        if (!ModelState.IsValid)
        {
            return BadRequest(ModelState);
        }

        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        var dto = new UpdateExpenseDTO
        {
            Id = expenseId,
            GroupId = groupId,
            Amount = request.Amount,
            Description = request.Description,
            PaidBy = request.PaidBy,
            Date = request.Date,
            Category = request.Category,
            SplitMode = request.SplitMode,
            ExpenseSplits = request.Splits,
            Repeat = request.Repeat,
            TimeZone = request.TimeZone,
            EndsOn = request.EndsOn,
            EndsNever = request.EndsNever,
            Scope = scope,
            BaseVersion = request.BaseVersion,
            OpId = request.OpId,
            Currency = request.Currency
        };

        var expense = await expenseService.UpdateAsync(dto, int.Parse(userId));

        return Ok(expense);
    }
    
    [HttpDelete("{groupId}/expenses/{expenseId:int}")]
    public async Task<ActionResult> DeleteExpense(
        int groupId,
        int expenseId,
        [FromQuery] ExpenseScope scope = ExpenseScope.This)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        await expenseService.DeleteAsync(groupId, expenseId, int.Parse(userId), scope);

        return NoContent();
    }

    [HttpPut("{groupId}/settlements/{expenseId:int}")]
    public async Task<ActionResult<ExpenseResponse>> UpdateSettlement(
        int groupId,
        int expenseId,
        [FromBody] UpdateSettlementRequest request)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        return Ok(await balanceService.UpdateSettlement(
            groupId,
            expenseId,
            int.Parse(userId),
            request.Amount,
            request.Date,
            request.BaseVersion,
            request.OpId,
            request.Currency));
    }

    [HttpDelete("{groupId}/settlements/{expenseId:int}")]
    public async Task<ActionResult> DeleteSettlement(int groupId, int expenseId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        await balanceService.DeleteSettlement(groupId, expenseId, int.Parse(userId));

        return NoContent();
    }

    /// <summary>
    /// Requests a recomputation rather than performing one. Replaying inline would race the
    /// worker replaying the same group, and both would insert the pairwise row neither found.
    /// </summary>
    [HttpPost("{groupId}/expenses/summary")]
    public async Task<ActionResult> RequestExpenseSummaryRefresh(int groupId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        await groupLedger.RequestRecomputationAsync(groupId);

        return Accepted();
    }
    
    [HttpGet("{groupId}/expenses/summary")]
    public async Task<ActionResult<GroupBalanceSummaryResponse>> GetExpenseSummary(int groupId)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        var summary = await groupLedger.ReadAsync(
            groupId,
            () => balanceService.GetGroupSimplifiedDebts(groupId, int.Parse(userId)));

        return Ok(new GroupBalanceSummaryResponse
        {
            SimplifiedDebts = summary.Value,
            BalancesPending = summary.Pending
        });
    }
    
    /// <summary>
    /// Spend for <c>[from, to)</c> between local midnights in <c>tz</c>. The client computes
    /// calendar ranges such as "this month" itself; the server never names a range.
    /// </summary>
    [HttpGet("{groupId}/stats")]
    public async Task<ActionResult<GroupStatsResponse>> GetStats(
        int groupId,
        [FromQuery] string? from,
        [FromQuery] string? to,
        [FromQuery] string? tz)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        if (!await groupService.IsMemberAsync(groupId, int.Parse(userId))) return Forbid();

        if (!StatsRange.TryParse(from, to, tz, out var range, out var error))
        {
            return BadRequest(Error(400, error));
        }

        return Ok(await groupStatsService.GetStatsAsync(groupId, int.Parse(userId), range));
    }

    [HttpPost("{groupId}/settle")]
    /// <summary>
    /// Answers with the settlement it recorded, so a client can match it to the row it showed
    /// before the answer came, by <c>clientId</c>.
    /// </summary>
    public async Task<ActionResult<ExpenseResponse>> SettleUp(int groupId, [FromBody] SettleUpRequest request)
    {
        var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);

        if (userId is null) return Unauthorized();

        var callerId = int.Parse(userId);

        if (!await groupService.IsMemberAsync(groupId, callerId)) return Forbid();

        if (SettlementParties(request, callerId) is not var (payerId, payeeId))
        {
            return BadRequest(Error(400,
                "Send either withUserId, or both fromUserId and toUserId."));
        }

        return Ok(await balanceService.SettleUp(
            groupId,
            callerId,
            payerId,
            payeeId,
            request.Amount,
            request.Date,
            request.ClientId,
            request.Currency));
    }

    /// <summary>
    /// Who pays whom. <c>withUserId</c> is the shape clients sent when only the payer could
    /// record a payment, so it still means the caller paid. Null for a body that mixes the
    /// shapes or names only one side.
    /// </summary>
    private static (int PayerId, int PayeeId)? SettlementParties(SettleUpRequest request, int callerId) =>
        (request.WithUserId, request.FromUserId, request.ToUserId) switch
        {
            ({ } peerId, null, null) => (callerId, peerId),
            (null, { } fromId, { } toId) => (fromId, toId),
            _ => null
        };
}