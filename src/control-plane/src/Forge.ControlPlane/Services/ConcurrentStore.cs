using System.Collections.Concurrent;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Atomic changes to the services' in-memory stores. Every service is a singleton that the portal, GraphQL and MCP
/// call at the same time, so a rule checked on one read and written on a later one breaks when another call gets
/// in between: a write-back can bring back a CELL deleted meanwhile, or undo a change made since the read.
/// </summary>
internal static class ConcurrentStore
{
    /// <summary>
    /// Replaces the value at <paramref name="key"/> with <paramref name="change"/> applied to the current value, and
    /// tries again if another writer changed it first. <paramref name="change"/> checks the rules and may throw; it can
    /// run more than once, so it must not have side effects. A key removed meanwhile is never added back.
    /// </summary>
    /// <exception cref="NotFoundException">The key isn't in the store.</exception>
    public static TValue Update<TKey, TValue>(
        this ConcurrentDictionary<TKey, TValue> store, TKey key, Func<TValue, TValue> change, string notFoundMessage)
        where TKey : notnull =>
        store.TryUpdateExisting(key, change, out var updated)
            ? updated
            : throw new NotFoundException(notFoundMessage);

    /// <summary>
    /// Like <see cref="Update{TKey, TValue}"/>, but returns <see langword="false"/> instead of throwing when the key
    /// isn't in the store.
    /// </summary>
    public static bool TryUpdateExisting<TKey, TValue>(
        this ConcurrentDictionary<TKey, TValue> store, TKey key, Func<TValue, TValue> change, out TValue updated)
        where TKey : notnull
    {
        while (store.TryGetValue(key, out var current))
        {
            updated = change(current);
            if (store.TryUpdate(key, updated, current))
            {
                return true;
            }
        }

        updated = default!;
        return false;
    }
}
