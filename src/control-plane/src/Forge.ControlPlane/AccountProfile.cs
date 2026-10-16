using System.Security.Claims;
using Microsoft.Identity.Web;

namespace Forge.ControlPlane;

/// <summary>How the signed-in user got into the portal.</summary>
public enum AccountSignIn
{
    /// <summary>Container Apps built-in authentication signed the user in (<see cref="PlatformPrincipal"/>).</summary>
    Platform,

    /// <summary>The app's own Microsoft Entra ID sign-in (real deployments).</summary>
    EntraId,

    /// <summary>The synthetic demo operator of a local demo-mode run.</summary>
    LocalDemo,
}

/// <summary>
/// Who is signed in, as the account menu shows it. Display only: access is decided by the platform's
/// sign-in policy and the app's authorization policies, never by this.
/// </summary>
public sealed record AccountProfile
{
    private const string FallbackDisplayName = "Signed-in user";

    // Entra ID v2 tokens carry preferred_username; v1 tokens and other providers fall back to UPN or email.
    private static readonly string[] UserNameClaimTypes =
        ["preferred_username", ClaimTypes.Upn, "upn", "email", ClaimTypes.Email];

    public required string DisplayName { get; init; }

    /// <summary>Sign-in name: UPN or email.</summary>
    public string? UserName { get; init; }

    /// <summary>The directory's domain, from <c>AzureAd:Domain</c>.</summary>
    public string? TenantDomain { get; init; }

    public string? TenantId { get; init; }

    public string? ObjectId { get; init; }

    public required AccountSignIn SignIn { get; init; }

    /// <summary>The platform's identity provider, for <see cref="AccountSignIn.Platform"/>.</summary>
    public string? IdentityProvider { get; init; }

    public required IReadOnlyList<string> Roles { get; init; }

    /// <summary>The roles come from demo mode, not from the directory.</summary>
    public bool RolesGrantedByDemoMode { get; init; }

    public string Initials => InitialsOf(DisplayName);

    /// <summary>The second line of the header button: which directory, or the local demo.</summary>
    public string DirectoryLabel => SignIn == AccountSignIn.LocalDemo
        ? "Local demo"
        : TenantDomain ?? TenantId ?? "Microsoft Entra ID";

    public string SignInLabel => SignIn switch
    {
        AccountSignIn.Platform when IdentityProvider == PlatformPrincipal.EntraIdProvider
            => "Microsoft Entra ID (platform sign-in)",
        AccountSignIn.Platform => $"{IdentityProvider} (platform sign-in)",
        AccountSignIn.EntraId => "Microsoft Entra ID",
        _ => "Local demo identity",
    };

    /// <summary>Reads the profile from the signed-in user.</summary>
    public static AccountProfile From(ClaimsPrincipal user, bool demoMode, string? tenantDomain)
    {
        ArgumentNullException.ThrowIfNull(user);

        var userName = UserNameClaimTypes.Select(user.FindFirstValue).FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));
        var displayName = new[] { user.FindFirstValue("name"), user.Identity?.Name, userName }
            .FirstOrDefault(v => !string.IsNullOrWhiteSpace(v)) ?? FallbackDisplayName;

        return new AccountProfile
        {
            DisplayName = displayName,
            UserName = userName,
            TenantDomain = string.IsNullOrWhiteSpace(tenantDomain) ? null : tenantDomain,
            TenantId = user.GetTenantId(),
            ObjectId = user.GetObjectId(),
            SignIn = SignInOf(user, demoMode),
            IdentityProvider = user.FindFirstValue(PlatformPrincipal.IdentityProviderClaimType),
            Roles = user.Identities
                .SelectMany(identity => identity.FindAll(identity.RoleClaimType))
                .Select(claim => claim.Value)
                .Distinct(StringComparer.Ordinal)
                .ToList(),
            RolesGrantedByDemoMode = demoMode,
        };
    }

    private static AccountSignIn SignInOf(ClaimsPrincipal user, bool demoMode)
    {
        if (!demoMode)
        {
            return AccountSignIn.EntraId;
        }

        return user.Identity?.AuthenticationType == PlatformPrincipal.AuthenticationType
            ? AccountSignIn.Platform
            : AccountSignIn.LocalDemo;
    }

    // "Ada Lovelace" -> "AL"; "ada@contoso.com" -> "AD"; one word -> its first two letters.
    private static string InitialsOf(string name)
    {
        var words = name.Split('@')[0].Split([' ', '.', '_', '-'], StringSplitOptions.RemoveEmptyEntries);
        var initials = words.Length switch
        {
            0 => "?",
            1 => words[0][..Math.Min(2, words[0].Length)],
            _ => $"{words[0][0]}{words[^1][0]}",
        };

        return initials.ToUpperInvariant();
    }
}
