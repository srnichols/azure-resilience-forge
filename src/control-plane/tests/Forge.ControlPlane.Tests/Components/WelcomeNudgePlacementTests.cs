using System.Text.RegularExpressions;
using Bunit;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// Where the first-visit welcome hint sits. A fixed corner toast covered the onboarding wizard's Next button on a short
/// window, so the hint is part of the page flow: a child of the page shell, where it pushes the page down instead of
/// lying on top of it. Only a browser can measure that nothing is covered (the UX QA does); these keep the two things
/// that make it true from being undone by accident, its place in the layout and a style with no out-of-flow positioning.
/// </summary>
public sealed partial class WelcomeNudgePlacementTests : MainLayoutTestBase
{
    [Fact]
    public void TheHint_IsPartOfThePageShell()
    {
        JSInterop.Setup<string?>("localStorage.getItem", "forge.welcomeDismissed").SetResult(null);
        SignInWith(ForgeRoles.Operator);

        var routes = RenderRoutesAt("/not-found");

        var hint = routes.WaitForElement(".forge-welcome-nudge", DispatcherWait);
        Assert.True(hint.ParentElement?.ClassList.Contains("forge-page-shell"), "The hint is not a direct child of the page shell.");
    }

    [Fact]
    public void TheHintsStyle_NeverTakesItOutOfTheFlow()
    {
        var stylesheet = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Source", "forge-portal.css"));

        var rules = WelcomeNudgeRule().Matches(stylesheet).Select(rule => rule.Groups["body"].Value).ToList();

        Assert.NotEmpty(rules);
        Assert.All(rules, body => Assert.DoesNotMatch(OutOfFlowPosition(), body));
    }

    [GeneratedRegex(@"\.forge-welcome-nudge[^{}]*\{(?<body>[^}]*)\}")]
    private static partial Regex WelcomeNudgeRule();

    [GeneratedRegex(@"position\s*:\s*(fixed|absolute|sticky)")]
    private static partial Regex OutOfFlowPosition();
}
