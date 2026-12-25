using Splitty.DTO.Response;

namespace Splitty.Service;

/// <summary>
/// A refusal a client must tell apart from others with the same status, so it carries an
/// <see cref="ErrorCode"/> and whatever the client needs to act on it without another read.
/// The exception middleware turns it into an <see cref="ErrorResponse"/>.
/// </summary>
public sealed class RefusalException(int statusCode, ErrorCode code, string message) : Exception(message)
{
    public int StatusCode { get; } = statusCode;
    public ErrorCode Code { get; } = code;

    /// The row as it is now, for <see cref="ErrorCode.VersionConflict"/>. Null when it was deleted.
    public ExpenseResponse? Expense { get; init; }

    /// The current cap, for <see cref="ErrorCode.SettlementExceedsCap"/>.
    public decimal? Cap { get; init; }

    public static RefusalException CurrencyChanged(Domain.Entities.Currency current) =>
        new(409, ErrorCode.CurrencyChanged,
            $"The group's currency is now {current}. Amounts are not converted, so check them before saving again.");

    public static RefusalException RepeatStartsTooEarly(string message) =>
        new(400, ErrorCode.RepeatStartsTooEarly, message);

    public static RefusalException VersionConflict(ExpenseResponse current) =>
        new(409, ErrorCode.VersionConflict, "Someone else changed this since it was opened.")
        {
            Expense = current
        };

    /// <summary>
    /// For a create whose row was made and then deleted. The app takes a version conflict for a
    /// row it cannot find to mean that someone deleted it, and offers to save it as new.
    /// </summary>
    public static RefusalException Deleted() =>
        new(409, ErrorCode.VersionConflict, "This was already saved, and someone has deleted it since.");
}
