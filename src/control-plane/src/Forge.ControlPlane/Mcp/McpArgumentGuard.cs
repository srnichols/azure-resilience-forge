using System.Text.Json;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp;

/// <summary>
/// Refuses a tool call whose arguments are unusable, before any tool or service sees them. Three rules, all for every tool,
/// present and future:
/// <list type="bullet">
/// <item>An argument that is absurdly large. A name, an id or a reason is a few dozen characters, so an argument of
/// megabytes is a mistake or an attack, and without a limit it would be stored in memory and repeated in logs and error
/// messages.</item>
/// <item>A required argument that is missing or null when the tool's schema doesn't allow null. A model with no value for
/// an id often sends <c>null</c>, which the SDK lets through, and the service would use it as a dictionary key.</item>
/// <item>An optional argument that is null when the tool's schema doesn't allow null. Leaving it out is fine, the tool
/// uses its default, but the SDK answers a <c>null</c> for, say, an integer with a generic "wrong type" that names no
/// argument.</item>
/// </list>
/// The services check what each value means (a known region, an existing customer).
/// </summary>
/// <remarks>
/// The refusal is an <see cref="ArgumentException"/>, which <see cref="McpErrorFilter"/> turns into a
/// <c>VALIDATION</c> tool error, so this filter is registered after it (inside it).
/// </remarks>
internal static class McpArgumentGuard
{
    /// <summary>The longest text one argument may hold, in characters.</summary>
    public const int MaxTextLength = 16_384;

    /// <summary>The most items one list argument may hold.</summary>
    public const int MaxListLength = 100;

    /// <summary>The filter to register with <c>AddCallToolFilter</c>.</summary>
    public static McpRequestFilter<CallToolRequestParams, CallToolResult> Create() => next => (request, ct) =>
    {
        Check(request.Params);
        if (request.MatchedPrimitive is McpServerTool tool)
        {
            RequireArguments(request.Params, tool.ProtocolTool.InputSchema);
            RefuseNullOptionalArguments(request.Params, tool.ProtocolTool.InputSchema);
        }

        return next(request, ct);
    };

    /// <summary>
    /// Refuses a call that leaves out, or sends <c>null</c> for, an argument the tool requires and its schema doesn't let
    /// be null, naming every one that is missing. An argument the schema allows to be null (<c>["string","null"]</c>) is
    /// not this rule's concern even when the tool lists it as required, which it does for any parameter without a default.
    /// </summary>
    /// <param name="parameters">The call, or <see langword="null"/> when it has no parameters at all.</param>
    /// <param name="inputSchema">The tool's input schema, as <c>tools/list</c> gives it.</param>
    /// <exception cref="ArgumentException">A required argument is missing or null.</exception>
    internal static void RequireArguments(CallToolRequestParams? parameters, JsonElement inputSchema)
    {
        if (inputSchema.ValueKind != JsonValueKind.Object
            || !inputSchema.TryGetProperty("required", out var required)
            || required.ValueKind != JsonValueKind.Array)
        {
            return;
        }

        inputSchema.TryGetProperty("properties", out var properties);
        var missing = new List<string>();
        foreach (var entry in required.EnumerateArray())
        {
            if (entry.ValueKind != JsonValueKind.String || entry.GetString() is not { } name || AllowsNull(properties, name))
            {
                continue;
            }

            if (parameters?.Arguments is { } arguments && arguments.TryGetValue(name, out var value) && value.ValueKind != JsonValueKind.Null)
            {
                continue;
            }

            missing.Add(name);
        }

        if (missing.Count > 0)
        {
            throw new ArgumentException(ListOf(missing) + (missing.Count == 1 ? " is required." : " are required."));
        }
    }

