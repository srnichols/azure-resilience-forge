#Requires -Version 7.4
#Requires -Modules Pester

# The public Tier A chain fits its documents one into the next:
#   discovery report -> recommendation -> install plan and verification report, with ingest paths behind the report sources.
#   - fixtures/chain/ holds one chain that the real engines generated once from a synthetic report. The tests rebuild each document from the one before it and compare it with the committed one,
#     so a change of an engine that is not a change of the fixture fails here. The documents validate against the three real schemas; the recommendation has none and goes through
#     Test-ConnectRecommendation. A second chain starts from a connected machine and ends at the builder, which refuses to write a plan with no step.
#   - Every recommended step is in the plan with the kind and the venue of step-contract.json. The builder never writes skip-satisfied; a plan file that carries it must match a fact that the report shows.
#   - The words of the report schema are the words that the recommender decides; the words that are not decisions (unknown, a check that could not run, null) give the finding discovery-incomplete.
#   - The provider-<slug> checks of discovery reach the plan builder as discoveryChecks, and the namespaces that the plan needs are the ones that discovery probes.
#   - No source has a preview kind, and the recommender and ingest rules agree on every source that the schema allows.
# Each rule is a function of Coherence.Support.ps1 and the planted cases prove that it refuses made-up input. Nothing here reaches Azure: the probes of the install module are the seams of
# ConnectInstall.Support.ps1, and the recommender and the ingest rules read nothing.

