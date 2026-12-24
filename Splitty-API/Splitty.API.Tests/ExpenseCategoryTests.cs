using System.Net;
using Microsoft.EntityFrameworkCore;
using Splitty.Domain.Entities;

namespace Splitty.API.Tests;

/// <summary>
/// What an expense was for: one value from a closed list, stored non-null with
/// <c>general</c> meaning nobody chose. The asymmetry between the two route families is the
/// point — an expense filed as <c>payment</c> is a client confused about what it is writing
/// and is refused, while a category sent to a settlement route is merely noise and is
/// coerced. See docs/adr/0002-expense-categories-are-a-closed-text-list.md.
/// </summary>
[Collection(nameof(ApiCollection))]
public sealed class ExpenseCategoryTests(ApiFactory factory)
{
    [Fact]
    public async Task Create_refuses_the_payment_category()
    {
        var group = await GroupFixture.CreateAsync(factory);

        var response = await group.Owner.CreateExpenseAsync(group.Id, Expense(group, category: "payment"));

        await ErrorResponseAssertions.AssertErrorAsync(response, HttpStatusCode.BadRequest);
    }

    [Fact]
    public async Task An_edit_may_change_the_category_alone()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var expenseId = await CreateExpenseAsync(group, category: "groceries");

        (await group.Owner.UpdateExpenseAsync(group.Id, expenseId, new { category = "general" }))
            .EnsureSuccessStatusCode();

        Assert.Equal(ExpenseCategory.General, await StoredCategoryAsync(expenseId));
    }

    [Fact]
    public async Task Update_refuses_the_payment_category()
    {
        var group = await GroupFixture.CreateAsync(factory);
        var expenseId = await CreateExpenseAsync(group, category: "groceries");

        var response = await group.Owner.UpdateExpenseAsync(group.Id, expenseId, new { category = "payment" });

        await ErrorResponseAssertions.AssertErrorAsync(response, HttpStatusCode.BadRequest);
        Assert.Equal(ExpenseCategory.Groceries, await StoredCategoryAsync(expenseId));
    }

    private async Task<int> CreateExpenseAsync(GroupFixture group, string category)
    {
        var response = await group.Owner.CreateExpenseAsync(group.Id, Expense(group, category));
        response.EnsureSuccessStatusCode();

        return (await group.Owner.ReadJsonAsync(response)).GetProperty("id").GetInt32();
    }

    private static object Expense(GroupFixture group, string category) => new
    {
        paidBy = group.OwnerId,
        amount = 20m,
        description = "Dinner",
        splitMode = "equal",
        category,
        splits = new[]
        {
            new { userId = group.OwnerId, amount = 10m },
            new { userId = group.GuestId, amount = 10m }
        }
    };

    private Task<ExpenseCategory> StoredCategoryAsync(int expenseId) =>
        factory.UseDbAsync(db => db.Expense
            .Where(e => e.Id == expenseId)
            .Select(e => e.Category)
            .FirstAsync());
}
