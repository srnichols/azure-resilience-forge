using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Hosts the real app the way each deployment runs it:
///   1. The deployed demo — Staging environment with Forge:DemoMode — serves the dashboard with demo
///      data and sign-in, renders the Not Found page for unknown URLs, and keeps API status codes raw.
///   2. Development turns demo mode on through appsettings.Development.json.
///   3. Production refuses to start with demo mode on.
/// </summary>
public sealed partial class DemoModeHostingTests
{
    [Fact]
    public async Task DeployedDemo_ServesTheDashboard()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var response = await client.GetAsync("/", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        var html = await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken);
        Assert.Contains("Dashboard", html);
        Assert.Contains("DEMO", html);
    }

    [Fact]
    public async Task Dashboard_HandsItsPrerenderedDataToTheCircuit()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var html = await client.GetStringAsync("/", TestContext.Current.CancellationToken);

        // Rendered with data while prerendering, and persisted so the circuit doesn't load it again.
        Assert.Contains("forge-metric-grid", html);
        var snapshot = Assert.Single(PersistedState(factory, html), json => json.Contains("\"cellCount\"", StringComparison.Ordinal));
        var restored = JsonSerializer.Deserialize<DashboardSnapshot>(snapshot, JsonSerializerOptions.Web);
        var cells = await factory.Services.GetRequiredService<ICellService>().ListAsync(ct: TestContext.Current.CancellationToken);
        Assert.Equal(cells.Count(), restored!.CellCount);
    }

    [Fact]
    public async Task ManifestDesigner_HandsItsDraftToTheCircuit()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var html = await client.GetStringAsync("/manifests/designer", TestContext.Current.CancellationToken);

        // The same [PersistentState] value is what a paused or evicted circuit restores on resume.
        var draft = Assert.Single(PersistedState(factory, html), json => json.Contains("\"yaml\"", StringComparison.Ordinal));
        var restored = JsonSerializer.Deserialize<ManifestDraft>(draft, JsonSerializerOptions.Web);
        var customers = await factory.Services.GetRequiredService<ICustomerService>().ListAsync(TestContext.Current.CancellationToken);
        Assert.Equal(ManifestDraft.StarterYaml, restored!.Yaml);
        Assert.Equal(customers.First().Id, restored.CustomerId);
    }

    [Fact]
    public async Task CustomerOnboarding_HandsItsWizardToTheCircuit()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var html = await client.GetStringAsync("/customers/onboard", TestContext.Current.CancellationToken);

        var wizard = Assert.Single(PersistedState(factory, html), json => json.Contains("\"compliance\"", StringComparison.Ordinal));
        var restored = JsonSerializer.Deserialize<OnboardingDraft>(wizard, JsonSerializerOptions.Web);
        Assert.Equal(0, restored!.Step);
        Assert.Equal(7, restored.Compliance.Count);
    }

    [Fact]
    public async Task DeployedDemo_ReportsDemoSignIn()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        using var auth = JsonDocument.Parse(await client.GetStringAsync("/api/health/auth", TestContext.Current.CancellationToken));

        Assert.Equal("authenticated", auth.RootElement.GetProperty("status").GetString());
        Assert.Equal("Staging", auth.RootElement.GetProperty("environment").GetString());
        Assert.True(auth.RootElement.GetProperty("demoMode").GetBoolean());
        Assert.Equal(HttpStatusCode.OK, (await client.GetAsync("/api/scenarios", TestContext.Current.CancellationToken)).StatusCode);
    }

    [Fact]
    public async Task UnknownPage_RendersTheNotFoundPage()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var response = await client.GetAsync("/no-such-page", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
        Assert.Contains("Page not found", await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task ApiEndpoints_KeepTheirOwnStatusCodes()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        var response = await client.GetAsync("/ws/events", TestContext.Current.CancellationToken);

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Empty(await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task Development_EnablesDemoModeThroughAppSettings()
    {
        await using var factory = TestHosts.Create("Development", demoMode: null);
        using var client = factory.CreateClient();

        using var auth = JsonDocument.Parse(await client.GetStringAsync("/api/health/auth", TestContext.Current.CancellationToken));

        Assert.True(auth.RootElement.GetProperty("demoMode").GetBoolean());
    }

    [Fact]
    public void Production_RefusesToStartInDemoMode()
    {
        using var factory = TestHosts.Create("Production", demoMode: true);

        var ex = Assert.ThrowsAny<Exception>(() => factory.CreateClient());

        Assert.Contains("architecture policy", ex.ToString());
    }

    /// <summary>
    /// The component state Blazor Server persisted into a prerendered page, as JSON per entry. The
    /// page carries it protected and base64-encoded in a comment; the app's own Data Protection
    /// keys (with the framework's purpose) open it.
    /// </summary>
    private static IEnumerable<string> PersistedState(WebApplicationFactory<Program> factory, string html)
    {
        var payload = PersistedStateComment().Match(html).Groups["state"].Value;
        var protector = factory.Services.GetRequiredService<IDataProtectionProvider>()
            .CreateProtector("Microsoft.AspNetCore.Components.Server.State");
        var entries = JsonSerializer.Deserialize<Dictionary<string, byte[]>>(protector.Unprotect(Convert.FromBase64String(payload)));
        return entries!.Values.Select(Encoding.UTF8.GetString);
    }

    [GeneratedRegex("<!--Blazor-Server-Component-State:(?<state>[^-]*)-->")]
    private static partial Regex PersistedStateComment();
}
