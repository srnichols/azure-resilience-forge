using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;
using Xunit;

namespace Forge.ControlPlane.Tests.Data;

/// <summary>
/// <see cref="CosmosRepository"/> hands back the ETag an item had when it was read and sends it as <c>If-Match</c>
/// when the caller passes it back, so a read-then-update refuses to overwrite a change made in between.
/// </summary>
public sealed class CosmosRepositoryTests
{
    private static readonly PartitionKey Partners = new("partner");

    private readonly FakeCosmosContainer _cosmos = new();
    private readonly List<string> _containersAsked = [];
    private readonly CosmosRepository _repo;

    public CosmosRepositoryTests()
    {
        _repo = new CosmosRepository(name =>
        {
            _containersAsked.Add(name);
            return _cosmos.Container.Object;
        });
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task GetWithETagAsync_ReturnsTheItem_WithTheETagItHasNow()
    {
        var partner = NewPartner();
        var etag = _cosmos.Put(Partners, partner.Id, partner);

        var read = await _repo.GetWithETagAsync<CapabilityPartner>("catalogs", partner.Id, Partners, Ct);

        Assert.NotNull(read);
        Assert.Equal(partner, read.Item);
        Assert.Equal(etag, read.ETag);
        Assert.Equal(["catalogs"], _containersAsked);
    }

    [Fact]
    public async Task GetWithETagAsync_ForAnItemThatIsntThere_ReturnsNull()
    {
        var read = await _repo.GetWithETagAsync<CapabilityPartner>("catalogs", "ptnr-nobody", Partners, Ct);

        Assert.Null(read);
    }

    [Fact]
    public async Task GetAsync_StillReturnsTheItem_OrNothing()
    {
        var partner = NewPartner();
        _cosmos.Put(Partners, partner.Id, partner);

        Assert.Equal(partner, await _repo.GetAsync<CapabilityPartner>("catalogs", partner.Id, Partners, Ct));
        Assert.Null(await _repo.GetAsync<CapabilityPartner>("catalogs", "ptnr-nobody", Partners, Ct));
    }

    [Fact]
    public async Task UpdateAsync_WithTheETagThatWasRead_ReplacesTheItem_AndTheItemGetsANewETag()
    {
        var partner = NewPartner();
        var read = _cosmos.Put(Partners, partner.Id, partner);

        await _repo.UpdateAsync("catalogs", partner.Id, partner with { Notes = "changed" }, Partners, read, Ct);

        Assert.Equal([read], _cosmos.ReplaceETags);
        Assert.Equal("changed", _cosmos.Peek<CapabilityPartner>(Partners, partner.Id)!.Notes);
        Assert.NotEqual(read, _cosmos.ETagOf(Partners, partner.Id));
    }

    [Fact]
    public async Task UpdateAsync_WithAnETagThatIsOutOfDate_IsRefusedWith412_AndChangesNothing()
    {
        var partner = NewPartner();
        var stale = _cosmos.Put(Partners, partner.Id, partner);
        _cosmos.Put(Partners, partner.Id, partner with { Notes = "someone else's edit" });

        var refusal = await Assert.ThrowsAsync<CosmosException>(() =>
            _repo.UpdateAsync("catalogs", partner.Id, partner with { Notes = "mine" }, Partners, stale, Ct));

        Assert.Equal(System.Net.HttpStatusCode.PreconditionFailed, refusal.StatusCode);
        Assert.Equal("someone else's edit", _cosmos.Peek<CapabilityPartner>(Partners, partner.Id)!.Notes);
    }

    [Fact]
    public async Task UpdateAsync_WithoutAnETag_SendsNoCondition()
    {
        var partner = NewPartner();
        _cosmos.Put(Partners, partner.Id, partner);

        await _repo.UpdateAsync("catalogs", partner.Id, partner with { Notes = "unconditional" }, Partners, etag: null, ct: Ct);

        Assert.Equal<string?[]>([null], [.. _cosmos.ReplaceETags]);
    }

    private static CapabilityPartner NewPartner() => new()
    {
        Id = "ptnr-test01",
        Name = "Acme Backup",
        Tier = "standard",
        ContactEmail = "partners@acme.example",
        Status = PartnerStatus.Active,
    };
}
