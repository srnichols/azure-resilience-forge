using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.FileProviders;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Options;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The engine flag <c>Forge:Scoring:Engine</c>. Today the control plane scores a drill with the
/// interim formula (<c>DrValidationService.ComputeConfidenceScore</c>: RTO 30%, RPO 30%, application pass rate 40%,
/// from a generator seeded by the operation id). This file first pins what the unmodified service answers, so that the
/// flag can be added without changing a value, a member or an API shape: five fixed operation ids, the results that
/// seeded operations carry (shown as recorded, public contract), the eight members of <see cref="DrConfidenceResult"/> and the
/// public members of <see cref="IDrValidationService"/>.
/// </summary>
public sealed class DrConfidenceEngineFlagTests
{
    private static readonly DateTimeOffset Start = new(2026, 11, 13, 9, 0, 0, TimeSpan.Zero);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // The values below pin the interim formula. They are what the service answers for the operation ID alone (the three scores
    // that carry an overrun were first worked out by
    // hand and then read from a run of the unmodified service, which agreed). The five ids cover every branch of the
    // findings (none, RTO only, RPO only, application failure only, all three); the first RTO finding also pins the
    // whole-minute wording of an overrun that rounds to the target ("60m vs 60m target"). Columns: id, score, RTO and
    // RPO minutes, applications tested and passed, and the findings joined by a bar.
    public static TheoryData<string, double, double, double, int, int, string> PinnedRows => new()
    {
        { "op-e3779b1", 100.0, 57.5, 11.1, 16, 16, "" },
        { "op-891921a", 99.6, 60.3, 11.8, 13, 13, "RTO exceeded target (60m vs 60m target)" },
        { "op-7156075", 92.3, 48.4, 17.6, 14, 14, "RPO exceeded target (18m vs 15m target)" },
        { "op-c6ef362", 97.1, 45.8, 12.1, 14, 13, "1 application(s) failed validation" },
        { "op-8d12dfd", 90.2, 60.8, 16.7, 12, 11, "RTO exceeded target (61m vs 60m target)|RPO exceeded target (17m vs 15m target)|1 application(s) failed validation" },
    };

    [Theory]
    [MemberData(nameof(PinnedRows))]
    public async Task ASucceededOperationWithoutAScore_GetsThePinnedInterimValues(
        string id, double score, double rto, double rpo, int tested, int passed, string findings)
    {
        var clock = new FakeTimeProvider(Start);
        var dr = new DrValidationService(new CellService(clock), clock, simulateDrills: true);
        var operation = SucceededOperation(id);
        dr.SeedOperation(operation);

        var confidence = await dr.GetConfidenceAsync(id, Ct);

        Assert.NotNull(confidence);
        Assert.Equal(id, confidence.OperationId);
        Assert.Equal(score, confidence.ConfidenceScore);
        Assert.Equal(rto, confidence.RtoAchievedMinutes);
        Assert.Equal(rpo, confidence.RpoAchievedMinutes);
        Assert.Equal(tested, confidence.ApplicationsTested);
        Assert.Equal(passed, confidence.ApplicationsPassed);
        Assert.Equal(operation.CompletedAt, confidence.AssessedAt);
        Assert.Equal(findings.Length == 0 ? [] : findings.Split('|'), confidence.Findings);
    }

    [Fact]
    public async Task ADrillThatCompletes_StoresTheScoreARereadWouldReproduce_AndShowsItAsRecorded()
    {
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var dr = new DrValidationService(cells, clock, simulateDrills: true);

        var drill = await dr.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct);
        var stored = drill.ConfidenceResult;
        var read = await dr.GetConfidenceAsync(drill.Id, Ct);

