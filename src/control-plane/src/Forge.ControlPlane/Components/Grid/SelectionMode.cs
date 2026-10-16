using System.Diagnostics.CodeAnalysis;

namespace Forge.ControlPlane.Components.Grid;

/// <summary>Selection mode for ResourceGrid.</summary>
public enum SelectionMode
{
    None,
    [SuppressMessage("Naming", "CA1720:Identifier contains type name", Justification = "A selection count, as in Fluent UI's DataGrid; not System.Single.")]
    Single,
    Multiple
}
