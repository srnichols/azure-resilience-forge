#Requires -Version 7.4

# The interface of RecoveryCollectors.psm1: the nine exported names, the results of the two collectors as Get-MeasuredRecovery reads them (the Describe feeds Get-MeasuredRecovery),
# the GET-only rule on the source and on the recorded calls, the evidence file and the canary that finds a name of the customer in a result. Invoke-ScanAzRest is mocked with the fake of the support file and the one
# clock of the library is replaced. Every platform shape is observed-shape, documented or derived (labels.json): nothing was validated live.

BeforeAll {
    . (Join-Path $PSScriptRoot 'RecoveryCollectorsTestSupport.ps1')
    $script:Import = Import-CollectorModule -Orchestrator
    Import-Module (Get-CollectorLibPath -Name 'MeasuredRecovery') -ErrorAction Stop
    $script:ModulePath = Get-CollectorLibPath -Name $script:CollectorModuleName
    $script:Native = [pscustomobject]@{ id = 'recovery-services-native'; version = '1.0.0'; kind = 'native' }
    $script:RsVault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate

    function Invoke-CollectorBoth {
        [CmdletBinding()]
        param(
            [object]$Timing = (Get-CollectorTimingObject),
            [object]$Point = (Get-CollectorPointObject),
            [string[]]$SourceVaultId = @($script:RsVault),
            [hashtable]$Option = @{}
        )
        $context = Get-CollectorRunContext -Timing $Timing -Point $Point -Provider $script:Native -SourceVaultId $SourceVaultId -ArtifactsDir $script:Directory
        [pscustomobject]@{ Rto = (Invoke-RtoCollector -Context $context -Options $Option); Rpo = (Invoke-RpoCollector -Context $context -Options $Option) }
    }

    function Find-CollectorCanary {
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string[]]$Name)
        [string[]]@($Name | Where-Object { $Text.Contains($_, [System.StringComparison]::OrdinalIgnoreCase) })
    }

    function Add-CollectorAnswerRoute {
        [CmdletBinding()]
        param([Parameter(Mandatory)][ValidateSet('a job that is found', 'no job', 'a 403', 'the deadline')][string]$Case)
        $jobs = '/backupJobs$'
        $point = '/recoveryPoints/[^/]+$'
        switch -CaseSensitive ($Case) {
            'a job that is found' {
                Add-CollectorRoute -Fake $script:Fake -Path $jobs -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
                Add-CollectorRoute -Fake $script:Fake -Path $point -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
            }
            'no job' {
                Add-CollectorRoute -Fake $script:Fake -Path $jobs -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
                Add-CollectorRoute -Fake $script:Fake -Path $point -Status 404
            }
            'a 403' {
                Add-CollectorRoute -Fake $script:Fake -Path $jobs -Status 403
                Add-CollectorRoute -Fake $script:Fake -Path $point -Status 403
            }
            'the deadline' {
                Add-CollectorRoute -Fake $script:Fake -Path $jobs -Deadline
                Add-CollectorRoute -Fake $script:Fake -Path $point -Deadline
            }
        }
    }
}

AfterAll {
    Remove-Module -Name MeasuredRecovery -Force -ErrorAction SilentlyContinue
    Remove-CollectorModule -State $script:Import
}

Describe 'RecoveryCollectors: the exported surface' {

    It 'exports exactly the nine documented names, and no helper' {
        $names = @((Get-Command -Module RecoveryCollectors).Name | Sort-Object)
        $names | Should -Be @('Get-BackupJobTiming', 'Get-DataProtectionJobTiming', 'Get-ForgeTimerMeasurements', 'Get-ProviderTimingGap', 'Get-RecoveryPointInfo', 'Get-SiteRecoveryJobTiming', 'Get-VaultKind', 'Invoke-RpoCollector', 'Invoke-RtoCollector')
    }

    It 'exports functions only: no variable, alias or cmdlet' {
        $module = Get-Module -Name RecoveryCollectors
        @($module.ExportedVariables.Keys) | Should -HaveCount 0
        @($module.ExportedAliases.Keys) | Should -HaveCount 0
        @($module.ExportedCmdlets.Keys) | Should -HaveCount 0
    }
}

