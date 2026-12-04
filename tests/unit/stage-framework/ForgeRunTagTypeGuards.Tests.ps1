#Requires -Version 7.4
#Requires -Modules Pester

# One type guard for each class: ForgeRunTag.psm1 in one process, after a script that defined one of its two classes first.
# What it guards: the module defines the exception classes ContainerMetadataNameInvalid and OrchestratedRunIdError. A class that Add-Type made stays until the
# process ends, and a guard of the form if (-not ('Name' -as [type])) vouches for the one name it checks. With one guard in front of a block of two classes, a
# process in which another script had defined the first class alone skipped the whole block, the second class never existed, and Assert-OrchestratedRunId threw a
# RuntimeException ("Unable to find type") where its callers expect the typed error. The whole unit tree runs in one process in CI, so the load order of two files
# decides whether the defect shows.
# Each scenario runs in a child pwsh behind the offline guard (the test asserts that its recording az stub saw no call), because a type cannot be taken out of a
# process again: the module alone, and a stand-in that defines one class alone first, then the module. Add-Type of a text that it has compiled before is a silent
# no-op (the same text twice raises no error, one more space does), so a guard that is missing shows only when another script defined the class with a text of its
# own. The stand-ins are therefore the class text of the module and one more comment line, and each scenario asserts that the original text is refused next to them.
# The parent process imports no module, so there is nothing to give back; every file is written under $TestDrive.

BeforeDiscovery {
    $script:ModuleCase = @(
        @{ Scenario = 'module-alone'; Title = 'the module is the only script that defines its classes'; Step = @('module') }
        @{ Scenario = 'metadata-module'; Title = 'a stand-in defines ContainerMetadataNameInvalid first and the module follows'; Step = @('standin-metadata', 'module') }
        @{ Scenario = 'orchestrated-module'; Title = 'a stand-in defines OrchestratedRunIdError first and the module follows'; Step = @('standin-orchestrated', 'module') }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' '_common.ps1')
    $script:ModulePath = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ForgeRunTag.psm1'))

    # The failures of each step go into the report, so that a test fails with the message of the step and not with a missing report.
    $script:ChildTemplate = @'
$ErrorActionPreference = 'Stop'
$steps = @('__STEPS__' -split ',')
$modulePath = '__MODULE__'
$work = '__WORK__'
$errors = [System.Collections.Generic.List[string]]::new()
$premise = [System.Collections.Generic.List[string]]::new()

function Get-FirstLine {
    param($Exception)
    ($Exception.Message -split "`r?`n")[0]
}

function Get-Caught {
    param([scriptblock]$Script)
    try { $null = & $Script; $null } catch { $_ }
}

function Get-Shown {
    param($Caught)
    if ($null -eq $Caught) { return $null }
    $exception = $Caught.Exception
    [ordered]@{
        type    = $exception.GetType().Name
        id      = $Caught.FullyQualifiedErrorId
        reason  = $(if ($exception.PSObject.Properties['Reason']) { $exception.Reason } else { $null })
        key     = $(if ($exception.PSObject.Properties['Key']) { $exception.Key } else { $null })
        message = Get-FirstLine -Exception $exception
    }
}

function Get-TypeState {
    [ordered]@{
        metadata     = [bool]('ContainerMetadataNameInvalid' -as [type])
        orchestrated = [bool]('OrchestratedRunIdError' -as [type])
    }
}

$classOf = @{ 'standin-metadata' = 'ContainerMetadataNameInvalid'; 'standin-orchestrated' = 'OrchestratedRunIdError' }
foreach ($step in $steps) {
    try {
        switch ($step) {
            'module' { Import-Module $modulePath -ErrorAction Stop }
            default {
                $name = $classOf[$step]
                Add-Type -TypeDefinition ([System.IO.File]::ReadAllText((Join-Path $work ($name + '.standin.cs'))))
                $premise.Add($(try { Add-Type -TypeDefinition ([System.IO.File]::ReadAllText((Join-Path $work ($name + '.original.cs')))); 'accepted' } catch { 'refused' }))
            }
        }
    }
    catch { $errors.Add(('load {0}: {1}: {2}' -f $step, $_.Exception.GetType().Name, (Get-FirstLine -Exception $_.Exception))) }
}

$report = [ordered]@{
    loadErrors       = @($errors)
    premise          = @($premise)
    types            = Get-TypeState
    orchestratedBad  = Get-Shown (Get-Caught { Assert-OrchestratedRunId -RunId 'not-a-drill-id' })
    orchestratedGood = $(try { Assert-OrchestratedRunId -RunId 'dr-20261107-0a1b2c3d' } catch { 'threw: ' + $_.Exception.GetType().Name })
    nameBad          = Get-Shown (Get-Caught { Assert-ContainerMetadataName -Name 'bad-name' })
    unknownKey       = Get-Shown (Get-Caught { ConvertTo-ContainerMetadata -RunTag @{ 'not-a-run-tag' = 'x' } })
}

$report['reloadError'] = $null
try { Import-Module $modulePath -Force -ErrorAction Stop }
catch { $report['reloadError'] = '{0}: {1}' -f $_.Exception.GetType().Name, (Get-FirstLine -Exception $_.Exception) }
$report['typesAfterReload'] = Get-TypeState
$report['orchestratedBadAfterReload'] = Get-Shown (Get-Caught { Assert-OrchestratedRunId -RunId 'not-a-drill-id' })

$report | ConvertTo-Json -Compress -Depth 5
'@

    function Get-ClassSource {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)

        $text = [System.IO.File]::ReadAllText($Path)
        $start = [regex]::Match($text, '(?m)^public class ' + [regex]::Escape($Name) + '\b')
        if (-not $start.Success) { throw "The file $Path has no line that starts with 'public class $Name'." }
        $depth = 0
        for ($index = $start.Index; $index -lt $text.Length; $index++) {
            if ($text[$index] -eq '{') { $depth++ }
            elseif ($text[$index] -eq '}') {
                $depth--
                if ($depth -eq 0) { return $text.Substring($start.Index, $index - $start.Index + 1) }
            }
        }
        throw "The class $Name in $Path has no closing brace."
    }

    function Invoke-TypeGuardChild {
        [CmdletBinding()]
        [OutputType([hashtable])]
        param([Parameter(Mandatory)][string]$Scenario, [Parameter(Mandatory)][string[]]$Step)

        $work = Join-Path $TestDrive $Scenario
        $null = New-Item -ItemType Directory -Path $work -Force
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        foreach ($name in 'ContainerMetadataNameInvalid', 'OrchestratedRunIdError') {
            $original = Get-ClassSource -Path $script:ModulePath -Name $name
            [System.IO.File]::WriteAllText((Join-Path $work ($name + '.original.cs')), $original + "`n", $utf8)
            [System.IO.File]::WriteAllText((Join-Path $work ($name + '.standin.cs')), $original + "`n// a definition with a text of its own`n", $utf8)
        }
        $path = Join-Path $work 'child.ps1'
        $text = $script:ChildTemplate.Replace('__STEPS__', ($Step -join ',')).Replace('__MODULE__', $script:ModulePath.Replace("'", "''")).Replace('__WORK__', $work.Replace("'", "''"))
        [System.IO.File]::WriteAllText($path, $text, $utf8)
        $run = Invoke-OfflineHarness -Script $path -WorkingDirectory $TestDrive -TimeoutSeconds 300
        $json = @($run.Output | Where-Object { $_ -like '{*' }) | Select-Object -Last 1
        if (-not $json) { throw "The child printed no report (exit code $($run.ExitCode)). Output: $(@($run.Output) -join ' | ') Error: $(@($run.ErrorOutput) -join ' | ')" }
        $report = $json | ConvertFrom-Json -AsHashtable
        $report['exitCode'] = $run.ExitCode
        $report['azCalls'] = @($run.AzCalls)
        $report
    }
}

