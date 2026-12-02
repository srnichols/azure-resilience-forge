using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Branding;

/// <summary>
/// The portal's status colours, and the one place that decides which colour a status gets. A colour is a CSS design token
/// defined in <c>forge-portal.css</c>, so it follows the theme. A page puts the token on a badge
/// (<c>BackgroundColor="@StatusColors.ForPlugin(status)"</c>) instead of typing
/// <c>var(--status-…)</c>, so a status shown on two pages gets the same colour on both. A new status needs a colour
/// here: the tests list every member of each status set, so a new one fails until it has a decision, and
/// <c>NoHandTypedStatusColorsTests</c> keeps the token names out of the pages.
/// </summary>
public static class StatusColors
{
    /// <summary>It worked or is healthy: succeeded, healthy, attested, an active CELL.</summary>
    public const string Success = "var(--status-success)";

    /// <summary>It needs attention: degraded, activating, a Gold tier.</summary>
    public const string Warning = "var(--status-warning)";

    /// <summary>It failed.</summary>
    public const string Error = "var(--status-error)";

    /// <summary>It failed and is urgent: a critical event, a kill-switched agent.</summary>
    public const string Critical = "var(--status-critical)";

    /// <summary>It is in progress, or informational.</summary>
    public const string Info = "var(--status-info)";

    /// <summary>It has no state to report: pending, cancelled, decommissioned, an unknown value.</summary>
    public const string Neutral = "var(--status-neutral)";

    /// <summary>It is switched off.</summary>
    public const string Disabled = "var(--status-disabled)";

    /// <summary>A score of this or more is a success (DR confidence, health).</summary>
    public const double GoodScore = 90;

    /// <summary>A score of this or more, and under <see cref="GoodScore"/>, is a warning; a lower one is an error.</summary>
    public const double FairScore = 70;

    /// <summary>
    /// The colour of a score out of 100. A page whose scale is stricter or looser passes its own bounds, so the
    /// difference is visible where it is used.
    /// </summary>
    public static string ForScore(double score, double good = GoodScore, double fair = FairScore) =>
        score >= good ? Success : score >= fair ? Warning : Error;

    /// <summary>The colour of an outcome with two states: passed or failed.</summary>
    public static string ForPassFail(bool passed) => passed ? Success : Error;

    /// <summary>The colour of an event or audit severity (<see cref="EventSeverity"/>).</summary>
    public static string ForSeverity(string? severity) => severity switch
    {
        EventSeverity.Info => Info,
        EventSeverity.Warning => Warning,
        EventSeverity.Error => Error,
        EventSeverity.Critical => Critical,
        _ => Neutral,
    };

    /// <summary>The colour of an operation's status. Pending and cancelled have none to report.</summary>
    public static string ForOperation(OperationStatus status) => status switch
    {
        OperationStatus.Succeeded => Success,
        OperationStatus.Failed => Error,
        OperationStatus.InProgress => Info,
        _ => Neutral,
    };

    /// <summary>The colour of a recovery tier: Gold stands out, Silver is plain, Bronze is the informational colour.</summary>
    public static string ForRecoveryTier(RecoveryTier tier) => ForRecoveryTier(tier.ToString());

    /// <summary>The colour of a recovery tier by name (the wizard and the tier cards hold the name, not the enum).</summary>
    public static string ForRecoveryTier(string? tier) => tier switch
    {
        nameof(RecoveryTier.Gold) => Warning,
        nameof(RecoveryTier.Silver) => Neutral,
        _ => Info,
    };

    /// <summary>The colour of a plugin's status (<see cref="PluginStatus"/>).</summary>
    public static string ForPlugin(string? status) => status switch
    {
        PluginStatus.Healthy => Success,
        PluginStatus.Degraded => Warning,
        PluginStatus.Failed => Error,
        PluginStatus.Restarting => Info,
        _ => Neutral,
    };

    /// <summary>
    /// The colour of a clean-room session's status (<see cref="CleanRoomStatus"/>): one set for every page that shows
    /// one. A session that is attesting has no colour of its own yet, and ends up neutral.
    /// </summary>
    public static string ForCleanRoomSession(string? status) => status switch
    {
        CleanRoomStatus.Active => Info,
        CleanRoomStatus.Activating => Warning,
        CleanRoomStatus.Attested => Success,
        CleanRoomStatus.Completed => Neutral,
        CleanRoomStatus.AttestationFailed or CleanRoomStatus.Failed => Error,
        _ => Neutral,
    };

    /// <summary>The colour of a recoverability state.</summary>
    public static string ForRecoverability(string? state) => state switch
    {
        RecoverabilityStates.Proven => Success,
        RecoverabilityStates.Partial or RecoverabilityStates.NeverProven => Warning,
        RecoverabilityStates.Failing => Error,
        _ => Neutral,
    };

    /// <summary>The colour of a recorded score-comparison verdict.</summary>
    public static string ForScoreVerdict(string? verdict) => verdict switch
    {
        ScoreVerdicts.Met => Success,
        ScoreVerdicts.Missed => Error,
        _ => Neutral,
    };

    /// <summary>The colour of a CELL's status.</summary>
    public static string ForCell(CellStatus status) => status switch
    {
        CellStatus.Active => Success,
        CellStatus.Degraded => Warning,
        CellStatus.Failed => Error,
        CellStatus.Provisioning => Info,
        _ => Neutral,
    };
}
