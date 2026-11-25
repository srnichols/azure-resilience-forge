using System.Collections.Concurrent;
using System.Collections.Frozen;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// BCDR manifest management with CRUD, YAML content validation,
/// and diff between versions.
/// </summary>
public sealed class ManifestService : IManifestService
{
    /// <summary>The longest manifest accepted, in characters of YAML.</summary>
    public const int MaxYamlContentLength = 262_144;

    /// <summary>The refusal for manifest content beyond <see cref="MaxYamlContentLength"/>.</summary>
    internal static string ContentTooLong(int length) =>
        FormattableString.Invariant($"Manifest content is too long ({length:N0} characters; the most is {MaxYamlContentLength:N0}).");

    /// <summary>The longest manifest name accepted.</summary>
    public const int MaxNameLength = 200;

    private readonly ConcurrentDictionary<string, Manifest> _manifests = new();
    // Manifests being signed and sealed right now; see PublishAsync.
    private readonly ConcurrentDictionary<string, byte> _sealing = new(StringComparer.Ordinal);
    private readonly IManifestSigner _signer;
    private readonly IManifestSealStore _sealStore;
    private readonly TimeProvider _time;
    private readonly ICustomerService? _customers;
    private readonly IScanCatalogService? _scanCatalog;

    /// <param name="signer">Signs a manifest's canonical content when it is published.</param>
    /// <param name="sealStore">Holds the seal for a published manifest.</param>
    /// <param name="timeProvider">The clock for manifest timestamps.</param>
    /// <param name="customers">
    /// Finds customers, so a manifest is only created for a customer that exists. <see langword="null"/> skips the
    /// check, for tests of the other manifest rules; the app always supplies it.
    /// </param>
    /// <param name="scanCatalog">
    /// The scan catalog, so the scan entries of a manifest's <c>spec.modules</c> are judged when the manifest is validated,
    /// created or sealed, and a scan profile can be resolved from a manifest. <see langword="null"/> skips the judgement, for
    /// tests of the other manifest rules; the app always supplies it.
    /// </param>
    public ManifestService(IManifestSigner signer, IManifestSealStore sealStore, TimeProvider timeProvider, ICustomerService? customers = null, IScanCatalogService? scanCatalog = null)
    {
        _signer = signer ?? throw new ArgumentNullException(nameof(signer));
        _sealStore = sealStore ?? throw new ArgumentNullException(nameof(sealStore));
        _time = timeProvider ?? throw new ArgumentNullException(nameof(timeProvider));
        _customers = customers;
        _scanCatalog = scanCatalog;
    }

    // Built-in templates
    private static readonly FrozenDictionary<string, ManifestTemplateDef> Templates = new Dictionary<string, ManifestTemplateDef>
    {
        ["tmpl-basic"] = new("tmpl-basic", "Basic Recovery", "Single-region recovery with standard VMs",
            "recovery:\n  mode: basic\n  regions: [primary]\n  vms: standard\n  retention: 30d"),
        ["tmpl-enterprise"] = new("tmpl-enterprise", "Enterprise DR", "Multi-region paired CELLs with confidential compute",
            "recovery:\n  mode: enterprise\n  regions: [primary, secondary]\n  vms: confidential\n  retention: 365d\n  pairing: active-passive"),
        ["tmpl-forensic"] = new("tmpl-forensic", "Forensic Investigation", "Isolated forensic analysis environment",
            "recovery:\n  mode: forensic\n  isolation: full\n  chain-of-custody: enabled\n  retention: legal-hold"),
    }.ToFrozenDictionary(StringComparer.Ordinal);

    // The signature covers these exact bytes: keep the serializer settings fixed.
    private static readonly JsonSerializerOptions CanonicalJson = new() { WriteIndented = false };

    internal sealed record ManifestTemplateDef(string Id, string Name, string Description, string DefaultYaml);

    internal static ManifestTemplateDef GetTemplate(string templateId) =>
        Templates.TryGetValue(templateId, out var template)
            ? template
            : throw new NotFoundException(
                $"Template '{templateId}' not found. Available: {string.Join(", ", Templates.Keys.Order(StringComparer.Ordinal))}.");