Describe 'feeds Get-MeasuredRecovery' {
    # The results of the two collectors are what MeasuredRecovery reads: the same eight names, the registry units, the sources of the clock rules and the stage-result contract instants.

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'reads T0 from the Forge timer, the RTO from the two timers and the RPO from the age, and meets the targets of an hour and two hours' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
        $both = Invoke-CollectorBoth
        $measured = Get-MeasuredRecovery -Results @($both.Rto, $both.Rpo) -Targets @([pscustomobject]@{ rto = '1h'; rpo = '2h' })
        $measured.t0 | Should -BeExactly '2026-11-03T15:30:00Z'
        $measured.clocks.rtoData.valueSeconds | Should -Be 2400
        $measured.clocks.rtoData.source | Should -BeExactly 'forge-timer'
        $measured.clocks.rtoData.confidence | Should -BeExactly 'medium'
        $measured.clocks.rtoData.bound | Should -BeExactly 'exact'
        $measured.clocks.rpo.valueSeconds | Should -Be 4840.518
        $measured.clocks.rpo.source | Should -BeExactly 'forge-timer'
        $measured.clocks.rpo.bound | Should -BeExactly 'exact'
        @($measured.comparison | ForEach-Object { '{0}:{1}' -f $_.metric, $_.verdict } | Sort-Object) | Should -Be @('rpo:met', 'rto:met')
    }

    It 'misses a target of 30 minutes for the RTO and of 1 hour for the RPO that these results exceed' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
        $both = Invoke-CollectorBoth
        $measured = Get-MeasuredRecovery -Results @($both.Rto, $both.Rpo) -Targets @([pscustomobject]@{ rto = '30m'; rpo = '1h' })
        @($measured.comparison | ForEach-Object { '{0}:{1}' -f $_.metric, $_.verdict } | Sort-Object) | Should -Be @('rpo:missed', 'rto:missed')
    }

    It 'falls back to the job start and the job completion, as lower bounds, when the provider kept no timer; the age then starts at the job and is a platform value' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
        $both = Invoke-CollectorBoth -Timing (Get-CollectorTimingObject -Remove @('requestedAt', 'dataReadyAt'))
        $measured = Get-MeasuredRecovery -Results @($both.Rto, $both.Rpo) -Targets @([pscustomobject]@{ rto = '1h'; rpo = '2h' })
        $measured.t0 | Should -BeExactly '2026-11-03T15:30:05.1234567Z'
        $measured.clocks.rtoData.valueSeconds | Should -Be 750.5
        $measured.clocks.rtoData.source | Should -BeExactly 'platform'
        $measured.clocks.rtoData.bound | Should -BeExactly 'lower-bound'
        $measured.clocks.rpo.valueSeconds | Should -Be 4845.641
        $measured.clocks.rpo.source | Should -BeExactly 'platform'
        $measured.clocks.rpo.confidence | Should -BeExactly 'high'
        (@($measured.comparison | Where-Object { $_.metric -ceq 'rpo' })[0]).verdict | Should -BeExactly 'met'
        (@($measured.comparison | Where-Object { $_.metric -ceq 'rto' })[0]).verdict | Should -BeExactly 'unknown'
    }

    It 'reads no RTO end from a failed job: the clock has no value' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $tree['value'][0]['properties']['status'] = 'Failed'
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Status 404 -Code 'ResourceNotFound'
        $both = Invoke-CollectorBoth -Timing (Get-CollectorTimingObject -Remove @('dataReadyAt'))
        $measured = Get-MeasuredRecovery -Results @($both.Rto) -Targets @([pscustomobject]@{ rto = '1h' })
        $measured.clocks.rtoData.valueSeconds | Should -BeNullOrEmpty
        $measured.clocks.rtoData.reason | Should -BeExactly 'not-measured'
    }

    It 'reads the Backup vault clocks: the RTO from the timers, the RPO from the age of the job source point' {
        $tree = Get-CollectorTree -Name 'dp-jobs-page1.json'
        [void]$tree.Remove('nextLink')
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $dpVault = Expand-CollectorText -Text $script:CollectorDpVaultTemplate
        $point = Get-CollectorPointObject -Member @{ id = (Expand-CollectorText -Text $script:CollectorDpPointTemplate) }
        $timing = Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T15:40:00.0000000Z'; dataReadyAt = '2026-11-03T16:30:00.0000000Z' }
        $both = Invoke-CollectorBoth -Timing $timing -Point $point -SourceVaultId @($dpVault)
        $measured = Get-MeasuredRecovery -Results @($both.Rto, $both.Rpo) -Targets @([pscustomobject]@{ rto = '1h'; rpo = '2h' })
        $measured.clocks.rtoData.valueSeconds | Should -Be 3000
        $measured.clocks.rpo.valueSeconds | Should -Be 5440.518
    }

    It 'reads replication.rpo as the RPO of a Site Recovery drill when it is all that the result holds' {
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Json (Get-CollectorFixtureText -Name 'asr-replicated-items.json')
        $point = Get-CollectorPointObject -Member @{ id = (Expand-CollectorText -Text $script:CollectorAsrPointTemplate); source = 'azure-site-recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $context = Get-CollectorRunContext -Point $point -ArtifactsDir $script:Directory
        $result = Invoke-RpoCollector -Context $context -Options @{}
        $measured = Get-MeasuredRecovery -Results @($result) -Targets @([pscustomobject]@{ rpo = '1h' })
        $measured.clocks.rpo.valueSeconds | Should -Be 25
        $measured.clocks.rpo.source | Should -BeExactly 'platform'
        $measured.clocks.rpo.confidence | Should -BeExactly 'high'
    }

    It 'never makes Get-MeasuredRecovery throw InvalidResult, whatever the collectors answer: <Case>' -ForEach @(
        @{ Case = 'a job that is found' }
        @{ Case = 'no job' }
        @{ Case = 'a 403' }
        @{ Case = 'the deadline' }
    ) {
        Add-CollectorAnswerRoute -Case $Case
        $both = Invoke-CollectorBoth
        { Get-MeasuredRecovery -Results @($both.Rto, $both.Rpo) -Targets @([pscustomobject]@{ rto = '1h'; rpo = '2h' }) } | Should -Not -Throw
    }
}

