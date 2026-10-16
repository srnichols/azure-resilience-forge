using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// What a GraphQL client is told when it gives an input the platform can't use (Batch 10b-3 / arch-review finding
/// CR-2): a region or size that isn't listed, a customer or CELL that doesn't exist, a pairing mode that isn't one,
/// a manifest that is too big. Each is a typed error with a code, through <c>/graphql</c> on the demo host.
/// </summary>
public sealed class GraphQLInputValidationTests
{
    private const string CreateCell = """
        mutation($customerId: String!, $region: String!, $size: String!) {
          createCell(customerId: $customerId, region: $region, type: VALIDATION_TWIN, size: $size) { id region size customerId }
        }
        """;

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task CreateCell_RefusesARegionOrSizeThatIsNotListed_AndACustomerThatDoesntExist()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var region = SingleError(await PostAsync(client, CreateCell, new { customerId = "cust-contoso", region = "mars", size = "standard" }));
        var size = SingleError(await PostAsync(client, CreateCell, new { customerId = "cust-contoso", region = "eastus2", size = "huge" }));
        var customer = SingleError(await PostAsync(client, CreateCell, new { customerId = "cust-nobody", region = "eastus2", size = "standard" }));

        Assert.Equal(("VALIDATION", $"Unknown region 'mars'. Valid values: {CellRegions.Names}."), (Code(region), Message(region)));
        Assert.Equal(("VALIDATION", "Unknown CELL size 'huge'. Valid values: standard, large, xlarge."), (Code(size), Message(size)));
        Assert.Equal(("NOT_FOUND", "Customer 'cust-nobody' not found."), (Code(customer), Message(customer)));
    }

    [Fact]
    public async Task CreateCell_AcceptsARegionAndSizeInAnyCase_StoringThemInLowerCase()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var response = await PostAsync(client, CreateCell, new { customerId = "cust-contoso", region = "EastUS2", size = "Standard" });

        Assert.False(response.TryGetProperty("errors", out _), response.ToString());
        var cell = response.GetProperty("data").GetProperty("createCell");
        Assert.Equal(("eastus2", "standard"), (cell.GetProperty("region").GetString(), cell.GetProperty("size").GetString()));
    }

    [Fact]
    public async Task AssignCell_RefusesAnUnknownRegion_AndACustomerThatDoesntExist()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        const string assign = """
            mutation($customerId: String!, $region: String!) {
              assignCell(customerId: $customerId, region: $region, tier: "gold") { id region }
            }
            """;

        var region = SingleError(await PostAsync(client, assign, new { customerId = "cust-contoso", region = "mars" }));
        var customer = SingleError(await PostAsync(client, assign, new { customerId = "cust-nobody", region = "eastus2" }));

        Assert.Equal("VALIDATION", Code(region));
        Assert.Equal(("NOT_FOUND", "Customer 'cust-nobody' not found."), (Code(customer), Message(customer)));
    }

    [Fact]
    public async Task PairCell_RefusesAModeThatIsNotListed_AndRecordsAListedOneOnBothCells()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        var created = (await PostAsync(client, CreateCell, new { customerId = "cust-contoso", region = "eastus2", size = "standard" })).GetProperty("data").GetProperty("createCell");
        var primary = created.GetProperty("id").GetString();
        const string pair = """
            mutation($primary: String!, $mode: String!) {
              pairCell(primaryCellId: $primary, secondaryRegion: "westus3", pairingMode: $mode) { id region pairingMode pairedRegion }
            }
            """;

        var refused = SingleError(await PostAsync(client, pair, new { primary, mode = "active-active" }));
        var paired = await PostAsync(client, pair, new { primary, mode = "Warm-Standby" });

        Assert.Equal(
            ("VALIDATION", "Unknown pairing mode 'active-active'. Valid values: warm-standby, active-passive, active-sync."),
            (Code(refused), Message(refused)));
        Assert.False(paired.TryGetProperty("errors", out _), paired.ToString());
        var secondary = paired.GetProperty("data").GetProperty("pairCell");
        Assert.Equal(("westus3", "warm-standby", "eastus2"), (secondary.GetProperty("region").GetString(), secondary.GetProperty("pairingMode").GetString(), secondary.GetProperty("pairedRegion").GetString()));
        var primaryAfter = (await PostAsync(client, "query($id: String!) { cellById(cellId: $id) { pairingMode pairedRegion } }", new { id = primary })).GetProperty("data").GetProperty("cellById");
        Assert.Equal(("warm-standby", "westus3"), (primaryAfter.GetProperty("pairingMode").GetString(), primaryAfter.GetProperty("pairedRegion").GetString()));
    }

    [Fact]
    public async Task CellCapacity_OfARegionThatIsNotListed_IsRefused()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var error = SingleError(await PostAsync(client, """{ cellCapacity(region: "mars") }""", null));

        Assert.Equal("VALIDATION", Code(error));
    }

    [Fact]
    public async Task CreateManifest_RefusesACustomerThatDoesntExist_AndContentThatIsTooBig()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        const string create = """
            mutation($customerId: String!, $yaml: String!) {
              createManifest(customerId: $customerId, name: "Plan", yamlContent: $yaml) { id }
            }
            """;

        var customer = SingleError(await PostAsync(client, create, new { customerId = "cust-nobody", yaml = "recovery:\n  mode: basic" }));
        var tooBig = SingleError(await PostAsync(client, create, new { customerId = "cust-contoso", yaml = new string('y', ManifestService.MaxYamlContentLength + 1) }));

        Assert.Equal(("NOT_FOUND", "Customer 'cust-nobody' not found."), (Code(customer), Message(customer)));
        Assert.Equal("VALIDATION", Code(tooBig));
        Assert.Contains("Manifest content is too long", Message(tooBig), StringComparison.Ordinal);
    }

    [Fact]
    public async Task DrHistory_RefusesALimitOutsideTheRange()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var error = SingleError(await PostAsync(client, """{ drHistory(cellId: "cell-con-eus-01", limit: 0) { nodes { id } } }""", null));

        Assert.Equal(("VALIDATION", "limit must be between 1 and 100."), (Code(error), Message(error)));
    }

    [Fact]
    public async Task CreateCustomer_WithABlankName_SaysWhichArgumentIsMissing()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        const string create = """
            mutation {
              createCustomer(name: "  ", tier: "gold", dataResidency: "us", deploymentModel: "saas-managed", ownerUpn: "ops@example.com") { id }
            }
            """;

        var error = SingleError(await PostAsync(client, create, null));

        // The service's own guard clause refuses it, in the framework's wording, which names no argument without its suffix.
        Assert.Equal(("VALIDATION", "name is required."), (Code(error), Message(error)));
    }

    private static JsonElement SingleError(JsonElement response)
    {
        Assert.True(response.TryGetProperty("errors", out var errors), response.ToString());
        return Assert.Single(errors.EnumerateArray());
    }

    private static string? Code(JsonElement error) => error.GetProperty("extensions").GetProperty("code").GetString();

    private static string Message(JsonElement error) => error.GetProperty("message").GetString()!;

    private static async Task<JsonElement> PostAsync(HttpClient client, string graphql, object? variables)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query = graphql, variables }), Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content, Ct);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        return document.RootElement.Clone();
    }
}
