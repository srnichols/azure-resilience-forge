using Bunit;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// When a page's data fails to load, the page says so in words written for the user and logs the exception;
/// the exception's own text, which can carry internal detail, never reaches the page.
/// </summary>
public sealed class PageFailureTests : PageTestBase
{
    private const string InternalDetail = "Response status code 503 from cosmos-forge-dev.documents.azure.com";

    [Fact]
    public void CustomersThatFailToLoad_ShowAFriendlyMessage_AndLogTheError()
    {
        var log = UseLogger<Customers>();
        CustomerServiceMock
            .Setup(s => s.ListAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException(InternalDetail));

        var cut = Render<Customers>();

        cut.WaitForAssertion(() => Assert.Contains("Couldn't load customers.", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain(InternalDetail, cut.Markup, StringComparison.Ordinal);
        Assert.Contains(log.Entries, e => e.Level == LogLevel.Error && e.Exception is HttpRequestException);
    }

    [Fact]
    public void ADashboardThatFailsToLoad_ShowsAFriendlyMessage()
    {
        CellServiceMock
            .Setup(s => s.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException(InternalDetail));

        var cut = Render<Forge.ControlPlane.Pages.Index>();

        cut.WaitForAssertion(() => Assert.Contains("Couldn't load the dashboard.", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain(InternalDetail, cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void AnAgentThatFailsToLoad_ShowsAFriendlyMessage()
    {
        AgentCatalogServiceMock
            .Setup(s => s.GetAgentAsync("arf-command", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException(InternalDetail));

        var cut = Render<AgentDetail>(p => p.Add(x => x.Slug, "arf-command"));

        cut.WaitForAssertion(() => Assert.Contains("Couldn't load the agent.", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain(InternalDetail, cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void AgentDetail_LoadsTheNewAgent_WhenTheSlugChanges()
    {
        AgentCatalogServiceMock
            .Setup(s => s.GetAgentAsync("arf-command", It.IsAny<CancellationToken>()))
            .ReturnsAsync(Agent("arf-command", "ARF Command Agent"));
        AgentCatalogServiceMock
            .Setup(s => s.GetAgentAsync("drift-sentinel", It.IsAny<CancellationToken>()))
            .ReturnsAsync(Agent("drift-sentinel", "Drift Sentinel"));
        var cut = Render<AgentDetail>(p => p.Add(x => x.Slug, "arf-command"));
        cut.WaitForAssertion(() => Assert.Contains("ARF Command Agent", cut.Markup, StringComparison.Ordinal), DispatcherWait);

        // Moving from one agent to another (from search, say) reuses the page with a new Slug.
        cut.Render(p => p.Add(x => x.Slug, "drift-sentinel"));

        cut.WaitForAssertion(() => Assert.Contains("Drift Sentinel", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("ARF Command Agent", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Operations_ShowCustomerIds_WhenTheNamesFailToLoad_AndLogAWarning()
    {
        var log = UseLogger<Operations>();
        CustomerServiceMock
            .Setup(s => s.ListAsync(It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException(InternalDetail));
        DrServiceMock
            .Setup(s => s.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new Operation
                {
                    Id = "op-001", CellId = "cell-con-eus-01", CustomerId = "cust-contoso",
                    OperationType = "dr-validation-full", Status = OperationStatus.Succeeded,
                },
            });

        var cut = Render<Operations>();

        cut.WaitForAssertion(() => Assert.Contains("op-001", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Contains("cust-contoso", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Couldn't load", cut.Markup, StringComparison.Ordinal);
        Assert.Contains(log.Entries, e => e.Level == LogLevel.Warning && e.Exception is HttpRequestException);
    }

    private RecordingLogger<T> UseLogger<T>()
    {
        var log = new RecordingLogger<T>();
        Services.AddSingleton<ILogger<T>>(log);
        return log;
    }

    private static ForgeAgent Agent(string slug, string name) => new()
    {
        Slug = slug,
        Name = name,
        Type = AgentType.Operator,
        Owner = "Platform Operations Lead",
        Status = AgentStatus.Enabled,
        AllowedTools = ["cell_list"],
        OpenBrainReadNamespaces = [],
        OpenBrainWriteNamespaces = [],
    };
}
