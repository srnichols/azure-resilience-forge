#Requires -Version 7.4
#Requires -Modules Pester

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'Module-scope Pester mocks need one fixture table visible from this test scope and AfterAll removes it.')]
param()

BeforeDiscovery {
    $script:MissingRuleCase = @(
        @{ File = 'rule-valid.json'; Label = 'a rule aimed at another destination'; Account = 'stevidence0002'; Reason = 'destination-mismatch' }
        @{ File = 'rule-disabled.json'; Label = 'a disabled rule'; Account = 'stevidence0001'; Reason = 'rule-disabled' }
        @{ File = 'rule-wrong-account.json'; Label = 'the wrong account'; Account = 'stevidence0001'; Reason = 'destination-mismatch' }
        @{ File = 'rule-unsupported-table.json'; Label = 'an unsupported table'; Account = 'stevidence0001'; Reason = 'table-not-supported' }
    )
}

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDirectory = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDirectory 'EvidenceExport.psm1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'export'
    $script:OutcomePath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'api' 'outcome.json'
    $script:EntrypointPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'evidence-export.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'evidence-export.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    Import-Module (Join-Path $script:LibDirectory 'StageModule.Common.psm1')
    Import-Module $script:ModulePath

    $script:Context = [pscustomobject]@{
        WorkspaceResourceId = '/subscriptions/synthetic/resourceGroups/rg-observe/providers/Microsoft.OperationalInsights/workspaces/law-synthetic'
        DeadlineUtc         = [datetime]::new(2026, 10, 20, 12, 30, 0, [System.DateTimeKind]::Utc)
    }
    $script:Now = [datetime]::new(2026, 10, 20, 12, 0, 0, [System.DateTimeKind]::Utc)

    $global:XEvidenceExportFixture = @{}
    foreach ($fixtureFile in @(Get-ChildItem -LiteralPath $script:FixtureRoot -Filter '*.json')) {
        $global:XEvidenceExportFixture[$fixtureFile.Name] = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($fixtureFile.FullName)) -Depth 20
    }
    $global:XEvidenceSelectedExportFixture = $null

    function Get-ThrownError {
        [CmdletBinding()]
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script }
        catch { return $_ }
        $null
    }

    function Read-StateFile {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Root)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $Root 'evidence' 'work' 'export-state.json'))) -Depth 10
    }
}

