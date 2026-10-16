using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

public class MemoryPageTests : PageTestBase
{
    private static readonly MemoryNamespaceSummary[] TestNamespaces =
    [
        new() { Namespace = "forge/dart", CaptureCount = 10, LastWriteAt = DateTimeOffset.UtcNow.AddHours(-2) },
        new() { Namespace = "forge/plugins", CaptureCount = 25, LastWriteAt = DateTimeOffset.UtcNow.AddMinutes(-30) },
    ];

    private static readonly MemoryThought[] TestThoughts =
    [
        new()
        {
            Id = "th-test-001",
            Namespace = "forge/plugins",
            Content = "Litware adapter times out after SAS rotation",
            Topics = ["partner:litware", "symptom:auth-timeout"],
            Source = "agent/plugin-health",
            CreatedAt = DateTimeOffset.UtcNow.AddDays(-1),
        },
        new()
        {
            Id = "th-test-002",
            Namespace = "forge/dart",
            Content = "Manifest drift in paired secondary CELL",
            Topics = ["symptom:drift", "cell-type:recovery-twin-persistent"],
            Source = "agent/dart-cert",
            CreatedAt = DateTimeOffset.UtcNow.AddDays(-3),
        },
    ];

    [Fact]
    public void Renders_PageTitle()
    {
        SetupDefaults();
        var cut = Render<Memory>();
        Assert.Contains("Memory Explorer", cut.Markup);
    }

    [Fact]
    public void Renders_PresetChips()
    {
        SetupDefaults();
        var cut = Render<Memory>();
        Assert.Contains("Recent DART incidents", cut.Markup);
        Assert.Contains("Plugin timeouts (7d)", cut.Markup);
        Assert.Contains("Drill confidence drops", cut.Markup);
        Assert.Contains("Sweeper findings", cut.Markup);
        Assert.Contains("Architecture ADRs", cut.Markup);
    }

    [Fact]
    public void Renders_NamespaceChips()
    {
        SetupWithData();
        var cut = Render<Memory>();
        Assert.Contains("dart", cut.Markup);
        Assert.Contains("plugins", cut.Markup);
    }

    [Fact]
    public void Renders_ThoughtRows_WithTopicChips()
    {
        SetupWithData();
        var cut = Render<Memory>();
        Assert.Contains("Litware adapter times out", cut.Markup);
        Assert.Contains("partner:litware", cut.Markup);
        Assert.Contains("Manifest drift in paired secondary", cut.Markup);
    }

    [Fact]
    public void ShowsEmptyMessage_WhenNoResults()
    {
        SetupDefaults();
        var cut = Render<Memory>();
        Assert.Contains("No thoughts found", cut.Markup);
    }

    [Fact]
    public void ShowsErrorMessage_OnServiceFailure()
    {
        MemoryExplorerServiceMock
            .Setup(s => s.ListNamespacesAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Connection refused"));

        var cut = Render<Memory>();

        // A friendly message; the exception's own text goes to the log, not the page.
        Assert.Contains("Couldn't load operator memory.", cut.Markup);
        Assert.DoesNotContain("Connection refused", cut.Markup);
    }

    private static void SetupDefaults()
    {
        // Uses the empty defaults from PageTestBase
    }

    private void SetupWithData()
    {
        MemoryExplorerServiceMock
            .Setup(s => s.ListNamespacesAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestNamespaces);

        MemoryExplorerServiceMock
            .Setup(s => s.SearchAsync(It.IsAny<string?>(), It.IsAny<IReadOnlyList<string>?>(), It.IsAny<string?>(), It.IsAny<int>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestThoughts);
    }
}
