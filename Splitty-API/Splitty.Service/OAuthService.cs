using Splitty.Domain.Entities;
using Splitty.Repository;
using Splitty.Repository.Interfaces;
using Splitty.Service.Interfaces;

namespace Splitty.Service;

public class OAuthService(
    IGoogleTokenExchanger tokenExchanger,
    IUserRepository userRepository,
    IOAuthAccountRepository oauthAccountRepository,
    IJwtTokenIssuer tokenIssuer,
    IRefreshTokenService refreshTokenService
) : IOAuthService
{
    public async Task<(User user, string token, string refreshToken)> SignInWithGoogleAsync(
        string authCode,
        CancellationToken cancellationToken = default)
    {
        var identity = await tokenExchanger.ExchangeAsync(authCode, cancellationToken);

        var user = await ResolveUserAsync(identity);

        return (user, tokenIssuer.Issue(user), await refreshTokenService.IssueAsync(user));
    }

    private async Task<User> ResolveUserAsync(GoogleIdentity identity)
    {
        // The subject is the identity, not the email. A returning user is found here
        // even if they changed their Google address since last time.
        var existingAccount = await oauthAccountRepository.GetByProviderSubjectAsync(
            OAuthProvider.Google, identity.Subject);

        if (existingAccount is not null)
        {
            return await ReactivateAsync(existingAccount.User);
        }

        var byEmail = await userRepository.GetByEmailAsync(identity.Email);

        if (byEmail is not null)
        {
            // Linking on email is only safe when the provider says the address is
            // verified. Without that check, anyone who can set an unverified address to
            // a known user's email takes over that account.
            if (!identity.EmailVerified)
            {
                throw new RequestRefusedException(
                    "This email is already registered and Google has not verified it for this account.");
            }

            await LinkAsync(byEmail.Id, identity);

            return await ReactivateAsync(byEmail);
        }

        var user = new User
        {
            // Never refused: whoever is signing up cannot change what Google sent.
            Name = TextLength.Fit(identity.Name, TextLimits.UserName),
            Email = identity.Email,
            // Set once, at creation. Never refreshed on later sign-ins, or an in-app
            // rename would silently revert to whatever Google holds. Part of a URL shows no
            // picture, so one too long is dropped for the generated avatar.
            AvatarUrl = identity.Picture.Length <= TextLimits.AvatarUrl ? identity.Picture : string.Empty
        };

        await userRepository.CreateAsync(user);
        await LinkAsync(user.Id, identity);

        return user;
    }

    /// Signing in is how a deactivated user comes back, with everything as they left it.
    private async Task<User> ReactivateAsync(User user)
    {
        if (user.DeactivatedAt is null)
        {
            return user;
        }

        user.DeactivatedAt = null;
        user.UpdatedAt = DateTime.UtcNow;
        await userRepository.UpdateAsync(user);

        return user;
    }

    private Task LinkAsync(int userId, GoogleIdentity identity) =>
        oauthAccountRepository.CreateAsync(new OAuthAccount
        {
            UserId = userId,
            Provider = OAuthProvider.Google,
            Subject = identity.Subject,
            Email = identity.Email
        });
}
