using Splitty.Domain.Entities;

namespace Splitty.Repository.Interfaces;

public interface IGroupRepository
{
    /// Saves the group, or returns false when its creator already has one under its client id.
    Task<bool> CreateOnceAsync(Group group);
    Task RenameAsync(int groupId, string? name, string? description, Currency? currency);
    Task DeleteAsync(int groupId);
}