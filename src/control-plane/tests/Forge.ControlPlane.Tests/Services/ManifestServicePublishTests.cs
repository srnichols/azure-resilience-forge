using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Verifies <see cref="ManifestService.PublishAsync"/> sign + seal + state
/// transition contract introduced in Phase-10 Slice D.
/// </summary>
public class ManifestServicePublishTests
{
    private static ManifestService CreateService(
        out Mock<IManifestSigner> signerMock,
        out Mock<IManifestSealStore> sealMock)
    {
        signerMock = new Mock<IManifestSigner>(MockBehavior.Strict);
        sealMock = new Mock<IManifestSealStore>(MockBehavior.Strict);

        signerMock
            .Setup(s => s.SignAsync(It.IsAny<byte[]>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new SignResult("c2lnLWJ5dGVz", "ES256", "https://kv/keys/forge-manifest-signing/v1"));

        sealMock
            .Setup(s => s.SealAsync(
                It.IsAny<string>(),
                It.IsAny<byte[]>(),
                It.IsAny<SignResult>(),
                It.IsAny<CancellationToken>()))
            .ReturnsAsync((string id, byte[] _, SignResult _, CancellationToken _) =>
                new SealResult($"blob://manifests/{id}", DateTimeOffset.UtcNow));

        return new ManifestService(signerMock.Object, sealMock.Object, TimeProvider.System);
    }

    [Fact]
    public async Task PublishAsync_ValidManifest_SignsSealsAndMarksSealed()
    {
        var svc = CreateService(out var signer, out var seal);
        var manifest = await svc.CreateFromTemplateAsync("tmpl-basic", "cust-1", TestContext.Current.CancellationToken);

        var sealedManifest = await svc.PublishAsync(manifest.Id, TestContext.Current.CancellationToken);

        Assert.True(sealedManifest.IsSealed);
        Assert.NotNull(sealedManifest.SealedAt);
        Assert.Equal("c2lnLWJ5dGVz", sealedManifest.Signature);
        Assert.Equal("ES256", sealedManifest.SignatureAlgorithm);
        Assert.Equal("https://kv/keys/forge-manifest-signing/v1", sealedManifest.SignatureKeyId);
        Assert.Equal($"blob://manifests/{manifest.Id}", sealedManifest.SealUri);
        Assert.False(string.IsNullOrEmpty(sealedManifest.SealedContentHash));
        signer.VerifyAll();
        seal.VerifyAll();
    }

    [Fact]
    public async Task PublishAsync_AlreadySealed_Throws()
    {
        var svc = CreateService(out _, out _);
        var manifest = await svc.CreateFromTemplateAsync("tmpl-basic", "cust-1", TestContext.Current.CancellationToken);
        await svc.PublishAsync(manifest.Id, TestContext.Current.CancellationToken);

        await Assert.ThrowsAsync<ConflictException>(() => svc.PublishAsync(manifest.Id, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task PublishAsync_UnknownManifest_Throws()
    {
        var svc = CreateService(out _, out _);

        await Assert.ThrowsAsync<NotFoundException>(() => svc.PublishAsync("mfst-does-not-exist", TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task PublishAsync_InvalidManifest_RefusesToSeal()
    {
        var signer = new Mock<IManifestSigner>(MockBehavior.Strict);
        var seal = new Mock<IManifestSealStore>(MockBehavior.Strict);
        var svc = new ManifestService(signer.Object, seal.Object, TimeProvider.System);

        // Custom manifest with YAML missing the required 'recovery:'/'mode:' fields.
        var manifest = await svc.CreateAsync("cust-1", "Broken", "junk: true", TestContext.Current.CancellationToken);

        await Assert.ThrowsAsync<BusinessRuleException>(() => svc.PublishAsync(manifest.Id, TestContext.Current.CancellationToken));

        signer.Verify(
            s => s.SignAsync(It.IsAny<byte[]>(), It.IsAny<CancellationToken>()),
            Times.Never,
            "Invalid manifests must never reach the signer.");
        seal.Verify(
            s => s.SealAsync(It.IsAny<string>(), It.IsAny<byte[]>(), It.IsAny<SignResult>(), It.IsAny<CancellationToken>()),
            Times.Never,
            "Invalid manifests must never reach the seal store.");
    }

    [Fact]
    public async Task InMemoryManifestSigner_ProducesDeterministicSignatureForSameHash()
    {
        using var signer = new InMemoryManifestSigner();
        var hash = new byte[32];
        Random.Shared.NextBytes(hash);

        var a = await signer.SignAsync(hash, TestContext.Current.CancellationToken);
        var b = await signer.SignAsync(hash, TestContext.Current.CancellationToken);

        Assert.Equal(a.SignatureBase64, b.SignatureBase64);
        Assert.Equal("HMAC256-DEV", a.Algorithm);
        Assert.Equal("dev:in-memory", a.KeyId);
    }
}