Describe 'RecoveryCollectors: only GET, only through Invoke-ScanAzRest' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'passes the call set of every scenario with the default method and no body, no headers and no resource' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
        [void](Invoke-CollectorBoth -Timing (Get-CollectorTimingObject -Remove @('requestedAt')))
        $script:Fake.Calls.Count | Should -BeGreaterThan 2
        foreach ($call in $script:Fake.Calls) {
            $call.Method | Should -BeNullOrEmpty
            foreach ($name in $call.Bound) { @('Context', 'Uri', 'UriParameter') | Should -Contain $name }
        }
    }

    It 'holds no call of another method, no body, no az and no other web call in its source (an AST scan)' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        @($errors) | Should -HaveCount 0
        $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $names = @($commands | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        foreach ($forbidden in 'az', 'az.cmd', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'curl', 'wget', 'Invoke-Expression') { $names | Should -Not -Contain $forbidden }
        $calls = @($commands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzRest' })
        $calls | Should -HaveCount 1 -Because 'the one place that reads is Invoke-CollectorRead'
        $parameter = @($calls[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
        $parameter | Should -HaveCount 0 -Because 'the call is splatted from a hash table of the read function'
        $strings = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        foreach ($word in 'Method', 'Body', 'Headers', 'Resource', 'POST', 'PUT', 'PATCH', 'DELETE') { ($strings -ccontains $word) | Should -BeFalse -Because $word }
        $read = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-CollectorRead' }, $true)
        $read | Should -Not -BeNullOrEmpty
        $splat = @($read.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -like '$argument*' }, $true))
        $splat.Count | Should -BeGreaterThan 0
        foreach ($assignment in $splat) { $assignment.Left.Extent.Text | Should -Match '^\$argument(\[.UriParameter.\])?$' }
        $read.Extent.Text.Contains($calls[0].Extent.Text) | Should -BeTrue -Because 'the call is inside Invoke-CollectorRead'
        $keys = @($read.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true) | ForEach-Object { $_.KeyValuePairs } | ForEach-Object { $_.Item1.Extent.Text })
        foreach ($key in $keys) { @('Context', 'Uri', 'Ok', 'Answer') | Should -Contain $key }
    }

    It 'never reads the Activity Log and never sends a time-window filter' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match 'microsoft\.insights|eventtypes|2015-04-01|startTime ge|startTime gt|endTime le'
    }
}

