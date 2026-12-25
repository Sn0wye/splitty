using System.ComponentModel.DataAnnotations;
using Splitty.Domain.Entities;

namespace Splitty.DTO.Request;

public class CreateGroupRequest
{
    [Required(ErrorMessage = "Group name is required.")]
    public required string Name { get; set; }
    public string? Description { get; set; }
    /// Omitted means <see cref="Currency.USD"/>.
    public Currency? Currency { get; set; }

    /// <summary>
    /// The id the client gave this group before sending it. A create carrying one its creator
    /// already used answers with that group and makes nothing, so a create may be resent
    /// safely. Optional. See docs/adr/0008-offline-writes.md.
    /// </summary>
    public Guid? ClientId { get; set; }
}
