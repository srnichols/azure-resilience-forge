using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// The <c>cellHealth</c> query only reads, and the <c>assessCellHealth</c> mutation is how a GraphQL caller
/// records an assessment (arch-review finding A-7: the query used to record one itself).
/// </summary>
public sealed class CellHealthGraphQLTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task TheQueryReadsTheScore_AndTheMutationRecordsIt()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        var cells = factory.Services.GetRequiredService<ICellService>();
        var created = await cells.CreateAsync("cust-contoso", "eastus2", CellType.ValidationTwin, "standard", Ct);

        var read = await PostAsync(client, $$"""{ cellHealth(cellId: "{{created.Id}}") { overall } }""");
        Assert.True(read.GetProperty("data").GetProperty("cellHealth").GetProperty("overall").GetDouble() > 0, read.ToString());
        Assert.Equal(created, await cells.GetByIdAsync(created.Id, Ct));

        var assessed = await PostAsync(client, $$"""mutation { assessCellHealth(cellId: "{{created.Id}}") { overall } }""");
        Assert.False(assessed.TryGetProperty("errors", out _), assessed.ToString());
        var stored = await cells.GetByIdAsync(created.Id, Ct);
        Assert.NotNull(stored!.HealthScore);
        Assert.NotNull(stored.LastHealthCheck);
    }

    private static async Task<JsonElement> PostAsync(HttpClient client, string graphql)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query = graphql }), Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content, Ct);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        return document.RootElement.Clone();
    }
}
