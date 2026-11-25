using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The control plane ships a copy of the scan engine descriptors because its image is built from
/// <c>src/control-plane</c> and cannot see <c>src/manifests</c>. <c>scripts/Sync-ScanCatalog.ps1</c> is the only writer of the
/// copy, so this fails, naming the file, when a descriptor was edited without running it, when someone edited the copy by hand,
/// when the build or <c>dotnet publish</c> stops delivering the copy, and when a descriptor uses a value the control plane's
/// vocabularies do not know.
/// </summary>
public sealed class ScanCatalogParityTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static string CopyDirectory => ScanCatalogService.DefaultDirectory;

    private static string[] FileNames(string directory) =>
        [.. Directory.EnumerateFiles(directory, "*.json").Select(file => Path.GetFileName(file)).Order(StringComparer.Ordinal)];

    [Fact]
    public void TheSourceDescriptors_AreLinkedIntoTheTestProject()
    {
        Assert.True(Directory.Exists(ScanSourceCatalog.Directory), $"The source descriptors were not linked next to the tests ({ScanSourceCatalog.Directory}); see the ScanCatalog item in the test project.");
        Assert.NotEmpty(ScanSourceCatalog.Ids);
    }

    [Fact]
    public void TheCopyShippedWithTheApp_IsByteForByteTheSource()
    {
        Assert.True(Directory.Exists(CopyDirectory), $"The build did not deliver the descriptor copy ({CopyDirectory}); run scripts/Sync-ScanCatalog.ps1 and check the Catalog item of the app project.");

        var different = new List<string>();
        foreach (var name in FileNames(ScanSourceCatalog.Directory))
        {
            var copy = Path.Combine(CopyDirectory, name);
            if (!File.Exists(copy) || !File.ReadAllBytes(Path.Combine(ScanSourceCatalog.Directory, name)).AsSpan().SequenceEqual(File.ReadAllBytes(copy)))
            {
                different.Add(name);
            }
        }

        Assert.True(different.Count == 0, "The copy differs from src/manifests/catalog/scan-engines for: " + string.Join(", ", different) + ". Run scripts/Sync-ScanCatalog.ps1 and commit the copy; never edit it by hand.");
    }

    [Fact]
    public void TheCopyAndTheSource_HoldTheSameDescriptors()
    {
        Assert.Equal(FileNames(ScanSourceCatalog.Directory), FileNames(CopyDirectory));
    }

    [Fact]
    public void TheCopyFolder_HoldsNothingButDescriptors()
    {
        var others = Directory.EnumerateFiles(CopyDirectory).Where(file => !file.EndsWith(".json", StringComparison.Ordinal)).Select(file => Path.GetFileName(file));

        Assert.Empty(others);
    }

    [Fact]
    public void TheConstants_CoverEveryValueTheDescriptorsUse()
    {
        foreach (var id in ScanSourceCatalog.Ids)
        {
            var json = ScanSourceCatalog.Read(id);
            Assert.True(ScanPriorities.Contains(json.GetProperty("priority").GetString()), $"{id}: priority is not in ScanPriorities");
            Assert.True(ScanModuleStatuses.Contains(json.GetProperty("status").GetString()), $"{id}: status is not in ScanModuleStatuses");
            Assert.True(ScanModuleClasses.Contains(json.GetProperty("class").GetString()), $"{id}: class is not in ScanModuleClasses");

            var byCellType = json.GetProperty("defaults").GetProperty("byCellType");
            Assert.Equal(ScanCellTypes.All.Order(StringComparer.Ordinal), byCellType.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal));
            foreach (var cellDefault in byCellType.EnumerateObject())
            {
                Assert.True(ScanModes.Contains(cellDefault.Value.GetProperty("mode").GetString()), $"{id}: a default mode is not in ScanModes");
            }
        }
    }

    [Fact]
    public void Publish_ContainsEveryDescriptor()
    {
        var project = FindAppProject();
        var configuration = ConfigurationOfThisRun();
        if (project is null || configuration is null)
        {
            Assert.Skip("The app project or the build configuration of this run could not be found from the test output folder, so dotnet publish was not run.");
        }

        var publishDirectory = Directory.CreateTempSubdirectory("scan-publish-").FullName;
        try
        {
            var dotnet = Environment.GetEnvironmentVariable("DOTNET_HOST_PATH") is { Length: > 0 } host ? host : "dotnet";
            var (exitCode, output) = Run(dotnet, ["publish", project, "--no-build", "--configuration", configuration, "--output", publishDirectory, "--nologo"], TimeSpan.FromMinutes(5));

            Assert.True(exitCode == 0, "dotnet publish failed with exit code " + exitCode + ":" + Environment.NewLine + Tail(output));
            var published = Path.Combine(publishDirectory, "Catalog", "scan-engines");
            Assert.True(Directory.Exists(published), "dotnet publish did not write Catalog/scan-engines.");
            Assert.Equal(FileNames(ScanSourceCatalog.Directory), FileNames(published));
            foreach (var name in FileNames(ScanSourceCatalog.Directory))
            {
                Assert.True(
                    File.ReadAllBytes(Path.Combine(ScanSourceCatalog.Directory, name)).AsSpan().SequenceEqual(File.ReadAllBytes(Path.Combine(published, name))),
                    $"The published {name} is not the source descriptor.");
            }
        }
        finally
        {
            Directory.Delete(publishDirectory, recursive: true);
        }
    }

    // The app project sits beside the test project's folder: src/control-plane/src/Forge.ControlPlane.
    private static string? FindAppProject()
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var candidate = Path.Combine(directory.FullName, "src", "Forge.ControlPlane", "Forge.ControlPlane.csproj");
            if (File.Exists(candidate))
            {
                return candidate;
            }
        }

        return null;
    }

    // The output folder of the test project is bin/<configuration>/<framework>/.
    private static string? ConfigurationOfThisRun()
    {
        var framework = new DirectoryInfo(AppContext.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
        var configuration = framework.Parent;
        return string.Equals(configuration?.Parent?.Name, "bin", StringComparison.Ordinal) ? configuration!.Name : null;
    }

    private static (int ExitCode, string Output) Run(string fileName, string[] arguments, TimeSpan timeout)
    {
        var start = new ProcessStartInfo(fileName) { RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true };
        foreach (var argument in arguments)
        {
            start.ArgumentList.Add(argument);
        }

        using var process = Process.Start(start) ?? throw new InvalidOperationException("The process did not start.");
        var output = new StringBuilder();
        void Collect(object sender, DataReceivedEventArgs received)
        {
            if (received.Data is not null)
            {
                lock (output)
                {
                    output.AppendLine(received.Data);
                }
            }
        }

        process.OutputDataReceived += Collect;
        process.ErrorDataReceived += Collect;
        process.BeginOutputReadLine();
        process.BeginErrorReadLine();
        if (!process.WaitForExit(timeout))
        {
            process.Kill(entireProcessTree: true);
            Assert.Fail($"{fileName} did not finish within {timeout.TotalMinutes} minutes.");
        }

        process.WaitForExit();
        lock (output)
        {
            return (process.ExitCode, output.ToString());
        }
    }

    private static string Tail(string text) => text.Length <= 4000 ? text : "..." + text[^4000..];
}
