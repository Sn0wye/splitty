using Microsoft.EntityFrameworkCore;
using Npgsql;

namespace Splitty.Repository;

internal static class DbUpdateExceptionExtensions
{
    private const string UniqueViolation = "23505";

    /// True when the save failed on a unique index or constraint, not on something else.
    public static bool IsUniqueViolation(this DbUpdateException exception)
    {
        return exception.InnerException is PostgresException { SqlState: UniqueViolation };
    }

    /// <summary>
    /// True when another write got in between this one's read and its save, and nothing of this
    /// one was kept. A row it changes has moved or is gone; one that its new rows point at is gone,
    /// which Postgres may notice first; or each held rows the other needed and Postgres ended this
    /// one. Entity Framework wraps a deadlock once more than the others.
    /// </summary>
    public static bool IsLostRace(this Exception exception)
    {
        for (Exception? ex = exception; ex is not null; ex = ex.InnerException)
        {
            if (ex is DbUpdateConcurrencyException or PostgresException
                {
                    SqlState: PostgresErrorCodes.ForeignKeyViolation or PostgresErrorCodes.DeadlockDetected
                })
            {
                return true;
            }
        }

        return false;
    }
}