AfterAll {
    Remove-Variable -Name XEvidenceExportFixture, XEvidenceSelectedExportFixture -Scope Global -ErrorAction SilentlyContinue
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Get-EvidenceExportState: export rule' {
    BeforeEach {
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest { throw 'unexpected Azure REST call' }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceContainerList { throw 'unexpected container list call' }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceBlobList { throw 'unexpected blob list call' }
    }

    It 'returns missing when the workspace has no export rule' {
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter {
            $Uri -match '/dataExports\?'
        } { [pscustomobject]@{ value = @() } }
        $state = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -NowUtc $script:Now
        $state.state | Should -BeExactly 'missing'
        $state.reason | Should -BeExactly 'rule-missing'
        $state.channel | Should -BeExactly 'none'
    }

    It 'returns missing for <Label>' -ForEach $script:MissingRuleCase {
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture[$File]
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter {
            $Uri -match '/dataExports\?'
        } { $global:XEvidenceSelectedExportFixture }
        $state = Get-EvidenceExportState -Context $script:Context -Account $Account -SupportedTable @('BCDRValidationResult_CL') -NowUtc $script:Now
        $state.state | Should -BeExactly 'missing'
        $state.reason | Should -BeExactly $Reason
    }

    It 'uses the documented Forge result table when no -SupportedTable is given: a recorded list is not the source of the default' {
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture['rule-valid.json']
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter {
            $Uri -match '/dataExports\?'
        } { $global:XEvidenceSelectedExportFixture }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceContainerList {
            [pscustomobject]@{ Items = @([pscustomobject]@{ Account = 'stevidence0001'; Name = 'am-BCDRValidationResult_CL'; LastModified = '2026-10-20T11:00:00Z' }); Truncated = $false }
        }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceBlobList {
            [pscustomobject]@{ Items = @([pscustomobject]@{ Account = 'stevidence0001'; Container = 'am-BCDRValidationResult_CL'; Name = 'row.json'; Length = 100; LastModified = '2026-10-20T11:05:00Z' }); Truncated = $false }
        }
        $state = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -NowUtc $script:Now
        $state.state | Should -BeExactly 'verified'
        $state.tables | Should -Be @('BCDRValidationResult_CL')
    }

    It 'stays fail-closed for a table outside the default list and for an explicit empty list' -ForEach @(
        @{ File = 'rule-unsupported-table.json'; Explicit = $false; Label = 'a table outside the default list' }
        @{ File = 'rule-valid.json'; Explicit = $true; Label = 'an explicit empty list' }
    ) {
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture[$File]
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter {
            $Uri -match '/dataExports\?'
        } { $global:XEvidenceSelectedExportFixture }
        $state = if ($Explicit) { Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @() -NowUtc $script:Now }
        else { Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -NowUtc $script:Now }
        $state.state | Should -BeExactly 'missing' -Because $Label
        $state.reason | Should -BeExactly 'table-not-supported'
    }

    It 'makes the data-export read through Invoke-ScanAzRest with the pinned API version' {
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture['rule-valid.json']
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter {
            $Method -ceq 'GET' -and $Uri -match '/dataExports\?api-version=2026-03-01$'
        } { $global:XEvidenceSelectedExportFixture }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceContainerList { [pscustomobject]@{ Items = @(); Truncated = $false } }
        $null = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -Observation 'blob-list' -NowUtc $script:Now
        Should -Invoke -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter {
            $Method -ceq 'GET' -and $Uri -match '/dataExports\?api-version=2026-03-01$'
        }
    }
}

