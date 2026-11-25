using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Data;

internal static class CosmosDocumentEquality
{
    public static bool ContainsTransition<T>(
        T before,
        T expected,
        T committed,
        params Func<T, object?>[] changedValues)
    {
        foreach (var changedValue in changedValues)
        {
            var expectedValue = changedValue(expected);
            if (!ValuesEqual(changedValue(before), expectedValue)
                && !ValuesEqual(changedValue(committed), expectedValue))
            {
                return false;
            }
        }

        return true;
    }

    private static bool ValuesEqual(object? left, object? right)
    {
        if (ReferenceEquals(left, right))
        {
            return true;
        }

        if (left is null || right is null || left.GetType() != right.GetType())
        {
            return false;
        }

        if (left is string || left.GetType().IsValueType)
        {
            return left.Equals(right);
        }

        return JsonNode.DeepEquals(
            JsonSerializer.SerializeToNode(left, left.GetType()),
            JsonSerializer.SerializeToNode(right, right.GetType()));
    }
}

internal sealed class CosmosOutcomeUnknownException : IOException
{
    public CosmosOutcomeUnknownException(string message, Exception readbackFailure)
        : base(message, readbackFailure)
    {
    }

    public CosmosOutcomeUnknownException(string message, Exception writeFailure, Exception readbackFailure)
        : base(message, new AggregateException(writeFailure, readbackFailure))
    {
    }
}

internal static class CosmosOutcome
{
    public static bool IsUnknown(Exception failure)
    {
        if (failure is CosmosOutcomeUnknownException)
        {
            return true;
        }

        if (failure is AggregateException aggregate
            && aggregate.Flatten().InnerExceptions.Any(IsUnknown))
        {
            return true;
        }

        return failure.InnerException is not null && IsUnknown(failure.InnerException);
    }

    public static async Task<T> ReadBackAsync<T>(
        string message,
        Exception writeFailure,
        Func<Task<T>> readBack,
        Func<Exception, Exception> classify)
    {
        try
        {
            return await readBack();
        }
        catch (Exception readbackFailure)
        {
            throw classify(new CosmosOutcomeUnknownException(message, writeFailure, readbackFailure));
        }
    }
}

internal static class CosmosCancellation
{
    public static async Task ReconcileAsync<T>(
        OperationCanceledException cancellation,
        Func<Task<T?>> readBack,
        Func<Task> compensate)
        where T : class
    {
        try
        {
            if (await readBack() is null)
            {
                await compensate();
            }
        }
        catch (Exception reconciliationFailure)
        {
            throw new OperationCanceledException(
                "The operation was cancelled, and its durable outcome could not be reconciled. The reservation was retained.",
                reconciliationFailure,
                cancellation.CancellationToken);
        }
    }
}

/// <summary>
/// Internal persistence shape for customer records and the case-insensitive name registry. The public
/// <see cref="Customer"/> contract stays unchanged while the persisted shape satisfies the customers container's
/// <c>/customerId</c> partition-key path.
/// </summary>
internal sealed record CosmosCustomerDocument
{
    public const string CustomerKind = "customer";
    public const string NameRegistryKind = "name-registry";
    public const string NameRegistryId = "system-customer-name-registry";
    public const string NameRegistryPartition = "system-customer-name-registry";

    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Kind { get; init; }
    public int Version { get; init; }
    public string? Name { get; init; }
    public RecoveryTier? Tier { get; init; }
    public string? ContactEmail { get; init; }
    public string? OwnerUpn { get; init; }
    public string? DataResidency { get; init; }
    public string? DeploymentModel { get; init; }
    public DateTimeOffset? CreatedAt { get; init; }
    public DateTimeOffset? OnboardedAt { get; init; }
    public Dictionary<string, string> NameOwners { get; init; } = new(StringComparer.OrdinalIgnoreCase);

    public static CosmosCustomerDocument FromCustomer(Customer customer) => new()
    {
        Id = customer.Id,
        CustomerId = customer.Id,
        Kind = CustomerKind,
        Name = customer.Name,
        Tier = customer.Tier,
        ContactEmail = customer.ContactEmail,
        OwnerUpn = customer.OwnerUpn,
        DataResidency = customer.DataResidency,
        DeploymentModel = customer.DeploymentModel,
        CreatedAt = customer.CreatedAt,
        OnboardedAt = customer.OnboardedAt,
    };