    internal static IEnumerable<ManifestTemplateDef> ListTemplateDefinitions() =>
        Templates.Values.OrderBy(template => template.Id, StringComparer.Ordinal);

    public Task<Manifest?> GetByIdAsync(string manifestId, CancellationToken ct = default)
        => Task.FromResult<Manifest?>(_manifests.GetValueOrDefault(manifestId));

    public Task<object> ValidateAsync(string manifestId, CancellationToken ct = default)
    {
        if (!_manifests.TryGetValue(manifestId, out var manifest))
            throw new NotFoundException($"Manifest '{manifestId}' not found.");

        // A pure check of the stored content. The manifest's own IsValid and ValidationError are set when it is
        // created and its content never changes afterwards, so there is nothing to record here.
        var (isValid, errors) = ValidateManifestContent(manifest, _scanCatalog);

        return Task.FromResult<object>(new
        {
            ManifestId = manifestId,
            IsValid = isValid,
            Errors = errors,
            ValidatedAt = _time.GetUtcNow(),
        });
    }

    public Task<object> DiffAsync(string manifestIdA, string manifestIdB, CancellationToken ct = default)
    {
        var manifestA = _manifests.GetValueOrDefault(manifestIdA);
        var manifestB = _manifests.GetValueOrDefault(manifestIdB);

        if (manifestA is null)
            throw new NotFoundException($"Manifest '{manifestIdA}' not found.");
        if (manifestB is null)
            throw new NotFoundException($"Manifest '{manifestIdB}' not found.");

        var differences = ComputeDiff(manifestA, manifestB);

        return Task.FromResult<object>(new
        {
            ManifestA = new { manifestA.Id, manifestA.Version, manifestA.Name },
            ManifestB = new { manifestB.Id, manifestB.Version, manifestB.Name },
            Differences = differences,
            HasChanges = differences.Count > 0,
            DiffedAt = _time.GetUtcNow(),
        });
    }

    public Task<IEnumerable<object>> ResolveModulesAsync(string manifestId, CancellationToken ct = default)
    {
        if (!_manifests.TryGetValue(manifestId, out var manifest))
            throw new NotFoundException($"Manifest '{manifestId}' not found.");

        // Resolve infrastructure modules based on template type
        var modules = ResolveModulesForTemplate(manifest.TemplateType);
        return Task.FromResult<IEnumerable<object>>(modules);
    }

    public Task<ScanProfileResolution> ResolveScanProfileAsync(string manifestId, string cellType, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(manifestId);
        // The CELL type is checked before anything is looked up, so a bad argument is a validation error whatever else is wrong.
        var normalized = ScanCellTypes.Normalize(cellType);
        var catalog = _scanCatalog ?? throw new InvalidOperationException("The scan catalog isn't available to the manifest service.");
        if (!_manifests.TryGetValue(manifestId, out var manifest))
            throw new NotFoundException($"Manifest '{ScanText.Safe(manifestId)}' not found.");

        var section = ScanModuleYaml.Extract(manifest.YamlContent);
        if (section.Error is not null)
            throw new ArgumentException(section.Error, nameof(manifestId));

        return Task.FromResult(catalog.ResolveProfile(normalized, section.Modules));
    }

    public Task<IEnumerable<Models.ManifestTemplate>> ListTemplatesAsync(CancellationToken ct = default)
    {
        // A frozen dictionary has no order of its own; list the templates by id, as before.
        return Task.FromResult<IEnumerable<Models.ManifestTemplate>>(Templates.Values
            .OrderBy(t => t.Id, StringComparer.Ordinal)
            .Select(t => new Models.ManifestTemplate
            {
                Id = t.Id,
                Name = t.Name,
                Description = t.Description,
            }));
    }

    public async Task<Manifest> CreateFromTemplateAsync(string templateId, string customerId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(templateId);
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);

        if (!Templates.TryGetValue(templateId, out var template))
            throw new NotFoundException($"Template '{templateId}' not found. Available: {string.Join(", ", Templates.Keys.Order(StringComparer.Ordinal))}.");

