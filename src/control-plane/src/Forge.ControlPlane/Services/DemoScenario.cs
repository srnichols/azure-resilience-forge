using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// A demo scenario — a named, self-contained bundle of customers, CELLs,
/// operations, plugins, manifests, and clean-room sessions. Drives the
/// in-memory data stores during development and live demos.
/// </summary>
/// <remarks>
/// Scenarios are pure data — no business logic. Switching scenarios clears
/// and re-populates the in-memory services via the Seed* methods.
/// </remarks>
public sealed record DemoScenario
{
    /// <summary>Machine-readable identifier (kebab-case).</summary>
    public required string Id { get; init; }

    /// <summary>Human-readable name shown in the picker.</summary>
    public required string Name { get; init; }

    /// <summary>One-sentence narrative shown under the name in the picker.</summary>
    public required string Description { get; init; }

    public IReadOnlyList<Customer> Customers { get; init; } = [];
    public IReadOnlyList<Cell> Cells { get; init; } = [];
    public IReadOnlyList<Operation> Operations { get; init; } = [];
    public IReadOnlyList<PluginInstance> Plugins { get; init; } = [];
    public IReadOnlyList<Manifest> Manifests { get; init; } = [];
    public IReadOnlyList<CleanRoomSession> Sessions { get; init; } = [];
}
