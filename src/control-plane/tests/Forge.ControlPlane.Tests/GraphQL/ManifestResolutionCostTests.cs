using System.Net;
using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Services;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// How much of the stored manifests one GraphQL request may ask for. <c>scanProfile</c> and
/// <c>manifestValidation</c> read the YAML of a stored manifest again for every alias of them in a request, so each carries an explicit weight of
/// 100 against the limit of 1,000 that HotChocolate's cost analysis puts on a request: ten of them in all, whichever fields they are, are answered
/// and the eleventh is refused with the cost error (HC0047) before anything runs. The memo means that the ten read a text once. The requests go through
/// the in-process host, the whole pipeline of the app, and no test asserts a time.
/// </summary>
public sealed class ManifestResolutionCostTests(ScanQueriesTests.GraphQlHost host) : IClassFixture<ScanQueriesTests.GraphQlHost>
{
    // The limit of a request is 1,000 (the default of the cost analysis, which the app does not change) and each of these fields weighs 100.
    private const int MostAliases = 10;
    private const int WeightOfOneAlias = 100;
    private const int MostCost = 1_000;
    private const string CostErrorCode = "HC0047";

    private const string Small = "recovery:\n  mode: basic\nspec:\n  modules:\n    defender-ti:\n      enabled: false\n";

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private async Task<Manifest> CreateManifestAsync(string yaml) =>
        await host.Services.GetRequiredService<IManifestService>().CreateAsync("cust-contoso", $"Cost {Guid.NewGuid():N}", yaml, Ct);

    private static string ScanProfiles(string manifestId, int count, string selection = "{ source }") =>
        string.Concat(Enumerable.Range(0, count).Select(index => FormattableString.Invariant($"p{index}: scanProfile(cellType: \"forensic\", manifestId: \"{manifestId}\") {selection} ")));

    private static string Validations(string manifestId, int count) =>
        string.Concat(Enumerable.Range(0, count).Select(index => FormattableString.Invariant($"v{index}: manifestValidation(manifestId: \"{manifestId}\") ")));