        Assert.NotNull(stored);
        Assert.Same(stored, read);
        Assert.Equal(drill.CompletedAt, stored.AssessedAt);
    }

    [Fact]
    public async Task ASeededOperationThatCarriesAResult_IsShownAsRecorded()
    {
        var clock = new FakeTimeProvider(Start);
        var dr = new DrValidationService(new CellService(clock), clock, simulateDrills: true);
        var recorded = new DrConfidenceResult("op-recorded", 71.5, 55.5, 13.5, 20, 17, Start.AddDays(-9), ["A recorded finding"]);
        dr.SeedOperation(SucceededOperation("op-recorded") with { ConfidenceResult = recorded });

        var first = await dr.GetConfidenceAsync("op-recorded", Ct);
        clock.Advance(TimeSpan.FromDays(2));
        var second = await dr.GetConfidenceAsync("op-recorded", Ct);

        Assert.Same(recorded, first);
        Assert.Same(recorded, second);
        Assert.Same(recorded, (await dr.GetStatusAsync("op-recorded", Ct))!.ConfidenceResult);
    }

    [Fact]
    public async Task TheDemoHost_ShowsTheSeededResultsOfTheDefaultScenarioAsRecorded()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        var dr = factory.Services.GetRequiredService<IDrValidationService>();

        await AssertRecordedAsync(dr, "op-001", 92.3, 42.0, 12.0, 15, 14, ["Minor storage latency"]);
        await AssertRecordedAsync(dr, "op-003", 88.1, 48.0, 14.0, 15, 13, ["DNS propagation delay", "Plugin timeout on scan stage"]);
        await AssertRecordedAsync(dr, "op-004", 85.7, 52.0, 18.0, 14, 12, ["Smoke stage degraded"]);
    }

    [Fact]
    public async Task TheDemoHost_ShowsTheSeededResultOfTheRansomwareScenarioAsRecorded()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.UseSetting("Forge:Scenario", "ransomware"));
        var dr = factory.Services.GetRequiredService<IDrValidationService>();

        await AssertRecordedAsync(dr, "op-r05", 87.2, 40.0, 12.0, 15, 14, []);
    }

    [Fact]
    public void DrConfidenceResult_KeepsItsEightMembers_InTheirOrder()
    {
        var constructor = Assert.Single(typeof(DrConfidenceResult).GetConstructors());
        var members = constructor.GetParameters().Select(p => $"{p.Name}:{Describe(p.ParameterType)}").ToArray();

        Assert.Equal(
            [
                "OperationId:String",
                "ConfidenceScore:Double",
                "RtoAchievedMinutes:Double",
                "RpoAchievedMinutes:Double",
                "ApplicationsTested:Int32",
                "ApplicationsPassed:Int32",
                "AssessedAt:DateTimeOffset",
                "Findings:IReadOnlyList<String>",
            ],
            members);
        foreach (var parameter in constructor.GetParameters())
        {
            var property = typeof(DrConfidenceResult).GetProperty(parameter.Name!, BindingFlags.Public | BindingFlags.Instance);
            Assert.NotNull(property);
            Assert.Equal(parameter.ParameterType, property.PropertyType);
        }
    }

    [Fact]
    public void IDrValidationService_KeepsItsPublicMembers()
    {
        var members = typeof(IDrValidationService)
            .GetMembers(BindingFlags.Public | BindingFlags.Instance | BindingFlags.Static | BindingFlags.DeclaredOnly)
            .Select(Signature)
            .OrderBy(text => text, StringComparer.Ordinal)
            .ToArray();

        Assert.Equal(
            [
                "Int32 MaxHistoryLimit = 100",
                "Task<DrConfidenceResult> GetConfidenceAsync(String operationId, CancellationToken ct)",
                "Task<DrScanCoverage> GetScanCoverageAsync(String operationId, CancellationToken ct)",
                "Task<IEnumerable<Operation>> GetHistoryAsync(String cellId, Int32 limit, CancellationToken ct)",
                "Task<IEnumerable<Operation>> ListAllAsync(String typeFilter, CancellationToken ct)",
                "Task<Operation> GetStatusAsync(String operationId, CancellationToken ct)",
                "Task<Operation> ScheduleAsync(String cellId, String cronExpression, String testProfile, CancellationToken ct)",
                "Task<Operation> TriggerAsync(String cellId, String testProfile, CancellationToken ct)",
            ],
            members);
    }

    // ---- the flag Forge:Scoring:Engine ----------------------------------------------------------------------------

    [Theory]
    [MemberData(nameof(PinnedRows))]
    public async Task WithTheInterimEngine_ExplicitOrByDefault_TheValuesAreThePinnedOnes(
        string id, double score, double rto, double rpo, int tested, int passed, string findings)
    {
        foreach (var explicitSetting in new[] { false, true })
        {
            var clock = new FakeTimeProvider(Start);
            var options = explicitSetting ? new ForgeOptions { Scoring = new ForgeScoringOptions { Engine = ScoreEngines.Interim } } : new ForgeOptions();
            var dr = new DrValidationService(new CellService(clock), clock, simulateDrills: true, Options.Create(options));
            dr.SeedOperation(SucceededOperation(id));

            var confidence = await dr.GetConfidenceAsync(id, Ct);

            Assert.NotNull(confidence);
            Assert.Equal(score, confidence.ConfidenceScore);
            Assert.Equal(rto, confidence.RtoAchievedMinutes);
            Assert.Equal(rpo, confidence.RpoAchievedMinutes);
            Assert.Equal(tested, confidence.ApplicationsTested);
            Assert.Equal(passed, confidence.ApplicationsPassed);
            Assert.Equal(findings.Length == 0 ? [] : findings.Split('|'), confidence.Findings);
        }
    }

    [Theory]
    [MemberData(nameof(PinnedRows))]
    public async Task WithV2_TheFactsAreThePinnedOnes_TheScoreIsTheEnginesAndTheInterimWordingIsKept(
        string id, double score, double rto, double rpo, int tested, int passed, string findings)
    {
        var clock = new FakeTimeProvider(Start);
        var dr = NewService(clock, ScoreEngines.V2);
        var operation = SucceededOperation(id);
        dr.SeedOperation(operation);

        var confidence = await dr.GetConfidenceAsync(id, Ct);

        Assert.NotNull(confidence);
        var expected = ScoreV2.Compute(new SimulatedScoreInputSource().GetInput(operation));
        Assert.True(expected.Overall == confidence.ConfidenceScore, $"The score {confidence.ConfidenceScore} is not the engine's {expected.Overall} (the interim score is {score}).");
        Assert.Equal(id, confidence.OperationId);
        Assert.Equal(rto, confidence.RtoAchievedMinutes);
        Assert.Equal(rpo, confidence.RpoAchievedMinutes);
        Assert.Equal(tested, confidence.ApplicationsTested);
        Assert.Equal(passed, confidence.ApplicationsPassed);
        Assert.Equal(operation.CompletedAt, confidence.AssessedAt);
        foreach (var interimFinding in findings.Length == 0 ? [] : findings.Split('|'))
        {
            Assert.Contains(interimFinding, confidence.Findings);
        }
    }

    [Fact]
    public async Task WithV2_TheFactsAreTheInterimOnes_ForTwentyOperations_AndOnlyTheScoreAndTheFindingsChange()
    {
        var clock = new FakeTimeProvider(Start);
        var interim = NewService(clock, ScoreEngines.Interim);
        var v2 = NewService(clock, ScoreEngines.V2);
        var differentScores = 0;
        var differentFindings = 0;

        for (var number = 0; number < 20; number++)
        {
            var id = $"op-twenty-{number:D2}";
            var operation = SucceededOperation(id);
            interim.SeedOperation(operation);
            v2.SeedOperation(operation);

            var before = await interim.GetConfidenceAsync(id, Ct);
            var after = await v2.GetConfidenceAsync(id, Ct);

            Assert.NotNull(before);
            Assert.NotNull(after);
            Assert.Equal(before.OperationId, after.OperationId);
            Assert.Equal(before.RtoAchievedMinutes, after.RtoAchievedMinutes);
            Assert.Equal(before.RpoAchievedMinutes, after.RpoAchievedMinutes);
            Assert.Equal(before.ApplicationsTested, after.ApplicationsTested);
            Assert.Equal(before.ApplicationsPassed, after.ApplicationsPassed);
            Assert.Equal(before.AssessedAt, after.AssessedAt);
            foreach (var interimFinding in before.Findings)
            {
                Assert.Contains(interimFinding, after.Findings);
            }

            differentScores += before.ConfidenceScore == after.ConfidenceScore ? 0 : 1;
            differentFindings += before.Findings.SequenceEqual(after.Findings) ? 0 : 1;
        }

        Assert.True(differentScores >= 10, $"Only {differentScores} of 20 scores differ: the engine setting changed nothing.");
        Assert.True(differentFindings >= 1, "No finding list differs: the reasons of ScoreV2 never reach the findings.");
    }

    [Fact]
    public async Task WithV2_EveryReadGivesTheSameAnswer_AndStoresNothing()
    {
        var clock = new FakeTimeProvider(Start);
        var dr = NewService(clock, ScoreEngines.V2);
        var unscored = SucceededOperation("op-v2-read");
        dr.SeedOperation(unscored);
        var listBefore = (await dr.ListAllAsync(ct: Ct)).ToList();

        var first = await dr.GetConfidenceAsync(unscored.Id, Ct);
        clock.Advance(TimeSpan.FromHours(3));
        var second = await dr.GetConfidenceAsync(unscored.Id, Ct);

        Assert.NotNull(first);
        Assert.Equal(JsonSerializer.Serialize(first), JsonSerializer.Serialize(second));
        Assert.Equal(unscored, await dr.GetStatusAsync(unscored.Id, Ct));
        Assert.Null((await dr.GetStatusAsync(unscored.Id, Ct))!.ConfidenceResult);
        Assert.Equal(listBefore, (await dr.ListAllAsync(ct: Ct)).ToList());
    }

    [Theory]
    [InlineData(ScoreEngines.Interim)]
    [InlineData(ScoreEngines.V2)]
    public async Task ASeededResult_IsReturnedUnchanged_UnderEitherEngine(string engine)
    {
        var clock = new FakeTimeProvider(Start);
        var dr = NewService(clock, engine);
        var recorded = new DrConfidenceResult("op-kept", 71.5, 55.5, 13.5, 20, 17, Start.AddDays(-9), ["A recorded finding"]);
        dr.SeedOperation(SucceededOperation("op-kept") with { ConfidenceResult = recorded });

        var read = await dr.GetConfidenceAsync("op-kept", Ct);

        Assert.Same(recorded, read);
        Assert.Same(recorded, (await dr.GetStatusAsync("op-kept", Ct))!.ConfidenceResult);
    }

    [Fact]
    public async Task AStoredResult_IsNeverRecomputed_WhenTheSettingChangesLater_ButAnUnscoredOperationFollowsTheSetting()
    {
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var forge = new ForgeOptions();
        var dr = new DrValidationService(cells, clock, simulateDrills: true, Options.Create(forge));
        dr.SeedOperation(SucceededOperation("op-late"));

        var drillUnderInterim = await dr.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct);
        var lateUnderInterim = await dr.GetConfidenceAsync("op-late", Ct);
        forge.Scoring.Engine = ScoreEngines.V2;
        var drillUnderV2 = await dr.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct);
        var lateUnderV2 = await dr.GetConfidenceAsync("op-late", Ct);

        // Each drill keeps the score it was stored with, whichever engine reads it later.
        Assert.Same(drillUnderInterim.ConfidenceResult, await dr.GetConfidenceAsync(drillUnderInterim.Id, Ct));
        Assert.Same(drillUnderV2.ConfidenceResult, await dr.GetConfidenceAsync(drillUnderV2.Id, Ct));
        forge.Scoring.Engine = ScoreEngines.Interim;
        Assert.Same(drillUnderV2.ConfidenceResult, await dr.GetConfidenceAsync(drillUnderV2.Id, Ct));
        Assert.Same(drillUnderInterim.ConfidenceResult, await dr.GetConfidenceAsync(drillUnderInterim.Id, Ct));
        Assert.Equal(drillUnderV2.CompletedAt, drillUnderV2.ConfidenceResult!.AssessedAt);

        // An operation that carries no stored result is scored by whatever the setting says when it is read.
        Assert.NotNull(lateUnderInterim);
        Assert.NotNull(lateUnderV2);
        Assert.NotEqual(JsonSerializer.Serialize(lateUnderInterim), JsonSerializer.Serialize(lateUnderV2));
        Assert.Equal(JsonSerializer.Serialize(lateUnderInterim), JsonSerializer.Serialize(await dr.GetConfidenceAsync("op-late", Ct)));
    }

    [Fact]
    public async Task ADrillThatCompletesUnderV2_StoresTheScoreOfTheEngine_OverTheSimulatedInput()
    {
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var dr = new DrValidationService(cells, clock, simulateDrills: true, Options.Create(new ForgeOptions { Scoring = new ForgeScoringOptions { Engine = ScoreEngines.V2 } }));

        var drill = await dr.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct);

        var stored = drill.ConfidenceResult;
        Assert.NotNull(stored);
        var input = new SimulatedScoreInputSource().GetInput(drill);
        Assert.Equal(ScoreV2.Compute(input).Overall, stored.ConfidenceScore);
        Assert.Equal(drill.Id, stored.OperationId);
        Assert.Equal(drill.CompletedAt, stored.AssessedAt);
        Assert.Same(stored, await dr.GetConfidenceAsync(drill.Id, Ct));
    }

    [Fact]
    public void TheEngineSetting_DefaultsToInterim_OnAFreshOptionsObject()
    {
        var options = new ForgeOptions();

        Assert.Equal(ScoreEngines.Interim, options.Scoring.Engine);
        Assert.Equal("Forge:Scoring:Engine", ForgeScoringOptions.EngineSetting);
        options.EnsureAllowedIn(new StubHostEnvironment { EnvironmentName = "Production" });
    }

    [Theory]
    [InlineData("v3")]
    [InlineData("V2")]
    [InlineData("Interim")]
    [InlineData("")]
    [InlineData(" v2")]
    [InlineData("v2 ")]
    [InlineData("interim,v2")]
    public void AnUnknownEngine_FailsTheStartupCheck_WithAMessageThatNamesBothEngines(string engine)
    {
        var options = new ForgeOptions { Scoring = new ForgeScoringOptions { Engine = engine } };

        var failure = Assert.Throws<InvalidOperationException>(() => options.EnsureAllowedIn(new StubHostEnvironment { EnvironmentName = "Staging" }));

        Assert.Contains(ScoreEngines.Interim, failure.Message, StringComparison.Ordinal);
        Assert.Contains(ScoreEngines.V2, failure.Message, StringComparison.Ordinal);
        Assert.Contains(ForgeScoringOptions.EngineSetting, failure.Message, StringComparison.Ordinal);
        Assert.Throws<InvalidOperationException>(options.Scoring.EnsureValid);
    }

    [Theory]
    [InlineData(ScoreEngines.Interim)]
    [InlineData(ScoreEngines.V2)]
    public void AKnownEngine_PassesTheStartupCheck_InEveryEnvironment(string engine)
    {
        var options = new ForgeOptions { Scoring = new ForgeScoringOptions { Engine = engine } };

        options.EnsureAllowedIn(new StubHostEnvironment { EnvironmentName = "Production" });
        options.EnsureAllowedIn(new StubHostEnvironment { EnvironmentName = "Development" });
    }

    [Fact]
    public async Task TheServiceItself_RefusesAnUnknownEngine_WhenAnOptionsObjectIsChangedAfterTheStartupCheck()
    {
        var clock = new FakeTimeProvider(Start);
        var forge = new ForgeOptions();
        var dr = new DrValidationService(new CellService(clock), clock, simulateDrills: true, Options.Create(forge));
        dr.SeedOperation(SucceededOperation("op-bad-engine"));
        forge.Scoring.Engine = "v3";

        var failure = await Assert.ThrowsAsync<InvalidOperationException>(() => dr.GetConfidenceAsync("op-bad-engine", Ct));

        Assert.Contains(ScoreEngines.V2, failure.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void TheConfigurationKey_BindsToTheEngineSetting()
    {
        var configured = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?> { ["Forge:Scoring:Engine"] = "v2" })
            .Build();
        var absent = new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?> { ["Forge:Scenario"] = "default" }).Build();

        Assert.Equal(ScoreEngines.V2, configured.GetSection(ForgeOptions.SectionName).Get<ForgeOptions>()!.Scoring.Engine);
        Assert.Equal(ScoreEngines.Interim, absent.GetSection(ForgeOptions.SectionName).Get<ForgeOptions>()!.Scoring.Engine);
    }

    [Fact]
    public async Task TheDemoHost_ScoresWithTheInterimFormula_ByDefault_AndWithScoreV2_WhenTheSettingSaysSo()
    {
        await using var byDefault = TestHosts.Create("Staging", demoMode: true);
        await using var v2Host = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.UseSetting("Forge:Scoring:Engine", "v2"));
        var interimService = Assert.IsType<DrValidationService>(byDefault.Services.GetRequiredService<IDrValidationService>());
        var v2Service = Assert.IsType<DrValidationService>(v2Host.Services.GetRequiredService<IDrValidationService>());

        // An operation seeded without a stored result is scored on the fly by whichever engine the host runs: op-891921a
        // is 99.6 under the interim formula (pinned above) and 85.0 under ScoreV2 (a missed RTO caps recoveryHealth).
        var seeded = SucceededOperation("op-891921a");
        interimService.SeedOperation(seeded);
        v2Service.SeedOperation(seeded);
        var onTheFlyInterim = await interimService.GetConfidenceAsync("op-891921a", Ct);
        var onTheFlyV2 = await v2Service.GetConfidenceAsync("op-891921a", Ct);

        Assert.Equal(99.6, onTheFlyInterim!.ConfidenceScore);
        Assert.Equal(85.0, onTheFlyV2!.ConfidenceScore);
        Assert.Equal(onTheFlyInterim.RtoAchievedMinutes, onTheFlyV2.RtoAchievedMinutes);
        Assert.Equal(onTheFlyInterim.ApplicationsTested, onTheFlyV2.ApplicationsTested);

        // A seeded result is shown as recorded by the host that runs the new engine too.
        var recorded = (await v2Service.GetStatusAsync("op-001", Ct))!.ConfidenceResult;
        Assert.Same(recorded, await v2Service.GetConfidenceAsync("op-001", Ct));
        Assert.Equal(92.3, recorded!.ConfidenceScore);
        Assert.IsType<SimulatedScoreInputSource>(v2Host.Services.GetRequiredService<IScoreInputSource>());
        Assert.IsType<SimulatedScoreInputSource>(byDefault.Services.GetRequiredService<IScoreInputSource>());
    }

    [Fact]
    public async Task TheDemoHostOnV2_CompletesADrillWithTheScoreOfTheEngine()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.UseSetting("Forge:Scoring:Engine", "v2"));
        var dr = factory.Services.GetRequiredService<IDrValidationService>();

        var drill = await dr.TriggerAsync("cell-con-eus-01", DrTestProfiles.Smoke, Ct);

        Assert.Equal(OperationStatus.Succeeded, drill.Status);
        Assert.Equal(ScoreV2.Compute(new SimulatedScoreInputSource().GetInput(drill)).Overall, drill.ConfidenceResult!.ConfidenceScore);
        Assert.Same(drill.ConfidenceResult, await dr.GetConfidenceAsync(drill.Id, Ct));
    }

    [Fact]
    public void AHostWithAnUnknownEngine_RefusesToStart_NamingBothEngines()
    {
        using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.UseSetting("Forge:Scoring:Engine", "v3"));

        var failure = Assert.ThrowsAny<Exception>(() => factory.CreateClient());

        Assert.Contains(ScoreEngines.Interim, failure.ToString(), StringComparison.Ordinal);
        Assert.Contains(ScoreEngines.V2, failure.ToString(), StringComparison.Ordinal);
    }

    // ---- the simulated input ---------------------------------------------------------------------------------------

    [Fact]
    public void TheSimulatedInput_FollowsTheDrawsOfTheInterimFormula_InTheSameOrder()
    {
        var source = new SimulatedScoreInputSource();

        for (var number = 0; number < 20; number++)
        {
            var id = $"op-draws-{number:D2}";
            var (rto, rpo, tested, passed) = Draws(id);

            var input = source.GetInput(SucceededOperation(id));

            Assert.Equal(rto * 60.0, input.Measurements!.DrillRto!.ValueSeconds);
            Assert.Equal(rpo * 60.0, input.Measurements.DrillRpo!.ValueSeconds);
            var applications = input.StageResults.Where(r => r.Stage == ScoreStages.Functional).ToList();
            Assert.Equal(tested, applications.Count);
            Assert.Equal(tested - passed, applications.Count(r => r.Findings!.Any(f => f.Severity == ScoreSeverities.High)));
        }
    }

    [Fact]
    public void TheSimulatedMeasurements_AreLabelledForgeTimerMediumExact_WithTheTargetsOfSixtyAndFifteenMinutes()
    {
        var input = new SimulatedScoreInputSource().GetInput(SucceededOperation("op-labels"));

        var measurements = input.Measurements!;
        Assert.Equal(["rpo", "rto"], measurements.Comparison.Select(r => r.Metric));
        Assert.Same(measurements.Comparison[1], measurements.DrillRto);
        Assert.Same(measurements.Comparison[0], measurements.DrillRpo);
        Assert.All(measurements.Comparison, row =>
        {
            Assert.Equal(ScoreConstants.DrillWorkload, row.Workload);
            Assert.Equal(ScoreSources.ForgeTimer, row.Source);
            Assert.Equal(ScoreConfidences.Medium, row.Confidence);
            Assert.Equal(ScoreBounds.Exact, row.Bound);
            Assert.NotNull(row.ValueSeconds);
        });
        Assert.Equal([900.0, 3600.0], measurements.Comparison.Select(r => r.TargetSeconds!.Value));
        var target = Assert.Single(input.Targets);
        Assert.Equal(new ScoreTarget(ScoreConstants.DrillWorkload, "60m", "15m"), target);
    }

    [Fact]
    public void EveryVerdictOfTheSimulatedInput_FollowsCl1_AMeasuredValueAboveItsTargetIsMissedAndOtherwiseMet()
    {
        var source = new SimulatedScoreInputSource();
        var verdicts = new HashSet<string>();

        for (var number = 0; number < 200; number++)
        {
            var input = source.GetInput(SucceededOperation($"op-verdict-{number:D3}"));
            foreach (var row in input.Measurements!.Comparison)
            {
                var expected = row.ValueSeconds > row.TargetSeconds ? ScoreVerdicts.Missed : ScoreVerdicts.Met;
                Assert.Equal(expected, row.Verdict);
                Assert.Null(row.Reason);
                verdicts.Add(row.Verdict);
            }
        }

        Assert.Contains(ScoreVerdicts.Missed, verdicts);
        Assert.Contains(ScoreVerdicts.Met, verdicts);
    }

    [Theory]
    [InlineData(ScoreMetrics.Rto, 60.0, 60, ScoreVerdicts.Met)]
    [InlineData(ScoreMetrics.Rto, 59.99, 60, ScoreVerdicts.Met)]
    [InlineData(ScoreMetrics.Rto, 60.01, 60, ScoreVerdicts.Missed)]
    [InlineData(ScoreMetrics.Rpo, 15.0, 15, ScoreVerdicts.Met)]
    [InlineData(ScoreMetrics.Rpo, 14.99, 15, ScoreVerdicts.Met)]
    [InlineData(ScoreMetrics.Rpo, 15.01, 15, ScoreVerdicts.Missed)]
    public void TheVerdictOfAValueOnItsTarget_IsMet_AndOnlyAValueAboveItIsMissed(string metric, double achievedMinutes, int targetMinutes, string verdict)
    {
        // The draws of the simulated input are multiples of 1 / 2147483647 of a span, so none lands exactly on a target:
        // the boundary of CL-1 is only reachable through the row builder itself.
        var row = SimulatedScoreInputSource.Measured(metric, achievedMinutes, targetMinutes);

        Assert.Equal(verdict, row.Verdict);
        Assert.Null(row.Reason);
        Assert.Equal(achievedMinutes * 60.0, row.ValueSeconds);
        Assert.Equal(targetMinutes * 60.0, row.TargetSeconds);
    }

    [Fact]
    public void TheSimulatedStageResults_AreOneHealthyModuleForEachOtherStage_AndTheApplications()
    {
        var input = new SimulatedScoreInputSource().GetInput(SucceededOperation("op-8d12dfd"));

        var others = input.StageResults.Where(r => r.Stage != ScoreStages.Functional).ToList();
        Assert.Equal([ScoreStages.Protect, ScoreStages.Deploy, ScoreStages.Restore, ScoreStages.Integrity, ScoreStages.Scan], others.Select(r => r.Stage));
        Assert.All(others, r =>
        {
            Assert.Equal(ScoreCoverageStates.Complete, r.Coverage!.State);
            Assert.Empty(r.Findings!);
            Assert.NotNull(r.ModuleId);
        });
        var applications = input.StageResults.Where(r => r.Stage == ScoreStages.Functional).ToList();
        Assert.Equal(12, applications.Count);
        Assert.All(applications, r =>
        {
            Assert.Equal(ScoreModes.Gate, r.Mode);
            Assert.False(r.Required);
            Assert.Equal(ScoreCoverageStates.Complete, r.Coverage!.State);
        });
        Assert.Equal(1, applications.Count(r => r.Findings!.Count > 0));
        Assert.Equal(input.StageResults.Count, input.StageResults.Select(r => r.ModuleId).Distinct(StringComparer.Ordinal).Count());
        Assert.Null(input.Recommended);
        Assert.Null(input.Weights);
        Assert.Null(input.Gates);
    }

    [Theory]
    [InlineData("op-e3779b1", 100.0, ScoreOverallResults.Pass)]
    [InlineData("op-891921a", 85.0, ScoreOverallResults.Fail)]
    [InlineData("op-7156075", 85.0, ScoreOverallResults.Fail)]
    [InlineData("op-c6ef362", 98.6, ScoreOverallResults.Fail)]
    [InlineData("op-8d12dfd", 85.0, ScoreOverallResults.Fail)]
    public void TheScoreOfASimulatedDrill_IsWhatTheDefinitionGivesForItsInput(string id, double overall, string verdict)
    {
        // op-e3779b1 meets both targets and passes every application: 100. A missed target caps recoveryHealth at 0.5: 100 x (0.3 + 0.2 + 0.3 x 0.5 + 0.2) = 85.
        // op-c6ef362 fails one application (a gate-mode module with a high finding): (13 + 0.25 + 1 + 1) / 16 = 0.9531, overall 98.6, and the gate finding fails the drill.
        var result = ScoreV2.Compute(new SimulatedScoreInputSource().GetInput(SucceededOperation(id)));

        Assert.Equal(overall, result.Overall);
        Assert.Equal(verdict, result.OverallResult);
    }

    [Fact]
    public void TheSimulatedInput_IsPure_TheSameOperationGivesTheSameInputWhateverTheClockAndTheRestOfTheOperation()
    {
        var source = new SimulatedScoreInputSource();
        var first = source.GetInput(SucceededOperation("op-pure"));
        var second = source.GetInput(SucceededOperation("op-pure") with { CellId = "cell-other", CompletedAt = Start, StartedAt = Start.AddYears(-1), OperationType = "dr-validation-full" });
        var other = source.GetInput(SucceededOperation("op-pure-two"));

        Assert.Equal(JsonSerializer.Serialize(first), JsonSerializer.Serialize(second));
        Assert.NotEqual(JsonSerializer.Serialize(first), JsonSerializer.Serialize(other));
        Assert.ThrowsAny<ArgumentException>(() => source.GetInput(null!));
    }

    private static DrValidationService NewService(FakeTimeProvider clock, string engine) =>
        new(new CellService(clock), clock, simulateDrills: true, Options.Create(new ForgeOptions { Scoring = new ForgeScoringOptions { Engine = engine } }));

    private static (double Rto, double Rpo, int Tested, int Passed) Draws(string id)
    {
        var random = new Random(BitConverter.ToInt32(SHA256.HashData(Encoding.UTF8.GetBytes(id))));
        var rto = 42.0 + random.NextDouble() * 20;
        var rpo = 10.0 + random.NextDouble() * 8;
        var tested = 12 + random.Next(0, 5);
        var passed = tested - random.Next(0, 2);
        return (rto, rpo, tested, passed);
    }

    private sealed class StubHostEnvironment : IHostEnvironment
    {
        public string EnvironmentName { get; set; } = string.Empty;

        public string ApplicationName { get; set; } = "Forge.ControlPlane";

        public string ContentRootPath { get; set; } = string.Empty;

        public IFileProvider ContentRootFileProvider { get; set; } = new NullFileProvider();
    }

    private static async Task AssertRecordedAsync(
        IDrValidationService dr, string id, double score, double rto, double rpo, int tested, int passed, string[] findings)
    {
        var stored = (await dr.GetStatusAsync(id, Ct))?.ConfidenceResult;
        var confidence = await dr.GetConfidenceAsync(id, Ct);

        Assert.NotNull(stored);
        Assert.Same(stored, confidence);
        Assert.Equal(id, stored.OperationId);
        Assert.Equal(score, stored.ConfidenceScore);
        Assert.Equal(rto, stored.RtoAchievedMinutes);
        Assert.Equal(rpo, stored.RpoAchievedMinutes);
        Assert.Equal(tested, stored.ApplicationsTested);
        Assert.Equal(passed, stored.ApplicationsPassed);
        Assert.Equal(findings, stored.Findings);
    }

    private static Operation SucceededOperation(string id) => new()
    {
        Id = id,
        CellId = "cell-1",
        CustomerId = "cust-1",
        OperationType = "dr-validation-smoke",
        Status = OperationStatus.Succeeded,
        StartedAt = Start.AddDays(-2),
        CompletedAt = Start.AddDays(-2).AddMinutes(15),
    };

    private static string Signature(MemberInfo member) => member switch
    {
        FieldInfo field => $"{Describe(field.FieldType)} {field.Name} = {field.GetRawConstantValue()}",
        MethodInfo method => $"{Describe(method.ReturnType)} {method.Name}({string.Join(", ", method.GetParameters().Select(p => $"{Describe(p.ParameterType)} {p.Name}"))})",
        _ => $"{member.MemberType} {member.Name}",
    };

    private static string Describe(Type type) =>
        type.IsGenericType
            ? $"{type.Name[..type.Name.IndexOf('`', StringComparison.Ordinal)]}<{string.Join(", ", type.GetGenericArguments().Select(Describe))}>"
            : type.Name;
}
