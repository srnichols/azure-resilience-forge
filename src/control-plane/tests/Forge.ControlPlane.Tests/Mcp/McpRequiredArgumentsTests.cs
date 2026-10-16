using System.Text.Json;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Services;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// A tool's required arguments (open item oi-null-id-guards). The SDK refuses a call that leaves one out, in its own
/// words ("The arguments dictionary is missing a value for…"), but lets a JSON <c>null</c> through to the tool, and a
/// model that has no value for an id often sends exactly that. The service then used the null as a dictionary key and
/// answered "key is required", naming the dictionary's parameter, not the caller's. The tool's own input schema says
/// which arguments can't be null (<c>"type": "string"</c>, as against <c>["string","null"]</c>), so one rule covers every
/// tool, present and future: a required argument the schema doesn't let be null is refused when it is null or left out,
/// and every such argument that is missing is named at once.
/// </summary>
public sealed class McpRequiredArgumentsTests
{
    private const string CellGet = """{"type":"object","properties":{"cellId":{"type":"string"}},"required":["cellId"]}""";

    private const string CellCreate = """
        {"type":"object","properties":{
            "customerId":{"type":"string"},"region":{"type":"string"},"size":{"type":"string"},
            "note":{"type":["string","null"]}},
         "required":["customerId","region","size","note"]}
        """;

