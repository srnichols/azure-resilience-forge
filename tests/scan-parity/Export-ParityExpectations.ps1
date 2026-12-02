#Requires -Version 7.4

<#
.SYNOPSIS
    Writes the parity expectations of the scan parity checks: what the PowerShell scan profile resolver answers for each shared profile
    fixture, in each of the five CELL types.

.DESCRIPTION
    The control plane resolves a manifest's scan profile in C# (ScanModuleValidation, ScanCatalogService.ResolveProfile) and
    the DR pipeline resolves it in PowerShell (src/scripts/dr-pipeline/lib/ScanProfile.psm1, Resolve-ScanProfile). Both must
    answer the same for the same profile. This script runs the PowerShell resolver over every
    top-level *.json file of the shared fixtures of the scan foundation (tests/scan/fixtures/profiles; the mock-catalog and
    mock-faults folders hold descriptors, not profiles) and writes one <name>.expected.json for each. ScanProfileParityTests
    loads them and asserts that the control plane agrees, and ParityExpectations.Tests.ps1 re-runs this script into a temp
    folder and asserts that the committed files are current, so neither side can drift alone.

    Each file holds the fixture name and, for each CELL type, either
      { "valid": true, "source", "entries": [ { id, enabled, mode, required, options, source } ], "passThroughKeys", "warnings" }
    or
      { "valid": false, "errors": [ <the messages of the ScanProfileInvalid error, in the order the resolver gives them> ] }.

    Two words differ on purpose. The resolver names the profile file as the source; the control plane has no file, so
    "source" is "overrides" when the profile has at least one key and "defaults" when it has none (an empty profile resolves
    like no profile). And the resolver words a failed option rule with the text of Test-Json while the control plane words it
    with the closed rule list of ScanOptionValidator: the parity test compares only the module and the option name for that
    message. Everything else is compared exactly.

    This script only reads the scan foundation files and the resolver, and writes only *.expected.json files under -OutputFolder. With
    -Check it writes nothing: it lists each file that differs ("differs: <file>"), is missing ("missing: <file>") or is extra
    ("extra: <file>") and exits 1, or exits 0 when the committed files are current.
.PARAMETER FixtureFolder
    The shared profile fixtures. Defaults to tests/scan/fixtures/profiles.
.PARAMETER OutputFolder
    Where the expectations are written (or compared with -Check). Defaults to tests/scan-parity/fixtures/parity.
.PARAMETER Check
    Compare instead of write: write nothing, list the differences, exit 0 (current) or 1.
.EXAMPLE
    ./tests/scan-parity/Export-ParityExpectations.ps1
.EXAMPLE
    ./tests/scan-parity/Export-ParityExpectations.ps1 -Check
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()]
    [string]$FixtureFolder = (Join-Path -Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) -ChildPath 'tests/scan/fixtures/profiles'),

    [ValidateNotNullOrEmpty()]
    [string]$OutputFolder = (Join-Path -Path $PSScriptRoot -ChildPath 'fixtures/parity'),

    [switch]$Check
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$modulePath = Join-Path -Path $repoRoot -ChildPath 'src/scripts/dr-pipeline/lib/ScanProfile.psm1'
$cellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
$suffix = '.expected.json'

$fixturePath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($FixtureFolder)
$outputPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutputFolder)
if (-not (Test-Path -LiteralPath $fixturePath -PathType Container)) {
    throw "Fixture folder not found: $fixturePath"
}

$fixtures = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
foreach ($file in Get-ChildItem -LiteralPath $fixturePath -File) {
    if ([string]::Equals($file.Extension, '.json', [System.StringComparison]::OrdinalIgnoreCase)) { $fixtures.Add($file) }
}
if ($fixtures.Count -eq 0) {
    throw "The fixture folder holds no profile (*.json): $fixturePath"
}
$fixtures.Sort([System.Comparison[System.IO.FileInfo]] { param($left, $right) [string]::CompareOrdinal($left.Name, $right.Name) })

