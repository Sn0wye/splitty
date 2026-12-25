namespace Splitty.Service;

/// <summary>
/// Another request changed the refresh token's family while this one ran, so this one wrote
/// nothing. The exception middleware answers 503: the app signs the member out on a 401, and
/// sends the token again after a 5xx.
/// </summary>
public sealed class RefreshOvertakenException()
    : Exception("Another request refreshed or ended this sign-in first.");
