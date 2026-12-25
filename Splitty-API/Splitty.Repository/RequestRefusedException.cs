namespace Splitty.Repository;

/// <summary>
/// The request cannot be carried out, and sending it again will not change that. The exception
/// middleware answers 400 with this message, so write it for the client. A plain
/// <see cref="InvalidOperationException"/> is a fault, because Entity Framework and .NET throw
/// that type too, and answers 500.
/// </summary>
public sealed class RequestRefusedException(string message) : InvalidOperationException(message);
