namespace Forge.ControlPlane.Models;

/// <summary>
/// How serious an agent audit entry or a live-feed event is. The Agents pages' filter, the severity badges and the
/// live feed all use these, so a severity typed in one place can't differ from the others.
/// </summary>
public static class EventSeverity
{
    /// <summary>Routine.</summary>
    public const string Info = "info";

    /// <summary>Worth a look.</summary>
    public const string Warning = "warning";

    /// <summary>Something failed.</summary>
    public const string Error = "error";

    /// <summary>Needs attention now.</summary>
    public const string Critical = "critical";

    /// <summary>Every severity, least serious first.</summary>
    public static IReadOnlyList<string> All { get; } = [Info, Warning, Error, Critical];
}
