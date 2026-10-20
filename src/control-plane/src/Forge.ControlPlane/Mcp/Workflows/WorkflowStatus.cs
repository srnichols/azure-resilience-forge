namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>How a whole workflow ended, as in <see cref="WorkflowResult.Status"/>.</summary>
public static class WorkflowStatus
{
    /// <summary>It ran to the end.</summary>
    public const string Succeeded = "succeeded";

    /// <summary>It stopped on a failure; <see cref="WorkflowResult.ErrorCode"/> says why.</summary>
    public const string Failed = "failed";
}
