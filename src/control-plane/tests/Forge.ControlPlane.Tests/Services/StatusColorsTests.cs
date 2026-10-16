using System.Reflection;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Models;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Which colour each status gets (Batch 10c-3b / clean-code finding CC-6). The tables are what the pages did before the
/// rules moved into <see cref="StatusColors"/>, copy by copy, so that moving them changed nothing, with one deliberate
/// exception: the DR Reports page coloured a clean-room session differently from the Clean Room page (completed was
/// blue and active amber there, and a failed one had no colour), and both now use the Clean Room page's. Every member of
/// each status set has a row, so a new status fails here until it has a colour.
/// </summary>
public sealed class StatusColorsTests
{
    private const string Green = "var(--status-success)";
    private const string Amber = "var(--status-warning)";
    private const string Red = "var(--status-error)";
    private const string DarkRed = "var(--status-critical)";
    private const string Blue = "var(--status-info)";
    private const string Grey = "var(--status-neutral)";

    private static readonly Dictionary<string, string> PluginColours = new()
    {
        [PluginStatus.Healthy] = Green,
        [PluginStatus.Degraded] = Amber,
        [PluginStatus.Failed] = Red,
        [PluginStatus.Restarting] = Blue,
    };

    private static readonly Dictionary<string, string> SeverityColours = new()
    {
        [EventSeverity.Info] = Blue,
        [EventSeverity.Warning] = Amber,
        [EventSeverity.Error] = Red,
        [EventSeverity.Critical] = DarkRed,
    };

    // The Clean Room page's set. DR Reports had completed = blue, active = amber, and nothing for activating or failed.
    private static readonly Dictionary<string, string> CleanRoomColours = new()
    {
        [CleanRoomStatus.Activating] = Amber,
        [CleanRoomStatus.Active] = Blue,
        [CleanRoomStatus.Attesting] = Grey,
        [CleanRoomStatus.Attested] = Green,
        [CleanRoomStatus.AttestationFailed] = Red,
        [CleanRoomStatus.Completed] = Grey,
        [CleanRoomStatus.Failed] = Red,
    };

    private static readonly Dictionary<OperationStatus, string> OperationColours = new()
    {
        [OperationStatus.Pending] = Grey,
        [OperationStatus.InProgress] = Blue,
        [OperationStatus.Succeeded] = Green,
        [OperationStatus.Failed] = Red,
        [OperationStatus.Cancelled] = Grey,
    };

    private static readonly Dictionary<CellStatus, string> CellColours = new()
    {
        [CellStatus.Provisioning] = Blue,
        [CellStatus.Active] = Green,
        [CellStatus.Degraded] = Amber,
        [CellStatus.Failed] = Red,
        [CellStatus.Decommissioning] = Grey,
        [CellStatus.Decommissioned] = Grey,
    };

    private static readonly Dictionary<RecoveryTier, string> TierColours = new()
    {
        [RecoveryTier.Bronze] = Blue,
        [RecoveryTier.Silver] = Grey,
        [RecoveryTier.Gold] = Amber,
    };

    public static TheoryData<string> Tokens => new()
    {
        StatusColors.Success, StatusColors.Warning, StatusColors.Error, StatusColors.Critical,
        StatusColors.Info, StatusColors.Neutral, StatusColors.Disabled,
    };

    public static IEnumerable<object[]> PluginRows => PluginColours.Select(row => new object[] { row.Key, row.Value });

    public static IEnumerable<object[]> SeverityRows => SeverityColours.Select(row => new object[] { row.Key, row.Value });

    public static IEnumerable<object[]> CleanRoomRows => CleanRoomColours.Select(row => new object[] { row.Key, row.Value });

    public static IEnumerable<object[]> OperationRows => OperationColours.Select(row => new object[] { row.Key, row.Value });

    public static IEnumerable<object[]> CellRows => CellColours.Select(row => new object[] { row.Key, row.Value });

    public static IEnumerable<object[]> TierRows => TierColours.Select(row => new object[] { row.Key, row.Value });

    // ── the tokens ─────────────────────────────────────────────────────────

    [Fact]
    public void TheTokens_AreTheStatusVariablesOfTheStylesheet()
    {
        Assert.Equal("var(--status-success)", StatusColors.Success);
        Assert.Equal("var(--status-warning)", StatusColors.Warning);
        Assert.Equal("var(--status-error)", StatusColors.Error);
        Assert.Equal("var(--status-critical)", StatusColors.Critical);
        Assert.Equal("var(--status-info)", StatusColors.Info);
        Assert.Equal("var(--status-neutral)", StatusColors.Neutral);
        Assert.Equal("var(--status-disabled)", StatusColors.Disabled);
    }

    [Theory]
    [MemberData(nameof(Tokens))]
    public void AToken_NamesAVariableTheStylesheetDefines(string token)
    {
        var stylesheet = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Source", "forge-portal.css"));
        var variable = token["var(".Length..^1];

        Assert.Matches(@"(?m)^\s*" + Regex.Escape(variable) + @"\s*:", stylesheet);
    }

    // ── scores and outcomes ────────────────────────────────────────────────

