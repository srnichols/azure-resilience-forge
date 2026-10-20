using System.Net;
using System.Net.Http.Headers;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Mvc.Testing;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Authentication in a real (non-demo) deployment, verified against the real app with Entra ID
/// replaced by <see cref="TestIdentityProvider"/>:
///   1. The portal sends anonymous visitors to Entra ID sign-in. Health, discovery and static assets
///      stay anonymous, and the error page renders without starting a circuit.
///   2. /mcp, /graphql and /ws/events need a bearer token (a portal sign-in doesn't count), and a 401
///      tells MCP clients where to get one (RFC 9728 protected resource metadata).
///   3. A signed-in user without the role a page needs is sent to the access-denied page.
///   4. Signing out takes a POST with an antiforgery token and ends the Entra ID session.
/// </summary>
public sealed partial class RealDeploymentAuthTests
{
    private static readonly WebApplicationFactoryClientOptions NoRedirects = new() { AllowAutoRedirect = false };

    [Fact]
    public async Task Portal_SendsAnonymousVisitors_ToEntraIdSignIn()
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync("/", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Redirect, response.StatusCode);
        Assert.StartsWith(TestIdentityProvider.AuthorizationEndpoint, response.Headers.Location?.AbsoluteUri);
    }

    [Theory]
    [InlineData("/health")]
    [InlineData("/health/live")]
    [InlineData("/health/ready")]
    [InlineData("/.well-known/forge.json")]
    [InlineData("/api/health/auth")]
    public async Task OperationalEndpoints_AnswerAnonymousCallers(string path)
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync(path, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }

    [Theory]
    [InlineData("/css/forge-portal.css")]
    [InlineData("/_framework/blazor.web.js")]
    public async Task StaticAssets_AreServedToAnonymousVisitors(string path)
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync(path, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }

    [Fact]
    public async Task ErrorPage_RendersForAnonymousVisitors_WithoutStartingACircuit()
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync("/Error", TestContext.Current.CancellationToken);
        var html = await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Contains("Something went wrong", html);
        Assert.DoesNotMatch(ServerComponentMarker(), html);
    }

    [Fact]
    public async Task InteractivePages_StillStartACircuit()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var html = await client.GetStringAsync("/", TestContext.Current.CancellationToken);

        Assert.Matches(ServerComponentMarker(), html);
    }

    [Theory]
    [InlineData("POST", "/mcp")]
    [InlineData("POST", "/graphql")]
    [InlineData("GET", "/ws/events")]
    public async Task AgentEndpoints_ChallengeAnonymousCallers_WithResourceMetadata(string method, string path)
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);
        using var request = AgentRequest(method, path);

        using var response = await client.SendAsync(request, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        var challenge = string.Join(", ", response.Headers.WwwAuthenticate.Select(h => h.ToString()));
        Assert.Contains($"resource_metadata=\"http://localhost/.well-known/oauth-protected-resource{path}\"", challenge);
    }

    [Theory]
    [InlineData("POST", "/mcp")]
    [InlineData("POST", "/graphql")]
    [InlineData("GET", "/ws/events")]
    public async Task AgentEndpoints_IgnoreThePortalSignIn(string method, string path)
    {
        // Browsers attach the portal cookie to cross-site requests too, so only a bearer token counts here.
        await using var factory = TestHosts.RealDeploymentSignedIn(ForgeRoles.PlatformAdmin);
        using var client = factory.CreateClient(NoRedirects);
        using var request = AgentRequest(method, path);

        using var response = await client.SendAsync(request, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    [Fact]
    public async Task ResourceMetadata_PointsMcpClientsAtEntraId()
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);

        using var document = JsonDocument.Parse(
            await client.GetStringAsync("/.well-known/oauth-protected-resource/mcp", TestContext.Current.CancellationToken));
        var metadata = document.RootElement;

        Assert.Equal("http://localhost/mcp", metadata.GetProperty("resource").GetString());
        Assert.Equal(new string?[] { TestIdentityProvider.Issuer }, Strings(metadata.GetProperty("authorization_servers")));
        Assert.Contains($"api://{TestIdentityProvider.ClientId}/.default", Strings(metadata.GetProperty("scopes_supported")));
    }

    [Theory]
    [InlineData(ForgeRoles.Operator)]
    [InlineData(ForgeRoles.Automation)]
    public async Task GraphQL_AnswersQueriesFromReadOnlyRoles(string role)
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);
        client.DefaultRequestHeaders.Authorization = Bearer(role);
        using var query = new StringContent("""{"query":"{ __typename }"}""", Encoding.UTF8, "application/json");

        using var response = await client.PostAsync("/graphql", query, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Contains("\"__typename\":\"Query\"", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    [Theory]
    [InlineData(ForgeRoles.Operator)]
    [InlineData(ForgeRoles.Automation)]
    public async Task GraphQL_RefusesMutationsFromReadOnlyRoles(string role)
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);
        client.DefaultRequestHeaders.Authorization = Bearer(role);
        using var mutation = new StringContent(
            """{"query":"mutation { deleteCell(cellId: \"cell-test-01\") }"}""", Encoding.UTF8, "application/json");

        using var response = await client.PostAsync("/graphql", mutation, TestContext.Current.CancellationToken);

        Assert.Contains("AUTH_NOT_AUTHORIZED", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task EventHub_AcceptsCallersWithAToken()
    {
        await using var factory = TestHosts.RealDeployment();
        var webSockets = factory.Server.CreateWebSocketClient();
        webSockets.ConfigureRequest = request =>
            request.Headers.Authorization = $"Bearer {TestIdentityProvider.CreateToken(ForgeRoles.Operator)}";

        using var socket = await webSockets.ConnectAsync(new Uri("ws://localhost/ws/events"), CancellationToken.None);

        Assert.Equal(WebSocketState.Open, socket.State);
    }

    [Fact]
    public async Task AuthHealth_ReportsTheBearerCaller()
    {
        await using var factory = TestHosts.RealDeployment();
        using var anonymous = factory.CreateClient(NoRedirects);
        using var agent = factory.CreateClient(NoRedirects);
        agent.DefaultRequestHeaders.Authorization = Bearer(ForgeRoles.Operator);

        using var anonymousReport = JsonDocument.Parse(
            await anonymous.GetStringAsync("/api/health/auth", TestContext.Current.CancellationToken));
        using var agentReport = JsonDocument.Parse(
            await agent.GetStringAsync("/api/health/auth", TestContext.Current.CancellationToken));

        Assert.Equal("unauthenticated", anonymousReport.RootElement.GetProperty("status").GetString());
        Assert.Equal("authenticated", agentReport.RootElement.GetProperty("status").GetString());
        Assert.Equal(TestIdentityProvider.TenantId, agentReport.RootElement.GetProperty("tenant").GetString());
    }

    [Theory]
    [InlineData("/config")]
    [InlineData("/licenses")]
    public async Task AdminPage_SendsSignedInOperators_ToAccessDenied(string page)
    {
        await using var factory = TestHosts.RealDeploymentSignedIn(ForgeRoles.Operator);
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync(page, TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Redirect, response.StatusCode);
        Assert.Equal("/access-denied", response.Headers.Location?.AbsolutePath);
    }

    [Fact]
    public async Task AccessDeniedPage_TellsTheUserWhatIsMissing()
    {
        await using var factory = TestHosts.RealDeploymentSignedIn(ForgeRoles.Operator);
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.GetAsync("/access-denied", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Contains("Access denied", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task SignOut_FromTheAccountMenu_EndsTheEntraIdSession()
    {
        await using var factory = TestHosts.RealDeploymentSignedIn(ForgeRoles.Operator);
        using var client = factory.CreateClient(NoRedirects);
        var page = await client.GetStringAsync("/access-denied", TestContext.Current.CancellationToken);
        Assert.Contains($"action=\"{ForgeAuthentication.SignOutPath}\"", page);
        var token = AntiforgeryFormToken().Match(page).Groups["token"].Value;

        using var response = await client.PostAsync(ForgeAuthentication.SignOutPath,
            new FormUrlEncodedContent([new KeyValuePair<string, string>("__RequestVerificationToken", token)]),
            TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.Redirect, response.StatusCode);
        Assert.StartsWith(TestIdentityProvider.EndSessionEndpoint, response.Headers.Location?.AbsoluteUri);
    }

    [Fact]
    public async Task SignOut_RefusesARequestWithoutAnAntiforgeryToken()
    {
        await using var factory = TestHosts.RealDeployment();
        using var client = factory.CreateClient(NoRedirects);

        using var response = await client.PostAsync(
            ForgeAuthentication.SignOutPath, new FormUrlEncodedContent([]), TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
    }

    private static AuthenticationHeaderValue Bearer(params string[] roles) =>
        new("Bearer", TestIdentityProvider.CreateToken(roles));

    private static HttpRequestMessage AgentRequest(string method, string path)
    {
        var request = new HttpRequestMessage(new HttpMethod(method), path);
        if (method == "POST")
        {
            request.Content = new StringContent("{}", Encoding.UTF8, "application/json");
        }

        return request;
    }

    private static string?[] Strings(JsonElement array) =>
        array.EnumerateArray().Select(e => e.GetString()).ToArray();

    // The hidden field <AntiforgeryToken /> renders into the account menu's sign-out form.
    [GeneratedRegex("""name="__RequestVerificationToken" value="(?<token>[^"]+)""")]
    private static partial Regex AntiforgeryFormToken();

    // Prerendered interactive server components carry this marker; a static page has none.
    [GeneratedRegex("""<!--Blazor:\{"type":"server""")]
    private static partial Regex ServerComponentMarker();
}
