namespace Forge.ControlPlane.Components;

/// <summary>Compact relative times for tables and chips. Callers pass the clock's "now" (TimeProvider).</summary>
public static class RelativeTime
{
    /// <summary>How long ago <paramref name="when"/> was at <paramref name="now"/>: <c>42m</c>, <c>5h</c>, <c>3d</c>.</summary>
    public static string Age(DateTimeOffset when, DateTimeOffset now) => Compact(now - when);

    /// <summary>Time left, as <c>42m</c>, <c>5h</c> or <c>3d</c>; <c>expired</c> once none is left.</summary>
    public static string Remaining(TimeSpan remaining) => remaining <= TimeSpan.Zero ? "expired" : Compact(remaining);

    private static string Compact(TimeSpan span) =>
        span.TotalHours < 1 ? $"{(int)span.TotalMinutes}m"
        : span.TotalDays < 1 ? $"{(int)span.TotalHours}h"
        : $"{(int)span.TotalDays}d";
}
