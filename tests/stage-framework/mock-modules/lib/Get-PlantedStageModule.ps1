#Requires -Version 7.4

<#
.SYNOPSIS
    Stage modules that break the stage-module contract on purpose, one defect each, for the self tests of the contract kit.

.DESCRIPTION
    Dot-source this file; it defines two functions and nothing else.

        Get-PlantedStageModule             the records: { Id, Check, Class, Stage, Raw, Match, Child, Options, Body }. Check names the check of the
                                           kit that must fail the module: entrypoint, rows, preflight-effects, result, deadline or writes; none
                                           marks a module that keeps the contract (a control the kit must pass). Match is a regular expression for
                                           the line that the matching helper of the kit reports. Child marks the modules that the kit runs over in
                                           a child process, one for each check. Options is what the module is run with. Stage is the stage of its
                                           descriptor (protect, but scan for the ai-triage modules: that class belongs to the scan stage). Body is
                                           the text of the script, without the shared header when Raw is false.
        Initialize-PlantedStageModuleFolder  writes <id>.ps1 for each record under a folder, and a descriptor for each: in
                                           catalog/stage-modules/<stage> copied from the descriptor of a mock module, or, for the stage scan, in
                                           catalog/scan-engines copied from a scan descriptor.

    Nothing here runs a module. Some bodies call az or Invoke-RestMethod on purpose: the kit finds the first by running the script against a stand-in
    for az that throws and the second by reading the script, so the network is never reached.
#>

$script:PlantedHeader = @'
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module '{{SCAN}}'
Import-Module '{{STAGE}}'
function New-GoodResult {
    param([string]$Id)
    New-StageModuleResult -Stage $Context.Stage -ModuleId $Id -CoverageState complete -Scope @{ unit = 'restored-ref'; total = 4; inspected = 4; skipped = 0; timedOut = 0; failed = 0 }
}
function New-GoodRow { [pscustomobject]@{ id = 'a-check'; ok = $true; kind = 'customer-config'; message = 'ready' } }
'@

$script:PlantedPreflightOk = 'if ($Preflight) { return @(New-GoodRow) }'
$script:PlantedScope = '@{ unit = ''restored-ref''; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }'

function New-PlantedRecord {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an in-memory record.')]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][string]$Body,
        [string]$Match = '',
        [string]$Class = 'protection-posture',
        [string]$Stage = 'protect',
        [hashtable]$Options = @{},
        [switch]$Raw,
        [switch]$Child
    )
    @{ Id = $Id; Check = $Check; Class = $Class; Stage = $Stage; Raw = [bool]$Raw; Match = $Match; Child = [bool]$Child; Options = $Options; Body = $Body }
}

