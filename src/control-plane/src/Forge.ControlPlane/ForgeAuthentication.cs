using System.Security.Claims;
using Microsoft.AspNetCore.Antiforgery;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authentication.OpenIdConnect;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http.HttpResults;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Options;
using Microsoft.Identity.Web;
using ModelContextProtocol.AspNetCore.Authentication;
using ModelContextProtocol.Authentication;

namespace Forge.ControlPlane;

/// <summary>
/// Authentication and authorization for the control plane. Every non-anonymous endpoint needs a
/// signed-in caller with an accepted Forge role; real deployments also require the configured Entra tenant.
/// Explicit <c>AllowAnonymous</c> remains limited to health, discovery, static assets, sign-out and error surfaces.
/// <list type="bullet">
/// <item>Real deployments: people sign in to the portal with Entra ID (OpenID Connect, then a
/// cookie). Agents and API clients send Entra ID access tokens to /mcp, /graphql and /ws/events;
/// a 401 there carries RFC 9728 protected resource metadata, so MCP clients can find Entra ID.</item>
/// <item>Demo mode: <see cref="DemoAuthHandler"/> signs requests in with the demo roles:
/// the identity Container Apps built-in authentication passes in when
/// <see cref="ForgeAuthOptions.PlatformSignIn"/> is on, otherwise a local demo operator.</item>
/// </list>
/// </summary>
public static class ForgeAuthentication
{
    /// <summary>
    /// Policy for the agent-facing endpoints (/mcp, /graphql, /ws/events): outside demo mode, a caller
    /// authenticated by bearer token with an accepted Forge role. Browsers never attach bearer tokens
    /// on their own, so no cross-site request — WebSocket handshakes included — can ride on a portal session.
    /// </summary>
    public const string ApiPolicy = "Api";

    /// <summary>Policy for a read-capable Forge caller in any transport.</summary>
    public const string ReadPolicy = "ForgeRead";

    /// <summary>Where the portal sends a signed-in user who lacks the role a page needs.</summary>
    public const string AccessDeniedPath = "/access-denied";

    /// <summary>
    /// Ends the Container Apps built-in authentication session, then returns to the portal, which
    /// sends the visitor back to sign-in. A full page load: Blazor's router must not handle /.auth paths.
    /// </summary>
    public const string PlatformSignOutPath = "/.auth/logout?post_logout_redirect_uri=%2F";

    /// <summary>Signs out of the app's own Entra ID sign-in (real deployments; POST with an antiforgery token).</summary>
    public const string SignOutPath = "/account/sign-out";

    private const string AzureAdSection = "AzureAd";
    private const string DefaultEntraIdInstance = "https://login.microsoftonline.com/";

    /// <summary>Registers sign-in, the fallback and <see cref="ApiPolicy"/> policies, and the Blazor authentication state.</summary>
    public static IServiceCollection AddForgeAuthentication(this IServiceCollection services, IConfiguration configuration, bool demoMode)
    {
        if (demoMode)
        {
            services.AddAuthentication(DemoAuthHandler.SchemeName)
                .AddScheme<AuthenticationSchemeOptions, DemoAuthHandler>(DemoAuthHandler.SchemeName, configureOptions: null);
        }
        else
        {
            AddEntraId(services, configuration.GetSection(AzureAdSection));
            services.AddSingleton<IClaimsTransformation, ForgeTenantClaimsTransformation>();
        }

        var fallbackPolicy = new AuthorizationPolicyBuilder();
        RequireForgeReadRole(fallbackPolicy);

        services.AddAuthorizationBuilder()
            .SetFallbackPolicy(fallbackPolicy.Build())
            .AddPolicy(ReadPolicy, RequireForgeReadRole)
            .AddPolicy(ApiPolicy, policy =>
            {
                if (!demoMode)
                {
                    policy.AddAuthenticationSchemes(McpAuthenticationDefaults.AuthenticationScheme);
                }

                RequireForgeReadRole(policy);
            });

        services.AddCascadingAuthenticationState();
        return services;
    }

