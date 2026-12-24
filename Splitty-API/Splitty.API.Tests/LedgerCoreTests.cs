using Splitty.DTO.Internal;
using Splitty.Service;

namespace Splitty.API.Tests;

/// <summary>
/// The ledger math, in process: no host, no database. Members are plain ints here, the way
/// the API keys them by user id.
/// </summary>
public sealed class LedgerCoreTests
{
    private static PairwisePosition<int> Paid(int payer, int participant, decimal amount) =>
        new(payer, participant, amount);

    private static IReadOnlyDictionary<int, decimal> NetsOf(params PairwisePosition<int>[] positions) =>
        LedgerCore.Nets(LedgerCore.Balances(positions));

    [Fact]
    public void Each_position_is_stored_from_both_sides_with_opposite_signs()
    {
        var balances = LedgerCore.Balances([Paid(1, 2, 10m)]);

        Assert.Equal(
            [new PairwiseBalance<int>(1, 2, 10m), new PairwiseBalance<int>(2, 1, -10m)],
            balances);
    }

    [Fact]
    public void A_payer_splitting_with_themselves_owes_nothing_to_anyone()
    {
        Assert.Empty(LedgerCore.Balances([Paid(1, 1, 10m)]));
        Assert.Empty(LedgerCore.Simplify(NetsOf(Paid(1, 1, 10m))));
    }

    [Fact]
    public void Split_amounts_count_by_magnitude_so_a_settlement_row_pays_down_debt()
    {
        // A settlement from 2 to 1 stores the payee's split as a negative amount.
        var nets = NetsOf(Paid(1, 2, 10m), Paid(2, 1, -4m));

        Assert.Equal(6m, nets[1]);
        Assert.Equal(-6m, nets[2]);
    }

    [Fact]
    public void Equal_positions_break_ties_by_member_id()
    {
        var debts = LedgerCore.Simplify(NetsOf(Paid(3, 1, 10m), Paid(4, 2, 10m)));

        Assert.Equal(
            [new SimplifiedPayment<int>(1, 3, 10m), new SimplifiedPayment<int>(2, 4, 10m)],
            debts);
    }

    [Theory]
    [InlineData(4, 10, 4)]
    [InlineData(10, 4, 4)]
    public void The_cap_is_the_smaller_of_the_payers_debt_and_the_payees_credit(
        decimal debt, decimal credit, decimal cap)
    {
        // Ported from SimplifiedDebtTests' chain: 2 owes 1 the debt, 1 owes 3 the credit.
        var nets = NetsOf(Paid(1, 2, debt), Paid(3, 1, credit));

        Assert.Equal(cap, LedgerCore.Cap(nets, payer: 2, payee: 3));
    }
}
