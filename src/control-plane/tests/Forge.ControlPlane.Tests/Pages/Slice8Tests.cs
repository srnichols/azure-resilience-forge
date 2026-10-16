using System.Collections.Concurrent;
using Bunit;
using Bunit.TestDoubles;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>Tests for AgentDetail.razor — agent detail view.</summary>
public class AgentDetailPageTests : PageTestBase
{
    private static readonly ForgeAgent TestAgent = new()
    {
        Slug = "arf-command",
        Name = "ARF Command Agent",
        Type = AgentType.Operator,
        Owner = "Platform Operations Lead",
        Status = AgentStatus.Enabled,
        Schedule = "on-demand",
        LastRunAt = DateTimeOffset.UtcNow.AddMinutes(-30),
        RecentFailures24h = 0,
        AllowedTools = ["cell_list", "cell_health", "dr_status"],
        OpenBrainReadNamespaces = ["forge/architecture", "forge/runbook"],
        OpenBrainWriteNamespaces = ["forge/runbook"],
        RateLimitEnvelope = "10 concurrent · 300 calls/hr",
        DataClassificationCeiling = "Internal",
        ModelSku = "gpt-4o",
    };

    [Fact]
    public void AgentDetail_RendersAgentInfo_WhenAgentExists()
    {
        AgentCatalogServiceMock
            .Setup(s => s.GetAgentAsync("arf-command", It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgent);

        var cut = Render<AgentDetail>(p => p.Add(x => x.Slug, "arf-command"));

        Assert.Contains("ARF Command Agent", cut.Markup);
        Assert.Contains("Type 1", cut.Markup);
        Assert.Contains("Platform Operations Lead", cut.Markup);
        Assert.Contains("gpt-4o", cut.Markup);
        Assert.Contains("cell_list", cut.Markup);
        Assert.Contains("forge/architecture", cut.Markup);
    }

    [Fact]
    public void AgentDetail_ShowsNotFound_WhenAgentMissing()
    {
        AgentCatalogServiceMock
            .Setup(s => s.GetAgentAsync("nonexistent", It.IsAny<CancellationToken>()))
            .ReturnsAsync((ForgeAgent?)null);

        var cut = Render<AgentDetail>(p => p.Add(x => x.Slug, "nonexistent"));

        Assert.Contains("Agent not found", cut.Markup);
        Assert.Contains("nonexistent", cut.Markup);
    }

    [Fact]
    public void AgentDetail_ShowsConfirmations_ForAdmin()
    {
        AgentCatalogServiceMock
            .Setup(s => s.GetAgentAsync("drift-sentinel", It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgent with { Slug = "drift-sentinel", Name = "Drift Sentinel" });

        AgentCatalogServiceMock
            .Setup(s => s.ListConfirmationsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new AgentConfirmation
                {
                    Id = "conf-001",
                    AgentSlug = "drift-sentinel",
                    Action = "plugin_restart",
                    ImpactSummary = "Restart litware-adapter",
                    Status = "pending",
                    CreatedAt = DateTimeOffset.UtcNow.AddHours(-1),
                },
            });

        var cut = Render<AgentDetail>(p => p.Add(x => x.Slug, "drift-sentinel"));

        Assert.Contains("Pending Confirmations", cut.Markup);
        Assert.Contains("plugin_restart", cut.Markup);
        Assert.Contains("Approve", cut.Markup);
    }

    [Fact]
    public void AgentDetail_ShowsAuditTrail()
    {
        AgentCatalogServiceMock
            .Setup(s => s.GetAgentAsync("arf-command", It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgent);

        AgentCatalogServiceMock
            .Setup(s => s.GetRecentAuditAsync(50, "agent/arf-command", null, null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new AgentAuditEntry
                {
                    Id = "audit-001",
                    Actor = "agent/arf-command",
                    Action = "cell_list",
                    Severity = "info",
                    Timestamp = DateTimeOffset.UtcNow.AddMinutes(-5),
                },
            });

        var cut = Render<AgentDetail>(p => p.Add(x => x.Slug, "arf-command"));

        Assert.Contains("Audit Trail", cut.Markup);
    }
}

/// <summary>Tests for ConfirmationQueue.razor — dedicated queue page.</summary>
public class ConfirmationQueuePageTests : PageTestBase
{
    [Fact]
    public void ConfirmationQueue_ShowsEmptyMessage_WhenNoPending()
    {
        var cut = Render<ConfirmationQueue>();

        Assert.Contains("No pending confirmations", cut.Markup);
    }

    [Fact]
    public void ConfirmationQueue_ShowsConfirmations()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ListConfirmationsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new AgentConfirmation
                {
                    Id = "conf-001",
                    AgentSlug = "drift-sentinel",
                    Action = "plugin_restart",
                    ImpactSummary = "Restart litware-adapter on CELL-042",
                    Status = "pending",
                    CreatedAt = DateTimeOffset.UtcNow.AddHours(-2),
                },
                new AgentConfirmation
                {
                    Id = "conf-002",
                    AgentSlug = "dr-drill-scheduler",
                    Action = "dr_schedule",
                    ImpactSummary = "Schedule DR drill for ACME",
                    Status = "pending",
                    CreatedAt = DateTimeOffset.UtcNow.AddHours(-1),
                },
            });

