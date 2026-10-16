using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

public class QuarantinePageTests : PageTestBase
{
    private static readonly QuarantinedThought[] TestQuarantined =
    [
        new()
        {
            Id = "qt-test-001",
            OriginalNamespace = "forge/dart",
            Content = "Customer acme-corp had a manifest drift at 02:14 UTC",
            Topics = ["symptom:drift"],
            ViolatedRule = "Customer name detected",
            Source = "agent/dart-cert",
            CreatedBy = "forge/dart/incident-agent",
            ProposedRedaction = "Customer with retention-heavy profile had a manifest drift during off-hours",
            QuarantinedAt = DateTimeOffset.UtcNow.AddDays(-1),
            OriginalCreatedAt = DateTimeOffset.UtcNow.AddDays(-2),
        },
        new()
        {
            Id = "qt-test-002",
            OriginalNamespace = "forge/plugins",
            Content = "Plugin on CELL cell-042 failed with connection string Data Source=10.0.5.42",
            Topics = ["partner:litware"],
            ViolatedRule = "Connection string / IP address detected",
            Source = "agent/plugin-janitor",
            CreatedBy = "forge/plugins/janitor",
            QuarantinedAt = DateTimeOffset.UtcNow.AddHours(-6),
            OriginalCreatedAt = DateTimeOffset.UtcNow.AddDays(-1),
        },
    ];

    [Fact]
    public void Renders_PageTitle()
    {
        SetupWithData();
        var cut = Render<Quarantine>();
        Assert.Contains("Memory Quarantine", cut.Markup);
    }

    [Fact]
    public void Renders_BacklogBadge()
    {
        SetupWithData();
        var cut = Render<Quarantine>();
        Assert.Contains("2 pending", cut.Markup);
    }

    [Fact]
    public void Renders_QuarantinedItems()
    {
        SetupWithData();
        var cut = Render<Quarantine>();
        Assert.Contains("qt-test-001", cut.Markup);
        Assert.Contains("Customer name detected", cut.Markup);
        Assert.Contains("forge/dart", cut.Markup);
    }

    [Fact]
    public void ShowsAllClearMessage_WhenEmpty()
    {
        // Uses PageTestBase defaults (empty quarantine)
        var cut = Render<Quarantine>();
        Assert.Contains("Quarantine is empty", cut.Markup);
    }

    [Fact]
    public void ShowsErrorMessage_OnServiceFailure()
    {
        MemoryExplorerServiceMock
            .Setup(s => s.ListQuarantineAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Service unavailable"));

        var cut = Render<Quarantine>();

        // A friendly message; the exception's own text goes to the log, not the page.
        Assert.Contains("Couldn't load the memory quarantine.", cut.Markup);
        Assert.DoesNotContain("Service unavailable", cut.Markup);
    }

    private void SetupWithData()
    {
        MemoryExplorerServiceMock
            .Setup(s => s.ListQuarantineAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestQuarantined);

        MemoryExplorerServiceMock
            .Setup(s => s.GetQuarantineBacklogAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync((2, TimeSpan.FromDays(1)));
    }
}
