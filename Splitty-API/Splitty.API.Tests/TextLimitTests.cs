using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// Text longer than its column is refused with a 400 and nothing is written: a 500 would be
/// retried by the app and hold up every offline write queued after it. Postgres counts code
/// points, so the texts here are emoji, which are two UTF-16 units each: one that fits must
/// not be refused for its <see cref="string.Length"/>.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class TextLimitTests : IDisposable
{
    private static readonly DateTimeOffset Now = new(2030, 1, 15, 12, 0, 0, TimeSpan.Zero);

    private readonly ApiFactory _factory;

    public TextLimitTests(ApiFactory factory)
    {
        _factory = factory;
        _factory.Clock.Set(Now);
    }

    public void Dispose() => _factory.Clock.Reset();

    // Groups.

    [Theory]
    [InlineData(101, 1, "Group name cannot exceed 100 characters.")]
    [InlineData(1, 501, "Group description cannot exceed 500 characters.")]
    public async Task A_new_group_with_text_too_long_is_refused(int name, int description, string message)
    {
        var client = await SignedInAsync();

        var response = await client.Http.PostAsJsonAsync("/group",
            new { name = Emoji(name), description = Emoji(description) });

        await AssertRefusedAsync(response, message);
        Assert.Empty((await client.ReadJsonAsync(await client.Http.GetAsync("/group"))).EnumerateArray());
    }

    /// The refused send leaves its client id free, so the member's fixed one is stored.
    [Theory]
    [InlineData(101, 1, "Group name cannot exceed 100 characters.")]
    [InlineData(1, 501, "Group description cannot exceed 500 characters.")]
    public async Task A_group_made_offline_with_text_too_long_is_refused(int name, int description, string message)
    {
        var client = await SignedInAsync();
        var clientId = Guid.NewGuid();

        var response = await client.CreateGroupAsync(
            new { name = Emoji(name), description = Emoji(description), clientId });
        await AssertRefusedAsync(response, message);
        await client.ReadJsonAsync(await client.CreateGroupAsync(
            new { name = Emoji(100), description = Emoji(500), clientId }));

        var stored = Assert.Single(
            (await client.ReadJsonAsync(await client.Http.GetAsync("/group"))).EnumerateArray());
        Assert.Equal(Emoji(100), stored.GetProperty("name").GetString());
    }

    [Fact]
    public async Task A_new_group_with_text_at_the_limit_is_stored_whole()
    {
        var client = await SignedInAsync();

        var group = await client.ReadJsonAsync(await client.Http.PostAsJsonAsync("/group",
            new { name = Emoji(100), description = Emoji(500) }));

        Assert.Equal(Emoji(100), group.GetProperty("name").GetString());
        Assert.Equal(Emoji(500), group.GetProperty("description").GetString());
    }

    /// Each body also changes a field that is fine, which must not be saved either.
    [Theory]
    [InlineData(101, 1, "Group name cannot exceed 100 characters.")]
    [InlineData(1, 501, "Group description cannot exceed 500 characters.")]
    public async Task A_group_edit_with_text_too_long_is_refused(int name, int description, string message)
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var response = await group.Owner.UpdateGroupAsync(group.Id,
            new { name = Emoji(name), description = Emoji(description) });

        await AssertRefusedAsync(response, message);
        await AssertGroupAsync(group, "Trip", "test");
    }

    [Fact]
    public async Task A_group_edit_with_text_at_the_limit_is_stored_whole()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        (await group.Owner.UpdateGroupAsync(group.Id,
            new { name = Emoji(100), description = Emoji(500) })).EnsureSuccessStatusCode();

        await AssertGroupAsync(group, Emoji(100), Emoji(500));
    }

    /// An empty name keeps the stored one; see <see cref="GroupRenameTests"/>.
    [Fact]
    public async Task A_group_edit_with_a_name_of_only_spaces_is_refused()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var response = await group.Owner.UpdateGroupAsync(group.Id, new { name = "   ", description = "New" });

        await AssertRefusedAsync(response, "Group name is required.");
        await AssertGroupAsync(group, "Trip", "test");
    }

    // Expenses.

    [Theory]
    [InlineData(null)]
    [InlineData("monthly")]
    public async Task A_new_expense_with_a_description_too_long_is_refused(string? repeat)
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var response = await group.Owner.CreateExpenseAsync(group.Id, ExpenseBody(group, Emoji(501), repeat));

        await AssertRefusedAsync(response, "Description cannot exceed 500 characters.");
        Assert.Empty(await group.ExpensesAsync());
        Assert.Equal(0, await _factory.UseDbAsync(db => db.RecurringExpense.CountAsync(r => r.GroupId == group.Id)));
    }

    /// One made offline and sent late also adds the repeats due since, which copy its text.
    [Fact]
    public async Task A_late_repeating_expense_is_held_to_the_same_limit()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var clientId = Guid.NewGuid();
        var start = Now.AddDays(-7).UtcDateTime;

        var response = await group.Owner.CreateExpenseAsync(group.Id,
            ExpenseBody(group, Emoji(501), "weekly", start, clientId));
        await AssertRefusedAsync(response, "Description cannot exceed 500 characters.");
        Assert.Empty(await group.ExpensesAsync());

        (await group.Owner.CreateExpenseAsync(group.Id, ExpenseBody(group, Emoji(500), "weekly", start, clientId)))
            .EnsureSuccessStatusCode();
        Assert.Equal([Emoji(500), Emoji(500)], await DescriptionsAsync(group));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("monthly")]
    public async Task A_new_expense_with_a_description_at_the_limit_is_stored_whole(string? repeat)
    {
        var group = await GroupFixture.CreateAsync(_factory);

        (await group.Owner.CreateExpenseAsync(group.Id, ExpenseBody(group, Emoji(500), repeat)))
            .EnsureSuccessStatusCode();

        Assert.Equal([Emoji(500)], await DescriptionsAsync(group));
    }

    [Theory]
    [InlineData("this")]
    [InlineData("following")]
    public async Task An_expense_edit_with_a_description_too_long_is_refused(string scope)
    {
        var (group, first) = await RecurringWithTwoExpensesAsync();

        var response = await group.Owner.UpdateExpenseAsync(group.Id, first, scope,
            new { description = Emoji(501), category = "general" });

        await AssertRefusedAsync(response, "Description cannot exceed 500 characters.");
        Assert.All(await group.ExpensesAsync(), e =>
        {
            Assert.Equal("Rent", e.GetProperty("description").GetString());
            Assert.Equal("rent", e.GetProperty("category").GetString());
            Assert.Equal(1, e.GetProperty("version").GetInt32());
        });
    }

    [Theory]
    [InlineData("this", 1)]
    [InlineData("following", 2)]
    public async Task An_expense_edit_with_a_description_at_the_limit_is_stored_whole(string scope, int changed)
    {
        var (group, first) = await RecurringWithTwoExpensesAsync();

        (await group.Owner.UpdateExpenseAsync(group.Id, first, scope, new { description = Emoji(500) }))
            .EnsureSuccessStatusCode();

        Assert.Equal(changed, (await DescriptionsAsync(group)).Count(d => d == Emoji(500)));
    }

    /// The lookup reads the zone as a path, so extra slashes make a known one any length.
    [Fact]
    public async Task A_time_zone_too_long_is_refused()
    {
        var zone = $"America{new string('/', 49)}Sao_Paulo";
        var (group, first) = await RecurringWithTwoExpensesAsync();

        var created = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("monthly", Now.AddDays(31).UtcDateTime, zone));
        var edited = await group.Owner.UpdateExpenseAsync(group.Id, first, "following", new { timeZone = zone });

        await AssertRefusedAsync(created, "Time zone cannot exceed 64 characters.");
        await AssertRefusedAsync(edited, "Time zone cannot exceed 64 characters.");
        Assert.Equal(["Rent", "Rent"], await DescriptionsAsync(group));
    }

    // Names.

    [Fact]
    public async Task A_profile_name_is_counted_in_code_points()
    {
        var client = await SignedInAsync();

        (await client.UpdateProfileAsync(new { name = Emoji(60) })).EnsureSuccessStatusCode();
        var response = await client.UpdateProfileAsync(new { name = Emoji(61) });

        await AssertRefusedAsync(response, "Name cannot exceed 60 characters.");
        var profile = await client.ReadJsonAsync(await client.GetProfileAsync());
        Assert.Equal(Emoji(60), profile.GetProperty("name").GetString());
    }

    /// Google supplies this name, so it never passes the profile's shorter limit.
    [Fact]
    public async Task Signing_up_with_a_name_too_long_is_refused()
    {
        var client = ApiClient.Create(_factory);
        var email = $"{Guid.NewGuid():N}@splitty.test";

        var response = await client.SignInResponseAsync(FakeGoogleTokenExchanger.Encode(
            Guid.NewGuid().ToString("N"), email, emailVerified: true, Emoji(256)));

        await AssertRefusedAsync(response, "Name cannot exceed 255 characters.");
        Assert.False(await _factory.UseDbAsync(db => db.User.AnyAsync(u => u.Email == email)));

        await client.SignInAsync(email, Emoji(255));
    }

    private static string Emoji(int count) => string.Concat(Enumerable.Repeat("😀", count));

    private async Task<ApiClient> SignedInAsync() =>
        ApiClient.Create(_factory, (await ApiClient.Create(_factory).SignInAsync()).Token);

    private static object ExpenseBody(
        GroupFixture group,
        string description,
        string? repeat,
        DateTime? date = null,
        Guid? clientId = null) => new
    {
        paidBy = group.OwnerId,
        amount = 10m,
        description,
        splitMode = "equal",
        repeat,
        timeZone = "UTC",
        date,
        clientId,
        splits = new[] { new { userId = group.OwnerId, amount = 10m } }
    };

    /// A weekly rent and the repeat a week later, and the id of the first.
    private async Task<(GroupFixture Group, int First)> RecurringWithTwoExpensesAsync()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var first = await group.CreateRecurringAsync("weekly", Now.UtcDateTime);

        _factory.Clock.Set(Now.AddDays(7));
        await group.OpenAsync();

        return (group, first.GetProperty("id").GetInt32());
    }

    private static async Task<List<string?>> DescriptionsAsync(GroupFixture group) =>
        (await group.ExpensesAsync()).Select(e => e.GetProperty("description").GetString()).ToList();

    private static async Task AssertGroupAsync(GroupFixture group, string name, string description)
    {
        var stored = await group.Owner.ReadJsonAsync(await group.Owner.GetGroupAsync(group.Id));
        Assert.Equal(name, stored.GetProperty("name").GetString());
        Assert.Equal(description, stored.GetProperty("description").GetString());
    }

    private static async Task AssertRefusedAsync(HttpResponseMessage response, string message)
    {
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        var error = await ErrorResponseAssertions.ReadErrorAsync(response);
        Assert.Equal(400, error.StatusCode);
        Assert.Equal(message, error.Message);
    }
}
