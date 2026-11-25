namespace Forge.ControlPlane.Models;

/// <summary>Recovery tier classification for customer SLAs.</summary>
public enum RecoveryTier
{
    Bronze,
    Silver,
    Gold
}

/// <summary>CELL operational status.</summary>
public enum CellStatus
{
    Provisioning,
    Active,
    Degraded,
    Failed,
    Decommissioning,
    Decommissioned
}

/// <summary>CELL type classification.</summary>
public enum CellType
{
    RecoveryTwinPersistent,
    RecoveryTwinEphemeral,
    ValidationTwin,
    Forensic,
    Analytics
}

/// <summary>Operation status for DR and lifecycle operations.</summary>
public enum OperationStatus
{
    Pending,
    InProgress,
    Succeeded,
    Failed,
    Cancelled
}

/// <summary>Plugin pipeline stage.</summary>
public enum PluginStage
{
    Ingest,
    Scan,
    Forensics,
    Validate,
    Recover
}

/// <summary>Customer record representing a tenant in the Forge platform.</summary>
public record Customer
{
    public required string Id { get; init; }
    public required string Name { get; init; }
    public required RecoveryTier Tier { get; init; }
    public string? ContactEmail { get; init; }
    /// <summary>Owner's Entra ID User Principal Name (login). Required for customers created via the portal/API.</summary>
    public string? OwnerUpn { get; init; }
    public required string DataResidency { get; init; }
    public required string DeploymentModel { get; init; }
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? OnboardedAt { get; init; }
    public bool IsOnboarded => OnboardedAt.HasValue;
}

/// <summary>Recovery CELL — an isolated recovery environment.</summary>
public record Cell
{
    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Region { get; init; }
    public required CellType Type { get; init; }
    public required CellStatus Status { get; init; }
    public required string Size { get; init; }
    public string? PairedCellId { get; init; }
    public string? PairedRegion { get; init; }

    /// <summary>How this CELL and its pair relate (<see cref="PairingModes"/>), or <see langword="null"/> when it is unpaired.</summary>
    public string? PairingMode { get; init; }
    public string? PartnerName { get; init; }
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? LastHealthCheck { get; init; }
    public CellHealthScore? HealthScore { get; init; }
}

/// <summary>DR or lifecycle operation tracking record.</summary>
public record Operation
{
    public required string Id { get; init; }
    public required string CellId { get; init; }
    public required string CustomerId { get; init; }
    public required string OperationType { get; init; }
    public required OperationStatus Status { get; init; }
    public DateTimeOffset StartedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? CompletedAt { get; init; }
    public long? DurationMs { get; init; }
    public string? ErrorMessage { get; init; }
    public DrConfidenceResult? ConfidenceResult { get; init; }

    /// <summary>
    /// What the scan station covered in this drill, or <see langword="null"/> when the drill ran without scan
    /// coverage. Only the demo drills of the default scenario carry a value.
    /// </summary>
    public DrScanCoverage? ScanCoverage { get; init; }
}

/// <summary>Partner plugin instance running in a CELL sandbox.</summary>
public record PluginInstance
{
    public required string Id { get; init; }
    public required string CellId { get; init; }
    public required string PartnerName { get; init; }
    public required PluginStage Stage { get; init; }
    public required string Status { get; init; }
    public string? ContainerAppId { get; init; }
    public int ConsecutiveFailures { get; init; }
    public DateTimeOffset? LastHeartbeat { get; init; }
    public DateTimeOffset DeployedAt { get; init; } = DateTimeOffset.UtcNow;
}

/// <summary>Clean room recovery session — isolated environment activation.</summary>
public record CleanRoomSession
{
    public required string Id { get; init; }
    public required string CellId { get; init; }
    public required string CustomerId { get; init; }
    public required string Status { get; init; }
    public required string ActivationReason { get; init; }
    public DateTimeOffset ActivatedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? CompletedAt { get; init; }
    public string? AttestationToken { get; init; }
    public bool ShadowIdentityProvisioned { get; init; }
}

/// <summary>BCDR manifest defining recovery scope and configuration.</summary>
public record Manifest
{
    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Name { get; init; }
    public required string Version { get; init; }
    public required string TemplateType { get; init; }
    public string? YamlContent { get; init; }
    public bool IsValid { get; init; }
    public string? ValidationError { get; init; }
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? LastValidatedAt { get; init; }

