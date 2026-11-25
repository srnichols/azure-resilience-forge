using System.Net;
using System.Security.Cryptography;
using System.Text;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Cosmos-backed manifest lifecycle and publish adapter. An ETag claim is persisted before signing so two hosts do
/// not seal the same manifest, and public callers continue to receive the existing <see cref="Manifest"/> model.
/// </summary>
public sealed class CosmosManifestService : IManifestService
{
    private const string ContainerName = "manifests";
    private const int MaxUpdateAttempts = 3;
    private const string StoreUnavailableMessage = "The manifest store is unavailable. Try again later.";

    private readonly CosmosRepository _repo;
    private readonly IManifestSigner _signer;
    private readonly IManifestSealStore _sealStore;
    private readonly TimeProvider _time;
    private readonly ICustomerService? _customers;
    private readonly IScanCatalogService? _scanCatalog;

    public CosmosManifestService(
        CosmosRepository repository,
        IManifestSigner signer,
        IManifestSealStore sealStore,
        TimeProvider timeProvider,
        ICustomerService? customers = null,
        IScanCatalogService? scanCatalog = null)
    {
        _repo = repository;
        _signer = signer;
        _sealStore = sealStore;
        _time = timeProvider;
        _customers = customers;
        _scanCatalog = scanCatalog;
    }

    public async Task<Manifest?> GetByIdAsync(string manifestId, CancellationToken ct = default)
    {
        var tagged = await ReadManifestAsync(manifestId, ct);
        return tagged?.Item.ToManifest();
    }

    public async Task<object> ValidateAsync(string manifestId, CancellationToken ct = default)
    {
        var manifest = await GetRequiredAsync(manifestId, ct);
        var (isValid, errors) = ManifestService.ValidateManifestContent(manifest, _scanCatalog);
        return new
        {
            ManifestId = manifestId,
            IsValid = isValid,
            Errors = errors,
            ValidatedAt = _time.GetUtcNow(),
        };
    }

    public async Task<object> DiffAsync(string manifestIdA, string manifestIdB, CancellationToken ct = default)
    {
        var first = await GetRequiredAsync(manifestIdA, ct);
        var second = await GetRequiredAsync(manifestIdB, ct);
        var differences = ManifestService.ComputeDiff(first, second);
        return new
        {
            ManifestA = new { first.Id, first.Version, first.Name },
            ManifestB = new { second.Id, second.Version, second.Name },
            Differences = differences,
            HasChanges = differences.Count > 0,
            DiffedAt = _time.GetUtcNow(),
        };
    }

    public async Task<IEnumerable<object>> ResolveModulesAsync(string manifestId, CancellationToken ct = default)
    {
        var manifest = await GetRequiredAsync(manifestId, ct);
        return ManifestService.ResolveModulesForTemplate(manifest.TemplateType);
    }

    public async Task<ScanProfileResolution> ResolveScanProfileAsync(
        string manifestId,
        string cellType,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(manifestId);
        var normalized = ScanCellTypes.Normalize(cellType);
        var catalog = _scanCatalog
            ?? throw new InvalidOperationException("The scan catalog isn't available to the manifest service.");
        var manifest = await GetRequiredAsync(manifestId, ct);
        var section = ScanModuleYaml.Extract(manifest.YamlContent);
        if (section.Error is not null)
        {
            throw new ArgumentException(section.Error, nameof(manifestId));
        }

        return catalog.ResolveProfile(normalized, section.Modules);
    }

    public Task<IEnumerable<ManifestTemplate>> ListTemplatesAsync(CancellationToken ct = default) =>
        Task.FromResult<IEnumerable<ManifestTemplate>>(ManifestService.ListTemplateDefinitions()
            .Select(template => new ManifestTemplate
            {
                Id = template.Id,
                Name = template.Name,
                Description = template.Description,
            })
            .ToArray());

    public async Task<Manifest> CreateFromTemplateAsync(string templateId, string customerId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(templateId);
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);
        var template = ManifestService.GetTemplate(templateId);
        await RequireCustomerAsync(customerId, ct);

