#Requires -Version 7.4
#Requires -Modules Pester

# The plan scripts (Get-StagePlan.ps1, Get-ScanPlan.ps1, Get-ScenarioPlan.ps1) and Azure. With the placeholder subscription (the default, the all-zero GUID, or a value that is
# not a GUID) a plan starts no az, whatever a profile switches on, neither by the door of the modules nor by a module that calls az itself (no module of the shipped catalog can reach
# Azure; a module that is added later and that does not use az is not stopped, see AzureOffline.psm1). With a real
# subscription the preflights still reach it, which is the documented way to ask a plan for a read. Every run is a child process whose PATH has an az that counts its calls
# and fails in front, and whose AZURE_CONFIG_DIR is a new empty folder, so that a call that gets through is counted and finds no login.

Describe 'the plan scripts and Azure' {
    BeforeAll {
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:PipelineRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline'
        $script:StagePlan = Join-Path $script:PipelineRoot 'Get-StagePlan.ps1'
        $script:ScanPlan = Join-Path $script:PipelineRoot 'Get-ScanPlan.ps1'
        $script:ScenarioPlan = Join-Path $script:PipelineRoot 'Get-ScenarioPlan.ps1'
        $script:LibRoot = Join-Path $script:PipelineRoot 'lib'
        $script:CatalogRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog'
        $script:Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
        $script:ZeroGuid = '00000000-0000-0000-0000-000000000000'
        $script:RealGuid = '00000000-0000-0000-0000-000000000003'
        $script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
        $script:Work = Join-Path $TestDrive 'offline-plans'
        $script:Stub = Join-Path $script:Work 'stub'
        $null = New-Item -ItemType Directory -Path $script:Stub -Force

        # The az that a child finds first: it appends its arguments to the log that OFFLINE_PROBE_AZ_LOG names and fails with 99.
        [System.IO.File]::WriteAllText((Join-Path $script:Stub 'az.cmd'), "@echo off`r`necho %* >> `"%OFFLINE_PROBE_AZ_LOG%`"`r`nexit /b 99`r`n", [System.Text.Encoding]::ASCII)
        if (-not $IsWindows) {
            $shellStub = Join-Path $script:Stub 'az'
            [System.IO.File]::WriteAllText($shellStub, "#!/bin/sh`necho `"`$@`" >> `"`$OFFLINE_PROBE_AZ_LOG`"`nexit 99`n", $script:Utf8)
            [System.IO.File]::SetUnixFileMode($shellStub, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
        }

        function ConvertTo-QuotedText {
            param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
            "'" + $Text.Replace("'", "''") + "'"
        }

        function ConvertTo-ParameterText {
            # A hashtable of strings as the text of a hashtable literal, for the child script to splat.
            param([Parameter(Mandatory)][hashtable]$Parameter)
            '@{ ' + ((@($Parameter.Keys | Sort-Object) | ForEach-Object { '{0} = {1}' -f $_, (ConvertTo-QuotedText -Text ([string]$Parameter[$_])) }) -join '; ') + ' }'
        }

        function Set-OrRemoveEnvironmentValue {
            # A $null removes the variable: PowerShell hands $null to a string parameter of a .NET method as '', which would leave a defined, empty variable behind.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It sets a variable of this process and nothing else.')]
            param([Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
            if ($null -eq $Value) { [System.Environment]::SetEnvironmentVariable($Name, [NullString]::Value) }
            else { [System.Environment]::SetEnvironmentVariable($Name, [string]$Value) }
        }

        function Invoke-OfflineChild {
            # Runs the text of a script in a child process of the same pwsh. The counting az is first on its PATH and AZURE_CONFIG_DIR is a new empty folder.
            # Returns the exit code, the output, the error stream and the calls that reached the counting az.
            param([Parameter(Mandatory)][string]$ScriptText, [hashtable]$ExtraEnvironment = @{})
            $id = [guid]::NewGuid().ToString('N')
            $scriptPath = Join-Path $script:Work "child-$id.ps1"
            $azLog = Join-Path $script:Work "az-$id.log"
            $errorPath = Join-Path $script:Work "error-$id.txt"
            $config = Join-Path $script:Work "config-$id"
            $null = New-Item -ItemType Directory -Path $config -Force
            [System.IO.File]::WriteAllText($scriptPath, $ScriptText, $script:Utf8)
            $wanted = [ordered]@{ AZURE_CONFIG_DIR = $config; OFFLINE_PROBE_AZ_LOG = $azLog }
            foreach ($key in $ExtraEnvironment.Keys) { $wanted[[string]$key] = [string]$ExtraEnvironment[$key] }
            $saved = [ordered]@{ PATH = [System.Environment]::GetEnvironmentVariable('PATH') }
            foreach ($key in $wanted.Keys) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key) }
            try {
                Set-OrRemoveEnvironmentValue -Name 'PATH' -Value ($script:Stub + [System.IO.Path]::PathSeparator + $saved['PATH'])
                foreach ($key in $wanted.Keys) { Set-OrRemoveEnvironmentValue -Name $key -Value $wanted[$key] }
                $output = & $script:Pwsh -NoProfile -NonInteractive -File $scriptPath 2> $errorPath
                $code = $LASTEXITCODE
            }
            finally {
                foreach ($key in $saved.Keys) { Set-OrRemoveEnvironmentValue -Name $key -Value $saved[$key] }
            }
            [pscustomobject]@{
                ExitCode = $code
                Output   = (@($output) -join "`n")
                Error    = $(if (Test-Path -LiteralPath $errorPath) { [System.IO.File]::ReadAllText($errorPath) } else { '' })
                AzCalls  = @($(if (Test-Path -LiteralPath $azLog) { [System.IO.File]::ReadAllLines($azLog) }))
                Config   = $config
            }
        }

        function Invoke-PlanRun {
            # Runs the plan scripts of -Run, one after the other, in one child process. A run is @{ Key; Script; Parameter }. Returns the child and, for every key, what the
            # run printed, its exit code and the environment (PATH, AZURE_CONFIG_DIR, FORGE_AZURE_OFFLINE) before and after it.
            param([Parameter(Mandatory)][hashtable[]]$Run, [hashtable]$ExtraEnvironment = @{})
            $summary = Join-Path $script:Work ('summary-' + [guid]::NewGuid().ToString('N') + '.json')
            $items = foreach ($entry in $Run) {
                '@{{ Key = {0}; Script = {1}; Parameter = {2} }}' -f (ConvertTo-QuotedText -Text $entry.Key), (ConvertTo-QuotedText -Text $entry.Script), (ConvertTo-ParameterText -Parameter $entry.Parameter)
            }
            $text = @(
                '$ErrorActionPreference = ''Stop'''
                'function Get-State { [ordered]@{ path = [string]$env:PATH; config = [string]$env:AZURE_CONFIG_DIR; configSet = (Test-Path -LiteralPath ''Env:\AZURE_CONFIG_DIR''); offline = [string]$env:FORGE_AZURE_OFFLINE } }'
                '$runs = @('
                ($items -join "`n")
                ')'
                '$results = [ordered]@{}'
                'foreach ($run in $runs) {'
                '    $parameter = $run.Parameter'
                '    $before = Get-State'
                '    $global:LASTEXITCODE = 0'
                '    $printed = @(& $run.Script @parameter)'
                '    $code = $LASTEXITCODE'
                '    $results[$run.Key] = [ordered]@{ exit = $code; output = ($printed -join "`n"); before = $before; after = (Get-State) }'
                '}'
                ('[System.IO.File]::WriteAllText({0}, ($results | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))' -f (ConvertTo-QuotedText -Text $summary))
            ) -join "`n"
            $child = Invoke-OfflineChild -ScriptText $text -ExtraEnvironment $ExtraEnvironment
            $result = if (Test-Path -LiteralPath $summary) { [System.IO.File]::ReadAllText($summary) | ConvertFrom-Json -Depth 20 } else { $null }
            [pscustomobject]@{ Child = $child; Result = $result }
        }

        function Write-AllOnProfile {
            # A profile that switches on every descriptor of the folders. Each module gets the options that it requires and, where its schema has a place for one, the id of a vault,
            # so that its preflight goes as far as it can with the placeholder subscription. A required option that this function has no value for is an error.
            param([Parameter(Mandatory)][string[]]$DescriptorFolder, [Parameter(Mandatory)][string]$Path)
            $vault = "/subscriptions/$($script:ZeroGuid)/resourceGroups/rg-plan-source/providers/Microsoft.RecoveryServices/vaults/vault-plan"
            $backupVault = "/subscriptions/$($script:ZeroGuid)/resourceGroups/rg-plan-source/providers/Microsoft.DataProtection/backupVaults/bvault-plan"
            $known = @{
                vaultId             = $vault
                sourceVaultId       = $vault
                backupVaultId       = $backupVault
                vaultIds            = @($vault, $backupVault)
                workspaceResourceId = "/subscriptions/$($script:ZeroGuid)/resourceGroups/rg-plan-source/providers/Microsoft.OperationalInsights/workspaces/ws-plan"
                outputFolder        = (Join-Path $script:Work 'grafana')
            }
            $map = [ordered]@{}
            foreach ($folder in $DescriptorFolder) {
                foreach ($file in (Get-ChildItem -LiteralPath $folder -Filter '*.json' | Sort-Object Name)) {
                    $descriptor = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -Depth 50
                    $options = [ordered]@{}
                    $optionsMember = $descriptor.PSObject.Properties['options']
                    $schema = if ($null -ne $optionsMember) { $optionsMember.Value.PSObject.Properties['schema'] } else { $null }
                    if ($null -ne $schema) {
                        $properties = $schema.Value.PSObject.Properties['properties']
                        if ($null -ne $properties) {
                            foreach ($property in $properties.Value.PSObject.Properties) {
                                if ($known.ContainsKey($property.Name)) { $options[$property.Name] = $known[$property.Name] }
                            }
                        }
                        $required = $schema.Value.PSObject.Properties['required']
                        if ($null -ne $required) {
                            foreach ($name in @($required.Value)) {
                                if (-not $options.Contains([string]$name)) { throw "No value for the required option $name of the module $($descriptor.id): give it one in Write-AllOnProfile." }
                            }
                        }
                    }
                    $entry = [ordered]@{ enabled = $true }
                    if ($options.Count -gt 0) { $entry['options'] = $options }
                    $map[[string]$descriptor.id] = $entry
                }
            }
            [System.IO.File]::WriteAllText($Path, ($map | ConvertTo-Json -Depth 8), $script:Utf8)
        }

        function Write-ProbeModule {
            # <Id>.ps1 in the folder: a module that does what its kind says in its preflight. A probe asks the door, calls az itself, and writes what it saw to the file that
            # OFFLINE_PROBE_FACTS names. A thrower throws. A blocker writes the switch that it sees to the file that OFFLINE_PROBE_STARTED names and then waits until the plan is stopped.
            param(
                [Parameter(Mandatory)][string]$Folder,
                [Parameter(Mandatory)][string]$Id,
                [Parameter(Mandatory)][ValidateSet('probe', 'throws', 'blocks')][string]$Kind
            )
            $null = New-Item -ItemType Directory -Path $Folder -Force
            $body = if ($Kind -ceq 'throws') {
                'throw ''the preflight failed on purpose'''
            }
            elseif ($Kind -ceq 'blocks') {
                @(
                    '[System.IO.File]::WriteAllText($env:OFFLINE_PROBE_STARTED, [string]$env:FORGE_AZURE_OFFLINE, [System.Text.UTF8Encoding]::new($false))'
                    'Start-Sleep -Seconds 600'
                    'return @([pscustomobject]@{ id = ''probe''; ok = $true; kind = ''tool''; message = ''never reached'' })'
                ) -join "`n"
            }
            else {
                @(
                    '$facts = [ordered]@{}'
                    '$modeMember = $Context.PSObject.Properties[''PreflightMode'']'
                    '$facts[''preflightMode''] = $(if ($null -eq $modeMember) { '''' } else { [string]$modeMember.Value })'
                    'try { $null = Invoke-ScanAzRest -Context $Context -Uri ''/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-probe?api-version=2021-04-01''; $facts[''door''] = ''answered''; $facts[''doorExit''] = 0 }'
                    'catch { $facts[''door''] = $_.FullyQualifiedErrorId; $facts[''doorExit''] = $(if ($null -ne $_.Exception.PSObject.Properties[''ExitCode'']) { $_.Exception.ExitCode } else { -1 }) }'
                    'try { $null = Invoke-ScanAzRest -Context $Context -Uri ''/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-probe/providers/Microsoft.Compute/virtualMachines/vm-probe/runCommand?api-version=2024-07-01'' -Method POST -Body @{ commandId = ''RunPowerShellScript''; script = [string[]]@(''Write-Output probe'') }; $facts[''guest''] = ''answered''; $facts[''guestExit''] = 0 }'
                    'catch { $facts[''guest''] = $_.FullyQualifiedErrorId; $facts[''guestExit''] = $(if ($null -ne $_.Exception.PSObject.Properties[''ExitCode'']) { $_.Exception.ExitCode } else { -1 }) }'
                    '$global:LASTEXITCODE = 0'
                    '$null = @(& az account show 2>&1)'
                    '$facts[''direct''] = $LASTEXITCODE'
                    '$facts[''offline''] = [string]$env:FORGE_AZURE_OFFLINE'
                    '$configFolder = [string]$env:AZURE_CONFIG_DIR'
                    '$facts[''config''] = $configFolder'
                    '$facts[''configEntries''] = $(if ($configFolder.Length -gt 0 -and (Test-Path -LiteralPath $configFolder -PathType Container)) { @(Get-ChildItem -LiteralPath $configFolder -Force).Count } else { -1 })'
                    '$facts[''pathFirst''] = @($env:PATH -split [System.IO.Path]::PathSeparator)[0]'
                    '[System.IO.File]::WriteAllText($env:OFFLINE_PROBE_FACTS, ($facts | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))'
                    'return @([pscustomobject]@{ id = ''probe''; ok = $true; kind = ''tool''; message = ''probed'' })'
                ) -join "`n"
            }
            $lines = @(
                '[CmdletBinding()]'
                'param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)'
                'Set-StrictMode -Version Latest'
                '$ErrorActionPreference = ''Stop'''
                "Import-Module '$(Join-Path $script:LibRoot 'ScanEngine.Common.psm1')'"
                'if ($Preflight) {'
                $body
                '}'
            )
            [System.IO.File]::WriteAllText((Join-Path $Folder "$Id.ps1"), ($lines -join "`n"), $script:Utf8)
        }

        function Write-ProbeDescriptor {
            # The descriptor of a stage module of the stage protect, or of a scan engine, that is on for every CELL type.
            param(
                [Parameter(Mandatory)][string]$Folder,
                [Parameter(Mandatory)][string]$Id,
                [Parameter(Mandatory)][ValidateSet('stage', 'scan')][string]$Family
            )
            $null = New-Item -ItemType Directory -Path $Folder -Force
            $template = if ($Family -ceq 'stage') { Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules' 'catalog' 'stage-modules' 'protect' 'mock-complete.json' }
            else { Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'stage-profile' 'catalog' 'scan-engines' 'defender-posture.json' }
            $descriptor = [System.IO.File]::ReadAllText($template) | ConvertFrom-Json -Depth 50
            $descriptor.id = $Id
            $descriptor.displayName = "Probe module $Id"
            if ($Family -ceq 'scan') {
                $descriptor.prerequisites = @()
                $descriptor | Add-Member -NotePropertyName implementation -NotePropertyValue ([pscustomobject]@{ script = "$Id.ps1" })
            }
            foreach ($cellType in @($descriptor.defaults.byCellType.PSObject.Properties.Name)) {
                $descriptor.defaults.byCellType.$cellType = [pscustomobject]@{ enabled = $true; mode = 'advisory'; required = $false }
            }
            [System.IO.File]::WriteAllText((Join-Path $Folder "$Id.json"), ($descriptor | ConvertTo-Json -Depth 50), $script:Utf8)
        }

        # The probe catalogs: two modules of the stage protect and two scan engines, each pair with a probe and a thrower, and their scripts.
        $script:ProbeCatalog = Join-Path $script:Work 'probe-catalog'
        $script:ProbeModules = Join-Path $script:Work 'probe-modules'
        $script:ProbeEngines = Join-Path $script:Work 'probe-engines'
        foreach ($id in 'probe-module', 'throwing-module') {
            Write-ProbeDescriptor -Folder (Join-Path $script:ProbeCatalog 'stage-modules' 'protect') -Id $id -Family stage
            Write-ProbeModule -Folder (Join-Path $script:ProbeModules 'protect') -Id $id -Kind $(if ($id -ceq 'probe-module') { 'probe' } else { 'throws' })
        }
        foreach ($id in 'probe-engine', 'throwing-engine') {
            Write-ProbeDescriptor -Folder (Join-Path $script:ProbeCatalog 'scan-engines') -Id $id -Family scan
            Write-ProbeModule -Folder $script:ProbeEngines -Id $id -Kind $(if ($id -ceq 'probe-engine') { 'probe' } else { 'throws' })
        }

        # The blocking catalogs: one module of the stage protect and one scan engine whose preflight waits until the plan is stopped. They are catalogs of their own, because a blocker in
        # the probe catalogs would hold every plan above.
        $script:BlockCatalog = Join-Path $script:Work 'block-catalog'
        $script:BlockModules = Join-Path $script:Work 'block-modules'
        $script:BlockEngines = Join-Path $script:Work 'block-engines'
        Write-ProbeDescriptor -Folder (Join-Path $script:BlockCatalog 'stage-modules' 'protect') -Id 'blocking-module' -Family stage
        Write-ProbeModule -Folder (Join-Path $script:BlockModules 'protect') -Id 'blocking-module' -Kind blocks
        Write-ProbeDescriptor -Folder (Join-Path $script:BlockCatalog 'scan-engines') -Id 'blocking-engine' -Family scan
        Write-ProbeModule -Folder $script:BlockEngines -Id 'blocking-engine' -Kind blocks

        function Invoke-StoppedPlan {
            # Runs a plan script in a runspace of a child process, waits until the blocking preflight says that it is running, and stops the runspace, which is what Ctrl+C does to a plan.
            # Returns the child, whether the preflight ran, the switch that it saw, and the environment before the plan, while it was blocked and after it was stopped.
            param([Parameter(Mandatory)][string]$Script, [Parameter(Mandatory)][hashtable]$Parameter, [Parameter(Mandatory)][string]$Temp)
            $id = [guid]::NewGuid().ToString('N')
            $marker = Join-Path $script:Work "started-$id.txt"
            $summary = Join-Path $script:Work "stopped-$id.json"
            $text = @(
                '$ErrorActionPreference = ''Stop'''
                'function Get-State { [ordered]@{ path = [string]$env:PATH; config = [string]$env:AZURE_CONFIG_DIR; configSet = (Test-Path -LiteralPath ''Env:\AZURE_CONFIG_DIR''); offline = [string]$env:FORGE_AZURE_OFFLINE } }'
                ('$marker = {0}' -f (ConvertTo-QuotedText -Text $marker))
                '$before = Get-State'
                '$ps = [powershell]::Create()'
                ('$null = $ps.AddScript(''param($Plan, $Parameter) & $Plan @Parameter'').AddArgument({0}).AddArgument({1})' -f (ConvertTo-QuotedText -Text $Script), (ConvertTo-ParameterText -Parameter $Parameter))
                '$handle = $ps.BeginInvoke()'
                '$deadline = [datetime]::UtcNow.AddSeconds(120)'
                'while (-not [System.IO.File]::Exists($marker) -and -not $handle.IsCompleted -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }'
                '$entered = [System.IO.File]::Exists($marker)'
                '$during = Get-State'
                '$ps.Stop()'
                '$stopped = [string]$ps.InvocationStateInfo.State'
                '$after = Get-State'
                '$ps.Dispose()'
                ('[System.IO.File]::WriteAllText({0}, ([ordered]@{{ entered = $entered; state = $stopped; before = $before; during = $during; after = $after }} | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))' -f (ConvertTo-QuotedText -Text $summary))
            ) -join "`n"
            $child = Invoke-OfflineChild -ScriptText $text -ExtraEnvironment @{ OFFLINE_PROBE_STARTED = $marker; TMP = $Temp; TEMP = $Temp; TMPDIR = $Temp }
            $result = if (Test-Path -LiteralPath $summary) { [System.IO.File]::ReadAllText($summary) | ConvertFrom-Json -Depth 20 } else { $null }
            $seen = if (Test-Path -LiteralPath $marker) { [System.IO.File]::ReadAllText($marker) } else { $null }
            [pscustomobject]@{ Child = $child; Result = $result; Seen = $seen }
        }

        function Get-ProbePlanOutput {
            # What a plan script prints for the probe catalog, made in a child process: the table as one text with a line feed between lines, or the JSON document.
            param(
                [Parameter(Mandatory)][ValidateSet('stage', 'scan')][string]$Plan,
                [Parameter(Mandatory)][ValidateSet('Table', 'Json')][string]$Format,
                [string]$SubscriptionId
            )
            $parameter = if ($Plan -ceq 'stage') {
                @{ Stage = 'protect'; Format = $Format; CatalogRoot = $script:ProbeCatalog; StageModuleRoot = $script:ProbeModules; ArtifactsDir = (Join-Path $script:Work 'artifacts') }
            }
            else { @{ Format = $Format; CatalogPath = (Join-Path $script:ProbeCatalog 'scan-engines'); EngineRoot = $script:ProbeEngines } }
            if ($SubscriptionId.Length -gt 0) { $parameter['SubscriptionId'] = $SubscriptionId }
            $planPath = if ($Plan -ceq 'stage') { $script:StagePlan } else { $script:ScanPlan }
            $facts = Join-Path $script:Work ('facts-' + [guid]::NewGuid().ToString('N') + '.json')
            $run = Invoke-PlanRun -Run @(@{ Key = 'plan'; Script = $planPath; Parameter = $parameter }) -ExtraEnvironment @{ OFFLINE_PROBE_FACTS = $facts }
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            $run.Result.plan.output
        }

        $script:StageProfile = Join-Path $script:Work 'stage-all.json'
        $script:ScanProfile = Join-Path $script:Work 'scan-all.json'
        Write-AllOnProfile -DescriptorFolder @(foreach ($stageFolder in @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'stage-modules') -Directory | Sort-Object Name | ForEach-Object { $_.Name })) { Join-Path $script:CatalogRoot 'stage-modules' $stageFolder }) -Path $script:StageProfile
        Write-AllOnProfile -DescriptorFolder @(Join-Path $script:CatalogRoot 'scan-engines') -Path $script:ScanProfile
        $script:ModuleCount = @{ stage = 0; scan = 0 }
        foreach ($stageFolder in @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'stage-modules') -Directory | Sort-Object Name | ForEach-Object { $_.Name })) { $script:ModuleCount['stage'] += @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'stage-modules' $stageFolder) -Filter '*.json').Count }
        $script:ModuleCount['scan'] = @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'scan-engines') -Filter '*.json').Count
    }

    It 'has a counting az that a child finds first, and that fails (the canary of every count below)' {
        $canary = Invoke-OfflineChild -ScriptText "`$null = @(& az account show 2>&1)`nexit `$LASTEXITCODE"
        $canary.ExitCode | Should -Be 99
        @($canary.AzCalls) | Should -HaveCount 1
        $canary.AzCalls[0] | Should -Match 'account show'
    }

    Context 'Get-StagePlan.ps1 with the placeholder subscription' {
        It 'starts no az for any CELL type, with every module of every stage switched on' {
            $runs = foreach ($cell in $script:CellTypes) {
                @{ Key = $cell; Script = $script:StagePlan; Parameter = @{ CellType = $cell; Format = 'Json'; RunId = "offline-$cell"; StageProfilePath = $script:StageProfile; ScanProfilePath = $script:ScanProfile; ArtifactsDir = (Join-Path $script:Work 'artifacts') } }
            }
            $run = Invoke-PlanRun -Run @($runs)
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            @($run.Child.AzCalls) | Should -HaveCount 0 -Because ($run.Child.AzCalls -join "`n")
            foreach ($cell in $script:CellTypes) {
                $entry = $run.Result.$cell
                $entry.exit | Should -BeIn @(0, 1) -Because "the plan for $cell"
                $plan = $entry.output | ConvertFrom-Json -Depth 20
                (@($plan.stages) -join ',') | Should -BeExactly 'protect,deploy,restore,integrity,scan,functional,score,respond'
                @($plan.rows) | Should -HaveCount ($script:ModuleCount['stage'] + $script:ModuleCount['scan'])
                @($plan.rows | Where-Object { $_.skipReason -ceq 'disabled' }) | Should -HaveCount 0 -Because 'every module is switched on, so every preflight that can run, runs'
            }
        }

        It 'starts no az when the placeholder is the all-zero GUID, and gives the environment back' {
            $run = Invoke-PlanRun -Run @(@{ Key = 'zero'; Script = $script:StagePlan; Parameter = @{ Stage = 'protect'; Format = 'Json'; SubscriptionId = $script:ZeroGuid; RunId = 'offline-zero'; StageProfilePath = $script:StageProfile; ArtifactsDir = (Join-Path $script:Work 'artifacts') } })
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            @($run.Child.AzCalls) | Should -HaveCount 0
            $run.Result.zero.after.path | Should -BeExactly $run.Result.zero.before.path
            $run.Result.zero.after.config | Should -BeExactly $run.Result.zero.before.config
            $run.Result.zero.after.offline | Should -BeExactly ''
        }

        It 'prints a note that says this plan is offline and how to ask for a read, with the placeholder subscription' {
            $lines = @((Get-ProbePlanOutput -Plan stage -Format Table) -split "`n")
            $lines[2] | Should -BeExactly 'Note: this plan is offline: it reads no Azure, and a module that needs a read reports what it reports without a signed-in CLI; give a real -SubscriptionId to let the preflights read Azure. Every module gets a placeholder network of the twin group, so a prerequisite on the twin network is not judged either.'
        }
    }

    Context 'Get-ScanPlan.ps1 and Get-ScenarioPlan.ps1 with no real subscription' {
        It 'prints a note that says this plan is offline and how to ask for a read, after the note of the table, with no real subscription' {
            $lines = @((Get-ProbePlanOutput -Plan scan -Format Table) -split "`n")
            $lines[1] | Should -BeLike 'Note: "Will run" says that nothing known before the drill stops the module.*'
            $lines[2] | Should -BeExactly 'Note: this plan is offline: it reads no Azure, and a module that needs a read reports what it reports without a signed-in CLI; give a real -SubscriptionId to let the preflights read Azure.'
        }
        It 'starts no az for any CELL type with every engine on, the groups of a drill given, with no subscription or the zero GUID, and for a value that is not a GUID' {
            $runs = foreach ($cell in $script:CellTypes) {
                foreach ($case in @(@('none', $null), @('zero', $script:ZeroGuid))) {
                    # The engines read only when the groups are given, so the plan is given the groups that a drill has.
                    $parameter = @{ CellType = $cell; Format = 'Json'; ScanProfilePath = $script:ScanProfile; RunId = "scan-$cell-$($case[0])"; TwinRg = 'rg-plan-twin'; SourceCellRg = 'rg-plan-source'; Region = 'plan' }
                    if ($null -ne $case[1]) { $parameter['SubscriptionId'] = $case[1] }
                    @{ Key = "$cell|$($case[0])"; Script = $script:ScanPlan; Parameter = $parameter }
                }
            }
            $runs = @($runs) + @(@{ Key = 'validation-twin|text'; Script = $script:ScanPlan; Parameter = @{ CellType = 'validation-twin'; Format = 'Json'; ScanProfilePath = $script:ScanProfile; SubscriptionId = 'not-a-guid'; RunId = 'scan-text'; TwinRg = 'rg-plan-twin'; SourceCellRg = 'rg-plan-source'; Region = 'plan' } })
            $run = Invoke-PlanRun -Run $runs
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            @($run.Child.AzCalls) | Should -HaveCount 0 -Because ($run.Child.AzCalls -join "`n")
            foreach ($property in $run.Result.PSObject.Properties) {
                $property.Value.exit | Should -BeIn @(0, 1) -Because $property.Name
                @(($property.Value.output | ConvertFrom-Json -Depth 20).rows) | Should -HaveCount $script:ModuleCount['scan'] -Because $property.Name
            }
        }

        It 'starts no az for any scenario' {
            $scenarios = @(Get-ChildItem -LiteralPath (Join-Path $script:CatalogRoot 'scenarios') -Filter '*.json' | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_.Name) })
            $scenarios.Count | Should -BeGreaterThan 3
            $manifest = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'fixtures' 'manifests' 'empty.json'
            $runs = foreach ($scenario in $scenarios) {
                @{ Key = $scenario; Script = $script:ScenarioPlan; Parameter = @{ Scenario = $scenario; CellType = 'validation-twin'; ManifestPath = $manifest; Format = 'Json' } }
            }
            $run = Invoke-PlanRun -Run @($runs)
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            @($run.Child.AzCalls) | Should -HaveCount 0
            @($run.Result.PSObject.Properties) | Should -HaveCount $scenarios.Count
            foreach ($property in $run.Result.PSObject.Properties) { $property.Value.exit | Should -Be 0 -Because $property.Name }
        }
    }

    Context 'a module that tries the door and az itself, in a plan with the placeholder subscription' {
        It 'is refused at the door and at az, in the <Plan> plan with <Label>, and finds an offline environment that is given back' -ForEach @(
            @{ Plan = 'stage'; Label = 'the default subscription'; Subscription = $null }
            @{ Plan = 'stage'; Label = 'the all-zero GUID'; Subscription = '00000000-0000-0000-0000-000000000000' }
            @{ Plan = 'scan'; Label = 'the default subscription'; Subscription = $null }
            @{ Plan = 'scan'; Label = 'the all-zero GUID'; Subscription = '00000000-0000-0000-0000-000000000000' }
            @{ Plan = 'scan'; Label = 'a value that is not a GUID'; Subscription = 'not-a-guid' }
        ) {
            $facts = Join-Path $script:Work ('facts-' + [guid]::NewGuid().ToString('N') + '.json')
            $parameter = if ($Plan -ceq 'stage') {
                @{ Stage = 'protect'; Format = 'Json'; CatalogRoot = $script:ProbeCatalog; StageModuleRoot = $script:ProbeModules; ArtifactsDir = (Join-Path $script:Work 'artifacts') }
            }
            else { @{ Format = 'Json'; CatalogPath = (Join-Path $script:ProbeCatalog 'scan-engines'); EngineRoot = $script:ProbeEngines } }
            if ($null -ne $Subscription) { $parameter['SubscriptionId'] = $Subscription }
            $planPath = if ($Plan -ceq 'stage') { $script:StagePlan } else { $script:ScanPlan }
            $run = Invoke-PlanRun -Run @(@{ Key = 'probe'; Script = $planPath; Parameter = $parameter }) -ExtraEnvironment @{ OFFLINE_PROBE_FACTS = $facts }
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            @($run.Child.AzCalls) | Should -HaveCount 0 -Because 'the counting az is behind the refusing one of the guard'
            Test-Path -LiteralPath $facts | Should -BeTrue -Because 'the preflight of the probe ran and wrote what it saw'
            $seen = [System.IO.File]::ReadAllText($facts) | ConvertFrom-Json
            $seen.door | Should -BeExactly 'ScanAzRestFailed'
            $seen.doorExit | Should -Be 1 -Because 'the door gives the error of a CLI that is not signed in, and never starts az'
            $seen.direct | Should -Be 1 -Because 'az on the PATH is the refusing one of the guard'
            $seen.offline | Should -BeExactly '1'
            $seen.configEntries | Should -Be 0
            $seen.config | Should -Not -BeExactly $run.Child.Config
            (Split-Path -Parent $seen.config) | Should -BeExactly (Split-Path -Parent $seen.pathFirst)
            $seen.pathFirst | Should -Not -BeExactly $script:Stub
            $plan = $run.Result.probe.output | ConvertFrom-Json -Depth 20
            $rows = @($plan.rows)
            @($rows | Where-Object { $_.id -ceq 'probe-module' -or $_.id -ceq 'probe-engine' }) | Should -HaveCount 1
            $thrower = @($rows | Where-Object { $_.id -ceq 'throwing-module' -or $_.id -ceq 'throwing-engine' })
            $thrower | Should -HaveCount 1
            $thrower[0].skipReason | Should -BeExactly 'engine-error' -Because 'a preflight that throws still gives the reason that it gave before'
            $run.Result.probe.after.path | Should -BeExactly $run.Result.probe.before.path
            $run.Result.probe.after.config | Should -BeExactly $run.Result.probe.before.config
            $run.Result.probe.after.configSet | Should -Be $run.Result.probe.before.configSet
            $run.Result.probe.after.offline | Should -BeExactly '' -Because 'the switch is off again after a plan whose preflight threw'
        }
    }

    Context 'a plan with a real subscription keeps the way to ask for a read' {
        It 'reaches the door and az in the <Plan> plan, and is not offline' -ForEach @(
            @{ Plan = 'stage' }
            @{ Plan = 'scan' }
        ) {
            $facts = Join-Path $script:Work ('facts-' + [guid]::NewGuid().ToString('N') + '.json')
            $parameter = if ($Plan -ceq 'stage') {
                @{ Stage = 'protect'; Format = 'Json'; CatalogRoot = $script:ProbeCatalog; StageModuleRoot = $script:ProbeModules; ArtifactsDir = (Join-Path $script:Work 'artifacts') }
            }
            else { @{ Format = 'Json'; CatalogPath = (Join-Path $script:ProbeCatalog 'scan-engines'); EngineRoot = $script:ProbeEngines } }
            $parameter['SubscriptionId'] = $script:RealGuid
            $planPath = if ($Plan -ceq 'stage') { $script:StagePlan } else { $script:ScanPlan }
            $run = Invoke-PlanRun -Run @(@{ Key = 'real'; Script = $planPath; Parameter = $parameter }) -ExtraEnvironment @{ OFFLINE_PROBE_FACTS = $facts }
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            $seen = [System.IO.File]::ReadAllText($facts) | ConvertFrom-Json
            $seen.door | Should -BeExactly 'ScanAzRestFailed'
            $seen.doorExit | Should -Be 99 -Because 'the door started az, which is the counting one that fails with 99'
            $seen.direct | Should -Be 99
            $seen.offline | Should -BeExactly ''
            $seen.preflightMode | Should -BeExactly 'plan'
            $seen.guest | Should -BeExactly 'ScanAzRestRefused' -Because 'a plan must not start code on a guest machine'
            @($run.Child.AzCalls) | Should -HaveCount 2
            @($run.Child.AzCalls | Where-Object { $_ -match '^rest --method get --url /subscriptions/00000000-0000-0000-0000-000000000003/' }) | Should -HaveCount 1
            @($run.Child.AzCalls | Where-Object { $_ -match '^account show' }) | Should -HaveCount 1
            @($run.Child.AzCalls | Where-Object { $_ -match '^rest --method post .*\/runCommand' }) | Should -HaveCount 0
        }

        It 'prints a note that says the preflights read Azure with the signed-in CLI, in the <Plan> plan with a real subscription' -ForEach @(
            @{ Plan = 'stage'; Expected = 'Note: the preflights can read Azure with the signed-in CLI; plan REST requests are limited to GET and known read-query POSTs, and the plan does not run a guest command. Every module gets a placeholder network of the twin group, so a prerequisite on the twin network is not judged either.' }
            @{ Plan = 'scan'; Expected = 'Note: the preflights can read Azure with the signed-in CLI; plan REST requests are limited to GET and known read-query POSTs, and the plan does not run a guest command.' }
        ) {
            $lines = @((Get-ProbePlanOutput -Plan $Plan -Format Table -SubscriptionId $script:RealGuid) -split "`n")
            $lines[2] | Should -BeExactly $Expected
        }

        It 'prints the same JSON in the <Plan> plan with a real subscription as with the placeholder: the mode is in the note of the table and not in the document' -ForEach @(
            @{ Plan = 'stage' }
            @{ Plan = 'scan' }
        ) {
            $offline = Get-ProbePlanOutput -Plan $Plan -Format Json
            $online = Get-ProbePlanOutput -Plan $Plan -Format Json -SubscriptionId $script:RealGuid
            $offline | Should -Not -BeNullOrEmpty
            $online | Should -BeExactly $offline
            $offline | Should -Not -Match '(?i)offline'
        }

        It 'lets the posture modules of the real catalog read the vaults of the subscription it was given' {
            $run = Invoke-PlanRun -Run @(@{ Key = 'real'; Script = $script:StagePlan; Parameter = @{ Stage = 'protect'; Format = 'Json'; SubscriptionId = $script:RealGuid; RunId = 'offline-real'; ArtifactsDir = (Join-Path $script:Work 'artifacts') } })
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            @($run.Child.AzCalls | Where-Object { $_ -match '^rest --method post --url https://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources' }) | Should -HaveCount 1
        }
    }

    Context 'a plan that fails or is stopped gives the guard back' {
        BeforeAll {
            function New-TempFolderForPlan {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It makes a folder in the work folder of the test and nothing else.')]
                param()
                $folder = Join-Path $script:Work ('temp-' + [guid]::NewGuid().ToString('N'))
                $null = New-Item -ItemType Directory -Path $folder -Force
                $folder
            }
        }

        It 'gives the environment and the temporary folder back when the stage plan ends with exit 2: <Label>' -ForEach @(
            @{ Label = 'a stage that does not exist'; Parameter = @{ Stage = 'bogus'; Format = 'Json' } }
            @{ Label = 'a format that does not exist'; Parameter = @{ Stage = 'protect'; Format = 'Xml' } }
        ) {
            $temp = New-TempFolderForPlan
            $run = Invoke-PlanRun -Run @(@{ Key = 'failed'; Script = $script:StagePlan; Parameter = $Parameter }) -ExtraEnvironment @{ TMP = $temp; TEMP = $temp; TMPDIR = $temp }
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            $run.Result.failed.exit | Should -Be 2 -Because 'a plan that cannot be made ends with 2'
            $run.Result.failed.after.path | Should -BeExactly $run.Result.failed.before.path
            $run.Result.failed.after.config | Should -BeExactly $run.Result.failed.before.config
            $run.Result.failed.after.configSet | Should -Be $run.Result.failed.before.configSet
            $run.Result.failed.after.offline | Should -BeExactly '' -Because 'the switch is off again after a plan that failed'
            @(Get-ChildItem -LiteralPath $temp -Filter 'forge-azure-offline-*' -Force) | Should -HaveCount 0 -Because 'the folder of the guard is removed when the plan fails'
        }

        It 'gives the environment and the temporary folder back when the <Plan> plan is stopped inside a preflight, as Ctrl+C stops it' -ForEach @(
            @{ Plan = 'stage' }
            @{ Plan = 'scan' }
        ) {
            $temp = New-TempFolderForPlan
            $planPath = if ($Plan -ceq 'stage') { $script:StagePlan } else { $script:ScanPlan }
            $parameter = if ($Plan -ceq 'stage') {
                @{ Stage = 'protect'; Format = 'Json'; CatalogRoot = $script:BlockCatalog; StageModuleRoot = $script:BlockModules; ArtifactsDir = (Join-Path $script:Work 'artifacts') }
            }
            else { @{ Format = 'Json'; CatalogPath = (Join-Path $script:BlockCatalog 'scan-engines'); EngineRoot = $script:BlockEngines } }
            $run = Invoke-StoppedPlan -Script $planPath -Parameter $parameter -Temp $temp
            $run.Child.ExitCode | Should -Be 0 -Because $run.Child.Error
            $run.Result | Should -Not -BeNullOrEmpty -Because $run.Child.Error
            $run.Result.entered | Should -BeTrue -Because 'the blocking preflight has to be running when the plan is stopped'
            $run.Seen | Should -BeExactly '1' -Because 'the preflight that was stopped ran offline'
            $run.Result.during.offline | Should -BeExactly '1'
            $run.Result.state | Should -BeExactly 'Stopped'
            $run.Result.after.path | Should -BeExactly $run.Result.before.path
            $run.Result.after.config | Should -BeExactly $run.Result.before.config
            $run.Result.after.configSet | Should -Be $run.Result.before.configSet
            $run.Result.after.offline | Should -BeExactly '' -Because 'the switch is off again after a plan that was stopped'
            @(Get-ChildItem -LiteralPath $temp -Filter 'forge-azure-offline-*' -Force) | Should -HaveCount 0 -Because 'the folder of the guard is removed when the plan is stopped'
            @($run.Child.AzCalls) | Should -HaveCount 0
        }
    }
}
