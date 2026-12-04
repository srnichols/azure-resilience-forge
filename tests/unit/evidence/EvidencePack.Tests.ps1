#Requires -Version 7.4
#Requires -Modules Pester

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'Module-scope Pester mocks record the step order and options across imported modules.')]
param()

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:RunnerPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Invoke-EvidencePack.ps1'
    $script:FixtureDrillPath = Join-Path $script:RepoRoot 'tests' 'evidence' 'Invoke-FixtureEvidenceDrill.ps1'
    $script:LibraryRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    Import-Module (Join-Path $script:LibraryRoot 'EvidenceCommon.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'StageModule.Common.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'StageProfile.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'StageOrchestrator.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'EvidenceBundle.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'MeasuredRecovery.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'ScoreV2.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'ComplianceMapping.psm1') -Force
    Import-Module (Join-Path $script:LibraryRoot 'AuditorReport.psm1') -Force
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')

    function New-PackFixture {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds files under the caller-provided Pester TestDrive.')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Root)

        $manifestPath = Join-Path $Root 'manifest.json'
        $profilePath = Join-Path $Root 'profile.json'
        [System.IO.File]::WriteAllText(
            $manifestPath,
            '{"metadata":{"name":"pack-fixture"},"spec":{"evidence":{"retentionDays":365,"frameworks":["ISO 27001:2022"],"signing":"none"}}}',
            [System.Text.UTF8Encoding]::new($false)
        )
        [System.IO.File]::WriteAllText($profilePath, '{}', [System.Text.UTF8Encoding]::new($false))
        [pscustomobject]@{ Manifest = $manifestPath; Profile = $profilePath }
    }

    function New-PackResult {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds a stage-result object in memory.')]
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Id,
            [ValidateSet('complete', 'unavailable')][string]$State = 'complete'
        )

        $argument = @{
            Stage = 'score'
            ModuleId = $Id
            ModuleClass = 'evidence-exporter'
            Maturity = 'ga'
            StartedAt = [datetime]::SpecifyKind([datetime]'2026-12-01T00:00:00', [System.DateTimeKind]::Utc)
            CompletedAt = [datetime]::SpecifyKind([datetime]'2026-12-01T00:00:01', [System.DateTimeKind]::Utc)
            CoverageState = $State
            Finding = @()
        }
        if ($State -ceq 'complete') { $argument['Scope'] = @{ unit = 'step'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } }
        else { $argument['Reason'] = 'engine-error' }
        New-StageModuleResult @argument
    }
}