    public Customer ToCustomer()
    {
        if (Kind != CustomerKind)
            throw new InvalidOperationException("The customer document has an unexpected kind.");

        return new Customer
        {
            Id = Id,
            Name = Required(Name, nameof(Name)),
            Tier = Tier ?? throw new InvalidOperationException("The customer document is missing its tier."),
            ContactEmail = ContactEmail,
            OwnerUpn = OwnerUpn,
            DataResidency = Required(DataResidency, nameof(DataResidency)),
            DeploymentModel = Required(DeploymentModel, nameof(DeploymentModel)),
            CreatedAt = CreatedAt ?? throw new InvalidOperationException("The customer document is missing its creation time."),
            OnboardedAt = OnboardedAt,
        };
    }

    public static CosmosCustomerDocument NewNameRegistry() => new()
    {
        Id = NameRegistryId,
        CustomerId = NameRegistryPartition,
        Kind = NameRegistryKind,
        NameOwners = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase),
    };

    public CosmosCustomerDocument WithNameOwner(string name, string customerId)
    {
        var owners = new Dictionary<string, string>(NameOwners, StringComparer.OrdinalIgnoreCase)
        {
            [name] = customerId,
        };
        return this with { NameOwners = owners, Version = Version + 1 };
    }

    public CosmosCustomerDocument WithoutNameOwner(string name, string customerId)
    {
        if (!NameOwners.TryGetValue(name, out var owner) || owner != customerId)
        {
            return this;
        }

        var owners = new Dictionary<string, string>(NameOwners, StringComparer.OrdinalIgnoreCase);
        owners.Remove(name);
        return this with { NameOwners = owners, Version = Version + 1 };
    }

    public CosmosCustomerDocument KeepingOnlyName(string customerId, string normalizedName)
    {
        var owners = NameOwners
            .Where(pair => pair.Value != customerId || pair.Key.Equals(normalizedName, StringComparison.OrdinalIgnoreCase))
            .ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.OrdinalIgnoreCase);
        return owners.Count == NameOwners.Count
            ? this
            : this with { NameOwners = owners, Version = Version + 1 };
    }

    public CosmosCustomerDocument WithoutAllNames(string customerId)
    {
        var owners = NameOwners
            .Where(pair => pair.Value != customerId)
            .ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.OrdinalIgnoreCase);
        return owners.Count == NameOwners.Count
            ? this
            : this with { NameOwners = owners, Version = Version + 1 };
    }

    private static string Required(string? value, string field) =>
        value ?? throw new InvalidOperationException($"The customer document is missing {field}.");
}

/// <summary>
/// Internal persistence shape for CELL records and the durable id/region registry. The registry reserves regional
/// capacity and maps cell ids to the <c>/customerId</c> partition without adding a public API field.
/// </summary>
internal sealed record CosmosCellDocument
{
    public const string CellKind = "cell";
    public const string RegistryKind = "cell-registry";
    public const string RegistryId = "system-cell-registry";
    public const string RegistryPartition = "system-cell-registry";

    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Kind { get; init; }
    public int Version { get; init; }
    public string? Region { get; init; }
    public CellType? Type { get; init; }
    public CellStatus? Status { get; init; }
    public string? Size { get; init; }
    public string? PairedCellId { get; init; }
    public string? PairedRegion { get; init; }
    public string? PairingMode { get; init; }
    public string? PartnerName { get; init; }
    public DateTimeOffset? CreatedAt { get; init; }
    public DateTimeOffset? LastHealthCheck { get; init; }
    public CellHealthScore? HealthScore { get; init; }
    public Dictionary<string, CosmosCellReservation> Cells { get; init; } = new(StringComparer.Ordinal);

    public static CosmosCellDocument FromCell(Cell cell) => new()
    {
        Id = cell.Id,
        CustomerId = cell.CustomerId,
        Kind = CellKind,
        Region = cell.Region,
        Type = cell.Type,
        Status = cell.Status,
        Size = cell.Size,
        PairedCellId = cell.PairedCellId,
        PairedRegion = cell.PairedRegion,
        PairingMode = cell.PairingMode,
        PartnerName = cell.PartnerName,
        CreatedAt = cell.CreatedAt,
        LastHealthCheck = cell.LastHealthCheck,
        HealthScore = cell.HealthScore,
    };

