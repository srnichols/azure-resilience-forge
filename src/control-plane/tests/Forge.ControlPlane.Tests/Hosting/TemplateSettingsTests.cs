using System.Collections.Concurrent;
using System.Net;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Licensing;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authentication.OpenIdConnect;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// A non-demo host has to start from the settings <c>control-plane.bicep</c> gives the container, and from nothing else.
/// The other real-deployment tests hand the host every setting it asks for, so none of them notices a setting the template
/// leaves out: outside demo mode the app reads its Entra ID, Key Vault, seal storage and Cosmos DB settings when it starts
/// or when it first authenticates a request, and a gap shows only when someone deploys it. This test reads the container's
/// settings from the template, gives the host those and no others, and checks that it starts, answers its probes and
/// challenges an anonymous visitor.
/// <para>
/// The two Entra IDs use the all-zero placeholder. This test proves configuration and startup only; it does not create an
/// app registration or issue tokens.
/// </para>
/// The test project copies the template and the app's <c>Program.cs</c> into its output folder
/// (Forge.ControlPlane.Tests.csproj).
/// </summary>
public sealed partial class TemplateSettingsTests
{
    private const string ZeroGuid = "00000000-0000-0000-0000-000000000000";
    private const string PlaceholderUrl = "https://placeholder.invalid/";
    private const string ClientIdSetting = "AzureAd__ClientId";
    private const string TenantIdSetting = "AzureAd__TenantId";
    private const string InstanceSetting = "AzureAd__Instance";
    private const string ClientCredentialSourceSetting = "AzureAd__ClientCredentials__0__SourceType";
    private const string ManagedIdentityClientIdSetting = "AzureAd__ClientCredentials__0__ManagedIdentityClientId";
    private const string HostPrefix = "ASPNETCORE_";

    private static readonly string[] EntraSettings =
    [
        InstanceSetting,
        TenantIdSetting,
        ClientIdSetting,
        ClientCredentialSourceSetting,
        ManagedIdentityClientIdSetting,
    ];

    // The readiness checks of a non-demo host. The test stubs them all: the host's Azure clients are never called.
    private static readonly string[] DependencyChecks = ["cosmos", "keyvault", "seal-store"];

    private static readonly WebApplicationFactoryClientOptions NoRedirects = new() { AllowAutoRedirect = false };

    // Settings the test host does not take from the template. The Azure SDK reads the credential ones from the process
    // environment, which AzureCredentialsOffline narrows for the test process so that no token request leaves it; and
    // Program.cs turns the Azure Monitor exporter on when the Application Insights connection string is set.
    private static readonly HashSet<string> NotGivenToTheHost = new(StringComparer.Ordinal)
    {
        "AZURE_CLIENT_ID",
        "AZURE_TOKEN_CREDENTIALS",
        "APPLICATIONINSIGHTS_CONNECTION_STRING",
    };

    // The start of the container's settings, the line that ends them, and one setting: { name: 'X', value: ... }.
    [GeneratedRegex(@"^\s*env:\s*\[\s*$")]
    private static partial Regex ListStart();

    [GeneratedRegex(@"^\s*\]\s*$")]
    private static partial Regex ListEnd();

    [GeneratedRegex(@"^\s*\{\s*name:\s*'(?<name>[^']+)'\s*,\s*value:")]
    private static partial Regex SettingLine();

    // A group of settings that exists only when a flag holds: ...(!demoModeEnabled ? [ ... ] : [])
    [GeneratedRegex(@"^\s*\.\.\.\(\s*(?<negated>!?)\s*(?<flag>\w+)\s*\?\s*\[\s*$")]
    private static partial Regex ConditionalStart();

    [GeneratedRegex(@"^\s*\]\s*:\s*\[\s*\]\s*\)\s*$")]
    private static partial Regex ConditionalEnd();

    // Program.cs reads some settings from a configuration key first and from the environment variable the template sets
    // second: builder.Configuration["KeyVault:Uri"] ?? Environment.GetEnvironmentVariable("KEYVAULT_URI").
    [GeneratedRegex("""\["(?<key>[^"]+)"\]\s*\?\?\s*Environment\.GetEnvironmentVariable\("(?<variable>[^"]+)"\)""")]
    private static partial Regex EnvironmentFallback();

