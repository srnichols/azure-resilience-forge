using System.Security.Claims;
using System.Text.Encodings.Web;
using Microsoft.AspNetCore.Authentication;
using Microsoft.Extensions.Options;

namespace Forge.ControlPlane;

/// <summary>
/// Demo-mode authentication handler (<see cref="ForgeOptions.DemoMode"/>, ADR-023). Every identity it
/// signs in gets the demo roles (<c>platform.admin</c> and <c>operator</c>), so [Authorize] on pages,
/// GraphQL resolvers and MCP tools passes. Registered only when demo mode is on, and demo mode is
/// refused in the Production environment.
/// <list type="bullet">
/// <item>Behind Container Apps built-in authentication (<see cref="ForgeAuthOptions.PlatformSignIn"/>):
/// the identity the platform signed in, read from <see cref="PlatformPrincipal"/>. A request without
/// one is anonymous: it reached the app around the platform's sign-in (an excluded path), so it must
/// not become an administrator.</item>
/// <item>Otherwise (local runs): a synthetic demo operator, with no login.</item>
/// </list>
/// </summary>
public sealed partial class DemoAuthHandler(
    IOptionsMonitor<AuthenticationSchemeOptions> options,
    IOptions<ForgeOptions> forgeOptions,
    ILoggerFactory logger,
    UrlEncoder encoder)
    : AuthenticationHandler<AuthenticationSchemeOptions>(options, logger, encoder)
{
    /// <summary>Authentication scheme name used when demo mode is on.</summary>
    public const string SchemeName = "Demo";

    /// <summary>The roles demo mode grants every identity it signs in.</summary>
    public static readonly IReadOnlyList<string> DemoRoles = [ForgeRoles.PlatformAdmin, ForgeRoles.Operator];

    /// <summary>Grants <paramref name="identity"/> the <see cref="DemoRoles"/>.</summary>
    public static void AddDemoRoles(ClaimsIdentity identity)
    {
        ArgumentNullException.ThrowIfNull(identity);
        identity.AddClaims(DemoRoles.Select(role => new Claim(identity.RoleClaimType, role)));
    }

    protected override Task<AuthenticateResult> HandleAuthenticateAsync()
    {
        if (!forgeOptions.Value.Auth.PlatformSignIn)
        {
            return Task.FromResult(SignIn(LocalDemoOperator()));
        }

        var status = PlatformPrincipal.TryRead(Request.Headers[PlatformPrincipal.HeaderName], out var identity);
        if (status == PlatformPrincipalStatus.Valid)
        {
            return Task.FromResult(SignIn(identity!));
        }

        if (status != PlatformPrincipalStatus.Missing)
        {
            LogPlatformPrincipalIgnored(Logger, PlatformPrincipal.HeaderName, status);
        }

        return Task.FromResult(AuthenticateResult.NoResult());
    }

    private ClaimsIdentity LocalDemoOperator() => new(
        [
            new Claim(ClaimTypes.NameIdentifier, "demo-operator"),
            new Claim(ClaimTypes.Name, "Demo Operator"),
        ],
        Scheme.Name);

    private AuthenticateResult SignIn(ClaimsIdentity identity)
    {
        AddDemoRoles(identity);
        return AuthenticateResult.Success(new AuthenticationTicket(new ClaimsPrincipal(identity), Scheme.Name));
    }

    // Never log the header or its claims: they identify a person.
    [LoggerMessage(EventId = 1, Level = LogLevel.Warning,
        Message = "Ignored the {Header} header ({Status}); the request is anonymous.")]
    private static partial void LogPlatformPrincipalIgnored(ILogger logger, string header, PlatformPrincipalStatus status);
}
