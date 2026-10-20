using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Verifies <see cref="BrandingService"/> resolution rules:
///   1. Blob-backed brand wins over catalog brand when both exist.
///   2. Catalog brand is used when blob returns null.
///   3. Forge default is used when partner exists but has no brand at all.
///   4. Unknown partner keeps the current brand (no-op + warning).
///   5. Null/whitespace partnerId resets to default.
///   6. Both lookups are awaited (no sync-over-async) and receive the caller's cancellation token.
/// </summary>
public class BrandingServiceTests
{
    private static BrandingService CreateService(
        ICatalogService catalog,
        IPartnerBrandRepository repo)
        => new(catalog, repo, NullLogger<BrandingService>.Instance);

    [Fact]
    public async Task SetPartnerBrandAsync_BlobBrandWinsOverCatalogBrand()
    {
        var catalogBrand = new BrandPackage { ProductName = "Catalog Litware" };
        var blobBrand = new BrandPackage { ProductName = "Blob Litware" };
        var catalog = new StubCatalog(new CapabilityPartner
        {
            Id = "ptnr-litware",
            Name = "Litware",
            Tier = "preferred",
            ContactEmail = "x@y",
            Status = "active",
            Brand = catalogBrand,
        });
        var repo = new StubRepo("ptnr-litware", blobBrand);
        var svc = CreateService(catalog, repo);

        await svc.SetPartnerBrandAsync("ptnr-litware", TestContext.Current.CancellationToken);

        Assert.True(svc.Current.IsPartnerBrand);
        Assert.Equal("Blob Litware", svc.Current.ProductName);
        Assert.Equal("ptnr-litware", svc.Current.PartnerId);
    }

    [Fact]
    public async Task SetPartnerBrandAsync_FallsBackToCatalogBrand_WhenBlobMisses()
    {
        var catalogBrand = new BrandPackage { ProductName = "Catalog Litware" };
        var catalog = new StubCatalog(new CapabilityPartner
        {
            Id = "ptnr-litware",
            Name = "Litware",
            Tier = "preferred",
            ContactEmail = "x@y",
            Status = "active",
            Brand = catalogBrand,
        });
        var repo = new StubRepo("ptnr-litware", brand: null);
        var svc = CreateService(catalog, repo);

        await svc.SetPartnerBrandAsync("ptnr-litware", TestContext.Current.CancellationToken);

        Assert.True(svc.Current.IsPartnerBrand);
        Assert.Equal("Catalog Litware", svc.Current.ProductName);
    }

    [Fact]
    public async Task SetPartnerBrandAsync_PartnerWithoutBrand_ResetsToDefault()
    {
        var catalog = new StubCatalog(new CapabilityPartner
        {
            Id = "ptnr-noop",
            Name = "NoOp",
            Tier = "standard",
            ContactEmail = "x@y",
            Status = "active",
            Brand = null,
        });
        var repo = new StubRepo("ptnr-noop", brand: null);
        var svc = CreateService(catalog, repo);
        // Pre-condition: start from default
        Assert.False(svc.Current.IsPartnerBrand);

        await svc.SetPartnerBrandAsync("ptnr-noop", TestContext.Current.CancellationToken);

        Assert.False(svc.Current.IsPartnerBrand);
    }

