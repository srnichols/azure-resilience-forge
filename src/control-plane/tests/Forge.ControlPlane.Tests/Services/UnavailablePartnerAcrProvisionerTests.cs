using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The provisioner of a real deployment with no Premium partner registry: registering a partner is refused at once with
/// what to configure, instead of an in-memory scope map telling a partner it has registry access that does not exist.
/// </summary>
public sealed class UnavailablePartnerAcrProvisionerTests
{
    private readonly UnavailablePartnerAcrProvisioner _sut = new();

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task Ensuring_IsRefusedAtOnce_AndSaysWhatToConfigure()
    {
        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => _sut.EnsureScopeMapAsync("ptnr-acme01", Ct));

        Assert.Contains("Premium", refusal.Message, StringComparison.Ordinal);
        Assert.Contains("PartnerAcr:RegistryName", refusal.Message, StringComparison.Ordinal);
        Assert.Equal(UnavailablePartnerAcrProvisioner.RefusalMessage, refusal.Message);
    }

    [Fact]
    public async Task Ensuring_IsASafeRefusalForACaller_NotAnUnexpectedFailure()
    {
        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => _sut.EnsureScopeMapAsync("ptnr-acme01", Ct));

        Assert.Equal(ServiceErrorKind.BusinessRule, ServiceErrors.KindOf(refusal));
        Assert.True(ServiceErrors.IsRefusal(refusal));
    }

    [Fact]
    public async Task AnInvalidPartnerId_IsAnArgumentError_BeforeAnythingElse()
    {
        await Assert.ThrowsAsync<ArgumentException>(() => _sut.EnsureScopeMapAsync("X", Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => _sut.DeleteScopeMapAsync("X", Ct));
    }

    [Fact]
    public async Task Deleting_FindsNothingToDelete_BecauseNothingWasEverCreated()
    {
        Assert.False(await _sut.DeleteScopeMapAsync("ptnr-acme01", Ct));
    }
}
