using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The control plane ships copies of the stage-module descriptors and of the scenario templates because its
/// image is built from <c>src/control-plane</c> and cannot see <c>src/manifests</c>. <c>scripts/Sync-StageCatalog.ps1</c> is the only writer of
/// the copies, so this fails, naming the file, when a descriptor or a scenario was edited without running it, when someone edited a copy by
/// hand, when the build stops delivering a copy, and when a descriptor uses a value the control plane's vocabularies do not know.
/// </summary>
public sealed class StageCatalogParityTests
{
    private static string CopyOfDescriptors { get; } = Path.Combine(AppContext.BaseDirectory, "Catalog", "stage-modules");

    private static string CopyOfScenarios { get; } = Path.Combine(AppContext.BaseDirectory, "Catalog", "scenarios");

    // The JSON files of a folder and its subfolders, as paths relative to it with forward slashes, in ordinal order.
    private static string[] JsonFiles(string root) =>
    [
        .. Directory.EnumerateFiles(root, "*.json", SearchOption.AllDirectories)
            .Select(file => Path.GetRelativePath(root, file).Replace('\\', '/'))
            .Order(StringComparer.Ordinal),
    ];

    private static string[] DifferingFiles(string sourceRoot, string copyRoot) =>
    [
        .. JsonFiles(sourceRoot).Where(name =>
        {
            var copy = Path.Combine(copyRoot, name);
            return !File.Exists(copy) || !File.ReadAllBytes(Path.Combine(sourceRoot, name)).AsSpan().SequenceEqual(File.ReadAllBytes(copy));
        }),
    ];

    [Fact]
    public void TheSourceDescriptorsAndScenarios_AreLinkedIntoTheTestProject()
    {
        Assert.True(Directory.Exists(StageSourceCatalog.StageModules), $"The source descriptors were not linked next to the tests ({StageSourceCatalog.StageModules}); see the StageCatalog items in the test project.");
        Assert.True(Directory.Exists(StageSourceCatalog.Scenarios), $"The source scenarios were not linked next to the tests ({StageSourceCatalog.Scenarios}); see the StageCatalog items in the test project.");
        Assert.NotEmpty(JsonFiles(StageSourceCatalog.StageModules));
        Assert.True(JsonFiles(StageSourceCatalog.Scenarios).Length >= 5, "the five seed scenarios");
        Assert.True(Directory.Exists(StageFixtures.Root), $"The stage fixtures were not linked next to the tests ({StageFixtures.Root}).");
    }

    [Fact]
    public void TheStageModuleCopyShippedWithTheApp_IsByteForByteTheSource()
    {
        Assert.True(Directory.Exists(CopyOfDescriptors), $"The build did not deliver the descriptor copy ({CopyOfDescriptors}); run scripts/Sync-StageCatalog.ps1 and check the Catalog items of the app project.");

        var different = DifferingFiles(StageSourceCatalog.StageModules, CopyOfDescriptors);

        Assert.True(different.Length == 0, "The copy differs from src/manifests/catalog/stage-modules for: " + string.Join(", ", different) + ". Run scripts/Sync-StageCatalog.ps1 and commit the copy; never edit it by hand.");
    }

    [Fact]
    public void TheScenarioCopyShippedWithTheApp_IsByteForByteTheSource()
    {
        Assert.True(Directory.Exists(CopyOfScenarios), $"The build did not deliver the scenario copy ({CopyOfScenarios}); run scripts/Sync-StageCatalog.ps1 and check the Catalog items of the app project.");

        var different = DifferingFiles(StageSourceCatalog.Scenarios, CopyOfScenarios);

        Assert.True(different.Length == 0, "The copy differs from src/manifests/catalog/scenarios for: " + string.Join(", ", different) + ". Run scripts/Sync-StageCatalog.ps1 and commit the copy; never edit it by hand.");
    }

