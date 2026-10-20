using System.Buffers.Text;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace Forge.ControlPlane.Mcp;

/// <summary>
/// Cuts a list into the pages an MCP tool returns (<see cref="McpPage{T}"/>), so no list tool answers with everything it
/// has. A tool checks what the caller asked for first (<see cref="Request"/>), so a bad <c>limit</c> or <c>cursor</c> is
/// refused before any service is read, then reads its list, puts it in the order it documents, and cuts it
/// (<see cref="McpPageRequest.Of"/>). The tool decides the order, because a page boundary only means something over a
/// stable order.
/// </summary>
/// <remarks>
/// <para>
/// A cursor is a position in that order, wrapped in an opaque token so a caller passes back what it was given and
/// doesn't compute one. The token also carries a fingerprint of the search it came from (the tool and its filters, see
/// <see cref="Scope"/>), because a position only means something in the list that made it: a cursor from
/// <c>cell_list</c> with no filter, passed to <c>cell_list</c> with <c>status=Failed</c>, would otherwise give an
/// arbitrary slice with no error. Such a cursor is refused, and so is a token that isn't one this class made, rather than
/// read as the first page, so an agent that garbles or mixes them learns so. A page size is not part of the search: the
/// limit may change between pages. If the list shrinks between two calls, a cursor past the new end answers an empty
/// last page and no error; if it grows, an item may be seen twice or missed, which a position cursor can't prevent and a
/// read-only list tool accepts.
/// </para>
/// <para>
/// The list is read whole and cut afterwards: the services hand back the full collection today, so this bounds what an
/// agent has to read, not what the service reads.
/// </para>
/// </remarks>
internal static class McpPaging
{
    /// <summary>How many items a page holds when the caller doesn't say.</summary>
    public const int DefaultLimit = 25;

    /// <summary>The most items a page may hold.</summary>
    public const int MaxLimit = 100;

    /// <summary>The description of a list tool's <c>limit</c> parameter; the tool adds its own default after it.</summary>
    public const string LimitDescription = "Most items to return in one page, from 1 to 100.";

    /// <summary>The description of a list tool's <c>cursor</c> parameter.</summary>
    public const string CursorDescription = "Where the previous page stopped: the nextCursor it returned. Omit for the first page.";

    // A token holds a version, a position and a fingerprint of the search, as "2:<position>:<fingerprint>", so a later
    // cursor format can be told from this one.
    private const string CursorVersion = "2:";

    private const char CursorSeparator = ':';

    // Four bytes of a hash, as hex: enough to tell one search from another, which is all it is for.
    private const int FingerprintLength = 8;

    // The longest token this class makes (a version, ten digits, a separator and a fingerprint is 21 bytes, so 28
    // characters). Anything longer isn't one of ours.
    private const int MaxCursorLength = 32;

    // Between the tool's name and its filters, a character no tool name or filter value contains.
    private const char ScopeSeparator = '\u001f';

    /// <summary>
    /// Names the search a cursor belongs to: the tool and the filters it was given, not the page size. A filter is
    /// compared without regard to case or surrounding space, and an omitted one is the same as an empty one.
    /// </summary>
    /// <param name="tool">The tool's name.</param>
    /// <param name="filters">The values of the tool's filter parameters, in a fixed order; none for a tool without filters.</param>
    public static string Scope(string tool, params string?[] filters) =>
        string.Join(ScopeSeparator, filters.Select(filter => filter?.Trim().ToUpperInvariant() ?? string.Empty).Prepend(tool));

    /// <summary>Checks the page a caller asked for.</summary>
    /// <param name="limit">The most items to return, from 1 to <see cref="MaxLimit"/>.</param>
    /// <param name="cursor">The <see cref="McpPage{T}.NextCursor"/> of the previous page, or <see langword="null"/> for the first page.</param>
    /// <param name="scope">The search this page belongs to (<see cref="Scope"/>). Required, so a tool can't forget it.</param>
    /// <exception cref="ArgumentOutOfRangeException"><paramref name="limit"/> is outside 1 to <see cref="MaxLimit"/>.</exception>
    /// <exception cref="ArgumentException"><paramref name="cursor"/> isn't one this class made, or belongs to another search.</exception>
    public static McpPageRequest Request(int limit, string? cursor, string scope)
    {
        if (limit is < 1 or > MaxLimit)
        {
            throw new ArgumentOutOfRangeException(nameof(limit), limit, $"limit must be between 1 and {MaxLimit}.");
        }

        var fingerprint = Fingerprint(scope);
        return new McpPageRequest(limit, string.IsNullOrEmpty(cursor) ? 0 : Decode(cursor, fingerprint), fingerprint);
    }

    internal static string Fingerprint(string scope) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(scope)), 0, FingerprintLength / 2);

    internal static string Encode(int position, string fingerprint) =>
        Base64Url.EncodeToString(Encoding.UTF8.GetBytes(string.Create(CultureInfo.InvariantCulture, $"{CursorVersion}{position}{CursorSeparator}{fingerprint}")));

    private static int Decode(string cursor, string fingerprint)
    {
        if (cursor.Length <= MaxCursorLength && Base64Url.IsValid(cursor))
        {
            var text = Encoding.UTF8.GetString(Base64Url.DecodeFromChars(cursor));
            if (text.StartsWith(CursorVersion, StringComparison.Ordinal))
            {
                var parts = text[CursorVersion.Length..].Split(CursorSeparator);
                if (parts.Length == 2
                    && parts[1].Length == FingerprintLength
                    && int.TryParse(parts[0], NumberStyles.None, CultureInfo.InvariantCulture, out var position))
                {
                    return string.Equals(parts[1], fingerprint, StringComparison.Ordinal)
                        ? position
                        : throw new ArgumentException("cursor belongs to a different search. Leave cursor out to start again with these filters.", nameof(cursor));
                }
            }
        }

        throw new ArgumentException("cursor isn't valid. Pass the nextCursor of the previous page, or leave cursor out for the first page.", nameof(cursor));
    }
}

/// <summary>A page a caller asked for, once its <c>limit</c> and <c>cursor</c> have been checked. See <see cref="McpPaging.Request"/>.</summary>
/// <param name="Limit">The most items the page may hold.</param>
/// <param name="Start">The position of the page's first item in the list.</param>
/// <param name="Fingerprint">Identifies the search, so the next cursor is bound to it (<see cref="McpPaging.Scope"/>).</param>
internal readonly record struct McpPageRequest(int Limit, int Start, string Fingerprint)
{
    /// <summary>Returns the requested page of <paramref name="ordered"/>.</summary>
    /// <typeparam name="T">The item the list holds.</typeparam>
    /// <param name="ordered">Every item, in the order the tool documents.</param>
    /// <param name="whenEmpty">What to tell the caller when the page has no items: what was searched, and how to widen it.</param>
    /// <param name="note">An optional hint to give with a page that has items, such as a cap on how far back the list goes.</param>
    public McpPage<T> Of<T>(IEnumerable<T> ordered, string whenEmpty, string? note = null)
    {
        var all = ordered as IReadOnlyList<T> ?? ordered.ToList();
        var items = all.Skip(Start).Take(Limit).ToList();
        var end = Start + items.Count;
        var hasMore = end < all.Count;

        return new McpPage<T>(
            items,
            all.Count,
            Limit,
            hasMore,
            hasMore ? McpPaging.Encode(end, Fingerprint) : null,
            items.Count > 0 ? note : Start > 0 ? "There are no more items after this cursor." : whenEmpty);
    }
}
