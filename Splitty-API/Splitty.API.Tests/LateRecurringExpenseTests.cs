using System.Net;
using System.Text.Json;
using Microsoft.EntityFrameworkCore;

namespace Splitty.API.Tests;

/// <summary>
/// A repeating expense made offline reaches the server days after its start. A create with a
/// client id is accepted up to 30 days late and adds what came due meanwhile; one without is
/// still refused, because its past date is more likely mistyped. See
/// docs/adr/0008-offline-writes.md.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class LateRecurringExpenseTests : IDisposable
{
    /// A Tuesday, at noon UTC.
    private static readonly DateTimeOffset Now = new(2030, 1, 15, 12, 0, 0, TimeSpan.Zero);

    private readonly ApiFactory _factory;

    public LateRecurringExpenseTests(ApiFactory factory)
    {
        _factory = factory;
        _factory.Clock.Set(Now);
    }

    public void Dispose() => _factory.Clock.Reset();

    [Fact]
    public async Task It_adds_what_came_due_since_and_a_resend_adds_nothing()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var body = group.RecurringBody("weekly", Now.UtcDateTime.AddDays(-21), clientId: Guid.NewGuid());

        var first = await group.Owner.ReadJsonAsync(await group.Owner.CreateExpenseAsync(group.Id, body));
        var resent = await group.Owner.ReadJsonAsync(await group.Owner.CreateExpenseAsync(group.Id, body));
        await group.OpenAsync();
        await _factory.WaitForSettledAsync(group.Id);

        Assert.Equal(new DateOnly(2029, 12, 25), DayOf(first));
        Assert.Equal(Id(first), Id(resent));
        var expenses = await group.ExpensesAsync();
        Assert.Equal(
            [new(2029, 12, 25), new(2030, 1, 1), new(2030, 1, 8), new(2030, 1, 15)],
            expenses.Select(DayOf).Order());
        Assert.Single(expenses.Select(e => e.GetProperty("recurringExpenseId").GetInt32()).Distinct());
        Assert.Equal(40m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    // The app reads the rows and the balances right after its queue is sent, without opening
    // the group first.
    [Fact]
    public async Task What_came_due_is_there_as_soon_as_the_create_is_answered()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        (await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("weekly", Now.UtcDateTime.AddDays(-7), clientId: Guid.NewGuid()))).EnsureSuccessStatusCode();
        await _factory.WaitForSettledAsync(group.Id);

        Assert.Equal(2, (await group.ExpensesAsync()).Count);
        Assert.Equal(20m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Theory]
    [InlineData(30, true)]
    [InlineData(31, false)]
    public async Task It_may_start_up_to_30_days_before_today(int daysLate, bool accepted)
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var response = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("yearly", Now.UtcDateTime.AddDays(-daysLate), clientId: Guid.NewGuid()));

        if (accepted) Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        else await AssertStartsTooEarlyAsync(response);
        Assert.Equal(accepted ? 1 : 0, (await group.ExpensesAsync()).Count);
    }

    [Fact]
    public async Task The_30_days_are_counted_in_the_given_zone()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        // 01:00 UTC on 16 December, 30 days ago, is still the 15th in São Paulo.
        var date = new DateTime(2029, 12, 16, 1, 0, 0, DateTimeKind.Utc);

        var utc = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("yearly", date, "UTC", clientId: Guid.NewGuid()));
        var saoPaulo = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("yearly", date, "America/Sao_Paulo", clientId: Guid.NewGuid()));

        Assert.Equal(HttpStatusCode.OK, utc.StatusCode);
        await AssertStartsTooEarlyAsync(saoPaulo);
    }

    [Fact]
    public async Task Without_a_client_id_it_may_not_start_before_today()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        await AssertStartsTooEarlyAsync(await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("weekly", Now.UtcDateTime.AddDays(-1))));

        Assert.Empty(await group.ExpensesAsync());
    }

    [Fact]
    public async Task A_resend_is_answered_even_when_the_start_is_now_too_early()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var body = group.RecurringBody("yearly", Now.UtcDateTime, clientId: Guid.NewGuid());
        var first = await group.Owner.ReadJsonAsync(await group.Owner.CreateExpenseAsync(group.Id, body));

        _factory.Clock.Set(Now.AddDays(40));
        var resent = await group.Owner.ReadJsonAsync(await group.Owner.CreateExpenseAsync(group.Id, body));

        Assert.Equal(Id(first), Id(resent));
        Assert.Single(await group.ExpensesAsync());
    }

    [Fact]
    public async Task One_whose_end_has_passed_adds_every_installment_and_is_finished()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var first = await group.Owner.ReadJsonAsync(await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("weekly", Now.UtcDateTime.AddDays(-28), endsOn: new DateOnly(2030, 1, 7),
                clientId: Guid.NewGuid())));

        Assert.Equal((1, 3), InstallmentOf(first));
        Assert.Equal(
            [(new DateOnly(2029, 12, 18), (1, 3)), (new DateOnly(2029, 12, 25), (2, 3)), (new DateOnly(2030, 1, 1), (3, 3))],
            (await group.ExpensesAsync()).Select(e => (DayOf(e), InstallmentOf(e))).Order());
        Assert.Empty((await group.Owner.ReadJsonAsync(await group.Owner.GetRecurringAsync(group.Id))).EnumerateArray());
    }

    [Fact]
    public async Task One_still_running_counts_the_installments_left()
    {
        var group = await GroupFixture.CreateAsync(_factory);

        var first = await group.Owner.ReadJsonAsync(await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("weekly", Now.UtcDateTime.AddDays(-7), endsOn: new DateOnly(2030, 1, 29),
                clientId: Guid.NewGuid())));

        Assert.Equal((1, 4), InstallmentOf(first));
        var plan = Assert.Single(
            (await group.Owner.ReadJsonAsync(await group.Owner.GetRecurringAsync(group.Id))).EnumerateArray());
        Assert.Equal("2030-01-22", plan.GetProperty("nextDueOn").GetString());
        Assert.Equal(2, plan.GetProperty("progress").GetProperty("added").GetInt32());
        Assert.Equal(4, plan.GetProperty("progress").GetProperty("total").GetInt32());
    }

    [Fact]
    public async Task The_end_and_the_currency_are_still_checked()
    {
        var group = await GroupFixture.CreateAsync(_factory);
        var start = Now.UtcDateTime.AddDays(-7);

        var endsFirst = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("weekly", start, endsOn: new DateOnly(2030, 1, 7), clientId: Guid.NewGuid()));
        var oldCurrency = await group.Owner.CreateExpenseAsync(group.Id,
            group.RecurringBody("weekly", start, clientId: Guid.NewGuid(), currency: "EUR"));

        await ErrorResponseAssertions.AssertErrorAsync(endsFirst, HttpStatusCode.BadRequest);
        Assert.Equal(HttpStatusCode.Conflict, oldCurrency.StatusCode);
        Assert.Equal("currency_changed", await CodeAsync(oldCurrency));
        Assert.Empty(await group.ExpensesAsync());
        Assert.Equal(0, await _factory.UseDbAsync(db => db.RecurringExpense.CountAsync(r => r.GroupId == group.Id)));
    }

    private static async Task AssertStartsTooEarlyAsync(HttpResponseMessage response)
    {
        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Equal("repeat_starts_too_early", await CodeAsync(response));
    }

    private static async Task<string?> CodeAsync(HttpResponseMessage response) =>
        JsonDocument.Parse(await response.Content.ReadAsStringAsync()).RootElement.GetProperty("code").GetString();

    private static int Id(JsonElement expense) => expense.GetProperty("id").GetInt32();

    private static DateOnly DayOf(JsonElement expense) =>
        DateOnly.FromDateTime(expense.GetProperty("date").GetDateTime().ToUniversalTime());

    private static (int Number, int Total) InstallmentOf(JsonElement expense)
    {
        var installment = expense.GetProperty("installment");
        return (installment.GetProperty("number").GetInt32(), installment.GetProperty("total").GetInt32());
    }
}
