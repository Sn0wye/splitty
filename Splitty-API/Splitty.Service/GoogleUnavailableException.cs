namespace Splitty.Service;

/// <summary>
/// Google could not be reached, or failed, so the sign-in was neither accepted nor refused. The
/// exception middleware answers 503, as it does when the database is unreachable.
/// </summary>
public sealed class GoogleUnavailableException(Exception innerException)
    : Exception("Google could not be reached or failed.", innerException);