    [Fact]
    public async Task ANonDemoHost_StartsAndAnswers_WithOnlyTheSettingsTheTemplateProvides()
    {
        var provided = TemplateSettings(demoMode: false);
        var errors = new ErrorLog();
        await using var factory = NonDemoHost(HostSettings(provided), errors);
        using var client = factory.CreateClient(NoRedirects);

        using var live = await client.GetAsync("/health/live", TestContext.Current.CancellationToken);
        using var ready = await client.GetAsync("/health/ready", TestContext.Current.CancellationToken);
        using var portal = await client.GetAsync("/", TestContext.Current.CancellationToken);

        Assert.True(live.StatusCode is HttpStatusCode.OK, Explain("/health/live", live.StatusCode, provided, errors));
        Assert.True(ready.StatusCode is HttpStatusCode.OK, Explain("/health/ready", ready.StatusCode, provided, errors));
        Assert.True(
            portal.StatusCode is HttpStatusCode.Redirect or HttpStatusCode.Unauthorized,
            Explain("/", portal.StatusCode, provided, errors));
        if (portal.StatusCode is HttpStatusCode.Redirect)
        {
            // The sign-in asks for the client id the template passed in.
            var location = portal.Headers.Location?.OriginalString;
            Assert.StartsWith(TestIdentityProvider.AuthorizationEndpoint, location, StringComparison.Ordinal);
            Assert.Contains($"client_id={ZeroGuid}", location, StringComparison.Ordinal);
        }

        Assert.Empty(errors.Errors);
    }

    [Fact]
    public void TheEntraSettings_ReachTheContainerOutsideDemoModeOnly()
    {
        var demo = TemplateSettings(demoMode: true);
        var nonDemo = TemplateSettings(demoMode: false);

        Assert.All(EntraSettings, setting => Assert.DoesNotContain(setting, demo));
        Assert.All(EntraSettings, setting => Assert.Contains(setting, nonDemo));
    }

    // The names of the container's settings for a deployment with the template's defaults: conditional groups count when
    // their flag holds. A condition the test cannot evaluate fails it, so a new one is decided here and not skipped.
    private static List<string> TemplateSettings(bool demoMode)
    {
        var flags = new Dictionary<string, bool>(StringComparer.Ordinal)
        {
            ["demoModeEnabled"] = demoMode,
            ["persistDataProtectionKeys"] = false,
            ["scanResultsEnabled"] = false,
        };
        var lines = File.ReadAllLines(Path.Combine(AppContext.BaseDirectory, "Bicep", "control-plane.bicep"));
        var start = Array.FindIndex(lines, line => ListStart().IsMatch(line));
        Assert.True(start >= 0, "control-plane.bicep has no `env: [` list for the container.");

        var settings = new List<string>();
        var groupApplies = new Stack<bool>();
        foreach (var line in lines.Skip(start + 1))
        {
            if (string.IsNullOrWhiteSpace(line) || line.TrimStart().StartsWith("//", StringComparison.Ordinal))
            {
                continue;
            }

            if (ConditionalStart().Match(line) is { Success: true } group)
            {
                var flag = group.Groups["flag"].Value;
                if (!flags.TryGetValue(flag, out var holds))
                {
                    throw new InvalidOperationException(
                        $"A container setting depends on `{flag}` in control-plane.bicep, and this test cannot evaluate it.");
                }

                groupApplies.Push(group.Groups["negated"].Value.Length == 0 ? holds : !holds);
            }
            else if (ConditionalEnd().IsMatch(line))
            {
                groupApplies.Pop();
            }
            else if (ListEnd().IsMatch(line))
            {
                return settings;
            }
            else if (SettingLine().Match(line) is { Success: true } setting)
            {
                if (groupApplies.All(applies => applies))
                {
                    settings.Add(setting.Groups["name"].Value);
                }
            }
            else
            {
                throw new InvalidOperationException($"This test cannot read the container's settings from: {line.Trim()}");
            }
        }

        throw new InvalidOperationException("The container's `env` list in control-plane.bicep does not end.");
    }

    // What the container's environment becomes for the host: a setting is a configuration key as .NET reads environment
    // variables (a double underscore is a colon, and the host's own prefix is dropped), or the key Program.cs reads first
    // for a variable that it also reads straight from the environment (the test cannot set a process variable without
    // reaching every test that runs beside it).
    private static List<KeyValuePair<string, string>> HostSettings(IEnumerable<string> templateSettings)
    {
        var program = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Source", "Program.cs"));
        var fallbacks = EnvironmentFallback().Matches(program)
            .ToDictionary(match => match.Groups["variable"].Value, match => match.Groups["key"].Value, StringComparer.Ordinal);

        return
        [
            .. templateSettings
                .Where(setting => !NotGivenToTheHost.Contains(setting))
                .Select(setting => KeyValuePair.Create(ConfigurationKey(setting, fallbacks), PlaceholderFor(setting))),
        ];
    }

    private static string ConfigurationKey(string setting, Dictionary<string, string> fallbacks)
    {
        if (fallbacks.TryGetValue(setting, out var key))
        {
            return key;
        }

        if (setting.Contains("__", StringComparison.Ordinal))
        {
            return setting.Replace("__", ":", StringComparison.Ordinal);
        }

        if (setting.StartsWith(HostPrefix, StringComparison.Ordinal))
        {
            return setting[HostPrefix.Length..];
        }

        throw new InvalidOperationException($"This test cannot tell how the app reads the setting {setting}.");
    }

