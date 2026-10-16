namespace Forge.ControlPlane.Pages;

/// <summary>
/// A new manifest being written in the Manifest Designer. The page keeps it in a [PersistentState]
/// property, so the user's work survives the hand-over from prerendering and a paused or evicted circuit
/// (.NET 10 circuit state persistence restores it when the circuit resumes).
/// </summary>
public sealed class ManifestDraft
{
    public const string StarterYaml = "recovery:\n  mode: basic\n  regions: [primary]\n  retention: 30d";

    public string CustomerId { get; set; } = string.Empty;

    public string Name { get; set; } = string.Empty;

    public string Yaml { get; set; } = StarterYaml;
}