BeforeDiscovery {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixture = Join-Path $root 'tests' 'hybrid-connect' 'fixtures'
    $reportFile = @(Get-ChildItem -LiteralPath (Join-Path $fixture 'discovery' 'synthetic') -Filter 'synthetic-report-*.json' -File) +
        @(Get-ChildItem -LiteralPath (Join-Path $fixture 'recommend' 'synthetic') -Filter '*.json' -File) +
        @(Get-Item -LiteralPath (Join-Path $fixture 'chain' 'report.json'))
    $script:ReportRow = @($reportFile | Sort-Object -Property FullName | ForEach-Object { @{ ReportName = [System.IO.Path]::GetRelativePath($fixture, $_.FullName).Replace('\', '/'); ReportPath = $_.FullName } })
}

BeforeAll {
    # The set-up of the install tests comes first: it takes the snapshot of the loaded modules that Exit-InstallSupport puts back, and it loads the kit, the offline guard and the install module.
    . (Join-Path $PSScriptRoot 'ConnectInstall.Support.ps1')
    . (Join-Path $PSScriptRoot 'Coherence.Support.ps1')
    foreach ($module in 'ConnectDiscovery', 'ConnectRecommend', 'IngestPath', 'StageModule.Common', 'StageProfile', 'StageOrchestrator') {
        Import-Module (Join-Path $script:LibDir "$module.psm1") -ErrorAction Stop
    }
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures'
    $script:ChainDir = Join-Path $script:FixtureDir 'chain'
    $script:DiscoverySchemaPath = Join-Path $script:SchemaDir 'connect-discovery-report.schema.json'
    $script:RecommendScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'connect-recommend.ps1'
    $script:DenyTerm = @([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'recommend' 'deny-terms.txt')) -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
    $script:Contract = @{}
    foreach ($row in @((Read-CoherenceJson -Path (Join-Path $script:FixtureDir 'install' 'step-contract.json'))['steps'])) { $script:Contract[[string]$row['id']] = $row }

    function Get-ChainFile {
        param([Parameter(Mandatory)][string]$Name)
        Join-Path $script:ChainDir $Name
    }

    function Get-ChainText {
        param([Parameter(Mandatory)][string]$Path)
        [System.IO.File]::ReadAllText($Path).Replace("`r`n", "`n")
    }

    function ConvertTo-ChainCompact {
        param([AllowNull()][object]$Value)
        ConvertTo-Json -InputObject $Value -Depth 20 -Compress
    }

    function ConvertTo-ChainTable {
        param([AllowNull()][object]$Value)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 20) -AsHashtable -Depth 20
    }

    function Get-ChainReportTable {
        param([Parameter(Mandatory)][ValidateSet('both-complete', 'azure-only')][string]$World)
        Read-CoherenceJson -Path (Join-Path $script:FixtureDir 'discovery' 'synthetic' "synthetic-report-$World.json")
    }

    # Every report of the group as { Name, Path, Table }: the synthetic discovery reports, the synthetic reports of the recommender and the report of the chain.
    function Get-ChainFixtureReport {
        $file = @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureDir 'discovery' 'synthetic') -Filter 'synthetic-report-*.json' -File) +
            @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureDir 'recommend' 'synthetic') -Filter '*.json' -File) +
            @(Get-Item -LiteralPath (Join-Path $script:ChainDir 'report.json'))
        foreach ($entry in @($file | Sort-Object -Property FullName)) {
            [pscustomobject]@{
                Name  = [System.IO.Path]::GetRelativePath($script:FixtureDir, $entry.FullName).Replace('\', '/')
                Path  = $entry.FullName
                Table = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($entry.FullName)) -AsHashtable -Depth 20)
            }
        }
    }

    function Build-ChainPlan {
        param([Parameter(Mandatory)][AllowNull()][object]$Recommendation, [hashtable]$Option = @{}, [string]$PlanId = 'chain-test-plan')
        $folder = Join-Path $TestDrive ('plan-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        $path = Join-Path $folder 'plan.json'
        $null = New-ConnectInstallPlan -Recommendation $Recommendation -Options $Option -PlanPath $path -PlanId $PlanId
        $path
    }

    function Get-StepRecommendation {
        param([Parameter(Mandatory)][string[]]$StepId)
        $step = foreach ($id in $StepId) { [ordered]@{ id = $id; kind = [string]$script:Contract[$id]['kind']; runsOn = [string]$script:Contract[$id]['runsOn']; why = 'why'; prerequisite = 'prerequisite'; maturity = 'ga' } }
        [ordered]@{ tier = 'A'; partnerRequired = $false; steps = @($step); optional = @(); findings = @() }
    }

    # The shared contract sentence, written again here and independent of the module.
    function Get-ChainExpectedOverall {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check)
        $state = @($Check | ForEach-Object { $_.state })
        if ($state -ccontains 'fail') { return 'fail' }
        if (@($state | Where-Object { $_ -cne 'not-applicable' }).Count -eq 0) { return 'incomplete' }
        if (@($Check | Where-Object { $_.state -ceq 'unavailable' -and $_.reason -cne 'manual-steps' }).Count -gt 0) { return 'incomplete' }
        if (@($Check | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { return 'partial' }
        'pass'
    }

    # Every kind, protocol and file system that the report schema allows for a source, as one combination each (a share with no protocol is one too); unknown is a word of its own.
    function Get-ChainSourceCombo {
        $property = (Read-CoherenceJson -Path $script:DiscoverySchemaPath)['$defs']['source']['properties']
        $protocol = [string[]]@($property['protocol']['enum'])
        $fileSystem = [string[]]@($property['fileSystem']['enum'])
        foreach ($kind in @($property['kind']['enum'] | Where-Object { $_ -cne 'unknown' })) {
            switch -CaseSensitive ($kind) {
                'smb-share' { foreach ($word in (@('') + @($protocol | Where-Object { $_.StartsWith('smb', [System.StringComparison]::Ordinal) }))) { [pscustomobject]@{ Kind = $kind; Protocol = $word; FileSystem = '' } } }
                'nfs-export' { foreach ($word in (@('') + @($protocol | Where-Object { $_.StartsWith('nfs', [System.StringComparison]::Ordinal) }))) { [pscustomobject]@{ Kind = $kind; Protocol = $word; FileSystem = '' } } }
                'windows-volume' { foreach ($word in $fileSystem) { [pscustomobject]@{ Kind = $kind; Protocol = ''; FileSystem = $word } } }
                default { [pscustomobject]@{ Kind = $kind; Protocol = ''; FileSystem = '' } }
            }
        }
    }

    # The ingest mapping for a combination: an NTFS volume goes to File Sync, SMB 1 goes nowhere, everything else goes to Storage Mover.
    function Get-ChainExpectedIngest {
        param([Parameter(Mandatory)][pscustomobject]$Combo)
        $smb1 = $Combo.Protocol -ceq 'smb1'
        $module = ''
        if (-not $smb1) { $module = $(if ($Combo.Kind -ceq 'windows-volume' -and $Combo.FileSystem -ceq 'ntfs') { 'file-sync-ingest' } else { 'storage-mover-ingest' }) }
        [pscustomobject]@{ Module = $module; Smb1 = $smb1 }
    }
}

AfterAll {
    Exit-InstallSupport
}

Describe 'chain 1, a machine with no Arc agent: each document is rebuilt from the one before it' {

    BeforeAll {
        Register-InstallSeam
        Reset-InstallState
        $script:ReportFile = Get-ChainFile -Name 'report.json'
        $script:Report = Read-ConnectRecommendReport -Path $script:ReportFile
        $script:Recommendation = Get-ConnectRecommendation -Report $script:Report
        $recipe = Read-CoherenceJson -Path (Get-ChainFile -Name 'plan-options.json')
        $planOption = $recipe['options']
        $planOption['discoveryChecks'] = @($script:Report.connectivity.checks)
        $script:PlanFile = Join-Path $TestDrive 'chain-plan.json'
        $null = New-ConnectInstallPlan -Recommendation $script:Recommendation -Options $planOption -PlanPath $script:PlanFile -PlanId ([string]$recipe['planId'])
        # The three probes that the plan reads: the machine is connected, every endpoint is reachable, Defender for Servers is on the free tier (a manual step is pending).
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 7; Unreachable = 0 } }
        Set-SeamAnswer 'Get-ConnectDefenderTier' { 'Free' }
        $script:Verification = Test-ConnectInstall -PlanPath $script:PlanFile
    }

    BeforeEach {
        Reset-InstallState
    }

    AfterEach {
        @($script:Unscripted).Count | Should -Be 0 -Because ('a probe was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'starts from the synthetic discovery report with its subscription written as a word and its agent version as three numbers, and the report is valid' {
        $source = Get-ChainText -Path (Join-Path $script:FixtureDir 'discovery' 'synthetic' 'synthetic-report-azure-only.json')
        (Get-ChainText -Path $script:ReportFile) | Should -BeExactly $source.Replace('00000000-0000-0000-0000-000000000000', 'sub-example').Replace('1.68.0.0', '1.68.0')
        Test-Json -Json ([System.IO.File]::ReadAllText($script:ReportFile)) -SchemaFile $script:DiscoverySchemaPath | Should -BeTrue
        (Test-ConnectDiscoveryReport -Report $script:Report).valid | Should -BeTrue
    }

    It 'rebuilds the committed recommendation from the report, and it obeys the rules of Tier A and the deny list' {
        $committed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-ChainFile -Name 'recommendation.json'))) -Depth 20
        (ConvertTo-ChainCompact -Value $script:Recommendation) | Should -BeExactly (ConvertTo-ChainCompact -Value $committed)
        $check = Test-ConnectRecommendation -Recommendation $committed -DenyTerm $script:DenyTerm
        $check.valid | Should -BeTrue -Because (@($check.problems) -join '; ')
        (@($committed.steps | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'arc-onboard,connectivity-validate,defender-review'
    }

    It 'rebuilds the committed plan from the recommendation, byte for byte, and it validates against the plan schema' {
        (Get-ChainText -Path $script:PlanFile) | Should -BeExactly (Get-ChainText -Path (Get-ChainFile -Name 'plan.json'))
        Test-Json -Json ([System.IO.File]::ReadAllText((Get-ChainFile -Name 'plan.json'))) -SchemaFile $script:PlanSchemaPath | Should -BeTrue
    }

    It 'rebuilds the committed verification report from the plan, and it validates against its schema' {
        $committed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-ChainFile -Name 'verification.json'))) -Depth 20
        (ConvertTo-ChainCompact -Value $script:Verification) | Should -BeExactly (ConvertTo-ChainCompact -Value $committed)
        Test-Json -Json ([System.IO.File]::ReadAllText((Get-ChainFile -Name 'verification.json'))) -SchemaFile $script:ReportSchemaPath | Should -BeTrue
    }

    It 'keeps every recommended step in the plan with the kind and the venue of the step contract' {
        $problem = @(Get-CoherenceChainStepProblem -Recommendation (ConvertTo-ChainTable -Value $script:Recommendation) -Plan (Read-CoherenceJson -Path (Get-ChainFile -Name 'plan.json')) -Contract $script:Contract)
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'never writes skip-satisfied: every step is planned or blocked, and the step without its options is the one that is blocked for customer-config' {
        $plan = Read-CoherenceJson -Path (Get-ChainFile -Name 'plan.json')
        foreach ($step in @($plan['steps'])) { $step['status'] | Should -BeIn @('planned', 'blocked') }
        $blocked = @($plan['steps'] | Where-Object { $_['status'] -ceq 'blocked' })
        $blocked | Should -HaveCount 1
        $blocked[0]['id'] | Should -BeExactly 'arc-onboard'
        $blocked[0]['precondition'] | Should -Match 'customer-config'
        @(Get-CoherenceSkipSatisfiedProblem -Plan $plan -Report (Read-CoherenceJson -Path $script:ReportFile)) | Should -BeNullOrEmpty
    }

    It 'has no skip-satisfied in the function that builds a plan' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
        $function = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'New-ConnectInstallPlan' }, $true))
        $function | Should -HaveCount 1
        $word = @($function[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -ceq 'skip-satisfied' }, $true))
        $word | Should -HaveCount 0
    }

    It 'applies a check of the verification exactly when the plan has a step that the check reads' {
        $need = [ordered]@{
            'arc-connected'     = @('arc-onboard', 'arc-gateway-create', 'arc-gateway-attach', 'connectivity-validate')
            'arc-gateway'       = @('arc-gateway-create', 'arc-gateway-attach')
            'endpoints'         = @('connectivity-validate')
            'mars-installed'    = @('mars-install')
            'mars-registered'   = @('mars-register', 'mars-encrypt')
            'passphrase-secret' = @('mars-register', 'mars-encrypt')
            'mars-policy'       = @('mars-policy')
            'defender-state'    = @('defender-review')
        }
        $planStep = @(@((Read-CoherenceJson -Path (Get-ChainFile -Name 'plan.json'))['steps']) | ForEach-Object { [string]$_['id'] })
        (@($script:Verification.checks | ForEach-Object { $_.id }) -join ',') | Should -BeExactly (@($need.Keys) -join ',')
        foreach ($check in @($script:Verification.checks)) {
            $applies = @($need[[string]$check.id] | Where-Object { $_ -cin $planStep }).Count -gt 0
            ($check.state -cne 'not-applicable') | Should -Be $applies -Because "the check $($check.id)"
        }
    }

    It 'gives the overall word that the checks give: the pending manual step of Defender makes it partial' {
        $script:Verification.overall | Should -BeExactly (Get-ChainExpectedOverall -Check @($script:Verification.checks))
        $script:Verification.overall | Should -BeExactly 'partial'
    }

    It 'gives a finding for each step of the plan, and for each optional item and finding of the answer, from the same report' {
        $artifacts = Join-Path $TestDrive 'chain-artifacts'
        $context = New-StageContext -Stage 'protect' -RunId 'connect-20261110090000' -SubscriptionId '00000000-0000-0000-0000-000000000000' -Region 'global' -SourceCellRg 'connect-scope' -TwinRg 'connect-no-twin' -CellType 'validation-twin' -ArtifactsDir $artifacts
        $result = & $script:RecommendScriptPath -Context $context -Options @{ reportPath = $script:ReportFile }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $planned = @(@((Read-CoherenceJson -Path (Get-ChainFile -Name 'plan.json'))['steps']) | ForEach-Object { [string]$_['id'] } | Where-Object { $_ -cne 'provider-register' })
        $stepFinding = @($result.findings | Where-Object { $_.id -clike 'step-*' } | ForEach-Object { $_.id.Substring(5) })
        ($stepFinding -join ',') | Should -BeExactly ($planned -join ',')
        $expected = @($script:Recommendation.steps | ForEach-Object { 'step-' + $_.id }) + @($script:Recommendation.optional | ForEach-Object { 'optional-' + $_.id }) + @($script:Recommendation.findings | ForEach-Object { [string]$_.id })
        (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly ($expected -join ',')
        foreach ($finding in @($result.findings)) {
            $finding.category | Should -BeExactly 'configuration'
            $finding.severity | Should -BeExactly $(if ($finding.id -ceq 'discovery-incomplete') { 'low' } else { 'info' })
        }
        $written = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $artifacts 'connect-recommend' 'recommendation.json'))) -Depth 20
        (ConvertTo-ChainCompact -Value $written) | Should -BeExactly (ConvertTo-ChainCompact -Value $script:Recommendation)
    }

    It 'calls the sections that hold unknown or unreadable words incomplete, and names exactly those' {
        $incomplete = @($script:Recommendation.findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
        $incomplete | Should -HaveCount 1
        (@($incomplete[0].sections) -join ',') | Should -BeExactly 'host,connectivity,backup'
    }
}

