using System.Security.Claims;
using System.Text.Encodings.Web;
using Microsoft.AspNetCore.Authentication;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>Options for <see cref="TestSignInHandler"/>: the app roles of the signed-in user.</summary>
internal sealed class TestSignInOptions : AuthenticationSchemeOptions
{
    public IReadOnlyList<string> Roles { get; set; } = [];
    public string? TenantId { get; set; } = TestIdentityProvider.TenantId;
}

/// <summary>
/// Plays the part of the Entra ID sign-in cookie in real-deployment tests: every request is signed in
/// as a portal user with the configured roles. Challenge and forbid still go to the app's own
/// OpenID Connect and cookie schemes, so redirects behave as deployed.
/// </summary>
internal sealed class TestSignInHandler(
    IOptionsMonitor<TestSignInOptions> options,
    ILoggerFactory logger,
    UrlEncoder encoder)
    : AuthenticationHandler<TestSignInOptions>(options, logger, encoder)
{
    public const string SchemeName = "TestSignIn";

    protected override Task<AuthenticateResult> HandleAuthenticateAsync()
    {
        var claims = new List<Claim> { new(ClaimTypes.Name, "Test User") };
        if (!string.IsNullOrWhiteSpace(Options.TenantId))
        {
            claims.Add(new Claim("tid", Options.TenantId));
        }

        claims.AddRange(Options.Roles.Select(role => new Claim(ClaimTypes.Role, role)));

        var principal = new ClaimsPrincipal(new ClaimsIdentity(claims, SchemeName));
        return Task.FromResult(AuthenticateResult.Success(new AuthenticationTicket(principal, SchemeName)));
    }
}
