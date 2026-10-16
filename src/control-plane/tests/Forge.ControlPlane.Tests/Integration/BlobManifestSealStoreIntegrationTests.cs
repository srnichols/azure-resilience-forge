using System.Runtime.CompilerServices;
using Azure;
using Azure.Identity;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Forge.ControlPlane.Tests.Integration;

/// <summary>
/// Custom <see cref="FactAttribute"/> that skips the test when the
/// <c>MANIFEST_SEAL_STORAGE_URL</c> environment variable is missing — i.e. the
/// test only runs when a real Azure Storage account hosting the
/// <c>manifest-seals</c> container is reachable via DefaultAzureCredential.
/// </summary>
public sealed class BlobSealStoreIntegrationFactAttribute : FactAttribute
{
    public BlobSealStoreIntegrationFactAttribute(
        [CallerFilePath] string? sourceFilePath = null,
        [CallerLineNumber] int sourceLineNumber = -1)
        : base(sourceFilePath, sourceLineNumber)
    {
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("MANIFEST_SEAL_STORAGE_URL")))
        {
            Skip = "Set MANIFEST_SEAL_STORAGE_URL (e.g. https://stfgsealdev<hash>.blob.core.windows.net/) and run 'az login' to enable this integration test.";
        }
    }
}

/// <summary>
/// Live-Storage integration test for <see cref="BlobManifestSealStore"/>.
/// Writes a sealed payload, verifies legal hold + metadata, then cleans up by
/// clearing legal hold and deleting the blob.
/// </summary>
/// <remarks>
/// To run locally:
/// <code>
/// az login
/// $env:MANIFEST_SEAL_STORAGE_URL    = "https://stfgsealdev&lt;hash&gt;.blob.core.windows.net/"
/// $env:MANIFEST_SEAL_CONTAINER_NAME = "manifest-seals"        # optional
/// dotnet test src/control-plane/tests/Forge.ControlPlane.Tests --filter "FullyQualifiedName~BlobManifestSealStore"
/// </code>
/// Requires the caller to have Storage Blob Data Owner on the account.
/// </remarks>
[Trait("Category", "Integration")]
public sealed class BlobManifestSealStoreIntegrationTests
{
    [BlobSealStoreIntegrationFact]
    public async Task SealAsync_WritesBlobWithLegalHoldAndMetadata()
    {
        var url = Environment.GetEnvironmentVariable("MANIFEST_SEAL_STORAGE_URL")!;
        var containerName = Environment.GetEnvironmentVariable("MANIFEST_SEAL_CONTAINER_NAME") ?? "manifest-seals";

        var serviceClient = new BlobServiceClient(new Uri(url), new DefaultAzureCredential());
        var container = serviceClient.GetBlobContainerClient(containerName);

        var store = new BlobManifestSealStore(container, NullLogger<BlobManifestSealStore>.Instance, TimeProvider.System);

        var manifestId = $"itest-{Guid.NewGuid():N}"[..16];
        var payload = System.Text.Encoding.UTF8.GetBytes($"{{\"id\":\"{manifestId}\",\"test\":true}}");
        var signature = new SignResult(
            SignatureBase64: Convert.ToBase64String(new byte[] { 1, 2, 3, 4 }),
            Algorithm: "HMAC256-DEV",
            KeyId: "test:integration");

        SealResult result = await store.SealAsync(manifestId, payload, signature);

        Assert.False(string.IsNullOrWhiteSpace(result.SealUri));
        Assert.True(result.SealedAt <= DateTimeOffset.UtcNow);
        Assert.StartsWith(url.TrimEnd('/'), result.SealUri);

        // Locate the blob we just wrote and assert legal hold + metadata.
        var blobUri = new Uri(result.SealUri);
        var blobName = string.Join('/', blobUri.AbsolutePath.TrimStart('/').Split('/').Skip(1));
        var blob = container.GetBlobClient(blobName);

        var props = await blob.GetPropertiesAsync();
        Assert.True(props.Value.HasLegalHold, "Expected legal hold to be set on sealed manifest blob.");
        Assert.Equal(manifestId, props.Value.Metadata["manifestId"]);
        Assert.Equal("HMAC256-DEV", props.Value.Metadata["signatureAlgorithm"]);
        Assert.Equal("test:integration", props.Value.Metadata["signatureKeyId"]);
        Assert.Equal(signature.SignatureBase64, props.Value.Metadata["signature"]);

        // Cleanup — clear legal hold then delete so the integration test
        // doesn't leak immutable blobs across runs. Requires Storage Blob
        // Data Owner.
        try
        {
            await blob.SetLegalHoldAsync(hasLegalHold: false);
            await blob.DeleteIfExistsAsync(DeleteSnapshotsOption.IncludeSnapshots);
        }
        catch (RequestFailedException)
        {
            // Best-effort cleanup; a locked container time-based policy could
            // block deletion. Swallow so the assertions above still decide
            // pass/fail.
        }
    }
}