Describe 'chain 2, a connected machine that both halves of discovery read: there is nothing to install' {

    BeforeAll {
        $script:BothReport = Get-ChainReportTable -World 'both-complete'
        $script:BothRecommendation = Get-ConnectRecommendation -Report $script:BothReport
    }

    It 'recommends no step, only optional items and findings, and the recommendation obeys the rules of Tier A and the deny list' {
        @($script:BothRecommendation.steps) | Should -HaveCount 0
        @($script:BothRecommendation.optional).Count | Should -BeGreaterThan 0
        @($script:BothRecommendation.findings | Where-Object { $_.id -ceq 'discovery-incomplete' }) | Should -HaveCount 0
        $check = Test-ConnectRecommendation -Recommendation $script:BothRecommendation -DenyTerm $script:DenyTerm
        $check.valid | Should -BeTrue -Because (@($check.problems) -join '; ')
    }

    It 'makes the builder refuse with ConnectConfigError and write no file' {
        $path = Join-Path $TestDrive 'no-plan.json'
        $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:BothRecommendation -Options @{} -PlanPath $path }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        Test-Path -LiteralPath $path | Should -BeFalse
    }

    It 'shows the fact of every step that has one, so a plan that marks all of them skip-satisfied is accepted (the planted good case)' {
        $step = foreach ($id in 'arc-onboard', 'arc-gateway-create', 'arc-gateway-attach', 'connectivity-validate', 'mars-install', 'mars-register', 'defender-review') { @{ id = $id; status = 'skip-satisfied' } }
        @(Get-CoherenceSkipSatisfiedProblem -Plan @{ steps = @($step) } -Report $script:BothReport) | Should -BeNullOrEmpty
    }
}