    public Cell ToCell()
    {
        if (Kind != CellKind)
            throw new InvalidOperationException("The CELL document has an unexpected kind.");

        return new Cell
        {
            Id = Id,
            CustomerId = CustomerId,
            Region = Required(Region, nameof(Region)),
            Type = Type ?? throw new InvalidOperationException("The CELL document is missing its type."),
            Status = Status ?? throw new InvalidOperationException("The CELL document is missing its status."),
            Size = Required(Size, nameof(Size)),
            PairedCellId = PairedCellId,
            PairedRegion = PairedRegion,
            PairingMode = PairingMode,
            PartnerName = PartnerName,
            CreatedAt = CreatedAt ?? throw new InvalidOperationException("The CELL document is missing its creation time."),
            LastHealthCheck = LastHealthCheck,
            HealthScore = HealthScore,
        };
    }

    public static CosmosCellDocument NewRegistry() => new()
    {
        Id = RegistryId,
        CustomerId = RegistryPartition,
        Kind = RegistryKind,
        Cells = new Dictionary<string, CosmosCellReservation>(StringComparer.Ordinal),
    };

    public CosmosCellDocument WithReservation(CosmosCellReservation reservation)
    {
        var cells = new Dictionary<string, CosmosCellReservation>(Cells, StringComparer.Ordinal)
        {
            [reservation.CellId] = reservation,
        };
        return this with { Cells = cells, Version = Version + 1 };
    }

    public CosmosCellDocument WithoutReservation(string cellId)
    {
        if (!Cells.ContainsKey(cellId))
        {
            return this;
        }

        var cells = new Dictionary<string, CosmosCellReservation>(Cells, StringComparer.Ordinal);
        cells.Remove(cellId);
        return this with { Cells = cells, Version = Version + 1 };
    }

    private static string Required(string? value, string field) =>
        value ?? throw new InvalidOperationException($"The CELL document is missing {field}.");
}

internal sealed record CosmosCellReservation(string CellId, string CustomerId, string Region);

/// <summary>Maps item ids to their customer partition for containers partitioned by <c>/customerId</c>.</summary>
internal sealed record CosmosCustomerPartitionRegistryDocument
{
    public const string ManifestRegistryId = "system-manifest-registry";
    public const string ManifestRegistryPartition = "system-manifest-registry";
    public const string RecoveryRegistryId = "system-recovery-registry";
    public const string RecoveryRegistryPartition = "system-recovery-registry";
    public const string OperationRegistryId = "system-operation-registry";
    public const string OperationRegistryPartition = "system-operation-registry";

    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Kind { get; init; }
    public int Version { get; init; }
    public Dictionary<string, string> Partitions { get; init; } = new(StringComparer.Ordinal);

    public static CosmosCustomerPartitionRegistryDocument New(string registryId) => new()
    {
        Id = registryId,
        CustomerId = registryId,
        Kind = "partition-registry",
        Partitions = new Dictionary<string, string>(StringComparer.Ordinal),
    };

    public bool HasPartition(string itemId, string customerId) =>
        Partitions.TryGetValue(itemId, out var partition) && partition == customerId;

    public CosmosCustomerPartitionRegistryDocument WithItem(string itemId, string customerId)
    {
        var partitions = new Dictionary<string, string>(Partitions, StringComparer.Ordinal)
        {
            [itemId] = customerId,
        };
        return this with { Partitions = partitions, Version = Version + 1 };
    }

    public CosmosCustomerPartitionRegistryDocument WithoutItem(string itemId)
    {
        if (!Partitions.ContainsKey(itemId))
        {
            return this;
        }

        var partitions = new Dictionary<string, string>(Partitions, StringComparer.Ordinal);
        partitions.Remove(itemId);
        return this with { Partitions = partitions, Version = Version + 1 };
    }
}

/// <summary>Internal Cosmos shape for manifests, including the cross-host publication claim.</summary>
internal sealed record CosmosManifestDocument
{
    public const string ManifestKind = "manifest";

    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Kind { get; init; }
    public string? Name { get; init; }
    public string? Version { get; init; }
    public string? TemplateType { get; init; }
    public string? YamlContent { get; init; }
    public bool IsValid { get; init; }
    public string? ValidationError { get; init; }
    public DateTimeOffset? CreatedAt { get; init; }
    public DateTimeOffset? LastValidatedAt { get; init; }
    public bool IsSealed { get; init; }
    public DateTimeOffset? SealedAt { get; init; }
    public string? SealedContentHash { get; init; }
    public string? Signature { get; init; }
    public string? SignatureAlgorithm { get; init; }
    public string? SignatureKeyId { get; init; }
    public string? SealUri { get; init; }
    public string? SealingClaim { get; init; }
    public DateTimeOffset? SealingStartedAt { get; init; }

