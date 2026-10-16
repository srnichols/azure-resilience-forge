using Bunit;
using Bunit.TestDoubles;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>Tests for Agents.razor — Foundry agent panel (ADR-018).</summary>
public class AgentsPageTests : PageTestBase
{
    private static readonly ForgeAgent[] TestAgents =
    [
        new ForgeAgent
        {
            Slug = "arf-command",
            Name = "ARF Command Agent",
            Type = AgentType.Operator,
            Owner = "Platform Operations Lead",
            Status = AgentStatus.Enabled,
            Schedule = "on-demand",
            LastRunAt = DateTimeOffset.UtcNow.AddMinutes(-30),
            RecentFailures24h = 0,
            AllowedTools = ["cell_list", "cell_health"],
            OpenBrainReadNamespaces = ["forge/architecture"],
            OpenBrainWriteNamespaces = ["forge/runbook"],
            RateLimitEnvelope = "10 concurrent · 300 calls/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o",
        },
        new ForgeAgent
        {
            Slug = "nightly-sweeper",
            Name = "Nightly Sweeper Agent",
            Type = AgentType.Autonomous,
            Owner = "Platform Security Lead",
            Status = AgentStatus.Enabled,
            Schedule = "0 2 * * *",
            LastRunAt = DateTimeOffset.UtcNow.AddHours(-8),
            RecentFailures24h = 2,
            AllowedTools = ["platform_health"],
            OpenBrainReadNamespaces = ["forge/sweeper"],
            OpenBrainWriteNamespaces = ["forge/sweeper"],
            RateLimitEnvelope = "1 concurrent · 2000 calls/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o",
        },
        new ForgeAgent
        {
            Slug = "dr-drill-scheduler",
            Name = "DR Drill Scheduler Agent",
            Type = AgentType.Autonomous,
            Owner = "DR Program Manager",
            Status = AgentStatus.Disabled,
            Schedule = "0 6 * * MON",
            LastRunAt = null,
            RecentFailures24h = 0,
            AllowedTools = ["dr_history"],
            OpenBrainReadNamespaces = ["forge/drills"],
            OpenBrainWriteNamespaces = [],
            RateLimitEnvelope = "1 concurrent · 100 calls/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o-mini",
        },
    ];

    [Fact]
    public void Agents_RendersAgentGrid_WithSeededData()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ListAgentsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgents);

        var cut = Render<Agents>();

        Assert.Contains("Agent Registry", cut.Markup);
        Assert.Contains("ARF Command Agent", cut.Markup);
        Assert.Contains("Nightly Sweeper Agent", cut.Markup);
        Assert.Contains("DR Drill Scheduler Agent", cut.Markup);
        Assert.Contains("Type 1", cut.Markup);
        Assert.Contains("Type 2", cut.Markup);
    }

    [Fact]
    public void Agents_RendersRecentAuditSection()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ListAgentsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgents);

        var cut = Render<Agents>();

        Assert.Contains("Recent Audit", cut.Markup);
    }

    [Fact]
    public async Task Agents_KillSwitchThatFails_ShowsAToast_AndReloadsTheRealState()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ListAgentsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgents);
        AgentCatalogServiceMock
            .Setup(s => s.DisableAgentAsync("arf-command", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException("connection to cosmos-forge-dev refused"));
        var toasts = Render<FluentToastProvider>();
        var cut = Render<Agents>();

        // The first switch is arf-command's, which is on.
        var killSwitch = cut.FindComponents<FluentSwitch>()[0];
        await cut.InvokeAsync(() => killSwitch.Instance.ValueChanged.InvokeAsync(false));

        toasts.WaitForAssertion(() => Assert.Contains("Couldn't disable the agent.", toasts.Markup), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", toasts.Markup);
        AgentCatalogServiceMock.Verify(s => s.ListAgentsAsync(It.IsAny<CancellationToken>()), Times.Exactly(2));
    }

    [Fact]
    public void Agents_KillSwitchHidden_WhenNotAdmin()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ListAgentsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgents);

        // Override auth to non-admin role
        var authContext = this.AddAuthorization();
        authContext.SetAuthorized("operator-user");
        authContext.SetRoles("operator");

        var cut = Render<Agents>();

        // Kill-switch toggle should not be rendered for non-admin
        Assert.DoesNotContain("fluent-switch", cut.Markup.ToLowerInvariant());
        // Confirmation queue section should not be visible
        Assert.DoesNotContain("Confirmation Queue", cut.Markup);
    }

    [Fact]
    public void Agents_ConfirmationQueueVisible_WhenAdmin()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ListAgentsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(TestAgents);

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
                    CreatedAt = DateTimeOffset.UtcNow.AddHours(-6),
                },
            });

        var cut = Render<Agents>();

        Assert.Contains("Confirmation Queue", cut.Markup);
        Assert.Contains("drift-sentinel", cut.Markup);
        Assert.Contains("plugin_restart", cut.Markup);
        Assert.Contains("Approve", cut.Markup);
        Assert.Contains("Reject", cut.Markup);
    }
}
