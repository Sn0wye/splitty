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
        // Valid in JSON, and the one character Postgres text cannot hold.
        if (text is not null && text.Contains('\0'))
        {
            throw new ArgumentException($"{field} contains a character that cannot be stored.");
        }

        if (text is not null && text.EnumerateRunes().Count() > limit)
        {
            throw new ArgumentException($"{field} cannot exceed {limit} characters.");
        }
    }

    /// <summary>
    /// What <see cref="Ensure"/> would accept of <paramref name="text"/>, for text the person
    /// sending it did not write and could not fix.
    /// </summary>
    public static string Fit(string text, int limit) =>
        string.Concat(text.EnumerateRunes().Where(rune => rune.Value != 0).Take(limit));
}