    // The value each setting holds in a pilot, as far as the host needs one to start. A setting the test has no value
    // for fails it, so that whoever adds one says what the host needs.
    private static string PlaceholderFor(string setting) => setting switch
    {
        "ASPNETCORE_ENVIRONMENT" => "Staging",
        "ASPNETCORE_FORWARDEDHEADERS_ENABLED" => "true",
        "Forge__DemoMode" or "Forge__Auth__PlatformSignIn" => "false",
        "Forge__Licensing__ChartsEdition" => nameof(ChartsLicenseEdition.Community),
        InstanceSetting => TestIdentityProvider.Instance,
        ClientCredentialSourceSetting => "SignedAssertionFromManagedIdentity",
        ClientIdSetting or TenantIdSetting or ManagedIdentityClientIdSetting or "PARTNER_ACR_SUBSCRIPTION_ID" => ZeroGuid,
        "KEYVAULT_URI" or "MANIFEST_SEAL_STORAGE_URL" or "COSMOS_ENDPOINT" => PlaceholderUrl,
        "COSMOS_DATABASE" or "MANIFEST_SIGNING_KEY_NAME" or "MANIFEST_SEAL_CONTAINER_NAME" or "PARTNER_ACR_RESOURCE_GROUP" => "placeholder",
        "AzureAd__Domain" or "PARTNER_ACR_REGISTRY_NAME" => string.Empty,
        _ => throw new InvalidOperationException($"This test has no placeholder value for the setting {setting}."),
    };

    // The real app as the pilot runs it (Staging, demo mode off), with Entra ID, the Cosmos DB start-up and the readiness
    // checks of its dependencies (Cosmos DB, Key Vault, the seal store) stubbed the way TestHosts.RealDeployment does, and
    // none of that method's settings, which would hide one the template fails to give: the stubs are repeated here. The
    // Azure credentials stay offline (AzureCredentialsOffline).
    private static WebApplicationFactory<Program> NonDemoHost(IEnumerable<KeyValuePair<string, string>> settings, ErrorLog errors) =>
        TestHosts.Create("Staging", demoMode: false).WithWebHostBuilder(builder =>
        {
            foreach (var (key, value) in settings)
            {
                builder.UseSetting(key, value);
            }

            builder.ConfigureLogging(logging => logging.AddProvider(errors));
            builder.ConfigureTestServices(services =>
            {
                var initializers = services
                    .Where(d => d.ServiceType == typeof(IHostedService)
                        && d.ImplementationType == typeof(CosmosInitializerHostedService))
                    .ToList();
                initializers.ForEach(d => services.Remove(d));

                services.PostConfigure<HealthCheckServiceOptions>(options =>
                {
                    foreach (var check in options.Registrations.Where(r => DependencyChecks.Contains(r.Name, StringComparer.Ordinal)))
                    {
                        check.Factory = _ => new StubHealthyCheck();
                    }
                });

                services.PostConfigure<JwtBearerOptions>(
                    JwtBearerDefaults.AuthenticationScheme, TestIdentityProvider.TrustTestTokens);
                services.PostConfigure<OpenIdConnectOptions>(
                    OpenIdConnectDefaults.AuthenticationScheme, TestIdentityProvider.UseForSignIn);
            });
        });

    private static string Explain(string path, HttpStatusCode status, IEnumerable<string> provided, ErrorLog errors) =>
        $"{path} answered {(int)status} {status}. The template gave the container: {string.Join(", ", provided)}. " +
        $"Errors logged: {string.Join(" | ", errors.Errors)}";

    private sealed class StubHealthyCheck : IHealthCheck
    {
        public Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default) =>
            Task.FromResult(HealthCheckResult.Healthy());
    }

    // The exceptions the host logs (an unhandled one is logged by the exception handler), with their text, so that a failed
    // request says why.
    private sealed class ErrorLog : ILoggerProvider
    {
        private readonly ConcurrentQueue<string> _errors = new();

        public IReadOnlyCollection<string> Errors => _errors;

        public ILogger CreateLogger(string categoryName) => new Logger(categoryName, _errors);

        public void Dispose()
        {
        }

        private sealed class Logger(string category, ConcurrentQueue<string> errors) : ILogger
        {
            public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

            public bool IsEnabled(LogLevel logLevel) => logLevel >= LogLevel.Error;

            public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
            {
                if (exception is not null)
                {
                    errors.Enqueue($"{category}: {exception.GetType().Name}: {exception.Message}");
                }
            }
        }
    }
}