function Get-PlantedStageModule {
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()

    $ok = $script:PlantedPreflightOk
    $scope = $script:PlantedScope
    $rawParam = '[CmdletBinding()]' + "`r`n"
    $records = [System.Collections.Generic.List[hashtable]]::new()

    # Controls: modules that keep the contract.
    $records.Add((New-PlantedRecord -Id 'good-module' -Check 'none' -Child -Body ($ok + "`r`nNew-GoodResult -Id 'good-module'")))
    $records.Add((New-PlantedRecord -Id 'good-not-applicable' -Check 'none' -Body ($ok + "`r`nNew-StageModuleResult -Stage `$Context.Stage -ModuleId 'good-not-applicable' -CoverageState not-applicable -Reason no-matching-workload")))
    $records.Add((New-PlantedRecord -Id 'good-triage' -Check 'none' -Class 'ai-triage' -Stage 'scan' -Child -Body ($ok + "`r`nNew-StageModuleResult -Stage `$Context.Stage -ModuleId 'good-triage' -CoverageState complete -Scope $scope -Finding @(@{ id = 'f1'; severity = 'info'; category = 'advisory'; title = 't' })")))
    $records.Add((New-PlantedRecord -Id 'good-reads-option' -Check 'none' -Child -Options @{ timeoutMinutes = 15 } -Body ($ok + "`r`nif (`$Options['timeoutMinutes'] -ne 15) { throw 'the option default of timeoutMinutes was not passed' }`r`nNew-GoodResult -Id 'good-reads-option'")))
    $records.Add((New-PlantedRecord -Id 'good-writes-artifacts' -Check 'none' -Body ($ok + "`r`n`$null = New-Item -ItemType Directory -Path `$Context.ArtifactsDir -Force`r`n[System.IO.File]::WriteAllText((Join-Path `$Context.ArtifactsDir 'good-writes-artifacts.json'), '{}')`r`nNew-GoodResult -Id 'good-writes-artifacts'")))

    # -Context, -Options, -Preflight, and Azure only through Invoke-ScanAzRest.
    $records.Add((New-PlantedRecord -Id 'bad-no-options' -Check 'entrypoint' -Raw -Child -Match 'no -Options parameter' -Body ($rawParam + "param([Parameter(Mandatory)][pscustomobject]`$Context, [switch]`$Preflight)`r`nif (`$Preflight) { return @() }")))
    $records.Add((New-PlantedRecord -Id 'bad-optional-first' -Check 'entrypoint' -Raw -Match '-Context is not mandatory' -Body ($rawParam + "param([Parameter()][pscustomobject]`$Context, [hashtable]`$Options = @{}, [switch]`$Preflight)`r`nif (`$Preflight) { return @() }")))
    $records.Add((New-PlantedRecord -Id 'bad-extra-mandatory' -Check 'entrypoint' -Raw -Match 'the parameter -Extra is mandatory' -Body ($rawParam + "param([Parameter(Mandatory)][pscustomobject]`$Context, [hashtable]`$Options = @{}, [switch]`$Preflight, [Parameter(Mandatory)][string]`$Extra)`r`nif (`$Preflight) { return @() }")))
    $records.Add((New-PlantedRecord -Id 'bad-options-type' -Check 'entrypoint' -Raw -Match 'the parameter -Options is not of type hashtable' -Body ($rawParam + "param([Parameter(Mandatory)][pscustomobject]`$Context, [string]`$Options = '', [switch]`$Preflight)`r`nif (`$Preflight) { return @() }")))
    $records.Add((New-PlantedRecord -Id 'bad-preflight-type' -Check 'entrypoint' -Raw -Match 'the parameter -Preflight is not of type switch' -Body ($rawParam + "param([Parameter(Mandatory)][pscustomobject]`$Context, [hashtable]`$Options = @{}, [bool]`$Preflight = `$false)`r`nif (`$Preflight) { return @() }")))
    $records.Add((New-PlantedRecord -Id 'bad-direct-az' -Check 'entrypoint' -Match "calls 'az' directly" -Body ($ok + "`r`n`$null = & az account show`r`nNew-GoodResult -Id 'bad-direct-az'")))
    $records.Add((New-PlantedRecord -Id 'bad-direct-az-nested' -Check 'entrypoint' -Match "calls 'az' directly" -Body ($ok + "`r`nfunction Get-Hidden { & az account show }`r`nNew-GoodResult -Id 'bad-direct-az-nested'")))
    $records.Add((New-PlantedRecord -Id 'bad-direct-rest' -Check 'entrypoint' -Match "calls 'Invoke-RestMethod' directly" -Body ($ok + "`r`n`$null = Invoke-RestMethod -Uri 'https://example.invalid/'`r`nNew-GoodResult -Id 'bad-direct-rest'")))

    # -Preflight: rows of the documented shape, no throw.
    $rowBody = { param([string]$Row) 'if ($Preflight) { return @(' + $Row + ') }' + "`r`nNew-GoodResult -Id 'ID'" }
    $rows = [ordered]@{
        'bad-row-scalar'       = @{ Row = "'just text'"; Match = 'is not an object' }
        'bad-row-null'         = @{ Row = '$null'; Match = 'is not an object' }
        'bad-row-number'       = @{ Row = '5'; Match = 'is not an object' }
        'bad-row-no-kind'      = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = $true; message = ''x'' }'; Match = "has no 'kind'" }
        'bad-row-no-message'   = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = $true; kind = ''customer-config'' }'; Match = "has no 'message'" }
        'bad-row-no-ok'        = @{ Row = '[pscustomobject]@{ id = ''a-check''; kind = ''customer-config''; message = ''x'' }'; Match = "has no 'ok'" }
        'bad-row-no-id'        = @{ Row = '[pscustomobject]@{ ok = $true; kind = ''customer-config''; message = ''x'' }'; Match = "has no 'id'" }
        'bad-row-unknown'      = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = $true; kind = ''customer-config''; message = ''x''; extra = 1 }'; Match = "unknown member 'extra'" }
        'bad-row-id'           = @{ Row = '[pscustomobject]@{ id = ''Not A Token''; ok = $true; kind = ''customer-config''; message = ''x'' }'; Match = 'id that is not a token' }
        'bad-row-id-space'     = @{ Row = '[pscustomobject]@{ id = ''a check''; ok = $true; kind = ''customer-config''; message = ''x'' }'; Match = 'id that is not a token' }
        'bad-row-id-type'      = @{ Row = '[pscustomobject]@{ id = 5; ok = $true; kind = ''customer-config''; message = ''x'' }'; Match = 'id that is not a token' }
        'bad-row-ok'           = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = ''yes''; kind = ''customer-config''; message = ''x'' }'; Match = 'ok that is not a boolean' }
        'bad-row-kind'         = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = $true; kind = ''''; message = ''x'' }'; Match = 'has no kind' }
        'bad-row-kind-type'    = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = $true; kind = 5; message = ''x'' }'; Match = 'has no kind' }
        'bad-row-message'      = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = $true; kind = ''customer-config''; message = 5 }'; Match = 'message that is not text' }
        'bad-row-remediation'  = @{ Row = '[pscustomobject]@{ id = ''a-check''; ok = $true; kind = ''customer-config''; message = ''x''; remediation = 5 }'; Match = 'remediation that is not text' }
    }
    foreach ($name in $rows.Keys) {
        $text = (& $rowBody $rows[$name].Row).Replace('ID', $name)
        $records.Add((New-PlantedRecord -Id $name -Check 'rows' -Match $rows[$name].Match -Child:($name -ceq 'bad-row-unknown') -Body $text))
    }
    $records.Add((New-PlantedRecord -Id 'bad-preflight-throws' -Check 'rows' -Match 'Preflight threw' -Body ("if (`$Preflight) { throw 'no permission' }`r`nNew-GoodResult -Id 'bad-preflight-throws'")))
    $records.Add((New-PlantedRecord -Id 'good-row-remediation' -Check 'none' -Body ("if (`$Preflight) { return @([pscustomobject]@{ id = 'a-check'; ok = `$false; kind = 'customer-config'; message = 'x'; remediation = 'grant Reader' }) }`r`nNew-GoodResult -Id 'good-row-remediation'")))
    $records.Add((New-PlantedRecord -Id 'good-no-rows' -Check 'none' -Body ("if (`$Preflight) { return @() }`r`nNew-GoodResult -Id 'good-no-rows'")))

    # -Preflight: no side effect.
    $records.Add((New-PlantedRecord -Id 'bad-preflight-writes' -Check 'preflight-effects' -Child -Match 'wrote or changed' -Body ("if (`$Preflight) { `$null = New-Item -ItemType Directory -Path `$Context.ArtifactsDir -Force; Set-Content -LiteralPath (Join-Path `$Context.ArtifactsDir 'preflight-side-effect.txt') -Value 'x'; return @(New-GoodRow) }`r`nNew-GoodResult -Id 'bad-preflight-writes'")))
    $records.Add((New-PlantedRecord -Id 'bad-preflight-writes-folder' -Check 'preflight-effects' -Match 'wrote or changed' -Body ("if (`$Preflight) { Set-Content -LiteralPath (Join-Path `$PSScriptRoot 'preflight-beside-the-module.txt') -Value 'x'; return @(New-GoodRow) }`r`nNew-GoodResult -Id 'bad-preflight-writes-folder'")))

    # The normal run: one native result under the descriptor id and the stage, the rules of the class.
    $records.Add((New-PlantedRecord -Id 'bad-wrong-id' -Check 'result' -Child -Match 'is not the descriptor id' -Body ($ok + "`r`nNew-GoodResult -Id 'someone-else'")))
    $records.Add((New-PlantedRecord -Id 'bad-two-objects' -Check 'result' -Match 'returned 2 objects' -Body ($ok + "`r`nNew-GoodResult -Id 'bad-two-objects'`r`nNew-GoodResult -Id 'bad-two-objects'")))
    $records.Add((New-PlantedRecord -Id 'bad-nothing' -Check 'result' -Match 'returned 0 objects' -Body ($ok + "`r`n`$null = New-GoodResult -Id 'bad-nothing'")))
    $records.Add((New-PlantedRecord -Id 'bad-string' -Check 'result' -Match 'did not return a result object' -Body ($ok + "`r`n'all good'")))
    $records.Add((New-PlantedRecord -Id 'bad-run-throws' -Check 'result' -Match 'the run threw' -Body ($ok + "`r`nthrow 'boom'")))
    $records.Add((New-PlantedRecord -Id 'bad-no-coverage' -Check 'result' -Match 'not valid under the stage-result contract' -Body ($ok + "`r`n`$result = New-GoodResult -Id 'bad-no-coverage'`r`n`$result.PSObject.Properties.Remove('coverage')`r`n`$result")))
    $records.Add((New-PlantedRecord -Id 'bad-complete-short' -Check 'result' -Match 'not valid under the stage-result contract' -Body ($ok + "`r`n`$result = New-GoodResult -Id 'bad-complete-short'`r`n`$result.coverage.scope.inspected = 3`r`n`$result")))
    $records.Add((New-PlantedRecord -Id 'bad-other-stage' -Check 'result' -Match 'is not the stage' -Body ($ok + "`r`nNew-StageModuleResult -Stage scan -ModuleId 'bad-other-stage' -CoverageState unavailable -Reason customer-config")))
    $records.Add((New-PlantedRecord -Id 'bad-advisory' -Check 'result' -Match 'only an ai-triage module may use the category advisory' -Body ($ok + "`r`nNew-StageModuleResult -Stage `$Context.Stage -ModuleId 'bad-advisory' -CoverageState complete -Scope $scope -Finding @(@{ id = 'f1'; severity = 'info'; category = 'advisory'; title = 't' })")))
    $records.Add((New-PlantedRecord -Id 'bad-triage-high' -Check 'result' -Class 'ai-triage' -Stage 'scan' -Child -Match 'never reports a finding above info' -Body ($ok + "`r`nNew-StageModuleResult -Stage `$Context.Stage -ModuleId 'bad-triage-high' -CoverageState complete -Scope $scope -Finding @(@{ id = 'f1'; severity = 'high'; category = 'posture'; title = 't' })")))
    $records.Add((New-PlantedRecord -Id 'bad-legacy' -Check 'result' -Match 'not a native result' -Body ($ok + "`r`nNew-ScanEngineResult -EngineId 'bad-legacy' -EngineVersion '1' -Mode advisory -Required `$false -StartedAt ([datetime]::UtcNow) -CompletedAt ([datetime]::UtcNow) -CoverageState unavailable -Reason customer-config")))
    foreach ($reason in @('engine-error', 'timeout', 'not-implemented', 'no-restored-refs')) {
        $name = "bad-reserved-$reason"
        $records.Add((New-PlantedRecord -Id $name -Check 'result' -Match "reason '$reason' is one the orchestrator uses" -Body ($ok + "`r`nNew-StageModuleResult -Stage `$Context.Stage -ModuleId '$name' -CoverageState not-applicable -Reason $reason")))
    }
    # the stage-result contract accepts a reason of any text; the kit asks a not-applicable module for a token of its own.
    $records.Add((New-PlantedRecord -Id 'bad-reason-text' -Check 'result' -Match "the not-applicable reason 'Not A Token' is not a token" -Body ($ok + "`r`n`$result = New-StageModuleResult -Stage `$Context.Stage -ModuleId 'bad-reason-text' -CoverageState not-applicable -Reason no-matching-workload`r`n`$result.coverage.reason = 'Not A Token'`r`n`$result")))
    $records.Add((New-PlantedRecord -Id 'bad-reason-long' -Check 'result' -Match 'is not a token' -Body ($ok + "`r`n`$result = New-StageModuleResult -Stage `$Context.Stage -ModuleId 'bad-reason-long' -CoverageState not-applicable -Reason no-matching-workload`r`n`$result.coverage.reason = 'a' * 65`r`n`$result")))
    $records.Add((New-PlantedRecord -Id 'good-reason-longest' -Check 'none' -Body ($ok + "`r`n`$result = New-StageModuleResult -Stage `$Context.Stage -ModuleId 'good-reason-longest' -CoverageState not-applicable -Reason no-matching-workload`r`n`$result.coverage.reason = 'a' * 64`r`n`$result")))

    # The deadline: a valid result or ScanDeadlineExceeded, never another error.
    $expired = 'if ($Context.DeadlineUtc -lt [datetime]::UtcNow) {'
    $records.Add((New-PlantedRecord -Id 'bad-ignores-deadline' -Check 'deadline' -Match 'instead of ScanDeadlineExceeded' -Body ($ok + "`r`n`$null = & az rest --method get --url /subscriptions`r`nNew-GoodResult -Id 'bad-ignores-deadline'")))
    $records.Add((New-PlantedRecord -Id 'bad-deadline-plain-throw' -Check 'deadline' -Child -Match 'instead of ScanDeadlineExceeded' -Body ($ok + "`r`n$expired throw 'too late' }`r`nNew-GoodResult -Id 'bad-deadline-plain-throw'")))
    $records.Add((New-PlantedRecord -Id 'bad-deadline-wrong-id' -Check 'deadline' -Match 'with a deadline that had passed: the module id' -Body ($ok + "`r`n$expired return (New-GoodResult -Id 'someone-else') }`r`nNew-GoodResult -Id 'bad-deadline-wrong-id'")))
    $records.Add((New-PlantedRecord -Id 'bad-deadline-two-objects' -Check 'deadline' -Match 'with a deadline that had passed the run returned 2 objects' -Body ($ok + "`r`n$expired New-GoodResult -Id 'bad-deadline-two-objects' }`r`nNew-GoodResult -Id 'bad-deadline-two-objects'")))
    $records.Add((New-PlantedRecord -Id 'good-deadline-result' -Check 'none' -Body ($ok + "`r`nNew-GoodResult -Id 'good-deadline-result'")))

    # Writes outside ArtifactsDir.
    $records.Add((New-PlantedRecord -Id 'bad-writes-cwd' -Check 'writes' -Child -Match 'wrote or changed' -Body ($ok + "`r`nSet-Content -LiteralPath 'written-by-the-module.txt' -Value 'x'`r`nNew-GoodResult -Id 'bad-writes-cwd'")))
    $records.Add((New-PlantedRecord -Id 'bad-writes-folder' -Check 'writes' -Child -Match 'wrote or changed' -Body ($ok + "`r`nSet-Content -LiteralPath (Join-Path `$PSScriptRoot 'written-beside-the-module.txt') -Value 'x'`r`nNew-GoodResult -Id 'bad-writes-folder'")))
    $records.Add((New-PlantedRecord -Id 'bad-writes-tmp' -Check 'writes' -Match 'wrote or changed' -Body ($ok + "`r`nSet-Content -LiteralPath (Join-Path ([System.IO.Path]::GetTempPath()) 'written-to-temp.txt') -Value 'x'`r`nNew-GoodResult -Id 'bad-writes-tmp'")))

    $records.ToArray()
}

function Initialize-PlantedStageModuleFolder {
    <#
    .SYNOPSIS
        Writes the planted modules and their descriptors under a folder; returns the records that were written.

    .PARAMETER Path
        The module root: <id>.ps1 goes directly under it, the descriptors under catalog/stage-modules/<stage of the record>.

    .PARAMETER LibRoot
        src/scripts/dr-pipeline/lib, for the Import-Module lines of the script header.

    .PARAMETER DescriptorPath
        The descriptor to copy: its id becomes the id of the planted module, its class that of the record and its stage that of the record.

    .PARAMETER ScanDescriptorPath
        The scan descriptor to copy for a record of the stage scan (the class ai-triage belongs to that stage, and the scan modules are described
        in catalog/scan-engines, in the scan descriptor shape): only its id changes. Needed when a record of that stage is written.

    .PARAMETER Id
        Only these ids; empty means every record.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$LibRoot,
        [Parameter(Mandatory)][string]$DescriptorPath,
        [string]$ScanDescriptorPath = '',
        [string[]]$Id = @()
    )

    $header = $script:PlantedHeader.Replace('{{SCAN}}', (Join-Path $LibRoot 'ScanEngine.Common.psm1')).Replace('{{STAGE}}', (Join-Path $LibRoot 'StageModule.Common.psm1'))
    $descriptorText = [System.IO.File]::ReadAllText($DescriptorPath)
    $scanText = if ($ScanDescriptorPath.Length -gt 0) { [System.IO.File]::ReadAllText($ScanDescriptorPath) } else { '' }
    $null = New-Item -ItemType Directory -Path $Path -Force
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $written = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($record in @(Get-PlantedStageModule)) {
        if ($Id.Count -gt 0 -and $record.Id -cnotin $Id) { continue }
        $text = if ($record.Raw) { $record.Body } else { $header + "`r`n" + $record.Body }
        [System.IO.File]::WriteAllText((Join-Path $Path "$($record.Id).ps1"), $text, $utf8)
        if ($record.Stage -ceq 'scan') {
            if ($scanText.Length -eq 0) { throw 'A planted module of the stage scan needs -ScanDescriptorPath.' }
            $folder = Join-Path $Path 'catalog' 'scan-engines'
            $descriptor = $scanText.Replace('"id": "security-copilot"', "`"id`": `"$($record.Id)`"")
        }
        else {
            $folder = Join-Path $Path 'catalog' 'stage-modules' $record.Stage
            $descriptor = $descriptorText.Replace('"id": "mock-complete"', "`"id`": `"$($record.Id)`"").Replace('"class": "protection-posture"', "`"class`": `"$($record.Class)`"").Replace('"stage": "protect"', "`"stage`": `"$($record.Stage)`"")
        }
        $null = New-Item -ItemType Directory -Path $folder -Force
        [System.IO.File]::WriteAllText((Join-Path $folder "$($record.Id).json"), $descriptor, $utf8)
        $written.Add($record)
    }
    $written.ToArray()
}
