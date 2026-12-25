namespace Splitty.Domain.Entities;

/// <summary>
/// The longest text each column holds, in Unicode code points, which is what Postgres counts.
/// The database schema and the services that refuse longer text both read these.
/// </summary>
public static class TextLimits
{
    public const int GroupName = 100;
    public const int GroupDescription = 500;
    /// Also a recurring expense's, which is copied to and from its expenses.
    public const int ExpenseDescription = 500;
    public const int UserName = 255;
    public const int AvatarUrl = 255;
    public const int TimeZone = 64;
}