Describe 'every report of the group: the recommendation obeys Tier A, and its plan keeps the step contract' {

    It 'turns the report <ReportName> into a recommendation that passes the checks, and into a plan with the contract kind and venue of each step, or into a refusal when it has no step' -ForEach $script:ReportRow {
        $table = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($ReportPath)) -AsHashtable -Depth 20
        $recommendation = Get-ConnectRecommendation -Report $table
        $check = Test-ConnectRecommendation -Recommendation $recommendation -DenyTerm $script:DenyTerm
        $check.valid | Should -BeTrue -Because (@($check.problems) -join '; ')
        if (@($recommendation.steps).Count -eq 0) {
            (Get-Failure { New-ConnectInstallPlan -Recommendation $recommendation -Options @{} -PlanPath (Join-Path $TestDrive 'refused-plan.json') }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            return
        }
        $plan = Read-CoherenceJson -Path (Build-ChainPlan -Recommendation $recommendation)
        $problem = @(Get-CoherenceChainStepProblem -Recommendation (ConvertTo-ChainTable -Value $recommendation) -Plan $plan -Contract $script:Contract)
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
        foreach ($step in @($plan['steps'])) { $step['status'] | Should -BeIn @('planned', 'blocked') }
        foreach ($item in @($recommendation.steps)) {
            Test-CoherenceStepFactShown -StepId ([string]$item.id) -Report $table | Should -BeFalse -Because "the report already shows the fact of the step $($item.id)"
        }
    }

    It 'recommends every step id of the contract in some report, with the kind and the venue that the contract gives it' {
        $seen = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        $problem = [System.Collections.Generic.List[string]]::new()
        foreach ($entry in @(Get-ChainFixtureReport)) {
            $recommendation = ConvertTo-ChainTable -Value (Get-ConnectRecommendation -Report $entry.Table -Options @{ allowPreviewSources = $true; preferGateway = $true })
            foreach ($item in (@($recommendation['steps']) + @($recommendation['optional']))) {
                $id = [string]$item['id']
                if (-not $script:Contract.ContainsKey($id)) { continue }
                [void]$seen.Add($id)
                if ($item['kind'] -cne $script:Contract[$id]['kind'] -or $item['runsOn'] -cne $script:Contract[$id]['runsOn']) { $problem.Add("$id in $($entry.Name) differs from the step contract") }
            }
        }
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
        $missing = @($script:Contract.Keys | Where-Object { $_ -cne 'provider-register' -and -not $seen.Contains($_) })
        $missing | Should -BeNullOrEmpty -Because ('no report recommends: ' + ($missing -join ', '))
    }
}

