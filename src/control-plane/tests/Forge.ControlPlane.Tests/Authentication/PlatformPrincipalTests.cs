using System.Security.Claims;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.Primitives;
using Xunit;

namespace Forge.ControlPlane.Tests.Authentication;

/// <summary>
/// Reading the identity Container Apps built-in authentication passes in <c>X-MS-CLIENT-PRINCIPAL</c>:
/// a well-formed header becomes an identity named by its <c>name</c> claim, without the token's roles;
/// anything else is refused with a reason, and never half-read.
/// </summary>
public sealed class PlatformPrincipalTests
{
    [Fact]
    public void WellFormedHeader_BecomesAnIdentity()
    {
        var status = PlatformPrincipal.TryRead(TestPlatformPrincipal.Header(), out var identity);

        Assert.Equal(PlatformPrincipalStatus.Valid, status);
        Assert.NotNull(identity);
        Assert.Equal(PlatformPrincipal.AuthenticationType, identity.AuthenticationType);
        Assert.True(identity.IsAuthenticated);
        Assert.Equal(TestPlatformPrincipal.Name, identity.Name);
        Assert.Equal(TestPlatformPrincipal.UserName, identity.FindFirst("preferred_username")?.Value);
        Assert.Equal(PlatformPrincipal.EntraIdProvider, identity.FindFirst(PlatformPrincipal.IdentityProviderClaimType)?.Value);
    }

    [Fact]
    public void BearerTokenCaller_IssuedByEntraId_SignedInWithEntraId()
    {
        // Container Apps reports auth_typ "Bearer" for token callers; the token's issuer names the provider.
        var header = TestPlatformPrincipal.Encode(new
        {
            auth_typ = "Bearer",
            claims = new object[]
            {
                new { typ = "iss", val = $"https://login.microsoftonline.com/{TestPlatformPrincipal.TenantId}/v2.0" },
                new { typ = "name", val = TestPlatformPrincipal.Name },
            },
        });

        PlatformPrincipal.TryRead(header, out var identity);

        Assert.Equal(PlatformPrincipal.EntraIdProvider, identity!.FindFirst(PlatformPrincipal.IdentityProviderClaimType)?.Value);
    }

    [Fact]
    public void TokenRoles_AreLeftOut()
    {
        PlatformPrincipal.TryRead(TestPlatformPrincipal.Header(), out var identity);

        Assert.Empty(identity!.FindAll(ClaimTypes.Role));
        Assert.Empty(identity.FindAll("roles"));
        Assert.DoesNotContain(identity.Claims, c => c.Value == TestPlatformPrincipal.TokenRole);
    }

    [Fact]
    public void ClaimsWithoutATypeOrValue_AreSkipped()
    {
        var header = TestPlatformPrincipal.Encode(new
        {
            auth_typ = "aad",
            claims = new object[]
            {
                new { typ = "name", val = TestPlatformPrincipal.Name },
                new { typ = "", val = "no type" },
                new { typ = "no value" },
            },
        });

        var status = PlatformPrincipal.TryRead(header, out var identity);

        Assert.Equal(PlatformPrincipalStatus.Valid, status);
        Assert.Equal(["name"], identity!.Claims.Select(c => c.Type).Where(t => t != PlatformPrincipal.IdentityProviderClaimType));
    }

    [Fact]
    public void NoHeader_IsMissing()
    {
        Assert.Equal(PlatformPrincipalStatus.Missing, PlatformPrincipal.TryRead(StringValues.Empty, out var identity));
        Assert.Null(identity);
    }

    [Theory]
    [InlineData("%%%not-base64%%%")]
    [InlineData("PHByaW5jaXBhbC8+")] // <principal/>
    [InlineData("bnVsbA==")] // null
    [InlineData("eyJhdXRoX3R5cCI6ImFhZCJ9")] // {"auth_typ":"aad"}: no claims
    [InlineData("eyJhdXRoX3R5cCI6ImFhZCIsImNsYWltcyI6W119")] // {"auth_typ":"aad","claims":[]}
    [InlineData("eyJjbGFpbXMiOlt7InR5cCI6Im5hbWUiLCJ2YWwiOiJBZGEifV19")] // claims without auth_typ
    public void MalformedHeader_IsRefused(string header)
    {
        Assert.Equal(PlatformPrincipalStatus.Malformed, PlatformPrincipal.TryRead(header, out var identity));
        Assert.Null(identity);
    }

    [Fact]
    public void HeaderSentTwice_IsRefused()
    {
        var header = TestPlatformPrincipal.Header();

        Assert.Equal(PlatformPrincipalStatus.Malformed, PlatformPrincipal.TryRead(new StringValues([header, header]), out _));
    }

    [Fact]
    public void OversizedHeader_IsRefusedWithoutDecoding()
    {
        var header = new string('A', PlatformPrincipal.MaxHeaderLength + 4);

        Assert.Equal(PlatformPrincipalStatus.TooLarge, PlatformPrincipal.TryRead(header, out var identity));
        Assert.Null(identity);
    }
}