Import-Module -Name $modulePath -Force
try {
    $expected = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    foreach ($fixture in $fixtures) {
        $profileKeyCount = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($fixture.FullName)) -AsHashtable).Count
        $results = [ordered]@{}
        foreach ($cellType in $cellTypes) {
            $outcome = $null
            try {
                $resolved = Resolve-ScanProfile -CellType $cellType -ProfilePath $fixture.FullName
                $entries = foreach ($entry in $resolved.entries) {
                    [ordered]@{
                        id       = [string]$entry.id
                        enabled  = [bool]$entry.enabled
                        mode     = [string]$entry.mode
                        required = [bool]$entry.required
                        options  = $entry.options
                        source   = [string]$entry.source
                    }
                }
                $outcome = [ordered]@{
                    valid           = $true
                    source          = if ($profileKeyCount -gt 0) { 'overrides' } else { 'defaults' }
                    entries         = @($entries)
                    passThroughKeys = @($resolved.passthrough.Keys | ForEach-Object { [string]$_ })
                    warnings        = @($resolved.warnings | ForEach-Object { [string]$_ })
                }
            }
            catch {
                if (-not [string]::Equals($_.FullyQualifiedErrorId, 'ScanProfileInvalid', [System.StringComparison]::Ordinal)) { throw }
                $outcome = [ordered]@{
                    valid  = $false
                    errors = @($_.TargetObject | ForEach-Object { [string]$_ })
                }
            }
            $results[$cellType] = $outcome
        }
        $name = [System.IO.Path]::GetFileNameWithoutExtension($fixture.Name)
        $document = [ordered]@{ fixture = $name; results = $results }
        $expected.Add(($name + $suffix), ((ConvertTo-Json -InputObject $document -Depth 20).ReplaceLineEndings("`n") + "`n"))
    }
}
finally {
    Remove-Module -Name ScanProfile -Force -ErrorAction SilentlyContinue
}

# Two texts are the same document when their parsed, compressed forms are: line endings and white space do not count.
function ConvertTo-CanonicalJson {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Text)

    ConvertTo-Json -InputObject (ConvertFrom-Json -InputObject $Text -Depth 50) -Depth 50 -Compress
}

$existing = [System.Collections.Generic.List[string]]::new()
if (Test-Path -LiteralPath $outputPath -PathType Container) {
    foreach ($file in Get-ChildItem -LiteralPath $outputPath -File) {
        if ($file.Name.EndsWith($suffix, [System.StringComparison]::Ordinal)) { $existing.Add($file.Name) }
    }
}

if ($Check) {
    $difference = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $expected.Keys) {
        $path = Join-Path -Path $outputPath -ChildPath $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $difference.Add("missing: $name"); continue }
        $committed = ConvertTo-CanonicalJson -Text ([System.IO.File]::ReadAllText($path))
        if (-not [string]::Equals($committed, (ConvertTo-CanonicalJson -Text $expected[$name]), [System.StringComparison]::Ordinal)) { $difference.Add("differs: $name") }
    }
    foreach ($name in $existing) {
        if (-not $expected.Contains($name)) { $difference.Add("extra: $name") }
    }
    foreach ($line in $difference) { Write-Output $line }
    if ($difference.Count -gt 0) { exit 1 }
    exit 0
}

if (-not (Test-Path -LiteralPath $outputPath -PathType Container)) {
    if ($PSCmdlet.ShouldProcess($outputPath, 'Create the output folder')) {
        New-Item -ItemType Directory -Path $outputPath | Out-Null
    }
}
# The files follow the line endings of the platform, like the other fixtures of a working tree; the comparison above ignores them.
$utf8 = [System.Text.UTF8Encoding]::new($false)
foreach ($name in $expected.Keys) {
    $target = Join-Path -Path $outputPath -ChildPath $name
    if ($PSCmdlet.ShouldProcess($target, 'Write the expectation')) {
        [System.IO.File]::WriteAllText($target, $expected[$name].Replace("`n", [System.Environment]::NewLine), $utf8)
        Write-Verbose "Wrote $name"
    }
}
foreach ($name in $existing) {
    if (-not $expected.Contains($name)) {
        $stale = Join-Path -Path $outputPath -ChildPath $name
        if ($PSCmdlet.ShouldProcess($stale, 'Remove an expectation whose fixture no longer exists')) {
            Remove-Item -LiteralPath $stale
            Write-Verbose "Removed $name"
        }
    }
}
