using System.Net;
using System.Net.Http.Headers;
using System.Text;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Hosting hardening, verified against the real app:
///   1. Every response carries the security headers.
///   2. Liveness and readiness are separate endpoints; /health stays the aggregate.
///   3. The GraphQL IDE and introspection are available in demo mode and off in real deployments.
///   4. The page includes the .NET 10 reconnect modal (its fingerprinted script and dialog).
///   5. HTTPS is the ingress's job: the app doesn't try to redirect the plain HTTP it receives.
/// </summary>
public sealed class HostingHardeningTests
{
    private const string IntrospectionQuery = """{"query":"{ __schema { queryType { name } } }"}""";

    [Theory]
    [InlineData("/")]
    [InlineData("/health")]
    public async Task EveryResponse_CarriesSecurityHeaders(string path)
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var response = await client.GetAsync(path, TestContext.Current.CancellationToken);

        Assert.Equal("nosniff", Header(response, "X-Content-Type-Options"));
        Assert.Equal("strict-origin-when-cross-origin", Header(response, "Referrer-Policy"));
        Assert.Contains("camera=()", Header(response, "Permissions-Policy"));
    }

    [Theory]
    [InlineData("/health")]
    [InlineData("/health/live")]
    [InlineData("/health/ready")]
    public async Task HealthEndpoints_ReportHealthy_InDemoMode(string path)
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var response = await client.GetAsync(path, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal("Healthy", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task GraphQLTools_AreAvailableInDemoMode()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        Assert.Contains("Nitro", await GetGraphQLIdeAsync(client));
        Assert.DoesNotContain("\"errors\"", await PostIntrospectionAsync(client));
    }

    [Fact]
    public async Task GraphQLTools_AreOffInRealDeployments()
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient();
        client.DefaultRequestHeaders.Authorization =
            new AuthenticationHeaderValue("Bearer", TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin));

        Assert.DoesNotContain("Nitro", await GetGraphQLIdeAsync(client));
        Assert.Contains("\"errors\"", await PostIntrospectionAsync(client));
    }

    [Fact]
    public async Task Page_IncludesTheReconnectModal()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var html = await client.GetStringAsync("/", TestContext.Current.CancellationToken);

        Assert.Contains("components-reconnect-modal", html);
        Assert.Contains("ReconnectModal.", html);
    }

    [Fact]
    public async Task DeployedApp_LeavesHttpsToTheIngress()
    {
        var logs = new CapturedLogs();
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.ConfigureLogging(logging => logging.AddProvider(logs)));
        using var client = factory.CreateClient(new WebApplicationFactoryClientOptions { AllowAutoRedirect = false });

        // Behind the Container Apps ingress every request arrives as plain HTTP.
        var response = await client.GetAsync("/health", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.DoesNotContain(logs.Entries, entry => entry.Category.StartsWith("Microsoft.AspNetCore.HttpsPolicy", StringComparison.Ordinal));
    }

    private static string Header(HttpResponseMessage response, string name) =>
        response.Headers.TryGetValues(name, out var values) ? string.Join(",", values) : string.Empty;

    private static async Task<string> GetGraphQLIdeAsync(HttpClient client)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, "/graphql/");
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("text/html"));
        using var response = await client.SendAsync(request);
        return await response.Content.ReadAsStringAsync();
    }

    private static async Task<string> PostIntrospectionAsync(HttpClient client)
    {
        using var content = new StringContent(IntrospectionQuery, Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content);
        return await response.Content.ReadAsStringAsync();
    }
}