    [Fact]
    public void TheCopiesAndTheSources_HoldTheSameFiles()
    {
        var descriptors = JsonFiles(CopyOfDescriptors).Except(JsonFiles(StageSourceCatalog.StageModules)).Concat(JsonFiles(StageSourceCatalog.StageModules).Except(JsonFiles(CopyOfDescriptors))).ToArray();
        var scenarios = JsonFiles(CopyOfScenarios).Except(JsonFiles(StageSourceCatalog.Scenarios)).Concat(JsonFiles(StageSourceCatalog.Scenarios).Except(JsonFiles(CopyOfScenarios))).ToArray();

        Assert.True(descriptors.Length == 0, "A descriptor is extra in the copy or missing from it: " + string.Join(", ", descriptors) + ". Run scripts/Sync-StageCatalog.ps1.");
        Assert.True(scenarios.Length == 0, "A scenario is extra in the copy or missing from it: " + string.Join(", ", scenarios) + ". Run scripts/Sync-StageCatalog.ps1.");
    }

    [Fact]
    public void TheCopyFolders_HoldNothingButJson()
    {
        var others = Directory.EnumerateFiles(CopyOfDescriptors, "*", SearchOption.AllDirectories).Concat(Directory.EnumerateFiles(CopyOfScenarios, "*", SearchOption.AllDirectories))
            .Where(file => !file.EndsWith(".json", StringComparison.Ordinal)).Select(file => Path.GetFileName(file));

        Assert.Empty(others);
    }

    [Fact]
    public void TheConstants_CoverEveryValueTheDescriptorsUse()
    {
        var checkedFiles = 0;
        foreach (var file in Directory.EnumerateDirectories(StageSourceCatalog.StageModules).SelectMany(folder => Directory.EnumerateFiles(folder, "*.json")))
        {
            using var document = JsonDocument.Parse(File.ReadAllBytes(file));
            var json = document.RootElement;
            var id = Path.GetFileNameWithoutExtension(file);
            Assert.True(ScanPriorities.Contains(json.GetProperty("tier").GetString()), $"{id}: tier is not in ScanPriorities");
            Assert.True(ScanModuleStatuses.Contains(json.GetProperty("status").GetString()), $"{id}: status is not in ScanModuleStatuses");
            Assert.True(StageMaturities.Contains(json.GetProperty("maturity").GetString()), $"{id}: maturity is not in StageMaturities");
            Assert.True(StageNames.Contains(json.GetProperty("stage").GetString()), $"{id}: stage is not one of the stages of ScoreStages");
            Assert.Equal(Path.GetFileName(Path.GetDirectoryName(file)), json.GetProperty("stage").GetString());

            var byCellType = json.GetProperty("defaults").GetProperty("byCellType");
            Assert.Equal(ScanCellTypes.All.Order(StringComparer.Ordinal), byCellType.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal));
            foreach (var cellDefault in byCellType.EnumerateObject())
            {
                Assert.True(ScanModes.Contains(cellDefault.Value.GetProperty("mode").GetString()), $"{id}: a default mode is not in ScanModes");
            }

            checkedFiles++;
        }

        Assert.True(checkedFiles > 0, "no descriptor was checked");
    }

    [Fact]
    public void EveryScenarioOfTheCopy_NamesOnlyStagesAndCellTypesOfTheConstants()
    {
        foreach (var file in Directory.EnumerateFiles(CopyOfScenarios, "*.json"))
        {
            using var document = JsonDocument.Parse(File.ReadAllBytes(file));
            var json = document.RootElement;
            var id = Path.GetFileNameWithoutExtension(file);
            Assert.Equal(id, json.GetProperty("id").GetString());
            Assert.All(json.GetProperty("appliesTo").EnumerateArray(), cellType => Assert.True(ScanCellTypes.Contains(cellType.GetString()), $"{id}: appliesTo names an unknown CELL type"));
            Assert.All(json.GetProperty("stages").EnumerateObject(), stage => Assert.True(StageNames.Contains(stage.Name), $"{id}: stages names an unknown stage"));
        }
    }
}