    // Sealed (WORM-published) manifest metadata.
    public bool IsSealed { get; init; }
    public DateTimeOffset? SealedAt { get; init; }
    public string? SealedContentHash { get; init; }
    public string? Signature { get; init; }
    public string? SignatureAlgorithm { get; init; }
    public string? SignatureKeyId { get; init; }
    public string? SealUri { get; init; }
}

/// <summary>4-dimension CELL health score.</summary>
public record CellHealthScore(
    double Infrastructure,
    double Plugin,
    double Network,
    double Data,
    DateTimeOffset AssessedAt)
{
    /// <summary>Overall health as weighted average (0-100).</summary>
    public double Overall => (Infrastructure + Plugin + Network + Data) / 4.0;
}

/// <summary>DR confidence scoring result from a validation drill.</summary>
public record DrConfidenceResult(
    string OperationId,
    double ConfidenceScore,
    double RtoAchievedMinutes,
    double RpoAchievedMinutes,
    int ApplicationsTested,
    int ApplicationsPassed,
    DateTimeOffset AssessedAt,
    IReadOnlyList<string> Findings);

/// <summary>How many CELLs a region holds and how many more fit.</summary>
public sealed record CellCapacity(string Region, int Available, int Total, int Used, double UtilizationPercent);

/// <summary>An onboarded customer and the one CELL assigned to it.</summary>
public sealed record OnboardingResult(Customer Customer, Cell Cell);

/// <summary>Foundry agent type per architecture policy.</summary>
public enum AgentType
{
    Operator = 1,
    Autonomous = 2
}

/// <summary>Foundry agent operational status per architecture policy.</summary>
public enum AgentStatus
{
    Enabled,
    Disabled,
    KillSwitched
}

/// <summary>Foundry agent record from the capability manifest.</summary>
public record ForgeAgent
{
    public required string Slug { get; init; }
    public required string Name { get; init; }
    public required AgentType Type { get; init; }
    public required string Owner { get; init; }
    public required AgentStatus Status { get; init; }
    public string? Schedule { get; init; }
    public DateTimeOffset? LastRunAt { get; init; }
    public int RecentFailures24h { get; init; }
    public required IReadOnlyList<string> AllowedTools { get; init; }
    public required IReadOnlyList<string> OpenBrainReadNamespaces { get; init; }
    public required IReadOnlyList<string> OpenBrainWriteNamespaces { get; init; }
    public string? RateLimitEnvelope { get; init; }
    public string? DataClassificationCeiling { get; init; }
    public string? ModelSku { get; init; }
}

/// <summary>Type 2 agent confirmation queue item.</summary>
public record AgentConfirmation
{
    public required string Id { get; init; }
    public required string AgentSlug { get; init; }
    public required string Action { get; init; }
    public required string ImpactSummary { get; init; }
    public required string Status { get; init; }
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UtcNow;
    public int TtlSeconds { get; init; } = 172800;
    public DateTimeOffset? ResolvedAt { get; init; }
    public string? ResolvedBy { get; init; }

    /// <summary>Remaining TTL before auto-reject, at <paramref name="now"/>.</summary>
    public TimeSpan TtlRemainingAt(DateTimeOffset now) => TimeSpan.FromSeconds(TtlSeconds) - (now - CreatedAt);
}

/// <summary>Audit log entry from ForgeAgentAudit_CL.</summary>
public record AgentAuditEntry
{
    public required string Id { get; init; }
    public required string Actor { get; init; }
    public required string Action { get; init; }
    public required string Severity { get; init; }
    public string? Target { get; init; }
    public string? Details { get; init; }
    public DateTimeOffset Timestamp { get; init; } = DateTimeOffset.UtcNow;
}

/// <summary>A thought stored in OpenBrain (returned by memory_search).</summary>
public record MemoryThought
{
    public required string Id { get; init; }
    public required string Namespace { get; init; }
    public required string Content { get; init; }
    public IReadOnlyList<string> Topics { get; init; } = [];
    public string? Source { get; init; }
    public string? CreatedBy { get; init; }
    public string? Supersedes { get; init; }
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UtcNow;
}

/// <summary>A quarantined thought flagged by the scrub job for policy violations.</summary>
public record QuarantinedThought
{
    public required string Id { get; init; }
    public required string OriginalNamespace { get; init; }
    public required string Content { get; init; }
    public IReadOnlyList<string> Topics { get; init; } = [];
    public required string ViolatedRule { get; init; }
    public string? Source { get; init; }
    public string? CreatedBy { get; init; }
    public string? ProposedRedaction { get; init; }
    public DateTimeOffset QuarantinedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset OriginalCreatedAt { get; init; }
}