    public static CosmosManifestDocument FromManifest(Manifest manifest) => new()
    {
        Id = manifest.Id,
        CustomerId = manifest.CustomerId,
        Kind = ManifestKind,
        Name = manifest.Name,
        Version = manifest.Version,
        TemplateType = manifest.TemplateType,
        YamlContent = manifest.YamlContent,
        IsValid = manifest.IsValid,
        ValidationError = manifest.ValidationError,
        CreatedAt = manifest.CreatedAt,
        LastValidatedAt = manifest.LastValidatedAt,
        IsSealed = manifest.IsSealed,
        SealedAt = manifest.SealedAt,
        SealedContentHash = manifest.SealedContentHash,
        Signature = manifest.Signature,
        SignatureAlgorithm = manifest.SignatureAlgorithm,
        SignatureKeyId = manifest.SignatureKeyId,
        SealUri = manifest.SealUri,
    };

    public Manifest ToManifest()
    {
        if (Kind != ManifestKind)
            throw new InvalidOperationException("The manifest document has an unexpected kind.");

        return new Manifest
        {
            Id = Id,
            CustomerId = CustomerId,
            Name = Required(Name, nameof(Name)),
            Version = Required(Version, nameof(Version)),
            TemplateType = Required(TemplateType, nameof(TemplateType)),
            YamlContent = YamlContent,
            IsValid = IsValid,
            ValidationError = ValidationError,
            CreatedAt = CreatedAt ?? throw new InvalidOperationException("The manifest document is missing its creation time."),
            LastValidatedAt = LastValidatedAt,
            IsSealed = IsSealed,
            SealedAt = SealedAt,
            SealedContentHash = SealedContentHash,
            Signature = Signature,
            SignatureAlgorithm = SignatureAlgorithm,
            SignatureKeyId = SignatureKeyId,
            SealUri = SealUri,
        };
    }

    private static string Required(string? value, string field) =>
        value ?? throw new InvalidOperationException($"The manifest document is missing {field}.");
}

/// <summary>Internal plug-in state, including its audit log, persisted under the <c>/cellId</c> partition.</summary>
internal sealed record CosmosPluginDocument
{
    public const string PluginKind = "plugin";

    public required string Id { get; init; }
    public required string CellId { get; init; }
    public required string Kind { get; init; }
    public string? PartnerName { get; init; }
    public PluginStage? Stage { get; init; }
    public string? Status { get; init; }
    public string? ContainerAppId { get; init; }
    public int ConsecutiveFailures { get; init; }
    public DateTimeOffset? LastHeartbeat { get; init; }
    public DateTimeOffset? DeployedAt { get; init; }
    public List<PluginAuditEntry> AuditEntries { get; init; } = [];

    public static CosmosPluginDocument FromPlugin(PluginInstance plugin, IEnumerable<PluginAuditEntry> auditEntries) => new()
    {
        Id = plugin.Id,
        CellId = plugin.CellId,
        Kind = PluginKind,
        PartnerName = plugin.PartnerName,
        Stage = plugin.Stage,
        Status = plugin.Status,
        ContainerAppId = plugin.ContainerAppId,
        ConsecutiveFailures = plugin.ConsecutiveFailures,
        LastHeartbeat = plugin.LastHeartbeat,
        DeployedAt = plugin.DeployedAt,
        AuditEntries = auditEntries.ToList(),
    };

    public PluginInstance ToPlugin()
    {
        if (Kind != PluginKind)
            throw new InvalidOperationException("The plug-in document has an unexpected kind.");

        return new PluginInstance
        {
            Id = Id,
            CellId = CellId,
            PartnerName = Required(PartnerName, nameof(PartnerName)),
            Stage = Stage ?? throw new InvalidOperationException("The plug-in document is missing its stage."),
            Status = Required(Status, nameof(Status)),
            ContainerAppId = ContainerAppId,
            ConsecutiveFailures = ConsecutiveFailures,
            LastHeartbeat = LastHeartbeat,
            DeployedAt = DeployedAt ?? throw new InvalidOperationException("The plug-in document is missing its deployment time."),
        };
    }

