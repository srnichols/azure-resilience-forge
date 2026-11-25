using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Service for BCDR manifest operations.</summary>
public interface IManifestService
{
    /// <summary>Returns a manifest by id, or <see langword="null"/> when none exists.</summary>
    /// <param name="manifestId">The manifest id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<Manifest?> GetByIdAsync(string manifestId, CancellationToken ct = default);

    /// <summary>
    /// Checks manifest YAML and returns JSON with <c>ManifestId</c>, <c>IsValid</c>, <c>Errors</c>, and <c>ValidatedAt</c>.
    /// It records nothing: a manifest's validity is set when it is created, and its content never changes after that.
    /// </summary>
    /// <param name="manifestId">The manifest id to validate.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    Task<object> ValidateAsync(string manifestId, CancellationToken ct = default);

    /// <summary>Compares two manifests and returns JSON describing both versions, textual differences, change presence, and diff time.</summary>
    /// <param name="manifestIdA">First manifest id.</param>
    /// <param name="manifestIdB">Second manifest id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">Either manifest id does not exist.</exception>
    Task<object> DiffAsync(string manifestIdA, string manifestIdB, CancellationToken ct = default);

    /// <summary>Resolves infrastructure modules required by a manifest template.</summary>
    /// <param name="manifestId">The manifest id whose template should be resolved.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    Task<IEnumerable<object>> ResolveModulesAsync(string manifestId, CancellationToken ct = default);

    /// <summary>
    /// Resolves the scan profile a manifest gives for a CELL type: the scan entries of its <c>spec.modules</c> mapping
    /// laid over the catalog's defaults for that CELL type. A manifest with no such mapping resolves to the defaults.
    /// </summary>
    /// <param name="manifestId">The manifest id.</param>
    /// <param name="cellType">The CELL type the profile is for.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The manifest id is blank, the CELL type isn't one of the CELL types, or the manifest's <c>spec.modules</c> can't be read or breaks a rule.</exception>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    /// <exception cref="InvalidOperationException">No scan catalog was supplied to the service.</exception>
    Task<ScanProfileResolution> ResolveScanProfileAsync(string manifestId, string cellType, CancellationToken ct = default);

    /// <summary>Returns built-in manifest templates ordered by template id.</summary>
    /// <param name="ct">Cancels the request.</param>
    Task<IEnumerable<ManifestTemplate>> ListTemplatesAsync(CancellationToken ct = default);

    /// <summary>Creates a valid manifest from a built-in template and tracks its initial version.</summary>
    /// <param name="templateId">Built-in template id.</param>
    /// <param name="customerId">Customer id that will own the manifest.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="templateId"/> or <paramref name="customerId"/> is blank.</exception>
    /// <exception cref="NotFoundException">The template id or the customer id does not exist.</exception>
    Task<Manifest> CreateFromTemplateAsync(string templateId, string customerId, CancellationToken ct = default);

    /// <summary>Creates a custom manifest, validates its YAML structure, and tracks its initial version.</summary>
    /// <param name="customerId">Customer id that will own the manifest.</param>
    /// <param name="name">Manifest display name, at most <see cref="ManifestService.MaxNameLength"/> characters.</param>
    /// <param name="yamlContent">Manifest YAML content, at most <see cref="ManifestService.MaxYamlContentLength"/> characters; it must include <c>recovery:</c> and <c>mode:</c> to be valid.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank, or the name or the content is too long.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    Task<Manifest> CreateAsync(string customerId, string name, string yamlContent, CancellationToken ct = default);

    /// <summary>
    /// Seal a manifest: sign the canonical payload, persist to the WORM seal store,
    /// and mark the manifest as published. Idempotent only if the caller checks
    /// <see cref="Manifest.IsSealed"/> first — attempting to seal an already-sealed
    /// manifest throws <see cref="InvalidOperationException"/>.
    /// </summary>
    /// <param name="manifestId">The manifest id to seal.</param>
    /// <param name="ct">Cancels signing or seal persistence.</param>
    /// <exception cref="ArgumentException"><paramref name="manifestId"/> is blank.</exception>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    /// <exception cref="ConflictException">The manifest is already sealed or being sealed, or changed while it was being sealed.</exception>
    /// <exception cref="BusinessRuleException">The manifest is invalid.</exception>
    Task<Manifest> PublishAsync(string manifestId, CancellationToken ct = default);
}