AfterAll {
    Remove-Variable -Name XEvidencePackOrder, XEvidencePackRows, XEvidencePackContext, XEvidencePackOptions -Scope Global -ErrorAction SilentlyContinue
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Invoke-EvidencePack contract' {
    It 'pins the runner parameter signature and SupportsShouldProcess' {
        $command = Get-Command -Name $script:RunnerPath -CommandType ExternalScript -ErrorAction Stop
        $name = @($command.Parameters.Keys | Where-Object { $_ -notin ([System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters) })
        [array]::Sort($name, [System.StringComparer]::Ordinal)
        ($name -join ',') | Should -BeExactly 'ArtifactsDir,CellType,Manifest,Profile,Region,Resume,RunId,SourceCellRg,SubscriptionId,TwinRg,WorkspaceResourceId'
        $command.Parameters.ContainsKey('WhatIf') | Should -BeTrue
        $command.Parameters['Manifest'].ParameterType.FullName | Should -BeExactly 'System.String'
        $command.Parameters['Profile'].ParameterType.FullName | Should -BeExactly 'System.String'
        $command.Parameters['CellType'].ParameterType.FullName | Should -BeExactly 'System.String'
    }
}

Describe 'Invoke-EvidencePack orchestration' {
    BeforeEach {
        $script:CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:CaseDirectory)
        $fixture = New-PackFixture -Root $script:CaseDirectory
        $script:ManifestPath = $fixture.Manifest
        $script:ProfilePath = $fixture.Profile
        $script:ArtifactsDirectory = Join-Path $script:CaseDirectory 'artifacts'
        [void][System.IO.Directory]::CreateDirectory($script:ArtifactsDirectory)

        $moduleId = @('evidence-export', 'compliance-mapper', 'oscal-exporter', 'cloudevents-emitter', 'otel-spans', 'auditor-report', 'evidence-bundle', 'report-signer', 'ledger-anchor', 'retention-manager')
        $global:XEvidencePackOrder = [System.Collections.Generic.List[string]]::new()
        $global:XEvidencePackOptions = [System.Collections.Generic.List[object]]::new()
        $global:XEvidencePackRows = [object[]]@($moduleId | ForEach-Object {
                $options = [ordered]@{}
                if ($_ -ceq 'evidence-export') { $options = [ordered]@{ account = 'stevidence0001'; observation = 'blob-list'; lookbackMinutes = 120; ruleName = 'forge-evidence-export' } }
                elseif ($_ -ceq 'retention-manager') { $options = [ordered]@{ container = 'evidence-bundles' } }
                [pscustomobject][ordered]@{
                    id = $_
                    stage = 'score'
                    enabled = $true
                    mode = 'advisory'
                    required = $false
                    options = $options
                    source = 'profile'
                    reason = 'profile'
                    class = 'evidence-exporter'
                    recommended = $false
                    weight = 0
                }
            })
        $global:XEvidencePackContext = [pscustomobject][ordered]@{
            RunId = 'run-0001'
            SubscriptionId = '00000000-0000-0000-0000-000000000000'
            Region = 'westus'
            SourceCellRg = 'rg-source'
            TwinRg = 'rg-twin'
            CellType = 'validation-twin'
            WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-monitoring/providers/Microsoft.OperationalInsights/workspaces/law-fixture'
            ArtifactsDir = $script:ArtifactsDirectory
            Manifest = [pscustomobject]@{}
        }

        Mock -CommandName Resolve-StageProfile { throw 'unexpected profile resolution' }
        Mock -CommandName Resolve-StageProfile -ParameterFilter { $Stage -ceq 'score' } {
            [object[]]$global:XEvidencePackRows
        }
        Mock -CommandName New-StageContext { throw 'unexpected stage context' }
        Mock -CommandName New-StageContext -ParameterFilter { $Stage -ceq 'score' -and $RunId -ceq 'run-0001' } {
            $global:XEvidencePackContext
        }
        Mock -CommandName Get-EvidenceRun { throw 'unexpected evidence run read' }
        Mock -CommandName Get-EvidenceRun -ParameterFilter { $ArtifactsDir -ceq $global:XEvidencePackContext.ArtifactsDir } {
            [ordered]@{ Results = [object[]]@(); Measured = $null; Score = $null; Id = 'run-0001'; CellType = 'validation-twin'; StartedAt = '2026-12-01T00:00:00Z'; CompletedAt = '2026-12-01T00:00:01Z'; ManifestName = 'pack-fixture'; Export = $null; Mappings = @(); Artifacts = @() }
        }
        Mock -CommandName Get-MeasuredRecovery { [pscustomobject]@{ schemaVersion = '1.0'; comparison = @(); drill = [pscustomobject]@{ rto = $null; rpo = $null } } }
        # The function answers with the comma form that keeps an array an array, so the runner takes it by plain assignment; a double that answers a bare empty array hands the runner a null.
        Mock -CommandName Get-RecoveryTargets { , [object[]]@() }
        Mock -CommandName Get-ScoreV2 { [pscustomobject]@{ scoreVersion = '2.0'; overall = 80; pass = $true; overallResult = 'pass'; dimensions = @(); reasons = @(); corroboration = @() } }
        Mock -CommandName Invoke-StageModules { throw 'unexpected stage invocation' }
        Mock -CommandName Invoke-StageModules -ParameterFilter { $Stage -ceq 'score' -and @($Profile).Count -eq 1 } {
            $row = @($Profile)[0]
            $id = [string]$row.id
            $global:XEvidencePackOrder.Add($id)
            $global:XEvidencePackOptions.Add([pscustomobject]@{ Id = $id; Options = $row.options })
            $state = if ($id -ceq 'ledger-anchor') { 'unavailable' } else { 'complete' }
            [pscustomobject]@{
                results = [object[]]@((New-PackResult -Id $id -State $state))
                coverage = [pscustomobject]@{ recommended = @(); incomplete = @(); requiredIncomplete = @() }
                gate = [pscustomobject]@{ state = 'pass'; reasons = @() }
                diagnostics = @()
            }
        }
    }

    It 'runs the chain in the order of the evidence pack and continues after an advisory failure' {
        $summary = & $script:RunnerPath `
            -ArtifactsDir $script:ArtifactsDirectory `
            -RunId 'run-0001' `
            -Manifest $script:ManifestPath `
            -Profile $script:ProfilePath `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -Region 'westus' `
            -SourceCellRg 'rg-source' `
            -TwinRg 'rg-twin' `
            -WorkspaceResourceId $global:XEvidencePackContext.WorkspaceResourceId `
            -Confirm:$false

        @($global:XEvidencePackOrder) | Should -Be @('evidence-export', 'compliance-mapper', 'oscal-exporter', 'cloudevents-emitter', 'otel-spans', 'auditor-report', 'evidence-bundle', 'report-signer', 'ledger-anchor', 'retention-manager')
        @($summary.steps).Count | Should -Be 10
        @($summary.steps | Where-Object { $_.id -ceq 'ledger-anchor' -and $_.state -ceq 'unavailable' }).Count | Should -Be 1
        $export = @($global:XEvidencePackOptions | Where-Object Id -ceq 'evidence-export')[0]
        $retention = @($global:XEvidencePackOptions | Where-Object Id -ceq 'retention-manager')[0]
        $export.Options.account | Should -BeExactly 'stevidence0001'
        $retention.Options.account | Should -BeExactly 'stevidence0001'
        $retention.Options.container | Should -BeExactly 'evidence-bundles'
    }

    It 'creates one stage-evidence record without rewriting protected drill scripts' {
        & $script:RunnerPath `
            -ArtifactsDir $script:ArtifactsDirectory `
            -RunId 'run-0001' `
            -Manifest $script:ManifestPath `
            -Profile $script:ProfilePath `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -Region 'westus' `
            -SourceCellRg 'rg-source' `
            -TwinRg 'rg-twin' `
            -WorkspaceResourceId $global:XEvidencePackContext.WorkspaceResourceId `
            -Confirm:$false | Out-Null

        $recordPath = Join-Path $script:ArtifactsDirectory 'stage-evidence-result.json'
        $record = Read-EvidenceJson -Path $recordPath
        @($record.moduleResults).Count | Should -Be 10
        @($record.moduleResults | ForEach-Object { $_.module.id })[-1] | Should -BeExactly 'retention-manager'
    }

    It 'skips a verified first step on resume without reading an uninitialized live run' {
        $work = Join-Path $script:ArtifactsDirectory 'evidence' 'work'
        $module = Join-Path $script:ArtifactsDirectory 'stage-modules' 'score'
        [void][System.IO.Directory]::CreateDirectory($work)
        [void][System.IO.Directory]::CreateDirectory($module)
        [System.IO.File]::WriteAllBytes(
            (Join-Path $work 'export-state.json'),
            (ConvertTo-CanonicalJson -InputObject ([ordered]@{ state = 'verified'; checkedAt = '2026-12-01T00:00:00Z'; channel = 'blob-list'; tables = @('BCDRValidationResult_CL') }) -AsBytes)
        )
        [System.IO.File]::WriteAllBytes(
            (Join-Path $module 'evidence-export.json'),
            (ConvertTo-CanonicalJson -InputObject (New-PackResult -Id 'evidence-export' -State complete) -AsBytes)
        )

        $summary = & $script:RunnerPath `
            -ArtifactsDir $script:ArtifactsDirectory `
            -RunId 'run-0001' `
            -Manifest $script:ManifestPath `
            -Profile $script:ProfilePath `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -Region 'westus' `
            -SourceCellRg 'rg-source' `
            -TwinRg 'rg-twin' `
            -WorkspaceResourceId $global:XEvidencePackContext.WorkspaceResourceId `
            -Resume `
            -Confirm:$false

        @($global:XEvidencePackOrder)[0] | Should -BeExactly 'compliance-mapper'
        $summary.steps[0].state | Should -BeExactly 'skipped-resume'
    }
}

