using System.Text.Json;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Services;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// An optional argument sent as <c>null</c> (open item oi-null-optional-args). Leaving it out is fine, the tool uses its
/// default. But a model often fills in every parameter and sends <c>null</c> for the ones it has no value for, and for an
/// integer such as <c>limit</c> the SDK answered a generic "wrong type" that named no argument. The tool's input schema
/// says which arguments can't be null, so one rule covers every tool, present and future: a null for an optional argument
/// of a non-null type is refused by name, with the way out.
/// </summary>
public sealed class McpOptionalArgumentsTests
{
    private const string ListSchema = """{"type":"object","properties":{"status":{"type":["string","null"]},"limit":{"type":"integer","default":25},"cursor":{"type":["string","null"]}}}""";

    [Fact]
    public void ANullForAnOptionalArgumentOfANonNullType_IsRefused_NamingItAndTheWayOut()
    {
        var refusal = Assert.Throws<ArgumentException>(() => Refuse(ListSchema, """{"limit":null}"""));

        Assert.Equal("limit can't be null. Omit it to use its default.", ServiceErrors.MessageOf(refusal));
    }

    [Theory]
    [InlineData("string")]
    [InlineData("integer")]
    [InlineData("number")]
    [InlineData("boolean")]
    [InlineData("array")]
    [InlineData("object")]
    public void ANullForAnOptionalArgumentOfAnyNonNullType_IsRefused(string type)
    {
        var schema = """{"type":"object","properties":{"v":{"type":"TYPE"}}}""".Replace("TYPE", type, StringComparison.Ordinal);

        var refusal = Assert.Throws<ArgumentException>(() => Refuse(schema, """{"v":null}"""));

        Assert.Equal("v can't be null. Omit it to use its default.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void EveryNullOptionalArgument_IsNamedAtOnce_InOrdinalOrder()
    {
        const string schema = """{"type":"object","properties":{"b":{"type":"integer"},"a":{"type":"boolean"},"c":{"type":"string"}}}""";

        var refusal = Assert.Throws<ArgumentException>(() => Refuse(schema, """{"b":null,"c":null,"a":null}"""));

        Assert.Equal("a, b and c can't be null. Omit them to use their defaults.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void AnOptionalArgumentThatMayBeNull_MayBeNull()
    {
        Refuse(ListSchema, """{"status":null,"cursor":null}""");
    }

    [Fact]
    public void AnOptionalArgumentThatIsLeftOut_IsNotRefused()
    {
        Refuse(ListSchema, """{}""");
        McpArgumentGuard.RefuseNullOptionalArguments(new CallToolRequestParams { Name = "tool" }, Schema(ListSchema));
        McpArgumentGuard.RefuseNullOptionalArguments(null, Schema(ListSchema));
    }

    [Fact]
    public void AnOptionalArgumentThatHasAValue_IsNotRefused()
    {
        Refuse(ListSchema, """{"limit":10,"status":"Active"}""");
    }

    [Fact]
    public void ARequiredArgumentIsNotThisRulesBusiness()
    {
        // A required argument that is null is RequireArguments' to name ("is required"), not an optional one's hint.
        const string schema = """{"type":"object","properties":{"v":{"type":"string"}},"required":["v"]}""";

        Refuse(schema, """{"v":null}""");
    }

    [Theory]
    [InlineData("""{"type":"object","properties":{"v":{}}}""")] // no type
    [InlineData("""{"type":"object","properties":{"v":{"anyOf":[{"type":"string"},{"type":"null"}]}}}""")] // not a plain type
    [InlineData("""{"type":"object","properties":{}}""")] // not described at all
    [InlineData("""{"type":"object"}""")] // no properties
    [InlineData("""{"type":"object","properties":{"v":{"type":"null"}}}""")] // only null is allowed
    public void AnArgumentTheSchemaDoesNotPinDownAsNonNull_IsNotRefused(string schema)
    {
        Refuse(schema, """{"v":null}""");
    }

    [Fact]
    public void ASchemaThatIsNotAnObject_RefusesNothing_AndDoesNotCrash()
    {
        // tools/list always gives an object, but a missing or malformed schema must not turn a call into an exception.
        foreach (var schema in new[] { default, Schema("[]"), Schema("null"), Schema("\"x\""), Schema("5") })
        {
            McpArgumentGuard.RefuseNullOptionalArguments(CallWith("""{"v":null}"""), schema);
            McpArgumentGuard.RefuseNullOptionalArguments(null, schema);
        }
    }

    [Fact]
    public void ARequiredListThatIsNotAnArray_IsIgnored_NotCrashedOn()
    {
        Refuse("""{"type":"object","properties":{"v":{"type":["string","null"]}},"required":"v"}""", """{"v":null}""");
    }

    [Fact]
    public void ANonStringRequiredEntry_IsIgnored_NotCrashedOn()
    {
        var refusal = Assert.Throws<ArgumentException>(() =>
            Refuse("""{"type":"object","properties":{"v":{"type":"string"}},"required":[1,null,"x"]}""", """{"v":null}"""));

        Assert.Equal("v can't be null. Omit it to use its default.", ServiceErrors.MessageOf(refusal));
    }

    private static void Refuse(string schema, string argumentsJson) =>
        McpArgumentGuard.RefuseNullOptionalArguments(CallWith(argumentsJson), Schema(schema));

    private static JsonElement Schema(string json) => JsonDocument.Parse(json).RootElement.Clone();

    private static CallToolRequestParams CallWith(string argumentsJson) => new()
    {
        Name = "tool",
        Arguments = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(argumentsJson),
    };
}
