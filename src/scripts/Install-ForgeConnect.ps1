<#
.SYNOPSIS
    Applies or verifies an explicitly reviewed Forge Connect install plan.

.DESCRIPTION
    This is an operator-time action, not a stage module or a command run automatically by a drill plan or test.
    Use -PlanPath with -WhatIf first. WhatIf lists the plan steps and runs none of them. An apply requires
    -ApprovedPlanSha256 to equal the SHA-256 of the reviewed plan bytes. -VerifyOnly reads the current host and control
    state and makes no change.

    The command accepts no secret, vault credential, passphrase, Security PIN, registration token or configuration file
    on the command line. A plan carries only non-secret options. Live host installation and verification have not been
    validated.

.PARAMETER PlanPath
    The reviewed install plan that New-ConnectInstallPlan wrote.

.PARAMETER ApprovedPlanSha256
    The 64-character SHA-256 of the reviewed plan bytes. It is required before apply.

.PARAMETER VerifyOnly
    Return the ConnectVerificationReport without applying a step.

.PARAMETER RunsOn
    Run steps for control, host or all. Steps for the other side are deferred.

.EXAMPLE
    .\Install-ForgeConnect.ps1 -PlanPath .\install-plan.json -WhatIf

.EXAMPLE
    .\Install-ForgeConnect.ps1 -PlanPath .\install-plan.json -ApprovedPlanSha256 <sha256> -RunsOn control

.EXAMPLE
    .\Install-ForgeConnect.ps1 -PlanPath .\install-plan.json -VerifyOnly
#>

#Requires -Modules Az.Accounts, Az.ConnectedMachine
#Requires -Version 7.4

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'Plan')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Plan')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$PlanPath,

    [Parameter(ParameterSetName = 'Plan')]
    [ValidatePattern('^[0-9a-fA-F]{64}\z', Options = 'None')]
    [string]$ApprovedPlanSha256,

    [Parameter(ParameterSetName = 'Plan')]
    [switch]$VerifyOnly,

    [Parameter(ParameterSetName = 'Plan')]
    [ValidateSet('control', 'host', 'all', IgnoreCase = $false)]
    [string]$RunsOn = 'all'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-ForgeConnectPlanMode {
    <#
    .SYNOPSIS
        Runs the reviewed-plan surface through ConnectInstall.psm1.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [string]$PlanPath,

        [string]$ApprovedPlanSha256,

        [switch]$VerifyOnly,

        [ValidateSet('control', 'host', 'all', IgnoreCase = $false)]
        [string]$RunsOn = 'all'
    )

    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'dr-pipeline' -AdditionalChildPath 'lib', 'ConnectInstall.psm1') -ErrorAction Stop
    if ($VerifyOnly) { return Test-ConnectInstall -PlanPath $PlanPath }

    $plan = @{ PlanPath = $PlanPath; RunsOn = $RunsOn }
    if (-not [string]::IsNullOrEmpty($ApprovedPlanSha256)) { $plan['ApprovedPlanSha256'] = $ApprovedPlanSha256 }
    if ($WhatIfPreference) {
        $null = $PSCmdlet.ShouldProcess($PlanPath, 'Apply the reviewed install plan')
        return Invoke-ConnectInstall @plan -WhatIf
    }
    if ($ConfirmPreference -ceq 'None') { return Invoke-ConnectInstall @plan -Confirm:$false }
    Invoke-ConnectInstall @plan
}

Invoke-ForgeConnectPlanMode -PlanPath $PlanPath -ApprovedPlanSha256 $ApprovedPlanSha256 -VerifyOnly:$VerifyOnly -RunsOn $RunsOn
