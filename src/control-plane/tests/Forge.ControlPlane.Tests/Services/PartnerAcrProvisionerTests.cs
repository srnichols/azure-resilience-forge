using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Covers the partner-id validation rules and the in-memory provisioner
/// contract used by the partner ACR scope-map provisioner.
/// </summary>
public class PartnerAcrProvisionerTests
{
    private static readonly string[] AcmeLeastPrivilegeActions =
    [
        "repositories/partner/acme/*/content/read",
        "repositories/partner/acme/*/content/write",
        "repositories/partner/acme/*/content/delete",
        "repositories/partner/acme/*/metadata/read",
        "repositories/partner/acme/*/metadata/write",
    ];

    [Theory]
    [InlineData("acme")]
    [InlineData("litware")]
    [InlineData("acme-corp")]
    [InlineData("vendor-1")]
    [InlineData("a1b2c3d4")]
    public void PartnerId_Validate_AcceptsLegalIds(string id)
    {
        Assert.Equal(id, PartnerId.Validate(id));
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("ab")]                                  // < 4 chars
    [InlineData("-acme")]                               // leading dash
    [InlineData("acme-")]                               // trailing dash
    [InlineData("ACME")]                                // uppercase
    [InlineData("acme_corp")]                           // underscore
    [InlineData("acme.corp")]                           // dot
    [InlineData("acmeacmeacmeacmeacmeacmeacmeacmeacme")] // > 32 chars
    public void PartnerId_Validate_RejectsIllegalIds(string id)
    {
        Assert.Throws<ArgumentException>(() => PartnerId.Validate(id));
    }

    [Fact]
    public void PartnerId_BuildActions_MatchesBicepLeastPrivilegeSet()
    {
        var actions = PartnerId.BuildActions("acme");
        Assert.Equal(AcmeLeastPrivilegeActions, actions);
    }

    [Fact]
    public async Task EnsureScopeMapAsync_ReturnsStableNameAndActions()
    {
        var sut = new InMemoryPartnerAcrProvisioner();
        var result = await sut.EnsureScopeMapAsync("acme", TestContext.Current.CancellationToken);

        Assert.Equal("partner-acme", result.ScopeMapName);
        Assert.Equal("partner/acme", result.RepositoryPrefix);
        Assert.Equal(PartnerId.BuildActions("acme"), result.Actions);
        Assert.StartsWith("memory://", result.ScopeMapId);
    }

    [Fact]
    public async Task EnsureScopeMapAsync_IsIdempotent()
    {
        var sut = new InMemoryPartnerAcrProvisioner();
        var first = await sut.EnsureScopeMapAsync("acme", TestContext.Current.CancellationToken);
        var second = await sut.EnsureScopeMapAsync("acme", TestContext.Current.CancellationToken);

        Assert.Equal(first.ScopeMapId, second.ScopeMapId);
        Assert.Same(first.Actions, second.Actions);
    }

    [Fact]
    public async Task DeleteScopeMapAsync_ReturnsTrueWhenPresentFalseOtherwise()
    {
        var sut = new InMemoryPartnerAcrProvisioner();
        Assert.False(await sut.DeleteScopeMapAsync("acme", TestContext.Current.CancellationToken));

        await sut.EnsureScopeMapAsync("acme", TestContext.Current.CancellationToken);
        Assert.True(await sut.DeleteScopeMapAsync("acme", TestContext.Current.CancellationToken));
        Assert.False(await sut.DeleteScopeMapAsync("acme", TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task EnsureScopeMapAsync_RejectsInvalidPartnerId()
    {
        var sut = new InMemoryPartnerAcrProvisioner();
        await Assert.ThrowsAsync<ArgumentException>(() => sut.EnsureScopeMapAsync("AB", TestContext.Current.CancellationToken));
    }
}
