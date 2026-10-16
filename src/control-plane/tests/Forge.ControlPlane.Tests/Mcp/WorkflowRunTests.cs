using System.Text.Json;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Mcp.Workflows;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Events;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// <see cref="WorkflowRun"/>, the part the six MCP workflows share (Batch 10c-2 / clean-code finding CC-5): how a
/// failure is reported (the payload, the undos, the cancellation) and how a success is. The workflows' own event
/// sequences are pinned by <see cref="WorkflowEventStreamTests"/>.
/// </summary>
public sealed class WorkflowRunTests
{
    private static readonly string[] FailedPayloadWithUndos = ["error", "errorCode", "cellId", "deployedCount", "stepsCompleted", "rollbackFailures"];
    private static readonly string[] FailedPayloadWithoutUndos = ["error", "errorCode", "stepsCompleted"];

    private readonly ForgeEventHub _hub = TestEventHub.Create();
    private readonly List<TaskEvent> _events = [];
    private readonly RecordingLogger<WorkflowRunTests> _log = new();

    public WorkflowRunTests()
    {
        _hub.EventBroadcast += _events.Add;
    }

    private WorkflowRun NewRun(bool undoesOnFailure = false) => new("workflow_test", _hub, _log, undoesOnFailure);

    // ── failure ─────────────────────────────────────────────────────────────

    [Fact]
    public async Task AFailure_IsPublishedWithTheCodeTheContextAndTheCounts_InThatOrder()
    {
        using var run = NewRun(undoesOnFailure: true);
        await run.BeginAsync(1, "first");
        run.Record("first", "completed");
        await run.BeginAsync(2, "second");

        var result = await run.FailAsync(new NotFoundException("Thing 'x' not found."), ("cellId", "cell-1"), ("deployedCount", 2));

        var failed = Assert.Single(_events, e => e.Type == "workflow-failed");
        Assert.Equal("workflow_test", failed.Source);
        var payload = JsonSerializer.SerializeToElement(failed.Payload);
        Assert.Equal(FailedPayloadWithUndos, payload.EnumerateObject().Select(p => p.Name));
        Assert.Equal("Thing 'x' not found.", payload.GetProperty("error").GetString());
        Assert.Equal("NOT_FOUND", payload.GetProperty("errorCode").GetString());
        Assert.Equal("cell-1", payload.GetProperty("cellId").GetString());
        Assert.Equal(2, payload.GetProperty("deployedCount").GetInt32());
        // The second step began but never finished, so only the first counts.
        Assert.Equal(1, payload.GetProperty("stepsCompleted").GetInt32());
        Assert.Equal(0, payload.GetProperty("rollbackFailures").GetInt32());

        Assert.Equal(("failed", "NOT_FOUND", "Thing 'x' not found."), (result.Status, result.ErrorCode, result.ErrorMessage));
        Assert.Equal("first", Assert.Single(result.Steps).StepName);
    }

    [Fact]
    public async Task AFailure_OfARunWithoutUndos_LeavesRollbackFailuresOut()
    {
        using var run = NewRun();

        await run.FailAsync(new InvalidOperationException("internal detail"));

        var payload = JsonSerializer.SerializeToElement(Assert.Single(_events, e => e.Type == "workflow-failed").Payload);
        Assert.Equal(FailedPayloadWithoutUndos, payload.EnumerateObject().Select(p => p.Name));
        Assert.Equal(ServiceErrors.UnexpectedMessage, payload.GetProperty("error").GetString());
    }

    [Fact]
    public async Task AFailure_UndoesNewestFirst_CountsTheUndosThatFail_AndStillRunsTheRest()
    {
        var ran = new List<string>();
        using var run = NewRun(undoesOnFailure: true);
        run.Undo("first", _ => { ran.Add("first"); return Task.CompletedTask; });
        run.Undo("second", _ => throw new InvalidOperationException("host unreachable"));
        run.Undo("third", _ => { ran.Add("third"); return Task.CompletedTask; });

        await run.FailAsync(new InvalidOperationException("step failed"));

        Assert.Equal(["third", "first"], ran);
        var payload = JsonSerializer.SerializeToElement(Assert.Single(_events, e => e.Type == "workflow-failed").Payload);
        Assert.Equal(1, payload.GetProperty("rollbackFailures").GetInt32());
        var warning = Assert.Single(_log.Entries, e => e.Level == LogLevel.Warning);
        Assert.Contains("second", warning.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ACancellation_UndoesWhatWasDone_ThenIsThrownAgainUnchanged_WithNothingPublished()
    {
        var undone = false;
        var cancellation = new OperationCanceledException("the caller gave up");
        using var run = NewRun(undoesOnFailure: true);
        run.Undo("delete the CELL", _ => { undone = true; return Task.CompletedTask; });

        var thrown = await Assert.ThrowsAsync<OperationCanceledException>(() => run.FailAsync(cancellation));

        Assert.Same(cancellation, thrown);
        Assert.True(undone);
        Assert.DoesNotContain(_events, e => e.Type == "workflow-failed");
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task ACancellation_OfARunWithoutUndos_IsThrownAgainToo()
    {
        var cancellation = new TaskCanceledException();
        using var run = NewRun();

        var thrown = await Assert.ThrowsAsync<TaskCanceledException>(() => run.FailAsync(cancellation));

        Assert.Same(cancellation, thrown);
        Assert.Empty(_events);
    }

    [Fact]
    public void RegisteringAnUndo_ForARunThatDoesntUndo_IsRefused()
    {
        using var run = NewRun(undoesOnFailure: false);

        var refusal = Assert.Throws<InvalidOperationException>(() => run.Undo("delete the CELL", _ => Task.CompletedTask));

        Assert.Contains("workflow_test", refusal.Message, StringComparison.Ordinal);
    }

    // ── success ─────────────────────────────────────────────────────────────

    [Fact]
    public async Task ASuccess_WithOneArgument_PublishesTheReport_AndReturnsIt()
    {
        using var run = NewRun();
        run.Record("only-step", "completed");
        var report = new { total = 3, message = "done" };

        var result = await run.SucceedAsync(report);

        var completed = Assert.Single(_events);
        Assert.Equal(("workflow-completed", "workflow_test"), (completed.Type, completed.Source));
        Assert.Same(report, completed.Payload);
        Assert.Equal("succeeded", result.Status);
        Assert.Same(report, result.Report);
        Assert.Equal("only-step", Assert.Single(result.Steps).StepName);
    }

    [Fact]
    public async Task ASuccess_WithTwoArguments_PublishesTheSummary_AndReturnsTheFullReport()
    {
        using var run = NewRun();
        var summary = new { total = 3 };
        var report = new { total = 3, details = "more than subscribers need" };

        var result = await run.SucceedAsync(summary, report);

        Assert.Same(summary, Assert.Single(_events).Payload);
        Assert.Same(report, result.Report);
    }

    [Fact]
    public async Task EachStepAnnouncedWithBegin_IsPublishedRunning_WithItsIndexAndName()
    {
        using var run = NewRun();

        await run.BeginAsync(3, "provision-cell");

        var step = Assert.Single(_events);
        Assert.Equal(("workflow-step-completed", "workflow_test"), (step.Type, step.Source));
        var payload = JsonSerializer.SerializeToElement(step.Payload);
        Assert.Equal("workflow_test", payload.GetProperty("workflowName").GetString());
        Assert.Equal(3, payload.GetProperty("stepIndex").GetInt32());
        Assert.Equal("provision-cell", payload.GetProperty("stepName").GetString());
        Assert.Equal("running", payload.GetProperty("status").GetString());
    }
}
