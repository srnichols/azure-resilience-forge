using System.Text.Json;
using Forge.ControlPlane.Mcp;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// The size limit on tool arguments (Batch 10b-3 / arch-review finding CR-2): an argument of megabytes is a mistake or
/// an attack, and would be stored in memory and repeated in logs and errors. The limit is generic, so it covers every
/// tool, including ones added later. The refusal is also tested through the real endpoint, in
/// <see cref="McpInputValidationTests"/>.
/// </summary>
public sealed class McpArgumentGuardTests
{
    [Fact]
    public void ACallWithoutArguments_Passes()
    {
        McpArgumentGuard.Check(new CallToolRequestParams { Name = "cell_list" });
        McpArgumentGuard.Check(null);
    }

    [Fact]
    public void Text_AtTheLimit_Passes_AndOneCharacterOver_IsRefused_NamingTheToolAndTheArgument()
    {
        McpArgumentGuard.Check(Call("customer_create", ("name", new string('n', McpArgumentGuard.MaxTextLength))));

        var refusal = Assert.Throws<ArgumentException>(() =>
            McpArgumentGuard.Check(Call("customer_create", ("name", new string('n', McpArgumentGuard.MaxTextLength + 1)))));

        Assert.Equal("The argument 'name' of 'customer_create' is too long (16,385 characters; the most is 16,384).", refusal.Message);
    }

    [Fact]
    public void AList_AtTheLimit_Passes_AndOneItemOver_IsRefused()
    {
        McpArgumentGuard.Check(Call("manifest_validate", ("points", Items(McpArgumentGuard.MaxListLength))));

        var refusal = Assert.Throws<ArgumentException>(() =>
            McpArgumentGuard.Check(Call("manifest_validate", ("points", Items(McpArgumentGuard.MaxListLength + 1)))));

        Assert.Equal("The argument 'points' of 'manifest_validate' has too many items (101; the most is 100).", refusal.Message);
    }

    [Fact]
    public void ATextInsideAList_IsHeldToTheSameLimit()
    {
        var items = JsonSerializer.SerializeToElement(new[] { "short", new string('z', McpArgumentGuard.MaxTextLength + 1) });

        var refusal = Assert.Throws<ArgumentException>(() => McpArgumentGuard.Check(Call("manifest_validate", ("points", items))));

        Assert.Contains("The argument 'points'", refusal.Message, StringComparison.Ordinal);
        Assert.Contains("is too long", refusal.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void NumbersBooleansAndNulls_AreNotText_AndPass()
    {
        McpArgumentGuard.Check(Call(
            "dr_history",
            ("limit", JsonSerializer.SerializeToElement(long.MaxValue)),
            ("flag", JsonSerializer.SerializeToElement(true)),
            ("nothing", JsonSerializer.SerializeToElement<string?>(null))));
    }

    [Fact]
    public void EveryArgumentIsChecked_NotOnlyTheFirst()
    {
        var refusal = Assert.Throws<ArgumentException>(() => McpArgumentGuard.Check(Call(
            "customer_create",
            ("name", JsonSerializer.SerializeToElement("fine")),
            ("ownerUpn", JsonSerializer.SerializeToElement(new string('u', McpArgumentGuard.MaxTextLength + 1))))));

        Assert.Contains("'ownerUpn'", refusal.Message, StringComparison.Ordinal);
    }

    private static CallToolRequestParams Call(string tool, params (string Name, object Value)[] arguments) => new()
    {
        Name = tool,
        Arguments = arguments.ToDictionary(
            a => a.Name,
            a => a.Value is JsonElement element ? element : JsonSerializer.SerializeToElement(a.Value)),
    };

    private static JsonElement Items(int count) => JsonSerializer.SerializeToElement(Enumerable.Range(0, count).Select(i => $"item-{i}"));
}
