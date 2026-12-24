using System.Net;
using System.Net.Http.Json;

namespace Splitty.API.Tests;

/// <summary>
/// A group's currency is a label on its amounts (ADR 0007). Changing it converts nothing.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class GroupCurrencyTests(ApiFactory factory)
{
    private async Task<ApiClient> SignedInAsync()
    {
        var user = await ApiClient.Create(factory).SignInAsync();
        return ApiClient.Create(factory, user.Token);
    }

    [Fact]
    public async Task Changing_the_currency_relabels_amounts_without_converting_them()
    {
        var group = await GroupFixture.CreateAsync(factory);
        await group.CreateExpenseAsync(amount: 20m, share: 10m);
        await factory.WaitForSettledAsync(group.Id);

        var updated = await group.Owner.ReadJsonAsync(
            await group.Owner.UpdateGroupAsync(group.Id, new { currency = "EUR" }));

        Assert.Equal("EUR", updated.GetProperty("currency").GetString());
        Assert.Equal("Trip", updated.GetProperty("name").GetString());
        var expense = Assert.Single(await group.ExpensesAsync());
        Assert.Equal(20m, expense.GetProperty("amount").GetDecimal());
        Assert.Equal(10m, (await group.Owner.ReadSummaryAsync(group.Id)).AmountOwedBy(group.OwnerId, group.GuestId));
    }

    [Fact]
    public async Task A_rename_keeps_the_currency()
    {
        var client = await SignedInAsync();
        var created = await client.ReadJsonAsync(await client.Http.PostAsJsonAsync("/group",
            new { name = "Trip", currency = "GBP" }));

        var renamed = await client.ReadJsonAsync(
            await client.UpdateGroupAsync(created.GetProperty("id").GetInt32(), new { name = "Holiday" }));

        Assert.Equal("GBP", renamed.GetProperty("currency").GetString());
    }

    // The JSON converter turns unknown codes away, but lets any number through as the enum.
    private const int UnlistedCurrency = 99;

    [Fact]
    public async Task Create_rejects_a_currency_outside_the_list()
    {
        var client = await SignedInAsync();

        var response = await client.Http.PostAsJsonAsync("/group", new { name = "Trip", currency = UnlistedCurrency });

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }

    [Fact]
    public async Task Update_rejects_a_currency_outside_the_list()
    {
        var client = await SignedInAsync();
        var id = await client.CreateGroupAsync();

        var response = await client.UpdateGroupAsync(id, new { currency = UnlistedCurrency });

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        var group = await client.ReadJsonAsync(await client.GetGroupAsync(id));
        Assert.Equal("USD", group.GetProperty("currency").GetString());
    }
}
