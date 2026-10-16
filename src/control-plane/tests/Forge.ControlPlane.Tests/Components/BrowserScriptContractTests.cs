using System.Text.RegularExpressions;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// Components and the portal's scripts call each other by name, as strings, and a name that has drifted doesn't fail the
/// build: the component logs a warning and carries on without the feature (Escape and focus handling in a blade, keyboard
/// shortcuts, a remembered density). So every such name, in both directions, is checked here against the source.
/// </summary>
public sealed partial class BrowserScriptContractTests
{
    private static readonly string SourceRoot = Path.Combine(AppContext.BaseDirectory, "Source");

    private static readonly Dictionary<string, string> Scripts = Directory
        .GetFiles(Path.Combine(SourceRoot, "js"), "*.js")
        .ToDictionary(path => Path.GetFileName(path), path => File.ReadAllText(path));

    private static readonly string Components = string.Join(
        '\n',
        Directory.GetFiles(SourceRoot, "*.*", SearchOption.AllDirectories)
            .Where(path => path.EndsWith(".razor", StringComparison.Ordinal) || path.EndsWith(".cs", StringComparison.Ordinal))
            .Select(path => File.ReadAllText(path)));

    [Fact]
    public void EveryScriptFunctionTheComponentsCall_IsDefinedByAScript()
    {
        var called = FunctionCalledByAComponent().Matches(Components).Select(match => match.Groups["function"].Value).Distinct().ToList();

        Assert.NotEmpty(called);
        Assert.All(called, function =>
        {
            var parts = function.Split('.');
            Assert.True(
                Scripts.Values.Any(script => ObjectDefinition(parts[0]).IsMatch(script) && MethodDefinition(parts[1]).IsMatch(script)),
                $"{function} is called by a component, but no script defines it.");
        });
    }

    [Fact]
    public void EveryComponentMethodTheScriptsCall_IsInvokableFromTheScript()
    {
        var called = ComponentMethodCalledByAScript().Matches(string.Join('\n', Scripts.Values)).Select(match => match.Groups["name"].Value).Distinct().ToList();

        Assert.NotEmpty(called);
        Assert.All(called, name => Assert.Matches($@"\[JSInvokable\]\s*public\s+(?:async\s+)?\S+\s+{name}\(", Components));
    }

    [Fact]
    public void EveryScriptIsLoadedByThePage()
    {
        var page = File.ReadAllText(Path.Combine(SourceRoot, "App.razor"));

        Assert.NotEmpty(Scripts);
        Assert.All(Scripts.Keys, file => Assert.Contains($"js/{file}", page, StringComparison.Ordinal));
    }

    [Fact]
    public void ThePageTheBladeScriptMakesInert_IsTheOneTheLayoutNames()
    {
        Assert.Contains("'.forge-app-layout'", Scripts["forge-blades.js"], StringComparison.Ordinal);
        Assert.Contains("Class=\"forge-app-layout\"", File.ReadAllText(Path.Combine(SourceRoot, "Shared", "MainLayout.razor")), StringComparison.Ordinal);
    }

    private static Regex ObjectDefinition(string name) => new($@"window\.{Regex.Escape(name)}\s*=\s*\{{", RegexOptions.None, TimeSpan.FromSeconds(5));

    private static Regex MethodDefinition(string name) => new($@"(?m)^\s+{Regex.Escape(name)}\([^)]*\)\s*\{{", RegexOptions.None, TimeSpan.FromSeconds(5));

    [GeneratedRegex(@"Try(?:Call|Read)Async(?:<[^>]+>)?\(\w+, ""(?<function>\w+\.\w+)""")]
    private static partial Regex FunctionCalledByAComponent();

    [GeneratedRegex(@"invokeMethodAsync\('(?<name>\w+)'")]
    private static partial Regex ComponentMethodCalledByAScript();
}