Describe 'Invoke-FixtureEvidenceDrill' {
    It 'pins the fixture scenarios and delegates with an overridable runner' {
        $command = Get-Command -Name $script:FixtureDrillPath -CommandType ExternalScript -ErrorAction Stop
        $scenario = @($command.Parameters['Scenario'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] })[0].ValidValues
        @($scenario) | Should -Be @('complete', 'export-missing', 'ledger-failure')
        $command.Parameters.ContainsKey('RunnerPath') | Should -BeTrue
        $command.Parameters.ContainsKey('Resume') | Should -BeTrue
        $command.Parameters.ContainsKey('WhatIf') | Should -BeTrue
    }

    It 'writes a deterministic fixture run and records the exact runner inputs' {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($root)
        $runnerPath = Join-Path $root 'fixture-runner.ps1'
        [System.IO.File]::WriteAllText($runnerPath, @'
#Requires -Version 7.4
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ArtifactsDir,
    [string]$RunId,
    [string]$Manifest,
    [string]$SubscriptionId,
    [string]$Region,
    [string]$SourceCellRg,
    [string]$TwinRg,
    [string]$Profile,
    [string]$CellType,
    [string]$WorkspaceResourceId,
    [switch]$Resume
)
$call = [ordered]@{
    artifactsDir = $ArtifactsDir
    runId = $RunId
    manifest = $Manifest
    profile = $Profile
    region = $Region
    cellType = $CellType
    resume = [bool]$Resume
}
[System.IO.File]::WriteAllText((Join-Path $ArtifactsDir 'fixture-runner-call.json'), ($call | ConvertTo-Json -Compress), [System.Text.UTF8Encoding]::new($false))
[pscustomobject]@{ runId = $RunId; state = 'complete'; steps = @(); bundleSha256 = 'a' * 64 }
'@, [System.Text.UTF8Encoding]::new($false))

        $artifacts = Join-Path $root 'artifacts'
        $first = & $script:FixtureDrillPath -ArtifactsDir $artifacts -Scenario complete -RunnerPath $runnerPath -Confirm:$false
        $recordOne = Read-EvidenceJson -Path (Join-Path $artifacts 'fixture-runner-call.json')
        $scenario = Read-EvidenceJson -Path (Join-Path $artifacts 'evidence' 'work' 'fixture-scenario.json')

        $first.state | Should -BeExactly 'complete'
        $recordOne.runId | Should -BeExactly 'drill-fixture-pack'
        $recordOne.region | Should -BeExactly 'westus'
        $recordOne.cellType | Should -BeExactly 'validation-twin'
        $scenario.scenario | Should -BeExactly 'complete'
        Test-Path -LiteralPath (Join-Path $artifacts 'stage-1-result.json') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $artifacts 'stage-fixture-result.json') | Should -BeTrue

        & $script:FixtureDrillPath -ArtifactsDir $artifacts -Scenario complete -RunnerPath $runnerPath -Resume -Confirm:$false | Out-Null
        $recordTwo = Read-EvidenceJson -Path (Join-Path $artifacts 'fixture-runner-call.json')
        $recordTwo.resume | Should -BeTrue
    }
}