Describe 'the rules of the chain refuse made-up input' {

    It 'refuses a plan against its recommendation: <Case>' -ForEach @(
        @{ Case = 'a recommended step that the plan lacks'; Expect = 'is not in the plan exactly once'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @() } }
        @{ Case = 'a plan step with another venue than the contract'; Expect = 'plan step arc-onboard differs from the step contract'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'control' }) } }
        @{ Case = 'a plan step with another kind than the contract'; Expect = 'plan step arc-onboard differs from the step contract'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'manual-guided'; runsOn = 'host' }) } }
        @{ Case = 'a recommended step with another kind than the contract'; Expect = 'recommended step arc-onboard differs from the step contract'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'manual-guided'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }) } }
        @{ Case = 'a recommended step with another venue than the contract'; Expect = 'recommended step arc-onboard differs from the step contract'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'control' }); optional = @() }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }) } }
        @{ Case = 'a recommended step that the contract does not know'; Expect = 'has no row in the step contract'; Recommendation = @{ steps = @(@{ id = 'made-up-step'; kind = 'automated'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @(@{ id = 'made-up-step'; kind = 'automated'; runsOn = 'host' }) } }
        @{ Case = 'a plan step that nobody recommended'; Expect = 'are not the recommended steps in their order'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }, @{ id = 'mars-policy'; kind = 'manual-guided'; runsOn = 'host' }) } }
        @{ Case = 'the steps in another order'; Expect = 'are not the recommended steps in their order'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }, @{ id = 'defender-review'; kind = 'manual-guided'; runsOn = 'control' }); optional = @() }; Plan = @{ steps = @(@{ id = 'defender-review'; kind = 'manual-guided'; runsOn = 'control' }, @{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }) } }
        @{ Case = 'a step that the plan holds twice'; Expect = 'is not in the plan exactly once'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }, @{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }) } }
        @{ Case = 'provider-register after another step'; Expect = 'provider-register is not the first step of the plan'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }); optional = @() }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }, @{ id = 'provider-register'; kind = 'manual-guided'; runsOn = 'control' }) } }
        @{ Case = 'an optional item that became a step of the plan'; Expect = 'optional item mabs-protect is a step of the plan'; Recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }); optional = @(@{ id = 'mabs-protect'; kind = 'manual-guided'; runsOn = 'host' }) }; Plan = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }, @{ id = 'mabs-protect'; kind = 'manual-guided'; runsOn = 'host' }) } }
    ) {
        $problem = @(Get-CoherenceChainStepProblem -Recommendation $Recommendation -Plan $Plan -Contract $script:Contract)
        ($problem -join ';') | Should -Match ([regex]::Escape($Expect))
    }

    It 'accepts a plan that keeps the recommended steps, with provider-register in front' {
        $recommendation = @{ steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }, @{ id = 'defender-review'; kind = 'manual-guided'; runsOn = 'control' }); optional = @(@{ id = 'mabs-protect'; kind = 'manual-guided'; runsOn = 'host' }) }
        $plan = @{ steps = @(@{ id = 'provider-register'; kind = 'manual-guided'; runsOn = 'control' }, @{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host' }, @{ id = 'defender-review'; kind = 'manual-guided'; runsOn = 'control' }) }
        @(Get-CoherenceChainStepProblem -Recommendation $recommendation -Plan $plan -Contract $script:Contract) | Should -BeNullOrEmpty
    }

    It 'refuses skip-satisfied for <Step> when the report shows no such fact: <World>, and accepts it when the report does: <Accepted>' -ForEach @(
        @{ Step = 'arc-onboard'; World = 'azure-only'; Accepted = 'both-complete' }
        @{ Step = 'arc-gateway-create'; World = 'azure-only'; Accepted = 'both-complete' }
        @{ Step = 'arc-gateway-attach'; World = 'azure-only'; Accepted = 'both-complete' }
        @{ Step = 'connectivity-validate'; World = 'azure-only'; Accepted = 'both-complete' }
        @{ Step = 'mars-install'; World = 'azure-only'; Accepted = 'both-complete' }
        @{ Step = 'mars-register'; World = 'azure-only'; Accepted = 'both-complete' }
        @{ Step = 'defender-review'; World = 'azure-only'; Accepted = 'both-complete' }
    ) {
        $plan = @{ steps = @(@{ id = $Step; status = 'skip-satisfied' }) }
        $refused = @(Get-CoherenceSkipSatisfiedProblem -Plan $plan -Report (Get-ChainReportTable -World $World))
        ($refused -join ';') | Should -Match ([regex]::Escape("step $Step is skip-satisfied and the report does not show its fact"))
        @(Get-CoherenceSkipSatisfiedProblem -Plan $plan -Report (Get-ChainReportTable -World $Accepted)) | Should -BeNullOrEmpty
    }

    It 'refuses skip-satisfied for <Step> against any report, because a report holds no fact for it' -ForEach @(
        @{ Step = 'mars-encrypt' }
        @{ Step = 'mars-policy' }
        @{ Step = 'mabs-protect' }
        @{ Step = 'provider-register' }
    ) {
        $plan = @{ steps = @(@{ id = $Step; status = 'skip-satisfied' }) }
        foreach ($world in 'azure-only', 'both-complete') {
            @(Get-CoherenceSkipSatisfiedProblem -Plan $plan -Report (Get-ChainReportTable -World $world)).Count | Should -Be 1
        }
    }

    It 'asks nothing of a step that is planned or blocked, and shows the connectivity fact only for a connected machine whose endpoints all pass' {
        $azure = Get-ChainReportTable -World 'azure-only'
        @(Get-CoherenceSkipSatisfiedProblem -Plan @{ steps = @(@{ id = 'arc-onboard'; status = 'planned' }, @{ id = 'mars-install'; status = 'blocked' }) } -Report $azure) | Should -BeNullOrEmpty
        $both = Get-ChainReportTable -World 'both-complete'
        Test-CoherenceStepFactShown -StepId 'connectivity-validate' -Report $both | Should -BeTrue
        $both['arc']['state'] = 'disconnected'
        Test-CoherenceStepFactShown -StepId 'connectivity-validate' -Report $both | Should -BeFalse
        $both['arc']['state'] = 'connected'
        $both['connectivity']['checks'][0]['state'] = 'fail'
        Test-CoherenceStepFactShown -StepId 'connectivity-validate' -Report $both | Should -BeFalse
        foreach ($notPass in 'unavailable', 'not-applicable') {
            $both['connectivity']['checks'][0]['state'] = $notPass
            Test-CoherenceStepFactShown -StepId 'connectivity-validate' -Report $both | Should -BeFalse -Because "an endpoint check in the state $notPass is not a pass"
        }
        $both['connectivity']['checks'][0]['state'] = 'pass'
        $both['connectivity']['checks'] = @()
        Test-CoherenceStepFactShown -StepId 'connectivity-validate' -Report $both | Should -BeFalse
    }

    It 'shows the gateway fact only when the report names an attached gateway: a blank text, an empty text, nothing and a number are not shown' {
        $both = Get-ChainReportTable -World 'both-complete'
        foreach ($stepId in 'arc-gateway-create', 'arc-gateway-attach') {
            Test-CoherenceStepFactShown -StepId $stepId -Report $both | Should -BeTrue
            foreach ($gateway in @('   ', '', $null, 7)) {
                $both['arc']['gatewayId'] = $gateway
                Test-CoherenceStepFactShown -StepId $stepId -Report $both | Should -BeFalse -Because "the gateway id [$gateway] is no attached gateway"
            }
            $both = Get-ChainReportTable -World 'both-complete'
        }
    }

    It 'rejects a recommendation that carries a partner key or a deny-list term: <Case>' -ForEach @(
        @{ Case = 'a member partner at the root'; Mutation = 'root' }
        @{ Case = 'a member partnerId in a step'; Mutation = 'step' }
        @{ Case = 'a member partner in a finding'; Mutation = 'finding' }
        @{ Case = 'a deny-list term in a text'; Mutation = 'text' }
        @{ Case = 'a deny-list term as a member name'; Mutation = 'name' }
    ) {
        $recommendation = ConvertTo-ChainTable -Value (Get-ConnectRecommendation -Report (Get-ChainReportTable -World 'azure-only'))
        (Test-ConnectRecommendation -Recommendation $recommendation -DenyTerm $script:DenyTerm).valid | Should -BeTrue
        switch -CaseSensitive ($Mutation) {
            'root' { $recommendation['partner'] = 'x' }
            'step' { $recommendation['steps'][0]['partnerId'] = 'x' }
            'finding' { $recommendation['findings'][0]['partner'] = 'x' }
            'text' { $recommendation['steps'][0]['why'] = 'Back up with ' + $script:DenyTerm[0] + ' for this machine.' }
            'name' { $recommendation['steps'][0][$script:DenyTerm[1]] = 'x' }
        }
        $check = Test-ConnectRecommendation -Recommendation $recommendation -DenyTerm $script:DenyTerm
        $check.valid | Should -BeFalse
        ($check.problems -join ';') | Should -Match 'partner member|deny-list term|member that is not allowed'
    }

    It 'refuses a plan for a recommendation that requires a partner, with ConnectConfigError and no file' {
        $recommendation = Get-StepRecommendation -StepId 'arc-onboard'
        $recommendation['partnerRequired'] = $true
        $path = Join-Path $TestDrive 'partner-plan.json'
        (Get-Failure { New-ConnectInstallPlan -Recommendation $recommendation -Options @{} -PlanPath $path }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        Test-Path -LiteralPath $path | Should -BeFalse
    }

    It 'refuses the discovery report with a partner key, and a recommendation made from it echoes no partner member' {
        $file = Join-Path $script:FixtureDir 'discovery' 'synthetic' 'synthetic-bad-partner-key.json'
        (Test-ConnectDiscoveryReport -Report (Read-ConnectRecommendReport -Path $file)).valid | Should -BeFalse
        Test-Json -Json ([System.IO.File]::ReadAllText($file)) -SchemaFile $script:DiscoverySchemaPath -ErrorAction SilentlyContinue | Should -BeFalse
        $recommendation = Get-ConnectRecommendation -Report (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file)) -AsHashtable -Depth 20)
        (ConvertTo-ChainCompact -Value $recommendation) | Should -Not -Match 'partner(?!Required)'
        (Test-ConnectRecommendation -Recommendation $recommendation -DenyTerm $script:DenyTerm).valid | Should -BeTrue
    }
}