Describe 'Get-EvidenceExportState: observation channels' {
    BeforeEach {
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest { throw 'unexpected Azure REST call' }
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter { $Uri -match '/dataExports\?' } {
            $global:XEvidenceExportFixture['rule-valid.json']
        }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceContainerList { throw 'unexpected container list call' }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceBlobList { throw 'unexpected blob list call' }
    }

    It 'verifies a metrics observation with positive records and zero failures' {
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture['metrics-observed.json']
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter { $Uri -match '/providers/microsoft\.insights/metrics\?' } {
            $global:XEvidenceSelectedExportFixture
        }
        $state = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -Observation 'metrics' -LookbackMinutes 120 -NowUtc $script:Now
        $state.state | Should -BeExactly 'verified'
        $state.channel | Should -BeExactly 'metrics'
        $state.observedAt | Should -BeExactly '2026-10-20T11:00:00Z'
        $state.tables | Should -Be @('BCDRValidationResult_CL')
    }

    It 'returns missing with the pinned reason when no metrics observation exists' {
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture['metrics-empty.json']
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter { $Uri -match '/providers/microsoft\.insights/metrics\?' } {
            $global:XEvidenceSelectedExportFixture
        }
        $state = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -Observation 'metrics' -LookbackMinutes 120 -NowUtc $script:Now
        $state.state | Should -BeExactly 'missing'
        $state.reason | Should -BeExactly 'no export observed'
        $state.channel | Should -BeExactly 'metrics'
    }

    It 'verifies a blob observation only below an am- container inside the lookback window' {
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceContainerList {
            [pscustomobject]@{ Items = @([pscustomobject]@{ Account = 'stevidence0001'; Name = 'am-BCDRValidationResult_CL'; LastModified = '2026-10-20T11:00:00Z' }); Truncated = $false }
        }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceBlobList {
            [pscustomobject]@{ Items = @([pscustomobject]@{ Account = 'stevidence0001'; Container = 'am-BCDRValidationResult_CL'; Name = 'row.json'; Length = 100; LastModified = '2026-10-20T11:05:00Z' }); Truncated = $false }
        }
        $state = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -Observation 'blob-list' -LookbackMinutes 120 -NowUtc $script:Now
        $state.state | Should -BeExactly 'verified'
        $state.channel | Should -BeExactly 'blob-list'
        $state.observedAt | Should -BeExactly '2026-10-20T11:05:00Z'
    }

    It 'returns missing for an old blob or one outside an am- container' {
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceContainerList {
            [pscustomobject]@{ Items = @([pscustomobject]@{ Account = 'stevidence0001'; Name = 'ordinary-container'; LastModified = '2026-10-20T11:50:00Z' }); Truncated = $false }
        }
        $state = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -Observation 'blob-list' -LookbackMinutes 120 -NowUtc $script:Now
        $state.state | Should -BeExactly 'missing'
        $state.reason | Should -BeExactly 'no export observed'
    }

    It 'does not call an export missing when the listing that found nothing stopped at its limit, and still trusts a blob that was seen' -ForEach @(
        @{ Label = 'the container list was cut'; ContainersCut = $true; BlobsCut = $false; Recent = $false; Expected = 'missing'; ExpectedReason = 'listing-truncated' }
        @{ Label = 'the blob list was cut'; ContainersCut = $false; BlobsCut = $true; Recent = $false; Expected = 'missing'; ExpectedReason = 'listing-truncated' }
        @{ Label = 'a list was cut but a recent blob was seen'; ContainersCut = $false; BlobsCut = $true; Recent = $true; Expected = 'verified'; ExpectedReason = '' }
        @{ Label = 'nothing was cut and nothing was seen'; ContainersCut = $false; BlobsCut = $false; Recent = $false; Expected = 'missing'; ExpectedReason = 'no export observed' }
    ) {
        $global:XEvidenceSelectedExportFixture = [pscustomobject]@{ ContainersCut = $ContainersCut; BlobsCut = $BlobsCut; Recent = $Recent }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceContainerList {
            [pscustomobject]@{ Items = @([pscustomobject]@{ Account = 'stevidence0001'; Name = 'am-BCDRValidationResult_CL'; LastModified = '2026-10-20T11:00:00Z' }); Truncated = [bool]$global:XEvidenceSelectedExportFixture.ContainersCut }
        }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceBlobList {
            $modified = if ($global:XEvidenceSelectedExportFixture.Recent) { '2026-10-20T11:05:00Z' } else { '2026-10-19T01:00:00Z' }
            [pscustomobject]@{ Items = @([pscustomobject]@{ Account = 'stevidence0001'; Container = 'am-BCDRValidationResult_CL'; Name = 'row.json'; Length = 100; LastModified = $modified }); Truncated = [bool]$global:XEvidenceSelectedExportFixture.BlobsCut }
        }
        $observed = Get-EvidenceExportState -Context $script:Context -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -Observation 'blob-list' -LookbackMinutes 120 -NowUtc $script:Now
        $observed.state | Should -BeExactly $Expected
        if ($ExpectedReason.Length -gt 0) { $observed.reason | Should -BeExactly $ExpectedReason }
    }

    It 'reads only and leaves the given artifacts directory unchanged' {
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter { $Uri -match '/dataExports\?' } { [pscustomobject]@{ value = @() } }
        $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName + ':' + $_.Length })
        $null = Get-EvidenceExportState -Context ([pscustomobject]@{ WorkspaceResourceId = $script:Context.WorkspaceResourceId; ArtifactsDir = $TestDrive }) -Account 'stevidence0001' -SupportedTable @('BCDRValidationResult_CL') -NowUtc $script:Now
        $after = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName + ':' + $_.Length })
        ($after -join "`n") | Should -BeExactly ($before -join "`n")
    }
}