        var cut = Render<ConfirmationQueue>();

        Assert.Contains("2", cut.Markup); // count
        Assert.Contains("drift-sentinel", cut.Markup);
        Assert.Contains("dr-drill-scheduler", cut.Markup);
        Assert.Contains("Approve", cut.Markup);
        Assert.Contains("Reject", cut.Markup);
    }

    [Fact]
    public void ConfirmationQueue_ApproveRemovesItem()
    {
        var confirmations = new List<AgentConfirmation>
        {
            new()
            {
                Id = "conf-001",
                AgentSlug = "drift-sentinel",
                Action = "plugin_restart",
                ImpactSummary = "Restart",
                Status = "pending",
                CreatedAt = DateTimeOffset.UtcNow.AddHours(-2),
            },
        };

        AgentCatalogServiceMock
            .Setup(s => s.ListConfirmationsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(() => confirmations.Where(c => c.Status == "pending"));

        AgentCatalogServiceMock
            .Setup(s => s.ApproveConfirmationAsync("conf-001", It.IsAny<CancellationToken>()))
            .Callback(() => confirmations[0] = confirmations[0] with { Status = "approved" })
            .Returns(Task.CompletedTask);

        var cut = Render<ConfirmationQueue>();
        Assert.Contains("drift-sentinel", cut.Markup);

        // Click approve
        var approveBtn = cut.FindAll("fluent-button").FirstOrDefault(b => b.TextContent.Contains("Approve"));
        approveBtn?.Click();

        Assert.Contains("No pending confirmations", cut.Markup);
    }
}

/// <summary>Tests for AgentStatusBadge.razor — status badge with pending-confirmation state.</summary>
public class AgentStatusBadgeTests : PageTestBase
{
    [Fact]
    public void Badge_ShowsHealthy_WhenEnabledNoFailures()
    {
        var cut = Render<AgentStatusBadge>(p => p
            .Add(x => x.Status, AgentStatus.Enabled)
            .Add(x => x.HasRecentFailures, false));

        Assert.Contains("Healthy", cut.Markup);
    }

    [Fact]
    public void Badge_ShowsDegraded_WhenEnabledWithFailures()
    {
        var cut = Render<AgentStatusBadge>(p => p
            .Add(x => x.Status, AgentStatus.Enabled)
            .Add(x => x.HasRecentFailures, true));

        Assert.Contains("Degraded", cut.Markup);
    }

    [Fact]
    public void Badge_ShowsKillSwitched_Red()
    {
        var cut = Render<AgentStatusBadge>(p => p
            .Add(x => x.Status, AgentStatus.KillSwitched));

        Assert.Contains("Kill-switched", cut.Markup);
    }

    [Fact]
    public void Badge_ShowsPendingConfirmation_WhenFlagged()
    {
        var cut = Render<AgentStatusBadge>(p => p
            .Add(x => x.Status, AgentStatus.Enabled)
            .Add(x => x.HasPendingConfirmation, true));

        Assert.Contains("Pending Confirmation", cut.Markup);
    }

    [Fact]
    public void Badge_ShowsDisabled()
    {
        var cut = Render<AgentStatusBadge>(p => p
            .Add(x => x.Status, AgentStatus.Disabled));

        Assert.Contains("Disabled", cut.Markup);
    }
}

