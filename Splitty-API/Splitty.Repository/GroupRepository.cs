using Microsoft.EntityFrameworkCore;
using Npgsql;
using Splitty.Domain.Entities;
using Splitty.Infrastructure;
using Splitty.Repository.Interfaces;

namespace Splitty.Repository;

public class GroupRepository(ApplicationDbContext context): IGroupRepository
{
    public async Task<bool> CreateOnceAsync(Group group)
    {
        await context.Group.AddAsync(group);

        try
        {
            await context.SaveChangesAsync();
            return true;
        }
        catch (DbUpdateException ex) when (ex.InnerException is PostgresException
                                           {
                                               SqlState: PostgresErrorCodes.UniqueViolation,
                                               ConstraintName: ClientIdIndex
                                           })
        {
            // A resend raced the first create and lost. Nothing of this attempt is kept.
            context.ChangeTracker.Clear();
            return false;
        }
    }

    private const string ClientIdIndex = "IX_Group_CreatedBy_ClientId";

    // Written in the database, so a rename never saves back the pending columns or the
    // balances it would have read alongside them. A null field keeps its stored value.
    public async Task RenameAsync(int groupId, string? name, string? description, Currency? currency)
    {
        await context.Group
            .Where(g => g.Id == groupId)
            .ExecuteUpdateAsync(setters => setters
                .SetProperty(g => g.Name, g => name ?? g.Name)
                .SetProperty(g => g.Description, g => description ?? g.Description)
                .SetProperty(g => g.Currency, g => currency.HasValue ? currency.Value : g.Currency));
    }

    public async Task DeleteAsync(int groupId)
    {
        await context.Group.Where(g => g.Id == groupId).ExecuteDeleteAsync();
    }
}