Describe 'ForgeRunTag.psm1 in one process, when <Title>' -ForEach $script:ModuleCase {

    BeforeAll {
        $script:Child = Invoke-TypeGuardChild -Scenario $Scenario -Step $Step
    }

    It 'loads without an error and reaches no Azure' {
        @($script:Child['loadErrors']) | Should -HaveCount 0
        $script:Child['exitCode'] | Should -Be 0
        @($script:Child['azCalls']) | Should -HaveCount 0
    }

    It 'did not accept the original class text next to a stand-in, where the scenario has one (the premise of the stand-in scenarios)' {
        @($script:Child['premise']) | Should -Not -Contain 'accepted' -Because 'an Add-Type of a text that was compiled before is a no-op, so the stand-in would prove nothing'
    }

    It 'has both classes, ContainerMetadataNameInvalid and OrchestratedRunIdError' {
        $script:Child['types']['metadata'] | Should -BeTrue
        $script:Child['types']['orchestrated'] | Should -BeTrue -Because 'the guard of one class must not hide the other class of the module'
    }

    It 'throws the typed OrchestratedRunIdError from Assert-OrchestratedRunId for a bad id and returns a good one' {
        $bad = $script:Child['orchestratedBad']
        $bad | Should -Not -BeNullOrEmpty
        $bad['type'] | Should -BeExactly 'OrchestratedRunIdError' -Because "the child saw $($bad['id']): $($bad['message'])"
        $bad['id'] | Should -BeExactly 'OrchestratedRunIdError'
        $script:Child['orchestratedGood'] | Should -BeExactly 'dr-20261107-0a1b2c3d'
    }

    It 'throws the typed ContainerMetadataNameInvalid with its Reason and Key from the functions that the module exports' {
        $name = $script:Child['nameBad']
        $name['type'] | Should -BeExactly 'ContainerMetadataNameInvalid'
        $name['id'] | Should -BeExactly 'ContainerMetadataNameInvalid'
        $name['reason'] | Should -BeExactly 'invalid-name'
        $name['key'] | Should -BeExactly 'bad-name'
        $key = $script:Child['unknownKey']
        $key['type'] | Should -BeExactly 'ContainerMetadataNameInvalid'
        $key['reason'] | Should -BeExactly 'unknown-key'
        $key['key'] | Should -BeExactly 'not-a-run-tag'
    }

    It 'can be loaded a second time (with -Force) and keeps both classes' {
        $script:Child['reloadError'] | Should -BeNullOrEmpty
        $script:Child['typesAfterReload']['metadata'] | Should -BeTrue
        $script:Child['typesAfterReload']['orchestrated'] | Should -BeTrue
        $script:Child['orchestratedBadAfterReload']['type'] | Should -BeExactly 'OrchestratedRunIdError'
    }
}
