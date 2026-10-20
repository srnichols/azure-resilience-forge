using System.Security.Claims;
using Forge.ControlPlane.Tests.Hosting;
using Xunit;

namespace Forge.ControlPlane.Tests.Authentication;

/// <summary>
/// What the account menu shows for each way in: the platform's Entra ID sign-in (demo mode behind
/// Container Apps built-in authentication), the app's own Entra ID sign-in, and the local demo operator.
/// </summary>
public sealed class AccountProfileTests
{
    private const string Domain = "contoso.example";

    [Fact]
    public void PlatformSignIn_ShowsTheSignedInPersonAndDirectory()
    {
        var profile = AccountProfile.From(TestPlatformPrincipal.DemoModeUser(), demoMode: true, Domain);

        Assert.Equal(TestPlatformPrincipal.Name, profile.DisplayName);
        Assert.Equal(TestPlatformPrincipal.UserName, profile.UserName);
        Assert.Equal(TestPlatformPrincipal.ObjectId, profile.ObjectId);
        Assert.Equal(TestPlatformPrincipal.TenantId, profile.TenantId);
        Assert.Equal(Domain, profile.DirectoryLabel);
        Assert.Equal(AccountSignIn.Platform, profile.SignIn);
        Assert.Equal("Microsoft Entra ID (platform sign-in)", profile.SignInLabel);
        Assert.Equal("AL", profile.Initials);
    }

    [Fact]
    public void DemoMode_RolesComeFromDemoMode()
    {
        var profile = AccountProfile.From(TestPlatformPrincipal.DemoModeUser(), demoMode: true, Domain);

        Assert.Equal(DemoAuthHandler.DemoRoles, profile.Roles);
        Assert.True(profile.RolesGrantedByDemoMode);
    }

    [Fact]
    public void LocalDemo_IsTheDemoOperator()
    {
        var user = new ClaimsPrincipal(new ClaimsIdentity(
            [new Claim(ClaimTypes.Name, "Demo Operator"), new Claim(ClaimTypes.Role, ForgeRoles.PlatformAdmin)],
            DemoAuthHandler.SchemeName));

        var profile = AccountProfile.From(user, demoMode: true, Domain);

        Assert.Equal("Demo Operator", profile.DisplayName);
        Assert.Equal("DO", profile.Initials);
        Assert.Equal(AccountSignIn.LocalDemo, profile.SignIn);
        Assert.Equal("Local demo identity", profile.SignInLabel);
        Assert.Equal("Local demo", profile.DirectoryLabel);
        Assert.Null(profile.TenantId);
        Assert.Null(profile.ObjectId);
    }

    [Fact]
    public void RealDeployment_UsesTheEntraIdTokenClaims()
    {
        var user = new ClaimsPrincipal(new ClaimsIdentity(
            [
                new Claim("name", "Grace Hopper"),
                new Claim(ClaimTypes.Upn, "grace@contoso.example"),
                new Claim("oid", "00000000-0000-0000-0000-0000000000d1"),
                new Claim("tid", "00000000-0000-0000-0000-0000000000e1"),
                new Claim("roles", ForgeRoles.Operator),
            ],
            "AuthenticationTypes.Federation",
            nameType: "preferred_username",
            roleType: "roles"));

        var profile = AccountProfile.From(user, demoMode: false, tenantDomain: null);

        Assert.Equal("Grace Hopper", profile.DisplayName);
        Assert.Equal("grace@contoso.example", profile.UserName);
        Assert.Equal("00000000-0000-0000-0000-0000000000d1", profile.ObjectId);
        Assert.Equal("00000000-0000-0000-0000-0000000000e1", profile.TenantId);
        Assert.Equal("00000000-0000-0000-0000-0000000000e1", profile.DirectoryLabel);
        Assert.Equal(AccountSignIn.EntraId, profile.SignIn);
        Assert.Equal("Microsoft Entra ID", profile.SignInLabel);
        Assert.Equal([ForgeRoles.Operator], profile.Roles);
        Assert.False(profile.RolesGrantedByDemoMode);
    }

    [Theory]
    [InlineData("Ada Lovelace", null, "Ada Lovelace", "AL")]
    [InlineData(null, "ada.lovelace@contoso.example", "ada.lovelace@contoso.example", "AL")]
    [InlineData("Cher", null, "Cher", "CH")]
    [InlineData(null, null, "Signed-in user", "SU")]
    public void DisplayName_FallsBackToTheSignInName(string? name, string? email, string displayName, string initials)
    {
        var claims = new List<Claim>();
        if (name is not null)
        {
            claims.Add(new Claim("name", name));
        }

        if (email is not null)
        {
            claims.Add(new Claim("email", email));
        }

        var profile = AccountProfile.From(new ClaimsPrincipal(new ClaimsIdentity(claims, "test")), demoMode: false, null);

        Assert.Equal(displayName, profile.DisplayName);
        Assert.Equal(initials, profile.Initials);
    }

    [Fact]
    public void PlatformSignIn_WithAnotherProvider_NamesIt()
    {
        var header = TestPlatformPrincipal.Encode(new { auth_typ = "github", claims = new[] { new { typ = "name", val = "octocat" } } });
        PlatformPrincipal.TryRead(header, out var identity);

        var profile = AccountProfile.From(new ClaimsPrincipal(identity!), demoMode: true, null);

        Assert.Equal("github (platform sign-in)", profile.SignInLabel);
    }
}
