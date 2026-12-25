namespace Splitty.Service;

/// <summary>
/// Refuses text its column cannot hold, which would otherwise fail the save as a 500. Counted
/// in code points like Postgres does: <see cref="string.Length"/> counts most emoji twice and
/// would refuse text that fits.
/// </summary>
internal static class TextLength
{
    public static void Ensure(string? text, int limit, string field)
    {
        if (text is not null && text.EnumerateRunes().Count() > limit)
        {
            throw new ArgumentException($"{field} cannot exceed {limit} characters.");
        }
    }
}
