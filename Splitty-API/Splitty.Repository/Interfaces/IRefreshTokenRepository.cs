using Splitty.Domain.Entities;

namespace Splitty.Repository.Interfaces;

/// A presented token, and whether the row that replaced it is still live. Both come from one
/// statement: read apart, a request in between could make an unused replacement look used.
public sealed record PresentedToken(RefreshToken Token, bool ReplacementIsLive);

/// Every write that revokes or adds a row of a family first locks its user, so it cannot miss a
/// row another request has inserted and not committed.
public interface IRefreshTokenRepository
{
    Task CreateAsync(RefreshToken token);

    /// With the user loaded, so a rotation can issue the access token without a second read.
    Task<PresentedToken?> GetByHashAsync(string tokenHash);

    /// Inserts the replacement and revokes the current row as a single unit, provided the
    /// current row is still unrevoked. Returns false, having written nothing, when another
    /// request revoked it first.
    Task<bool> TryRotateAsync(RefreshToken current, RefreshToken replacement);

    /// Revokes the unused row that replaced <paramref name="presented"/> and puts
    /// <paramref name="replacement"/> in its place, as a single unit. Returns false, having
    /// written nothing, when another request used or revoked that row first.
    Task<bool> TryReplaceUnusedAsync(RefreshToken presented, RefreshToken replacement);

    /// Revokes every row in the token's family that is not revoked already.
    Task RevokeFamilyAsync(RefreshToken token);

    /// Revokes every live row the user holds, across all their families.
    Task RevokeAllForUserAsync(int userId);
}
