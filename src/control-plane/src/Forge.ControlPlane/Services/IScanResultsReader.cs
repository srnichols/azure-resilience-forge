using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Reads recorded drills without exposing the source's transport or untrusted rows.</summary>
public interface IScanResultsReader
{
    string Source { get; }
    ScanResultsStatus GetStatus();
    Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default);
    Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default);
    Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default);

    /// <summary>
    /// The latest drills with their stage columns. A default member, so a reader that knows only the members above compiles and answers
    /// an empty list: only the workspace reader reads the stage columns, and the demo and unconfigured readers are not edited.
    /// </summary>
    /// <param name="query">The same query as <see cref="ListValidationsAsync"/>: an optional CELL and a limit.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<IReadOnlyList<RecordedStageDrill>> ListStageDrillsAsync(ScanResultsQuery query, CancellationToken ct = default) =>
        Task.FromResult<IReadOnlyList<RecordedStageDrill>>([]);

    /// <summary>One drill with its stage columns, or <see langword="null"/> when none is recorded or the default member answers.</summary>
    /// <param name="validationId">The validation id; one that fails the allow-list is never queried.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<RecordedStageDrill?> GetStageDrillAsync(string validationId, CancellationToken ct = default) =>
        Task.FromResult<RecordedStageDrill?>(null);
}
