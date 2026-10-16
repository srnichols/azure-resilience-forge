using System.Text.Json;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// What an agent is told when it calls a tool without a value it must give (open item oi-null-id-guards), through the
/// real MCP endpoint. A model with no value for an id often sends <c>null</c>, which the SDK let through to the service:
/// the answer was "key is required", the name of a dictionary's parameter, or, for an argument the service never checks,
/// a generic "An error occurred". Now every tool, found by asking the server, refuses a null or a missing required
/// argument that its schema doesn't allow to be null, and says which. A null for an optional argument of a non-null type
/// is refused the same way, with the way out (open item oi-null-optional-args). A tool added later is covered without a
/// test of its own.
/// </summary>
public sealed class McpNullArgumentTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task EveryToolRefusesANullForEachRequiredArgumentItsSchemaDoesNotAllowToBeNull()
    {
        var checkedPairs = 0;
        foreach (var tool in await ToolsAsync())
        {
            foreach (var argument in tool.NonNullRequired)
            {
                var arguments = tool.Placeholders();
                arguments[argument] = null;

                var text = await CallFailingAsync(tool.Name, arguments);

                Assert.Equal($"VALIDATION: {argument} is required.", text);
                checkedPairs++;
            }
        }

        // A guard that looked at nothing would pass too, so the walk has to have found the arguments there are.
        Assert.True(checkedPairs >= 60, $"Only {checkedPairs} (tool, argument) pairs were found: the schemas are no longer read the way the test expects.");
    }

    [Fact]
    public async Task EveryToolRefusesACallThatLeavesOutEveryRequiredArgument_NamingThemAll()
    {
        var checkedTools = 0;
        foreach (var tool in (await ToolsAsync()).Where(t => t.NonNullRequired.Count > 0))
        {
            var text = await CallFailingAsync(tool.Name, []);

            Assert.Equal($"VALIDATION: {Names(tool.NonNullRequired)} {(tool.NonNullRequired.Count == 1 ? "is" : "are")} required.", text);
            checkedTools++;
        }

        Assert.True(checkedTools >= 30, $"Only {checkedTools} tools with a required argument were found.");
    }

    [Fact]
    public async Task AnArgumentThatMayBeNull_IsNotRefusedForBeingNull()
    {
        var response = await demo.Client.CallToolAsync("cell_list", new Dictionary<string, object?> { ["status"] = null, ["cursor"] = null }, cancellationToken: Ct);

        Assert.NotEqual(true, response.IsError);
    }

    [Fact]
    public async Task EveryToolRefusesANullForEachOptionalArgumentItsSchemaDoesNotAllowToBeNull()
    {
        var checkedPairs = 0;
        foreach (var tool in await ToolsAsync())
        {
            foreach (var argument in tool.OptionalNonNull)
            {
                var arguments = tool.Placeholders();
                arguments[argument] = null;

                var text = await CallFailingAsync(tool.Name, arguments);

                Assert.Equal($"VALIDATION: {argument} can't be null. Omit it to use its default.", text);
                checkedPairs++;
            }
        }

        // Each of the seven list tools takes a limit; a guard that looked at nothing would pass too.
        Assert.True(checkedPairs >= 7, $"Only {checkedPairs} optional (tool, argument) pairs were found: the schemas are no longer read the way the test expects.");
    }

    [Fact]
    public async Task NoToolRequiresAnArgumentItsSchemaAllowsToBeNull()
    {
        // A parameter that accepts null but has no default ("string? notes") is listed as required, so a caller who leaves out
        // what the description calls optional is refused by the SDK, in words about its own dictionary. Give it "= null".
        foreach (var tool in await ToolsAsync())
        {
            var requiredButNullable = tool.Required.Except(tool.NonNullRequired).ToList();

            Assert.True(requiredButNullable.Count == 0, $"{tool.Name} requires {string.Join(", ", requiredButNullable)}, which accept null: give them '= null' in the tool's signature.");
        }
    }

    [Fact]
    public async Task AnOptionalNullableArgument_CanBeLeftOutOrSentAsNull()
    {
        // catalog_register_partner's "notes" had no default, so the schema required it although its description says optional.
        var tool = (await ToolsAsync()).Single(t => t.Name == "catalog_register_partner");
        Assert.DoesNotContain("notes", tool.Required);

        var leftOut = await demo.Client.CallToolAsync("catalog_register_partner", new Dictionary<string, object?>
        {
            ["name"] = "Left Out Notes Backup",
            ["tier"] = "standard",
            ["contactEmail"] = "ops@leftoutnotes.example",
        }, cancellationToken: Ct);
        var sentNull = await demo.Client.CallToolAsync("catalog_register_partner", new Dictionary<string, object?>
        {
            ["name"] = "Null Notes Backup",
            ["tier"] = "standard",
            ["contactEmail"] = "ops@nullnotes.example",
            ["notes"] = null,
        }, cancellationToken: Ct);

        Assert.NotEqual(true, leftOut.IsError);
        Assert.NotEqual(true, sentNull.IsError);
    }

    [Fact]
    public async Task ANullIdNoLongerReachesTheServicesDictionary()
    {
        // What the live QA of the paging change showed: a JSON null reached the plugin service, which used it as a key.
        var text = await CallFailingAsync("plugin_audit", new() { ["pluginId"] = null });

        Assert.Equal("VALIDATION: pluginId is required.", text);
        Assert.DoesNotContain("key", text, StringComparison.Ordinal);
    }

    private async Task<List<ToolSchema>> ToolsAsync() =>
        (await demo.Client.ListToolsAsync(cancellationToken: Ct)).Select(t => new ToolSchema(t.Name, t.ProtocolTool.InputSchema)).ToList();

    private async Task<string> CallFailingAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.True(response.IsError, $"{tool} should have refused {string.Join(", ", arguments.Select(a => $"{a.Key}={a.Value ?? "null"}"))}, and answered: {Text(response)}");
        return Text(response);
    }

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));

    // "a", "a and b", "a, b and c": how the refusal lists what is missing.
    private static string Names(List<string> names) =>
        names.Count == 1 ? names[0] : $"{string.Join(", ", names.Take(names.Count - 1))} and {names[^1]}";

    /// <summary>A tool's input schema, read for the arguments it requires.</summary>
    private sealed class ToolSchema
    {
        private readonly JsonElement _properties;

        public ToolSchema(string name, JsonElement schema)
        {
            Name = name;
            Required = schema.TryGetProperty("required", out var required) ? required.EnumerateArray().Select(r => r.GetString()!).ToList() : [];
            _properties = schema.TryGetProperty("properties", out var properties) ? properties : default;
            NonNullRequired = Required.Where(argument => !AllowsNull(argument)).ToList();
            OptionalNonNull = _properties.ValueKind == JsonValueKind.Object
                ? _properties.EnumerateObject().Select(property => property.Name).Where(argument => !Required.Contains(argument) && !AllowsNull(argument)).ToList()
                : [];
        }

        public string Name { get; }

        public List<string> Required { get; }

        /// <summary>The required arguments whose type, in the schema, is not one that allows null.</summary>
        public List<string> NonNullRequired { get; }

        /// <summary>The optional arguments whose type, in the schema, is not one that allows null.</summary>
        public List<string> OptionalNonNull { get; }

        /// <summary>A value of the right kind for every argument, so only the one the test blanks out is wrong.</summary>
        public Dictionary<string, object?> Placeholders()
        {
            var values = new Dictionary<string, object?>();
            foreach (var argument in Required)
            {
                values[argument] = KindOf(argument) switch
                {
                    "integer" => 1,
                    "number" => 1.5,
                    "boolean" => true,
                    "array" => new[] { "x" },
                    "object" => new Dictionary<string, object?>(),
                    _ => "x",
                };
            }

            return values;
        }

        private string KindOf(string argument)
        {
            var type = _properties.GetProperty(argument).GetProperty("type");
            return type.ValueKind == JsonValueKind.String ? type.GetString()! : type.EnumerateArray().First(t => t.GetString() != "null").GetString()!;
        }

        private bool AllowsNull(string argument)
        {
            var type = _properties.GetProperty(argument).GetProperty("type");
            return type.ValueKind == JsonValueKind.Array && type.EnumerateArray().Any(t => t.GetString() == "null");
        }
    }
}