    [Theory]
    [InlineData(100.0, Green)]
    [InlineData(90.0, Green)]
    [InlineData(89.9, Amber)]
    [InlineData(70.0, Amber)]
    [InlineData(69.9, Red)]
    [InlineData(0.0, Red)]
    public void AScore_IsGreenFromNinety_AmberFromSeventy_AndRedBelow(double score, string expected) =>
        Assert.Equal(expected, StatusColors.ForScore(score));

    // The Cells page's DR confidence uses 80 and 50, not 90 and 70.
    [Theory]
    [InlineData(100.0, Green)]
    [InlineData(80.0, Green)]
    [InlineData(79.9, Amber)]
    [InlineData(50.0, Amber)]
    [InlineData(49.9, Red)]
    public void AScaleWithItsOwnBounds_MovesWhereTheColoursChange(double score, string expected) =>
        Assert.Equal(expected, StatusColors.ForScore(score, good: 80, fair: 50));

    [Fact]
    public void APassOrFail_IsGreenOrRed()
    {
        Assert.Equal(Green, StatusColors.ForPassFail(true));
        Assert.Equal(Red, StatusColors.ForPassFail(false));
    }

    // ── status sets ────────────────────────────────────────────────────────

    [Theory]
    [MemberData(nameof(PluginRows))]
    public void APluginStatus_HasItsColour(string status, string expected) =>
        Assert.Equal(expected, StatusColors.ForPlugin(status));

    [Theory]
    [MemberData(nameof(SeverityRows))]
    public void ASeverity_HasItsColour(string severity, string expected) =>
        Assert.Equal(expected, StatusColors.ForSeverity(severity));

    [Theory]
    [MemberData(nameof(CleanRoomRows))]
    public void ACleanRoomStatus_HasOneColourOnEveryPage(string status, string expected) =>
        Assert.Equal(expected, StatusColors.ForCleanRoomSession(status));

    [Theory]
    [MemberData(nameof(OperationRows))]
    public void AnOperationStatus_HasItsColour(OperationStatus status, string expected) =>
        Assert.Equal(expected, StatusColors.ForOperation(status));

    [Theory]
    [MemberData(nameof(CellRows))]
    public void ACellStatus_HasItsColour(CellStatus status, string expected) =>
        Assert.Equal(expected, StatusColors.ForCell(status));

    [Theory]
    [MemberData(nameof(TierRows))]
    public void ARecoveryTier_HasItsColour_WhetherItIsGivenAsTheEnumOrItsName(RecoveryTier tier, string expected)
    {
        Assert.Equal(expected, StatusColors.ForRecoveryTier(tier));
        Assert.Equal(expected, StatusColors.ForRecoveryTier(tier.ToString()));
    }

    [Fact]
    public void ANameOrValueNoTableKnows_IsNeutral_ExceptATierWhichIsTheDefaultBlue()
    {
        Assert.Equal(Grey, StatusColors.ForPlugin("unknown"));
        Assert.Equal(Grey, StatusColors.ForPlugin(null));
        Assert.Equal(Grey, StatusColors.ForSeverity("unknown"));
        Assert.Equal(Grey, StatusColors.ForSeverity(null));
        Assert.Equal(Grey, StatusColors.ForCleanRoomSession("unknown"));
        Assert.Equal(Grey, StatusColors.ForCleanRoomSession(null));
        Assert.Equal(Grey, StatusColors.ForOperation((OperationStatus)99));
        Assert.Equal(Grey, StatusColors.ForCell((CellStatus)99));
        Assert.Equal(Blue, StatusColors.ForRecoveryTier("Platinum"));
        Assert.Equal(Blue, StatusColors.ForRecoveryTier((string?)null));
    }

    // ── a new status can't go uncoloured ───────────────────────────────────

    [Fact]
    public void EveryPluginStatus_SeverityAndCleanRoomStatus_HasARow()
    {
        Assert.Equal(PluginStatus.All.Order(StringComparer.Ordinal), PluginColours.Keys.Order(StringComparer.Ordinal));
        Assert.Equal(EventSeverity.All.Order(StringComparer.Ordinal), SeverityColours.Keys.Order(StringComparer.Ordinal));
        Assert.Equal(ConstantsOf(typeof(CleanRoomStatus)).Order(StringComparer.Ordinal), CleanRoomColours.Keys.Order(StringComparer.Ordinal));
    }

    [Fact]
    public void EveryOperationCellAndTierValue_HasARow()
    {
        Assert.Equal(Enum.GetValues<OperationStatus>().Order(), OperationColours.Keys.Order());
        Assert.Equal(Enum.GetValues<CellStatus>().Order(), CellColours.Keys.Order());
        Assert.Equal(Enum.GetValues<RecoveryTier>().Order(), TierColours.Keys.Order());
    }

    private static IEnumerable<string> ConstantsOf(Type holder) => holder
        .GetFields(BindingFlags.Public | BindingFlags.Static)
        .Where(field => field is { IsLiteral: true } && field.FieldType == typeof(string))
        .Select(field => (string)field.GetRawConstantValue()!);
}
