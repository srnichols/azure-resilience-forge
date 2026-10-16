using System.Buffers;
using System.Security.Claims;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Extensions.Primitives;

namespace Forge.ControlPlane;

/// <summary>Outcome of reading the <see cref="PlatformPrincipal.HeaderName"/> header.</summary>
public enum PlatformPrincipalStatus
{
    /// <summary>No header: Container Apps built-in authentication didn't sign the request in.</summary>
    Missing,

    /// <summary>Longer than <see cref="PlatformPrincipal.MaxHeaderLength"/>; not decoded.</summary>
    TooLarge,

    /// <summary>Not base64-encoded JSON with an identity provider and claims, or sent more than once.</summary>
    Malformed,

    /// <summary>Read into an identity.</summary>
    Valid,
}

/// <summary>
/// Reads the identity that Container Apps built-in authentication (Easy Auth) passes to the app.
/// The <c>X-MS-CLIENT-PRINCIPAL</c> header holds base64-encoded JSON with the identity provider
/// (<c>auth_typ</c>) and the claims of the caller's token. Container Apps sets the header on every
/// request it authenticated, from browsers and bearer-token clients alike, and doesn't let external
/// requests set it. That only holds while built-in authentication runs in front of the app, so the
/// header is read only when <see cref="ForgeAuthOptions.PlatformSignIn"/> says it does.
/// </summary>
public static class PlatformPrincipal
{
    public const string HeaderName = "X-MS-CLIENT-PRINCIPAL";

    /// <summary>Authentication type of the identities read from the header.</summary>
    public const string AuthenticationType = "PlatformSignIn";

    /// <summary>Claim that carries the identity provider: <c>aad</c> for Microsoft Entra ID.</summary>
    public const string IdentityProviderClaimType = "forge:platform_idp";

    /// <summary>Microsoft Entra ID, as Container Apps names the provider.</summary>
    public const string EntraIdProvider = "aad";

    /// <summary>The longest header read; the platform's own headers are far shorter.</summary>
    public const int MaxHeaderLength = 16 * 1024;

    // Microsoft Entra ID token issuers: v2.0 and v1.0 endpoints.
    private static readonly string[] EntraIdIssuers = ["https://login.microsoftonline.com/", "https://sts.windows.net/"];

    /// <summary>
    /// Reads the header into an identity whose name is the <c>name</c> claim. The token's own role
    /// claims are left out: the app decides roles.
    /// </summary>
    public static PlatformPrincipalStatus TryRead(StringValues header, out ClaimsIdentity? identity)
    {
        identity = null;
        if (StringValues.IsNullOrEmpty(header))
        {
            return PlatformPrincipalStatus.Missing;
        }

        if (header.Count > 1)
        {
            return PlatformPrincipalStatus.Malformed;
        }

        var encoded = header[0]!;
        if (encoded.Length > MaxHeaderLength)
        {
            return PlatformPrincipalStatus.TooLarge;
        }

        var principal = Decode(encoded);
        if (principal is not { IdentityProvider: { Length: > 0 } provider, Claims: { Count: > 0 } claims })
        {
            return PlatformPrincipalStatus.Malformed;
        }

        identity = new ClaimsIdentity(AuthenticationType, nameType: "name", roleType: ClaimTypes.Role);
        identity.AddClaim(new Claim(IdentityProviderClaimType, ProviderOf(provider, claims)));
        foreach (var claim in claims)
        {
            if (claim is { Type: { Length: > 0 } type, Value: { } value } && !IsRoleClaim(type))
            {
                identity.AddClaim(new Claim(type, value));
            }
        }

        return PlatformPrincipalStatus.Valid;
    }

    private static ClientPrincipal? Decode(string encoded)
    {
        var buffer = ArrayPool<byte>.Shared.Rent(encoded.Length);
        try
        {
            if (!Convert.TryFromBase64String(encoded, buffer, out var length))
            {
                return null;
            }

            return JsonSerializer.Deserialize(buffer.AsSpan(0, length), PlatformPrincipalJsonContext.Default.ClientPrincipal);
        }
        catch (JsonException)
        {
            return null;
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(buffer, clearArray: true);
        }
    }

    // Browser sign-ins name the provider in auth_typ ("aad"), but bearer-token callers get "Bearer";
    // the token's issuer says who issued it either way.
    private static string ProviderOf(string authType, IReadOnlyList<ClientPrincipalClaim> claims)
    {
        var issuer = claims.FirstOrDefault(claim => claim?.Type == "iss")?.Value;
        return issuer is not null && EntraIdIssuers.Any(prefix => issuer.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            ? EntraIdProvider
            : authType;
    }

    private static bool IsRoleClaim(string type) =>
        type is "roles" or "role" or ClaimTypes.Role;
}

internal sealed record ClientPrincipal(
    [property: JsonPropertyName("auth_typ")] string? IdentityProvider,
    [property: JsonPropertyName("claims")] IReadOnlyList<ClientPrincipalClaim>? Claims);

internal sealed record ClientPrincipalClaim(
    [property: JsonPropertyName("typ")] string? Type,
    [property: JsonPropertyName("val")] string? Value);

[JsonSerializable(typeof(ClientPrincipal))]
internal sealed partial class PlatformPrincipalJsonContext : JsonSerializerContext;
