namespace Forge.ControlPlane.Mcp;

/// <summary>
/// One page of a list that an MCP tool returns. A list can grow without limit and an agent's context doesn't, so a
/// list tool never answers with the whole list: it answers with a page, says how many items there are in all, and hands
/// back a cursor for the next page.
/// </summary>
/// <typeparam name="T">The item the list holds.</typeparam>
/// <param name="Items">The items on this page, in the order the tool's description gives.</param>
/// <param name="Total">How many items the list holds in all (after any filter the caller gave), not only on this page.</param>
/// <param name="Limit">The most items a page may hold: the limit the caller asked for, or the default.</param>
/// <param name="HasMore">Whether another page follows this one.</param>
/// <param name="NextCursor">What to pass as <c>cursor</c> to get the next page. Absent on the last page.</param>
/// <param name="Message">
/// A hint about what the page shows when that isn't obvious from the items, such as why it is empty and how to widen the
/// search. Absent otherwise.
/// </param>
public sealed record McpPage<T>(
    IReadOnlyList<T> Items,
    int Total,
    int Limit,
    bool HasMore,
    string? NextCursor,
    string? Message);