/// <summary>Tests for LiveActivityFeed.razor — streaming audit component.</summary>
public class LiveActivityFeedTests : PageTestBase
{
    [Fact]
    public void LiveActivityFeed_ShowsWaitingMessage_WhenEmpty()
    {
        var cut = Render<LiveActivityFeed>();

        Assert.Contains("Live Activity Feed", cut.Markup);
        Assert.Contains("Waiting for activity", cut.Markup);
    }

    [Fact]
    public void LiveActivityFeed_ShowsEntries()
    {
        AgentCatalogServiceMock
            .Setup(s => s.GetRecentAuditAsync(25, null, null, null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new AgentAuditEntry
                {
                    Id = "a1",
                    Actor = "agent/arf-command",
                    Action = "cell_list",
                    Severity = "info",
                    Target = "cell-042",
                    Timestamp = DateTimeOffset.UtcNow.AddMinutes(-1),
                },
            });

        var cut = Render<LiveActivityFeed>(p => p.Add(x => x.MaxItems, 25));

        Assert.Contains("LIVE", cut.Markup);
        Assert.Contains("agent/arf-command", cut.Markup);
        Assert.Contains("cell_list", cut.Markup);
        Assert.Contains("cell-042", cut.Markup);
    }

    [Fact]
    public void LiveActivityFeed_LogsAFailedPoll_AndKeepsPolling()
    {
        var logger = new RecordingLogger<LiveActivityFeed>();
        Services.AddSingleton<ILogger<LiveActivityFeed>>(logger);
        var older = AuditEntry("a1", "cell_list", minutesAgo: 5);
        var newer = AuditEntry("a2", "cell_health", minutesAgo: 0);
        AgentCatalogServiceMock
            .SetupSequence(s => s.GetRecentAuditAsync(25, null, null, null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[] { older })
            .ThrowsAsync(new InvalidOperationException("Agent catalog offline"))
            .ReturnsAsync(new[] { newer, older });

        var cut = Render<LiveActivityFeed>(p => p
            .Add(x => x.MaxItems, 25)
            .Add(x => x.PollIntervalSeconds, 10));

        // Each poll waits for the clock: the first fails and is logged, the second brings the new entry.
        Clock.Advance(TimeSpan.FromSeconds(10));
        cut.WaitForAssertion(() => Assert.Contains(logger.Entries, e => e.Level == LogLevel.Warning && e.Exception is InvalidOperationException), DispatcherWait);
        Clock.Advance(TimeSpan.FromSeconds(10));
        cut.WaitForAssertion(() => Assert.Contains("cell_health", cut.Markup), DispatcherWait);
        Assert.Contains("cell_list", cut.Markup);
    }

    [Fact]
    public async Task LiveActivityFeed_StopsPolling_WhenDisposed()
    {
        var calls = 0;
        AgentCatalogServiceMock
            .Setup(s => s.GetRecentAuditAsync(25, null, null, null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(() =>
            {
                Interlocked.Increment(ref calls);
                return Array.Empty<AgentAuditEntry>();
            });
        var cut = Render<LiveActivityFeed>(p => p.Add(x => x.PollIntervalSeconds, 10));
        Clock.Advance(TimeSpan.FromSeconds(10));
        cut.WaitForAssertion(() => Assert.Equal(2, Volatile.Read(ref calls)), DispatcherWait); // the initial load, then one poll

        // Dispose on the renderer's context, as Blazor does when it removes a component. bUnit's
        // DisposeComponentsAsync clears its root list before its queued detach runs if a poll holds
        // the dispatcher at that moment, which leaves the component alive and polling.
        await Renderer.Dispatcher.InvokeAsync(cut.Instance.Dispose);
        Clock.Advance(TimeSpan.FromMinutes(1));

        // A poll's continuation is queued on the renderer's dispatcher; once the queue drains, none has run.
        await Renderer.Dispatcher.InvokeAsync(() => { });
        Assert.Equal(2, Volatile.Read(ref calls));
    }

    private static AgentAuditEntry AuditEntry(string id, string action, int minutesAgo) => new()
    {
        Id = id,
        Actor = "agent/arf-command",
        Action = action,
        Severity = "info",
        Timestamp = DateTimeOffset.UtcNow.AddMinutes(-minutesAgo),
    };
}