    [Fact]
    public void ARequiredArgumentThatIsNull_IsRefused_NamingIt()
    {
        var refusal = Assert.Throws<ArgumentException>(() => Require(CellGet, ("cellId", null)));

        Assert.Equal("cellId is required.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void ARequiredArgumentThatIsLeftOut_IsRefused_TheSameWay()
    {
        var refusal = Assert.Throws<ArgumentException>(() => Require(CellGet));

        Assert.Equal("cellId is required.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void ACallWithNoArgumentsAtAll_IsRefused_WhenSomethingIsRequired()
    {
        var refusal = Assert.Throws<ArgumentException>(() => McpArgumentGuard.RequireArguments(new CallToolRequestParams { Name = "cell_get" }, Schema(CellGet)));

        Assert.Equal("cellId is required.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void AMissingArgument_DoesNotNeedTheCallToHaveParameters()
    {
        Assert.Throws<ArgumentException>(() => McpArgumentGuard.RequireArguments(null, Schema(CellGet)));
    }

    [Theory]
    [InlineData("\"c1\"")]
    [InlineData("\"\"")] // blank is the service's to refuse, in the same words
    [InlineData("0")]
    [InlineData("false")]
    [InlineData("[]")]
    [InlineData("{}")]
    public void ARequiredArgumentThatHasAValue_Passes_WhateverItsKind(string json)
    {
        McpArgumentGuard.RequireArguments(Call(("cellId", JsonDocument.Parse(json).RootElement.Clone())), Schema(CellGet));
    }

    [Theory]
    [InlineData("""{"customerId":"c","region":"r","size":null}""", "size is required.")]
    [InlineData("""{"customerId":"c","size":"s"}""", "region is required.")]
    [InlineData("""{"customerId":"c"}""", "region and size are required.")]
    [InlineData("""{"size":null,"region":null,"customerId":null}""", "customerId, region and size are required.")]
    [InlineData("""{}""", "customerId, region and size are required.")]
    public void EveryMissingArgument_IsNamedAtOnce_InTheSchemasOrder(string arguments, string expected)
    {
        var refusal = Assert.Throws<ArgumentException>(() => McpArgumentGuard.RequireArguments(CallWith(arguments), Schema(CellCreate)));

        Assert.Equal(expected, ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void ARequiredArgumentThatMayBeNull_MayBeNull()
    {
        McpArgumentGuard.RequireArguments(CallWith("""{"customerId":"c","region":"r","size":"s","note":null}"""), Schema(CellCreate));
    }

    [Fact]
    public void ARequiredNullableArgumentThatIsLeftOut_IsLeftToTheSdk()
    {
        // The schema calls it required because the parameter has no default, but it can be null, so this rule has nothing to add.
        McpArgumentGuard.RequireArguments(CallWith("""{"customerId":"c","region":"r","size":"s"}"""), Schema(CellCreate));
    }

    [Theory]
    [InlineData("""{"type":"object","properties":{"status":{"type":["string","null"]},"limit":{"type":"integer","default":25}}}""")]
    [InlineData("""{"type":"object"}""")]
    [InlineData("""{"type":"object","properties":{},"required":[]}""")]
    [InlineData("""{}""")]
    public void ASchemaThatRequiresNothing_RefusesNothing_EvenForNullsAndAnEmptyCall(string schema)
    {
        McpArgumentGuard.RequireArguments(CallWith("""{"status":null,"limit":null}"""), Schema(schema));
        McpArgumentGuard.RequireArguments(new CallToolRequestParams { Name = "x" }, Schema(schema));
    }

    [Theory]
    [InlineData("""{"type":"object","properties":{"v":{}},"required":["v"]}""")] // no type
    [InlineData("""{"type":"object","properties":{"v":{"anyOf":[{"type":"string"},{"type":"null"}]}},"required":["v"]}""")] // not a plain type
    [InlineData("""{"type":"object","properties":{},"required":["v"]}""")] // not described at all
    [InlineData("""{"type":"object","required":["v"]}""")] // no properties
    [InlineData("""{"type":"object","properties":{"v":{"type":"null"}},"required":["v"]}""")] // only null is allowed
    public void AnArgumentTheSchemaDoesNotPinDownAsNonNull_IsNotRefused(string schema)
    {
        McpArgumentGuard.RequireArguments(CallWith("""{"v":null}"""), Schema(schema));
    }

    [Theory]
    [InlineData("string")]
    [InlineData("integer")]
    [InlineData("number")]
    [InlineData("boolean")]
    [InlineData("array")]
    [InlineData("object")]
    public void ANullForARequiredArgumentOfAnyNonNullType_IsRefused(string type)
    {
        var schema = """{"type":"object","properties":{"v":{"type":"TYPE"}},"required":["v"]}""".Replace("TYPE", type, StringComparison.Ordinal);

        var refusal = Assert.Throws<ArgumentException>(() => McpArgumentGuard.RequireArguments(CallWith("""{"v":null}"""), Schema(schema)));

        Assert.Equal("v is required.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void ANonStringRequiredEntry_IsIgnored_NotCrashedOn()
    {
        McpArgumentGuard.RequireArguments(CallWith("""{}"""), Schema("""{"type":"object","properties":{},"required":[1,null,"x"]}""").Clone());
    }

    [Fact]
    public void ASchemaThatIsNotAnObject_RefusesNothing_AndDoesNotCrash()
    {
        // tools/list always gives an object, but a missing or malformed schema must not turn a call into an exception.
        foreach (var schema in new[] { default, Schema("[]"), Schema("null"), Schema("\"x\""), Schema("5") })
        {
            McpArgumentGuard.RequireArguments(CallWith("""{"v":null}"""), schema);
            McpArgumentGuard.RequireArguments(null, schema);
        }
    }

    [Theory]
    [InlineData("5")]
    [InlineData("true")]
    [InlineData("{}")]
    [InlineData("null")]
    public void ATypeThatIsNeitherTextNorAList_IsNotRefused(string type)
    {
        var schema = """{"type":"object","properties":{"v":{"type":TYPE}},"required":["v"]}""".Replace("TYPE", type, StringComparison.Ordinal);

        McpArgumentGuard.RequireArguments(CallWith("""{"v":null}"""), Schema(schema));
    }

    private static void Require(string schema, params (string Name, JsonElement? Value)[] arguments) =>
        McpArgumentGuard.RequireArguments(Call(arguments.Select(a => (a.Name, a.Value ?? JsonDocument.Parse("null").RootElement.Clone())).ToArray()), Schema(schema));

    private static JsonElement Schema(string json) => JsonDocument.Parse(json).RootElement.Clone();

    private static CallToolRequestParams CallWith(string argumentsJson) => new()
    {
        Name = "tool",
        Arguments = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(argumentsJson),
    };

    private static CallToolRequestParams Call(params (string Name, JsonElement Value)[] arguments) => new()
    {
        Name = "tool",
        Arguments = arguments.ToDictionary(a => a.Name, a => a.Value),
    };
}
