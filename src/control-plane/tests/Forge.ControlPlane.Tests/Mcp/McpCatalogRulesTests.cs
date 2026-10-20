using System.Text.Json;
using Forge.ControlPlane.Models;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Mcp;

/// <summary>
/// What an agent is told by the <c>catalog_*</c> tools when a catalog rule applies (Batch 10c-1 / arch-review finding
/// A-15), through the real MCP endpoint on the demo host the tests share: a suspended partner can't submit, a module
/// is decided once, and every refusal is a tool error with a code. <see cref="Services.CatalogServiceTests"/> holds
/// the rules themselves; these tests show they reach the agent, and that the tool descriptions say so.
/// </summary>
public sealed class McpCatalogRulesTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private static readonly string[] ToolsThatNameAnItem =
        ["catalog_submit_module", "catalog_approve_module", "catalog_reject_module", "catalog_suspend_partner", "catalog_reactivate_partner"];

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task ASuspendedPartner_CantSubmit_UntilItIsReactivated()
    {
        var partnerId = await RegisterPartnerAsync();
        await CallAsync("catalog_suspend_partner", new() { ["partnerId"] = partnerId });

        var refused = await CallFailingAsync("catalog_submit_module", SubmissionOf(partnerId));
        await CallAsync("catalog_reactivate_partner", new() { ["partnerId"] = partnerId });
        var accepted = await CallAsync("catalog_submit_module", SubmissionOf(partnerId));

        Assert.Equal($"BUSINESS_RULE: Partner '{partnerId}' is suspended and can't submit modules.", refused);
        Assert.Equal(ModuleReviewStatus.Submitted, accepted.GetProperty("reviewStatus").GetString());
    }

    [Fact]
    public async Task SubmittingForAPartnerThatDoesntExist_IsNotFound()
    {
        var text = await CallFailingAsync("catalog_submit_module", SubmissionOf("ptnr-nobody"));

        Assert.Equal("NOT_FOUND: Partner 'ptnr-nobody' not found.", text);
    }

    [Fact]
    public async Task AModuleDecidedOnce_CantBeDecidedTheOtherWay_ButTheSameDecisionAgainIsHarmless()
    {
        var moduleId = await SubmitModuleAsync();
        var first = await CallAsync("catalog_approve_module", new() { ["moduleId"] = moduleId, ["reviewNotes"] = "first reviewer" });

        var again = await CallAsync("catalog_approve_module", new() { ["moduleId"] = moduleId, ["reviewNotes"] = "second reviewer" });
        var opposite = await CallFailingAsync("catalog_reject_module", new() { ["moduleId"] = moduleId, ["reviewNotes"] = "changed my mind" });

        Assert.Equal(ModuleReviewStatus.Approved, first.GetProperty("reviewStatus").GetString());
        Assert.Equal(first.GetRawText(), again.GetRawText());
        Assert.Equal("first reviewer", again.GetProperty("reviewNotes").GetString());
        Assert.Equal($"CONFLICT: Module '{moduleId}' was already approved.", opposite);
    }

    [Fact]
    public async Task ARejectedModule_CantBeApproved()
    {
        var moduleId = await SubmitModuleAsync();
        await CallAsync("catalog_reject_module", new() { ["moduleId"] = moduleId, ["reviewNotes"] = "Missing attachment points" });

        var text = await CallFailingAsync("catalog_approve_module", new() { ["moduleId"] = moduleId, ["reviewNotes"] = null });

        Assert.Equal($"CONFLICT: Module '{moduleId}' was already rejected.", text);
    }

    [Fact]
    public async Task DecidingAModuleThatDoesntExist_IsNotFound()
    {
        var approve = await CallFailingAsync("catalog_approve_module", new() { ["moduleId"] = "mod-nobody", ["reviewNotes"] = null });
        var reject = await CallFailingAsync("catalog_reject_module", new() { ["moduleId"] = "mod-nobody", ["reviewNotes"] = "no such module" });

        Assert.Equal("NOT_FOUND: Module 'mod-nobody' not found.", approve);
        Assert.Equal("NOT_FOUND: Module 'mod-nobody' not found.", reject);
    }

    [Fact]
    public async Task TheToolDescriptions_SayWhatEachToolCanRefuseWith()
    {
        var tools = (await demo.Client.ListToolsAsync(cancellationToken: Ct)).ToDictionary(t => t.Name);

        Assert.Contains("BUSINESS_RULE", tools["catalog_submit_module"].Description, StringComparison.Ordinal);
        Assert.Contains("BUSINESS_RULE", tools["catalog_suspend_partner"].Description, StringComparison.Ordinal);
        Assert.Contains("CONFLICT", tools["catalog_approve_module"].Description, StringComparison.Ordinal);
        Assert.Contains("CONFLICT", tools["catalog_reject_module"].Description, StringComparison.Ordinal);
        Assert.All(ToolsThatNameAnItem, name => Assert.Contains("NOT_FOUND", tools[name].Description, StringComparison.Ordinal));
    }

    private async Task<string> RegisterPartnerAsync()
    {
        var partner = await CallAsync("catalog_register_partner", new()
        {
            ["name"] = $"QA Partner {Guid.NewGuid():N}",
            ["tier"] = "standard",
            ["contactEmail"] = "qa@example.com",
            ["notes"] = null,
        });
        return partner.GetProperty("id").GetString()!;
    }

    private async Task<string> SubmitModuleAsync()
    {
        var partnerId = await RegisterPartnerAsync();
        var module = await CallAsync("catalog_submit_module", SubmissionOf(partnerId));
        return module.GetProperty("id").GetString()!;
    }

    private static Dictionary<string, object?> SubmissionOf(string partnerId) => new()
    {
        ["partnerId"] = partnerId,
        ["name"] = "qa-scan",
        ["version"] = "1.0.0",
        ["kind"] = "scan",
        ["attachmentPoints"] = new[] { "onScan" },
        ["avmRef"] = null,
    };

    private async Task<JsonElement> CallAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.NotEqual(true, response.IsError);
        return JsonDocument.Parse(Text(response)).RootElement.Clone();
    }

    private async Task<string> CallFailingAsync(string tool, Dictionary<string, object?> arguments)
    {
        var response = await demo.Client.CallToolAsync(tool, arguments, cancellationToken: Ct);

        Assert.True(response.IsError, $"{tool} should have failed, and answered: {Text(response)}");
        return Text(response);
    }

    private static string Text(CallToolResult result) =>
        string.Join(" | ", result.Content.OfType<TextContentBlock>().Select(block => block.Text));
}
