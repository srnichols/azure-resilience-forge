<#
.SYNOPSIS
    Host-side, read-only discovery for Forge Connect: what this machine can say about itself, with no Azure sign-in.

.DESCRIPTION
    Reads this machine and writes its half of the discovery report as JSON (ConnectDiscoveryReport 2.0, scope host, partial for the reason
    customer-config). It needs no Az module and makes no Azure call, so a host that cannot sign in to Azure still produces its half. The file is
    what the Forge Connect stage module takes through options.hostReportPath, and what Merge-ConnectDiscoveryReport merges with the Azure half.

    The script reads and never changes: the operating system and the hypervisor, the Azure Arc agent (azcmagent show and azcmagent check, the only
    two commands of the agent that it runs), the MARS and MABS services, Microsoft Defender for Endpoint, and the volumes, shares and exports that
    the host can ingest from. A probe that cannot answer is a check that is unavailable in the report, never a failure of the script. It needs
    PowerShell 7.4 and the folder src/scripts/dr-pipeline/lib of this repository next to it.

.PARAMETER OutputPath
    Path of the host report, a .json file. Defaults to ./host-discovery-report.json.

.EXAMPLE
    .\Get-ForgeHostDiscovery.ps1
    .\Get-ForgeHostDiscovery.ps1 -OutputPath "C:\Reports\host-discovery.json" -WhatIf
#>

#Requires -Version 7.4

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('(?i)\.json\z')]
    [string]$OutputPath = (Join-Path $PWD 'host-discovery-report.json')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'dr-pipeline' 'lib' 'ConnectDiscovery.psm1') -ErrorAction Stop

Write-Verbose '=== Forge Connect host discovery ==='
Write-Verbose "Output: $OutputPath"
Write-Verbose 'Mode:   READ-ONLY, no Azure call'

$report = Invoke-ConnectDiscovery -SkipAzureSide
$reportJson = $report | ConvertTo-Json -Depth 10
if ($PSCmdlet.ShouldProcess($OutputPath, 'Write host discovery report')) {
    $reportJson | Set-Content -LiteralPath $OutputPath -Encoding UTF8
    Write-Verbose "Host report saved to: $OutputPath"
}