    public CosmosPluginDocument WithAudit(PluginAuditEntry entry) =>
        this with { AuditEntries = [.. AuditEntries, entry] };

    private static string Required(string? value, string field) =>
        value ?? throw new InvalidOperationException($"The plug-in document is missing {field}.");
}

/// <summary>Internal durable clean-room recovery state and attestation evidence.</summary>
internal sealed record CosmosRecoverySessionDocument
{
    public const string SessionKind = "recovery-session";

    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Kind { get; init; }
    public string? CellId { get; init; }
    public string? Status { get; init; }
    public string? ActivationReason { get; init; }
    public DateTimeOffset? ActivatedAt { get; init; }
    public DateTimeOffset? CompletedAt { get; init; }
    public string? AttestationToken { get; init; }
    public bool ShadowIdentityProvisioned { get; init; }
    public bool? IdentityVerified { get; init; }
    public bool? NetworkIsolated { get; init; }
    public bool? DataIntegrityConfirmed { get; init; }
    public bool? AuditTrailComplete { get; init; }
    public string? IntegrityHash { get; init; }
    public DateTimeOffset? AttestedAt { get; init; }

    public static CosmosRecoverySessionDocument FromSession(CleanRoomSession session) => new()
    {
        Id = session.Id,
        CustomerId = session.CustomerId,
        Kind = SessionKind,
        CellId = session.CellId,
        Status = session.Status,
        ActivationReason = session.ActivationReason,
        ActivatedAt = session.ActivatedAt,
        CompletedAt = session.CompletedAt,
        AttestationToken = session.AttestationToken,
        ShadowIdentityProvisioned = session.ShadowIdentityProvisioned,
    };

    public CleanRoomSession ToSession()
    {
        if (Kind != SessionKind)
            throw new InvalidOperationException("The recovery document has an unexpected kind.");

        return new CleanRoomSession
        {
            Id = Id,
            CellId = Required(CellId, nameof(CellId)),
            CustomerId = CustomerId,
            Status = Required(Status, nameof(Status)),
            ActivationReason = Required(ActivationReason, nameof(ActivationReason)),
            ActivatedAt = ActivatedAt ?? throw new InvalidOperationException("The recovery document is missing its activation time."),
            CompletedAt = CompletedAt,
            AttestationToken = AttestationToken,
            ShadowIdentityProvisioned = ShadowIdentityProvisioned,
        };
    }

    private static string Required(string? value, string field) =>
        value ?? throw new InvalidOperationException($"The recovery document is missing {field}.");
}

/// <summary>Maps recovery session ids to customer partitions and enforces one active session per CELL.</summary>
internal sealed record CosmosRecoveryRegistryDocument
{
    public const string RegistryId = "system-recovery-registry";
    public const string RegistryPartition = "system-recovery-registry";

    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Kind { get; init; }
    public int Version { get; init; }
    public Dictionary<string, string> Partitions { get; init; } = new(StringComparer.Ordinal);
    public Dictionary<string, string> ActiveByCell { get; init; } = new(StringComparer.Ordinal);

    public static CosmosRecoveryRegistryDocument New() => new()
    {
        Id = RegistryId,
        CustomerId = RegistryPartition,
        Kind = "recovery-registry",
        Partitions = new Dictionary<string, string>(StringComparer.Ordinal),
        ActiveByCell = new Dictionary<string, string>(StringComparer.Ordinal),
    };

    public CosmosRecoveryRegistryDocument WithSession(string sessionId, string customerId, string cellId)
    {
        var partitions = new Dictionary<string, string>(Partitions, StringComparer.Ordinal) { [sessionId] = customerId };
        var active = new Dictionary<string, string>(ActiveByCell, StringComparer.Ordinal) { [cellId] = sessionId };
        return this with { Partitions = partitions, ActiveByCell = active, Version = Version + 1 };
    }

    public CosmosRecoveryRegistryDocument WithoutActive(string cellId, string sessionId)
    {
        if (!ActiveByCell.TryGetValue(cellId, out var activeSession) || activeSession != sessionId)
        {
            return this;
        }

        var active = new Dictionary<string, string>(ActiveByCell, StringComparer.Ordinal);
        active.Remove(cellId);
        return this with { ActiveByCell = active, Version = Version + 1 };
    }
}

