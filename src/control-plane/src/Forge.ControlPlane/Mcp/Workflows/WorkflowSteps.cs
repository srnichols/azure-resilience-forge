using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>Undoes one completed workflow step, such as deleting a CELL the workflow created.</summary>
/// <param name="Description">What the undo does, for the log: for example <c>delete CELL cell-1234</c>.</param>
/// <param name="Undo">The undo itself.</param>
internal sealed record Compensation(string Description, Func<CancellationToken, Task> Undo);

/// <summary>Step events and rollback shared by the MCP workflows.</summary>
internal static partial class WorkflowSteps
{
    /// <summary>Publishes a step's progress to the event hub as <c>workflow-step-completed</c>.</summary>
    public static Task BroadcastStepAsync(ForgeEventHub hub, string workflow, int step, string name, string status) =>
        hub.BroadcastAsync(new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "workflow-step-completed",
            Source = workflow,
            Payload = new { workflowName = workflow, stepIndex = step, stepName = name, status },
        });

    /// <summary>
    /// Undoes the completed steps, newest first. Undos run with <see cref="CancellationToken.None"/>, so a
    /// cancelled workflow still cleans up, and an undo that fails is logged while the rest still run.
    /// </summary>
    /// <returns>How many undos failed.</returns>
    public static async Task<int> RollBackAsync(Stack<Compensation> compensations, ILogger logger, string workflow)
    {
        var failures = 0;
        while (compensations.TryPop(out var compensation))
        {
            if (!await TryUndoAsync(compensation, logger, workflow))
            {
                failures++;
            }
        }

        return failures;
    }

    /// <summary>Runs one undo, logging it and returning false if it fails.</summary>
    public static async Task<bool> TryUndoAsync(Compensation compensation, ILogger logger, string workflow)
    {
        try
        {
            await compensation.Undo(CancellationToken.None);
            return true;
        }
        catch (Exception ex)
        {
            LogUndoFailed(logger, workflow, compensation.Description, ex);
            return false;
        }
    }

    /// <summary>
    /// What a workflow tells its caller, and every <c>/ws/events</c> subscriber, about a failure: a service's
    /// deliberate refusal with its own message and code, and for anything else a message that says nothing about the
    /// cause (an exception's text can carry endpoints and other internals). The exception is logged either way.
    /// </summary>
    public static ServiceError DescribeFailure(ILogger logger, string workflow, Exception exception)
    {
        var error = ServiceErrors.Describe(exception);
        if (error.IsRefusal)
        {
            LogRefused(logger, workflow, error.Code, exception);
        }
        else
        {
            LogFailed(logger, workflow, exception);
        }

        return error;
    }

    [LoggerMessage(Level = LogLevel.Warning, Message = "{Workflow}: rollback step '{Compensation}' failed; it may need cleaning up by hand")]
    private static partial void LogUndoFailed(ILogger logger, string workflow, string compensation, Exception exception);

    // The workflow's rules refused the request: a client error, so a warning.
    [LoggerMessage(Level = LogLevel.Warning, Message = "{Workflow}: refused with {Code}")]
    private static partial void LogRefused(ILogger logger, string workflow, string code, Exception exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "{Workflow}: failed unexpectedly")]
    private static partial void LogFailed(ILogger logger, string workflow, Exception exception);
}