Describe 'provider checks: discovery and the plan builder name a resource provider alike' {

    BeforeAll {
        $script:StepNamespace = @(InModuleScope -ModuleName ConnectInstall { $script:StepDefinition | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Namespace = [string[]]@($_.Namespace) } } })
        $script:ProbedNamespace = @(InModuleScope -ModuleName ConnectDiscovery { [string[]]@($script:ProviderNamespace) })
    }

    It 'probes in discovery every namespace that a step of the plan needs' {
        $needed = @($script:StepNamespace | ForEach-Object { $_.Namespace } | Sort-Object -Unique)
        $needed.Count | Should -BeGreaterThan 0
        foreach ($namespace in $needed) { $script:ProbedNamespace | Should -Contain $namespace }
    }

    It 'gives the check of a namespace the slug that the plan builder reads: lower case, each run of other characters one dash' {
        $problem = [System.Collections.Generic.List[string]]::new()
        foreach ($namespace in $script:ProbedNamespace) {
            $id = InModuleScope -ModuleName ConnectDiscovery -Parameters @{ Namespace = $namespace } -ScriptBlock { 'provider-' + (ConvertTo-ConnectEndpointSlug -Value $Namespace) }
            $slug = 'provider-' + ([regex]::Replace($namespace.ToLowerInvariant(), '[^a-z0-9]+', '-')).Trim('-')
            if ($id -cne $slug) { $problem.Add("${namespace}: discovery names its check $id and the rule says $slug") }
        }
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'puts provider-register in front of the plan when discovery says that a provider of a step is not registered, and not when it is registered, and keeps the checks out of the file' {
        $problem = [System.Collections.Generic.List[string]]::new()
        $tried = 0
        foreach ($entry in @($script:StepNamespace | Where-Object { $_.Namespace.Count -gt 0 })) {
            foreach ($namespace in $entry.Namespace) {
                $id = InModuleScope -ModuleName ConnectDiscovery -Parameters @{ Namespace = $namespace } -ScriptBlock { 'provider-' + (ConvertTo-ConnectEndpointSlug -Value $Namespace) }
                foreach ($state in 'fail', 'pass') {
                    $tried++
                    $check = @(@{ id = $id; state = $state; reason = $(if ($state -ceq 'fail') { 'not-registered' } else { '' }) })
                    $plan = Read-CoherenceJson -Path (Build-ChainPlan -Recommendation (Get-StepRecommendation -StepId $entry.Id) -Option @{ discoveryChecks = $check })
                    $planned = @($plan['steps'])
                    $stepId = @($planned | ForEach-Object { [string]$_['id'] })
                    $first = $stepId[0]
                    if ($state -ceq 'fail') {
                        if ($first -cne 'provider-register') { $problem.Add("$($entry.Id) with $namespace not registered: the plan starts with $first") }
                        elseif (-not ([string]$planned[0]['precondition']).Contains($namespace)) { $problem.Add("$($entry.Id): provider-register does not name $namespace") }
                    }
                    elseif ($stepId -ccontains 'provider-register') { $problem.Add("$($entry.Id) with $namespace registered: the plan holds provider-register") }
                    if ((ConvertTo-ChainCompact -Value $plan) -match 'discoveryChecks') { $problem.Add("$($entry.Id): the plan holds the discovery checks") }
                }
            }
        }
        $tried | Should -BeGreaterThan 4
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'adds provider-register once only, and not for a check of another provider' {
        $recommendation = Get-StepRecommendation -StepId 'arc-onboard', 'defender-review'
        $check = @(@{ id = 'provider-microsoft-hybridcompute'; state = 'fail'; reason = 'not-registered' }, @{ id = 'provider-microsoft-security'; state = 'fail'; reason = 'not-registered' }, @{ id = 'provider-microsoft-scvmm'; state = 'fail'; reason = 'not-registered' })
        $plan = Read-CoherenceJson -Path (Build-ChainPlan -Recommendation $recommendation -Option @{ discoveryChecks = $check })
        (@($plan['steps']) | Where-Object { $_['id'] -ceq 'provider-register' }) | Should -HaveCount 1
        $first = @($plan['steps'])[0]
        $first['id'] | Should -BeExactly 'provider-register'
        $first['precondition'] | Should -BeExactly 'not-registered: Microsoft.HybridCompute, Microsoft.Security'
    }
}

Describe 'the words of the report schema are the words that the recommender decides' {

    BeforeAll {
        # Plants one word into the report of a connected machine that both halves read (it has no finding discovery-incomplete) and asks the recommender.
        function Get-PlantedIncomplete {
            param([Parameter(Mandatory)][pscustomobject]$Spec, [AllowNull()][object]$Word)
            $report = Get-ChainReportTable -World 'both-complete'
            switch -CaseSensitive ($Spec.Shape) {
                'member' {
                    $holder = $report
                    foreach ($part in ($Spec.Parent -split '\.')) { $holder = $holder[$part] }
                    $holder[$Spec.Member] = $Word
                }
                'check' { $report['connectivity']['checks'][0]['state'] = $Word }
                'limit' { $report['limits'] = @(@{ id = $Word }) }
                'source' {
                    $source = @{ kind = $Word; name = 'made-up' }
                    if ($Word -ceq 'windows-volume') { $source['fileSystem'] = 'ntfs' }
                    $report['sources'] = @($source)
                }
            }
            $found = @((Get-ConnectRecommendation -Report $report).findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
            , $found
        }
    }

    It 'gives the connected machine that both halves read no finding discovery-incomplete' {
        $found = @((Get-ConnectRecommendation -Report (Get-ChainReportTable -World 'both-complete')).findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
        $found | Should -HaveCount 0
    }

    It 'decides every word of the schema and gives discovery-incomplete for the words that are not decisions: unknown, an unavailable check, null' {
        $definition = (Read-CoherenceJson -Path $script:DiscoverySchemaPath)['$defs']
        $spec = @(
            [pscustomobject]@{ Shape = 'member'; Section = 'host'; Parent = 'host'; Member = 'os'; Enum = @($definition['host']['properties']['os']['enum']); NotDecision = @() }
            [pscustomobject]@{ Shape = 'member'; Section = 'host'; Parent = 'host'; Member = 'hypervisor'; Enum = @($definition['host']['properties']['hypervisor']['enum']); NotDecision = @('unknown') }
            [pscustomobject]@{ Shape = 'member'; Section = 'arc'; Parent = 'arc'; Member = 'state'; Enum = @($definition['arc']['properties']['state']['enum']); NotDecision = @() }
            [pscustomobject]@{ Shape = 'member'; Section = 'defender'; Parent = 'defender'; Member = 'state'; Enum = @($definition['defender']['properties']['state']['enum']); NotDecision = @('unknown') }
            [pscustomobject]@{ Shape = 'check'; Section = 'connectivity'; Parent = ''; Member = ''; Enum = @($definition['check']['properties']['state']['enum']); NotDecision = @('unavailable') }
            [pscustomobject]@{ Shape = 'limit'; Section = 'limits'; Parent = ''; Member = ''; Enum = @($definition['limit']['properties']['id']['enum']); NotDecision = @() }
            [pscustomobject]@{ Shape = 'source'; Section = 'sources'; Parent = ''; Member = ''; Enum = @($definition['source']['properties']['kind']['enum']); NotDecision = @('unknown') }
        )
        $problem = [System.Collections.Generic.List[string]]::new()
        $words = 0
        foreach ($entry in $spec) {
            foreach ($word in $entry.Enum) {
                $words++
                $found = Get-PlantedIncomplete -Spec $entry -Word $word
                $isDecision = $null -ne $word -and $word -cnotin $entry.NotDecision
                $shown = $(if ($null -eq $word) { 'null' } else { [string]$word })
                if ($isDecision -and $found.Count -gt 0) { $problem.Add("$($entry.Section): the word $shown is in the schema and the recommender cannot decide it") }
                if (-not $isDecision -and ($found.Count -ne 1 -or (@($found[0].sections) -join ',') -cne $entry.Section)) { $problem.Add("$($entry.Section): the word $shown is not a decision and does not give discovery-incomplete for $($entry.Section)") }
            }
        }
        $words | Should -BeGreaterThan 25
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'gives a word outside the schema and a missing section discovery-incomplete too: <Case>' -ForEach @(
        @{ Case = 'a host with another operating system'; Parent = 'host'; Member = 'os'; Word = 'plan9'; Section = 'host' }
        @{ Case = 'an arc state in capitals'; Parent = 'arc'; Member = 'state'; Word = 'Connected'; Section = 'arc' }
        @{ Case = 'a defender state with a space'; Parent = 'defender'; Member = 'state'; Word = 'enabled '; Section = 'defender' }
    ) {
        $report = Get-ChainReportTable -World 'both-complete'
        $report[$Parent][$Member] = $Word
        $found = @((Get-ConnectRecommendation -Report $report).findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
        $found | Should -HaveCount 1
        (@($found[0].sections) -join ',') | Should -BeExactly $Section
    }

    It 'gives a report that lacks a whole section discovery-incomplete for that section' {
        foreach ($section in 'host', 'arc', 'connectivity', 'backup', 'defender', 'sources', 'limits') {
            $report = Get-ChainReportTable -World 'both-complete'
            $report.Remove($section)
            $found = @((Get-ConnectRecommendation -Report $report).findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
            $found | Should -HaveCount 1 -Because "the section $section is missing"
            (@($found[0].sections) -join ',') | Should -BeExactly $section
        }
    }

    It 'names the unknown source of a report in sections, and the unknown hypervisor and Defender state of a report in host and defender' {
        $report = Get-ChainReportTable -World 'both-complete'
        $report['host']['hypervisor'] = 'unknown'
        $report['defender']['state'] = 'unknown'
        $report['sources'] = @(@{ kind = 'unknown'; name = 'made-up' })
        $found = @((Get-ConnectRecommendation -Report $report).findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
        $found | Should -HaveCount 1
        (@($found[0].sections) -join ',') | Should -BeExactly 'host,defender,sources'
        Test-Json -Json (ConvertTo-ChainCompact -Value $report) -SchemaFile $script:DiscoverySchemaPath | Should -BeTrue
    }
}

Describe 'the mapping from a source to an ingest path: the recommender and the ingest rules agree' {

    It 'covers every kind, protocol and file system that the schema allows, and the kinds are the four that the recommender decides' {
        $combo = @(Get-ChainSourceCombo)
        (@($combo | ForEach-Object { $_.Kind } | Sort-Object -Unique) -join ',') | Should -BeExactly 'nfs-export,s3-bucket,smb-share,windows-volume'
        $combo.Count | Should -Be 12
        $schema = (Read-CoherenceJson -Path $script:DiscoverySchemaPath)['$defs']['source']['properties']
        foreach ($word in @($schema['protocol']['enum'])) { @($combo | Where-Object { $_.Protocol -ceq $word }) | Should -HaveCount 1 }
        foreach ($word in @($schema['fileSystem']['enum'])) { @($combo | Where-Object { $_.FileSystem -ceq $word }) | Should -HaveCount 1 }
    }

    It 'sends every source to the ingest module that the rules name, with the same finding for SMB 1, from both modules' {
        $problem = [System.Collections.Generic.List[string]]::new()
        foreach ($combo in @(Get-ChainSourceCombo)) {
            $label = '{0}/{1}/{2}' -f $combo.Kind, $combo.Protocol, $combo.FileSystem
            $source = @{ kind = $combo.Kind }
            if ($combo.Protocol.Length -gt 0) { $source['protocol'] = $combo.Protocol }
            if ($combo.FileSystem.Length -gt 0) { $source['fileSystem'] = $combo.FileSystem }
            $report = Get-ChainReportTable -World 'both-complete'
            $report['limits'] = @()
            $report['sources'] = @($source + @{ name = 'made-up' })
            $recommendation = ConvertTo-ChainTable -Value (Get-ConnectRecommendation -Report $report)
            if (@($recommendation['findings'] | Where-Object { $_['id'] -ceq 'discovery-incomplete' }).Count -gt 0) { $problem.Add("$label : the recommender cannot decide the source") }
            $recommended = Get-CoherenceRecommenderIngestOutcome -Recommendation $recommendation
            $ingest = Get-CoherenceIngestPathOutcome -Answer (Get-IngestPathRecommendation -Source $source)
            $expected = Get-ChainExpectedIngest -Combo $combo
            if ($recommended.Module -cne $expected.Module -or $recommended.Smb1 -ne $expected.Smb1) { $problem.Add("$label : the recommender says '$($recommended.Module)' (smb1 $($recommended.Smb1)) and the rule says '$($expected.Module)' (smb1 $($expected.Smb1))") }
            if ($ingest.Module -cne $expected.Module -or $ingest.Smb1 -ne $expected.Smb1) { $problem.Add("$label : the ingest rules say '$($ingest.Module)' (smb1 $($ingest.Smb1)) and the rule says '$($expected.Module)' (smb1 $($expected.Smb1))") }
            foreach ($line in @(Get-CoherenceIngestMappingProblem -Recommended $recommended -Ingest $ingest)) { $problem.Add("$label : $line") }
        }
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'refuses two outcomes that disagree: <Case>' -ForEach @(
        @{ Case = 'an NTFS volume that the recommender sends to Storage Mover'; Module = 'storage-mover-ingest'; Smb1 = $false; IngestModule = 'file-sync-ingest'; IngestSmb1 = $false; Expect = "ingest module 'storage-mover-ingest' and the ingest rules name 'file-sync-ingest'" }
        @{ Case = 'a share that the ingest rules send nowhere'; Module = 'storage-mover-ingest'; Smb1 = $false; IngestModule = ''; IngestSmb1 = $false; Expect = "name ''" }
        @{ Case = 'an SMB 1 share that only the ingest rules stop'; Module = 'storage-mover-ingest'; Smb1 = $false; IngestModule = ''; IngestSmb1 = $true; Expect = 'smb1-unsupported' }
        @{ Case = 'an SMB 1 share that only the recommender stops'; Module = ''; Smb1 = $true; IngestModule = ''; IngestSmb1 = $false; Expect = 'smb1-unsupported' }
    ) {
        $recommended = [pscustomobject]@{ Module = $Module; Smb1 = $Smb1 }
        $ingest = [pscustomobject]@{ Module = $IngestModule; Smb1 = $IngestSmb1 }
        (@(Get-CoherenceIngestMappingProblem -Recommended $recommended -Ingest $ingest) -join ';') | Should -Match ([regex]::Escape($Expect))
    }

    It 'accepts two outcomes that agree' {
        $outcome = [pscustomobject]@{ Module = 'file-sync-ingest'; Smb1 = $false }
        @(Get-CoherenceIngestMappingProblem -Recommended $outcome -Ingest ([pscustomobject]@{ Module = 'file-sync-ingest'; Smb1 = $false })) | Should -BeNullOrEmpty
    }

    It 'reads the ingest module of the recommender from the optional item, and for file-sync-unsupported from the one module that the remediation names' {
        $item = @{ optional = @(@{ id = 'file-sync-ingest' }); findings = @() }
        (Get-CoherenceRecommenderIngestOutcome -Recommendation $item).Module | Should -BeExactly 'file-sync-ingest'
        $named = @{ optional = @(); findings = @(@{ id = 'file-sync-unsupported'; remediation = 'Use an SMB share with Azure Storage Mover (module storage-mover-ingest).' }) }
        (Get-CoherenceRecommenderIngestOutcome -Recommendation $named).Module | Should -BeExactly 'storage-mover-ingest'
        $silent = @{ optional = @(); findings = @(@{ id = 'file-sync-unsupported'; remediation = 'Use an SMB share.' }) }
        (Get-CoherenceRecommenderIngestOutcome -Recommendation $silent).Module | Should -BeExactly ''
        $both = @{ optional = @(); findings = @(@{ id = 'file-sync-unsupported'; remediation = 'Use (module storage-mover-ingest) or (module file-sync-ingest).' }) }
        (Get-CoherenceRecommenderIngestOutcome -Recommendation $both).Module | Should -BeExactly ''
        (Get-CoherenceRecommenderIngestOutcome -Recommendation @{ optional = @(); findings = @(@{ id = 'smb1-unsupported'; remediation = 'x' }) }).Smb1 | Should -BeTrue
    }

    It 'knows the preview kinds in the ingest rules only: with the option they get a path labelled preview, without it a finding, and the recommender cannot decide them' {
        foreach ($kind in 'gcs-bucket', 'fsx-smb-share') {
            $without = Get-IngestPathRecommendation -Source @{ kind = $kind }
            $without.recommendation | Should -BeExactly 'none'
            @($without.findings | ForEach-Object { $_.id }) | Should -Contain 'preview-source-disabled'
            $with = Get-IngestPathRecommendation -Source @{ kind = $kind } -Options @{ allowPreviewSources = $true }
            $with.maturity | Should -BeExactly 'preview'
            $report = Get-ChainReportTable -World 'both-complete'
            $report['sources'] = @(@{ kind = $kind; name = 'made-up' })
            $found = @((Get-ConnectRecommendation -Report $report -Options @{ allowPreviewSources = $true }).findings | Where-Object { $_.id -ceq 'discovery-incomplete' })
            $found | Should -HaveCount 1
            (@($found[0].sections) -join ',') | Should -BeExactly 'sources'
        }
    }
}

Describe 'no source that discovery writes has a preview word' {

    It 'has no preview kind in the schema, none in the kinds that the code of discovery writes, and none in a fixture of the group' {
        $preview = @(InModuleScope -ModuleName IngestPath { [string[]]@($script:PreviewKind) })
        $preview | Should -Contain 'gcs-bucket'
        $kind = @((Read-CoherenceJson -Path $script:DiscoverySchemaPath)['$defs']['source']['properties']['kind']['enum'])
        @($kind | Where-Object { $_ -cin $preview }) | Should -HaveCount 0
        $literal = Get-CoherenceSourceKindLiteral -Text ([System.IO.File]::ReadAllText((Join-Path $script:LibDir 'ConnectDiscovery.psm1')))
        (@($literal) -join ',') | Should -BeExactly 'nfs-export,smb-share,windows-volume'
        @($literal | Where-Object { $_ -cin $preview -or $_ -cnotin $kind }) | Should -HaveCount 0
        $problem = [System.Collections.Generic.List[string]]::new()
        foreach ($entry in @(Get-ChainFixtureReport)) {
            foreach ($source in @($entry.Table['sources'])) {
                if ($source -isnot [System.Collections.IDictionary]) { continue }
                foreach ($member in $source.Keys) {
                    $text = [string]$source[$member]
                    if ($text -cin $preview -or $text -match '(?i)preview') { $problem.Add("$($entry.Name): a source holds the word $text") }
                }
            }
        }
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'finds a preview kind in made-up code, so that the rule can fail' {
        (Get-CoherenceSourceKindLiteral -Text "`$a = [ordered]@{ kind = 'gcs-bucket'; name = `$n }") | Should -Contain 'gcs-bucket'
        (Get-CoherenceSourceKindLiteral -Text "`$a = @{ Kind = 'x'; other = 'y' }") | Should -HaveCount 0
        { Get-CoherenceSourceKindLiteral -Text 'function {' } | Should -Throw
    }
}