/// <summary>Internal durable DR operation record.</summary>
internal sealed record CosmosOperationDocument
{
    public const string OperationKind = "operation";

    public required string Id { get; init; }
    public required string CustomerId { get; init; }
    public required string Kind { get; init; }
    public string? CellId { get; init; }
    public string? OperationType { get; init; }
    public OperationStatus? Status { get; init; }
    public DateTimeOffset? StartedAt { get; init; }
    public DateTimeOffset? CompletedAt { get; init; }
    public long? DurationMs { get; init; }
    public string? ErrorMessage { get; init; }
    public DrConfidenceResult? ConfidenceResult { get; init; }
    public DrScanCoverage? ScanCoverage { get; init; }

    public static CosmosOperationDocument FromOperation(Operation operation) => new()
    {
        Id = operation.Id,
        CustomerId = operation.CustomerId,
        Kind = OperationKind,
        CellId = operation.CellId,
        OperationType = operation.OperationType,
        Status = operation.Status,
        StartedAt = operation.StartedAt,
        CompletedAt = operation.CompletedAt,
        DurationMs = operation.DurationMs,
        ErrorMessage = operation.ErrorMessage,
        ConfidenceResult = operation.ConfidenceResult,
        ScanCoverage = operation.ScanCoverage,
    };

    public Operation ToOperation()
    {
        if (Kind != OperationKind)
            throw new InvalidOperationException("The operation document has an unexpected kind.");

        return new Operation
        {
            Id = Id,
            CellId = Required(CellId, nameof(CellId)),
            CustomerId = CustomerId,
            OperationType = Required(OperationType, nameof(OperationType)),
            Status = Status ?? throw new InvalidOperationException("The operation document is missing its status."),
            StartedAt = StartedAt ?? throw new InvalidOperationException("The operation document is missing its start time."),
            CompletedAt = CompletedAt,
            DurationMs = DurationMs,
            ErrorMessage = ErrorMessage,
            ConfidenceResult = ConfidenceResult,
            ScanCoverage = ScanCoverage,
        };
    }

    private static string Required(string? value, string field) =>
        value ?? throw new InvalidOperationException($"The operation document is missing {field}.");
}

/// <summary>Cross-host plug-in id partition and duplicate-registration registry.</summary>
internal sealed record CosmosPluginRegistryDocument
{
    public const string RegistryId = "system-plugin-registry";
    public const string RegistryPartition = "system-plugin-registry";

    public required string Id { get; init; }
    public required string CellId { get; init; }
    public required string Kind { get; init; }
    public int Version { get; init; }
    public Dictionary<string, string> Partitions { get; init; } = new(StringComparer.Ordinal);
    public Dictionary<string, string> Registrations { get; init; } = new(StringComparer.Ordinal);

    public static CosmosPluginRegistryDocument New() => new()
    {
        Id = RegistryId,
        CellId = RegistryPartition,
        Kind = "plugin-registry",
        Partitions = new Dictionary<string, string>(StringComparer.Ordinal),
        Registrations = new Dictionary<string, string>(StringComparer.Ordinal),
    };

    public CosmosPluginRegistryDocument WithRegistration(string pluginId, string cellId, string registrationKey)
    {
        var partitions = new Dictionary<string, string>(Partitions, StringComparer.Ordinal)
        {
            [pluginId] = cellId,
        };
        var registrations = new Dictionary<string, string>(Registrations, StringComparer.Ordinal)
        {
            [registrationKey] = pluginId,
        };
        return this with { Partitions = partitions, Registrations = registrations, Version = Version + 1 };
    }

    public CosmosPluginRegistryDocument WithoutPlugin(string pluginId, string registrationKey)
    {
        if (!Partitions.ContainsKey(pluginId) && !Registrations.ContainsKey(registrationKey))
        {
            return this;
        }

        var partitions = new Dictionary<string, string>(Partitions, StringComparer.Ordinal);
        var registrations = new Dictionary<string, string>(Registrations, StringComparer.Ordinal);
        partitions.Remove(pluginId);
        registrations.Remove(registrationKey);
        return this with { Partitions = partitions, Registrations = registrations, Version = Version + 1 };
    }
}
