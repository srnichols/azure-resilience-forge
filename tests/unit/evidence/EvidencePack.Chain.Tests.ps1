#Requires -Version 7.4
#Requires -Modules Pester

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'Module-bound mocks reach the shared double state only through one global variable, which AfterAll removes.')]
param()

# The evidence pack as a customer runs it: the real runner Invoke-EvidencePack.ps1, the real orchestrator, the ten real stage modules and the real verifiers of the bundle. Only the Azure seams are doubled
# (EvidencePack.Doubles.ps1): the Key Vault REST calls, the export-rule read, the blob data plane, the ledger HTTP calls, the identity-service read and the retention wait. The fixture drill script prepares the
# inputs and writes the scenario; the doubles read that scenario file, so a scenario is consumed and not only written. Keys and certificates are made in memory, so a signature is checked against the key that made
# it and a receipt against the certificates that made it. Nothing here touches Azure or the network.

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    . (Join-Path $PSScriptRoot 'EvidencePack.Doubles.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibraryRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:FixtureDrillPath = Join-Path $script:RepoRoot 'tests' 'evidence' 'Invoke-FixtureEvidenceDrill.ps1'
    $script:StepOrder = @('evidence-export', 'compliance-mapper', 'oscal-exporter', 'cloudevents-emitter', 'otel-spans', 'auditor-report', 'evidence-bundle', 'report-signer', 'ledger-anchor', 'retention-manager')
    foreach ($name in @('StageModule.Common', 'ScanEngine.Common', 'EvidenceCommon', 'StageProfile', 'StageOrchestrator', 'MeasuredRecovery', 'ScoreV2', 'EvidenceStore', 'EvidenceExport', 'ComplianceMapping', 'AuditorReport', 'EvidenceFormats', 'EvidenceBundle', 'ReportSigner', 'LedgerAnchor')) {
        Import-Module (Join-Path $script:LibraryRoot ($name + '.psm1'))
    }
    $script:Authority = New-ChainAuthority

    function Invoke-ChainDrill {
        # One drill through the real runner. A case keeps its doubles' state, so a second call with -Resume sees the blobs and the ledger of the first.
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][ValidateSet('complete', 'export-missing', 'ledger-failure')][string]$Scenario, [switch]$KeyForbidden)

        $artifacts = Join-Path $TestDrive $Name
        $state = New-ChainState -ArtifactsDir $artifacts -Authority $script:Authority
        $state.KeyForbidden = [bool]$KeyForbidden
        Install-ChainDouble -State $state
        $summary = & $script:FixtureDrillPath -ArtifactsDir $artifacts -Scenario $Scenario -Confirm:$false
        [pscustomobject]@{ Name = $Name; Scenario = $Scenario; Artifacts = $artifacts; Bundle = (Join-Path $artifacts 'evidence' 'bundle'); State = $state; Summary = $summary }
    }

    function Resume-ChainDrill {
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Case)

        $Case.Summary = & $script:FixtureDrillPath -ArtifactsDir $Case.Artifacts -Scenario $Case.Scenario -Resume -Confirm:$false
        $Case
    }

    function Get-ChainStep {
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Case, [Parameter(Mandatory)][string]$Id)

        @($Case.Summary.steps | Where-Object { $_.id -ceq $Id })[0]
    }

    function Copy-ChainBundle {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][object]$Case, [Parameter(Mandatory)][string]$Name)

        $copy = Join-Path $TestDrive $Name
        Copy-Item -LiteralPath $Case.Bundle -Destination $copy -Recurse
        $copy
    }

    function Add-ChainByte {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Path)

        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $bytes[$bytes.Length - 1] = [byte]($bytes[$bytes.Length - 1] -bxor 1)
        [System.IO.File]::WriteAllBytes($Path, $bytes)
    }

    function Edit-ChainScenario {
        # The doubles read the scenario file on every call, so a case changes what the world answers between two runs, as an operator does when a role is granted.
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Case, [Parameter(Mandatory)][ValidateSet('anchored', 'failed')][string]$LedgerState)

        $path = [System.IO.Path]::Combine($Case.Artifacts, 'evidence', 'work', 'fixture-scenario.json')
        $scenario = Read-EvidenceJson -Path $path
        $scenario['ledgerState'] = $LedgerState
        [System.IO.File]::WriteAllBytes($path, (ConvertTo-CanonicalJson -InputObject $scenario -AsBytes))
    }

    function Get-ChainStoredHash {
        # blob name (container/run/path) -> SHA-256 of the bytes that the blob double holds
        [CmdletBinding()]
        [OutputType([System.Collections.Specialized.OrderedDictionary])]
        param([Parameter(Mandatory)][object]$State)

        $hash = [ordered]@{}
        foreach ($key in @($State.Blobs.Keys | Sort-Object)) { $hash[$key] = Get-EvidenceHash -Bytes ([byte[]]$State.Blobs[$key].Bytes) }
        $hash
    }

    function Get-ChainLocalHash {
        # the same names -> SHA-256 of the file of the local bundle that each name stands for
        [CmdletBinding()]
        [OutputType([System.Collections.Specialized.OrderedDictionary])]
        param([Parameter(Mandatory)][object]$Case)

        $hash = [ordered]@{}
        foreach ($file in @([System.IO.Directory]::EnumerateFiles($Case.Bundle, '*', [System.IO.SearchOption]::AllDirectories))) {
            $relative = $file.Substring($Case.Bundle.Length).TrimStart('\', '/').Replace('\', '/')
            $hash['evidence-bundles/drill-fixture-pack/' + $relative] = Get-EvidenceHash -Path $file
        }
        $hash
    }

    function Assert-ChainStateRefused {
        # A -Resume over a publication state that does not belong to this run: the publication step runs, refuses, and changes neither the store nor the state; every other step is skipped as verified and the runner goes on.
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Case, [Parameter(Mandatory)][string]$StatePath, [Parameter(Mandatory)][string]$StateHash, [Parameter(Mandatory)][int]$Created)

        $retention = Get-ChainStep -Case $Case -Id 'retention-manager'
        $retention.state | Should -BeExactly 'unavailable'
        $retention.reason | Should -BeExactly 'retention'
        @($retention.result.findings | Where-Object { $_.id -ceq 'retention-state-invalid' -and $_.severity -ceq 'high' }).Count | Should -Be 1
        @($Case.Summary.steps | Where-Object { $_.id -cne 'retention-manager' -and $_.state -cne 'skipped-resume' }).Count | Should -Be 0
        $Case.Summary.state | Should -BeExactly 'partial'
        $Case.State.Created.Count | Should -Be $Created
        Get-EvidenceHash -Path $StatePath | Should -BeExactly $StateHash
    }
}

