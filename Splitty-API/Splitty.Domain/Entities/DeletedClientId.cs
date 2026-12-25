using System.ComponentModel.DataAnnotations.Schema;

namespace Splitty.Domain.Entities;

/// <summary>
/// The <see cref="Expense.ClientId"/> of an expense or a payment that was deleted, kept so that
/// a create sent again after the delete is refused instead of bringing the row back. Written in
/// the transaction that deletes the row, and gone with the group. See
/// docs/adr/0008-offline-writes.md.
/// </summary>
[Table("DeletedClientId")]
public class DeletedClientId
{
    public int GroupId { get; init; }

    public Guid ClientId { get; init; }
}