    [Fact]
    public async Task SetPartnerBrandAsync_UnknownPartner_KeepsCurrentBrand()
    {
        var catalogBrand = new BrandPackage { ProductName = "Catalog Litware" };
        var catalog = new StubCatalog(new CapabilityPartner
        {
            Id = "ptnr-litware",
            Name = "Litware",
            Tier = "preferred",
            ContactEmail = "x@y",
            Status = "active",
            Brand = catalogBrand,
        });
        var repo = new StubRepo("ptnr-litware", brand: null);
        var svc = CreateService(catalog, repo);
        // Activate a known partner first
        await svc.SetPartnerBrandAsync("ptnr-litware", TestContext.Current.CancellationToken);
        Assert.Equal("Catalog Litware", svc.Current.ProductName);

        // Unknown partner — must not change the active brand
        await svc.SetPartnerBrandAsync("ptnr-does-not-exist", TestContext.Current.CancellationToken);

        Assert.Equal("Catalog Litware", svc.Current.ProductName);
        Assert.Equal("ptnr-litware", svc.Current.PartnerId);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public async Task SetPartnerBrandAsync_NullOrWhitespace_ResetsToDefault(string? partnerId)
    {
        var catalogBrand = new BrandPackage { ProductName = "Catalog Litware" };
        var catalog = new StubCatalog(new CapabilityPartner
        {
            Id = "ptnr-litware",
            Name = "Litware",
            Tier = "preferred",
            ContactEmail = "x@y",
            Status = "active",
            Brand = catalogBrand,
        });
        var svc = CreateService(catalog, new StubRepo("ptnr-litware", brand: null));
        await svc.SetPartnerBrandAsync("ptnr-litware", TestContext.Current.CancellationToken);
        Assert.True(svc.Current.IsPartnerBrand);

        await svc.SetPartnerBrandAsync(partnerId, TestContext.Current.CancellationToken);

        Assert.False(svc.Current.IsPartnerBrand);
    }

    [Fact]
    public async Task SetPartnerBrandAsync_AwaitsBothLookups_AndPassesTheCancellationToken()
    {
        var catalog = new StubCatalog(new CapabilityPartner
        {
            Id = "ptnr-litware",
            Name = "Litware",
            Tier = "preferred",
            ContactEmail = "x@y",
            Status = "active",
            Brand = new BrandPackage { ProductName = "Catalog Litware" },
        })
        { CompleteAsynchronously = true };
        var repo = new StubRepo("ptnr-litware", new BrandPackage { ProductName = "Blob Litware" })
        {
            CompleteAsynchronously = true,
        };
        var svc = CreateService(catalog, repo);
        using var cancellation = new CancellationTokenSource();

        await svc.SetPartnerBrandAsync("ptnr-litware", cancellation.Token);

        Assert.Equal("Blob Litware", svc.Current.ProductName);
        Assert.Equal(cancellation.Token, catalog.LastToken);
        Assert.Equal(cancellation.Token, repo.LastToken);
    }

    // ----- Test doubles -----

    private sealed class StubCatalog : ICatalogService
    {
        private readonly Dictionary<string, CapabilityPartner> _partners;

        public StubCatalog(params CapabilityPartner[] partners)
        {
            _partners = partners.ToDictionary(p => p.Id);
        }

        /// <summary>Yield before returning, like a real network call.</summary>
        public bool CompleteAsynchronously { get; init; }

        public CancellationToken LastToken { get; private set; }

        public async Task<CapabilityPartner?> GetPartnerAsync(string partnerId, CancellationToken ct = default)
        {
            LastToken = ct;
            if (CompleteAsynchronously)
            {
                await Task.Yield();
            }

            return _partners.GetValueOrDefault(partnerId);
        }

        // ----- Unused interface members -----
        public Task<IEnumerable<CapabilityPartner>> ListPartnersAsync(CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<CapabilityPartner> RegisterPartnerAsync(string name, string tier, string contactEmail, string? notes, CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<CapabilityPartner> SuspendPartnerAsync(string partnerId, CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<CapabilityPartner> ReactivatePartnerAsync(string partnerId, CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<IEnumerable<CapabilityModule>> ListModulesAsync(string? partnerId = null, CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<CapabilityModule?> GetModuleAsync(string moduleId, CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<CapabilityModule> SubmitModuleAsync(string partnerId, string name, string version, string kind, IReadOnlyList<string> attachmentPoints, string? avmRef, CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<CapabilityModule> ApproveModuleAsync(string moduleId, string? reviewNotes, CancellationToken ct = default)
            => throw new NotImplementedException();
        public Task<CapabilityModule> RejectModuleAsync(string moduleId, string reviewNotes, CancellationToken ct = default)
            => throw new NotImplementedException();
    }

    private sealed class StubRepo : IPartnerBrandRepository
    {
        private readonly string _expectedPartnerId;
        private readonly BrandPackage? _brand;

        public StubRepo(string expectedPartnerId, BrandPackage? brand)
        {
            _expectedPartnerId = expectedPartnerId;
            _brand = brand;
        }

        /// <summary>Yield before returning, like a real blob download.</summary>
        public bool CompleteAsynchronously { get; init; }

        public CancellationToken LastToken { get; private set; }

        public async Task<BrandPackage?> GetBrandAsync(string partnerId, CancellationToken ct = default)
        {
            LastToken = ct;
            if (CompleteAsynchronously)
            {
                await Task.Yield();
            }

            return partnerId == _expectedPartnerId ? _brand : null;
        }
    }
}
