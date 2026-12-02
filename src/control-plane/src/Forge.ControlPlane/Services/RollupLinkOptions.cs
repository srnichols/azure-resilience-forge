using Microsoft.Extensions.Options;

namespace Forge.ControlPlane.Services;

/// <summary>Optional, external recoverability roll-up links. They are off when no absolute HTTPS URL is configured.</summary>
public sealed class RollupLinkOptions
{
    /// <summary>The configuration section that owns the links.</summary>
    public const string SectionName = "Rollups";

    /// <summary>An optional Grafana dashboard URL.</summary>
    public string? GrafanaUrl { get; set; }

    /// <summary>An optional Power BI report URL. Forge links to it and never embeds it.</summary>
    public string? PowerBiUrl { get; set; }
}

/// <summary>Ignores roll-up values that are not absolute, credential-free HTTPS URLs and reports each refused setting once.</summary>
internal sealed partial class RollupLinkOptionsSetup(ILogger<RollupLinkOptions> logger) : IPostConfigureOptions<RollupLinkOptions>
{
    /// <inheritdoc />
    public void PostConfigure(string? name, RollupLinkOptions options)
    {
        ArgumentNullException.ThrowIfNull(options);
        options.GrafanaUrl = Accepted(options.GrafanaUrl, "Rollups:GrafanaUrl");
        options.PowerBiUrl = Accepted(options.PowerBiUrl, "Rollups:PowerBiUrl");
    }

    private string? Accepted(string? configured, string setting)
    {
        var value = configured?.Trim();
        if (string.IsNullOrWhiteSpace(value))
        {
            return null;
        }

        if (Uri.TryCreate(value, UriKind.Absolute, out var uri)
            && string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            && !string.IsNullOrWhiteSpace(uri.Host)
            && string.IsNullOrWhiteSpace(uri.UserInfo))
        {
            return value;
        }

        LogIgnored(logger, setting);
        return null;
    }

    [LoggerMessage(Level = LogLevel.Warning, Message = "{Setting} was not an absolute, credential-free HTTPS URL, so the optional roll-up link is disabled")]
    private static partial void LogIgnored(ILogger logger, string setting);
}
