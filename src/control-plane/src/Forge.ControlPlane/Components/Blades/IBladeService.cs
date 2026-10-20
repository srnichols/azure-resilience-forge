using Microsoft.AspNetCore.Components;

namespace Forge.ControlPlane.Components.Blades;

/// <summary>
/// Manages a stack of blade panels in the Azure Portal style.
/// Max stack depth is 3 (D3). URL state is synced via query params.
/// </summary>
public interface IBladeService
{
    /// <summary>Pushes a new blade onto the stack.</summary>
    Task PushAsync<TBlade>(object? parameters = null) where TBlade : ComponentBase;

    /// <summary>Pushes a blade by type onto the stack.</summary>
    Task PushAsync(Type bladeType, object? parameters = null);

    /// <summary>Pops the topmost blade, optionally returning a result.</summary>
    Task PopAsync(object? result = null);

    /// <summary>Pops all blades from the stack.</summary>
    Task PopAllAsync();

    /// <summary>Current blade stack (bottom to top).</summary>
    IReadOnlyList<BladeEntry> Stack { get; }

    /// <summary>Raised when the stack changes (push, pop, or clear).</summary>
    event EventHandler StackChanged;
}

/// <summary>Represents a blade on the stack.</summary>
public sealed record BladeEntry(
    string Id,
    Type BladeType,
    IDictionary<string, object?> Parameters);
