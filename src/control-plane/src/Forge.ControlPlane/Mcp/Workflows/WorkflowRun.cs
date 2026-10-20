using System.Diagnostics;
using System.Runtime.ExceptionServices;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// One execution of an MCP workflow, and what the six workflows share about running: the trace span and the clock,
/// the steps, the events published to <c>/ws/events</c>, the undos to run on failure, and the result returned. A
/// workflow starts a run, announces each step with <see cref="BeginAsync"/> and records how it ended with
/// <see cref="Record"/>, and finishes with <see cref="SucceedAsync(object, object?)"/> or, from its catch block,
/// <see cref="FailAsync"/>. A subscriber sees the same sequence from every workflow: a
/// <c>workflow-step-completed</c> event as each step starts (despite its name it is published when the step begins,
/// with a status of <c>running</c>), then one <c>workflow-completed</c> or <c>workflow-failed</c>.
/// </summary>
internal sealed class WorkflowRun : IDisposable
{
    private readonly ForgeEventHub _hub;
    private readonly ILogger _logger;
    private readonly Activity? _span;
    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private readonly List<WorkflowStepResult> _steps = [];
    private readonly Stack<Compensation>? _undos;

    /// <summary>Starts the run: its trace span and its clock.</summary>
    /// <param name="name">The workflow's tool name, such as <c>workflow_full_onboarding</c>; also the span's name and the event source.</param>
    /// <param name="hub">Where the events go.</param>
    /// <param name="logger">The workflow's logger.</param>
    /// <param name="undoesOnFailure">
    /// Whether the workflow registers undos (<see cref="Undo"/>) that a failure runs. Only then does the failed event
    /// carry <c>rollbackFailures</c>.
    /// </param>
    public WorkflowRun(string name, ForgeEventHub hub, ILogger logger, bool undoesOnFailure = false)
    {
        Name = name;
        _hub = hub;
        _logger = logger;
        _span = ForgeTelemetry.Workflows.StartActivity(name);
        _undos = undoesOnFailure ? new() : null;
    }

    /// <summary>The workflow's tool name.</summary>
    public string Name { get; }

    /// <summary>Adds a tag to the run's trace span, such as the incident being handled.</summary>
    public void Tag(string key, object? value) => _span?.SetTag(key, value);

    /// <summary>Announces that a step is starting, to every <c>/ws/events</c> subscriber.</summary>
    /// <param name="index">The step's position, from 1.</param>
    /// <param name="name">The step's name.</param>
    public Task BeginAsync(int index, string name) =>
        WorkflowSteps.BroadcastStepAsync(_hub, Name, index, name, WorkflowStepStatus.Running);

    /// <summary>Records how a step ended; it then counts towards <c>stepsCompleted</c> and is in the result.</summary>
    /// <param name="name">The step's name.</param>
    /// <param name="status">For example <c>completed</c>, <c>degraded</c> or <c>skipped</c>.</param>
    public void Record(string name, string status) => _steps.Add(new(name, status));

    /// <summary>Registers how to undo a step that changed something. A failure undoes them, newest first.</summary>
    /// <param name="description">What the undo does, for the log: for example <c>delete CELL cell-1234</c>.</param>
    /// <param name="undo">The undo itself.</param>
    /// <exception cref="InvalidOperationException">The run wasn't started with <c>undoesOnFailure</c>.</exception>
    public void Undo(string description, Func<CancellationToken, Task> undo)
    {
        if (_undos is null)
        {
            throw new InvalidOperationException($"{Name} registers no undos: start its run with undoesOnFailure.");
        }

        _undos.Push(new(description, undo));
    }

    /// <summary>Publishes <c>workflow-completed</c> with <paramref name="report"/> as its payload, and returns the succeeded result.</summary>
    /// <param name="report">What the workflow found or did; also what subscribers are told.</param>
    public Task<WorkflowResult> SucceedAsync(object report) => SucceedAsync(report, report);

    /// <summary>Publishes <c>workflow-completed</c> and returns the succeeded result.</summary>
    /// <param name="completed">The event's payload: a summary for subscribers.</param>
    /// <param name="report">The report in the result the caller gets, which can say more.</param>
    public async Task<WorkflowResult> SucceedAsync(object completed, object? report)
    {
        await PublishAsync("workflow-completed", completed);
        return WorkflowResult.Success(Name, _steps, report, _clock.ElapsedMilliseconds);
    }

    /// <summary>
    /// Reports a failure from the workflow's catch block: undoes what the workflow did, marks the span failed, logs
    /// the exception, publishes <c>workflow-failed</c> and returns the failed result. The caller gets a service's
    /// deliberate refusal with its own message and code, and anything else as a fixed message
    /// (<see cref="WorkflowSteps.DescribeFailure"/>). A cancellation is different: it is not a failure of the workflow,
    /// so after the undos it is thrown again, to reach the caller as a cancellation.
    /// </summary>
    /// <param name="exception">What went wrong.</param>
    /// <param name="context">
    /// More for the event's payload, such as the CELL being checked, listed between the code and the step count.
    /// </param>
    public async Task<WorkflowResult> FailAsync(Exception exception, params (string Key, object? Value)[] context)
    {
        var rollbackFailures = _undos is null ? 0 : await WorkflowSteps.RollBackAsync(_undos, _logger, Name);
        if (exception is OperationCanceledException)
        {
            ExceptionDispatchInfo.Capture(exception).Throw();
        }

        _span.RecordFailure(exception);
        var failure = WorkflowSteps.DescribeFailure(_logger, Name, exception);
        var payload = new Dictionary<string, object?>
        {
            ["error"] = failure.Message,
            ["errorCode"] = failure.Code,
        };
        foreach (var (key, value) in context)
        {
            payload[key] = value;
        }

        payload["stepsCompleted"] = _steps.Count;
        if (_undos is not null)
        {
            payload["rollbackFailures"] = rollbackFailures;
        }

        await PublishAsync("workflow-failed", payload);
        return WorkflowResult.Failed(Name, _steps, failure.Message, _clock.ElapsedMilliseconds, failure.Code);
    }

    /// <summary>Ends the run's trace span.</summary>
    public void Dispose() => _span?.Dispose();

    private Task PublishAsync(string type, object payload) =>
        _hub.BroadcastAsync(new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = type,
            Source = Name,
            Payload = payload,
        });
}