AfterAll {
    Remove-Variable -Name XEvidenceChain -Scope Global -ErrorAction SilentlyContinue
    Remove-ChainAuthority -Authority $script:Authority
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'the complete scenario through the real runner' {
    BeforeAll {
        $script:Case = Invoke-ChainDrill -Name 'complete' -Scenario complete
    }

    It 'runs the ten steps in the order of the evidence pack and every step completes' {
        @($script:Case.Summary.steps | ForEach-Object { $_.id }) | Should -Be $script:StepOrder
        @($script:Case.Summary.steps | Where-Object { $_.state -cne 'complete' } | ForEach-Object { '{0}={1}/{2}' -f $_.id, $_.state, $_.reason }) | Should -BeNullOrEmpty
        $script:Case.Summary.state | Should -BeExactly 'complete'
    }

    It 'gives a bundle that Test-EvidenceBundle accepts signed and anchored, and proves it with the key and with the ledger certificate' {
        $unpinned = Test-EvidenceBundle -Path $script:Case.Bundle -RequireSigned -RequireAnchored
        $unpinned.Valid | Should -BeTrue
        $unpinned.Signature.State | Should -BeExactly 'valid-unpinned'
        $unpinned.Anchor.State | Should -BeExactly 'valid-unpinned'

        $pinned = Test-EvidenceBundle -Path $script:Case.Bundle -RequireSigned -RequireAnchored -PinnedKeyThumbprint $script:Authority.KeyThumbprint -LedgerServiceCertificatePem $script:Authority.ServicePem
        $pinned.Valid | Should -BeTrue
        $pinned.Signature.State | Should -BeExactly 'valid'
        $pinned.Anchor.State | Should -BeExactly 'valid'
    }

    It 'refuses another key and another ledger certificate than the ones that made the seal' {
        $other = New-ChainAuthority
        try {
            $check = Test-EvidenceBundle -Path $script:Case.Bundle -RequireSigned -RequireAnchored -PinnedKeyThumbprint $other.KeyThumbprint -LedgerServiceCertificatePem $other.ServicePem
            $check.Valid | Should -BeFalse
            $check.Signature.State | Should -BeExactly 'invalid'
            $check.Anchor.State | Should -BeExactly 'invalid'
        }
        finally { Remove-ChainAuthority -Authority $other }
    }

    It 'writes sidecars that hold a signature and a receipt, not empty objects' {
        $signature = Read-EvidenceJson -Path (Join-Path $script:Case.Bundle 'seal' 'signature.json')
        $signature['schema'] | Should -BeExactly 'forge.evidence-signature/1'
        $signature.Keys.Count | Should -BeGreaterThan 3
        $ledger = Read-EvidenceJson -Path (Join-Path $script:Case.Bundle 'seal' 'ledger.json')
        $ledger['schema'] | Should -BeExactly 'forge.evidence-ledger/1'
        $ledger['state'] | Should -BeExactly 'anchored'
        $ledger['receipt'] | Should -Not -BeNullOrEmpty
        $script:Case.State.Signs | Should -Be 1
        $script:Case.State.Posts | Should -Be 1
    }

    It 'turns a flipped byte in the report, in a result file and in bundle.json into an invalid bundle' -ForEach @(
        @{ Target = 'report.html' }
        @{ Target = 'results/score-evidence-export.json' }
        @{ Target = 'bundle.json' }
    ) {
        $copy = Copy-ChainBundle -Case $script:Case -Name ('tamper-' + $Target.Replace('/', '-'))
        Add-ChainByte -Path (Join-Path $copy ($Target.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)))
        (Test-EvidenceBundle -Path $copy -RequireSigned -RequireAnchored).Valid | Should -BeFalse
    }

    It 'publishes every file of the bundle with bundle.json last, reads each one back and holds the bytes that were written' {
        $state = Read-EvidenceJson -Path (Join-Path $script:Case.Artifacts 'evidence' 'retention-state.json')
        $files = @([System.IO.Directory]::EnumerateFiles($script:Case.Bundle, '*', [System.IO.SearchOption]::AllDirectories))
        @($state.blobs).Count | Should -Be $files.Count
        @($state.blobs | Where-Object { $_.hashVerified -ne $true -or $_.immutabilityMode -cne 'Unlocked' }).Count | Should -Be 0
        @($state.blobs | ForEach-Object { $_.name })[-1] | Should -BeExactly 'drill-fixture-pack/bundle.json'
        foreach ($file in $files) {
            $relative = $file.Substring($script:Case.Bundle.Length).TrimStart('\', '/').Replace('\', '/')
            $stored = $script:Case.State.Blobs['evidence-bundles/drill-fixture-pack/' + $relative]
            Get-EvidenceHash -Bytes ([byte[]]$stored.Bytes) | Should -BeExactly (Get-EvidenceHash -Path $file)
        }
        [datetimeoffset]::Parse([string]$state.blobs[0].immutableUntil, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal) |
            Should -BeGreaterThan ([datetimeoffset]::UtcNow.AddDays([double]$state.retentionDays - 1))
    }

    It 'draws the mapping from the manifest frameworks that the catalog knows and labels no placeholder' {
        $bundle = Read-EvidenceJson -Path (Join-Path $script:Case.Bundle 'bundle.json')
        @($bundle['mappings'] | ForEach-Object { $_['id'] }) | Should -Contain 'nis2'
        [System.IO.File]::ReadAllText((Join-Path $script:Case.Bundle 'bundle.json')) | Should -Not -Match '<guid-'
        [System.IO.File]::ReadAllText((Join-Path $script:Case.Bundle 'oscal' 'assessment-results.json')) | Should -Not -Match '<guid-'
    }
}

Describe 'the export-missing scenario through the real runner' {
    BeforeAll {
        $script:Case = Invoke-ChainDrill -Name 'export-missing' -Scenario export-missing
    }

    It 'refuses to sign, asks the key vault nothing and says why with a high finding' {
        $export = Get-ChainStep -Case $script:Case -Id 'evidence-export'
        $export.state | Should -BeExactly 'unavailable'
        $export.reason | Should -BeExactly 'export-missing'
        @($export.result.findings | Where-Object { $_.id -ceq 'evidence-export-not-verified' -and $_.severity -ceq 'high' }).Count | Should -Be 1
        $signer = Get-ChainStep -Case $script:Case -Id 'report-signer'
        $signer.state | Should -BeExactly 'unavailable'
        $signer.reason | Should -BeExactly 'export-missing'
        Test-Path -LiteralPath (Join-Path $script:Case.Bundle 'seal' 'signature.json') | Should -BeFalse
        $script:Case.State.Signs | Should -Be 0
        @($script:Case.State.Call | Where-Object { $_ -like 'vault *' }).Count | Should -Be 0
    }

    It 'still produces every other output and an unsigned report that carries the finding' {
        foreach ($id in @('compliance-mapper', 'oscal-exporter', 'cloudevents-emitter', 'otel-spans', 'auditor-report', 'evidence-bundle', 'ledger-anchor', 'retention-manager')) {
            (Get-ChainStep -Case $script:Case -Id $id).state | Should -BeExactly 'complete'
        }
        $check = Test-EvidenceBundle -Path $script:Case.Bundle
        $check.Valid | Should -BeTrue
        $check.Export | Should -BeExactly 'missing'
        $check.Signature.State | Should -BeExactly 'none'
        $check.Anchor.State | Should -BeExactly 'valid-unpinned'
        (Test-EvidenceBundle -Path $script:Case.Bundle -RequireSigned).Valid | Should -BeFalse
        [System.IO.File]::ReadAllText((Join-Path $script:Case.Bundle 'report.html')) | Should -Match 'The evidence export was not verified'
    }
}

Describe 'the ledger-failure scenario through the real runner' {
    BeforeAll {
        $script:Case = Invoke-ChainDrill -Name 'ledger-failure' -Scenario ledger-failure
    }

    It 'reads a refused write as rbac, writes a failed sidecar and shows the detail' {
        $anchor = Get-ChainStep -Case $script:Case -Id 'ledger-anchor'
        $anchor.state | Should -BeExactly 'unavailable'
        $anchor.reason | Should -BeExactly 'rbac'
        $finding = @($anchor.result.findings | Where-Object { $_.id -ceq 'ledger-anchor-failed' })
        $finding.Count | Should -Be 1
        $finding[0].title | Should -Match '\(ledger-forbidden\)'
        $sidecar = Read-EvidenceJson -Path (Join-Path $script:Case.Bundle 'seal' 'ledger.json')
        $sidecar['state'] | Should -BeExactly 'failed'
        $sidecar['error']['code'] | Should -BeExactly 'LedgerForbidden'
        $script:Case.State.Posts | Should -Be 1
    }

    It 'leaves a bundle that is signed and valid but not anchored, and every other step but the publication completes' {
        $check = Test-EvidenceBundle -Path $script:Case.Bundle -RequireSigned
        $check.Valid | Should -BeTrue
        $check.Signature.State | Should -BeExactly 'valid-unpinned'
        $anchored = Test-EvidenceBundle -Path $script:Case.Bundle -RequireAnchored
        $anchored.Valid | Should -BeFalse
        $anchored.Anchor.State | Should -BeExactly 'failed'
        $anchored.Anchor.Detail | Should -BeExactly 'LedgerForbidden'
        @($script:Case.Summary.steps | Where-Object { $_.id -cnotin @('ledger-anchor', 'retention-manager') -and $_.state -cne 'complete' }).Count | Should -Be 0
        $script:Case.Summary.state | Should -BeExactly 'partial'
    }

    It 'publishes every file but the failed ledger sidecar, says why, and leaves the publication partial' {
        $retention = Get-ChainStep -Case $script:Case -Id 'retention-manager'
        $retention.state | Should -BeExactly 'partial'
        $retention.reason | Should -BeExactly 'retention'
        $finding = @($retention.result.findings | Where-Object { $_.id -ceq 'ledger-sidecar-not-final' })
        $finding.Count | Should -Be 1
        $finding[0].evidenceRef | Should -BeExactly 'seal/ledger.json'
        $ledgerBlob = 'evidence-bundles/drill-fixture-pack/seal/ledger.json'
        $stored = Get-ChainStoredHash -State $script:Case.State
        $local = Get-ChainLocalHash -Case $script:Case
        $stored.Contains($ledgerBlob) | Should -BeFalse
        $stored.Count | Should -Be ($local.Count - 1)
        @($local.Keys | Where-Object { $_ -cne $ledgerBlob -and $stored[$_] -cne $local[$_] }).Count | Should -Be 0
        $stored.Contains('evidence-bundles/drill-fixture-pack/bundle.json') | Should -BeTrue
        $state = Read-EvidenceJson -Path (Join-Path $script:Case.Artifacts 'evidence' 'retention-state.json')
        @($state['blobs']).Count | Should -Be $stored.Count
        @($state['skipped']).Count | Should -Be 1
        $state['skipped'][0]['path'] | Should -BeExactly 'seal/ledger.json'
        $state['skipped'][0]['reason'] | Should -BeExactly 'ledger-sidecar-not-final'
    }
}

Describe 'both roles fixed after a failed anchor and a refused key: the late seal reaches WORM' {
    BeforeAll {
        $script:Case = Invoke-ChainDrill -Name 'late-seal-both' -Scenario ledger-failure -KeyForbidden
        $script:First = [pscustomobject]@{
            Summary = $script:Case.Summary
            Stored  = Get-ChainStoredHash -State $script:Case.State
            Created = [string[]]@($script:Case.State.Created)
        }
        Edit-ChainScenario -Case $script:Case -LedgerState anchored
        $script:Case.State.KeyForbidden = $false
        $script:Case = Resume-ChainDrill -Case $script:Case
    }

    It 'left the first run partial: the key and the ledger refused, and the publication kept the failed sidecar out' {
        $first = @{}
        foreach ($step in @($script:First.Summary.steps)) { $first[$step.id] = $step }
        $first['report-signer'].reason | Should -BeExactly 'rbac'
        $first['ledger-anchor'].reason | Should -BeExactly 'rbac'
        $first['retention-manager'].state | Should -BeExactly 'partial'
        $script:First.Stored.Contains('evidence-bundles/drill-fixture-pack/seal/ledger.json') | Should -BeFalse
        $script:First.Stored.Contains('evidence-bundles/drill-fixture-pack/seal/signature.json') | Should -BeFalse
        $script:First.Summary.state | Should -BeExactly 'partial'
    }

    It 'signs, anchors and publishes on the resume, and every step is done' {
        (Get-ChainStep -Case $script:Case -Id 'report-signer').state | Should -BeExactly 'complete'
        (Get-ChainStep -Case $script:Case -Id 'ledger-anchor').state | Should -BeExactly 'complete'
        (Get-ChainStep -Case $script:Case -Id 'retention-manager').state | Should -BeExactly 'complete'
        $script:Case.Summary.state | Should -BeExactly 'complete'
        $check = Test-EvidenceBundle -Path $script:Case.Bundle -RequireSigned -RequireAnchored
        $check.Valid | Should -BeTrue
    }

    It 'creates the late signature and then the anchored ledger sidecar, each once and nothing else' {
        $late = @($script:Case.State.Created | Where-Object { $_ -notin $script:First.Created })
        $late | Should -Be @('evidence-bundles/drill-fixture-pack/seal/signature.json', 'evidence-bundles/drill-fixture-pack/seal/ledger.json')
        @($script:Case.State.Created | Group-Object | Where-Object { $_.Count -gt 1 }).Count | Should -Be 0
    }

    It 'leaves every blob of the first run as it was' {
        $now = Get-ChainStoredHash -State $script:Case.State
        foreach ($name in @($script:First.Stored.Keys)) { $now[$name] | Should -BeExactly $script:First.Stored[$name] }
    }

    It 'holds the bytes of the local bundle in WORM, the anchored sidecar and the signature included' {
        $now = Get-ChainStoredHash -State $script:Case.State
        $local = Get-ChainLocalHash -Case $script:Case
        $now.Count | Should -Be $local.Count
        @($local.Keys | Where-Object { $now[$_] -cne $local[$_] }).Count | Should -Be 0
        $stored = $script:Case.State.Blobs['evidence-bundles/drill-fixture-pack/seal/ledger.json']
        (Read-EvidenceJson -Json ([System.Text.Encoding]::UTF8.GetString([byte[]]$stored.Bytes)))['state'] | Should -BeExactly 'anchored'
        $state = Read-EvidenceJson -Path (Join-Path $script:Case.Artifacts 'evidence' 'retention-state.json')
        @($state['blobs']).Count | Should -Be $local.Count
        $state.Contains('skipped') | Should -BeFalse
    }

    It 'changes nothing when a further -Resume finds nothing new' {
        $statePath = Join-Path $script:Case.Artifacts 'evidence' 'retention-state.json'
        $before = [pscustomobject]@{
            Stored  = Get-ChainStoredHash -State $script:Case.State
            Created = $script:Case.State.Created.Count
            State   = Get-EvidenceHash -Path $statePath
            Bundle  = Get-EvidenceHash -Path (Join-Path $script:Case.Bundle 'bundle.json')
            Ledger  = Get-EvidenceHash -Path (Join-Path $script:Case.Bundle 'seal' 'ledger.json')
            Posts   = $script:Case.State.Posts
        }

        $script:Case = Resume-ChainDrill -Case $script:Case

        @($script:Case.Summary.steps | Where-Object { $_.state -cne 'skipped-resume' }).Count | Should -Be 0
        $script:Case.Summary.state | Should -BeExactly 'complete'
        $script:Case.State.Created.Count | Should -Be $before.Created
        $script:Case.State.Posts | Should -Be $before.Posts
        $now = Get-ChainStoredHash -State $script:Case.State
        foreach ($name in @($before.Stored.Keys)) { $now[$name] | Should -BeExactly $before.Stored[$name] }
        Get-EvidenceHash -Path $statePath | Should -BeExactly $before.State
        Get-EvidenceHash -Path (Join-Path $script:Case.Bundle 'bundle.json') | Should -BeExactly $before.Bundle
        Get-EvidenceHash -Path (Join-Path $script:Case.Bundle 'seal' 'ledger.json') | Should -BeExactly $before.Ledger
    }
}

Describe 'a late signature while the ledger stays refused' {
    BeforeAll {
        $script:Case = Invoke-ChainDrill -Name 'late-signature-ledger-refused' -Scenario ledger-failure -KeyForbidden
        $script:FirstCreated = [string[]]@($script:Case.State.Created)
        $script:Case.State.KeyForbidden = $false
        $script:Case = Resume-ChainDrill -Case $script:Case
    }

    It 'signs late and publishes the signature, and keeps the failed ledger sidecar out' {
        (Get-ChainStep -Case $script:Case -Id 'report-signer').state | Should -BeExactly 'complete'
        $late = @($script:Case.State.Created | Where-Object { $_ -notin $script:FirstCreated })
        $late | Should -Be @('evidence-bundles/drill-fixture-pack/seal/signature.json')
        $script:Case.State.Blobs.ContainsKey('evidence-bundles/drill-fixture-pack/seal/ledger.json') | Should -BeFalse
        $anchor = Get-ChainStep -Case $script:Case -Id 'ledger-anchor'
        $anchor.state | Should -BeExactly 'unavailable'
        $anchor.reason | Should -BeExactly 'rbac'
        $retention = Get-ChainStep -Case $script:Case -Id 'retention-manager'
        $retention.state | Should -BeExactly 'partial'
        @($retention.result.findings | Where-Object { $_.id -ceq 'ledger-sidecar-not-final' }).Count | Should -Be 1
        $script:Case.Summary.state | Should -BeExactly 'partial'
    }
}

Describe 'a state of an earlier run that cannot be trusted through -Resume' {
    It 'runs the publication again and refuses a state that names another <Field>, whatever the hashes say' -ForEach @(
        @{ Field = 'account'; Other = 'stother000002' }
        @{ Field = 'container'; Other = 'other-container' }
        @{ Field = 'runId'; Other = 'drill-other-run' }
    ) {
        $case = Invoke-ChainDrill -Name ('state-other-' + $Field) -Scenario complete
        $statePath = Join-Path $case.Artifacts 'evidence' 'retention-state.json'
        $state = Read-EvidenceJson -Path $statePath
        $state[$Field] = $Other
        [System.IO.File]::WriteAllBytes($statePath, (ConvertTo-CanonicalJson -InputObject $state -AsBytes))
        $stateHash = Get-EvidenceHash -Path $statePath
        $created = $case.State.Created.Count

        $case = Resume-ChainDrill -Case $case

        Assert-ChainStateRefused -Case $case -StatePath $statePath -StateHash $stateHash -Created $created
    }

    It 'runs the publication again and goes on when the state is not JSON' {
        $case = Invoke-ChainDrill -Name 'state-unreadable' -Scenario complete
        $statePath = Join-Path $case.Artifacts 'evidence' 'retention-state.json'
        [System.IO.File]::WriteAllText($statePath, '{"runId":', [System.Text.UTF8Encoding]::new($false))
        $stateHash = Get-EvidenceHash -Path $statePath
        $created = $case.State.Created.Count

        $case = Resume-ChainDrill -Case $case

        Assert-ChainStateRefused -Case $case -StatePath $statePath -StateHash $stateHash -Created $created
    }

    It 'runs the export step again and goes on when the export state is not JSON' {
        $case = Invoke-ChainDrill -Name 'export-state-unreadable' -Scenario complete
        $exportPath = Join-Path $case.Artifacts 'evidence' 'work' 'export-state.json'
        [System.IO.File]::WriteAllText($exportPath, 'not json', [System.Text.UTF8Encoding]::new($false))

        $case = Resume-ChainDrill -Case $case

        (Get-ChainStep -Case $case -Id 'evidence-export').state | Should -BeExactly 'complete'
        @($case.Summary.steps | Where-Object { $_.id -cne 'evidence-export' -and $_.state -cne 'skipped-resume' }).Count | Should -Be 0
        (Read-EvidenceJson -Path $exportPath)['state'] | Should -BeExactly 'verified'
        $case.Summary.state | Should -BeExactly 'complete'
    }
}

Describe 'a late signature through -Resume' {
    BeforeAll {
        $script:Case = Invoke-ChainDrill -Name 'late-signature' -Scenario complete -KeyForbidden
        $script:Before = [pscustomobject]@{
            BundleHash = Get-EvidenceHash -Path (Join-Path $script:Case.Bundle 'bundle.json')
            Blobs      = $script:Case.State.Blobs.Count
            Signer     = Get-ChainStep -Case $script:Case -Id 'report-signer'
        }
        $script:Case.State.KeyForbidden = $false
        $script:Case = Resume-ChainDrill -Case $script:Case
    }

    It 'is unsigned while the key refuses the caller' {
        $script:Before.Signer.state | Should -BeExactly 'unavailable'
        $script:Before.Signer.reason | Should -BeExactly 'rbac'
        $script:Before.Blobs | Should -BeGreaterThan 0
    }

    It 'signs late, skips what is verified and leaves the bytes and the hash of the bundle unchanged' {
        (Get-ChainStep -Case $script:Case -Id 'report-signer').state | Should -BeExactly 'complete'
        foreach ($id in @('evidence-export', 'compliance-mapper', 'oscal-exporter', 'cloudevents-emitter', 'otel-spans', 'auditor-report', 'evidence-bundle', 'ledger-anchor')) {
            (Get-ChainStep -Case $script:Case -Id $id).state | Should -BeExactly 'skipped-resume'
        }
        Get-EvidenceHash -Path (Join-Path $script:Case.Bundle 'bundle.json') | Should -BeExactly $script:Before.BundleHash
        $script:Case.Summary.bundleSha256 | Should -BeExactly $script:Before.BundleHash
        $check = Test-EvidenceBundle -Path $script:Case.Bundle -RequireSigned -RequireAnchored
        $check.Valid | Should -BeTrue
        $check.Signature.State | Should -BeExactly 'valid-unpinned'
    }

    It 'publishes the late seal to the evidence container and nothing else again' {
        (Get-ChainStep -Case $script:Case -Id 'retention-manager').state | Should -BeExactly 'complete'
        $script:Case.State.Blobs.Count | Should -Be ($script:Before.Blobs + 1)
        $stored = $script:Case.State.Blobs['evidence-bundles/drill-fixture-pack/seal/signature.json']
        Get-EvidenceHash -Bytes ([byte[]]$stored.Bytes) | Should -BeExactly (Get-EvidenceHash -Path (Join-Path $script:Case.Bundle 'seal' 'signature.json'))
        $state = Read-EvidenceJson -Path (Join-Path $script:Case.Artifacts 'evidence' 'retention-state.json')
        @($state.blobs | Where-Object { $_.path -ceq 'seal/signature.json' -and $_.hashVerified -eq $true }).Count | Should -Be 1
        @($state.blobs).Count | Should -Be $script:Case.State.Blobs.Count
    }

    It 'skips every step, the publication too, when a further -Resume finds nothing new' {
        $script:Case = Resume-ChainDrill -Case $script:Case
        @($script:Case.Summary.steps | Where-Object { $_.state -cne 'skipped-resume' }).Count | Should -Be 0
        $script:Case.State.Blobs.Count | Should -Be ($script:Before.Blobs + 1)
        $script:Case.Summary.state | Should -BeExactly 'complete'
    }

    It 'runs the publication again when its state names a file with another hash than the file of the bundle' {
        $statePath = Join-Path $script:Case.Artifacts 'evidence' 'retention-state.json'
        $state = Read-EvidenceJson -Path $statePath
        $state['blobs'][0]['sha256'] = '0' * 64
        [System.IO.File]::WriteAllBytes($statePath, (ConvertTo-CanonicalJson -InputObject $state -AsBytes))

        $script:Case = Resume-ChainDrill -Case $script:Case

        (Get-ChainStep -Case $script:Case -Id 'retention-manager').state | Should -BeExactly 'complete'
        @($script:Case.Summary.steps | Where-Object { $_.id -cne 'retention-manager' -and $_.state -cne 'skipped-resume' }).Count | Should -Be 0
        $repaired = Read-EvidenceJson -Path $statePath
        @($repaired.blobs | Where-Object { $_.sha256 -ceq ('0' * 64) }).Count | Should -Be 0
    }
}