    private async Task<(HttpStatusCode Status, JsonElement Body)> PostAsync(string fields)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query = "{ " + fields + "}" }), Encoding.UTF8, "application/json");
        using var response = await host.Client.PostAsync("/graphql", content, Ct);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        return (response.StatusCode, document.RootElement.Clone());
    }

    private static void AssertAnswered((HttpStatusCode Status, JsonElement Body) answer, int fields)
    {
        Assert.False(answer.Body.TryGetProperty("errors", out var errors), errors.ToString());
        Assert.Equal(HttpStatusCode.OK, answer.Status);
        Assert.Equal(fields, answer.Body.GetProperty("data").EnumerateObject().Count());
    }

    private static void AssertRefusedForCost((HttpStatusCode Status, JsonElement Body) answer, int fieldCost)
    {
        Assert.False(answer.Body.TryGetProperty("data", out _), "a request that is refused for its cost runs nothing, so it has no data");
        var error = Assert.Single(answer.Body.GetProperty("errors").EnumerateArray());
        var extensions = error.GetProperty("extensions");
        Assert.Equal(CostErrorCode, extensions.GetProperty("code").GetString());
        Assert.Equal((fieldCost, MostCost), (extensions.GetProperty("fieldCost").GetInt32(), extensions.GetProperty("maxFieldCost").GetInt32()));
        Assert.Equal(HttpStatusCode.BadRequest, answer.Status);
    }

    [Fact]
    public async Task ScanProfile_AsManyAliasesAsTheCostAllows_AreAnswered_AndOneMoreIsRefusedWithTheCostError()
    {
        var text = $"# {Guid.NewGuid():N}\n" + Small;
        using var counter = new ExtractionCounter(text);
        var manifest = await CreateManifestAsync(text);

        var allowed = await PostAsync(ScanProfiles(manifest.Id, MostAliases));
        var oneMore = await PostAsync(ScanProfiles(manifest.Id, MostAliases + 1));

        AssertAnswered(allowed, MostAliases);
        AssertRefusedForCost(oneMore, (MostAliases + 1) * WeightOfOneAlias);
        Assert.Equal(1, counter.Count); // the ten aliases that were answered read the text once, with the check of the new manifest
    }

    [Fact]
    public async Task ManifestValidation_AsManyAliasesAsTheCostAllows_AreAnswered_AndOneMoreIsRefusedWithTheCostError()
    {
        var manifest = await CreateManifestAsync(Small);

        var allowed = await PostAsync(Validations(manifest.Id, MostAliases));
        var oneMore = await PostAsync(Validations(manifest.Id, MostAliases + 1));

        AssertAnswered(allowed, MostAliases);
        AssertRefusedForCost(oneMore, (MostAliases + 1) * WeightOfOneAlias);
    }

    [Theory]
    [InlineData(6, 4, true)]
    [InlineData(5, 5, true)]
    [InlineData(1, 9, true)]
    [InlineData(6, 5, false)]
    [InlineData(10, 1, false)]
    [InlineData(1, 10, false)]
    public async Task TheTwoFieldsTogether_AreAnsweredWhileTheirWeightsAddUpToTheLimit_AndRefusedBeyondIt(int scanProfiles, int validations, bool answered)
    {
        var manifest = await CreateManifestAsync(Small);

        var answer = await PostAsync(ScanProfiles(manifest.Id, scanProfiles) + Validations(manifest.Id, validations));

        if (answered)
        {
            AssertAnswered(answer, scanProfiles + validations);
        }
        else
        {
            AssertRefusedForCost(answer, (scanProfiles + validations) * WeightOfOneAlias);
        }
    }

    [Fact]
    public async Task TheDefaultProfileOfACellType_CarriesTheSameWeight_BecauseTheWeightIsThatOfTheField()
    {
        var oneMore = await PostAsync(string.Concat(Enumerable.Range(0, MostAliases + 1).Select(index => FormattableString.Invariant($"d{index}: scanProfile(cellType: \"forensic\") {{ source }} "))));

        AssertRefusedForCost(oneMore, (MostAliases + 1) * WeightOfOneAlias);
    }

    [Fact]
    public async Task TheOtherScanFields_KeepTheirOwnCost_SoTwentyAliasesOfOneAreStillAnswered()
    {
        var module = ScanCatalogService.FromDefaultDirectory().Modules[0];

        var answer = await PostAsync(string.Concat(Enumerable.Range(0, 20).Select(index => FormattableString.Invariant($"m{index}: scanModule(id: \"{module.Id}\") {{ id }} "))));

        AssertAnswered(answer, 20);
    }

    [Fact]
    public async Task ScanProfile_TheMostAliasesOverAManifestNobodyHasReadYet_ReadItsTextOnce_WhateverThreadsTheServerUses()
    {
        // Stored as a seed is, with no check on the way in, and asked for ten times in one request, which the server may answer on several threads at once:
        // the threads that ask while the text is being read wait for that reading and share it.
        var text = $"# {Guid.NewGuid():N}\n" + Small + "    purview:\n      enabled: true\n";
        var id = "mfst-unread-" + Guid.NewGuid().ToString("N")[..8];
        using var counter = new ExtractionCounter(text);
        ((ManifestService)host.Services.GetRequiredService<IManifestService>()).SeedManifest(new Manifest { Id = id, CustomerId = "cust-contoso", Name = "unread", Version = "1.0.0", TemplateType = "custom", YamlContent = text, IsValid = true });
        Assert.Equal(0, counter.Count);

        var answer = await PostAsync(ScanProfiles(id, MostAliases));

        AssertAnswered(answer, MostAliases);
        Assert.Equal(1, counter.Count);
    }

    [Fact]
    public async Task ScanProfile_ManyAliasesOverOneStoredManifest_ReadItsTextOnce_AndAllTheAnswersAreTheSame()
    {
        // Nine, not ten: each list that the request asks for adds to the cost of the alias, so ten of these would pass the limit, and the number of copies of
        // the long list of pass-through keys that one request can ask for is bounded too.
        const int aliases = 9;
        var ids = ScanCatalogService.FromDefaultDirectory().Modules.Take(4).Select(module => module.Id);
        var text = FormattableString.Invariant($"# {Guid.NewGuid():N}\nrecovery:\n  mode: basic\nspec:\n  modules: {{")
            + string.Join(", ", ids.SelectMany(id => Enumerable.Range(0, 676).Select(number => id + (char)('a' + (number / 26)) + (char)('a' + (number % 26)) + ": 1")))
            + "}\n";
        using var counter = new ExtractionCounter(text);
        var manifest = await CreateManifestAsync(text); // checking a new manifest is the one reading

        var answer = await PostAsync(ScanProfiles(manifest.Id, aliases, "{ source passThroughKeys warnings }"));

        AssertAnswered(answer, aliases);
        Assert.Equal(1, counter.Count);
        var answers = answer.Body.GetProperty("data").EnumerateObject().Select(field => field.Value.GetRawText()).Distinct().ToList();
        var only = JsonDocument.Parse(Assert.Single(answers)).RootElement;
        Assert.Equal(4 * 676, only.GetProperty("passThroughKeys").GetArrayLength());
        Assert.Equal(20 + 1, only.GetProperty("warnings").GetArrayLength()); // twenty hints and the sentence that says how many were left out
    }

    [Fact]
    public async Task ManifestValidation_TheMostAliasesOverOneStoredManifest_ReadItsTextOnce()
    {
        var text = $"# {Guid.NewGuid():N}\n" + Small;
        using var counter = new ExtractionCounter(text);
        var manifest = await CreateManifestAsync(text);

        var answer = await PostAsync(Validations(manifest.Id, MostAliases));

        AssertAnswered(answer, MostAliases);
        Assert.Equal(1, counter.Count);
        Assert.All(answer.Body.GetProperty("data").EnumerateObject(), field => Assert.True(field.Value.GetProperty("isValid").GetBoolean()));
    }
}
