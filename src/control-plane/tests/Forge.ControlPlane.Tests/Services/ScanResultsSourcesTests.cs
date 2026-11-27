using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class ScanResultsSourcesTests
{
    private static readonly string[] DrillTextMembers = ["CellId", "CustomerId", "OverallResult", "ValidationId"];
    private static readonly string[] ModuleTextMembers = ["Id", "Mode", "Reason", "State"];

    [Theory]
    [InlineData(true, "demo", ScanResultsState.Ok)]
    [InlineData(false, "unconfigured", ScanResultsState.NotConfigured)]
    public async Task ExplicitSourcesAreEmptyAndDoNotCreateClients(bool demo, string source, ScanResultsState state)
    {
        IScanResultsReader reader = demo ? new DemoScanResultsReader() : new UnconfiguredScanResultsReader();
        Assert.Equal(source, reader.Source);
        Assert.Equal(source, reader.GetStatus().Source);
        Assert.Equal(state, reader.GetStatus().State);
        var canary = DemoScenarios.Default(DateTimeOffset.UnixEpoch).Operations[0].Id;
        var ct = TestContext.Current.CancellationToken;
        var rows = await reader.ListValidationsAsync(new ScanResultsQuery(null, 50), ct);
        Assert.Empty(rows);
        Assert.DoesNotContain(rows, row => row.ValidationId == canary);
        Assert.Null(await reader.GetValidationAsync(canary, ct));
        Assert.Equal(state, (await reader.ProbeAsync(ct)).State);
        Assert.DoesNotContain(reader.GetType().GetConstructors(), ctor =>
            ctor.GetParameters().Any(parameter => parameter.ParameterType.Namespace?.StartsWith("Azure", StringComparison.Ordinal) == true));
    }

    [Fact]
    public void RecordedModelsKeepTheParserContractAndCanonicalVocabularies()
    {
        var drill = typeof(RecordedDrill);
        var module = typeof(RecordedScanModule);
        Assert.Equal(DrillTextMembers,
            drill.GetProperties().Where(p => p.PropertyType == typeof(string))
                .Select(p => p.Name).Order(StringComparer.Ordinal));
        Assert.Equal(ModuleTextMembers,
            module.GetProperties().Where(p => p.PropertyType == typeof(string))
                .Select(p => p.Name).Order(StringComparer.Ordinal));
        Assert.Null(drill.GetProperty("Modules"));
        Assert.Equal(typeof(ImmutableArray<RecordedScanModule>?), drill.GetProperty(nameof(RecordedDrill.ScanModules))!.PropertyType);
        Assert.Equal(typeof(string), drill.GetProperty(nameof(RecordedDrill.OverallResult))?.PropertyType);
        Assert.Equal(typeof(string), module.GetProperty(nameof(RecordedScanModule.Mode))?.PropertyType);
        Assert.Equal(typeof(string), module.GetProperty(nameof(RecordedScanModule.State))?.PropertyType);
    }

    [Fact]
    public void RecordedModelsAreInitOnlyAndUseImmutableCollections()
    {
        foreach (var type in new[]
        {
            typeof(ScanResultsQuery),
            typeof(ScanResultsStatus),
            typeof(RecordedDrill),
            typeof(RecordedScanModule),
        })
        {
            Assert.All(type.GetProperties(), property =>
            {
                Assert.NotNull(property.SetMethod);
                var setter = property.SetMethod!;
                Assert.Contains(typeof(IsExternalInit), setter.ReturnParameter.GetRequiredCustomModifiers());
            });
        }

        var scanModules = typeof(RecordedDrill).GetProperty(nameof(RecordedDrill.ScanModules))!;
        Assert.Equal(typeof(ImmutableArray<RecordedScanModule>?), scanModules.PropertyType);
    }

    [Theory]
    [InlineData(ScanResultsReason.AccessDenied, "access-denied")]
    [InlineData(ScanResultsReason.NotFound, "not-found")]
    [InlineData(ScanResultsReason.QueryRejected, "query-rejected")]
    [InlineData(ScanResultsReason.Throttled, "throttled")]
    [InlineData(ScanResultsReason.Timeout, "timeout")]
    [InlineData(ScanResultsReason.PartialResult, "partial-result")]
    [InlineData(ScanResultsReason.ServiceError, "service-error")]
    public void StatusUsesContractReasonCodes(ScanResultsReason reason, string code)
    {
        var status = new ScanResultsStatus(ScanResultsSources.Workspace, ScanResultsState.Unavailable, Reason: reason);
        using var json = JsonDocument.Parse(JsonSerializer.Serialize(status));
        Assert.Equal("Unavailable", json.RootElement.GetProperty("State").GetString());
        Assert.Equal(code, json.RootElement.GetProperty("Reason").GetString());
    }
}
