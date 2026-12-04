#Requires -Version 7.4

# The client of the state-machine reference provider (tests only; suite v2): the one module of that provider that reads the clock and waits, so that the suite can
# replace both. The clock member of the scenario names this file and its two commands: the suite imports the module plainly (no -Force, so its mocks stay), mocks Get-RefNow and
# Start-RefSleep with ONE fake clock that moves only when the provider sleeps, and the provider then waits for a job that takes minutes in no time at all.
#
# A mock of a command of a module holds only for the calls that the module itself makes: the provider script never calls Get-RefNow or Start-RefSleep, it calls the two exported commands, which do.
# Get-RefInstant is the clock of the provider (the moment of a request), Wait-RefJob reads a job until it ends and stops at the deadline of the context or at its own budget.

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop

function Get-RefNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function Start-RefSleep {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It only waits: it changes no state.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Seconds)

    Start-Sleep -Seconds $Seconds
}

function Get-RefInstant {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    Get-RefNow
}

function Wait-RefJob {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$JobUri,
        [int]$PollSeconds = 30,
        [int]$BudgetSeconds = 3600
    )

    $until = (Get-RefNow).AddSeconds($BudgetSeconds)
    $deadline = $Context.DeadlineUtc
    while ($true) {
        $job = Invoke-ScanAzRest -Context $Context -Uri $JobUri
        $state = [string]$job.properties.state
        if ($state -ceq 'Succeeded') { return $job }
        if ($state -ceq 'Failed' -or $state -ceq 'Cancelled') { throw [System.InvalidOperationException]::new("The job ended as $state.") }
        $now = Get-RefNow
        if ($now -ge $until) { throw [System.TimeoutException]::new("The job did not end within $BudgetSeconds seconds.") }
        if ($null -ne $deadline -and $now -ge ([datetime]$deadline).ToUniversalTime()) { throw [System.TimeoutException]::new('The deadline of the call passed while the job ran.') }
        Start-RefSleep -Seconds $PollSeconds
    }
}

Export-ModuleMember -Function Get-RefInstant, Wait-RefJob
