using System.Net;
using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// Two requests that take members out of a group at the same moment. The one that finds the
/// member already gone answers as if it had been sent after the other, which is what tells the
/// app that a queued leave or removal is done.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class MemberRemovalRaceTests(ApiFactory factory)
{
    private const string DeletesAMembership = "DELETE FROM \"GroupMembership\"";

    [Theory]
    [InlineData("removal", "removal", HttpStatusCode.NotFound)]
    [InlineData("removal", "leave", HttpStatusCode.NotFound)]
    [InlineData("leave", "removal", HttpStatusCode.Forbidden)]
    [InlineData("leave", "leave", HttpStatusCode.Forbidden)]
    public async Task The_second_of_two_for_the_same_member_is_answered_as_if_sent_later(
        string late, string first, HttpStatusCode expected)
    {
        var group = await GroupFixture.CreateAsync(factory);
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        interceptor.Before(command => command.CommandText.Contains(DeletesAMembership), async () =>
            Assert.Equal(HttpStatusCode.NoContent, (await SendAsync(first, group.Owner, group.Guest)).StatusCode));

        var raced = await SendAsync(late, ApiClient.Create(host, group.OwnerToken), ApiClient.Create(host, group.GuestToken));

        await interceptor.Fired;
        Assert.Equal(expected, raced.StatusCode);
        Assert.Equal(expected, (await SendAsync(late, group.Owner, group.Guest)).StatusCode);
        Assert.Equal([group.OwnerId], await MembersAsync(group.Id));

        Task<HttpResponseMessage> SendAsync(string kind, ApiClient owner, ApiClient guest) => kind == "leave"
            ? guest.LeaveGroupAsync(group.Id)
            : owner.RemoveMemberAsync(group.Id, group.GuestId);
    }

    [Fact]
    public async Task The_last_two_members_leaving_at_once_both_leave_and_the_group_goes()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        interceptor.Before(command => command.CommandText.Contains(DeletesAMembership), async () =>
            (await group.Guest.LeaveGroupAsync(group.Id)).EnsureSuccessStatusCode());

        var left = await ApiClient.Create(host, group.OwnerToken).LeaveGroupAsync(group.Id);

        await interceptor.Fired;
        Assert.Equal(HttpStatusCode.NoContent, left.StatusCode);
        Assert.False(await factory.UseDbAsync(db => db.Group.AnyAsync(g => g.Id == group.Id)));
    }

    [Fact]
    public async Task The_last_member_leaving_twice_at_once_is_out_and_the_group_goes()
    {
        var group = await GroupFixture.CreateAsync(factory);
        (await group.Guest.LeaveGroupAsync(group.Id)).EnsureSuccessStatusCode();
        var interceptor = new CommandInterceptor();
        await using var host = factory.WithInterceptor(interceptor);
        interceptor.Before(command => command.CommandText.Contains(DeletesAMembership), async () =>
            (await group.Owner.LeaveGroupAsync(group.Id)).EnsureSuccessStatusCode());

        var raced = await ApiClient.Create(host, group.OwnerToken).LeaveGroupAsync(group.Id);

        await interceptor.Fired;
        Assert.Equal(HttpStatusCode.Forbidden, raced.StatusCode);
        Assert.False(await factory.UseDbAsync(db => db.Group.AnyAsync(g => g.Id == group.Id)));
    }

    private Task<List<int>> MembersAsync(int groupId) => factory.UseDbAsync(db =>
        db.GroupMembership.Where(m => m.GroupId == groupId).Select(m => m.UserId).ToListAsync());
}