        var manifest = new Manifest
        {
            Id = $"mfst-{Guid.NewGuid():N}"[..12],
            CustomerId = customerId,
            Name = $"{template.Name} — {customerId}",
            Version = "1.0.0",
            TemplateType = templateId,
            YamlContent = template.DefaultYaml,
            IsValid = true,
            CreatedAt = _time.GetUtcNow(),
            LastValidatedAt = _time.GetUtcNow(),
        };
        return await CreateDocumentAsync(manifest, ct);
    }

    public async Task<Manifest> CreateAsync(
        string customerId,
        string name,
        string yamlContent,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        ArgumentException.ThrowIfNullOrWhiteSpace(yamlContent);
        if (name.Length > ManifestService.MaxNameLength)
        {
            throw new ArgumentException(
                $"Manifest name is too long ({name.Length} characters; the most is {ManifestService.MaxNameLength}).",
                nameof(name));
        }
        if (yamlContent.Length > ManifestService.MaxYamlContentLength)
        {
            throw new ArgumentException(
                FormattableString.Invariant(
                    $"Manifest content is too long ({yamlContent.Length:N0} characters; the most is {ManifestService.MaxYamlContentLength:N0})."),
                nameof(yamlContent));
        }

        await RequireCustomerAsync(customerId, ct);
        var (isValid, errors) = ManifestService.ValidateYamlStructure(yamlContent, _scanCatalog);
        var manifest = new Manifest
        {
            Id = $"mfst-{Guid.NewGuid():N}"[..12],
            CustomerId = customerId,
            Name = name,
            Version = "1.0.0",
            TemplateType = "custom",
            YamlContent = yamlContent,
            IsValid = isValid,
            ValidationError = errors.Count > 0 ? string.Join("; ", errors) : null,
            CreatedAt = _time.GetUtcNow(),
            LastValidatedAt = _time.GetUtcNow(),
        };
        return await CreateDocumentAsync(manifest, ct);
    }

    public async Task<Manifest> PublishAsync(string manifestId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(manifestId);
        var claimId = $"publish-{Guid.NewGuid():N}";
        var claimed = await ClaimForPublishAsync(manifestId, claimId, ct);
        var manifest = claimed.Item.ToManifest();
        var (isValid, errors) = ManifestService.ValidateManifestContent(manifest, _scanCatalog);
        if (!isValid)
        {
            await ReleasePublishClaimAsync(manifestId, claimId, CancellationToken.None);
            throw new BusinessRuleException(
                $"Manifest '{manifestId}' is not valid; refusing to seal. Errors: {string.Join("; ", errors)}");
        }

        var contentBytes = Encoding.UTF8.GetBytes(ManifestService.CanonicalizeForSigning(manifest));
        var contentHash = SHA256.HashData(contentBytes);
        SignResult signature;
        try
        {
            signature = await _signer.SignAsync(contentHash, ct);
        }
        catch (OperationCanceledException)
        {
            await ReleasePublishClaimAsync(manifestId, claimId, CancellationToken.None);
            throw;
        }
        catch (Exception ex)
        {
            await ReleasePublishClaimAfterFailureAsync(manifestId, claimId, ex);
            throw new DependencyUnavailableException("The manifest signer is unavailable. Try again later.", ex);
        }

        SealResult seal;
        try
        {
            seal = await _sealStore.SealAsync(manifestId, contentBytes, signature, ct);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new DependencyUnavailableException(
                "The manifest seal store did not confirm publication. The publish claim is retained for operator review.",
                ex);
        }

        var sealedManifest = new Manifest
        {
            Id = manifest.Id,
            CustomerId = manifest.CustomerId,
            Name = manifest.Name,
            Version = manifest.Version,
            TemplateType = manifest.TemplateType,
            YamlContent = manifest.YamlContent,
            IsValid = manifest.IsValid,
            ValidationError = manifest.ValidationError,
            CreatedAt = manifest.CreatedAt,
            LastValidatedAt = manifest.LastValidatedAt,
            IsSealed = true,
            SealedAt = seal.SealedAt,
            SealedContentHash = Convert.ToBase64String(contentHash),
            Signature = signature.SignatureBase64,
            SignatureAlgorithm = signature.Algorithm,
            SignatureKeyId = signature.KeyId,
            SealUri = seal.SealUri,
        };

        return await CompletePublishAsync(manifestId, claimId, sealedManifest, seal.SealUri, ct);
    }

    private async Task<Manifest> CreateDocumentAsync(Manifest manifest, CancellationToken ct)
    {
        try
        {
            await ReservePartitionAsync(manifest.Id, manifest.CustomerId, ct);
        }
        catch (OperationCanceledException cancellation)
        {
            try
            {
                await ReleasePartitionAsync(manifest.Id, CancellationToken.None);
            }
            catch (Exception cleanupFailure)
            {
                throw new OperationCanceledException(
                    "Manifest creation was cancelled, and its partition reservation could not be reconciled.",
                    cleanupFailure,
                    cancellation.CancellationToken);
            }

            throw;
        }

        try
        {
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosManifestDocument.FromManifest(manifest),
                CustomerPartition(manifest.CustomerId),
                ct);
            return stored.ToManifest();
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            var committed = await ReadBackManifestAfterFailureAsync(manifest.Id, manifest.CustomerId, ex);
            if (committed is null)
            {
                await ReleasePartitionAfterFailureAsync(manifest.Id, ex);
            }

            throw new ConflictException($"Manifest '{manifest.Id}' already exists.", ex);
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosManifestDocument>(
                    ContainerName,
                    manifest.Id,
                    CustomerPartition(manifest.CustomerId),
                    CancellationToken.None),
                () => ReleasePartitionAsync(manifest.Id, CancellationToken.None));
            throw;
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            var committed = await ReadBackManifestAfterFailureAsync(manifest.Id, manifest.CustomerId, ex);
            if (committed is not null)
            {
                return committed.ToManifest();
            }

            await ReleasePartitionAfterFailureAsync(manifest.Id, ex);
            throw StoreUnavailable(ex);
        }
        catch (Exception ex)
        {
            await ReleasePartitionAfterFailureAsync(manifest.Id, ex);
            throw;
        }
    }

    private async Task<Manifest> GetRequiredAsync(string manifestId, CancellationToken ct) =>
        await GetByIdAsync(manifestId, ct)
        ?? throw new NotFoundException($"Manifest '{ScanText.Safe(manifestId)}' not found.");

    private async Task<ETagged<CosmosManifestDocument>> ClaimForPublishAsync(
        string manifestId,
        string claimId,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadManifestAsync(manifestId, ct)
                ?? throw new NotFoundException($"Manifest '{manifestId}' not found.");
            if (tagged.Item.IsSealed)
                throw new ConflictException($"Manifest '{manifestId}' is already sealed.");
            if (tagged.Item.SealingClaim is not null)
                throw new ConflictException($"Manifest '{manifestId}' is already being sealed.");

            var claimed = tagged.Item with
            {
                SealingClaim = claimId,
                SealingStartedAt = _time.GetUtcNow(),
            };
            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    manifestId,
                    claimed,
                    CustomerPartition(tagged.Item.CustomerId),
                    tagged.ETag,
                    ct);
                return await ReadManifestAsync(manifestId, ct)
                    ?? throw new NotFoundException($"Manifest '{manifestId}' not found.");
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (OperationCanceledException cancellation)
            {
                try
                {
                    var committed = await CosmosOutcome.ReadBackAsync(
                        "The manifest publication claim could not be reconciled after cancellation.",
                        cancellation,
                        () => ReadManifestAsync(manifestId, CancellationToken.None),
                        failure => StoreUnavailable(failure));
                    if (committed?.Item.SealingClaim == claimId)
                    {
                        await ReleasePublishClaimAsync(manifestId, claimId, CancellationToken.None);
                    }
                }
                catch (Exception reconciliationFailure)
                {
                    throw new OperationCanceledException(
                        "Manifest publication was cancelled and its claim could not be reconciled.",
                        reconciliationFailure,
                        cancellation.CancellationToken);
                }

                throw;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The manifest publication claim could not be reconciled after the store failed.",
                    ex,
                    () => ReadManifestAsync(manifestId, CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed?.Item.SealingClaim == claimId)
                {
                    return committed;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException($"Manifest '{manifestId}' changed while publication was being claimed.", lastFailure);
    }

    private async Task ReleasePublishClaimAsync(string manifestId, string claimId, CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadManifestAsync(manifestId, ct)
                ?? throw new NotFoundException($"Manifest '{manifestId}' not found.");
            if (tagged.Item.SealingClaim != claimId)
            {
                return;
            }

            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    manifestId,
                    tagged.Item with { SealingClaim = null, SealingStartedAt = null },
                    CustomerPartition(tagged.Item.CustomerId),
                    tagged.ETag,
                    ct);
                return;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The manifest publication claim release could not be reconciled after the store failed.",
                    ex,
                    () => ReadManifestAsync(manifestId, CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed?.Item.SealingClaim is null)
                {
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException($"Manifest '{manifestId}' changed while its publication claim was being released.", lastFailure);
    }

    private async Task ReleasePublishClaimAfterFailureAsync(string manifestId, string claimId, Exception failure)
    {
        try
        {
            await ReleasePublishClaimAsync(manifestId, claimId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "Manifest signing failed and its publication claim could not be released.",
                failure,
                cleanupFailure));
        }
    }

    private async Task<Manifest> CompletePublishAsync(
        string manifestId,
        string claimId,
        Manifest sealedManifest,
        string sealUri,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadManifestAsync(manifestId, ct)
                ?? throw new NotFoundException($"Manifest '{manifestId}' not found.");
            if (tagged.Item.SealingClaim != claimId)
            {
                throw new ConflictException(
                    $"Manifest '{manifestId}' changed while it was being sealed, so the seal at {sealUri} doesn't match it.");
            }

            var document = CosmosManifestDocument.FromManifest(sealedManifest) with
            {
                SealingClaim = null,
                SealingStartedAt = null,
            };
            try
            {
                var stored = await _repo.UpdateAsync(
                    ContainerName,
                    manifestId,
                    document,
                    CustomerPartition(tagged.Item.CustomerId),
                    tagged.ETag,
                    ct);
                return stored.ToManifest();
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                throw new ConflictException($"Manifest '{manifestId}' conflicts with another manifest record.", ex);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
            {
                throw new NotFoundException($"Manifest '{manifestId}' not found.", ex);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await ReadBackManifestAfterFailureAsync(manifestId, tagged.Item.CustomerId, ex);
                if (committed?.IsSealed == true && committed.SealingClaim is null)
                {
                    return committed.ToManifest();
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Manifest '{manifestId}' changed while it was being sealed, so the seal at {sealUri} doesn't match it.",
            lastFailure);
    }

    private async Task<ETagged<CosmosManifestDocument>?> ReadManifestAsync(string manifestId, CancellationToken ct)
    {
        var registry = await ReadRegistryAsync(ct);
        if (registry?.Item.Partitions.TryGetValue(manifestId, out var customerId) == true)
        {
            return await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosManifestDocument>(
                ContainerName,
                manifestId,
                CustomerPartition(customerId),
                ct));
        }

        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosManifestDocument>(ContainerName, ct));
        var document = documents.FirstOrDefault(item => item.Kind == CosmosManifestDocument.ManifestKind && item.Id == manifestId);
        return document is null
            ? null
            : await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosManifestDocument>(
                ContainerName,
                manifestId,
                CustomerPartition(document.CustomerId),
                ct));
    }

    private async Task ReservePartitionAsync(string manifestId, string customerId, CancellationToken ct)
    {
        await ChangeRegistryAsync(
            registry => registry.Partitions.TryGetValue(manifestId, out var owner)
                ? owner == customerId ? registry : throw new ConflictException($"Manifest '{manifestId}' already exists.")
                : registry.WithItem(manifestId, customerId),
            registry => registry.HasPartition(manifestId, customerId),
            ct);
    }

    private async Task ReleasePartitionAsync(string manifestId, CancellationToken ct) =>
        await ChangeRegistryAsync(
            registry => registry.WithoutItem(manifestId),
            registry => !registry.Partitions.ContainsKey(manifestId),
            ct);

    private async Task<CosmosCustomerPartitionRegistryDocument> ChangeRegistryAsync(
        Func<CosmosCustomerPartitionRegistryDocument, CosmosCustomerPartitionRegistryDocument> change,
        Func<CosmosCustomerPartitionRegistryDocument, bool> isCommitted,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null)
            {
                var created = change(CosmosCustomerPartitionRegistryDocument.New(
                    CosmosCustomerPartitionRegistryDocument.ManifestRegistryId));
                try
                {
                    return await _repo.CreateAsync(ContainerName, created, ManifestRegistryPartition(), ct);
                }
                catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
                {
                    lastFailure = ex;
                    continue;
                }
                catch (Exception ex) when (IsStoreException(ex))
                {
                    var committed = await CosmosOutcome.ReadBackAsync(
                        "The manifest partition registry create could not be reconciled after the store failed.",
                        ex,
                        () => ReadRegistryAsync(CancellationToken.None),
                        failure => StoreUnavailable(failure));
                    if (committed is not null && isCommitted(committed.Item))
                    {
                        return committed.Item;
                    }

                    throw StoreUnavailable(ex);
                }
            }

            var updated = change(tagged.Item);
            if (ReferenceEquals(updated, tagged.Item))
            {
                return tagged.Item;
            }

            try
            {
                return await _repo.UpdateAsync(
                    ContainerName,
                    tagged.Item.Id,
                    updated,
                    ManifestRegistryPartition(),
                    tagged.ETag,
                    ct);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The manifest partition registry update could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed is not null && isCommitted(committed.Item))
                {
                    return committed.Item;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("Manifest partition registry changed repeatedly. Try again.", lastFailure);
    }

    private async Task ReleasePartitionAfterFailureAsync(string manifestId, Exception failure)
    {
        try
        {
            await ReleasePartitionAsync(manifestId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "The manifest operation failed and its partition reservation could not be released.",
                failure,
                cleanupFailure));
        }
    }

    private async Task<CosmosManifestDocument?> ReadBackManifestAfterFailureAsync(
        string manifestId,
        string customerId,
        Exception failure)
    {
        try
        {
            return await _repo.GetAsync<CosmosManifestDocument>(
                ContainerName,
                manifestId,
                CustomerPartition(customerId),
                CancellationToken.None);
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The manifest write could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task<ETagged<CosmosCustomerPartitionRegistryDocument>?> ReadRegistryAsync(CancellationToken ct) =>
        await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosCustomerPartitionRegistryDocument>(
            ContainerName,
            CosmosCustomerPartitionRegistryDocument.ManifestRegistryId,
            ManifestRegistryPartition(),
            ct));

    private async Task RequireCustomerAsync(string customerId, CancellationToken ct)
    {
        if (_customers is not null && await _customers.GetByIdAsync(customerId, ct) is null)
        {
            throw new NotFoundException($"Customer '{customerId}' not found.");
        }
    }

    private static PartitionKey CustomerPartition(string customerId) => new(customerId);

    private static PartitionKey ManifestRegistryPartition() =>
        new(CosmosCustomerPartitionRegistryDocument.ManifestRegistryPartition);

    private static async Task<T> ReadStoreAsync<T>(Func<Task<T>> operation)
    {
        try
        {
            return await operation();
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            throw StoreUnavailable(ex);
        }
    }

    private static bool IsStoreException(Exception exception) =>
        exception is CosmosException or IOException or HttpRequestException or TimeoutException;

    private static DependencyUnavailableException StoreUnavailable(Exception exception) =>
        new(StoreUnavailableMessage, exception);
}
