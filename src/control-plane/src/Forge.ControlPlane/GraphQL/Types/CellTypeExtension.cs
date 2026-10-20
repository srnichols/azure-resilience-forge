using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.GraphQL.Types;

/// <summary>
/// Type extension for <see cref="Cell"/> — configures field-level
/// authorization and schema metadata.
/// </summary>
[ExtendObjectType(typeof(Cell))]
public class CellTypeExtension
{
    /// <summary>Computed overall health percentage (0-100).</summary>
    public double? GetOverallHealth([Parent] Cell cell)
        => cell.HealthScore?.Overall;
}