    /// <summary>
    /// Refuses a call that sends <c>null</c> for an optional argument whose schema doesn't allow null, naming every one.
    /// Leaving an optional argument out is fine, the tool uses its default. An argument the schema allows to be null is
    /// not this rule's concern, and a required one is <see cref="RequireArguments"/>'s.
    /// </summary>
    /// <param name="parameters">The call, or <see langword="null"/> when it has no parameters at all.</param>
    /// <param name="inputSchema">The tool's input schema, as <c>tools/list</c> gives it.</param>
    /// <exception cref="ArgumentException">An optional argument is null and can't be.</exception>
    internal static void RefuseNullOptionalArguments(CallToolRequestParams? parameters, JsonElement inputSchema)
    {
        if (parameters?.Arguments is not { } arguments
            || inputSchema.ValueKind != JsonValueKind.Object
            || !inputSchema.TryGetProperty("properties", out var properties))
        {
            return;
        }

        var required = RequiredNames(inputSchema);
        var refused = arguments
            .Where(argument => argument.Value.ValueKind == JsonValueKind.Null && !required.Contains(argument.Key) && !AllowsNull(properties, argument.Key))
            .Select(argument => argument.Key)
            .Order(StringComparer.Ordinal)
            .ToList();

        if (refused.Count > 0)
        {
            throw new ArgumentException(ListOf(refused) + (refused.Count == 1
                ? " can't be null. Omit it to use its default."
                : " can't be null. Omit them to use their defaults."));
        }
    }

    private static HashSet<string> RequiredNames(JsonElement inputSchema)
    {
        var names = new HashSet<string>(StringComparer.Ordinal);
        if (inputSchema.TryGetProperty("required", out var required) && required.ValueKind == JsonValueKind.Array)
        {
            foreach (var entry in required.EnumerateArray().Where(entry => entry.ValueKind == JsonValueKind.String))
            {
                names.Add(entry.GetString()!);
            }
        }

        return names;
    }

    // Only a schema that says plainly the argument can't be null counts: one that says nothing (no type, or a union the
    // SDK doesn't generate today) is left to the SDK and the service, as before.
    private static bool AllowsNull(JsonElement properties, string name)
    {
        if (properties.ValueKind != JsonValueKind.Object
            || !properties.TryGetProperty(name, out var property)
            || property.ValueKind != JsonValueKind.Object
            || !property.TryGetProperty("type", out var type))
        {
            return true;
        }

        return type.ValueKind switch
        {
            JsonValueKind.String => type.GetString() == "null",
            JsonValueKind.Array => type.EnumerateArray().Any(kind => kind.ValueKind == JsonValueKind.String && kind.GetString() == "null"),
            _ => true,
        };
    }

    // "a", "a and b", "a, b and c".
    private static string ListOf(List<string> names) =>
        names.Count == 1 ? names[0] : $"{string.Join(", ", names.Take(names.Count - 1))} and {names[^1]}";

    /// <summary>Checks the arguments of one call.</summary>
    /// <exception cref="ArgumentException">An argument is longer than the limits above.</exception>
    internal static void Check(CallToolRequestParams? parameters)
    {
        if (parameters?.Arguments is not { } arguments)
        {
            return;
        }

        foreach (var (name, value) in arguments)
        {
            switch (value.ValueKind)
            {
                case JsonValueKind.String:
                    CheckText(parameters.Name, name, value);
                    break;

                case JsonValueKind.Array:
                    if (value.GetArrayLength() > MaxListLength)
                    {
                        throw new ArgumentException(FormattableString.Invariant(
                            $"The argument '{name}' of '{parameters.Name}' has too many items ({value.GetArrayLength():N0}; the most is {MaxListLength:N0})."));
                    }

                    foreach (var item in value.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.String))
                    {
                        CheckText(parameters.Name, name, item);
                    }

                    break;
            }
        }
    }

    private static void CheckText(string tool, string argument, JsonElement text)
    {
        var length = text.GetString()!.Length;
        if (length > MaxTextLength)
        {
            throw new ArgumentException(FormattableString.Invariant(
                $"The argument '{argument}' of '{tool}' is too long ({length:N0} characters; the most is {MaxTextLength:N0})."));
        }
    }
}
