using System.Security.Claims;
using System.Text;
using System.Text.Json;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Builds the <c>X-MS-CLIENT-PRINCIPAL</c> header the way Container Apps built-in authentication
/// sends it after a Microsoft Entra ID sign-in: base64-encoded JSON with long claim types for the
/// object and tenant IDs, and the token's own role claims.
/// </summary>
internal static class TestPlatformPrincipal
{
    public const string Name = "Ada Lovelace";
    public const string UserName = "ada@contoso.example";
    public const string ObjectId = "00000000-0000-0000-0000-0000000000b1";
    private const string FictionalTenantGuid = "00000000-0000-0000-0000-0000000000c1";
    public const string TenantId = FictionalTenantGuid;

    /// <summary>A role claim from the token; demo mode must not take roles from the platform.</summary>
    public const string TokenRole = "Forge.Automation";

    public static string Header(string name = Name) => Encode(new
    {
        auth_typ = "aad",
        name_typ = ClaimTypes.Email,
        role_typ = ClaimTypes.Role,
        claims = new object[]
        {
            new { typ = "name", val = name },
            new { typ = "preferred_username", val = UserName },
            new { typ = "http://schemas.microsoft.com/identity/claims/objectidentifier", val = ObjectId },
            new { typ = "http://schemas.microsoft.com/identity/claims/tenantid", val = TenantId },
            new { typ = "roles", val = TokenRole },
        },
    });

    public static string Encode(object principal) =>
        Convert.ToBase64String(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(principal)));

    /// <summary>The user demo mode signs in for <see cref="Header"/>: the platform identity with the demo roles.</summary>
    public static ClaimsPrincipal DemoModeUser()
    {
        PlatformPrincipal.TryRead(Header(), out var identity);
        DemoAuthHandler.AddDemoRoles(identity!);
        return new ClaimsPrincipal(identity!);
    }
}