        await RequireCustomerAsync(customerId, ct).ConfigureAwait(false);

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
        _manifests[manifest.Id] = manifest;

        return manifest;
    }

    public async Task<Manifest> CreateAsync(string customerId, string name, string yamlContent, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        ArgumentException.ThrowIfNullOrWhiteSpace(yamlContent);
        if (name.Length > MaxNameLength)
            throw new ArgumentException($"Manifest name is too long ({name.Length} characters; the most is {MaxNameLength}).", nameof(name));
        if (yamlContent.Length > MaxYamlContentLength)
            throw new ArgumentException(ContentTooLong(yamlContent.Length), nameof(yamlContent));

        await RequireCustomerAsync(customerId, ct).ConfigureAwait(false);

        var (isValid, errors) = ValidateYamlStructure(yamlContent, _scanCatalog);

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
        _manifests[manifest.Id] = manifest;

        return manifest;
    }

    /// <summary>Refuses a manifest for a customer that doesn't exist (best effort, as for CELLs).</summary>
    private async Task RequireCustomerAsync(string customerId, CancellationToken ct)
    {
        if (_customers is not null && await _customers.GetByIdAsync(customerId, ct).ConfigureAwait(false) is null)
            throw new NotFoundException($"Customer '{customerId}' not found.");
    }

    public async Task<Manifest> PublishAsync(string manifestId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(manifestId);

        // Signing and sealing await Key Vault and Blob Storage, so the "not sealed yet" check and the write that
        // seals are far apart. Claiming the manifest first stops a second publish from sealing it again.
        if (!_sealing.TryAdd(manifestId, 0))
            throw new ConflictException($"Manifest '{manifestId}' is already being sealed.");

        try
        {
            return await SignAndSealAsync(manifestId, ct).ConfigureAwait(false);
        }
        finally
        {
            _sealing.TryRemove(manifestId, out _);
        }
    }

    private async Task<Manifest> SignAndSealAsync(string manifestId, CancellationToken ct)
    {
        if (!_manifests.TryGetValue(manifestId, out var manifest))
            throw new NotFoundException($"Manifest '{manifestId}' not found.");

        if (manifest.IsSealed)
            throw new ConflictException($"Manifest '{manifestId}' is already sealed.");

        var (isValid, errors) = ValidateManifestContent(manifest, _scanCatalog);
        if (!isValid)
            throw new BusinessRuleException(
                $"Manifest '{manifestId}' is not valid; refusing to seal. Errors: {string.Join("; ", errors)}");

        var canonical = CanonicalizeForSigning(manifest);
        var contentBytes = Encoding.UTF8.GetBytes(canonical);
        var contentHash = SHA256.HashData(contentBytes);

        var signature = await _signer.SignAsync(contentHash, ct).ConfigureAwait(false);
        var seal = await _sealStore.SealAsync(manifestId, contentBytes, signature, ct).ConfigureAwait(false);

        var sealedManifest = manifest with
        {
            IsSealed = true,
            SealedAt = seal.SealedAt,
            SealedContentHash = Convert.ToBase64String(contentHash),
            Signature = signature.SignatureBase64,
            SignatureAlgorithm = signature.Algorithm,
            SignatureKeyId = signature.KeyId,
            SealUri = seal.SealUri,
        };

        // Applied only to the record that was signed. Nothing else changes a manifest once it exists, except a demo
        // scenario switch, which replaces or removes it: the signature belongs to the content that was signed, not
        // to whatever took its place. (The seal blob is already written and can't be withdrawn, so the message says
        // where it is.)
        return _manifests.TryUpdate(manifestId, sealedManifest, manifest)
            ? sealedManifest
            : throw new ConflictException(
                $"Manifest '{manifestId}' changed while it was being sealed, so the seal at {seal.SealUri} doesn't match it.");
    }

    /// <summary>Seed a manifest from external data.</summary>
    internal void SeedManifest(Manifest manifest) => _manifests[manifest.Id] = manifest;

    /// <summary>Clear all seeded manifests (used by scenario switching).</summary>
    internal void ClearSeed() => _manifests.Clear();

    // -----------------------------------------------------------------------
    // Private helpers
    // -----------------------------------------------------------------------

    internal static (bool IsValid, List<string> Errors) ValidateManifestContent(
        Manifest manifest,
        IScanCatalogService? scanCatalog = null)
    {
        var errors = new List<string>();

        if (string.IsNullOrWhiteSpace(manifest.YamlContent))
        {
            // Template-based manifests without content are valid
            if (manifest.TemplateType != "custom")
                return (true, errors);

            errors.Add("YAML content is required for custom manifests.");
            return (false, errors);
        }

        return ValidateYamlStructure(manifest.YamlContent, scanCatalog);
    }

    internal static (bool IsValid, List<string> Errors) ValidateYamlStructure(
        string yamlContent,
        IScanCatalogService? scanCatalog = null)
    {
        var errors = new List<string>();

        if (string.IsNullOrWhiteSpace(yamlContent))
        {
            errors.Add("YAML content cannot be empty.");
            return (false, errors);
        }

        // Basic structural validation
        if (!yamlContent.Contains("recovery:", StringComparison.OrdinalIgnoreCase))
            errors.Add("Missing required 'recovery:' section.");

        if (!yamlContent.Contains("mode:", StringComparison.OrdinalIgnoreCase))
            errors.Add("Missing required 'mode:' field in recovery section.");

        // The scan entries of spec.modules, after the checks above and only with the catalog: a manifest with no spec.modules
        // mapping gets exactly the answer it always did.
        if (scanCatalog is not null)
            errors.AddRange(ScanModuleValidation.ValidateManifest(scanCatalog.Modules, yamlContent));

        return (errors.Count == 0, errors);
    }

    internal static List<string> ComputeDiff(Manifest a, Manifest b)
    {
        var diffs = new List<string>();

        if (a.Version != b.Version)
            diffs.Add($"Version changed: {a.Version} → {b.Version}");
        if (a.TemplateType != b.TemplateType)
            diffs.Add($"Template type changed: {a.TemplateType} → {b.TemplateType}");
        if (a.Name != b.Name)
            diffs.Add($"Name changed: {a.Name} → {b.Name}");
        if (a.YamlContent != b.YamlContent)
            diffs.Add("YAML content differs");
        if (a.IsValid != b.IsValid)
            diffs.Add($"Validation status changed: {a.IsValid} → {b.IsValid}");

        return diffs;
    }

    internal static List<object> ResolveModulesForTemplate(string templateType)
    {
        var baseModules = new List<object>
        {
            new { Module = "networking", Version = "1.2.0", Status = "resolved", Required = true },
            new { Module = "identity", Version = "1.0.0", Status = "resolved", Required = true },
            new { Module = "storage", Version = "2.1.0", Status = "resolved", Required = true },
        };

        if (templateType is "tmpl-enterprise" or "enterprise")
        {
            baseModules.Add(new { Module = "confidential-compute", Version = "1.0.0", Status = "resolved", Required = false });
            baseModules.Add(new { Module = "cell-pairing", Version = "1.1.0", Status = "resolved", Required = true });
        }

        if (templateType is "tmpl-forensic" or "forensic")
        {
            baseModules.Add(new { Module = "forensic-isolation", Version = "1.0.0", Status = "resolved", Required = true });
            baseModules.Add(new { Module = "chain-of-custody", Version = "1.0.0", Status = "resolved", Required = true });
        }

        return baseModules;
    }

    // Stable JSON projection of the fields that define manifest identity for signing.
    // Excludes mutable lifecycle metadata (LastValidatedAt, IsValid) so re-validation
    // never changes the signature.
    internal static string CanonicalizeForSigning(Manifest manifest)
    {
        var canonical = new
        {
            id = manifest.Id,
            customerId = manifest.CustomerId,
            name = manifest.Name,
            version = manifest.Version,
            templateType = manifest.TemplateType,
            yamlContent = manifest.YamlContent,
            createdAt = manifest.CreatedAt.ToUniversalTime().ToString("O"),
        };
        return JsonSerializer.Serialize(canonical, CanonicalJson);
    }
}
