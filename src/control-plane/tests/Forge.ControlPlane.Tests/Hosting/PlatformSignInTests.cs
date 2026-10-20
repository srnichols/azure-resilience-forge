using System.Net;
using System.Text.Json;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// The deployed demo behind Container Apps built-in authentication (<c>Forge:Auth:PlatformSignIn</c>, ADR-023):
///   1. The identity the platform signed in is the portal's user, with the demo roles.
///   2. A request without that identity reached the app around the platform's sign-in (an excluded
///      path), so it is anonymous, never the demo operator. A malformed or oversized header is ignored
///      the same way, and the warning names no claim values.
///   3. With the setting off the header is ignored: without the platform in front, anyone could send it.
/// </summary>
public sealed class PlatformSignInTests
{
    private static readonly WebApplicationFactoryClientOptions NoRedirects = new() { AllowAutoRedirect = false };

    [Fact]
    public async Task PlatformIdentity_IsThePortalUser()
    {
        await using var factory = TestHosts.DemoBehindPlatformSignIn();
        using var client = ClientWithHeader(factory, TestPlatformPrincipal.Header());

        var html = await client.GetStringAsync("/", TestContext.Current.CancellationToken);

        Assert.Contains($"Account: {TestPlatformPrincipal.Name}", html);
        Assert.DoesNotContain("Demo Operator", html);
    }

    [Fact]
    public async Task PlatformIdentity_GetsTheDemoRoles()
    {
        await using var factory = TestHosts.DemoBehindPlatformSignIn();
        using var client = ClientWithHeader(factory, TestPlatformPrincipal.Header());

        using var response = await client.GetAsync("/config", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.DoesNotContain("Access denied", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task AuthReport_ShowsThePlatformTenant()
    {
        await using var factory = TestHosts.DemoBehindPlatformSignIn();
        using var client = ClientWithHeader(factory, TestPlatformPrincipal.Header());

        using var auth = JsonDocument.Parse(await client.GetStringAsync("/api/health/auth", TestContext.Current.CancellationToken));

        Assert.Equal("authenticated", auth.RootElement.GetProperty("status").GetString());
        Assert.Equal(TestPlatformPrincipal.TenantId, auth.RootElement.GetProperty("tenant").GetString());
    }

    [Theory]
    [InlineData("/")]
    [InlineData("/config")]
    [InlineData("/licenses")]
    [InlineData("/graphql")]
    [InlineData("/mcp")]
    public async Task RequestWithoutThePlatformIdentity_IsAnonymous(string path)
    {
        await using var factory = TestHosts.DemoBehindPlatformSignIn();
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync(path, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    [Fact]
    public async Task HealthProbes_StayOpenWithoutThePlatformIdentity()
    {
        await using var factory = TestHosts.DemoBehindPlatformSignIn();
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync("/health/ready", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }

    [Theory]
    [InlineData("not base64")]
    [InlineData("not JSON")]
    [InlineData("no claims")]
    [InlineData("no identity provider")]
    [InlineData("sent twice")]
    [InlineData("too large")]
    public async Task UnreadableHeader_IsAnonymous_AndLoggedWithoutClaimValues(string problem)
    {
        var logs = new CapturedLogs();
        await using var factory = TestHosts.DemoBehindPlatformSignIn(logs);
        using var client = factory.CreateClient(NoRedirects);
        foreach (var header in BadHeaders(problem))
        {
            client.DefaultRequestHeaders.Add(PlatformPrincipal.HeaderName, header);
        }

        using var response = await client.GetAsync("/", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        Assert.Contains(logs.Entries, e => e.Level == LogLevel.Warning && e.Message.Contains(PlatformPrincipal.HeaderName));
        Assert.DoesNotContain(logs.Entries, e =>
            e.Message.Contains(TestPlatformPrincipal.Name) || BadHeaders(problem).Any(e.Message.Contains));
    }

    [Fact]
    public async Task WithoutPlatformSignIn_TheHeaderIsIgnored()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = ClientWithHeader(factory, TestPlatformPrincipal.Header("Mallory"));

        var html = await client.GetStringAsync("/", TestContext.Current.CancellationToken);

        Assert.Contains("Account: Demo Operator", html);
        Assert.DoesNotContain("Mallory", html);
    }

    private static HttpClient ClientWithHeader(WebApplicationFactory<Program> factory, string header)
    {
        var client = factory.CreateClient(NoRedirects);
        client.DefaultRequestHeaders.Add(PlatformPrincipal.HeaderName, header);
        return client;
    }

    private static string[] BadHeaders(string problem) => problem switch
    {
        "not base64" => ["%%%not-base64%%%"],
        "not JSON" => [Convert.ToBase64String("<principal/>"u8.ToArray())],
        "no claims" => [TestPlatformPrincipal.Encode(new { auth_typ = "aad", claims = Array.Empty<object>() })],
        "no identity provider" => [TestPlatformPrincipal.Encode(new { claims = new[] { new { typ = "name", val = TestPlatformPrincipal.Name } } })],
        "sent twice" => [TestPlatformPrincipal.Header(), TestPlatformPrincipal.Header()],
        "too large" => [TestPlatformPrincipal.Header(new string('A', PlatformPrincipal.MaxHeaderLength))],
        _ => throw new ArgumentOutOfRangeException(nameof(problem), problem, "Unknown header problem."),
    };
}
