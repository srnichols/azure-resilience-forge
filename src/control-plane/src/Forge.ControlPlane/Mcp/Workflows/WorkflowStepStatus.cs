namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// How a workflow step ended, as recorded in <see cref="WorkflowStepResult"/> and published to <c>/ws/events</c>. MCP
/// callers and subscribers read these strings, so the six workflows type them here once.
/// </summary>
public static class WorkflowStepStatus
{
    /// <summary>The step has started (the status of a <c>workflow-step-completed</c> event, which is published as a step begins).</summary>
    public const string Running = "running";

    /// <summary>The step did what it was for.</summary>
    public const string Completed = "completed";

    /// <summary>The step ran, but what it measured is below its bar (a health score under 80, or a stage with an unhealthy plugin).</summary>
    public const string Degraded = "degraded";

    /// <summary>The step ran and its check failed.</summary>
    public const string Failed = "failed";

    /// <summary>The step wasn't needed (the DR drill's chaos step for a profile without chaos).</summary>
    public const string Skipped = "skipped";

    /// <summary>The step was left out because the call was a dry run.</summary>
    public const string SkippedDryRun = "skipped-dry-run";

    /// <summary>Onboarding found the region full; the CELL then goes to the paired region.</summary>
    public const string RegionFull = "region-full";

    /// <summary>The drift check found no difference.</summary>
    public const string NoDrift = "no-drift";

    /// <summary>The incident response used the CELL the caller gave, instead of creating one.</summary>
    public const string ExistingCell = "existing-cell";
}
