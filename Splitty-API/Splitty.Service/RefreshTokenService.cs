using System.Buffers.Text;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using Splitty.Domain.Entities;
using Splitty.Repository.Interfaces;
using Splitty.Service.Interfaces;

namespace Splitty.Service;

public class RefreshTokenService(
    IRefreshTokenRepository refreshTokenRepository,
    IJwtTokenIssuer tokenIssuer,
    IOptions<JwtOptions> options,
    ILogger<RefreshTokenService> logger
) : IRefreshTokenService
{
    private const int TokenBytes = 32;

    /// How long after a rotation its lost answer can be asked for again. Long enough for a trip
    /// without network, and the time a stolen copy of the token stays useful if the phone never
    /// refreshes again.
    private static readonly TimeSpan RecoveryWindow = TimeSpan.FromDays(30);

    public async Task<string> IssueAsync(User user)
    {
        var (raw, token) = Create(user.Id, Guid.NewGuid());

        await refreshTokenRepository.CreateAsync(token);

        return raw;
    }

    public async Task<TokenPair?> RotateAsync(string rawToken)
    {
        var presented = await refreshTokenRepository.GetByHashAsync(Hash(rawToken));

        if (presented?.Token is not { } current || current.ExpiresAt <= DateTime.UtcNow)
        {
            return null;
        }

        // Closing an account already revokes or deletes its tokens. This refuses a closed
        // account even if one slipped past.
        if (current.User.DeactivatedAt is not null || current.User.DeletedAt is not null)
        {
            return null;
        }

        var recovers = current.RevokedAt is not null;

        if (recovers && !(presented.ReplacementIsLive && current.RevokedAt > DateTime.UtcNow - RecoveryWindow))
        {
            // A token that is finished came back: either the client or someone holding a copy
            // is replaying it, and the server cannot tell which. Ending the family stops both.
            await refreshTokenRepository.RevokeFamilyAsync(current);

            return null;
        }

        var (raw, replacement) = Create(current.UserId, current.FamilyId);

        // The token was used but nobody used its replacement, so the answer that carried it was
        // probably lost. Only its hash is stored, so it cannot be sent again: another takes its
        // place. Whoever does hold it ends the family by presenting it.
        var saved = recovers
            ? await refreshTokenRepository.TryReplaceUnusedAsync(current, replacement)
            : await refreshTokenRepository.TryRotateAsync(current, replacement);

        if (!saved)
        {
            // Another request changed the family first. This may be the one the client gave up
            // on, and acting on it would revoke the token the client has just been given.
            throw new RefreshOvertakenException();
        }

        if (recovers)
        {
            logger.LogInformation(
                "Reissued the unused refresh token of user {UserId} in family {FamilyId}, first issued at {RotatedAt}",
                current.UserId, current.FamilyId, current.RevokedAt);
        }

        return new TokenPair(tokenIssuer.Issue(current.User), raw);
    }

    public async Task RevokeFamilyAsync(string rawToken)
    {
        var presented = await refreshTokenRepository.GetByHashAsync(Hash(rawToken));

        if (presented is not null)
        {
            await refreshTokenRepository.RevokeFamilyAsync(presented.Token);
        }
    }

    private (string raw, RefreshToken token) Create(int userId, Guid familyId)
    {
        var raw = Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(TokenBytes));
        var now = DateTime.UtcNow;

        return (raw, new RefreshToken
        {
            UserId = userId,
            FamilyId = familyId,
            TokenHash = Hash(raw),
            CreatedAt = now,
            // Sliding: every rotation starts the idle window again.
            ExpiresAt = now.AddDays(options.Value.RefreshTokenDays)
        });
    }

    /// Unsalted on purpose: the input is 32 random bytes, not a guessable secret, and the
    /// hash has to be deterministic to be looked up.
    private static string Hash(string raw) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(raw)));
}