Describe 'Invoke-EvidenceExport: the score stage module' {
    BeforeEach {
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportState { throw 'unexpected export state call' }
    }

    It 'writes export-state.json and returns a complete stage-module result for a verified export' {
        $artifacts = Join-Path $TestDrive 'artifacts'
        [void][System.IO.Directory]::CreateDirectory($artifacts)
        $state = [pscustomobject][ordered]@{ state = 'verified'; checkedAt = '2026-10-20T12:00:00Z'; channel = 'blob-list'; tables = @('BCDRValidationResult_CL'); observedAt = '2026-10-20T11:05:00Z' }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportState { $state }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportNow { $script:Now }
        $context = [pscustomobject]@{ WorkspaceResourceId = $script:Context.WorkspaceResourceId; ArtifactsDir = $artifacts; DeadlineUtc = $script:Context.DeadlineUtc }
        $result = Invoke-EvidenceExport -Context $context -Options @{ account = 'stevidence0001' }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'complete'
        $result.module.id | Should -BeExactly 'evidence-export'
        $result.evidence.artifactPath | Should -BeExactly 'evidence/work/export-state.json'
        $statePath = Join-Path $artifacts 'evidence' 'work' 'export-state.json'
        $statePath | Should -Exist
        ([System.IO.File]::ReadAllText($statePath) | ConvertFrom-Json -Depth 10).state | Should -BeExactly 'verified'
    }

    It 'writes the missing state and returns unavailable(export-missing) with one high configuration finding' {
        $artifacts = Join-Path $TestDrive 'missing-artifacts'
        [void][System.IO.Directory]::CreateDirectory($artifacts)
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportState {
            [pscustomobject][ordered]@{ state = 'missing'; checkedAt = '2026-10-20T12:00:00Z'; channel = 'blob-list'; tables = @('BCDRValidationResult_CL'); reason = 'no export observed' }
        }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportNow { $script:Now }
        $context = [pscustomobject]@{ WorkspaceResourceId = $script:Context.WorkspaceResourceId; ArtifactsDir = $artifacts; DeadlineUtc = $script:Context.DeadlineUtc }
        $result = Invoke-EvidenceExport -Context $context -Options @{ account = 'stevidence0001' }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'export-missing'
        @($result.findings).Count | Should -Be 1
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].category | Should -BeExactly 'configuration'
        Test-Path -LiteralPath (Join-Path $artifacts 'evidence' 'work' 'export-state.json') | Should -BeTrue
    }

    It 'returns partial(item-limit) with the high finding and writes the missing state when the listing that found nothing was cut' {
        $artifacts = Join-Path $TestDrive 'truncated-artifacts'
        [void][System.IO.Directory]::CreateDirectory($artifacts)
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportState {
            [pscustomobject][ordered]@{ state = 'missing'; checkedAt = '2026-10-20T12:00:00Z'; channel = 'blob-list'; tables = @('BCDRValidationResult_CL'); reason = 'listing-truncated' }
        }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportNow { $script:Now }
        $context = [pscustomobject]@{ WorkspaceResourceId = $script:Context.WorkspaceResourceId; ArtifactsDir = $artifacts; DeadlineUtc = $script:Context.DeadlineUtc }
        $result = Invoke-EvidenceExport -Context $context -Options @{ account = 'stevidence0001' }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'item-limit'
        $result.coverage.scope.inspected | Should -BeLessThan $result.coverage.scope.total
        @($result.findings | Where-Object { $_.id -ceq 'evidence-export-not-verified' -and $_.severity -ceq 'high' }).Count | Should -Be 1
        $written = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $artifacts 'evidence' 'work' 'export-state.json'))) -Depth 10
        $written.state | Should -BeExactly 'missing'
        $written.reason | Should -BeExactly 'listing-truncated'
    }

    It 'maps a 403 to unavailable(rbac) and a deadline to unavailable(timeout)' {
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportNow { $script:Now }
        $context = [pscustomobject]@{ WorkspaceResourceId = $script:Context.WorkspaceResourceId; ArtifactsDir = $TestDrive; DeadlineUtc = $script:Context.DeadlineUtc }
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportState {
            throw [ScanAzRestFailed]::new(1, 403, $null, [string[]]@(), 'forbidden')
        }
        $forbidden = Invoke-EvidenceExport -Context $context -Options @{ account = 'stevidence0001' }
        $forbidden.coverage.reason | Should -BeExactly 'rbac'

        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportState {
            throw [ScanDeadlineExceeded]::new('deadline')
        }
        $timedOut = Invoke-EvidenceExport -Context $context -Options @{ account = 'stevidence0001' }
        $timedOut.coverage.reason | Should -BeExactly 'timeout'
    }

    It 'returns unavailable(customer-config) and a preflight row without reading Azure' {
        $context = [pscustomobject]@{ ArtifactsDir = $TestDrive }
        $row = Invoke-EvidenceExport -Context $context -Options @{} -Preflight
        $row.id | Should -BeExactly 'customer-config'
        $row.ok | Should -BeFalse
        $result = Invoke-EvidenceExport -Context $context -Options @{}
        $result.coverage.reason | Should -BeExactly 'customer-config'
        Should -Invoke -ModuleName EvidenceExport -CommandName Get-EvidenceExportState -Times 0 -Exactly
    }

    It 'writes nothing and returns not-applicable(whatif) under -WhatIf' {
        $artifacts = Join-Path $TestDrive 'whatif-artifacts'
        [void][System.IO.Directory]::CreateDirectory($artifacts)
        $context = [pscustomobject]@{ WorkspaceResourceId = $script:Context.WorkspaceResourceId; ArtifactsDir = $artifacts; DeadlineUtc = $script:Context.DeadlineUtc }
        $result = Invoke-EvidenceExport -Context $context -Options @{ account = 'stevidence0001' } -WhatIf
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $result.coverage.reason | Should -BeExactly 'whatif'
        @(Get-ChildItem -LiteralPath $artifacts -Recurse -File).Count | Should -Be 0
        Should -Invoke -ModuleName EvidenceExport -CommandName Get-EvidenceExportState -Times 0 -Exactly
    }
}

