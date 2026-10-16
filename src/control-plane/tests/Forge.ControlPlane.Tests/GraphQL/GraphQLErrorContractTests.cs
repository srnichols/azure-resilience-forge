using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// What a GraphQL client is told when a request fails (Batch 10b-2 / arch-review finding A-8). Hot Chocolate answers
/// every resolver exception with "Unexpected Execution Error", which gives a client nothing to correct. A service's
/// deliberate refusal now carries its own message and a stable <c>extensions.code</c>; anything else keeps the generic
/// message, with the code <c>INTERNAL_ERROR</c>, so an exception's own words never reach the client.
/// </summary>
public sealed class GraphQLErrorContractTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task ALookupOfSomethingThatDoesntExist_IsReportedAsNotFound()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var error = SingleError(await PostAsync(client, """{ cellHealth(cellId: "cell-nobody") { overall } }"""));

        Assert.Equal("Cell 'cell-nobody' not found.", error.GetProperty("message").GetString());
        Assert.Equal("NOT_FOUND", Code(error));
    }

    [Fact]
    public async Task AnArgumentTheServiceRejects_IsReportedAsValidation()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var error = SingleError(await PostAsync(client, CreateCustomer("Alpine Ski House", tier: "platinum")));

        Assert.Equal("Invalid recovery tier: 'platinum'. Valid values: Bronze, Silver, Gold.", error.GetProperty("message").GetString());
        Assert.Equal("VALIDATION", Code(error));
    }

    [Fact]
    public async Task ADuplicate_IsReportedAsAConflict()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        var first = await PostAsync(client, CreateCustomer("Tailspin Toys"));
        Assert.False(first.TryGetProperty("errors", out _), first.ToString());

        var error = SingleError(await PostAsync(client, CreateCustomer("Tailspin Toys")));

        Assert.Equal("Customer with name 'Tailspin Toys' already exists.", error.GetProperty("message").GetString());
        Assert.Equal("CONFLICT", Code(error));
    }

    [Fact]
    public async Task AnUnexpectedFailure_KeepsTheGenericMessage_AndIsCodedAsInternal()
    {
        const string internalDetail = "Cosmos DB account cosmos-forge-dev rejected the request";
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.GetHealthAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException(internalDetail));
        await using var factory = TestHosts.Create("Staging", demoMode: true).WithWebHostBuilder(builder =>
        {
            // The demo seed casts its services to the in-memory types, so a double needs the seeding switched off.
            builder.ConfigureTestServices(services =>
            {
                services.AddSingleton(cells.Object);
                services.AddSingleton(Mock.Of<IScenarioSwitcher>());
            });
        });
        using var client = factory.CreateClient();

        var response = await PostAsync(client, """{ cellHealth(cellId: "cell-con-eus-01") { overall } }""");

        var error = SingleError(response);
        Assert.Equal("INTERNAL_ERROR", Code(error));
        Assert.DoesNotContain("cosmos-forge-dev", response.ToString(), StringComparison.Ordinal);
        Assert.DoesNotContain("InvalidOperationException", response.ToString(), StringComparison.Ordinal);
    }

    private static string CreateCustomer(string name, string tier = "Gold") =>
        $$"""mutation { createCustomer(name: "{{name}}", tier: "{{tier}}", dataResidency: "us", deploymentModel: "saas-managed", ownerUpn: "ops@example.com") { id } }""";

    private static JsonElement SingleError(JsonElement response)
    {
        Assert.True(response.TryGetProperty("errors", out var errors), response.ToString());
        return Assert.Single(errors.EnumerateArray());
    }

    private static string? Code(JsonElement error) => error.GetProperty("extensions").GetProperty("code").GetString();

    private static async Task<JsonElement> PostAsync(HttpClient client, string graphql)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query = graphql }), Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content, Ct);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        return document.RootElement.Clone();
    }
}
