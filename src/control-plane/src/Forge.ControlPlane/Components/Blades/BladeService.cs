using Microsoft.AspNetCore.Components;

namespace Forge.ControlPlane.Components.Blades;

/// <summary>
/// Default implementation of <see cref="IBladeService"/>.
/// Maintains a LIFO stack of blade panels with max depth 3.
/// </summary>
public sealed class BladeService : IBladeService
{
    private const int MaxDepth = 3;
    private readonly List<BladeEntry> _stack = [];

    public IReadOnlyList<BladeEntry> Stack => _stack.AsReadOnly();

    public event EventHandler? StackChanged;

    public Task PushAsync<TBlade>(object? parameters = null) where TBlade : ComponentBase
        => PushAsync(typeof(TBlade), parameters);

    public Task PushAsync(Type bladeType, object? parameters = null)
    {
        ArgumentNullException.ThrowIfNull(bladeType);

        if (_stack.Count >= MaxDepth)
        {
            _stack.RemoveAt(0);
        }

        var entry = new BladeEntry(
            Id: Guid.NewGuid().ToString("N")[..8],
            BladeType: bladeType,
            Parameters: ExtractParameters(parameters));

        _stack.Add(entry);
        StackChanged?.Invoke(this, EventArgs.Empty);
        return Task.CompletedTask;
    }

    public Task PopAsync(object? result = null)
    {
        if (_stack.Count > 0)
        {
            _stack.RemoveAt(_stack.Count - 1);
            StackChanged?.Invoke(this, EventArgs.Empty);
        }
        return Task.CompletedTask;
    }

    public Task PopAllAsync()
    {
        if (_stack.Count > 0)
        {
            _stack.Clear();
            StackChanged?.Invoke(this, EventArgs.Empty);
        }
        return Task.CompletedTask;
    }

    private static Dictionary<string, object?> ExtractParameters(object? parameters)
    {
        if (parameters is null)
            return [];

        if (parameters is IDictionary<string, object?> dict)
            return new Dictionary<string, object?>(dict);

        // Reflect anonymous object properties into a parameter dictionary.
        return parameters.GetType()
            .GetProperties()
            .ToDictionary(p => p.Name, p => p.GetValue(parameters));
    }
}