Describe 'evidence-export product defaults: nothing mocked but the Azure seams and the clock' {
    BeforeAll {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath)) -Depth 20 -AsHashtable
        $script:DescriptorDefault = $descriptor['options']['defaults']
        # unverified: the real container name of an exported table. A real storage container name is lowercase, so the committed hand-written name am-BCDRValidationResult_CL cannot be one; the storage seam refuses it.
        $script:ContainersJson = '[{"name":"am-bcdrvalidationresult-cl","properties":{"lastModified":"2026-10-20T11:00:00Z"}},{"name":"ordinary-container","properties":{"lastModified":"2026-10-20T10:00:00Z"}}]'
        $script:BlobsJson = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'blobs-recent.json'))
    }

    BeforeEach {
        $script:DefaultArtifacts = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:DefaultArtifacts)
        $script:DefaultContext = [pscustomobject]@{ WorkspaceResourceId = $script:Context.WorkspaceResourceId; ArtifactsDir = $script:DefaultArtifacts; DeadlineUtc = $script:Context.DeadlineUtc }
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture['rule-valid.json']
        Mock -ModuleName EvidenceExport -CommandName Get-EvidenceExportNow { $script:Now }
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest { throw 'unexpected Azure REST call' }
        Mock -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -ParameterFilter { $Uri -match '/dataExports\?' } { $global:XEvidenceSelectedExportFixture }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz { throw 'unexpected evidence az call' }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage container list'
        } { $script:ContainersJson }
        Mock -ModuleName EvidenceStore -CommandName Invoke-EvidenceAz -ParameterFilter {
            (($ArgumentList | Select-Object -First 3) -join ' ') -ceq 'storage blob list'
        } { $script:BlobsJson }
    }

    It 'reaches verified with the account alone: the documented BCDRValidationResult_CL is the default (unverified: not observed live)' {
        $result = Invoke-EvidenceExport -Context $script:DefaultContext -Options @{ account = 'stevidence0001' }
        $result.coverage.state | Should -BeExactly 'complete' -Because (ConvertTo-Json -InputObject $result -Depth 8 -Compress)
        $state = Read-StateFile -Root $script:DefaultArtifacts
        $state.state | Should -BeExactly 'verified'
        @($state.tables) | Should -Be @('BCDRValidationResult_CL')
        $state.channel | Should -BeExactly 'blob-list'
    }

    It 'reaches verified with the options exactly as the descriptor declares them' {
        $options = @{ account = 'stevidence0001' }
        foreach ($name in $script:DescriptorDefault.Keys) { $options[$name] = $script:DescriptorDefault[$name] }
        $options.ContainsKey('supportedTables') | Should -BeTrue
        $result = Invoke-EvidenceExport -Context $script:DefaultContext -Options $options
        $result.coverage.state | Should -BeExactly 'complete' -Because (ConvertTo-Json -InputObject $result -Depth 8 -Compress)
        (Read-StateFile -Root $script:DefaultArtifacts).state | Should -BeExactly 'verified'
    }

    It 'is not verified for a rule that names a table outside the default list, and says why' {
        $global:XEvidenceSelectedExportFixture = $global:XEvidenceExportFixture['rule-unsupported-table.json']
        $result = Invoke-EvidenceExport -Context $script:DefaultContext -Options @{ account = 'stevidence0001' }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'export-missing'
        (Read-StateFile -Root $script:DefaultArtifacts).reason | Should -BeExactly 'table-not-supported'
    }

    It 'hands the supportedTables option to the state check: <Label>' -ForEach @(
        @{ Label = 'a list that adds a table keeps the default table verified'; Option = @('BCDRValidationResult_CL', 'ForgeScanResult_CL'); Expected = 'verified'; Reason = '' }
        @{ Label = 'a list that leaves the default table out refuses it'; Option = @('ForgeScanResult_CL'); Expected = 'missing'; Reason = 'table-not-supported' }
    ) {
        $result = Invoke-EvidenceExport -Context $script:DefaultContext -Options @{ account = 'stevidence0001'; supportedTables = $Option }
        $state = Read-StateFile -Root $script:DefaultArtifacts
        $state.state | Should -BeExactly $Expected
        if ($Reason.Length -gt 0) { $state.reason | Should -BeExactly $Reason }
        $result.coverage.state | Should -BeExactly $(if ($Expected -ceq 'verified') { 'complete' } else { 'unavailable' })
    }

    It 'refuses a malformed supportedTables option before any Azure read: <Label>' -ForEach @(
        @{ Label = 'an empty list'; Option = @() }
        @{ Label = 'a bare string'; Option = 'BCDRValidationResult_CL' }
        @{ Label = 'a table that does not end in _CL'; Option = @('BCDRValidationResult') }
        @{ Label = 'a name with a space'; Option = @('BCDR Validation_CL') }
        @{ Label = 'a repeated table'; Option = @('BCDRValidationResult_CL', 'BCDRValidationResult_CL') }
        @{ Label = 'a number'; Option = @(7) }
        @{ Label = 'more than 32 tables'; Option = @(1..33 | ForEach-Object { 'Table{0}_CL' -f $_ }) }
    ) {
        $result = Invoke-EvidenceExport -Context $script:DefaultContext -Options @{ account = 'stevidence0001'; supportedTables = $Option }
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $row = Invoke-EvidenceExport -Context $script:DefaultContext -Options @{ account = 'stevidence0001'; supportedTables = $Option } -Preflight
        $row.ok | Should -BeFalse
        Should -Invoke -ModuleName EvidenceExport -CommandName Invoke-ScanAzRest -Times 0 -Exactly
        Test-Path -LiteralPath (Join-Path $script:DefaultArtifacts 'evidence' 'work' 'export-state.json') | Should -BeFalse
    }
}

