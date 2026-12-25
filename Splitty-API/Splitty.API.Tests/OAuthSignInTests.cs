using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Splitty.Infrastructure;

namespace Splitty.API.Tests;

[Collection(nameof(ApiCollection))]
public sealed class OAuthSignInTests
{
    private static readonly JsonSerializerOptions Json = new() { PropertyNameCaseInsensitive = true };

    private readonly ApiFactory _factory;

    public OAuthSignInTests(ApiFactory factory)
    {
        _factory = factory;
    }

    [Fact]
    public async Task Verified_email_links_a_second_identity_to_one_user()
    {
        var email = Email();
        var client = ApiClient.Create(_factory);

        var first = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-first", email, emailVerified: true, "Ada"));
        first.EnsureSuccessStatusCode();
        var userId = (await first.Content.ReadFromJsonAsync<JsonElement>(Json))
            .GetProperty("user").GetProperty("id").GetInt32();

        // Same person, same verified address, a subject the API has never seen.
        var second = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-second", email, emailVerified: true, "Ada"));
        second.EnsureSuccessStatusCode();
        var linkedId = (await second.Content.ReadFromJsonAsync<JsonElement>(Json))
            .GetProperty("user").GetProperty("id").GetInt32();

        Assert.Equal(userId, linkedId);
        Assert.Equal(1, await CountUsersAsync(email));
        Assert.Equal(2, await CountAccountsAsync(userId));
    }

    /// The takeover case, and the reason the exchanger is a seam at all: an unverified
    /// address that happens to match an existing user must never reach that account.
    [Fact]
    public async Task Unverified_email_does_not_link_to_an_existing_user()
    {
        var email = Email();
        var client = ApiClient.Create(_factory);

        var first = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-owner", email, emailVerified: true, "Ada"));
        first.EnsureSuccessStatusCode();
        var userId = (await first.Content.ReadFromJsonAsync<JsonElement>(Json))
            .GetProperty("user").GetProperty("id").GetInt32();

        var attacker = await client.SignInResponseAsync(
            FakeGoogleTokenExchanger.Encode("sub-attacker", email, emailVerified: false, "Mallory"));

        await ErrorResponseAssertions.AssertErrorAsync(attacker, HttpStatusCode.BadRequest);

        // The attacker's subject must not exist at all: not against the victim, and not
        // against any other user either. Asserting only "did not return 200" would pass
        // even if the row had been written.
        Assert.Equal(0, await CountBySubjectAsync("sub-attacker"));
        Assert.Equal(1, await CountAccountsAsync(userId));
        Assert.Equal(1, await CountUsersAsync(email));
    }

    [Fact]
    public async Task Rejected_code_is_401_not_500()
    {
        var response = await ApiClient.Create(_factory)
            .SignInResponseAsync(FakeGoogleTokenExchanger.RejectedCode);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    /// Google supplies both, so the person signing up could not fix either. The name counts
    /// code points, like its column, and is not cut inside one.
    [Fact]
    public async Task Sign_up_shortens_a_name_too_long()
    {
        var name = string.Concat(Enumerable.Repeat("😀", 256));

        Assert.Equal(name[..^2], (await SignUpAsync(name)).GetProperty("name").GetString());
    }

    [Fact]
    public async Task Sign_up_drops_a_character_that_cannot_be_stored()
    {
        Assert.Equal("Ada", (await SignUpAsync("A\0da")).GetProperty("name").GetString());
    }

    [Theory]
    [InlineData(255, true)]
    [InlineData(256, false)]
    public async Task Sign_up_keeps_only_a_picture_that_fits(int length, bool kept)
    {
        var picture = "https://lh3.googleusercontent.com/".PadRight(length, 'a');

        var avatar = (await SignUpAsync("Ada", picture)).GetProperty("avatarUrl").GetString();

        if (kept) Assert.Equal(picture, avatar);
        else Assert.StartsWith("https://api.dicebear.com/", avatar);
    }

    /// The profile of someone who signs up with what Google sent, and signs in once more.
    private async Task<JsonElement> SignUpAsync(string name, string picture = "")
    {
        var client = ApiClient.Create(_factory);
        var (email, subject) = (Email(), Guid.NewGuid().ToString("N"));

        var user = await client.SignInAsync(email, name, subject, picture);
        Assert.Equal(user.Id, (await client.SignInAsync(email, name, subject, picture)).Id);

        var signedIn = ApiClient.Create(_factory, user.Token);
        return await signedIn.ReadJsonAsync(await signedIn.GetProfileAsync());
    }

    private static string Email() => $"{Guid.NewGuid():N}@splitty.test";

    private async Task<int> CountAccountsAsync(int userId)
    {
        using var scope = _factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ApplicationDbContext>();

        return await db.OAuthAccount.CountAsync(a => a.UserId == userId);
    }

    private async Task<int> CountBySubjectAsync(string subject)
    {
        using var scope = _factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ApplicationDbContext>();

        return await db.OAuthAccount.CountAsync(a => a.Subject == subject);
    }

    private async Task<int> CountUsersAsync(string email)
    {
        using var scope = _factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ApplicationDbContext>();

        return await db.User.CountAsync(u => u.Email == email);
    }
}
