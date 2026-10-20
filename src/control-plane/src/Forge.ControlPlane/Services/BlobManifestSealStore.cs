using Azure;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Microsoft.Extensions.Logging;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Persists sealed manifest payloads to an Azure Blob container with
/// version-level immutability + per-blob legal hold. Production impl for
/// <see cref="IManifestSealStore"/> (Phase-11 Slice C1).
///
/// The container itself must have <c>immutableStorageWithVersioning.enabled = true</c>
/// (configured in <c>control-plane.bicep</c>); this class only writes blobs and
/// stamps each one with a legal hold so it cannot be deleted or overwritten
/// while the hold is active.
///
/// Layer: data-access. Holds no business rules — see <see cref="ManifestService"/>.
/// </summary>
public sealed partial class BlobManifestSealStore : IManifestSealStore
{
    private readonly BlobContainerClient _container;
    private readonly ILogger<BlobManifestSealStore> _log;
    private readonly TimeProvider _time;

    public BlobManifestSealStore(BlobContainerClient container, ILogger<BlobManifestSealStore> log, TimeProvider timeProvider)
    {
        _container = container ?? throw new ArgumentNullException(nameof(container));
        _log = log;
        _time = timeProvider;
    }

    public async Task<SealResult> SealAsync(
        string manifestId,
        byte[] payload,
        SignResult signature,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(manifestId);
        ArgumentNullException.ThrowIfNull(payload);
        ArgumentNullException.ThrowIfNull(signature);

        var sealedAt = _time.GetUtcNow();
        // One blob per manifest, created only if it doesn't exist yet (If-None-Match: *), so storage itself
        // refuses a second seal. Under legal hold, a second blob could never be deleted.
        var blobName = $"manifests/{manifestId}.json";
        var blob = _container.GetBlobClient(blobName);

        var metadata = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["manifestId"] = manifestId,
            ["sealedAt"] = sealedAt.ToString("O"),
            ["signatureAlgorithm"] = signature.Algorithm,
            ["signatureKeyId"] = signature.KeyId,
            ["signature"] = signature.SignatureBase64,
        };

        using var stream = new MemoryStream(payload, writable: false);
        try
        {
            await blob.UploadAsync(
                stream,
                new BlobUploadOptions
                {
                    Metadata = metadata,
                    HttpHeaders = new BlobHttpHeaders { ContentType = "application/json" },
                    Conditions = new BlobRequestConditions { IfNoneMatch = ETag.All },
                },
                ct).ConfigureAwait(false);
        }
        catch (RequestFailedException ex) when (ex.Status == 409)
        {
            throw new ConflictException($"Manifest '{manifestId}' is already sealed in storage.", ex);
        }

        // Stamp legal hold so the blob (and its current version) cannot be
        // deleted or overwritten until an operator clears the hold via Storage
        // Blob Data Owner. Versioning + immutability are enabled at the
        // container level (Bicep).
        try
        {
            await blob.SetLegalHoldAsync(hasLegalHold: true, cancellationToken: ct)
                .ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            LogLegalHoldFailed(ex, blobName);
            throw;
        }

        LogManifestSealed(manifestId, blob.Uri, signature.Algorithm, signature.KeyId);

        return new SealResult(blob.Uri.ToString(), sealedAt);
    }

    [LoggerMessage(Level = LogLevel.Error, Message = "Failed to set legal hold on sealed manifest blob {Blob}. Sealed payload is persisted but is NOT WORM-protected.")]
    private partial void LogLegalHoldFailed(Exception exception, string blob);

    [LoggerMessage(Level = LogLevel.Information, Message = "Sealed manifest {ManifestId} to {Uri} with legal hold; algo={Algo} keyId={KeyId}")]
    private partial void LogManifestSealed(string manifestId, Uri uri, string algo, string keyId);
}