    /// <summary>
    /// Maps <see cref="SignOutPath"/> in real deployments: it clears the portal cookie and ends the
    /// Entra ID session, then lands on the portal, or on <see cref="PlatformSignOutPath"/> when the app
    /// also runs behind Container Apps built-in authentication. Demo identities have no app session:
    /// they sign out through the platform, or not at all.
    /// </summary>
    public static IEndpointRouteBuilder MapForgeAccountEndpoints(this IEndpointRouteBuilder endpoints, bool demoMode)
    {
        if (demoMode)
        {
            return endpoints;
        }

        // Anonymous, so an expired session can still sign out; the antiforgery token stops other sites.
        // A refused request keeps its 400: the HTML Not Found page is for browsing, not for this POST.
        endpoints.MapPost(SignOutPath, SignOut)
            .WithMetadata(new RequireAntiforgeryTokenAttribute(), new SkipStatusCodePagesAttribute())
            .AllowAnonymous();

        return endpoints;
    }

    // The antiforgery middleware only records its verdict; an endpoint that binds no form must check it.
    private static Results<SignOutHttpResult, BadRequest> SignOut(HttpContext context, IOptions<ForgeOptions> forge) =>
        context.Features.Get<IAntiforgeryValidationFeature>() is { IsValid: true }
            ? TypedResults.SignOut(
                new AuthenticationProperties { RedirectUri = forge.Value.Auth.PlatformSignIn ? PlatformSignOutPath : "/" },
                [CookieAuthenticationDefaults.AuthenticationScheme, OpenIdConnectDefaults.AuthenticationScheme])
            : TypedResults.BadRequest();

    private static void RequireForgeReadRole(AuthorizationPolicyBuilder policy) =>
        policy
            .RequireAuthenticatedUser()
            .RequireRole(ForgeRoles.ReadAccess.Split(','));

    private static void AddEntraId(IServiceCollection services, IConfigurationSection azureAd)
    {
        // Portal: Entra ID sign-in redirect, then the session cookie.
        services.AddAuthentication(OpenIdConnectDefaults.AuthenticationScheme)
            .AddMicrosoftIdentityWebApp(azureAd);
        services.Configure<CookieAuthenticationOptions>(
            CookieAuthenticationDefaults.AuthenticationScheme,
            options => options.AccessDeniedPath = AccessDeniedPath);

        // Agents and API clients: Entra ID access tokens for this app. The MCP scheme authenticates
        // through the JWT bearer scheme and answers challenges with the resource metadata.
        services.AddAuthentication()
            .AddMicrosoftIdentityWebApi(azureAd, JwtBearerDefaults.AuthenticationScheme);
        services.AddAuthentication()
            .AddMcp(options =>
            {
                options.ForwardAuthenticate = JwtBearerDefaults.AuthenticationScheme;
                options.ResourceMetadata = new ProtectedResourceMetadata
                {
                    ResourceName = "Forge Control Plane",
                    AuthorizationServers = { EntraIdIssuer(azureAd) },
                    ScopesSupported = { $"api://{azureAd["ClientId"]}/.default" },
                };
            });
    }

    private static string EntraIdIssuer(IConfigurationSection azureAd)
    {
        var instance = azureAd["Instance"] ?? DefaultEntraIdInstance;
        return $"{instance.TrimEnd('/')}/{azureAd["TenantId"]}/v2.0";
    }
}

/// <summary>
/// Enforces the configured-tenant boundary for real deployments after either bearer-token or sign-in authentication.
/// A role-bearing principal without the expected tenant becomes anonymous before authorization runs.
/// </summary>
internal sealed class ForgeTenantClaimsTransformation(IConfiguration configuration) : IClaimsTransformation
{
    private readonly string? _configuredTenantId = configuration["AzureAd:TenantId"];

    public Task<ClaimsPrincipal> TransformAsync(ClaimsPrincipal principal)
    {
        var authenticatedIdentities = principal.Identities
            .Where(identity => identity.IsAuthenticated)
            .ToArray();
        if (authenticatedIdentities.Length == 0)
        {
            return Task.FromResult(new ClaimsPrincipal(new ClaimsIdentity()));
        }

        var hasExpectedTenant = !string.IsNullOrWhiteSpace(_configuredTenantId)
            && authenticatedIdentities.All(identity =>
                string.Equals(
                    new ClaimsPrincipal(identity).GetTenantId(),
                    _configuredTenantId,
                    StringComparison.OrdinalIgnoreCase));

        return hasExpectedTenant
            ? Task.FromResult(new ClaimsPrincipal(authenticatedIdentities))
            : Task.FromResult(new ClaimsPrincipal(new ClaimsIdentity()));
    }
}