Describe 'RecoveryCollectors: the evidence file' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'holds exactly the documented members, compared with what was read, in the file named after the module id, and the result points to it by file name' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $jobId = $script:RsVault + '/backupJobs/' + (Expand-CollectorText -Text '<guid-21>')
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-job-restore-completed.json')
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        $result = Invoke-RtoCollector -Context $context -Options @{ jobResourceId = $jobId }
        $result.evidence.artifactPath | Should -BeExactly 'rto-collector.evidence.json'
        $file = Join-Path $script:Directory 'rto-collector.evidence.json'
        Test-Path -LiteralPath $file | Should -BeTrue
        @(Get-ChildItem -LiteralPath $script:Directory -Filter '*.tmp') | Should -HaveCount 0
        $evidence = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        @($evidence.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'module', 'vaultKind', 'vaultSource', 'apiVersion', 'discovery', 'outcome', 'pages', 'jobsSeen', 'candidates', 'ambiguousCandidates', 'fieldsRead', 'consistency', 'tiers', 'durationFormat', 'durationConsistent', 'statusWord', 'gaps', 'failure', 'missingRole', 'jobIdSha256', 'recoveryPointIdSha256')
        $evidence.schemaVersion | Should -BeExactly '1'
        $evidence.module | Should -BeExactly 'rto-collector'
        $evidence.vaultKind | Should -BeExactly 'recovery-services'
        $evidence.vaultSource | Should -BeExactly 'restored-refs'
        $evidence.apiVersion | Should -BeExactly '2026-10-01'
        $evidence.discovery | Should -BeExactly 'explicit'
        $evidence.outcome | Should -BeExactly 'found'
        $evidence.pages | Should -Be 0
        $evidence.jobsSeen | Should -Be 1
        $evidence.candidates | Should -Be 1
        $evidence.ambiguousCandidates | Should -Be 0
        @($evidence.fieldsRead) | Should -Be @('startTime', 'endTime', 'status', 'duration')
        $evidence.durationFormat | Should -BeExactly 'iso8601'
        $evidence.durationConsistent | Should -BeTrue
        $evidence.statusWord | Should -BeExactly 'Completed'
        @($evidence.gaps) | Should -HaveCount 0
        $evidence.failure | Should -BeNullOrEmpty
        $evidence.missingRole | Should -BeNullOrEmpty
        $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($jobId))
        $evidence.jobIdSha256 | Should -BeExactly ((-join ($hash | ForEach-Object { $_.ToString('x2') })).Substring(0, 12))
        $evidence.recoveryPointIdSha256 | Should -Match '^[0-9a-f]{12}$'
    }

    It 'takes the SHA-256 prefix of the id of the job that the list matched' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        [void](Invoke-RtoCollector -Context $context -Options @{})
        $matched = $script:RsVault + '/backupJobs/' + (Expand-CollectorText -Text '<guid-21>')
        $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($matched))
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json).jobIdSha256 | Should -BeExactly ((-join ($hash | ForEach-Object { $_.ToString('x2') })).Substring(0, 12))
    }

    It 'writes no file and gives no evidence member when the context holds no artifacts folder' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $built = Get-CollectorRunContext -ArtifactsDir $script:Directory
        $context = $built.PSObject.Copy()
        $context.PSObject.Properties.Remove('ArtifactsDir')
        $result = Invoke-RtoCollector -Context $context -Options @{}
        $result.coverage.state | Should -BeExactly 'complete'
        $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
    }

    It 'replaces the file of an earlier run and leaves no temporary file' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        [void](Invoke-RtoCollector -Context $context -Options @{})
        [void](Invoke-RtoCollector -Context $context -Options @{})
        @(Get-ChildItem -LiteralPath $script:Directory) | Should -HaveCount 1
    }

    It 'writes one file for each module, each named by its module id' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
        [void](Invoke-CollectorBoth)
        @(Get-ChildItem -LiteralPath $script:Directory | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('rpo-collector.evidence.json', 'rto-collector.evidence.json')
    }

    It 'refuses a file that would land outside the folder, and writes nothing' {
        InModuleScope RecoveryCollectors -Parameters @{ Folder = $script:Directory } {
            $evidence = [ordered]@{ schemaVersion = '1' }
            Write-CollectorEvidence -Directory $Folder -ModuleId ('..' + [System.IO.Path]::DirectorySeparatorChar + 'outside') -Evidence $evidence | Should -BeNullOrEmpty
            Test-Path -LiteralPath $Folder | Should -BeFalse
            Test-Path -LiteralPath (Join-Path (Split-Path -Parent $Folder) ('outside' + $script:EvidenceFileSuffix)) | Should -BeFalse
        }
    }

    It 'writes nothing for -Preflight and for a run that read nothing' {
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        [void](Invoke-RtoCollector -Context $context -Options @{} -Preflight)
        [void](Invoke-RpoCollector -Context $context -Options @{} -Preflight)
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
        $script:Fake.Calls | Should -HaveCount 0
    }
}

