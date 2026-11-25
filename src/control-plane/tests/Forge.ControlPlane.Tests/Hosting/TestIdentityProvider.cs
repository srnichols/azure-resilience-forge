using System.Security.Cryptography;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authentication.OpenIdConnect;
using Microsoft.IdentityModel.JsonWebTokens;
using Microsoft.IdentityModel.Protocols;
using Microsoft.IdentityModel.Protocols.OpenIdConnect;
using Microsoft.IdentityModel.Tokens;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Stands in for Entra ID in real-deployment tests: issues bearer tokens signed with a per-run key,
/// and gives the app's OpenID Connect and JWT bearer schemes a fixed configuration, so no test
/// fetches metadata from login.microsoftonline.com.
/// </summary>
internal static class TestIdentityProvider
{
    public const string Instance = "https://login.microsoftonline.com/";
    public const string TenantId = "configured-tenant";
    public const string ForeignTenantId = "foreign-tenant";
    public const string ClientId = "configured-client";

    /// <summary>The app that requested the token (an agent, a pipeline, or a CLI).</summary>
    public const string CallerClientId = "caller-client";
    public const string Issuer = $"{Instance}{TenantId}/v2.0";
    public const string AuthorizationEndpoint = $"{Instance}{TenantId}/oauth2/v2.0/authorize";
    public const string EndSessionEndpoint = $"{Instance}{TenantId}/oauth2/v2.0/logout";

    private static readonly SymmetricSecurityKey SigningKey = new(RandomNumberGenerator.GetBytes(32));

    /// <summary>
    /// An Entra ID v2.0 access token for this app, shaped like the real ones: the audience is the
    /// client ID, and <c>ver</c> is 2.0. With app roles it carries a <c>roles</c> claim; without, it
    /// is a delegated token with only a <c>scp</c> claim, like a signed-in user with no role assigned.
    /// </summary>
    public static string CreateToken(params string[] roles) =>
        CreateTokenForTenant(TenantId, roles);

    public static string CreateTokenForTenant(string? tenantId, params string[] roles)
    {
        var claims = new Dictionary<string, object>
        {
            ["ver"] = "2.0",
            ["azp"] = CallerClientId,
            ["oid"] = "00000000-0000-0000-0000-0000000000a1",
            ["name"] = "Test Agent",
        };
        if (!string.IsNullOrWhiteSpace(tenantId))
        {
            claims["tid"] = tenantId;
        }

        if (roles.Length > 0)
        {
            claims["roles"] = roles;
        }
        else
        {
            claims["scp"] = "user_impersonation";
        }

        return new JsonWebTokenHandler().CreateToken(new SecurityTokenDescriptor
        {
            Issuer = Issuer,
            Audience = ClientId,
            Expires = DateTime.UtcNow.AddMinutes(10),
            Claims = claims,
            SigningCredentials = new SigningCredentials(SigningKey, SecurityAlgorithms.HmacSha256),
        });
    }

    /// <summary>Makes the JWT bearer scheme accept <see cref="CreateToken"/> tokens.</summary>
    public static void TrustTestTokens(JwtBearerOptions options)
    {
        var configuration = new OpenIdConnectConfiguration { Issuer = Issuer };
        configuration.SigningKeys.Add(SigningKey);
        UseStaticConfiguration(options, configuration);

        // Microsoft.Identity.Web's Entra issuer validator downloads instance metadata; the issuer is fixed here.
        options.TokenValidationParameters.IssuerValidator = null;
        options.TokenValidationParameters.ValidIssuer = Issuer;
    }

    /// <summary>Points the OpenID Connect scheme at this provider, so a sign-in challenge needs no metadata.</summary>
    public static void UseForSignIn(OpenIdConnectOptions options)
    {
        options.Configuration = new OpenIdConnectConfiguration
        {
            Issuer = Issuer,
            AuthorizationEndpoint = AuthorizationEndpoint,
            TokenEndpoint = $"{Instance}{TenantId}/oauth2/v2.0/token",
            EndSessionEndpoint = EndSessionEndpoint,
        };
        options.ConfigurationManager = new StaticConfigurationManager<OpenIdConnectConfiguration>(options.Configuration);
    }

    private static void UseStaticConfiguration(JwtBearerOptions options, OpenIdConnectConfiguration configuration)
    {
        options.Configuration = configuration;
        options.ConfigurationManager = new StaticConfigurationManager<OpenIdConnectConfiguration>(configuration);
    }
}
