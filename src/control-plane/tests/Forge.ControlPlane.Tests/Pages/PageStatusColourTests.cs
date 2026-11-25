using System.Text.RegularExpressions;
using Bunit;
using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Microsoft.AspNetCore.Components;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The colour each page puts on a status badge: that a page asks
/// <see cref="StatusColors"/> for the rule of the status it shows, and that two pages showing the same status show the
/// same colour. <c>StatusColorsTests</c> pins the rules themselves; this pins their use, which before the rules moved
/// was a switch on each page. A badge is found by the text it shows.
/// </summary>
public sealed class PageStatusColourTests : PageTestBase
{
    private static readonly string[] CleanRoomStatuses =
    [
        CleanRoomStatus.Activating, CleanRoomStatus.Active, CleanRoomStatus.Attesting, CleanRoomStatus.Attested,
        CleanRoomStatus.AttestationFailed, CleanRoomStatus.Completed, CleanRoomStatus.Failed,
    ];

    public static IEnumerable<object[]> CellStatuses => Enum.GetValues<CellStatus>().Select(status => new object[] { status });

    // Before this batch the Clean Room page and the DR Reports page each had a switch, and they disagreed: DR Reports
    // showed completed as blue and active as amber, and had no colour for a failed or an activating session. DR Reports
    // lists only the sessions that are attested or completed or hold an attestation token, so each test session has a token.
    [Fact]
    public void TheCleanRoomAndDrReportsPages_ColourEveryCleanRoomStatusAlike()
    {
        var sessions = CleanRoomStatuses
            .Select((status, i) => new CleanRoomSession { Id = $"rcv-{i}", CellId = $"cell-{i}", CustomerId = "cust-1", Status = status, ActivationReason = "test", AttestationToken = $"attest-{i}" })
            .ToArray();
        RecoveryServiceMock.Setup(r => r.ListAllAsync(It.IsAny<CancellationToken>())).ReturnsAsync(sessions);

        Render<FluentTooltipProvider>();
        var cleanRoom = Render<CleanRoom>();
        var drReports = Render<DrReports>();
        cleanRoom.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);
        drReports.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        var expected = CleanRoomStatuses.ToDictionary(status => status, StatusColors.ForCleanRoomSession);
        Assert.Equal(expected, ColoursOf(cleanRoom, CleanRoomStatuses));
        var drColours = ColoursOf(drReports, CleanRoomStatuses);
        Assert.Equal(expected, drColours);
        Assert.Equal("var(--status-neutral)", drColours[CleanRoomStatus.Completed]);
        Assert.Equal("var(--status-info)", drColours[CleanRoomStatus.Active]);
        Assert.Equal("var(--status-error)", drColours[CleanRoomStatus.Failed]);
    }

    [Fact]
    public void ThePluginHealthPage_ColoursEachPluginStatus_AndDoesNotInventMetrics()
    {
        var plugins = PluginStatus.All
            .Select((status, i) => new PluginInstance { Id = $"plg-{i}", CellId = "cell-1", PartnerName = PartnerKeys.Litware, Stage = PluginStage.Ingest, Status = status })
            .ToArray();
        PluginServiceMock.Setup(p => p.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync(plugins);

        Render<FluentTooltipProvider>();
        var cut = Render<PluginHealth>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Assert.Equal(PluginStatus.All.ToDictionary(status => status, StatusColors.ForPlugin), ColoursOf(cut, PluginStatus.All));
        var rows = cut.FindAll("tbody tr.fluent-data-grid-row");
        Assert.Equal(plugins.Length, rows.Count);
        Assert.All(rows, row => Assert.Contains("Not connected", row.TextContent));
    }

    // The Cells page colours DR confidence on 80 and 50, where the Operations and DR Reports pages use 90 and 70. That is
    // how it was, and now it is a named choice; whether the two scales should agree is a separate decision.
    [Theory]
    [InlineData(85.0, "var(--status-success)")]
    [InlineData(80.0, "var(--status-success)")]
    [InlineData(79.0, "var(--status-warning)")]
    [InlineData(50.0, "var(--status-warning)")]
    [InlineData(49.0, "var(--status-error)")]
    public void TheCellsPage_ColoursDrConfidenceOnItsOwnScale(double score, string expected)
    {
        CellServiceMock.Setup(c => c.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync([new Cell
            {
                Id = "cell-a",
                CustomerId = "cust-1",
                Region = "eastus2",
                Type = CellType.RecoveryTwinPersistent,
                Status = CellStatus.Active,
                Size = CellSizes.Standard,
                HealthScore = new CellHealthScore(score, score, score, score, DateTimeOffset.UtcNow),
            }]);

        var cut = Render<Cells>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        var shown = $"{score:F0}%";
        Assert.Equal(expected, ColoursOf(cut, [shown])[shown]);
    }

    [Fact]
    public void TheCustomersPage_ColoursEachRecoveryTier()
    {
        var tiers = Enum.GetValues<RecoveryTier>();
        CustomerServiceMock.Setup(c => c.ListAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(tiers.Select(tier => new Customer { Id = $"cust-{tier}", Name = $"{tier} Corp", Tier = tier, DataResidency = "us", DeploymentModel = "saas-managed" }).ToArray());

        var cut = Render<Customers>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        var names = tiers.Select(tier => tier.ToString()).ToArray();
        Assert.Equal(names.ToDictionary(name => name, name => StatusColors.ForRecoveryTier(name)), ColoursOf(cut, names));
    }

    [Theory]
    [MemberData(nameof(CellStatuses))]
    public void TheCellStatusBadge_ColoursEachCellStatus(CellStatus status)
    {
        var cut = Render<CellStatusBadge>(parameters => parameters.Add(badge => badge.Status, status));

        Assert.Equal(StatusColors.ForCell(status), cut.FindComponent<FluentBadge>().Instance.BackgroundColor);
    }

    /// <summary>The background colour of each badge that shows one of <paramref name="shown"/>, by the text it shows.</summary>
    private static Dictionary<string, string> ColoursOf(IRenderedComponent<IComponent> cut, IEnumerable<string> shown)
    {
        var wanted = shown.ToHashSet(StringComparer.Ordinal);
        return cut.FindComponents<FluentBadge>()
            .Select(badge => (Text: Regex.Replace(badge.Markup, "<[^>]*>", string.Empty).Trim(), Color: badge.Instance.BackgroundColor ?? string.Empty))
            .Where(badge => wanted.Contains(badge.Text))
            .GroupBy(badge => badge.Text)
            .ToDictionary(group => group.Key, group => group.First().Color);
    }
}
