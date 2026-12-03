#Requires -Version 7.4
#Requires -Modules Pester

# Get-StagePlan.ps1, the plan of the modules of every stage: what it prints, its exit codes, the scan stage that it takes
# from Get-ScanPlan.ps1 and the order in which it refuses. Everything is offline: the plan runs in this process or in a child with az blocked, and a fail-closed stand-in
# stops any call that reaches az.
# R54: one test file of 3,164 lines became StageOrchestrator.Tests.ps1 (the run of the modules), StageOrchestratorContext.Tests.ps1 (the context) and this file,
# as a pure move. The set-up that the three share is tests/stage-framework/mock-modules/lib/StageOrchestratorTestSetup.ps1; this file asks it for the part Plan.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Run -SetupPart Plan
}

AfterAll {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Teardown -SetupPart Plan
}

Describe 'Get-StagePlan.ps1: the plan of the modules of every stage' {
    BeforeAll {
        $script:PlanScript = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Get-StagePlan.ps1'
        $script:PlanScanScript = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Get-ScanPlan.ps1'
        $script:PlanStageTemplate = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules' 'catalog' 'stage-modules' 'protect' 'mock-complete.json'
        $script:PlanScanTemplate = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'stage-profile' 'catalog' 'scan-engines' 'defender-posture.json'
        $script:PlanUtf8 = [System.Text.UTF8Encoding]::new($false)
        $script:PlanVocabulary = $script:Fixture.vocabularies.planRow
        $script:PlanRowText = (@($script:PlanVocabulary.members) -join '|')

        $planRoot = Join-Path $TestDrive 'plan'
        # No -Force, as in the file-level BeforeAll: the resolver is loaded once for every test file of the run.
        Import-Module (Join-Path $script:LibRoot 'StageProfile.psm1')
        $script:PlanCatalog = Join-Path $planRoot 'catalog'
        $script:PlanModules = Join-Path $planRoot 'modules'
        $script:PlanProbeModules = Join-Path $planRoot 'probe-modules'
        $script:PlanEngines = Join-Path $planRoot 'engines'
        $script:PlanMarkers = Join-Path $planRoot 'markers'
        $script:PlanFiles = Join-Path $planRoot 'files'
        $script:PlanStub = Join-Path $planRoot 'stub'
        $script:PlanAzLog = Join-Path $planRoot 'az-calls.log'
        foreach ($folder in @($script:PlanCatalog, $script:PlanModules, $script:PlanProbeModules, $script:PlanEngines, $script:PlanMarkers, $script:PlanFiles, $script:PlanStub)) { $null = New-Item -ItemType Directory -Path $folder -Force }
        # An az that fails and says so: a plan that reached for Azure would leave a line in the log, and the canary below proves that the stub is the az that a
        # child process finds first.
        [System.IO.File]::WriteAllText((Join-Path $script:PlanStub 'az.cmd'), "@echo off`r`necho %* >> `"%PLAN_AZ_LOG%`"`r`nexit /b 99`r`n", [System.Text.Encoding]::ASCII)
        # On Linux and macOS the stub is a shell script that is executable, with LF line endings, in front of the real az that a runner has (the CI image installs one).
        if (-not $IsWindows) {
            $shellStub = Join-Path $script:PlanStub 'az'
            [System.IO.File]::WriteAllText($shellStub, "#!/bin/sh`necho `"`$@`" >> `"`$PLAN_AZ_LOG`"`nexit 99`n", [System.Text.UTF8Encoding]::new($false))
            [System.IO.File]::SetUnixFileMode($shellStub, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
        }

        function New-PlanStageDescriptor {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param(
                [Parameter(Mandatory)][string]$Id,
                [Parameter(Mandatory)][string]$Stage,
                [string]$Class = 'protection-posture',
                [string]$Maturity = 'ga',
                [string]$Tier = 'P1',
                [bool]$Native = $true,
                [bool]$Enabled = $true,
                [string]$Billing = 'none',
                [double]$Weight = 1
            )
            $descriptor = [System.IO.File]::ReadAllText($script:PlanStageTemplate) | ConvertFrom-Json -Depth 50
            $descriptor.id = $Id
            $descriptor.displayName = "Plan module $Id"
            $descriptor.tier = $Tier
            $descriptor.stage = $Stage
            $descriptor.class = $Class
            $descriptor.maturity = $Maturity
            $descriptor.native = $Native
            $descriptor.weight = $Weight
            foreach ($cellType in @($descriptor.defaults.byCellType.PSObject.Properties.Name)) {
                $descriptor.defaults.byCellType.$cellType = [pscustomobject]@{ enabled = $Enabled; mode = 'advisory'; required = $false }
            }
            $descriptor.billing = if ($Billing -ceq 'none') { [pscustomobject]@{ model = 'none'; unit = 'none'; notes = 'Nothing is billed' } } else { [pscustomobject]@{ model = $Billing; unit = 'GB restored'; notes = 'Metered by the restore' } }
            $folder = Join-Path $script:PlanCatalog 'stage-modules' $Stage
            $null = New-Item -ItemType Directory -Path $folder -Force
            [System.IO.File]::WriteAllText((Join-Path $folder "$Id.json"), (ConvertTo-ScanJson -InputObject $descriptor -Depth 50), $script:PlanUtf8)
        }

        function New-PlanScanDescriptor {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Id, [string]$Status = 'available', [string]$Priority = 'P2', [bool]$Enabled = $true, [string]$Billing = 'none')
            $descriptor = [System.IO.File]::ReadAllText($script:PlanScanTemplate) | ConvertFrom-Json -Depth 50
            $descriptor.id = $Id
            $descriptor.displayName = "Plan engine $Id"
            $descriptor.status = $Status
            $descriptor.priority = $Priority
            $descriptor.prerequisites = @()
            foreach ($cellType in @($descriptor.defaults.byCellType.PSObject.Properties.Name)) {
                $descriptor.defaults.byCellType.$cellType = [pscustomobject]@{ enabled = $Enabled; mode = 'advisory'; required = $false }
            }
            $descriptor.billing = if ($Billing -ceq 'none') { [pscustomobject]@{ model = 'none'; unit = 'none'; notes = 'Nothing is billed' } } else { [pscustomobject]@{ model = $Billing; unit = 'GB scanned'; notes = 'Metered by the scan' } }
            $descriptor | Add-Member -NotePropertyName implementation -NotePropertyValue ([pscustomobject]@{ script = "$Id.ps1" })
            $folder = Join-Path $script:PlanCatalog 'scan-engines'
            $null = New-Item -ItemType Directory -Path $folder -Force
            [System.IO.File]::WriteAllText((Join-Path $folder "$Id.json"), (ConvertTo-ScanJson -InputObject $descriptor -Depth 50), $script:PlanUtf8)
        }

        # The preflight of each kind of module. A marker line (a test double may break the contract that a preflight has no side effect) says that the
        # preflight was called, and the body writes a marker of its own: the plan must call the first for an enabled module and never the second.
        $script:PlanPreflight = @{
            ready    = 'return @([pscustomobject]@{ id = ''prereq-a''; ok = $true; kind = ''tool''; message = ''ready'' }, [pscustomobject]@{ id = ''prereq-b''; ok = $true; kind = ''customer-config''; message = ''configured''; remediation = ''nothing to do'' })'
            blocked  = 'return @([pscustomobject]@{ id = ''prereq-a''; ok = $true; kind = ''tool''; message = ''ready'' }, [pscustomobject]@{ id = ''target-vnet''; ok = $false; kind = ''customer-config''; message = ''no network''; remediation = ''create one'' }, [pscustomobject]@{ id = ''later-check''; ok = $false; kind = ''tool''; message = ''x'' })'
            throws   = 'throw ''the preflight failed'''
            late     = 'throw [ScanDeadlineExceeded]::new(''late'')'
            badrow   = 'return @([pscustomobject]@{ id = ''prereq-a''; ok = ''true''; kind = ''tool''; message = ''x'' })'
            provider = 'return [pscustomobject]@{ checks = @([pscustomobject]@{ id = ''vault-reachable''; state = ''pass'' }, [pscustomobject]@{ id = ''restore-role''; state = ''unavailable''; reason = ''the restore role is missing'' }) }'
            date     = 'return @([pscustomobject]@{ id = ''prereq-a''; ok = $true; kind = ''tool''; message = ''2026-11-04T10:00:00.1234567+05:45'' })'
            scontext = 'return @([pscustomobject]@{ id = ''scan-context''; ok = $true; kind = ''tool''; message = ($Context.SubscriptionId + ''|'' + $Context.Region + ''|'' + $Context.SourceCellRg + ''|'' + $Context.TwinRg + ''|'' + $Context.RunId + ''|'' + $Context.ArtifactsDir) })'
            context  = 'return @([pscustomobject]@{ id = ''stage-is-protect''; ok = ($Context.Stage -ceq ''protect''); kind = ''tool''; message = [string]$Context.Stage }, [pscustomobject]@{ id = ''cell-type''; ok = $true; kind = ''tool''; message = [string]$Context.CellType }, [pscustomobject]@{ id = ''run-parameters''; ok = $true; kind = ''tool''; message = ($Context.SubscriptionId + ''|'' + $Context.Region + ''|'' + $Context.SourceCellRg + ''|'' + $Context.TwinRg + ''|'' + $Context.RunId) }, [pscustomobject]@{ id = ''artifacts''; ok = $true; kind = ''tool''; message = [string]$Context.ArtifactsDir }, [pscustomobject]@{ id = ''manifest''; ok = $true; kind = ''tool''; message = (ConvertTo-Json -InputObject $Context.Manifest -Compress -Depth 5) }, [pscustomobject]@{ id = ''twin-network''; ok = $true; kind = ''tool''; message = [string]$Context.Twin.VnetId }, [pscustomobject]@{ id = ''context-shape''; ok = ($null -ne $Context.Twin -and $null -ne $Context.Restore -and $null -ne $Context.Extension -and @($Context.PriorResults).Count -eq 0 -and @($Context.RestoredRefs).Count -eq 0); kind = ''tool''; message = ''shape'' }, [pscustomobject]@{ id = ''deadline-ahead''; ok = ($Context.DeadlineUtc -gt [datetime]::UtcNow -and $Context.DeadlineUtc -lt [datetime]::UtcNow.AddMinutes(16)); kind = ''tool''; message = ''deadline'' })'
        }
        function Write-PlanModule {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Kind, [string]$MarkerDir = '')
            $null = New-Item -ItemType Directory -Path $Folder -Force
            $preflight = $script:PlanPreflight[$Kind]
            $body = Get-ResultBody -Id $Id
            if ($MarkerDir.Length -gt 0) {
                $preflight = "[System.IO.File]::WriteAllText('$(Join-Path $MarkerDir 'pre-@@ID@@.txt')', 'ran')`n" + $preflight
                $body = "[System.IO.File]::WriteAllText('$(Join-Path $MarkerDir 'body-@@ID@@.txt')', 'ran')`n" + $body
            }
            Set-ModuleScript -Root $Folder -Id $Id -Body $body -PreflightBody $preflight
        }

        # The catalog: eleven modules of the stage protect (one with no script, two that are off by default, one that is not native), one provider of the stage
        # restore and six scan engines. The scripts of the plan runs carry markers; a second set, without markers, is run by the orchestrator in-process.
        $protect = @(
            @{ Id = 'p-ready'; Kind = 'ready' }, @{ Id = 'p-off'; Kind = 'ready'; Enabled = $false }, @{ Id = 'p-missing'; Kind = 'ready'; NoScript = $true }
            @{ Id = 'p-blocked'; Kind = 'blocked' }, @{ Id = 'p-throws'; Kind = 'throws' }, @{ Id = 'p-late'; Kind = 'late' }, @{ Id = 'p-badrow'; Kind = 'badrow' }
            @{ Id = 'p-planned'; Kind = 'ready'; Maturity = 'planned'; Tier = 'P4' }, @{ Id = 'p-cost'; Kind = 'ready'; Billing = 'episodic'; Tier = 'P2' }
            @{ Id = 'p-partner'; Kind = 'ready'; Native = $false; Enabled = $false }, @{ Id = 'p-context'; Kind = 'context' }
        )
        foreach ($module in $protect) {
            $arguments = @{ Id = $module.Id; Stage = 'protect' }
            foreach ($name in @('Maturity', 'Tier', 'Native', 'Enabled', 'Billing')) { if ($module.ContainsKey($name)) { $arguments[$name] = $module[$name] } }
            New-PlanStageDescriptor @arguments
            if (-not $module.ContainsKey('NoScript')) {
                Write-PlanModule -Folder (Join-Path $script:PlanModules 'protect') -Id $module.Id -Kind $module.Kind -MarkerDir $script:PlanMarkers
                Write-PlanModule -Folder $script:PlanProbeModules -Id $module.Id -Kind $module.Kind
            }
        }
        New-PlanStageDescriptor -Id 'r-provider' -Stage restore -Class 'restore-provider' -Tier 'P1'
        Write-PlanModule -Folder (Join-Path $script:PlanModules 'restore') -Id 'r-provider' -Kind 'provider' -MarkerDir $script:PlanMarkers
        New-PlanScanDescriptor -Id 's-ready'
        New-PlanScanDescriptor -Id 's-off' -Status 'planned' -Priority 'P4' -Enabled $false
        New-PlanScanDescriptor -Id 's-cost' -Priority 'P1' -Billing 'episodic'
        New-PlanScanDescriptor -Id 's-date'
        New-PlanScanDescriptor -Id 's-blocked'
        New-PlanScanDescriptor -Id 's-context'
        foreach ($engine in @(@('s-ready', 'ready'), @('s-off', 'ready'), @('s-cost', 'ready'), @('s-date', 'date'), @('s-blocked', 'blocked'), @('s-context', 'scontext'))) {
            Write-PlanModule -Folder $script:PlanEngines -Id $engine[0] -Kind $engine[1] -MarkerDir $script:PlanMarkers
        }

        function ConvertTo-PlanQuoted {
            param([Parameter(Mandatory)][string]$Text)
            "'" + $Text.Replace("'", "''") + "'"
        }
        function ConvertTo-PlanArgumentText {
            # The arguments as the text of a command: a name starts with a hyphen and is written bare, a list becomes 'a','b' and anything else is quoted.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Argument)
            $parts = foreach ($item in $Argument) {
                if ($item -is [System.Collections.IEnumerable] -and $item -isnot [string]) { (@($item) | ForEach-Object { ConvertTo-PlanQuoted -Text ([string]$_) }) -join ',' }
                elseif ($item -is [string] -and $item -cmatch '^-[A-Za-z]+$') { $item }
                else { ConvertTo-PlanQuoted -Text ([string]$item) }
            }
            $parts -join ' '
        }
        function ConvertTo-PlanParameter {
            # The flat list of a run ('-Name', value, '-Name', value) as the named parameters of a call. A value that is a list stays one value.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Argument)
            $parameters = [ordered]@{}
            for ($index = 0; $index -lt $Argument.Count; $index += 2) { $parameters[([string]$Argument[$index]).TrimStart('-')] = $Argument[$index + 1] }
            $parameters
        }
        function Invoke-PlanScript {
            # Runs the plan script and returns the exit code, what it printed, what it wrote to the error stream and the calls that reached az. By default it is
            # run in this process, which is quick: the exit code is the one that the script leaves in $LASTEXITCODE, as a caller that runs it with & sees it, the
            # error stream is the one of [Console], and AzCalls is empty because this process has the fail-closed az of the file. With -Child it is run in a
            # child process of the same pwsh with the failing az in front on PATH, and the calls that reached it are logged; an error that PowerShell raises
            # before the script runs (a parameter that does not bind) is then caught and written without the prefix that the script puts before its own refusals.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Argument, [string]$Script = $script:PlanScript, [switch]$Child)
            if (-not $Child) {
                $parameters = ConvertTo-PlanParameter -Argument $Argument
                $savedError = [Console]::Error
                $writer = [System.IO.StringWriter]::new()
                $global:LASTEXITCODE = 0
                [Console]::SetError($writer)
                try { $printed = @(& $Script @parameters) }
                finally { [Console]::SetError($savedError) }
                return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (@($printed) -join "`n"); Error = $writer.ToString(); AzCalls = @() }
            }
            $command = '$ErrorActionPreference = ''Stop''; try { & ' + (ConvertTo-PlanQuoted -Text $Script) + ' ' + (ConvertTo-PlanArgumentText -Argument $Argument) + ' } catch { [Console]::Error.WriteLine($_.Exception.Message); exit 2 }; exit $LASTEXITCODE'
            $errorPath = Join-Path $script:PlanFiles ('stderr-' + [guid]::NewGuid().ToString('N') + '.txt')
            if (Test-Path -LiteralPath $script:PlanAzLog) { Remove-Item -LiteralPath $script:PlanAzLog -Force }
            $savedPath = $env:PATH
            $savedLog = $env:PLAN_AZ_LOG
            try {
                $env:PATH = $script:PlanStub + [System.IO.Path]::PathSeparator + $env:PATH
                $env:PLAN_AZ_LOG = $script:PlanAzLog
                $output = & ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -NoProfile -NonInteractive -Command $command 2> $errorPath
                $code = $LASTEXITCODE
            }
            finally {
                $env:PATH = $savedPath
                if ($null -eq $savedLog) { Remove-Item -LiteralPath 'Env:\PLAN_AZ_LOG' -ErrorAction SilentlyContinue } else { $env:PLAN_AZ_LOG = $savedLog }
            }
            [pscustomobject]@{
                ExitCode = $code
                Output   = (@($output) -join "`n")
                Error    = $(if (Test-Path -LiteralPath $errorPath) { [System.IO.File]::ReadAllText($errorPath) } else { '' })
                AzCalls  = @($(if (Test-Path -LiteralPath $script:PlanAzLog) { [System.IO.File]::ReadAllLines($script:PlanAzLog) }))
            }
        }
        function Get-PlanJson {
            # The plan of the stages of the arguments as the parsed document, and the run it came from. -Format Json is added.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Argument, [switch]$Child)
            $run = Invoke-PlanScript -Argument (@('-Format', 'Json') + $Argument) -Child:$Child
            [pscustomobject]@{ Run = $run; Document = $(if ($run.Output.Length -gt 0 -and $run.Output.TrimStart().StartsWith('{')) { $run.Output | ConvertFrom-Json -Depth 20 } else { $null }) }
        }
        function Get-PlanRowById {
            param([Parameter(Mandatory)][object]$Document, [Parameter(Mandatory)][string]$Id)
            @($Document.rows | Where-Object { $_.id -ceq $Id })[0]
        }
        $script:PlanBaseParameter = [ordered]@{ CatalogRoot = $script:PlanCatalog; StageModuleRoot = $script:PlanModules; EngineRoot = $script:PlanEngines; ArtifactsDir = (Join-Path $script:PlanFiles 'artifacts') }
        $script:PlanBase = @('-CatalogRoot', $script:PlanCatalog, '-StageModuleRoot', $script:PlanModules, '-EngineRoot', $script:PlanEngines, '-ArtifactsDir', (Join-Path $script:PlanFiles 'artifacts'))
        function Get-PlanArgument {
            # The arguments of one run as a flat list: the base parameters, with the ones of -Override in place of the base ones of the same name, so that no
            # name is given twice (PowerShell would refuse that before the script ran, and a test of a refusal of the script must not pass on that refusal).
            param([hashtable]$Override = @{})
            $parameters = [ordered]@{}
            foreach ($key in $script:PlanBaseParameter.Keys) { $parameters[$key] = $script:PlanBaseParameter[$key] }
            foreach ($key in $Override.Keys) { $parameters[$key] = $Override[$key] }
            $list = [System.Collections.Generic.List[object]]::new()
            foreach ($key in $parameters.Keys) { $list.Add("-$key"); $list.Add($parameters[$key]) }
            , $list.ToArray()
        }
        function Write-PlanFile {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Text)
            $path = Join-Path $script:PlanFiles $Name
            [System.IO.File]::WriteAllText($path, $Text, $script:PlanUtf8)
            $path
        }
        function New-PlanSingleModule {
            # A catalog and a folder of module scripts of its own that hold the one module p-single of the stage protect: on by default and, as -Required says,
            # required in gate mode or advisory, with the preflight that the text gives. Returns the arguments of a plan run over them.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][bool]$Required, [Parameter(Mandatory)][string]$PreflightBody, [string]$DisabledCellType = '')
            $root = Join-Path $TestDrive ('single-' + [guid]::NewGuid().ToString('N'))
            $descriptorFolder = Join-Path $root 'catalog' 'stage-modules' 'protect'
            $moduleFolder = Join-Path $root 'modules' 'protect'
            foreach ($folder in @($descriptorFolder, $moduleFolder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
            $descriptor = [System.IO.File]::ReadAllText($script:PlanStageTemplate) | ConvertFrom-Json -Depth 50
            $descriptor.id = 'p-single'
            $descriptor.displayName = 'Plan module p-single'
            # -DisabledCellType names the one CELL type for which the descriptor leaves the module off by default.
            foreach ($cellType in @($descriptor.defaults.byCellType.PSObject.Properties.Name)) {
                $descriptor.defaults.byCellType.$cellType = [pscustomobject]@{ enabled = [bool](-not [string]::Equals($cellType, $DisabledCellType, [System.StringComparison]::Ordinal)); mode = $(if ($Required) { 'gate' } else { 'advisory' }); required = $Required }
            }
            [System.IO.File]::WriteAllText((Join-Path $descriptorFolder 'p-single.json'), (ConvertTo-ScanJson -InputObject $descriptor -Depth 50), $script:PlanUtf8)
            Set-ModuleScript -Root $moduleFolder -Id 'p-single' -Body (Get-ResultBody -Id 'p-single') -PreflightBody $PreflightBody
            @('-CatalogRoot', (Join-Path $root 'catalog'), '-StageModuleRoot', (Join-Path $root 'modules'), '-EngineRoot', $script:PlanEngines, '-ArtifactsDir', (Join-Path $script:PlanFiles 'artifacts'), '-Stage', @('protect'))
        }
    }

    BeforeEach {
        foreach ($marker in @(Get-ChildItem -LiteralPath $script:PlanMarkers -File)) { Remove-Item -LiteralPath $marker.FullName -Force }
    }

    It 'has a stub az that a child process finds first, and that fails and logs the call (the canary of every no-Azure check below)' {
        $canary = Write-PlanFile -Name 'canary.ps1' -Text "az account show`nexit `$LASTEXITCODE"
        $run = Invoke-PlanScript -Argument @() -Script $canary -Child
        $run.ExitCode | Should -Be 99
        @($run.AzCalls) | Should -HaveCount 1
        $run.AzCalls[0] | Should -Match 'account show'
    }

    It 'prints a plan of every stage, in the order of the stages, with the members of the plan row in the order of the plan, and runs no module body' {
        $plan = Get-PlanJson -Argument $script:PlanBase -Child
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        $document = $plan.Document
        ($document.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:PlanVocabulary.documentMembers) -join '|')
        $document.schemaVersion | Should -BeExactly '1.0'
        $document.cellType | Should -BeExactly 'validation-twin'
        (@($document.stages) -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stages) -join '|')
        $rows = @($document.rows)
        $rows.Count | Should -Be 18
        foreach ($row in $rows) { ($row.PSObject.Properties.Name -join '|') | Should -BeExactly $script:PlanRowText }
        # stage order first (the order of the eight stages), then id in ordinal order
        (@($rows | ForEach-Object { $_.stage + ':' + $_.id }) -join ',') | Should -BeExactly 'protect:p-badrow,protect:p-blocked,protect:p-context,protect:p-cost,protect:p-late,protect:p-missing,protect:p-off,protect:p-partner,protect:p-planned,protect:p-ready,protect:p-throws,restore:r-provider,scan:s-blocked,scan:s-context,scan:s-cost,scan:s-date,scan:s-off,scan:s-ready'
        @(Get-ChildItem -LiteralPath $script:PlanMarkers -File | Where-Object { $_.Name -like 'body-*' }) | Should -HaveCount 0 -Because 'no module body runs, only -Preflight'
        @($plan.Run.AzCalls) | Should -HaveCount 0 -Because 'the plan reads no Azure'
    }

    It 'assigns the reasons that the pinned surface lists, each of them in this catalog, and for a prerequisite that is not met the id of that prerequisite' {
        $plan = Get-PlanJson -Argument $script:PlanBase
        $assigned = @($script:PlanVocabulary.skipReasonsAssigned)
        $reasons = @($plan.Document.rows | Where-Object { $null -ne $_.skipReason } | ForEach-Object { [string]$_.skipReason } | Select-Object -Unique)
        foreach ($reason in $assigned) { $reasons | Should -Contain $reason -Because "the catalog holds a module that the plan skips as $reason" }
        $checkIds = @($plan.Document.rows | ForEach-Object { @($_.prerequisites | Where-Object { -not $_.ok } | ForEach-Object { [string]$_.id }) })
        foreach ($reason in @($reasons | Where-Object { $_ -cnotin $assigned })) { $checkIds | Should -Contain $reason -Because 'a reason that the plan does not assign itself is the id of a prerequisite that is not met' }
        (@($plan.Document.rows | Where-Object { $_.willRun } | ForEach-Object { $_.skipReason } | Where-Object { $null -ne $_ })) | Should -HaveCount 0
    }

    It 'lists the members of a prerequisite, the cost and the reasons as the pinned surface says, ' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        $ready = Get-PlanRowById -Document $plan.Document -Id 'p-ready'
        foreach ($check in @($ready.prerequisites)) { ($check.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:PlanVocabulary.prerequisiteMembers) -join '|') }
        ($ready.estimatedCost.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:PlanVocabulary.estimatedCostMembers) -join '|')
    }

    It 'says that a module that nothing stops will run: willRun true, no reason, the prerequisites that the preflight gave, in order' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        $ready = Get-PlanRowById -Document $plan.Document -Id 'p-ready'
        $ready.stage | Should -BeExactly 'protect'
        $ready.willRun | Should -BeTrue
        $ready.skipReason | Should -BeNullOrEmpty
        $ready.mode | Should -BeExactly 'advisory'
        $ready.required | Should -BeFalse
        $ready.maturity | Should -BeExactly 'ga'
        $ready.tier | Should -BeExactly 'P1'
        $ready.native | Should -BeTrue
        @($ready.prerequisites) | Should -HaveCount 2
        $ready.prerequisites[0].id | Should -BeExactly 'prereq-a'
        $ready.prerequisites[0].kind | Should -BeExactly 'tool'
        $ready.prerequisites[0].ok | Should -BeTrue
        $ready.prerequisites[0].message | Should -BeExactly 'ready'
        $ready.prerequisites[0].remediation | Should -BeNullOrEmpty
        $ready.prerequisites[1].id | Should -BeExactly 'prereq-b'
        $ready.prerequisites[1].remediation | Should -BeExactly 'nothing to do'
        $ready.estimatedCost.estimate | Should -BeExactly 'none'
        $ready.estimatedCost.model | Should -BeExactly 'none'
        Test-Path -LiteralPath (Join-Path $script:PlanMarkers 'pre-p-ready.txt') | Should -BeTrue -Because 'the preflight of an enabled module whose script is there is called'
        Test-Path -LiteralPath (Join-Path $script:PlanMarkers 'body-p-ready.txt') | Should -BeFalse
    }

    It 'says that a module that is switched off will not run (disabled), and calls neither its preflight nor its body' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        foreach ($id in @('p-off', 'p-partner')) {
            $row = Get-PlanRowById -Document $plan.Document -Id $id
            $row.willRun | Should -BeFalse -Because $id
            $row.skipReason | Should -BeExactly 'disabled'
            @($row.prerequisites) | Should -HaveCount 0
            Test-Path -LiteralPath (Join-Path $script:PlanMarkers "pre-$id.txt") | Should -BeFalse -Because "the preflight of $id must not be called"
            Test-Path -LiteralPath (Join-Path $script:PlanMarkers "body-$id.txt") | Should -BeFalse
        }
        (Get-PlanRowById -Document $plan.Document -Id 'p-partner').native | Should -BeFalse
    }

    It 'says that a module whose script is not there is not-implemented' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        $row = Get-PlanRowById -Document $plan.Document -Id 'p-missing'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'not-implemented'
        @($row.prerequisites) | Should -HaveCount 0
    }

    It 'says that a module whose preflight fails will not run, with the id of the first row that is not ok as the reason, and keeps every row that it can read' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        $row = Get-PlanRowById -Document $plan.Document -Id 'p-blocked'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'target-vnet'
        (@($row.prerequisites | ForEach-Object { $_.id + ':' + $_.ok }) -join ',') | Should -BeExactly 'prereq-a:True,target-vnet:False,later-check:False'
        $row.prerequisites[1].kind | Should -BeExactly 'customer-config'
        $row.prerequisites[1].message | Should -BeExactly 'no network'
        $row.prerequisites[1].remediation | Should -BeExactly 'create one'
        Test-Path -LiteralPath (Join-Path $script:PlanMarkers 'body-p-blocked.txt') | Should -BeFalse
    }

    It 'gives a preflight that throws, one that runs past its deadline and one that returns a row that is no row the reasons that the orchestrator gives: engine-error, timeout, engine-error' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        (Get-PlanRowById -Document $plan.Document -Id 'p-throws').skipReason | Should -BeExactly 'engine-error'
        (Get-PlanRowById -Document $plan.Document -Id 'p-late').skipReason | Should -BeExactly 'timeout'
        $bad = Get-PlanRowById -Document $plan.Document -Id 'p-badrow'
        $bad.skipReason | Should -BeExactly 'engine-error'
        @($bad.prerequisites) | Should -HaveCount 0 -Because 'a row that cannot be read is dropped'
        foreach ($id in @('p-throws', 'p-late', 'p-badrow')) { (Get-PlanRowById -Document $plan.Document -Id $id).willRun | Should -BeFalse }
    }

    It 'gives the same reason as Invoke-StageModules for the same module: not-implemented, the failing prerequisite, engine-error, timeout, engine-error' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        Reset-Work
        $rows = @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType validation-twin -Stage protect -CatalogRoot $script:PlanCatalog)
        $context = New-RunContext
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:PlanProbeModules -Profile $rows -Context $context
        foreach ($id in @('p-missing', 'p-blocked', 'p-throws', 'p-late', 'p-badrow')) {
            $result = $run.results | Where-Object { $_.module.id -ceq $id }
            $result.coverage.state | Should -BeExactly 'unavailable' -Because $id
            (Get-PlanRowById -Document $plan.Document -Id $id).skipReason | Should -BeExactly $result.coverage.reason -Because "the plan and the run say the same of $id"
        }
        $ran = $run.results | Where-Object { $_.module.id -ceq 'p-ready' }
        $ran.coverage.state | Should -BeExactly 'complete'
        (Get-PlanRowById -Document $plan.Document -Id 'p-ready').willRun | Should -BeTrue
    }

    It 'says what the descriptor says of maturity, tier, native and cost, and puts a module that bills anything at metered after run' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        $planned = Get-PlanRowById -Document $plan.Document -Id 'p-planned'
        $planned.maturity | Should -BeExactly 'planned'
        $planned.tier | Should -BeExactly 'P4'
        $planned.willRun | Should -BeTrue -Because 'a planned module that is on by default is run as long as its script is there; the maturity is only information'
        $cost = Get-PlanRowById -Document $plan.Document -Id 'p-cost'
        $cost.tier | Should -BeExactly 'P2'
        $cost.estimatedCost.model | Should -BeExactly 'episodic'
        $cost.estimatedCost.unit | Should -BeExactly 'GB restored'
        $cost.estimatedCost.notes | Should -BeExactly 'Metered by the restore'
        $cost.estimatedCost.estimate | Should -BeExactly 'metered after run'
    }

    It 'flattens the checks of a provider into prerequisites: a check that is pass is ok, one that is unavailable is not ok and carries its reason as the message, and the first one that is not ok is the reason' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('restore')))
        $plan.Run.ExitCode | Should -Be 0
        $row = Get-PlanRowById -Document $plan.Document -Id 'r-provider'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'restore-role'
        @($row.prerequisites) | Should -HaveCount 2
        $row.prerequisites[0].id | Should -BeExactly 'vault-reachable'
        $row.prerequisites[0].ok | Should -BeTrue
        $row.prerequisites[0].message | Should -BeNullOrEmpty
        $row.prerequisites[1].id | Should -BeExactly 'restore-role'
        $row.prerequisites[1].ok | Should -BeFalse
        $row.prerequisites[1].message | Should -BeExactly 'the restore role is missing'
        ($row.prerequisites[1].PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:PlanVocabulary.prerequisiteMembers) -join '|')
    }

    It 'takes the stage scan from Get-ScanPlan.ps1 -Format Json: its rows, member by member, with the maturity, the tier and native of the catalog added' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan')))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        $json = & $script:PlanScanScript -Format Json -CatalogPath (Join-Path $script:PlanCatalog 'scan-engines') -EngineRoot $script:PlanEngines -CellType validation-twin -ArtifactsDir $script:PlanBaseParameter['ArtifactsDir']
        $expected = (@($json) -join "`n") | ConvertFrom-Json -Depth 20
        $rows = @($plan.Document.rows)
        $rows.Count | Should -Be @($expected.rows).Count
        $rows.Count | Should -Be 6
        for ($index = 0; $index -lt $rows.Count; $index++) {
            $mine = $rows[$index]
            $theirs = $expected.rows[$index]
            foreach ($name in @('id', 'willRun', 'skipReason', 'mode', 'required', 'prerequisites', 'estimatedCost')) {
                (ConvertTo-Json -InputObject $mine.$name -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $theirs.$name -Depth 10 -Compress) -Because "$name of $($mine.id) must be the one of Get-ScanPlan.ps1"
            }
            $mine.stage | Should -BeExactly 'scan'
        }
        $byId = @{}
        foreach ($row in $rows) { $byId[[string]$row.id] = $row }
        $byId['s-ready'].willRun | Should -BeTrue
        $byId['s-ready'].maturity | Should -BeExactly 'ga'
        $byId['s-ready'].tier | Should -BeExactly 'P2'
        $byId['s-ready'].native | Should -BeTrue
        $byId['s-off'].willRun | Should -BeFalse
        $byId['s-off'].skipReason | Should -BeExactly 'disabled'
        $byId['s-off'].maturity | Should -BeExactly 'planned'
        $byId['s-off'].tier | Should -BeExactly 'P4'
        $byId['s-cost'].estimatedCost.estimate | Should -BeExactly 'metered after run'
        $byId['s-blocked'].willRun | Should -BeFalse
        $byId['s-blocked'].skipReason | Should -BeExactly 'target-vnet'
        @($plan.Document.requiredUnmet) | Should -HaveCount 0
    }

    It 'keeps what a scan module said exactly as the scan plan printed it, a text that looks like a date included (seven fractional digits and an offset, which ConvertFrom-Json would turn into local time)' {
        $plan = Invoke-PlanScript -Argument (@('-Format', 'Json') + $script:PlanBase + @('-Stage', @('scan')))
        $plan.ExitCode | Should -Be 0 -Because $plan.Error
        $plan.Output | Should -Match '"message":\s*"2026-11-04T10:00:00\.1234567\+05:45"' -Because 'ConvertFrom-Json would have read the text as a date and written it again in another form'
        $native = Invoke-PlanScript -Script $script:PlanScanScript -Argument @('-Format', 'Json', '-CatalogPath', (Join-Path $script:PlanCatalog 'scan-engines'), '-EngineRoot', $script:PlanEngines)
        $native.Output | Should -Match '"message":\s*"2026-11-04T10:00:00\.1234567\+05:45"'
    }

    It 'hands the scan stage only the run parameters that were given: none of the placeholders of the plan, and each given one unchanged' {
        $artifacts = $script:PlanBaseParameter['ArtifactsDir']
        $bare = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan')))
        $bare.Run.ExitCode | Should -Be 0 -Because $bare.Run.Error
        (Get-PlanRowById -Document $bare.Document -Id 's-context').prerequisites[0].message | Should -BeExactly "|||||$artifacts" -Because 'the scan plan keeps its own empty defaults for the parameters that nobody gave'
        $subscription = '33333333-4444-5555-6666-777777777777'
        $given = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan'), '-SubscriptionId', $subscription, '-Region', 'northeurope', '-SourceCellRg', 'rg-given-src', '-TwinRg', 'rg-given-twn', '-RunId', 'given-9'))
        $given.Run.ExitCode | Should -Be 0 -Because $given.Run.Error
        (Get-PlanRowById -Document $given.Document -Id 's-context').prerequisites[0].message | Should -BeExactly "$subscription|northeurope|rg-given-src|rg-given-twn|given-9|$artifacts"
    }

    It 'hands the scan stage the scan profile file and the engine root: a scan profile switches an engine off in the plan as it does in Get-ScanPlan.ps1' {
        $profileFile = Write-PlanFile -Name 'scan-profile.json' -Text '{"s-ready":{"enabled":false}}'
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan'), '-ScanProfilePath', $profileFile))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        $row = Get-PlanRowById -Document $plan.Document -Id 's-ready'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'disabled'
        $elsewhere = Get-PlanJson -Argument @('-CatalogRoot', $script:PlanCatalog, '-StageModuleRoot', $script:PlanModules, '-EngineRoot', (Join-Path $script:PlanFiles 'no-engines-here'), '-Stage', @('scan'))
        $elsewhere.Run.ExitCode | Should -Be 0 -Because $elsewhere.Run.Error
        (Get-PlanRowById -Document $elsewhere.Document -Id 's-ready').skipReason | Should -BeExactly 'not-implemented' -Because 'the engine root is the one of the caller'
    }

    It 'exits with 1 and lists the module when a required scan module fails its prerequisite, as Get-ScanPlan.ps1 does for the same profile' {
        $profileFile = Write-PlanFile -Name 'required-scan.json' -Text '{"s-blocked":{"enabled":true,"mode":"gate","required":true}}'
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan'), '-ScanProfilePath', $profileFile))
        $plan.Run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.requiredUnmet) -Because $plan.Run.Error
        (@($plan.Document.requiredUnmet) -join ',') | Should -BeExactly 's-blocked'
        (Get-PlanRowById -Document $plan.Document -Id 's-ready').willRun | Should -BeTrue -Because 'the plan is printed whole'
        $native = Invoke-PlanScript -Script $script:PlanScanScript -Argument @('-Format', 'Json', '-CatalogPath', (Join-Path $script:PlanCatalog 'scan-engines'), '-EngineRoot', $script:PlanEngines, '-ScanProfilePath', $profileFile)
        $native.ExitCode | Should -Be 1 -Because 'the exit code of the scan plan for the same profile'
    }

    It 'exits with 0 when no required module fails its prerequisite, and prints the plan first' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        $plan.Run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.planned)
        @($plan.Document.requiredUnmet) | Should -HaveCount 0
    }

    It 'exits with 1 and lists the module when a required module fails its prerequisite: <Label>' -ForEach @(
        @{ Label = 'a failing row'; Id = 'p-blocked'; Child = $true }
        @{ Label = 'a preflight that throws'; Id = 'p-throws'; Child = $false }
        @{ Label = 'a preflight that runs past its deadline'; Id = 'p-late'; Child = $false }
        @{ Label = 'a row that is no row'; Id = 'p-badrow'; Child = $false }
    ) {
        $profileFile = Write-PlanFile -Name "required-$Id.json" -Text ('{"' + $Id + '":{"enabled":true,"mode":"gate","required":true}}')
        $plan = Get-PlanJson -Child:$Child -Argument ($script:PlanBase + @('-Stage', @('protect'), '-StageProfilePath', $profileFile))
        $plan.Run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.requiredUnmet) -Because $plan.Run.Error
        (@($plan.Document.requiredUnmet) -join ',') | Should -BeExactly $Id
        (Get-PlanRowById -Document $plan.Document -Id $Id).required | Should -BeTrue
        (Get-PlanRowById -Document $plan.Document -Id 'p-ready').willRun | Should -BeTrue -Because 'the plan is printed whole, whatever the exit code'
    }

    It 'exits with 1 for a required provider whose check is unavailable, and with 0 for a required module that is switched off or has no script, because no prerequisite was checked for it' {
        $provider = Write-PlanFile -Name 'required-provider.json' -Text '{"r-provider":{"enabled":true,"mode":"gate","required":true}}'
        $unmet = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('restore'), '-StageProfilePath', $provider))
        $unmet.Run.ExitCode | Should -Be 1
        (@($unmet.Document.requiredUnmet) -join ',') | Should -BeExactly 'r-provider'
        $skipped = Write-PlanFile -Name 'required-skipped.json' -Text '{"p-off":{"enabled":false,"mode":"gate","required":true},"p-missing":{"enabled":true,"mode":"gate","required":true}}'
        $none = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect'), '-StageProfilePath', $skipped))
        $none.Run.ExitCode | Should -Be 0 -Because $none.Run.Error
        @($none.Document.requiredUnmet) | Should -HaveCount 0
        (Get-PlanRowById -Document $none.Document -Id 'p-off').skipReason | Should -BeExactly 'disabled'
        (Get-PlanRowById -Document $none.Document -Id 'p-missing').skipReason | Should -BeExactly 'not-implemented'
    }

    It 'exits with 0 for a module that its descriptor makes required and a profile file switches off, and with 1 for the same module when it is on and fails its prerequisite: no prerequisite was checked for the first' {
        $argument = New-PlanSingleModule -Required $true -PreflightBody $script:PlanPreflight['blocked']
        $on = Get-PlanJson -Argument $argument
        $on.Run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.requiredUnmet) -Because $on.Run.Error
        (@($on.Document.requiredUnmet) -join ',') | Should -BeExactly 'p-single'
        $offFile = Write-PlanFile -Name 'required-by-default-off.json' -Text '{"p-single":{"enabled":false}}'
        $off = Get-PlanJson -Argument ($argument + @('-StageProfilePath', $offFile))
        $row = Get-PlanRowById -Document $off.Document -Id 'p-single'
        $row.required | Should -BeTrue -Because 'a profile file that only switches the module off leaves the required flag of the descriptor'
        $row.mode | Should -BeExactly 'gate'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'disabled'
        $off.Run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.planned) -Because $off.Run.Error
        @($off.Document.requiredUnmet) | Should -HaveCount 0
    }

    It 'does not read a check id that ends with a line feed as a token: the reason is engine-error, and a required module sets the exit code' {
        $argument = New-PlanSingleModule -Required $true -PreflightBody 'return @([pscustomobject]@{ id = "prereq-a`n"; ok = $false; kind = ''tool''; message = ''x'' })'
        $plan = Get-PlanJson -Argument $argument
        $row = Get-PlanRowById -Document $plan.Document -Id 'p-single'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'engine-error' -Because 'a failing row whose id is no token cannot be the reason of anything'
        @($row.prerequisites) | Should -HaveCount 0 -Because 'a row that cannot be read is not listed'
        $plan.Run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.requiredUnmet) -Because $plan.Run.Error
        $control = New-PlanSingleModule -Required $true -PreflightBody 'return @([pscustomobject]@{ id = ''prereq-a''; ok = $false; kind = ''tool''; message = ''x'' })'
        (Get-PlanRowById -Document (Get-PlanJson -Argument $control).Document -Id 'p-single').skipReason | Should -BeExactly 'prereq-a' -Because 'the same row with a token id is the reason'
    }

    It 'does not read the state <State> of a provider check as a pass or as unavailable: the row cannot be read, the reason is engine-error and a required provider sets the exit code' -ForEach @(
        @{ State = 'PASS' }
        @{ State = 'Unavailable' }
        @{ State = 'passed' }
    ) {
        $argument = New-PlanSingleModule -Required $true -PreflightBody ('return [pscustomobject]@{ checks = @([pscustomobject]@{ id = ''vault-reachable''; state = ''' + $State + ''' }) }')
        $plan = Get-PlanJson -Argument $argument
        $row = Get-PlanRowById -Document $plan.Document -Id 'p-single'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'engine-error'
        $plan.Run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.requiredUnmet) -Because $plan.Run.Error
    }

    It 'resolves the profile of a stage other than scan for the CELL type that was given: a module that its descriptor leaves off for forensic is planned as disabled there and as running for validation-twin' {
        $argument = New-PlanSingleModule -Required $false -DisabledCellType 'forensic' -PreflightBody $script:PlanPreflight['ready']
        $forensic = Get-PlanJson -Argument ($argument + @('-CellType', 'forensic'))
        $forensic.Run.ExitCode | Should -Be 0 -Because $forensic.Run.Error
        $forensic.Document.cellType | Should -BeExactly 'forensic'
        $row = Get-PlanRowById -Document $forensic.Document -Id 'p-single'
        $row.willRun | Should -BeFalse
        $row.skipReason | Should -BeExactly 'disabled'
        (Get-PlanRowById -Document (Get-PlanJson -Argument $argument).Document -Id 'p-single').willRun | Should -BeTrue -Because 'the same catalog for the default CELL type, validation-twin, leaves the module on'
    }

    It 'exits with 0 for a module that fails its prerequisite when it is not required' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
        (Get-PlanRowById -Document $plan.Document -Id 'p-blocked').willRun | Should -BeFalse
        $plan.Run.ExitCode | Should -Be 0
    }

    It 'plans the stages that are asked for, in the order of the stages and not in the order of the call, each once, and says which stages it planned' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan', 'restore', 'scan')))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        (@($plan.Document.stages) -join ',') | Should -BeExactly 'restore,scan'
        (@($plan.Document.rows | ForEach-Object { $_.stage } | Select-Object -Unique) -join ',') | Should -BeExactly 'restore,scan'
        @($plan.Document.rows | Where-Object { $_.stage -ceq 'scan' }) | Should -HaveCount 6 -Because 'a stage that is named twice is planned once'
        $one = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan')))
        @($one.Document.stages) | Should -HaveCount 1 -Because 'a single stage is still a list in the document'
        $one.Run.Output | Should -Match '"stages":\s*\[\s*"scan"\s*\]'
    }

    It 'gives the preflight a context that New-StageContext built from the parameters of the plan, a manifest that it read, a deadline and no restored data, and reads no Azure' {
        $manifest = Write-PlanFile -Name 'manifest.json' -Text '{"spec":{"marker":"seen"}}'
        $artifacts = Join-Path $script:PlanFiles 'context-artifacts'
        $subscription = '22222222-3333-4444-5555-666666666666'
        $plan = Get-PlanJson -Child -Argument (@('-CatalogRoot', $script:PlanCatalog, '-StageModuleRoot', $script:PlanModules, '-EngineRoot', $script:PlanEngines, '-Stage', @('protect'), '-CellType', 'forensic', '-ManifestPath', $manifest, '-SubscriptionId', $subscription, '-Region', 'northeurope', '-SourceCellRg', 'rg-plan-src', '-TwinRg', 'rg-plan-twn', '-RunId', 'plan-7', '-ArtifactsDir', $artifacts))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        $context = Get-PlanRowById -Document $plan.Document -Id 'p-context'
        $context.willRun | Should -BeTrue -Because ((@($context.prerequisites | Where-Object { -not $_.ok } | ForEach-Object { $_.id }) -join ', '))
        $plan.Document.cellType | Should -BeExactly 'forensic'
        $messages = @{}
        foreach ($check in @($context.prerequisites)) { $messages[[string]$check.id] = [string]$check.message }
        $messages['stage-is-protect'] | Should -BeExactly 'protect'
        $messages['cell-type'] | Should -BeExactly 'forensic'
        $messages['run-parameters'] | Should -BeExactly "$subscription|northeurope|rg-plan-src|rg-plan-twn|plan-7"
        $messages['artifacts'] | Should -BeExactly $artifacts
        $messages['manifest'] | Should -BeExactly '{"spec":{"marker":"seen"}}'
        $messages['twin-network'] | Should -BeExactly "/subscriptions/$subscription/resourceGroups/rg-plan-twn/providers/Microsoft.Network/virtualNetworks/plan-placeholder" -Because 'the plan names a network of the twin group, so that New-StageContext reads no Azure'
        Test-Path -LiteralPath $artifacts | Should -BeFalse -Because 'the plan writes nothing and never creates the artifacts folder'
        @($plan.Run.AzCalls) | Should -HaveCount 0 -Because 'the twin lookup of Resolve-TwinContext would read Azure, so the plan gives it the network of the twin and it reads nothing'
    }

    It 'runs with the placeholders that make a valid context when the plan is given no run parameters, and gives the artifacts folder under artifacts/stage-framework/plan without creating it' {
        $expected = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot 'artifacts' 'stage-framework' 'plan'))
        $existed = Test-Path -LiteralPath $expected
        $plan = Get-PlanJson -Argument @('-CatalogRoot', $script:PlanCatalog, '-StageModuleRoot', $script:PlanModules, '-EngineRoot', $script:PlanEngines, '-Stage', @('protect'))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        $row = Get-PlanRowById -Document $plan.Document -Id 'p-context'
        $row.willRun | Should -BeTrue -Because ((@($row.prerequisites | Where-Object { -not $_.ok } | ForEach-Object { $_.id }) -join ', '))
        $messages = @{}
        foreach ($check in @($row.prerequisites)) { $messages[[string]$check.id] = [string]$check.message }
        $messages['artifacts'] | Should -BeExactly $expected
        $messages['manifest'] | Should -BeExactly '{}' -Because 'no manifest was given, so the document is the empty one'
        $messages['run-parameters'] | Should -BeExactly '00000000-0000-0000-0000-000000000000|plan|rg-plan-source|rg-plan-twin|plan'
        (Test-Path -LiteralPath $expected) | Should -Be $existed -Because 'the plan creates no folder'
    }

    It 'prints the same document twice, byte for byte: no timestamp, no run id of its own' {
        $first = Get-PlanJson -Argument $script:PlanBase
        $second = Get-PlanJson -Argument $script:PlanBase
        $first.Run.Output | Should -BeExactly $second.Run.Output
        $first.Run.Output.Length | Should -BeGreaterThan 500
    }

    It 'prints JSON for -Format Json and text for -Format Table: the table names every module, the plan row is not in it as JSON' {
        $json = Invoke-PlanScript -Argument (@('-Format', 'Json') + $script:PlanBase + @('-Stage', @('protect')))
        { $json.Output | ConvertFrom-Json -Depth 20 } | Should -Not -Throw
        $json.Output.TrimStart() | Should -Match '^\{'
        $table = Invoke-PlanScript -Argument (@('-Format', 'Table') + $script:PlanBase + @('-Stage', @('protect')))
        $table.ExitCode | Should -Be 0 -Because $table.Error
        { $table.Output | ConvertFrom-Json } | Should -Throw
        $table.Output | Should -Match "Stage plan for CELL type 'validation-twin'"
        ($table.Output -split "`n")[0] | Should -BeExactly "Stage plan for CELL type 'validation-twin' (stages: protect): 4 of 11 modules will run"
        foreach ($id in @('p-ready', 'p-off', 'p-missing', 'p-blocked')) { $table.Output | Should -Match ([regex]::Escape($id)) }
        $table.Output | Should -Match 'target-vnet'
        $table.Output | Should -Match 'not-implemented'
        $table.Output | Should -Match 'disabled'
        $default = Invoke-PlanScript -Argument ($script:PlanBase + @('-Stage', @('protect')))
        $default.Output | Should -BeExactly $table.Output -Because 'Table is the default format'
    }

    It 'prints one line for each module in the table, with the columns of the JSON row: mode, required and will run as yes or no, a dash when there is no skip reason, and the meter of a module that bills' {
        $profileFile = Write-PlanFile -Name 'required-ready-table.json' -Text '{"p-ready":{"enabled":true,"mode":"gate","required":true}}'
        $table = Invoke-PlanScript -Argument (@('-Format', 'Table') + $script:PlanBase + @('-Stage', @('protect'), '-StageProfilePath', $profileFile))
        $table.ExitCode | Should -Be 0 -Because $table.Error
        # Two spaces at least separate the columns (a column is as wide as its widest cell plus two), so a line splits into its seven cells on two spaces or more.
        $cells = @{}
        foreach ($line in @($table.Output -split "`r?`n" | Where-Object { $_ -match '^protect\s' })) {
            $parts = @($line.TrimEnd() -split '\s{2,}')
            $cells[$parts[1]] = $parts -join '|'
        }
        $cells.Count | Should -Be 11
        $cells['p-ready'] | Should -BeExactly 'protect|p-ready|gate|yes|yes|-|none'
        $cells['p-blocked'] | Should -BeExactly 'protect|p-blocked|advisory|no|no|target-vnet|none'
        $cells['p-off'] | Should -BeExactly 'protect|p-off|advisory|no|no|disabled|none'
        $cells['p-missing'] | Should -BeExactly 'protect|p-missing|advisory|no|no|not-implemented|none'
        $cells['p-cost'] | Should -BeExactly 'protect|p-cost|advisory|no|yes|-|metered after run (episodic, GB restored)'
    }

    It 'lists the required modules with an unmet prerequisite in the table, and still exits with 1' {
        $profileFile = Write-PlanFile -Name 'required-table.json' -Text '{"p-blocked":{"enabled":true,"mode":"gate","required":true}}'
        $table = Invoke-PlanScript -Argument (@('-Format', 'Table') + $script:PlanBase + @('-Stage', @('protect'), '-StageProfilePath', $profileFile))
        $table.ExitCode | Should -Be 1
        $table.Output | Should -Match 'Required modules with an unmet prerequisite: p-blocked'
        $table.Output | Should -Match 'Unmet prerequisites:'
        $table.Output | Should -Match 'Fix: create one'
    }

    It 'passes a warning of the resolver on once: a key within two edits of a module id is listed in warnings, whatever the number of stages that read it, and does not change the exit code' {
        $manifest = Write-PlanFile -Name 'typo-manifest.json' -Text '{"spec":{"modules":{"p-redy":{"enabled":true}}}}'
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-ManifestPath', $manifest))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        @($plan.Document.warnings) | Should -HaveCount 1 -Because 'seven stages read the manifest and all of them raise the same hint'
        $plan.Document.warnings[0] | Should -Match "did you mean 'p-ready'"
        $table = Invoke-PlanScript -Argument (@('-Format', 'Table') + $script:PlanBase + @('-ManifestPath', $manifest))
        $table.Output | Should -Match '(?m)^Warnings:\r?$'
        @($table.Output -split "`n" | Where-Object { $_ -match "did you mean 'p-ready'" }) | Should -HaveCount 1
    }

    It 'passes a warning of the scan plan on: a key of a scan profile within two edits of an engine id is listed in warnings' {
        $profileFile = Write-PlanFile -Name 'typo-scan-profile.json' -Text '{"s-redy":{"enabled":true}}'
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('scan'), '-ScanProfilePath', $profileFile))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        @($plan.Document.warnings).Count | Should -BeGreaterThan 0 -Because 'Get-ScanPlan.ps1 gives a hint for the key, and the plan carries it'
        $native = Invoke-PlanScript -Script $script:PlanScanScript -Argument @('-Format', 'Json', '-CatalogPath', (Join-Path $script:PlanCatalog 'scan-engines'), '-EngineRoot', $script:PlanEngines, '-ScanProfilePath', $profileFile)
        (@($plan.Document.warnings) -join '|') | Should -BeExactly (@(($native.Output | ConvertFrom-Json -Depth 20).warnings) -join '|')
    }

    It 'redacts what a preflight says, as the plan of the scan engines does: a bearer token in a message does not reach the plan' {
        $leak = 'Authorization: Bearer ' + ('abcdef', 'ghijkl', 'mnopqr' -join '.') + ' and password=' + 'hunter' + '2'
        $folder = Join-Path $script:PlanFiles 'leaky'
        $null = New-Item -ItemType Directory -Path $folder -Force
        New-PlanStageDescriptor -Id 'p-leaky' -Stage protect
        Set-ModuleScript -Root (Join-Path $script:PlanModules 'protect') -Id 'p-leaky' -Body (Get-ResultBody -Id 'p-leaky') -PreflightBody ('return @([pscustomobject]@{ id = ''prereq-a''; ok = $false; kind = ''tool''; message = ''' + $leak + '''; remediation = ''' + $leak + ''' })')
        try {
            $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('protect')))
            $row = Get-PlanRowById -Document $plan.Document -Id 'p-leaky'
            $row.skipReason | Should -BeExactly 'prereq-a'
            $plan.Run.Output | Should -Not -Match 'hunter'
            $plan.Run.Output | Should -Not -Match 'abcdef\.ghijkl'
            $row.prerequisites[0].message | Should -Match '<redacted>'
        }
        finally {
            Remove-Item -LiteralPath (Join-Path $script:PlanCatalog 'stage-modules' 'protect' 'p-leaky.json') -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath (Join-Path $script:PlanModules 'protect' 'p-leaky.ps1') -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses what it cannot plan with exit code 2 and a message of its own, and prints no plan: <Label>' -ForEach @(
        @{ Label = 'a stage that is not one of the eight'; Override = @{ Stage = @('recover') }; Message = 'Stage'; Child = $true }
        @{ Label = 'a stage in another letter case'; Override = @{ Stage = @('Protect') }; Message = 'Stage'; Child = $false }
        @{ Label = 'an empty list of stages, which would plan nothing and exit with 0'; Override = @{ Stage = @() }; Message = 'names no stage'; Child = $false }
        @{ Label = 'a stage with a soft hyphen after its name'; Override = @{ Stage = @(('protect' + [char]0x00AD)) }; Message = 'Stage'; Child = $false }
        @{ Label = 'a format that is neither Table nor Json'; Override = @{ Format = 'Xml' }; Message = 'Format'; Child = $false }
        @{ Label = 'a format in another letter case'; Override = @{ Format = 'json' }; Message = 'Format'; Child = $false }
        @{ Label = 'a CELL type that is not one of the five'; Override = @{ CellType = 'production' }; Message = 'CellType'; Child = $false }
        @{ Label = 'a CELL type in another letter case, by the sentence of the script and not the one of the context'; Override = @{ CellType = 'Validation-Twin' }; Message = 'The parameter CellType must be one of'; Child = $false }
        @{ Label = 'a catalog root that does not exist'; Override = @{ CatalogRoot = 'no-such-catalog-root' }; Message = 'atalog'; Child = $false }
        @{ Label = 'a catalog root that is blank'; Override = @{ CatalogRoot = '   ' }; Message = 'CatalogRoot'; Child = $false }
        @{ Label = 'a region that is no region'; Override = @{ Region = 'West Europe' }; Message = 'Region'; Child = $false }
        @{ Label = 'a subscription that is no GUID'; Override = @{ SubscriptionId = 'not-a-guid' }; Message = 'SubscriptionId'; Child = $false }
        @{ Label = 'a twin group that is the source group'; Override = @{ TwinRg = 'rg-plan-source' }; Message = 'TwinRg'; Child = $false }
        @{ Label = 'a run id that is too long'; Override = @{ RunId = ('a' * 41) }; Message = 'RunId'; Child = $false }
        @{ Label = 'a region that is no region, when only the stage scan is planned'; Override = @{ Stage = @('scan'); Region = 'West Europe' }; Message = 'Region'; Child = $false }
        @{ Label = 'a manifest file that is not there'; Override = @{ ManifestPath = 'no-such-manifest.json' }; Message = 'anifest'; Child = $false }
    ) {
        $merged = @{ Stage = @('protect') }
        foreach ($key in $Override.Keys) { $merged[$key] = $Override[$key] }
        $run = Invoke-PlanScript -Child:$Child -Argument (Get-PlanArgument -Override $merged)
        $run.ExitCode | Should -Be ([int]$script:PlanVocabulary.exitCodes.refused)
        $run.Output.Trim() | Should -BeNullOrEmpty -Because 'no plan is printed for a refusal'
        $run.Error | Should -Match '^Get-StagePlan\.ps1: ' -Because 'the message is the one that the script writes for a refusal, not one that PowerShell wrote before the script ran'
        $run.Error | Should -Match $Message
    }

    It 'refuses a profile file that names a module that no descriptor has, with exit code 2 and the message of the resolver' {
        $profileFile = Write-PlanFile -Name 'unknown-module.json' -Text '{"no-such-module":{"enabled":true,"mode":"gate"}}'
        $run = Invoke-PlanScript -Argument (Get-PlanArgument -Override @{ Stage = @('protect'); Format = 'Json'; StageProfilePath = $profileFile })
        $run.ExitCode | Should -Be 2
        $run.Error | Should -Match "^Get-StagePlan\.ps1: Unknown stage module 'no-such-module'"
        $run.Output.Trim() | Should -BeNullOrEmpty
    }

    It 'refuses a scan profile file that names an engine that no descriptor has, with exit code 2 and the message of the scan plan' {
        $profileFile = Write-PlanFile -Name 'unknown-engine.json' -Text '{"no-such-engine":{"enabled":true,"mode":"gate"}}'
        $run = Invoke-PlanScript -Argument (Get-PlanArgument -Override @{ Stage = @('scan'); Format = 'Json'; ScanProfilePath = $profileFile })
        $run.ExitCode | Should -Be 2
        $run.Error | Should -Match '^Get-StagePlan\.ps1: '
        $run.Error | Should -Match 'no-such-engine'
        $run.Output.Trim() | Should -BeNullOrEmpty
    }

    It 'refuses a profile file that is not JSON, with exit code 2 and no text of the file in the message' {
        $profileFile = Write-PlanFile -Name 'not-json.json' -Text 'this is not JSON: canary-text-42'
        $run = Invoke-PlanScript -Argument (Get-PlanArgument -Override @{ Stage = @('protect'); StageProfilePath = $profileFile })
        $run.ExitCode | Should -Be 2
        $run.Error | Should -Match '^Get-StagePlan\.ps1: '
        $run.Error | Should -Not -Match 'canary-text-42'
        $run.Output.Trim() | Should -BeNullOrEmpty
    }

    It 'takes the scripts of a stage from the folder of that stage under -StageModuleRoot, and a folder that is not there makes every enabled module not-implemented' {
        $plan = Get-PlanJson -Argument @('-CatalogRoot', $script:PlanCatalog, '-StageModuleRoot', (Join-Path $script:PlanFiles 'no-modules-here'), '-EngineRoot', $script:PlanEngines, '-Stage', @('protect'))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        (@($plan.Document.rows | Where-Object { $_.skipReason -ceq 'not-implemented' } | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'p-badrow,p-blocked,p-context,p-cost,p-late,p-missing,p-planned,p-ready,p-throws'
        @($plan.Document.rows | Where-Object { $_.willRun }) | Should -HaveCount 0
        @(Get-ChildItem -LiteralPath $script:PlanMarkers -File) | Should -HaveCount 0
    }

    It 'plans an empty stage as no rows, and lists the stage' {
        $plan = Get-PlanJson -Argument ($script:PlanBase + @('-Stage', @('deploy')))
        $plan.Run.ExitCode | Should -Be 0 -Because $plan.Run.Error
        @($plan.Document.rows) | Should -HaveCount 0
        (@($plan.Document.stages) -join ',') | Should -BeExactly 'deploy'
    }
}

Describe 'the plan script file' {
    BeforeAll {
        $script:PlanScriptFile = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Get-StagePlan.ps1'
        $script:PlanScriptTree = [System.Management.Automation.Language.Parser]::ParseFile($script:PlanScriptFile, [ref]$null, [ref]$null)
    }

    It 'passes the pattern scan of the harness' {
        { Assert-NoForbiddenPatterns -Path $script:PlanScriptFile } | Should -Not -Throw
    }

    It 'holds only ASCII characters' {
        @([System.IO.File]::ReadAllBytes($script:PlanScriptFile) | Where-Object { $_ -gt 127 }) | Should -HaveCount 0
    }

    It 'requires PowerShell 7.4, sets strict mode and stops on an error' {
        $text = [System.IO.File]::ReadAllText($script:PlanScriptFile)
        $text | Should -Match '(?m)^#Requires -Version 7\.4\s*$'
        $text | Should -Match '(?m)^Set-StrictMode -Version Latest\s*$'
        $text | Should -Match '(?m)^\$ErrorActionPreference = ''Stop''\s*$'
    }

    It 'starts no job, thread or process, runs nothing in parallel and writes nothing with Write-Host' {
        $banned = @('Start-Job', 'Start-ThreadJob', 'Start-Process', 'Invoke-Expression', 'Invoke-Command', 'Write-Host', 'Set-Content', 'Out-File', 'Add-Content', 'New-Item')
        $commands = @($script:PlanScriptTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $commands.Count | Should -BeGreaterThan 50 -Because 'a scan of a tree with no commands finds nothing and proves nothing'
        foreach ($command in $commands) {
            $name = $command.GetCommandName()
            if ($null -ne $name) { $name | Should -Not -BeIn $banned }
            foreach ($element in @($command.CommandElements)) {
                if ($element -is [System.Management.Automation.Language.CommandParameterAst]) { $element.ParameterName | Should -Not -BeExactly 'Parallel' }
            }
        }
    }

    It 'has no door to Azure of its own: no az, no REST or Graph call, no query function of the scan modules' {
        $banned = @('az', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Invoke-ScanAzRest', 'Invoke-ScanAzGraph', 'Invoke-ScanLogQuery', 'Get-AzAccessToken', 'Connect-AzAccount')
        $commands = @($script:PlanScriptTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $commands.Count | Should -BeGreaterThan 50 -Because 'a scan of a tree with no commands finds nothing and proves nothing'
        foreach ($command in $commands) {
            $name = $command.GetCommandName()
            if ($null -ne $name) { $name | Should -Not -BeIn $banned }
        }
    }

    It 'imports its libraries without -Force, so a mock in another module scope survives' {
        $imports = @($script:PlanScriptTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Import-Module' }, $true))
        $imports.Count | Should -BeGreaterThan 2
        foreach ($import in $imports) {
            @($import.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'Force' }) | Should -HaveCount 0
        }
    }

    It 'takes the scan stage from Get-ScanPlan.ps1 and never calls Resolve-ScanProfile or Invoke-ScanEngines itself' {
        $text = [System.IO.File]::ReadAllText($script:PlanScriptFile)
        $text | Should -Match 'Get-ScanPlan\.ps1'
        foreach ($command in @($script:PlanScriptTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $command.GetCommandName() | Should -Not -BeIn @('Resolve-ScanProfile', 'Invoke-ScanEngines', 'Get-ScanCatalog')
        }
    }

    It 'calls the module scripts only with -Preflight, and no other script than Get-ScanPlan.ps1 at all' {
        # The scripts that the plan runs are run with the call operator on a variable: the one of a module script (always with the switch Preflight) and the one
        # of Get-ScanPlan.ps1 (never with it).
        $calls = @($script:PlanScriptTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand }, $true))
        $names = @($calls | ForEach-Object { $_.CommandElements[0].VariablePath.UserPath.ToLowerInvariant() } | Sort-Object -Unique)
        ($names -join ',') | Should -BeExactly 'modulepath,scanplanpath'
        foreach ($call in @($calls | Where-Object { $_.CommandElements[0].VariablePath.UserPath -ieq 'modulePath' })) {
            @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'Preflight' }) | Should -HaveCount 1 -Because $call.Extent.Text
        }
        foreach ($call in @($calls | Where-Object { $_.CommandElements[0].VariablePath.UserPath -ieq 'scanPlanPath' })) {
            @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'Preflight' }) | Should -HaveCount 0
        }
    }
}
