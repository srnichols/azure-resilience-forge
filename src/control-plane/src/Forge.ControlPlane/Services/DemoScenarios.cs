using System.Collections.Frozen;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Built-in demo scenarios. Each factory returns a fully populated
/// <see cref="DemoScenario"/> ready to be applied via
/// <see cref="IScenarioSwitcher"/>.
/// </summary>
public static class DemoScenarios
{
    /// <summary>All available scenarios, in picker display order, with timestamps relative to <paramref name="now"/>.</summary>
    public static IReadOnlyList<DemoScenario> All(DateTimeOffset now) => [Default(now), Ransomware(now), Greenfield(now)];

    private static string DemoAttestationToken(string label) => $"demo-attestation-{label}";

    /// <summary>Look up a scenario by id, falling back to Default; timestamps are relative to <paramref name="now"/>.</summary>
    public static DemoScenario ById(string? id, DateTimeOffset now) => id switch
    {
        "ransomware" => Ransomware(now),
        "greenfield" => Greenfield(now),
        _ => Default(now),
    };

    // -----------------------------------------------------------------------
    // Default — the canonical "things are working" fleet
    // -----------------------------------------------------------------------

    /// <summary>Three customers, paired CELLs, mostly healthy fleet.</summary>
    public static DemoScenario Default(DateTimeOffset now)
    {
        return new DemoScenario
        {
            Id = "default",
            Name = "Default — mixed fleet",
            Description = "Three customers, paired persistent twins, one degraded plugin, one active clean room.",
            Customers =
            [
                new Customer { Id = "cust-contoso", Name = "Contoso Ltd", Tier = RecoveryTier.Gold, ContactEmail = "ops@contoso.com", OwnerUpn = "operator@example.com", DataResidency = "us", DeploymentModel = "saas-managed", CreatedAt = now.AddDays(-90), OnboardedAt = now.AddDays(-85) },
                new Customer { Id = "cust-fabrikam", Name = "Fabrikam Inc", Tier = RecoveryTier.Silver, ContactEmail = "it@fabrikam.com", OwnerUpn = "operator@example.com", DataResidency = "eu", DeploymentModel = "standalone-otc", CreatedAt = now.AddDays(-60), OnboardedAt = now.AddDays(-55) },
                new Customer { Id = "cust-northwind", Name = "Northwind Traders", Tier = RecoveryTier.Bronze, ContactEmail = "admin@northwind.com", OwnerUpn = "operator@example.com", DataResidency = "us", DeploymentModel = "saas-managed", CreatedAt = now.AddDays(-30) },
            ],
            Cells =
            [
                new Cell { Id = "cell-con-eus-01", CustomerId = "cust-contoso", Region = "eastus2", Type = CellType.RecoveryTwinPersistent, Status = CellStatus.Active, Size = CellSizes.Standard, PartnerName = PartnerKeys.Litware, PairedCellId = "cell-con-wus-01", PairedRegion = "westus3", PairingMode = PairingModes.ActivePassive, CreatedAt = now.AddDays(-80), HealthScore = new CellHealthScore(95, 90, 98, 92, now.AddHours(-1)), LastHealthCheck = now.AddHours(-1) },
                new Cell { Id = "cell-con-wus-01", CustomerId = "cust-contoso", Region = "westus3", Type = CellType.RecoveryTwinPersistent, Status = CellStatus.Active, Size = CellSizes.Standard, PartnerName = PartnerKeys.Litware, PairedCellId = "cell-con-eus-01", PairedRegion = "eastus2", PairingMode = PairingModes.ActivePassive, CreatedAt = now.AddDays(-80), HealthScore = new CellHealthScore(92, 88, 95, 90, now.AddHours(-2)), LastHealthCheck = now.AddHours(-2) },
                new Cell { Id = "cell-fab-weu-01", CustomerId = "cust-fabrikam", Region = "westeurope", Type = CellType.ValidationTwin, Status = CellStatus.Active, Size = CellSizes.Standard, PartnerName = PartnerKeys.Litware, CreatedAt = now.AddDays(-50), HealthScore = new CellHealthScore(88, 85, 90, 86, now.AddHours(-3)), LastHealthCheck = now.AddHours(-3) },
                new Cell { Id = "cell-fab-neu-01", CustomerId = "cust-fabrikam", Region = "northeurope", Type = CellType.RecoveryTwinEphemeral, Status = CellStatus.Degraded, Size = CellSizes.Large, CreatedAt = now.AddDays(-40), HealthScore = new CellHealthScore(65, 70, 72, 60, now.AddHours(-6)), LastHealthCheck = now.AddHours(-6) },
                new Cell { Id = "cell-nw-eus-01", CustomerId = "cust-northwind", Region = "eastus", Type = CellType.ValidationTwin, Status = CellStatus.Provisioning, Size = CellSizes.Standard, CreatedAt = now.AddDays(-5) },
                new Cell { Id = "cell-nw-eus-02", CustomerId = "cust-northwind", Region = "eastus2", Type = CellType.Forensic, Status = CellStatus.Active, Size = CellSizes.Standard, CreatedAt = now.AddDays(-3) },
            ],
            Operations =
            [
                new Operation { Id = "op-001", CellId = "cell-con-eus-01", CustomerId = "cust-contoso", OperationType = "dr-validation-full", Status = OperationStatus.Succeeded, StartedAt = now.AddDays(-7), CompletedAt = now.AddDays(-7).AddMinutes(45), DurationMs = 2_700_000, ConfidenceResult = new DrConfidenceResult("op-001", 92.3, 42, 12, 15, 14, now.AddDays(-7), ["Minor storage latency"]), ScanCoverage = DemoScanSamples.Coverage("op-001") },
                new Operation { Id = "op-002", CellId = "cell-con-eus-01", CustomerId = "cust-contoso", OperationType = "dr-validation-smoke", Status = OperationStatus.Succeeded, StartedAt = now.AddDays(-3), CompletedAt = now.AddDays(-3).AddMinutes(15), DurationMs = 900_000 },
                new Operation { Id = "op-003", CellId = "cell-con-wus-01", CustomerId = "cust-contoso", OperationType = "dr-validation-full", Status = OperationStatus.Succeeded, StartedAt = now.AddDays(-5), CompletedAt = now.AddDays(-5).AddMinutes(50), DurationMs = 3_000_000, ConfidenceResult = new DrConfidenceResult("op-003", 88.1, 48, 14, 15, 13, now.AddDays(-5), ["DNS propagation delay", "Plugin timeout on scan stage"]), ScanCoverage = DemoScanSamples.Coverage("op-003") },
                new Operation { Id = "op-004", CellId = "cell-fab-weu-01", CustomerId = "cust-fabrikam", OperationType = "dr-validation-full", Status = OperationStatus.Succeeded, StartedAt = now.AddDays(-10), CompletedAt = now.AddDays(-10).AddMinutes(30), DurationMs = 1_800_000, ConfidenceResult = new DrConfidenceResult("op-004", 85.7, 52, 18, 14, 12, now.AddDays(-10), ["Smoke stage degraded"]), ScanCoverage = DemoScanSamples.Coverage("op-004") },
                new Operation { Id = "op-005", CellId = "cell-fab-weu-01", CustomerId = "cust-fabrikam", OperationType = "dr-validation-smoke", Status = OperationStatus.Failed, StartedAt = now.AddDays(-2), CompletedAt = now.AddDays(-2).AddMinutes(8), DurationMs = 480_000, ErrorMessage = "Plugin health check failed during scan stage" },
                new Operation { Id = "op-006", CellId = "cell-fab-neu-01", CustomerId = "cust-fabrikam", OperationType = "cell-provisioning", Status = OperationStatus.Succeeded, StartedAt = now.AddDays(-40), CompletedAt = now.AddDays(-40).AddMinutes(20), DurationMs = 1_200_000 },
                new Operation { Id = "op-007", CellId = "cell-nw-eus-01", CustomerId = "cust-northwind", OperationType = "cell-provisioning", Status = OperationStatus.InProgress, StartedAt = now.AddMinutes(-10) },
                new Operation { Id = "op-008", CellId = "cell-nw-eus-02", CustomerId = "cust-northwind", OperationType = "dr-validation-full", Status = OperationStatus.Pending, StartedAt = now },
                new Operation { Id = "op-009", CellId = "cell-con-eus-01", CustomerId = "cust-contoso", OperationType = "dr-scheduled-full", Status = OperationStatus.Pending, StartedAt = now.AddDays(1) },
                new Operation { Id = "op-010", CellId = "cell-fab-weu-01", CustomerId = "cust-fabrikam", OperationType = "plugin-restart", Status = OperationStatus.Succeeded, StartedAt = now.AddDays(-1), CompletedAt = now.AddDays(-1).AddMinutes(2), DurationMs = 120_000 },
            ],
            Plugins =
            [
                new PluginInstance { Id = "plg-lit-01", CellId = "cell-con-eus-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Ingest, Status = PluginStatus.Healthy, LastHeartbeat = now.AddMinutes(-2), DeployedAt = now.AddDays(-80) },
                new PluginInstance { Id = "plg-lit-02", CellId = "cell-con-wus-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Ingest, Status = PluginStatus.Healthy, LastHeartbeat = now.AddMinutes(-5), DeployedAt = now.AddDays(-80) },
                new PluginInstance { Id = "plg-lit-03", CellId = "cell-fab-weu-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Scan, Status = PluginStatus.Degraded, ConsecutiveFailures = 3, LastHeartbeat = now.AddMinutes(-15), DeployedAt = now.AddDays(-50) },
                new PluginInstance { Id = "plg-lit-04", CellId = "cell-con-eus-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Recover, Status = PluginStatus.Healthy, LastHeartbeat = now.AddMinutes(-1), DeployedAt = now.AddDays(-80) },
                new PluginInstance { Id = "plg-lit-05", CellId = "cell-fab-neu-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Ingest, Status = PluginStatus.Failed, ConsecutiveFailures = 7, LastHeartbeat = now.AddHours(-2), DeployedAt = now.AddDays(-40) },
            ],
            Manifests =
            [
                new Manifest { Id = "mfst-con-01", CustomerId = "cust-contoso", Name = "Contoso Full DR", Version = "2.1.0", TemplateType = "tmpl-enterprise", IsValid = true, CreatedAt = now.AddDays(-70), LastValidatedAt = now.AddDays(-1) },
                new Manifest { Id = "mfst-fab-01", CustomerId = "cust-fabrikam", Name = "Fabrikam Basic Recovery", Version = "1.0.0", TemplateType = "tmpl-basic", IsValid = true, CreatedAt = now.AddDays(-45) },
            ],
            Sessions =
            [
                new CleanRoomSession { Id = "rcv-con-001", CellId = "cell-con-eus-01", CustomerId = "cust-contoso", Status = CleanRoomStatus.Active, ActivationReason = "Ransomware incident — INC-2026-0417", ActivatedAt = now.AddHours(-4), ShadowIdentityProvisioned = true },
                new CleanRoomSession { Id = "rcv-fab-001", CellId = "cell-fab-weu-01", CustomerId = "cust-fabrikam", Status = CleanRoomStatus.Completed, ActivationReason = "Scheduled DR drill — quarterly", ActivatedAt = now.AddDays(-3), CompletedAt = now.AddDays(-3).AddHours(2), ShadowIdentityProvisioned = true, AttestationToken = DemoAttestationToken("fabrikam-completed") },
                new CleanRoomSession { Id = "rcv-con-002", CellId = "cell-con-wus-01", CustomerId = "cust-contoso", Status = CleanRoomStatus.Attested, ActivationReason = "Failover validation — paired region test", ActivatedAt = now.AddDays(-1), ShadowIdentityProvisioned = true, AttestationToken = DemoAttestationToken("contoso-attested") },
            ],
        };
    }

    // -----------------------------------------------------------------------
    // Ransomware — all hands on deck
    // -----------------------------------------------------------------------

    /// <summary>Active incident: one customer under attack, multiple clean rooms in flight, degraded plugins.</summary>
    public static DemoScenario Ransomware(DateTimeOffset now)
    {
        return new DemoScenario
        {
            Id = "ransomware",
            Name = "Ransomware — active incident",
            Description = "Contoso under active ransomware attack. Three clean-room sessions in flight, failover decisions pending.",
            Customers =
            [
                new Customer { Id = "cust-contoso", Name = "Contoso Ltd", Tier = RecoveryTier.Gold, ContactEmail = "ops@contoso.com", OwnerUpn = "operator@example.com", DataResidency = "us", DeploymentModel = "saas-managed", CreatedAt = now.AddDays(-90), OnboardedAt = now.AddDays(-85) },
                new Customer { Id = "cust-fabrikam", Name = "Fabrikam Inc", Tier = RecoveryTier.Silver, ContactEmail = "it@fabrikam.com", OwnerUpn = "operator@example.com", DataResidency = "eu", DeploymentModel = "standalone-otc", CreatedAt = now.AddDays(-60), OnboardedAt = now.AddDays(-55) },
            ],
            Cells =
            [
                new Cell { Id = "cell-con-eus-01", CustomerId = "cust-contoso", Region = "eastus2", Type = CellType.RecoveryTwinPersistent, Status = CellStatus.Failed, Size = CellSizes.Standard, PartnerName = PartnerKeys.Litware, PairedCellId = "cell-con-wus-01", PairedRegion = "westus3", PairingMode = PairingModes.ActivePassive, CreatedAt = now.AddDays(-80), HealthScore = new CellHealthScore(25, 15, 40, 20, now.AddMinutes(-5)), LastHealthCheck = now.AddMinutes(-5) },
                new Cell { Id = "cell-con-wus-01", CustomerId = "cust-contoso", Region = "westus3", Type = CellType.RecoveryTwinPersistent, Status = CellStatus.Active, Size = CellSizes.Standard, PartnerName = PartnerKeys.Litware, PairedCellId = "cell-con-eus-01", PairedRegion = "eastus2", PairingMode = PairingModes.ActivePassive, CreatedAt = now.AddDays(-80), HealthScore = new CellHealthScore(92, 88, 95, 90, now.AddMinutes(-2)), LastHealthCheck = now.AddMinutes(-2) },
                new Cell { Id = "cell-con-eus-02", CustomerId = "cust-contoso", Region = "eastus2", Type = CellType.Forensic, Status = CellStatus.Active, Size = CellSizes.Large, CreatedAt = now.AddHours(-6), HealthScore = new CellHealthScore(98, 95, 100, 96, now.AddMinutes(-1)), LastHealthCheck = now.AddMinutes(-1) },
                new Cell { Id = "cell-fab-weu-01", CustomerId = "cust-fabrikam", Region = "westeurope", Type = CellType.ValidationTwin, Status = CellStatus.Active, Size = CellSizes.Standard, PartnerName = PartnerKeys.Litware, CreatedAt = now.AddDays(-50), HealthScore = new CellHealthScore(88, 85, 90, 86, now.AddHours(-1)), LastHealthCheck = now.AddHours(-1) },
            ],
            Operations =
            [
                new Operation { Id = "op-r01", CellId = "cell-con-eus-01", CustomerId = "cust-contoso", OperationType = "incident-triage", Status = OperationStatus.InProgress, StartedAt = now.AddHours(-6) },
                new Operation { Id = "op-r02", CellId = "cell-con-wus-01", CustomerId = "cust-contoso", OperationType = "failover-prep", Status = OperationStatus.InProgress, StartedAt = now.AddHours(-4) },
                new Operation { Id = "op-r03", CellId = "cell-con-eus-02", CustomerId = "cust-contoso", OperationType = "forensic-capture", Status = OperationStatus.Succeeded, StartedAt = now.AddHours(-5), CompletedAt = now.AddHours(-4), DurationMs = 3_600_000 },
                new Operation { Id = "op-r04", CellId = "cell-con-eus-01", CustomerId = "cust-contoso", OperationType = "dr-validation-smoke", Status = OperationStatus.Failed, StartedAt = now.AddHours(-7), CompletedAt = now.AddHours(-7).AddMinutes(3), DurationMs = 180_000, ErrorMessage = "Multiple plugin failures — ransomware signatures detected" },
                new Operation { Id = "op-r05", CellId = "cell-fab-weu-01", CustomerId = "cust-fabrikam", OperationType = "dr-validation-full", Status = OperationStatus.Succeeded, StartedAt = now.AddDays(-1), CompletedAt = now.AddDays(-1).AddMinutes(35), DurationMs = 2_100_000, ConfidenceResult = new DrConfidenceResult("op-r05", 87.2, 40, 12, 15, 14, now.AddDays(-1), []) },
            ],
            Plugins =
            [
                new PluginInstance { Id = "plg-r01", CellId = "cell-con-eus-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Ingest, Status = PluginStatus.Failed, ConsecutiveFailures = 9, LastHeartbeat = now.AddHours(-3), DeployedAt = now.AddDays(-80) },
                new PluginInstance { Id = "plg-r02", CellId = "cell-con-eus-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Scan, Status = PluginStatus.Failed, ConsecutiveFailures = 12, LastHeartbeat = now.AddHours(-4), DeployedAt = now.AddDays(-80) },
                new PluginInstance { Id = "plg-r03", CellId = "cell-con-wus-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Ingest, Status = PluginStatus.Healthy, LastHeartbeat = now.AddMinutes(-1), DeployedAt = now.AddDays(-80) },
                new PluginInstance { Id = "plg-r04", CellId = "cell-con-eus-02", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Scan, Status = PluginStatus.Healthy, LastHeartbeat = now.AddMinutes(-2), DeployedAt = now.AddHours(-6) },
                new PluginInstance { Id = "plg-r05", CellId = "cell-fab-weu-01", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Ingest, Status = PluginStatus.Healthy, LastHeartbeat = now.AddMinutes(-3), DeployedAt = now.AddDays(-50) },
            ],
            Manifests =
            [
                new Manifest { Id = "mfst-con-01", CustomerId = "cust-contoso", Name = "Contoso Full DR", Version = "2.1.0", TemplateType = "tmpl-enterprise", IsValid = true, CreatedAt = now.AddDays(-70), LastValidatedAt = now.AddDays(-1) },
                new Manifest { Id = "mfst-con-02", CustomerId = "cust-contoso", Name = "Contoso Forensic Capture", Version = "1.0.0", TemplateType = "tmpl-forensic", IsValid = true, CreatedAt = now.AddHours(-6) },
            ],
            Sessions =
            [
                new CleanRoomSession { Id = "rcv-r001", CellId = "cell-con-wus-01", CustomerId = "cust-contoso", Status = CleanRoomStatus.Active, ActivationReason = "INC-2026-0420 — active ransomware, failover prep", ActivatedAt = now.AddHours(-4), ShadowIdentityProvisioned = true },
                new CleanRoomSession { Id = "rcv-r002", CellId = "cell-con-eus-02", CustomerId = "cust-contoso", Status = CleanRoomStatus.Attesting, ActivationReason = "INC-2026-0420 — forensic chain of custody", ActivatedAt = now.AddHours(-6), ShadowIdentityProvisioned = true },
                new CleanRoomSession { Id = "rcv-r003", CellId = "cell-con-eus-01", CustomerId = "cust-contoso", Status = CleanRoomStatus.Failed, ActivationReason = "INC-2026-0420 — initial recovery attempt aborted", ActivatedAt = now.AddHours(-7), CompletedAt = now.AddHours(-6).AddMinutes(-30), ShadowIdentityProvisioned = false },
            ],
        };
    }

    // -----------------------------------------------------------------------
    // Greenfield — brand-new customer, clean slate
    // -----------------------------------------------------------------------

    /// <summary>One customer mid-onboarding, no DR history yet.</summary>
    public static DemoScenario Greenfield(DateTimeOffset now)
    {
        return new DemoScenario
        {
            Id = "greenfield",
            Name = "Greenfield — first customer",
            Description = "Single customer being onboarded. First CELL provisioning in flight, no DR history.",
            Customers =
            [
                new Customer { Id = "cust-adatum", Name = "Adatum Corp", Tier = RecoveryTier.Silver, ContactEmail = "admin@adatum.com", OwnerUpn = "operator@example.com", DataResidency = "us", DeploymentModel = "saas-managed", CreatedAt = now.AddDays(-2) },
            ],
            Cells =
            [
                new Cell { Id = "cell-ada-eus-01", CustomerId = "cust-adatum", Region = "eastus", Type = CellType.RecoveryTwinPersistent, Status = CellStatus.Provisioning, Size = CellSizes.Standard, CreatedAt = now.AddMinutes(-45) },
            ],
            Operations =
            [
                new Operation { Id = "op-g01", CellId = "cell-ada-eus-01", CustomerId = "cust-adatum", OperationType = "cell-provisioning", Status = OperationStatus.InProgress, StartedAt = now.AddMinutes(-45) },
            ],
            Plugins = [],
            Manifests = [],
            Sessions = [],
        };
    }
}

/// <summary>
/// The embedded samples the scan coverage of the demo drills is read from when a scenario is seeded: a stage 4
/// result v2 and a stage 6 artifact for each drill, with the keys of the shared scan fixtures that a coverage read uses, so a seeded drill goes
/// through <see cref="ScanCoverageMapper"/> as the artifacts of a real drill do, and a test compares each sample with the fixture the
/// test project links, so the seeds cannot drift from the shape the mapper reads. The modules and their modes follow the scan catalog's
/// defaults for the CELL type of the seeded cell. The finding texts and references are examples, and the mapper never copies them.
/// </summary>
internal static class DemoScanSamples
{
    private static readonly FrozenDictionary<string, (string Stage4, string Stage6)> Samples = new Dictionary<string, (string Stage4, string Stage6)>
    {
        // Every module complete (a persistent recovery twin: the gate module is required).
        ["op-001"] = (Op001Stage4, Op001Stage6),

        // Partial: a module still awaiting its scan, and a recommended module the profile switched off.
        ["op-003"] = (Op003Stage4, Op003Stage6),

        // Failed: the gate module of a validation twin reports a high finding.
        ["op-004"] = (Op004Stage4, Op004Stage6),
    }.ToFrozenDictionary(StringComparer.Ordinal);

    private const string Op001Stage4 = """
        {
          "schemaVersion": "2.0",
          "runId": "dr-demo-op-001",
          "evidence": "mock",
          "profile": { "source": "defaults", "cellType": "recovery-twin-persistent" },
          "engines": [
            { "engine": { "id": "defender-posture" }, "mode": "advisory", "required": false, "coverage": { "state": "complete", "fraction": 1 }, "findings": [ { "id": "f-001", "severity": "low", "category": "posture", "title": "Example low finding", "resourceRef": "restored/vm-twin-example" }, { "id": "f-002", "severity": "info", "category": "posture", "title": "Example informational finding", "resourceRef": "restored/vm-twin-example" } ] },
            { "engine": { "id": "defender-storage-scan" }, "mode": "gate", "required": true, "coverage": { "state": "complete", "fraction": 1 }, "findings": [] },
            { "engine": { "id": "defender-ti" }, "mode": "advisory", "required": false, "coverage": { "state": "complete", "fraction": 1 }, "findings": [] }
          ],
          "coverage": { "fraction": 1, "recommended": ["defender-posture", "defender-storage-scan", "defender-ti"], "incomplete": [], "requiredIncomplete": [] }
        }
        """;

    private const string Op001Stage6 = """{ "runId": "dr-demo-op-001", "securityHealth": 0.96, "overall": 92.3, "overallResult": "pass" }""";

    private const string Op003Stage4 = """
        {
          "schemaVersion": "2.0",
          "runId": "dr-demo-op-003",
          "evidence": "mock",
          "profile": { "source": "overrides", "cellType": "recovery-twin-persistent" },
          "engines": [
            { "engine": { "id": "defender-agentless-vm" }, "mode": "advisory", "required": false, "coverage": { "state": "partial", "reason": "awaiting-scan", "fraction": 0.5 }, "findings": [ { "id": "f-001", "severity": "medium", "category": "vulnerability", "title": "Example medium finding", "resourceRef": "restored/vm-twin-example" } ] },
            { "engine": { "id": "defender-posture" }, "mode": "advisory", "required": false, "coverage": { "state": "complete", "fraction": 1 }, "findings": [ { "id": "f-002", "severity": "low", "category": "posture", "title": "Example low finding", "resourceRef": "restored/vm-twin-example" }, { "id": "f-003", "severity": "low", "category": "posture", "title": "Example low finding", "resourceRef": "restored/vm-twin-example" }, { "id": "f-004", "severity": "medium", "category": "posture", "title": "Example medium finding", "resourceRef": "restored/vm-twin-example" } ] },
            { "engine": { "id": "defender-storage-scan" }, "mode": "gate", "required": true, "coverage": { "state": "complete", "fraction": 1 }, "findings": [] },
            { "engine": { "id": "defender-ti" }, "mode": "advisory", "required": false, "coverage": { "state": "skipped", "reason": "disabled", "fraction": 0 }, "findings": [] }
          ],
          "coverage": { "fraction": 0.625, "recommended": ["defender-posture", "defender-storage-scan", "defender-ti"], "incomplete": ["defender-agentless-vm", "defender-ti"], "requiredIncomplete": [] }
        }
        """;

    private const string Op003Stage6 = """{ "runId": "dr-demo-op-003", "securityHealth": 0.72, "overall": 88.1, "overallResult": "partial" }""";

    private const string Op004Stage4 = """
        {
          "schemaVersion": "2.0",
          "runId": "dr-demo-op-004",
          "evidence": "mock",
          "profile": { "source": "defaults", "cellType": "validation-twin" },
          "engines": [
            { "engine": { "id": "defender-posture" }, "mode": "advisory", "required": false, "coverage": { "state": "complete", "fraction": 1 }, "findings": [ { "id": "f-002", "severity": "medium", "category": "posture", "title": "Example medium finding", "resourceRef": "restored/vm-twin-example" }, { "id": "f-003", "severity": "medium", "category": "posture", "title": "Example medium finding", "resourceRef": "restored/vm-twin-example" }, { "id": "f-004", "severity": "low", "category": "posture", "title": "Example low finding", "resourceRef": "restored/vm-twin-example" } ] },
            { "engine": { "id": "defender-storage-scan" }, "mode": "gate", "required": false, "coverage": { "state": "complete", "fraction": 1 }, "findings": [ { "id": "f-001", "severity": "high", "category": "malware", "title": "Example high finding", "resourceRef": "restored/vm-twin-example" }, { "id": "f-005", "severity": "medium", "category": "malware", "title": "Example medium finding", "resourceRef": "restored/vm-twin-example" } ] },
            { "engine": { "id": "defender-ti" }, "mode": "advisory", "required": false, "coverage": { "state": "complete", "fraction": 1 }, "findings": [] }
          ],
          "coverage": { "fraction": 1, "recommended": ["defender-posture", "defender-storage-scan", "defender-ti"], "incomplete": [], "requiredIncomplete": [] }
        }
        """;

    private const string Op004Stage6 = """{ "runId": "dr-demo-op-004", "securityHealth": 0.41, "overall": 85.7, "overallResult": "fail" }""";

    /// <summary>The ids of the demo drills that carry scan coverage.</summary>
    internal static IReadOnlyCollection<string> OperationIds => Samples.Keys;

    /// <summary>The stage 4 result v2 sample of a demo drill.</summary>
    internal static string Stage4(string operationId) => Samples[operationId].Stage4;

    /// <summary>The stage 6 artifact sample of a demo drill.</summary>
    internal static string Stage6(string operationId) => Samples[operationId].Stage6;

    /// <summary>The scan coverage of a demo drill: what <see cref="ScanCoverageMapper"/> reads of its two samples.</summary>
    internal static DrScanCoverage Coverage(string operationId) =>
        ScanCoverageMapper.FromArtifacts(Stage4(operationId), Stage6(operationId), operationId)
        ?? throw new InvalidOperationException($"The demo scan sample of '{operationId}' is not a stage 4 result v2.");
}
