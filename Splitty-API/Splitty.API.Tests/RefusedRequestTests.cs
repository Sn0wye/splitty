using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// Requests no retry can fix are refused with a 400 that writes nothing and says why in
/// <c>message</c>. The app retries a 500 and sends its offline writes in order, so one it could
/// never save would hold up every write after it.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class RefusedRequestTests : IDisposable
{
    private static readonly DateTimeOffset Now = new(2030, 1, 15, 12, 0, 0, TimeSpan.Zero);

    /// Valid in JSON, and the one character Postgres text cannot hold.
    private const string WithNull = "Din\0ner";

    private readonly ApiFactory _factory;

    public RefusedRequestTests(ApiFactory factory)
    {
        _factory = factory;
        _factory.Clock.Set(Now);
    }

    public void Dispose() => _factory.Clock.Reset();

    // U+0000.

    [Theory]
    [InlineData(WithNull, "fine", "Group name contains a character that cannot be stored.")]
    [InlineData("fine", WithNull, "Group description contains a character that cannot be stored.")]
    public async Task A_group_with_a_null_character_is_refused(string name, string description, string message)
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var created = await group.Owner.CreateGroupAsync(new { name, description, clientId = Guid.NewGuid() });
        var edited = await group.Owner.UpdateGroupAsync(group.Id, new { name, description });

        await AssertRefusedAsync(created, message);
        await AssertRefusedAsync(edited, message);
        var stored = Assert.Single(
            (await group.Owner.ReadJsonAsync(await group.Owner.Http.GetAsync("/group"))).EnumerateArray());
        Assert.Equal("Trip", stored.GetProperty("name").GetString());
        Assert.Equal("test", stored.GetProperty("description").GetString());
    }

    [Theory]
    [InlineData(null)]
    [InlineData("weekly")]
    public async Task A_new_expense_with_a_null_character_is_refused(string? repeat)
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var response = await group.Owner.CreateExpenseAsync(group.Id, ExpenseBody(group, WithNull, repeat));

        await AssertRefusedAsync(response, "Description contains a character that cannot be stored.");
        Assert.Empty(await group.ExpensesAsync());
        Assert.Equal(0, await _factory.UseDbAsync(db => db.RecurringExpense.CountAsync(r => r.GroupId == group.Id)));
    }

    [Fact]
    public async Task A_profile_name_with_a_null_character_is_refused()
    {
        var client = ApiClient.Create(_factory, (await ApiClient.Create(_factory).SignInAsync()).Token);

        var response = await client.UpdateProfileAsync(new { name = "A\0da" });

        await AssertRefusedAsync(response, "Name contains a character that cannot be stored.");
        Assert.Equal("Ada",
            (await client.ReadJsonAsync(await client.GetProfileAsync())).GetProperty("name").GetString());
    }

    [Fact]
    public async Task A_time_zone_with_a_null_character_is_refused()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var response = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("weekly", Now.UtcDateTime, "UTC\0"));

        await AssertRefusedAsync(response, "Time zone contains a character that cannot be stored.");
        Assert.Empty(await group.ExpensesAsync());
    }

    // Expense edits.

    [Theory]
    [InlineData("this", "", "Description is required")]
    [InlineData("this", " \n ", "Description is required")]
    [InlineData("this", WithNull, "Description contains a character that cannot be stored.")]
    [InlineData("following", "", "Description is required")]
    [InlineData("following", " \n ", "Description is required")]
    [InlineData("following", WithNull, "Description contains a character that cannot be stored.")]
    public async Task An_expense_edit_with_a_description_a_create_refuses_is_refused(
        string scope,
        string description,
        string message)
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var id = (await group.CreateRecurringAsync("weekly", Now.UtcDateTime)).GetProperty("id").GetInt32();

        var response = await group.Owner.UpdateExpenseAsync(group.Id, id, scope,
            new { description, category = "general" });

        await AssertRefusedAsync(response, message);
        var stored = Assert.Single(await group.ExpensesAsync());
        Assert.Equal("Rent", stored.GetProperty("description").GetString());
        Assert.Equal("rent", stored.GetProperty("category").GetString());
        Assert.Equal(1, stored.GetProperty("version").GetInt32());
    }

    [Theory]
    [InlineData("""{ "category": "general" }""")]
    [InlineData("""{ "category": "general", "description": null }""")]
    public async Task An_expense_edit_without_a_description_keeps_the_stored_one(string body)
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var id = await group.CreateExpenseAsync(amount: 20m, share: 10m);

        var edited = await group.Owner.ReadJsonAsync(await group.Owner.Http.PutAsync(
            $"/group/{group.Id}/expenses/{id}", JsonBody(body)));

        Assert.Equal("Dinner", edited.GetProperty("description").GetString());
        Assert.Equal("general", edited.GetProperty("category").GetString());
    }

    // The shape of the answer.

    /// `errors` is what these answers had before `message`, so a client may still read it.
    [Fact]
    public async Task Blank_text_on_a_create_says_why_in_message_and_in_errors()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var newGroup = await group.Owner.CreateGroupAsync(new { name = "  " });
        var newExpense = await group.Owner.CreateExpenseAsync(group.Id, ExpenseBody(group, "  ", repeat: null));

        await AssertRefusedAsync(newGroup, "Group name is required.");
        await AssertRefusedAsync(newExpense, "Description is required");
        Assert.Equal(["Group name is required."], await ErrorsAsync(newGroup, "Name"));
        Assert.Equal(["Description is required"], await ErrorsAsync(newExpense, "Description"));
    }

    /// The parser's own words name types and byte positions, which mean nothing to a member.
    [Theory]
    [InlineData("""{ "name": 5 }""", "$.name")]
    [InlineData("""{ "name": "Trip", """, "$")]
    [InlineData("{}", "$")]
    [InlineData("", "")]
    public async Task A_body_that_cannot_be_read_says_so_in_message(string body, string errorsKey)
    {
        var client = ApiClient.Create(_factory, (await ApiClient.Create(_factory).SignInAsync()).Token);

        var response = await client.Http.PostAsync("/group", JsonBody(body));

        await AssertRefusedAsync(response, "The request is not valid.");
        Assert.NotEmpty(await ErrorsAsync(response, errorsKey));
    }

    [Fact]
    public async Task A_group_edit_with_no_field_says_why_in_message()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        await AssertRefusedAsync(await group.Owner.UpdateGroupAsync(group.Id, new { }),
            "At least one of the fields must be provided");
    }

    private static object ExpenseBody(GroupFixture group, string description, string? repeat) => new
    {
        paidBy = group.OwnerId,
        amount = 10m,
        description,
        splitMode = "equal",
        repeat,
        timeZone = "UTC",
        splits = new[] { new { userId = group.OwnerId, amount = 10m } }
    };

    private static StringContent JsonBody(string json) => new(json, Encoding.UTF8, "application/json");

    private static async Task<List<string?>> ErrorsAsync(HttpResponseMessage response, string key) =>
        JsonDocument.Parse(await response.Content.ReadAsStringAsync()).RootElement
            .GetProperty("errors").GetProperty(key).EnumerateArray().Select(e => e.GetString()).ToList();

    private static async Task AssertRefusedAsync(HttpResponseMessage response, string message)
    {
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        // As text, so a test can read the body again.
        var error = JsonDocument.Parse(await response.Content.ReadAsStringAsync()).RootElement;
        Assert.Equal(400, error.GetProperty("statusCode").GetInt32());
        Assert.Equal(message, error.GetProperty("message").GetString());
    }
}
