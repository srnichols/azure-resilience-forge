using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.GraphQL.Types;

/// <summary>
/// Type extension for <see cref="Operation"/> — adds computed fields
/// for duration and status checks.
/// </summary>
[ExtendObjectType(typeof(Operation))]
public class OperationTypeExtension
{
    /// <summary>Whether the operation is still in progress.</summary>
    public bool GetIsRunning([Parent] Operation operation)
        => operation.Status is OperationStatus.Pending or OperationStatus.InProgress;

    /// <summary>Human-readable duration string.</summary>
    public string? GetDurationDisplay([Parent] Operation operation)
        => operation.DurationMs switch
        {
            null => null,
            < 1000 => $"{operation.DurationMs}ms",
            < 60_000 => $"{operation.DurationMs / 1000.0:F1}s",
            _ => $"{operation.DurationMs / 60_000.0:F1}min"
        };
}