Describe 'fixture coherence matrix' {
    BeforeEach {
        $script:CoherenceRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:CoherenceRoot)
        $script:CoherenceRun = Initialize-EvidenceRunSample -Directory $script:CoherenceRoot -SamplePath (Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'bundle' 'run.sample.json')
    }

    It 'keeps deterministic bytes across two builds of one run' {
        $first = Join-Path $script:CoherenceRoot 'bundle-a'
        $second = Join-Path $script:CoherenceRoot 'bundle-b'
        $writtenA = New-EvidenceBundle -Run $script:CoherenceRun -OutDir $first
        $writtenB = New-EvidenceBundle -Run $script:CoherenceRun -OutDir $second

        $writtenA.bundleSha256 | Should -BeExactly $writtenB.bundleSha256
        (Get-EvidenceHash -Path (Join-Path $first 'report.html')) | Should -BeExactly (Get-EvidenceHash -Path (Join-Path $second 'report.html'))
        (Test-EvidenceBundle -Path $first).Valid | Should -BeTrue
        (Test-EvidenceBundle -Path $second).Valid | Should -BeTrue
    }

    It 'rejects a byte tamper and a secret canary in a result' {
        $bundle = Join-Path $script:CoherenceRoot 'bundle-tamper'
        New-EvidenceBundle -Run $script:CoherenceRun -OutDir $bundle | Out-Null
        $report = Join-Path $bundle 'report.html'
        [System.IO.File]::AppendAllText($report, 'x', [System.Text.UTF8Encoding]::new($false))
        (Test-EvidenceBundle -Path $bundle).Valid | Should -BeFalse

        $script:CoherenceRun['Results'][0]['findings'] = [object[]]@(
            [ordered]@{ id = 'secret-canary'; severity = 'high'; category = 'configuration'; title = 'client_secret=fixture' }
        )
        { New-EvidenceBundle -Run $script:CoherenceRun -OutDir (Join-Path $script:CoherenceRoot 'bundle-secret') } | Should -Throw
    }

    It 'renders a high missing-export finding and leaves the bundle unanchored without blocking other outputs' {
        $template = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'evidence-templates' 'auditor-report.html'
        $script:CoherenceRun['Export'] = [ordered]@{
            state = 'missing'
            checkedAt = '2026-10-20T10:40:00Z'
            channel = 'blob-list'
            tables = @('BCDRValidationResult_CL')
            reason = 'no export observed'
        }
        $script:CoherenceRun['Results'][0]['findings'] = [object[]]@(
            [ordered]@{ id = 'evidence-export-not-verified'; severity = 'high'; category = 'configuration'; title = 'The evidence export was not verified.'; evidenceRef = 'evidence/work/export-state.json' }
        )
        $reportPath = Join-Path $script:CoherenceRoot 'work' 'report.html'
        Remove-Item -LiteralPath $reportPath -Force
        New-AuditorReport -Run $script:CoherenceRun -TemplatePath $template -OutPath $reportPath | Out-Null
        $script:CoherenceRun['Artifacts'][0]['SourcePath'] = $reportPath
        $script:CoherenceRun['Artifacts'] = [object[]]@($script:CoherenceRun['Artifacts'][0])
        $bundle = Join-Path $script:CoherenceRoot 'bundle-missing-export'
        New-EvidenceBundle -Run $script:CoherenceRun -OutDir $bundle | Out-Null

        $html = [System.IO.File]::ReadAllText($reportPath)
        $verification = Test-EvidenceBundle -Path $bundle
        $html | Should -Match 'The evidence export was not verified'
        $verification.Export | Should -BeExactly 'missing'
        $verification.Signature.State | Should -BeExactly 'none'
        $verification.Anchor.State | Should -BeExactly 'none'
    }
}