Describe 'evidence-export.ps1 and descriptor' {
    It 'declares supportedTables with the documented default and a closed list schema' {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath)) -Depth 20
        @($descriptor.options.defaults.supportedTables) | Should -Be @('BCDRValidationResult_CL')
        $property = $descriptor.options.schema.properties.supportedTables
        $property.type | Should -BeExactly 'array'
        $property.minItems | Should -Be 1
        $property.uniqueItems | Should -BeTrue
        $schemaText = ConvertTo-Json -InputObject $descriptor.options.schema -Depth 20
        $accept = @(
            '{"supportedTables":["BCDRValidationResult_CL"]}'
            '{"supportedTables":["BCDRValidationResult_CL","ForgeScanResult_CL"]}'
        )
        $refuse = @(
            '{"supportedTables":[]}'
            '{"supportedTables":"BCDRValidationResult_CL"}'
            '{"supportedTables":["BCDRValidationResult"]}'
            '{"supportedTables":["A_CL","A_CL"]}'
            '{"supportedTable":["A_CL"]}'
        )
        foreach ($json in $accept) { Test-Json -Json $json -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeTrue -Because $json }
        foreach ($json in $refuse) { Test-Json -Json $json -Schema $schemaText -ErrorAction SilentlyContinue | Should -BeFalse -Because $json }
    }

    It 'names the reasons that the module returns: export-missing, the role, the listing limit and whatif' {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath)) -Depth 20
        foreach ($reason in @('export-missing', 'rbac', 'item-limit', 'whatif')) { @($descriptor.reasons) | Should -Contain $reason }
    }

    It 'has the pinned stage entrypoint form and performs one library call' {
        $script:EntrypointPath | Should -Exist
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:EntrypointPath, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
        @($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',' | Should -BeExactly 'Context,Options,Preflight'
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-EvidenceExport' }, $true)).Count | Should -Be 1
    }

    It 'validates against the stage-descriptor descriptor schema and is off, advisory and never required in all CELL types' {
        $script:DescriptorPath | Should -Exist
        $text = [System.IO.File]::ReadAllText($script:DescriptorPath)
        Test-Json -Json $text -SchemaFile $script:DescriptorSchemaPath -ErrorAction Stop | Should -BeTrue
        $descriptor = ConvertFrom-Json -InputObject $text -Depth 20
        $descriptor.id | Should -BeExactly 'evidence-export'
        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.class | Should -BeExactly 'evidence-exporter'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.native | Should -BeTrue
        foreach ($cell in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')) {
            $descriptor.defaults.byCellType.$cell.enabled | Should -BeFalse
            $descriptor.defaults.byCellType.$cell.mode | Should -BeExactly 'advisory'
            $descriptor.defaults.byCellType.$cell.required | Should -BeFalse
        }
        @($descriptor.reasons) | Should -Contain 'export-missing'
        @($descriptor.reasons) | Should -Contain 'whatif'
    }

    It 'orders observation channels and builds the two custom roles from outcome roleActions' {
        if (-not (Test-Path -LiteralPath $script:OutcomePath -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the recorded outcome of the live reads is not part of this repository'
            return
        }
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath)) -Depth 20
        $outcome = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:OutcomePath)) -Depth 20
        @($descriptor.options.schema.properties.observation.enum) | Should -Be @('blob-list', 'metrics')
        $descriptor.options.defaults.observation | Should -BeExactly 'blob-list'
        $workspaceRole = @($descriptor.identityRoles | Where-Object { $_.scope -ceq 'workspace' })[0]
        $storageRole = @($descriptor.identityRoles | Where-Object { $_.scope -ceq 'storage' })[0]
        $workspaceRole.kind | Should -BeExactly 'custom'
        $storageRole.kind | Should -BeExactly 'custom'
        @($workspaceRole.actions) | Should -Be @($outcome.roleActions.workspace)
        @($storageRole.actions) | Should -Be @($outcome.roleActions.storage)
    }

    It 'contains no direct az storage call or blob flag in EvidenceExport.psm1' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        foreach ($pattern in @('\baz\s+storage\b', '--account-key', '--sas-token', '--connection-string', '--blob-url', '--auth-mode')) {
            $text | Should -Not -Match $pattern
        }
        $text | Should -Match 'Get-EvidenceContainerList'
        $text | Should -Match 'Get-EvidenceBlobList'
    }
}