/// <summary>Namespace summary for the Memory Explorer left rail.</summary>
public record MemoryNamespaceSummary
{
    public required string Namespace { get; init; }
    public int CaptureCount { get; init; }
    public DateTimeOffset? LastWriteAt { get; init; }
}

/// <summary>A curated search preset chip for the Memory Explorer (requirement, public contract).</summary>
public record MemorySearchPreset(
    string Label,
    string Namespace,
    IReadOnlyList<string> Topics,
    string? FreeText = null);

/// <summary>Real-time event for GraphQL subscriptions and WebSocket hub.</summary>
public record TaskEvent
{
    public required string Id { get; init; }
    public required string Type { get; init; }
    public required string Source { get; init; }
    public string SchemaVersion { get; init; } = "1.0";
    public DateTimeOffset Timestamp { get; init; } = DateTimeOffset.UtcNow;
    public object? Payload { get; init; }
}

/// <summary>Manifest template descriptor for the template catalog.</summary>
public record ManifestTemplate
{
    public required string Id { get; init; }
    public required string Name { get; init; }
    public required string Description { get; init; }
}

/// <summary>Plugin audit trail entry.</summary>
public record PluginAuditEntry
{
    public required string Action { get; init; }
    public DateTimeOffset Timestamp { get; init; } = DateTimeOffset.UtcNow;
    public required string Actor { get; init; }
}

/// <summary>Capability partner registered with the Forge platform (e.g. Litware, Tailspin, Proseware, Wingtip).</summary>
/// <remarks>Persisted to the <c>catalogs</c> Cosmos container; <c>Type</c> is the partition key discriminator.</remarks>
public record CapabilityPartner
{
    /// <summary>Cosmos partition-key discriminator (always <c>"partner"</c>).</summary>
    public string Type { get; init; } = "partner";
    public required string Id { get; init; }
    public required string Name { get; init; }
    public required string Tier { get; init; }              // preferred | standard
    public required string ContactEmail { get; init; }
    public required string Status { get; init; }            // active | suspended
    public DateTimeOffset RegisteredAt { get; init; } = DateTimeOffset.UtcNow;
    public string? Notes { get; init; }

    /// <summary>Optional partner-supplied brand package used to skin the portal when this partner is active.</summary>
    public BrandPackage? Brand { get; init; }
}

/// <summary>
/// Partner-supplied branding metadata for skinning the operator portal. All
/// fields are optional; missing fields fall back to <c>ForgeBrand</c> defaults
/// in <see cref="Forge.ControlPlane.Services.BrandingService"/>.
/// </summary>
public record BrandPackage
{
    public string? ProductName { get; init; }
    public string? ShortName { get; init; }
    public string? Tagline { get; init; }
    public string? PortalName { get; init; }
    public string? LogoUrl { get; init; }
    public string? IconUrl { get; init; }
    public BrandPalette? Palette { get; init; }
}

/// <summary>CSS-friendly color palette for a partner brand. All fields are optional.</summary>
public record BrandPalette
{
    public string? Primary { get; init; }
    public string? Accent { get; init; }
    public string? HeaderBackground { get; init; }
    public string? HeaderForeground { get; init; }
    public string? NavBackground { get; init; }
    public string? StatusSuccess { get; init; }
    public string? StatusWarning { get; init; }
    public string? StatusError { get; init; }
}

/// <summary>Capability module submitted by a partner — attaches to a CELL via the BCDR Manifest.</summary>
/// <remarks>Persisted to the <c>catalogs</c> Cosmos container; <c>Type</c> is the partition key discriminator.</remarks>
public record CapabilityModule
{
    /// <summary>Cosmos partition-key discriminator (always <c>"module"</c>).</summary>
    public string Type { get; init; } = "module";
    public required string Id { get; init; }
    public required string PartnerId { get; init; }
    public required string Name { get; init; }
    public required string Version { get; init; }           // SemVer
    public required string Kind { get; init; }              // data-plane | scan | forensics | runbook | avm
    public required string ReviewStatus { get; init; }      // submitted | in-review | approved | rejected
    public required IReadOnlyList<string> AttachmentPoints { get; init; }  // e.g. onIngest, onScan, onRecover
    public string? AvmRef { get; init; }
    public DateTimeOffset SubmittedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? ReviewedAt { get; init; }
    public string? ReviewNotes { get; init; }
}
