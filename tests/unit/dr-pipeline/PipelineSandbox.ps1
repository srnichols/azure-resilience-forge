#Requires -Version 7.4

<#
.SYNOPSIS
    A throw-away copy of the DR pipeline for tests, so a stage script never writes into the repository.

.DESCRIPTION
    The stage scripts find the repository root three folders above themselves and write to artifacts/drill-pipeline under it,
    and they default to the mock plug-in under tests/drill-pipeline. Copying the pipeline folder, the mock plug-in and its
    fixtures into a folder of the test's own gives the scripts a root of their own: nothing is written to the working
    tree and the tracked artifacts/drill-pipeline files are left alone. Dot-source this file in BeforeAll.
#>

function Initialize-PipelineSandbox {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$RepoRoot,
        [Parameter(Mandatory)] [string]$Destination
    )

    $scripts = Join-Path $Destination 'src' 'scripts'
    $null = New-Item -ItemType Directory -Path $scripts -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline') -Destination $scripts -Recurse

    $pipelineTests = Join-Path $Destination 'tests' 'drill-pipeline'
    $null = New-Item -ItemType Directory -Path $pipelineTests -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'tests' 'drill-pipeline' 'mock-plugin') -Destination $pipelineTests -Recurse
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'tests' 'drill-pipeline' 'fixtures') -Destination $pipelineTests -Recurse

    [pscustomobject]@{
        Root         = $Destination
        PipelineDir  = Join-Path $scripts 'dr-pipeline'
        ArtifactsDir = Join-Path $Destination 'artifacts' 'drill-pipeline'
        MockPlugin   = Join-Path $pipelineTests 'mock-plugin' 'Invoke-MockPlugin.ps1'
    }
}

function Add-StubPlugin {
    <#
    .SYNOPSIS
        Writes a plug-in dispatcher that returns the given result, under a name that is not the mock's.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Directory,
        [Parameter(Mandatory)] [hashtable]$Result,
        [Parameter()] [string]$Name = 'stub-plugin.ps1'
    )

    $null = New-Item -ItemType Directory -Path $Directory -Force
    $Result | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $Directory "$Name.json") -Encoding utf8
    $body = @'
param([string]$StageName)
Get-Content -LiteralPath (Join-Path $PSScriptRoot '__NAME__.json') -Raw | ConvertFrom-Json
'@
    Set-Content -LiteralPath (Join-Path $Directory $Name) -Value $body.Replace('__NAME__', $Name) -Encoding utf8
    Join-Path $Directory $Name
}

function New-PluginResult {
    <#
    .SYNOPSIS
        A schema-shaped plug-in result for a stage, with the data a test wants to vary.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Stage,
        [Parameter()] [hashtable]$Data = @{},
        [Parameter()] [string]$Status = 'success',
        [Parameter()] [string]$Evidence = ''
    )

    $result = [ordered]@{
        stage     = $Stage
        status    = $Status
        timestamp = '2026-10-24T00:00:00Z'
        data      = $Data
        scores    = [ordered]@{ dataHealth = 0.9; infraHealth = 0.9; recoveryHealth = 0.9; securityHealth = 0.9 }
    }
    if ($Evidence) { $result['evidence'] = $Evidence }
    $result
}
