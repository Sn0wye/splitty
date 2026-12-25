using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Storage;
using Splitty.Domain.Entities;
using Splitty.Infrastructure;
using Splitty.Repository.Interfaces;

namespace Splitty.Repository;

public class RefreshTokenRepository(ApplicationDbContext context) : IRefreshTokenRepository
{
    public async Task CreateAsync(RefreshToken token)
    {
        await context.RefreshToken.AddAsync(token);
        await context.SaveChangesAsync();
    }

    public async Task<PresentedToken?> GetByHashAsync(string tokenHash)
    {
        return await context.RefreshToken
            .Include(t => t.User)
            .AsNoTracking()
            .Where(t => t.TokenHash == tokenHash)
            .Select(t => new PresentedToken(
                t, context.RefreshToken.Any(r => r.Id == t.ReplacedById && r.RevokedAt == null)))
            .FirstOrDefaultAsync();
    }

    // Conditional on RevokedAt so that of two requests presenting the same token, only one
    // claims it: the second waits for the user's lock, then matches nothing.
    public Task<bool> TryRotateAsync(RefreshToken current, RefreshToken replacement) =>
        TryAddAsync(replacement, now => context.RefreshToken
            .Where(t => t.Id == current.Id && t.RevokedAt == null)
            .ExecuteUpdateAsync(setters => setters
                .SetProperty(t => t.RevokedAt, now)
                .SetProperty(t => t.ReplacedById, replacement.Id)));

    public Task<bool> TryReplaceUnusedAsync(RefreshToken presented, RefreshToken replacement) =>
        TryAddAsync(replacement, async now =>
        {
            // Its ReplacedById stays null, so presenting it later is reuse and ends the family.
            var revoked = await context.RefreshToken
                .Where(t => t.Id == presented.ReplacedById && t.RevokedAt == null)
                .ExecuteUpdateAsync(setters => setters.SetProperty(t => t.RevokedAt, now));

            // RevokedAt stays too: it is when the first answer was lost.
            return revoked == 0
                ? 0
                : await context.RefreshToken
                    .Where(t => t.Id == presented.Id)
                    .ExecuteUpdateAsync(setters => setters.SetProperty(t => t.ReplacedById, replacement.Id));
        });

    public async Task RevokeFamilyAsync(RefreshToken token)
    {
        await using var transaction = await BeginForUserAsync(token.UserId);

        await context.RefreshToken
            .Where(t => t.FamilyId == token.FamilyId && t.RevokedAt == null)
            .ExecuteUpdateAsync(setters => setters.SetProperty(t => t.RevokedAt, DateTime.UtcNow));

        await transaction.CommitAsync();
    }

    public async Task RevokeAllForUserAsync(int userId)
    {
        await using var transaction = await BeginForUserAsync(userId);

        await context.RefreshToken
            .Where(t => t.UserId == userId && t.RevokedAt == null)
            .ExecuteUpdateAsync(setters => setters.SetProperty(t => t.RevokedAt, DateTime.UtcNow));

        await transaction.CommitAsync();
    }

    /// Inserts the token, then runs <paramref name="claim"/>. Keeps both only if the claim
    /// changed a row.
    private async Task<bool> TryAddAsync(RefreshToken token, Func<DateTime, Task<int>> claim)
    {
        await using var transaction = await BeginForUserAsync(token.UserId);

        // The new row goes in first so the presented row can point at it.
        var entry = await context.RefreshToken.AddAsync(token);
        await context.SaveChangesAsync();

        if (await claim(DateTime.UtcNow) == 0)
        {
            // The rolled-back insert is still tracked as saved; stop the context believing it exists.
            entry.State = EntityState.Detached;

            await transaction.RollbackAsync();

            return false;
        }

        await transaction.CommitAsync();

        return true;
    }

    /// Deleting an account needs no call to this: it updates the user row first, which takes
    /// the same lock. NO KEY, so inserts that only reference the user do not wait.
    private async Task<IDbContextTransaction> BeginForUserAsync(int userId)
    {
        var transaction = await context.Database.BeginTransactionAsync();
        await context.Database.ExecuteSqlAsync(
            $"""SELECT 1 FROM "User" WHERE "Id" = {userId} FOR NO KEY UPDATE""");

        return transaction;
    }
}