Describe 'RecoveryCollectors: no name of the customer in a result, a finding or the evidence (a canary)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
        $script:Names = @{}
        foreach ($number in 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19) { $script:Names[$number] = Get-CollectorCanaryName -Prefix ('n' + $number) }
    }

    It 'finds a canary in a text that holds it and in no text that does not (the check can fail)' {
        $name = $script:Names[4]
        Find-CollectorCanary -Text "a result about $($name.ToUpperInvariant())" -Name @($name) | Should -Be @($name)
        Find-CollectorCanary -Text 'a result about nothing' -Name @($name) | Should -HaveCount 0
    }

    It 'holds no name in the result, the findings or the evidence of the Recovery Services path: <Case>' -ForEach @(
        @{ Case = 'a found job'; Status = 'Completed' }
        @{ Case = 'a failed job'; Status = 'Failed' }
        @{ Case = 'an unavailable run'; Status = $null }
    ) {
        $names = $script:Names
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json' -NameMap $names)
        if ($null -ne $Status) { $tree['value'][0]['properties']['status'] = $Status }
        if ($null -eq $Status) { Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 403 -Code 'AuthorizationFailed' }
        else { Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree) }
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json' -NameMap $names)
        $vault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate -Name $names
        $point = Get-CollectorPointObject -Member @{ id = (Expand-CollectorText -Text $script:CollectorRsPointTemplate -Name $names) }
        $both = Invoke-CollectorBoth -Point $point -SourceVaultId @($vault)
        $text = (ConvertTo-Json -InputObject $both -Depth 10) + (Get-ChildItem -LiteralPath $script:Directory | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join ''
        Find-CollectorCanary -Text $text -Name @($names.Values) | Should -HaveCount 0
    }

    It 'holds no name in the result or the evidence of the Backup vault and Site Recovery paths' {
        $names = $script:Names
        $dpVault = Expand-CollectorText -Text $script:CollectorDpVaultTemplate -Name $names
        $tree = Get-CollectorTree -Name 'dp-jobs-page1.json' -NameMap $names
        [void]$tree.Remove('nextLink')
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $dpPoint = Get-CollectorPointObject -Member @{ id = (Expand-CollectorText -Text $script:CollectorDpPointTemplate -Name $names) }
        $dp = Invoke-CollectorBoth -Timing (Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T15:40:00.0000000Z' }) -Point $dpPoint -SourceVaultId @($dpVault)
        $script:Fake = New-CollectorFake
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Json (Get-CollectorFixtureText -Name 'asr-jobs.json' -NameMap $names)
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Json (Get-CollectorFixtureText -Name 'asr-replicated-items.json' -NameMap $names)
        $rsVault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate -Name $names
        $asrPoint = Get-CollectorPointObject -Member @{ id = (Expand-CollectorText -Text $script:CollectorAsrPointTemplate -Name $names); source = 'azure-site-recovery' }
        $sr = Invoke-CollectorBoth -Timing (Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T15:49:00.0000000Z' }) -Point $asrPoint -SourceVaultId @($rsVault)
        $text = (ConvertTo-Json -InputObject @($dp, $sr) -Depth 10) + (Get-ChildItem -LiteralPath $script:Directory | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join ''
        Find-CollectorCanary -Text $text -Name @($names.Values) | Should -HaveCount 0
        $dp.Rto.coverage.state | Should -BeExactly 'complete' -Because 'the canary names were matched, so the run read the fixture'
        $sr.Rto.coverage.state | Should -BeExactly 'complete'
    }

    It 'holds no name in the message of a failure that is not a 403: only two tokens' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 500 -Code 'InternalServerError'
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Status 500 -Code 'InternalServerError'
        $vault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate -Name $script:Names
        $point = Get-CollectorPointObject -Member @{ id = (Expand-CollectorText -Text $script:CollectorRsPointTemplate -Name $script:Names) }
        $result = Invoke-CollectorBoth -Point $point -SourceVaultId @($vault)
        $text = (ConvertTo-Json -InputObject $result -Depth 10) + (Get-ChildItem -LiteralPath $script:Directory | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join ''
        Find-CollectorCanary -Text $text -Name @($script:Names.Values) | Should -HaveCount 0
        $result.Rto.coverage.reason | Should -BeExactly 'engine-error'
    }
}
