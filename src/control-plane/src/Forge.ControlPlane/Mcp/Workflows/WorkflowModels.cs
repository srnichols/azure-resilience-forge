using System.Text.Json.Serialization;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>Result of a single step within a workflow execution.</summary>
public record WorkflowStepResult(string StepName, string Status, long? DurationMs = null);

/// <summary>Aggregate result of a multi-step MCP workflow execution.</summary>
public record WorkflowResult
{
    public required string WorkflowName { get; init; }
    public required string Status { get; init; }
    public required IReadOnlyList<WorkflowStepResult> Steps { get; init; }
    public long TotalDurationMs { get; init; }
    public string? ErrorMessage { get; init; }

    /// <summary>
    /// A stable code for the failure (<c>NOT_FOUND</c>, <c>VALIDATION</c>, <c>CONFLICT</c>, <c>BUSINESS_RULE</c>,
    /// <c>UNAVAILABLE</c> or <c>INTERNAL_ERROR</c>), set when the workflow failed.
    /// </summary>
    public string? ErrorCode { get; init; }
    public object? Report { get; init; }

    public static WorkflowResult Success(
        string workflowName,
        List<WorkflowStepResult> steps,
        object? report = null,
        long totalDurationMs = 0) => new()
        {
            WorkflowName = workflowName,
            Status = WorkflowStatus.Succeeded,
            Steps = steps.AsReadOnly(),
            Report = report,
            TotalDurationMs = totalDurationMs
        };

    public static WorkflowResult Failed(
        string workflowName,
        List<WorkflowStepResult> steps,
        string errorMessage,
        long totalDurationMs = 0,
        string? errorCode = null) => new()
        {
            WorkflowName = workflowName,
            Status = WorkflowStatus.Failed,
            Steps = steps.AsReadOnly(),
            ErrorMessage = errorMessage,
            ErrorCode = errorCode,
            TotalDurationMs = totalDurationMs
        };
}
