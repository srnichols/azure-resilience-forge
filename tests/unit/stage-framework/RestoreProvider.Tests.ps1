#Requires -Version 7.4
#Requires -Modules Pester

# RestoreProvider.psm1, native-first resolution, invocation, the cleanup refs and their proofs, and the
# conversion of a restore-provider result into a stage module result. What it guards: one provider per call, ordered
# native, open source, partner, then tier, then id, with the kind taken from the descriptor and never from the id; an explicit provider
# that is skipped gives no provider and never falls through; the pre-flight runs first and an unavailable one creates nothing;
# a failed provider is cleaned a second time through the executor and raises the typed RestoreProviderError with the partial result;
# a ref is recorded before the resource exists and a proof only ever holds a scalar; the conversion copies a provider's measurements and
# findings unchanged, adds no finding of its own, and rejects a malformed result without naming its content. The cleanup executor is mocked
# here with Pester's Mock in the scope of RestoreProvider (RestoreCleanup.Tests.ps1 runs the real one, also from a provider call); nothing
# calls Azure and every test writes only under $TestDrive.

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    # A null for the data of a discovery-time foreach or -ForEach: a literal $null there would be read as a run-phase variable, because this file assigns $null = in run-phase blocks.
    $script:Nothing = $null
    $softHyphen = [string][char]0x00AD
    $kelvin = [string][char]0x212A
    $script:ProofRefusedCases = @(
        @{ Name = 'an object'; Proof = @{ jobId = @{ a = 1 } } }
        @{ Name = 'an array'; Proof = @{ jobId = @('a', 'b') } }
        @{ Name = 'a null'; Proof = @{ jobId = $null } }
        @{ Name = 'a string of 257 characters'; Proof = @{ jobId = ('x' * 257) } }
        @{ Name = 'a date'; Proof = @{ jobId = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc) } }
        @{ Name = 'a script block'; Proof = @{ jobId = { 1 } } }
        @{ Name = 'a not-a-number'; Proof = @{ jobId = [double]::NaN } }
        @{ Name = 'an infinity'; Proof = @{ jobId = [double]::PositiveInfinity } }
        @{ Name = 'the reserved key kind'; Proof = @{ kind = 'other' } }
        @{ Name = 'the reserved key resourceId'; Proof = @{ resourceId = '/subscriptions/x' } }
        @{ Name = 'the reserved key createdByRunId'; Proof = @{ createdByRunId = 'dr-20261022-ffffffff' } }
        @{ Name = 'the reserved key createdByRunId in capitals'; Proof = @{ CREATEDBYRUNID = 'other' } }
        @{ Name = 'the reserved key Kind in another case'; Proof = @{ Kind = 'other' } }
        @{ Name = 'an empty key'; Proof = @{ '' = 'x' } }
        @{ Name = 'a key with a space'; Proof = @{ 'job id' = 'x' } }
        @{ Name = 'a key with a hyphen'; Proof = @{ 'job-id' = 'x' } }
        @{ Name = 'a key with a zero-width space'; Proof = @{ ('jobId' + $zeroWidth) = 'x' } }
        @{ Name = 'a key that starts with a digit'; Proof = @{ '1job' = 'x' } }
        @{ Name = 'a good key beside a bad value'; Proof = @{ requestedAt = '2026-10-22T08:00:00Z'; jobId = @{ a = 1 } } }
    )
    $script:ProofAcceptedCases = @(
        @{ Name = 'a string'; Proof = @{ jobId = '00000000-0000-0000-0000-000000000001' } }
        @{ Name = 'a string of 256 characters'; Proof = @{ jobId = ('x' * 256) } }
        @{ Name = 'an empty string'; Proof = @{ jobId = '' } }
        @{ Name = 'an integer'; Proof = @{ attempt = 3 } }
        @{ Name = 'a long'; Proof = @{ attempt = [long]5 } }
        @{ Name = 'a double'; Proof = @{ ratio = 0.5 } }
        @{ Name = 'a boolean true'; Proof = @{ flag = $true } }
        @{ Name = 'a boolean false'; Proof = @{ flag = $false } }
        @{ Name = 'two proofs'; Proof = @{ jobId = 'j'; requestedAt = '2026-10-22T08:00:00Z' } }
    )
    $script:InvisibleVariantCases = @(
        @{ Name = 'a zero-width space (U+200B)'; Variant = ('azure-backup' + $zeroWidth) }
        @{ Name = 'a soft hyphen (U+00AD)'; Variant = ('azure' + $softHyphen + '-backup') }
        @{ Name = 'the Kelvin sign in place of a K'; Variant = ('azure-bac' + $kelvin + 'up') }
    )
    $script:UnsafeChosenCases = @(
        @{ Name = 'no provider'; Chosen = $null }
        @{ Name = 'a dot-dot'; Chosen = '..' }
        @{ Name = 'a path separator'; Chosen = '..\prov' }
        @{ Name = 'a forward slash'; Chosen = 'sub/prov' }
        @{ Name = 'a rooted path'; Chosen = [System.IO.Path]::Combine([System.IO.Path]::GetPathRoot([System.IO.Path]::GetTempPath()), 'prov') }
        @{ Name = 'a trailing line feed'; Chosen = "prov`n" }
        @{ Name = 'a capital'; Chosen = 'Prov' }
        @{ Name = 'a list that holds the provider id'; Chosen = @('prov') }
        @{ Name = 'an empty list'; Chosen = @() }
    )
    $script:UnavailableOverride = @{
        preflight      = [ordered]@{ checks = @([ordered]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'none' }) }
        recoveryPoint  = $null
        requestedAt    = $null
        jobStartedAt   = $null
        jobCompletedAt = $null
        dataReadyAt    = $null
    }
    $script:NoOwnFindingCases = @(
        @{ Name = 'a completed result'; Override = @{} }
        @{ Name = 'a result with a failure'; Override = @{ failure = [ordered]@{ reason = 'vault-identity'; detail = 'The vault has no identity' } } }
        @{ Name = 'an unavailable pre-flight'; Override = $script:UnavailableOverride }
    )
    $script:DuplicateRowCases = @(
        @{ Name = 'two rows that are on'; First = $true; Second = $true; Chosen = 'dup'; Skipped = '' }
        @{ Name = 'a row that is on and then one that is off'; First = $true; Second = $false; Chosen = 'dup'; Skipped = '' }
        @{ Name = 'a row that is off and then one that is on'; First = $false; Second = $true; Chosen = ''; Skipped = 'dup:disabled' }
        @{ Name = 'two rows that are off'; First = $false; Second = $false; Chosen = ''; Skipped = 'dup:disabled' }
    )
    $script:NotBooleanEnabledCases = @(
        @{ Name = 'the text true'; Enabled = 'true'; Missing = $false }
        @{ Name = 'the number 1'; Enabled = 1; Missing = $false }
        @{ Name = 'no enabled member at all'; Enabled = $null; Missing = $true }
        @{ Name = 'a null'; Enabled = $null; Missing = $false }
        @{ Name = 'a list that holds true'; Enabled = @($true); Missing = $false }
        @{ Name = 'an empty list'; Enabled = @(); Missing = $false }
    )
    $script:ReturnedReasonKeptCases = @(
        @{ Name = 'a token'; Reason = 'vault-identity' }
        @{ Name = 'a token of 64 characters, the longest there is'; Reason = ('a' * 64) }
    )
    $script:ReturnedReasonReplacedCases = @(
        @{ Name = 'text with a space'; Reason = 'vault identity' }
        @{ Name = 'text with capitals'; Reason = 'Vault-Identity' }
        @{ Name = 'a token plus a trailing line feed'; Reason = "vault-identity`n" }
        @{ Name = 'text of 65 characters, one more than a token has'; Reason = ('a' * 65) }
        @{ Name = 'a number'; Reason = 42 }
        @{ Name = 'an empty reason'; Reason = '' }
        @{ Name = 'no reason'; Reason = $null }
        @{ Name = 'a list that holds a token'; Reason = @('vault-identity') }
        @{ Name = 'an empty list'; Reason = @() }
    )
    $script:PassingAnswer = [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) }
    $script:NotOneObjectAnswerCases = @(
        @{ Name = 'two objects'; Answer = @($script:PassingAnswer, $script:PassingAnswer) }
        @{ Name = 'an object and then a string'; Answer = @($script:PassingAnswer, 'stray output') }
        @{ Name = 'a string and then an object'; Answer = @('stray output', $script:PassingAnswer) }
        @{ Name = 'one object that has no member at all'; Answer = [pscustomobject]@{} }
    )
    $script:CheckStateRefusedCases = @(
        @{ Name = "the state 'fail'"; State = 'fail' }
        @{ Name = "the state 'PASS' in capitals"; State = 'PASS' }
        @{ Name = "the state 'Unavailable' with a capital"; State = 'Unavailable' }
        @{ Name = 'an empty state'; State = '' }
        @{ Name = 'a number'; State = 1 }
        @{ Name = 'a null'; State = $null }
        @{ Name = 'a list that holds pass'; State = @('pass') }
        @{ Name = 'an empty list'; State = @() }
    )
    $script:CheckIdRefusedCases = @(
        @{ Name = 'an id with a space and capitals'; Id = 'Private Endpoint' }
        @{ Name = 'an id with a capital letter'; Id = 'Target-Vnet' }
        @{ Name = 'an id with a trailing line feed'; Id = "target-vnet`n" }
        @{ Name = 'an id of 65 characters, one more than a token has'; Id = ('a' * 65) }
        @{ Name = 'an empty id'; Id = '' }
        @{ Name = 'a number'; Id = 42 }
        @{ Name = 'a list that holds a token'; Id = @('target-vnet') }
    )
    $script:StageTimeCases = @(
        @{
            Name = 'a provider that lists the data-ready time before the time that the job completed'
            Override = @{ jobStartedAt = '2026-10-22T08:00:05Z'; jobCompletedAt = '2026-10-22T08:10:17Z'; dataReadyAt = '2026-10-22T08:09:00Z' }
            StartedAt = '2026-10-22T08:00:00Z'; CompletedAt = '2026-10-22T08:10:17Z'; DurationMs = 617000
        }
        @{
            Name = 'no request, and the earliest time listed last'
            Override = @{ requestedAt = $null; jobStartedAt = '2026-10-22T08:00:05Z'; jobCompletedAt = '2026-10-22T08:10:17Z'; dataReadyAt = '2026-10-22T08:00:01Z' }
            StartedAt = '2026-10-22T08:00:01Z'; CompletedAt = '2026-10-22T08:10:17Z'; DurationMs = 616000
        }
        @{
            Name = 'job times that are all earlier than the request (clocks that disagree)'
            Override = @{ jobStartedAt = '2026-10-22T07:50:00Z'; jobCompletedAt = '2026-10-22T07:55:00Z'; dataReadyAt = '2026-10-22T07:56:00Z' }
            StartedAt = '2026-10-22T08:00:00Z'; CompletedAt = '2026-10-22T08:00:00Z'; DurationMs = 0
        }
        @{
            Name = 'a request that is the only known time'
            Override = @{ jobStartedAt = $null; jobCompletedAt = $null; dataReadyAt = $null }
            StartedAt = '2026-10-22T08:00:00Z'; CompletedAt = '2026-10-22T08:00:00Z'; DurationMs = 0
        }
    )
    $script:NoRunIdCases = @(
        @{ Name = 'a context with no RunId member'; Drop = $true; RunId = $null }
        @{ Name = 'a RunId that is null'; Drop = $false; RunId = $null }
        @{ Name = 'a RunId that is the empty string'; Drop = $false; RunId = '' }
        @{ Name = 'a RunId that is a number'; Drop = $false; RunId = 12345 }
        @{ Name = 'a RunId that is a list that holds the run id'; Drop = $false; RunId = @('dr-20261022-0a1b2c3d') }
        @{ Name = 'a RunId that is an empty list'; Drop = $false; RunId = @() }
        @{ Name = 'a RunId that is a list of two run ids'; Drop = $false; RunId = @('dr-20261022-0a1b2c3d', 'dr-20261022-0a1b2c3d') }
    )
    $script:ListPathCases = foreach ($path in @('success-object', 'success-dictionary', 'failure-object', 'failure-dictionary')) {
        foreach ($member in @('restoredRefs', 'cleanupRefs', 'measurements', 'findings', 'checks', 'skipped')) {
            foreach ($shape in @('empty', 'one')) { @{ Path = $path; Member = $member; Shape = $shape } }
        }
    }
    # The reason of an unavailable check is kept when it is text and is 'unspecified' for anything else, a list that holds a text included.
    $script:CheckReasonCases = @(
        @{ Name = 'a text'; Reason = 'no virtual network in the twin group'; Expected = 'no virtual network in the twin group' }
        @{ Name = 'no reason'; Reason = $null; Expected = 'unspecified' }
        @{ Name = 'the empty text'; Reason = ''; Expected = 'unspecified' }
        @{ Name = 'a number'; Reason = 7; Expected = 'unspecified' }
        @{ Name = 'a list that holds a text'; Reason = @('no virtual network in the twin group'); Expected = 'unspecified' }
        @{ Name = 'an empty list'; Reason = @(); Expected = 'unspecified' }
        @{ Name = 'a list of two texts'; Reason = @('no virtual network', 'no quota'); Expected = 'unspecified' }
    )
    # What a member can hold, in the three kinds of holder that the module reads: Get-RestoreMemberValue gives each back as it is stored.
    $script:StoredValueCase = foreach ($holder in @('an ordered dictionary', 'a hashtable', 'an object')) {
        foreach ($value in @(
                @{ What = 'a text'; Value = 'text'; List = $false }
                @{ What = 'a number'; Value = 7; List = $false }
                @{ What = 'the boolean false'; Value = $false; List = $false }
                @{ What = 'an empty list'; Value = @(); List = $true }
                @{ What = 'a list of one text'; Value = @('a'); List = $true }
                @{ What = 'a list of two texts'; Value = @('a', 'b'); List = $true }
                @{ What = 'a list that holds a list'; Value = @(, @('a')); List = $true }
                @{ What = 'a list of one object'; Value = @([pscustomobject]@{ a = 1 }); List = $true }
            )) {
            @{ Holder = $holder; What = $value.What; Value = $value.Value; List = $value.List }
        }
    }
    $script:ScalarValueCase = @($script:StoredValueCase | Where-Object { -not $_.List })
    # What a group of the context can be when it is no text. The source-group guard compares two texts, so each of these is refused before it, with an
    # ArgumentException that names the member and never repeats the value (Canary is what the message must not hold). The third shape is the one that the
    # guard itself would refuse, as the same group, if a cast had turned the list into its item: the order of the two checks shows in it.
    $script:GroupNotTextCases = foreach ($member in @('TwinRg', 'SourceCellRg')) {
        $otherMember = $(if ($member -ceq 'TwinRg') { 'SourceCellRg' } else { 'TwinRg' })
        $otherGroup = $(if ($member -ceq 'TwinRg') { 'rg-source-cell' } else { 'rg-twin' })
        foreach ($shape in @(
                @{ Name = 'a list of two texts'; Value = @('canary-rg-one', 'canary-rg-two'); Canary = 'canary-rg' }
                @{ Name = 'a list of one text'; Value = @('canary-rg-one'); Canary = 'canary-rg' }
                @{ Name = 'a list of one text that is the other group, which the guard would refuse as the same group'; Value = @($otherGroup); Canary = $otherGroup }
                @{ Name = 'an empty list'; Value = @(); Canary = $script:Nothing }
                @{ Name = 'a number'; Value = 424242; Canary = '424242' }
                @{ Name = 'the boolean true'; Value = $true; Canary = 'True' }
                @{ Name = 'a list that holds a list'; Value = @(, @('canary-rg-one')); Canary = 'canary-rg' }
                @{ Name = 'an object'; Value = [pscustomobject]@{ name = 'canary-rg-one' }; Canary = 'canary-rg' }
                @{ Name = 'null'; Value = $script:Nothing; Canary = $script:Nothing }
                @{ Name = 'a member that the context does not have'; Value = $script:Nothing; Canary = $script:Nothing; Absent = $true }
                @{ Name = 'the empty text'; Value = ''; Canary = $script:Nothing }
                @{ Name = 'a text of spaces and a tab'; Value = "  `t"; Canary = $script:Nothing }
            )) {
            @{ Member = $member; OtherMember = $otherMember; Name = $shape.Name; Value = $shape.Value; Canary = $shape.Canary; Absent = [bool]$shape['Absent'] }
        }
    }
    # A list option that spec.restore.options holds when it is a dictionary and not an object (a manifest that was never a JSON text is one): it reaches the
    # provider as it is. Expected is the JSON that the provider writes for it.
    $script:DictionaryOptionCases = foreach ($holder in @('an ordered dictionary', 'a hashtable')) {
        @{ Holder = $holder; Name = 'an empty list'; Value = @(); Expected = '[]' }
        @{ Holder = $holder; Name = 'a list of one text'; Value = @('a'); Expected = '["a"]' }
        @{ Holder = $holder; Name = 'a list of two texts'; Value = @('a', 'b'); Expected = '["a","b"]' }
        @{ Holder = $holder; Name = 'a list that holds a list'; Value = @(, @('a')); Expected = '[["a"]]' }
    }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderModule = Join-Path $script:LibDir 'RestoreProvider.psm1'
    $script:RunTagModule = Join-Path $script:LibDir 'ForgeRunTag.psm1'
    $script:SchemaDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema'
    $script:C203Schema = Get-Content -LiteralPath (Join-Path $script:SchemaDir 'restore-provider-result.schema.json') -Raw
    $script:C201Schema = Get-Content -LiteralPath (Join-Path $script:SchemaDir 'stage-module-result.schema.json') -Raw
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:Run = 'dr-20261022-0a1b2c3d'

    # az is never reached: a global function that throws stands in front of the real command, and the harness runs inside the offline guard. The
    # function is removed in the AfterAll, and one that was there before comes back.
    $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    function global:az { throw 'az was called by a test that must never call it' }

    # CI runs every file of tests/unit in one Pester process: a lib module that another file loaded stays loaded, and this file removes only what it loaded itself.
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    $script:LibStateBefore = Get-FakeArmLibState

    Import-Module $script:RunTagModule -Force -ErrorAction Stop
    Import-Module $script:ProviderModule -Force -ErrorAction Stop

    function Get-ThrownError {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script; $null } catch { $_ }
    }

    function Test-AgainstSchema {
        param([Parameter(Mandatory)][AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Schema)
        $json = ConvertTo-Json -InputObject $Value -Depth 30 -Compress
        [bool](Test-Json -Json $json -Schema $Schema -ErrorAction SilentlyContinue)
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$RunId = $script:Run, [string]$SourceCellRg = 'rg-source-cell', [string]$TwinRg = 'rg-twin', [AllowNull()][object]$Manifest = $null)
        [pscustomobject]@{
            Stage          = 'restore'
            RunId          = $RunId
            SubscriptionId = $script:Sub
            Region         = 'westus'
            SourceCellRg   = $SourceCellRg
            TwinRg         = $TwinRg
            Twin           = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = $TwinRg; Region = 'westus'; VnetId = $null }
            Restore        = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @(); CleanupRefs = @() }
            Extension      = [pscustomobject]@{ TtlMinutes = 480 }
            Manifest       = $Manifest
            DeadlineUtc    = $null
            Spy            = [System.Collections.Generic.List[string]]::new()
            Result         = $null
        }
    }

    function New-Row {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Id, [bool]$Enabled = $true, [AllowNull()][string]$Reason = $null, [string]$Stage = 'restore')
        [pscustomobject]@{ id = $Id; stage = $Stage; enabled = $Enabled; mode = 'gate'; required = $false; options = [pscustomobject]@{}; source = 'default'; reason = $Reason }
    }

    function New-Descriptor {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [Parameter(Mandatory)][string]$Id, [bool]$Native = $true, [switch]$Licence, [string]$Tier = 'P1', [string]$Maturity = 'ga',
            [string[]]$Value = @('azure-backup'), [switch]$NoImplementation, [switch]$NoPrerequisite
        )
        $prerequisites = @([pscustomobject]@{ id = 'target-vnet'; kind = 'network'; description = 'The twin network' })
        if (-not $NoPrerequisite) { $prerequisites += [pscustomobject]@{ id = 'backup-provider'; kind = 'customer-config'; description = 'The backup source'; values = $Value } }
        $descriptor = [ordered]@{ id = $Id; stage = 'restore'; class = 'restore-provider'; tier = $Tier; maturity = $Maturity; native = $Native; prerequisites = $prerequisites }
        if ($Licence) { $descriptor['licence'] = [pscustomobject]@{ spdx = 'MIT'; class = 'bundle'; invocation = 'container' } }
        if (-not $NoImplementation) { $descriptor['implementation'] = [pscustomobject]@{ script = "$Id.ps1" } }
        [pscustomobject]$descriptor
    }

    function New-Manifest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([AllowNull()][string]$Provider = 'azure-backup', [AllowNull()][string]$Partner = $null, [AllowNull()][string]$Explicit = $null, [AllowNull()][hashtable]$RestoreOptions = $null)
        $source = [ordered]@{}
        if ($null -ne $Provider) { $source['backupProvider'] = $Provider }
        if ($null -ne $Partner) { $source['backupPartner'] = $Partner }
        $spec = [ordered]@{ source = [pscustomobject]$source }
        if ($null -ne $Explicit -or $null -ne $RestoreOptions) {
            $restore = [ordered]@{}
            if ($null -ne $Explicit) { $restore['provider'] = $Explicit }
            if ($null -ne $RestoreOptions) { $restore['options'] = [pscustomobject]$RestoreOptions }
            $spec['restore'] = [pscustomobject]$restore
        }
        [pscustomobject]@{ spec = [pscustomobject]$spec }
    }

    function New-C203 {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Override = @{})
        $result = [ordered]@{
            provider      = [ordered]@{ id = 'azure-backup-vm'; version = '1.0.0'; kind = 'native' }
            recoveryPoint = [ordered]@{ id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1'; createdAt = '2026-10-22T07:30:00Z'; tier = 'snapshot'; tierNative = 'InstantRP'; consistency = 'crash'; source = 'azure-backup' }
            requestedAt   = '2026-10-22T08:00:00Z'
            jobStartedAt  = '2026-10-22T08:00:05Z'
            jobCompletedAt = '2026-10-22T08:10:17Z'
            dataReadyAt   = '2026-10-22T08:11:00Z'
            restoredRefs  = @()
            cleanupRefs   = @()
            preflight     = [ordered]@{ checks = @([ordered]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) }
            cost          = [ordered]@{}
        }
        foreach ($key in $Override.Keys) { $result[$key] = $Override[$key] }
        $result
    }

    function New-Finding {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Id = 'tagging-failed', [string]$Severity = 'low')
        [ordered]@{ id = $Id; severity = $Severity; category = 'configuration'; title = "Title of $Id"; resourceRef = 'ref-1'; evidenceRef = 'evidence-1'; remediation = 'Tag it by hand'; confidence = 0.75 }
    }

    # A list member of a restore-provider-result result as the test needs it: empty, or holding one item that is valid for that member. The unary comma keeps an
    # empty array an empty array on its way out of the function.
    function New-ListMember {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Member, [Parameter(Mandatory)][ValidateSet('empty', 'one')][string]$Shape)
        if ($Shape -ceq 'empty') { return , @() }
        $id = "/subscriptions/$($script:Sub)/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/st1"
        switch ($Member) {
            'restoredRefs' { , @([pscustomobject]@{ kind = 'storage-account'; shape = 'files'; resourceId = $id }) }
            'cleanupRefs' { , @([pscustomobject]@{ kind = 'storage-account'; resourceId = $id; createdByRunId = $script:Run }) }
            'measurements' { , @([ordered]@{ name = 'restore.warmshell.swap'; value = 42; unit = 's'; source = 'forge-timer'; observedAt = '2026-10-22T08:10:30Z' }) }
            'findings' { , @((New-Finding)) }
            'checks' { , @([ordered]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) }
            'skipped' { , @([pscustomobject]@{ id = 'other'; reason = 'lower-precedence' }) }
        }
    }

    # A holder of one member named member, of the kind that the readers of the module take: an ordered dictionary, a hashtable or an object.
    function New-Holder {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [Parameter(Mandatory)][ValidateSet('an ordered dictionary', 'a hashtable', 'an object')][string]$Kind,
            [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Value
        )
        switch ($Kind) {
            'an ordered dictionary' { $holder = [ordered]@{}; $holder['member'] = $Value }
            'a hashtable' { $holder = @{}; $holder['member'] = $Value }
            default { $holder = [pscustomobject]@{ member = $null }; $holder.member = $Value }
        }
        $holder
    }

    function New-ProviderRoot {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $root -Force
        $root
    }

    function Write-ProviderScript {
        param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Body)
        $text = "param([Parameter(Mandatory)][pscustomobject]`$Context, [hashtable]`$Options = @{}, [switch]`$Preflight)`n" + $Body + "`n"
        [System.IO.File]::WriteAllText((Join-Path $Root "$Id.ps1"), $text, [System.Text.UTF8Encoding]::new($false))
    }

    # The executor is mocked in the scope of RestoreProvider with Pester's Mock (a function that the module under test calls from its own
    # scope is replaced with -ModuleName, and a mock ends with the test that made it). Nothing here replaces a function of a lib module.
    function Set-CleanupDouble {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([AllowNull()][object]$Answer = $null)
        $script:CleanupSpy = [System.Collections.Generic.List[object]]::new()
        $script:CleanupAnswer = $Answer
        Mock Invoke-RestoreCleanup -ModuleName RestoreProvider -MockWith {
            # The parameters that the call did not pass have no variable under strict mode, so the spy reads the bound ones.
            $bound = $PesterBoundParameters
            $script:CleanupSpy.Add([pscustomobject]@{
                    Refs        = @($bound['CleanupRefs'])
                    Context     = $bound['Context']
                    HandlerRoot = $(if ($bound.ContainsKey('HandlerRoot')) { $bound['HandlerRoot'] } else { $null })
                    Protected   = $(if ($bound.ContainsKey('ProtectedResourceGroup')) { $bound['ProtectedResourceGroup'] } else { $null })
                    Budget      = $(if ($bound.ContainsKey('BudgetSeconds')) { $bound['BudgetSeconds'] } else { 600 })
                    Confirm     = $(if ($bound.ContainsKey('Confirm')) { [bool]$bound['Confirm'] } else { $null })
                })
            if ($null -ne $script:CleanupAnswer) { return $script:CleanupAnswer }
            [pscustomobject]@{ removed = @(@($bound['CleanupRefs'] | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = $null } })); failed = @(); skipped = @(); wouldRemove = @() }
        }
    }

    function Get-CleanupSpy {
        @($script:CleanupSpy.ToArray())
    }
}

AfterAll {
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
    Remove-FakeArmOwnModule -State $script:LibStateBefore
}

Describe 'RestoreProvider.psm1 module' {

    It 'exports exactly the documented functions of the pinned surface that exist at this checkpoint, and nothing that is not pinned' {
        $surface = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'restore' 'restore-surface.json') -Raw | ConvertFrom-Json
        $pinned = @($surface.modules.'RestoreProvider.psm1')
        $exported = @((Get-Module RestoreProvider).ExportedFunctions.Keys)
        foreach ($name in $exported) { $pinned | Should -Contain $name -Because "$name is exported but not pinned" }
        foreach ($name in @('Resolve-RestorePlan', 'Invoke-RestoreProvider', 'Add-RestoreCleanupRef', 'Set-RestoreCleanupProof', 'ConvertTo-RestoreModuleResult')) {
            $exported | Should -Contain $name
        }
    }

    It 'begins with the #Requires line of the repository floor' {
        (Get-Content -LiteralPath $script:ProviderModule -TotalCount 1) | Should -Match '^#Requires -Version 7\.4'
    }

    It 'derives the default provider root from the module folder, as an absolute path that never follows the working directory' {
        $expected = [System.IO.Path]::GetFullPath((Join-Path $script:LibDir '..' 'stage-modules' 'restore'))
        $before = & (Get-Module RestoreProvider) { Get-RestoreProviderRoot }
        Push-Location $TestDrive
        try { $after = & (Get-Module RestoreProvider) { Get-RestoreProviderRoot } }
        finally { Pop-Location }
        [System.IO.Path]::IsPathRooted($before) | Should -BeTrue
        $before | Should -BeExactly $expected
        $after | Should -BeExactly $expected
    }
}

Describe 'the readers of a member of a dictionary or an object' {

    It 'Get-RestoreMemberValue gives <What> back as it is stored in <Holder>: a list stays a list and an empty list stays an empty list' -ForEach $script:StoredValueCase {
        $stored = New-Holder -Kind $Holder -Value $Value
        $read = & (Get-Module RestoreProvider) {
            param($Stored)
            $value = Get-RestoreMemberValue -InputObject $Stored -Name 'member'
            [pscustomobject]@{ IsList = ($value -is [System.Array]); Json = (ConvertTo-Json -InputObject $value -Depth 5 -Compress) }
        } $stored
        $read.IsList | Should -Be $List
        $read.Json | Should -BeExactly (ConvertTo-Json -InputObject $Value -Depth 5 -Compress)
    }

    It 'Get-RestoreMemberValue answers null for a member that is not there, for a member that holds null and for no holder at all' {
        $answer = & (Get-Module RestoreProvider) {
            [pscustomobject]@{
                MissingInDictionary = ($null -eq (Get-RestoreMemberValue -InputObject ([ordered]@{ other = 1 }) -Name 'member'))
                MissingInTable      = ($null -eq (Get-RestoreMemberValue -InputObject @{ other = 1 } -Name 'member'))
                MissingInObject     = ($null -eq (Get-RestoreMemberValue -InputObject ([pscustomobject]@{ other = 1 }) -Name 'member'))
                NullInTable         = ($null -eq (Get-RestoreMemberValue -InputObject @{ member = $null } -Name 'member'))
                NullInObject        = ($null -eq (Get-RestoreMemberValue -InputObject ([pscustomobject]@{ member = $null }) -Name 'member'))
                NoHolder            = ($null -eq (Get-RestoreMemberValue -InputObject $null -Name 'member'))
            }
        }
        foreach ($property in $answer.PSObject.Properties) { $property.Value | Should -BeTrue -Because $property.Name }
    }

    It 'Get-RestoreMember still gives <What> in <Holder> back as it is, for the callers that read a scalar, and null for a member that is not there' -ForEach $script:ScalarValueCase {
        $stored = New-Holder -Kind $Holder -Value $Value
        $read = & (Get-Module RestoreProvider) {
            param($Stored)
            $value = Get-RestoreMember -InputObject $Stored -Name 'member'
            [pscustomobject]@{ Json = (ConvertTo-Json -InputObject $value -Compress); Type = $value.GetType().FullName; Missing = ($null -eq (Get-RestoreMember -InputObject $Stored -Name 'other')) }
        } $stored
        $read.Json | Should -BeExactly (ConvertTo-Json -InputObject $Value -Compress)
        $read.Type | Should -BeExactly $Value.GetType().FullName
        $read.Missing | Should -BeTrue
    }
}

Describe 'Resolve-RestorePlan' {

    It 'returns the documented members for one provider' {
        $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'azure-backup-vm') -Descriptor @(New-Descriptor -Id 'azure-backup-vm')
        $names = @($plan.PSObject.Properties.Name)
        foreach ($member in @('chosen', 'skipped', 'warnings')) { $names | Should -Contain $member }
        $plan.chosen | Should -BeExactly 'azure-backup-vm'
        @($plan.skipped).Count | Should -Be 0
        @($plan.warnings).Count | Should -Be 0
    }

    It 'orders the candidates native, open source, partner, then tier, then id, and gives the first eligible one' {
        $rows = @('p-partner', 'z-oss', 'a-oss', 'native-b', 'native-a', 'native-p2') | ForEach-Object { New-Row -Id $_ }
        $descriptors = @(
            New-Descriptor -Id 'p-partner' -Native $false -Tier 'P1'
            New-Descriptor -Id 'z-oss' -Native $false -Licence -Tier 'P1'
            New-Descriptor -Id 'a-oss' -Native $false -Licence -Tier 'P2'
            New-Descriptor -Id 'native-b' -Tier 'P2'
            New-Descriptor -Id 'native-a' -Tier 'P2'
            New-Descriptor -Id 'native-p2' -Tier 'P1'
        )
        $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile $rows -Descriptor $descriptors
        $plan.chosen | Should -BeExactly 'native-p2'
        (@($plan.skipped | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'native-a,native-b,z-oss,a-oss,p-partner'
        foreach ($entry in @($plan.skipped)) { $entry.reason | Should -BeExactly 'lower-precedence' }
        $plan.chosenKind | Should -BeExactly 'native'
    }

    It 'takes the kind from the descriptor and never from the id' {
        $rows = @('partner-looking-native', 'native-looking-partner') | ForEach-Object { New-Row -Id $_ }
        $descriptors = @(
            New-Descriptor -Id 'partner-looking-native' -Native $true -Tier 'P3'
            New-Descriptor -Id 'native-looking-partner' -Native $false -Tier 'P1'
        )
        $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile $rows -Descriptor $descriptors
        $plan.chosen | Should -BeExactly 'partner-looking-native'
        $plan.chosenKind | Should -BeExactly 'native'
        $plan.skipped[0].id | Should -BeExactly 'native-looking-partner'
        $plan.skipped[0].reason | Should -BeExactly 'lower-precedence'
        $oss = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x' -Native $false -Licence)
        $oss.chosenKind | Should -BeExactly 'oss'
        $partner = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x' -Native $false)
        $partner.chosenKind | Should -BeExactly 'partner'
    }

    It 'ignores a row of another stage and an empty profile gives no provider' {
        $rows = @((New-Row -Id 'scan-thing' -Stage 'scan'), (New-Row -Id 'azure-backup-vm'))
        $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile $rows -Descriptor @(New-Descriptor -Id 'azure-backup-vm')
        $plan.chosen | Should -BeExactly 'azure-backup-vm'
        @($plan.skipped | ForEach-Object { $_.id }) | Should -Not -Contain 'scan-thing'
        $empty = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @()
        $empty.chosen | Should -BeNullOrEmpty
        @($empty.skipped).Count | Should -Be 0
    }

    It 'uses the first of two rows that hold the same id, ignores the second and warns once: <Name>' -ForEach $script:DuplicateRowCases {
        $rows = @((New-Row -Id 'dup' -Enabled $First), (New-Row -Id 'dup' -Enabled $Second))
        $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile $rows -Descriptor @(New-Descriptor -Id 'dup')
        [string]$plan.chosen | Should -BeExactly $Chosen
        (@($plan.skipped | ForEach-Object { '{0}:{1}' -f $_.id, $_.reason }) -join ',') | Should -BeExactly $Skipped -Because 'the id is listed once at most, and never for a row that is ignored'
        @($plan.warnings).Count | Should -Be 1
        $plan.warnings[0] | Should -BeExactly "The profile holds the restore row 'dup' more than once; the first one is used."
    }

    It 'does not count a row as enabled unless its enabled is the boolean true: <Name>' -ForEach $script:NotBooleanEnabledCases {
        $row = New-Row -Id 'x'
        if ($Missing) { $row.PSObject.Properties.Remove('enabled') } else { $row.enabled = $Enabled }
        $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @($row) -Descriptor @(New-Descriptor -Id 'x')
        $plan.chosen | Should -BeNullOrEmpty -Because 'a row that does not say true is off (fail closed)'
        @($plan.skipped).Count | Should -Be 1
        $plan.skipped[0].id | Should -BeExactly 'x'
        $plan.skipped[0].reason | Should -BeExactly 'disabled'
    }

    Context 'a member that is a list where the plan reads a text or a flag' {

        It 'ignores a row whose <Member> is a list that holds the right text' -ForEach @(
            @{ Member = 'stage'; Value = @('restore') }
            @{ Member = 'id'; Value = @('x') }
        ) {
            $row = New-Row -Id 'x'
            $row.$Member = $Value
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @($row) -Descriptor @(New-Descriptor -Id 'x')
            $plan.chosen | Should -BeNullOrEmpty
            @($plan.skipped).Count | Should -Be 0
        }

        It 'is not-implemented for a row whose descriptor has an id that is a list that holds the id of the row' {
            $descriptor = New-Descriptor -Id 'x'
            $descriptor.id = @('x')
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @($descriptor)
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'not-implemented'
        }

        It 'is not-implemented when the implementation script of the descriptor is a list that holds the name' {
            $descriptor = New-Descriptor -Id 'x'
            $descriptor.implementation.script = @('x.ps1')
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @($descriptor)
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'not-implemented'
        }

        It 'does not take a descriptor whose native is a list that holds true for a native one' {
            $descriptor = New-Descriptor -Id 'x'
            $descriptor.native = @($true)
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @($descriptor)
            $plan.chosen | Should -BeExactly 'x'
            $plan.chosenKind | Should -BeExactly 'partner'
        }

        It 'ranks a descriptor whose tier is a list that holds P1 after the descriptors that have a tier' {
            $listed = New-Descriptor -Id 'a-listed'
            $listed.tier = @('P1')
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @((New-Row -Id 'a-listed'), (New-Row -Id 'b-plain')) -Descriptor @($listed, (New-Descriptor -Id 'b-plain' -Tier 'P2'))
            $plan.chosen | Should -BeExactly 'b-plain'
            $plan.skipped[0].id | Should -BeExactly 'a-listed'
        }

        It 'is not-applicable when the id of the backup-provider prerequisite is a list that holds backup-provider' {
            $descriptor = New-Descriptor -Id 'x'
            $prerequisite = @($descriptor.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0]
            $prerequisite.id = @('backup-provider')
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @($descriptor)
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'not-applicable'
        }

        It 'is disabled, and not maturity-planned, for a switched-off row whose reason is a list that holds maturity-planned' {
            $row = New-Row -Id 'x' -Enabled $false
            $row.reason = @('maturity-planned')
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @($row) -Descriptor @(New-Descriptor -Id 'x')
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'disabled'
        }

        # These are read by the reader that unrolls a list, on purpose: it is the safe side of each. A list that holds planned still blocks the
        # descriptor, an empty list for a licence is no licence, and a provider that the manifest names as a list of one text keeps its name, whereas a
        # reader that keeps the value as it is would unblock the first, make an open-source tool of the second and drop the choice of the third.
        It 'still blocks a descriptor whose maturity is a list that holds planned' {
            $descriptor = New-Descriptor -Id 'x'
            $descriptor.maturity = @('planned')
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @($descriptor)
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'maturity-planned'
        }

        It 'does not take a descriptor whose licence is an empty list for an open-source tool' {
            $descriptor = New-Descriptor -Id 'x' -Native $false -Licence
            $descriptor.licence = @()
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'x') -Descriptor @($descriptor)
            $plan.chosen | Should -BeExactly 'x'
            $plan.chosenKind | Should -BeExactly 'partner'
        }

        It 'keeps the name of a provider that the manifest names as a list of one text, and skips the others as not-requested' {
            $manifest = New-Manifest -Explicit 'named-one'
            $manifest.spec.restore.provider = @('named-one')
            $plan = Resolve-RestorePlan -Manifest $manifest -Profile @((New-Row -Id 'a-first'), (New-Row -Id 'named-one')) -Descriptor @((New-Descriptor -Id 'a-first'), (New-Descriptor -Id 'named-one'))
            $plan.chosen | Should -BeExactly 'named-one'
            $plan.skipped[0].id | Should -BeExactly 'a-first'
            $plan.skipped[0].reason | Should -BeExactly 'not-requested'
        }
    }

    Context 'the six skip reasons' {

        It 'disabled: a row that is switched off' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'off' -Enabled $false -Reason 'disabled') -Descriptor @(New-Descriptor -Id 'off')
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'disabled'
        }

        It 'disabled: a row that is switched off and gives no reason' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'off' -Enabled $false) -Descriptor @(New-Descriptor -Id 'off')
            $plan.skipped[0].reason | Should -BeExactly 'disabled'
        }

        It 'maturity-planned: a switched-off row that says so, and a descriptor whose maturity is planned' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'soon' -Enabled $false -Reason 'maturity-planned') -Descriptor @(New-Descriptor -Id 'soon' -Maturity 'planned' -NoImplementation)
            $plan.skipped[0].reason | Should -BeExactly 'maturity-planned'
            $viaDescriptor = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'soon') -Descriptor @(New-Descriptor -Id 'soon' -Maturity 'planned' -NoImplementation)
            $viaDescriptor.chosen | Should -BeNullOrEmpty
            $viaDescriptor.skipped[0].reason | Should -BeExactly 'maturity-planned'
        }

        It 'not-implemented: a row without a descriptor, and a descriptor without an implementation script' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'ghost') -Descriptor @()
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'not-implemented'
            $noScript = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'hollow') -Descriptor @(New-Descriptor -Id 'hollow' -NoImplementation)
            $noScript.skipped[0].reason | Should -BeExactly 'not-implemented'
        }

        It 'not-applicable: the backup source is not among the values of the backup-provider prerequisite' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider 'restic') -Profile @(New-Row -Id 'azure-backup-vm') -Descriptor @(New-Descriptor -Id 'azure-backup-vm' -Value @('azure-backup'))
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'not-applicable'
        }

        It 'not-applicable: a descriptor that names no backup-provider prerequisite (it declares no source, so it is never chosen by guess)' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile @(New-Row -Id 'open') -Descriptor @(New-Descriptor -Id 'open' -NoPrerequisite)
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'not-applicable'
        }

        It 'not-requested: every other provider when the manifest names one' {
            $rows = @('azure-backup-vm', 'other') | ForEach-Object { New-Row -Id $_ }
            $descriptors = @((New-Descriptor -Id 'azure-backup-vm'), (New-Descriptor -Id 'other'))
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Explicit 'other') -Profile $rows -Descriptor $descriptors
            $plan.chosen | Should -BeExactly 'other'
            $plan.skipped[0].id | Should -BeExactly 'azure-backup-vm'
            $plan.skipped[0].reason | Should -BeExactly 'not-requested'
        }

        It 'lower-precedence: an eligible provider that comes after the chosen one' {
            $rows = @('first', 'second') | ForEach-Object { New-Row -Id $_ }
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile $rows -Descriptor @((New-Descriptor -Id 'first'), (New-Descriptor -Id 'second'))
            $plan.chosen | Should -BeExactly 'first'
            $plan.skipped[0].reason | Should -BeExactly 'lower-precedence'
        }

        It 'uses no reason outside the six' {
            $rows = @('a', 'b', 'c', 'd', 'e') | ForEach-Object { New-Row -Id $_ }
            $rows[1].enabled = $false
            $descriptors = @((New-Descriptor -Id 'a'), (New-Descriptor -Id 'b'), (New-Descriptor -Id 'c' -Maturity 'planned' -NoImplementation), (New-Descriptor -Id 'd' -Value @('restic')), (New-Descriptor -Id 'e' -NoImplementation))
            $plan = Resolve-RestorePlan -Manifest (New-Manifest) -Profile $rows -Descriptor $descriptors
            $closed = @('disabled', 'not-implemented', 'maturity-planned', 'not-applicable', 'not-requested', 'lower-precedence')
            foreach ($entry in @($plan.skipped)) { $closed | Should -Contain $entry.reason }
            $plan.chosen | Should -BeExactly 'a'
        }
    }

    Context 'applicability compares the source with the values of the backup-provider prerequisite, ordinally' {

        It 'chooses the provider whose values hold the source' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider 'mars') -Profile @(New-Row -Id 'agent') -Descriptor @(New-Descriptor -Id 'agent' -Value @('mars', 'mabs'))
            $plan.chosen | Should -BeExactly 'agent'
        }

        It 'is the control for the invisible variant of <Name>' -ForEach $script:InvisibleVariantCases {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider 'azure-backup') -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x' -Value @('azure-backup'))
            $plan.chosen | Should -BeExactly 'x'
        }

        It 'does not apply when the source carries <Name>' -ForEach $script:InvisibleVariantCases {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider $Variant) -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x' -Value @('azure-backup'))
            $plan.chosen | Should -BeNullOrEmpty
            $plan.skipped[0].reason | Should -BeExactly 'not-applicable'
        }

        It 'does not apply when only the letter case differs' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider 'Azure-Backup') -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x' -Value @('azure-backup'))
            $plan.chosen | Should -BeNullOrEmpty
        }

        It 'does not choose by an explicit name that carries <Name>' -ForEach @(
            @{ Name = 'a zero-width space'; Explicit = ('x' + [string][char]0x200B) }
            @{ Name = 'a soft hyphen'; Explicit = ('x' + [string][char]0x00AD) }
            @{ Name = 'a different letter case'; Explicit = 'X' }
        ) {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Explicit $Explicit) -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x')
            $plan.chosen | Should -BeNullOrEmpty -Because 'the provider that was named is not the one that exists, and nothing else may be chosen in its place'
        }
    }

    Context 'the source field: backupProvider, backupPartner or an error' {

        It 'resolves only backupPartner as partner followed by its value, with a deprecation warning' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider $null -Partner 'litware') -Profile @(New-Row -Id 'partner-adapter') -Descriptor @(New-Descriptor -Id 'partner-adapter' -Native $false -Value @('partner:litware'))
            $plan.chosen | Should -BeExactly 'partner-adapter'
            @($plan.warnings).Count | Should -Be 1
            $plan.warnings[0] | Should -Match 'backupPartner'
            $plan.warnings[0] | Should -Match 'deprecated'
        }

        It 'does not match a partner descriptor by the bare value, only by partner and its value' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider $null -Partner 'litware') -Profile @(New-Row -Id 'p') -Descriptor @(New-Descriptor -Id 'p' -Native $false -Value @('litware'))
            $plan.chosen | Should -BeNullOrEmpty
        }

        It 'gives no warning for backupProvider' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Provider 'partner:litware') -Profile @(New-Row -Id 'p') -Descriptor @(New-Descriptor -Id 'p' -Native $false -Value @('partner:litware'))
            $plan.chosen | Should -BeExactly 'p'
            @($plan.warnings).Count | Should -Be 0
        }

        It 'is an error that names both fields when neither is given' {
            $thrown = Get-ThrownError { Resolve-RestorePlan -Manifest (New-Manifest -Provider $null) -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x') }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception.Message | Should -Match 'backupProvider'
            $thrown.Exception.Message | Should -Match 'backupPartner'
        }

        It 'is an error when both are given' {
            $thrown = Get-ThrownError { Resolve-RestorePlan -Manifest (New-Manifest -Provider 'azure-backup' -Partner 'litware') -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x') }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception.Message | Should -Match 'backupProvider'
            $thrown.Exception.Message | Should -Match 'backupPartner'
        }

        # A manifest that sets both fields is valid when backupProvider is exactly partner:<backupPartner> and is read as that provider, with the one
        # deprecation warning that the manifest validator gives too; it is an error that names both fields when they disagree. The data holds
        # no $null: a field that is not given says so with HasProvider and HasPartner.
        It 'reads <Label> as: <Outcome>' -ForEach @(
            @{ Label = 'backupProvider partner:litware with backupPartner litware (the pair agrees)'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = 'litware'; Refused = $false; Warnings = 1; Outcome = 'the provider, with the one deprecation warning' }
            @{ Label = 'backupProvider partner:litware with backupPartner tailspin (the pair disagrees)'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = 'tailspin'; Refused = $true; Warnings = 0; Outcome = 'an error that names both fields' }
            @{ Label = 'backupProvider only'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $false; Partner = ''; Refused = $false; Warnings = 0; Outcome = 'the provider, with no warning' }
            @{ Label = 'backupPartner only'; HasProvider = $false; Provider = ''; HasPartner = $true; Partner = 'litware'; Refused = $false; Warnings = 1; Outcome = 'partner:litware, with the one deprecation warning' }
            @{ Label = 'neither field'; HasProvider = $false; Provider = ''; HasPartner = $false; Partner = ''; Refused = $true; Warnings = 0; Outcome = 'an error that names both fields' }
        ) {
            $manifest = New-Manifest -Provider $(if ($HasProvider) { $Provider } else { $null }) -Partner $(if ($HasPartner) { $Partner } else { $null })
            $plan = $null
            $thrown = $null
            try { $plan = Resolve-RestorePlan -Manifest $manifest -Profile @(New-Row -Id 'p') -Descriptor @(New-Descriptor -Id 'p' -Native $false -Value @('partner:litware')) }
            catch { $thrown = $_ }
            if ($Refused) {
                $thrown | Should -Not -BeNullOrEmpty -Because 'this manifest has no backup source that the validator accepts'
                $thrown.Exception | Should -BeOfType ([System.ArgumentException])
                $thrown.Exception.Message | Should -Match 'spec\.source\.backupProvider' -Because 'the error names the field backupProvider'
                $thrown.Exception.Message | Should -Match 'spec\.source\.backupPartner' -Because 'the error names the field backupPartner'
            }
            else {
                $thrown | Should -BeNullOrEmpty -Because 'the manifest validator calls this manifest valid, so the resolver has to read it'
                $plan.chosen | Should -BeExactly 'p'
                @($plan.warnings).Count | Should -Be $Warnings
                if ($Warnings -gt 0) { $plan.warnings[0] | Should -BeExactly "'backupPartner' is deprecated, use 'backupProvider'" -Because 'the text is the one that the manifest validator gives' }
            }
        }

        It 'reads an empty or blank field as absent' {
            $thrown = Get-ThrownError { Resolve-RestorePlan -Manifest (New-Manifest -Provider ' ') -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x') }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception.Message | Should -Match 'backupPartner'
        }

        It 'does not read a list that holds the backup source as the backup source: <Name>' -ForEach @(
            @{ Name = 'backupProvider'; Source = [pscustomobject]@{ backupProvider = @('azure-backup') } }
            @{ Name = 'backupPartner'; Source = [pscustomobject]@{ backupPartner = @('litware') } }
        ) {
            $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ source = $Source } }
            $thrown = Get-ThrownError { Resolve-RestorePlan -Manifest $manifest -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x') }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception | Should -BeOfType ([System.ArgumentException])
            $thrown.Exception.Message | Should -Match 'backupProvider'
        }

        It 'is an error for a manifest with no spec at all' {
            $thrown = Get-ThrownError { Resolve-RestorePlan -Manifest ([pscustomobject]@{}) -Profile @(New-Row -Id 'x') -Descriptor @(New-Descriptor -Id 'x') }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception.Message | Should -Match 'backupProvider'
        }
    }

    Context 'an explicit provider never falls through' {

        BeforeAll {
            $script:TwoRows = @('azure-backup-vm', 'fallback') | ForEach-Object { New-Row -Id $_ }
        }

        It 'chooses the named provider when it is eligible, although another one has precedence' {
            $descriptors = @((New-Descriptor -Id 'azure-backup-vm' -Tier 'P1'), (New-Descriptor -Id 'fallback' -Tier 'P4'))
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Explicit 'fallback') -Profile $script:TwoRows -Descriptor $descriptors
            $plan.chosen | Should -BeExactly 'fallback'
        }

        It 'gives no provider and no fall-through when the named provider is <Name>' -ForEach @(
            @{ Name = 'disabled'; Disable = $true; Planned = $false; NoScript = $false; Values = @('azure-backup'); Reason = 'disabled' }
            @{ Name = 'planned'; Disable = $false; Planned = $true; NoScript = $true; Values = @('azure-backup'); Reason = 'maturity-planned' }
            @{ Name = 'not implemented'; Disable = $false; Planned = $false; NoScript = $true; Values = @('azure-backup'); Reason = 'not-implemented' }
            @{ Name = 'not applicable'; Disable = $false; Planned = $false; NoScript = $false; Values = @('restic'); Reason = 'not-applicable' }
        ) {
            $named = New-Row -Id 'named' -Enabled (-not $Disable)
            $maturity = if ($Planned) { 'planned' } else { 'ga' }
            $namedDescriptor = if ($NoScript) { New-Descriptor -Id 'named' -Maturity $maturity -Value $Values -NoImplementation } else { New-Descriptor -Id 'named' -Maturity $maturity -Value $Values }
            $rows = @($named, (New-Row -Id 'eligible-other'))
            $descriptors = @($namedDescriptor, (New-Descriptor -Id 'eligible-other'))
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Explicit 'named') -Profile $rows -Descriptor $descriptors
            $plan.chosen | Should -BeNullOrEmpty
            $entry = @($plan.skipped | Where-Object { $_.id -ceq 'named' })
            $entry.Count | Should -Be 1
            $entry[0].reason | Should -BeExactly $Reason
            $other = @($plan.skipped | Where-Object { $_.id -ceq 'eligible-other' })
            $other[0].reason | Should -BeExactly 'not-requested'
        }

        It 'gives no provider when the named provider is not in the profile at all' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -Explicit 'missing') -Profile $script:TwoRows -Descriptor @((New-Descriptor -Id 'azure-backup-vm'), (New-Descriptor -Id 'fallback'))
            $plan.chosen | Should -BeNullOrEmpty
            $entry = @($plan.skipped | Where-Object { $_.id -ceq 'missing' })
            $entry.Count | Should -Be 1
            $entry[0].reason | Should -BeExactly 'not-implemented'
        }

        It 'does not read a spec.restore without a provider as an explicit request' {
            $plan = Resolve-RestorePlan -Manifest (New-Manifest -RestoreOptions @{ timeoutMinutes = 30 }) -Profile $script:TwoRows -Descriptor @((New-Descriptor -Id 'azure-backup-vm'), (New-Descriptor -Id 'fallback'))
            $plan.chosen | Should -BeExactly 'azure-backup-vm'
        }
    }
}

Describe 'Add-RestoreCleanupRef' {

    BeforeEach {
        $script:Ctx = New-TestContext
        $script:Id1 = "/subscriptions/$($script:Sub)/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/st1"
    }

    It 'appends {kind, resourceId, createdByRunId} with the run id of the context and returns the ref' {
        $ref = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1
        $ref.kind | Should -BeExactly 'storage-account'
        $ref.resourceId | Should -BeExactly $script:Id1
        $ref.createdByRunId | Should -BeExactly $script:Run
        (@($ref.PSObject.Properties.Name) -join ',') | Should -BeExactly 'kind,resourceId,createdByRunId'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        $script:Ctx.Restore.CleanupRefs[0].resourceId | Should -BeExactly $script:Id1
    }

    It 'adds the proof properties of the hashtable after the three core members, in key order' {
        $ref = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'role-assignment' -ResourceId $script:Id1 -Proof @{ requestedAt = '2026-10-22T08:00:00Z'; jobId = 'j-1' }
        (@($ref.PSObject.Properties.Name) -join ',') | Should -BeExactly 'kind,resourceId,createdByRunId,jobId,requestedAt'
        $ref.jobId | Should -BeExactly 'j-1'
        $ref.requestedAt | Should -BeExactly '2026-10-22T08:00:00Z'
    }

    It 'keeps the order of the refs it records and records one ref for each call' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'private-endpoint' -ResourceId ($script:Id1 + '/pe')
        (@($script:Ctx.Restore.CleanupRefs | ForEach-Object { $_.kind }) -join ',') | Should -BeExactly 'storage-account,private-endpoint'
    }

    It 'appends in place when the list of the context is a growable list, and replaces the array when it is an array' {
        $list = [System.Collections.Generic.List[object]]::new()
        $script:Ctx.Restore.CleanupRefs = $list
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1
        [object]::ReferenceEquals($script:Ctx.Restore.CleanupRefs, $list) | Should -BeTrue
        $list.Count | Should -Be 1
        $script:Ctx.Restore.CleanupRefs = @()
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
    }

    It 'accepts the proof <Name>' -ForEach $script:ProofAcceptedCases {
        $ref = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1 -Proof $Proof
        foreach ($key in $Proof.Keys) { $ref.$key | Should -Be $Proof[$key] }
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
    }

    It 'refuses the proof <Name> and leaves the context unchanged' -ForEach $script:ProofRefusedCases {
        $before = ConvertTo-Json -InputObject $script:Ctx.Restore -Depth 10 -Compress
        $thrown = Get-ThrownError { Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1 -Proof $Proof }
        $thrown | Should -Not -BeNullOrEmpty
        (ConvertTo-Json -InputObject $script:Ctx.Restore -Depth 10 -Compress) | Should -BeExactly $before
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'never puts the refused proof value into the message' {
        $thrown = Get-ThrownError { Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1 -Proof @{ jobId = ('CANARY-' + ('x' * 260)) } }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -Not -Match 'CANARY'
    }

    It 'refuses a kind outside the handler-name rule and an empty resource id with a binding error' -ForEach @(
        @{ Name = 'an uppercase kind'; Kind = 'Storage-Account'; Id = 'x' }
        @{ Name = 'a path separator'; Kind = 'storage/account'; Id = 'x' }
        @{ Name = 'a dot-dot'; Kind = '..'; Id = 'x' }
        @{ Name = 'a trailing dash'; Kind = 'storage-'; Id = 'x' }
        @{ Name = 'a trailing line feed'; Kind = "storage-account`n"; Id = 'x' }
        @{ Name = 'an empty id'; Kind = 'storage-account'; Id = '' }
    ) {
        (Get-ThrownError { Add-RestoreCleanupRef -Context $script:Ctx -Kind $Kind -ResourceId $Id }) | Should -Not -BeNullOrEmpty
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'refuses a context that has no list of cleanup refs, and calls no Azure' {
        $bare = [pscustomobject]@{ RunId = $script:Run; Restore = [pscustomobject]@{} }
        (Get-ThrownError { Add-RestoreCleanupRef -Context $bare -Kind 'storage-account' -ResourceId $script:Id1 }) | Should -Not -BeNullOrEmpty
    }

    It 'refuses <Name> with an ArgumentException that names the context and the run id, and records nothing' -ForEach $script:NoRunIdCases {
        $list = [System.Collections.Generic.List[object]]::new()
        $script:Ctx.Restore.CleanupRefs = $list
        $recorded = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1
        if ($Drop) { $script:Ctx.PSObject.Properties.Remove('RunId') } else { $script:Ctx.RunId = $RunId }
        $thrown = Get-ThrownError { Add-RestoreCleanupRef -Context $script:Ctx -Kind 'private-endpoint' -ResourceId ($script:Id1 + '/pe') -Proof @{ jobId = 'j' } }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception | Should -BeOfType ([System.ArgumentException])
        $thrown.Exception.ParamName | Should -BeExactly 'Context'
        $thrown.Exception.Message | Should -Match 'RunId'
        [object]::ReferenceEquals($script:Ctx.Restore.CleanupRefs, $list) | Should -BeTrue
        $list.Count | Should -Be 1 -Because 'the list holds the one ref of the call before it and nothing of the refused call'
        [object]::ReferenceEquals($list[0], $recorded) | Should -BeTrue
    }

    It 'validates against the restore-provider result schema once it is in a result, and each refused proof makes the result invalid' {
        $ref = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1 -Proof @{ jobId = ('x' * 256); attempt = 2; flag = $true }
        Test-AgainstSchema -Value (New-C203 -Override @{ cleanupRefs = @($ref) }) -Schema $script:C203Schema | Should -BeTrue
        foreach ($bad in @(@{ jobId = @{ a = 1 } }, @{ jobId = @('a') }, @{ jobId = $null }, @{ jobId = ('x' * 257) })) {
            $broken = [ordered]@{ kind = 'storage-account'; resourceId = $script:Id1; createdByRunId = $script:Run }
            foreach ($key in $bad.Keys) { $broken[$key] = $bad[$key] }
            Test-AgainstSchema -Value (New-C203 -Override @{ cleanupRefs = @($broken) }) -Schema $script:C203Schema | Should -BeFalse
        }
    }
}

Describe 'Set-RestoreCleanupProof' {

    BeforeEach {
        $script:Ctx = New-TestContext
        $script:Id1 = "/subscriptions/$($script:Sub)/resourceGroups/rg-twin/providers/Microsoft.RecoveryServices/vaults/vault1"
    }

    It 'adds a proof to the ref that Add-RestoreCleanupRef recorded, leaves one ref and returns it' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ requestedAt = '2026-10-22T08:00:00Z' }
        $ref = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j-1' }
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        $ref.jobId | Should -BeExactly 'j-1'
        $ref.requestedAt | Should -BeExactly '2026-10-22T08:00:00Z' -Because 'it changes nothing else'
        $script:Ctx.Restore.CleanupRefs[0].jobId | Should -BeExactly 'j-1'
        $script:Ctx.Restore.CleanupRefs[0].kind | Should -BeExactly 'scope-set'
        $script:Ctx.Restore.CleanupRefs[0].createdByRunId | Should -BeExactly $script:Run
    }

    It 'replaces a proof property that is already there' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'old' }
        $ref = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'new' }
        $ref.jobId | Should -BeExactly 'new'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
    }

    It 'matches the id without regard to letter case, as Azure does, and the kind exactly' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1
        $ref = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1.ToUpperInvariant() -Proof @{ jobId = 'j' }
        $ref.jobId | Should -BeExactly 'j'
        $ref.resourceId | Should -BeExactly $script:Id1 -Because 'the recorded id is kept as it was'
    }

    It 'leaves the ref and the context unchanged when the same proof is set again' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1
        $null = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' }
        $before = ConvertTo-Json -InputObject $script:Ctx.Restore -Depth 10 -Compress
        $null = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' }
        (ConvertTo-Json -InputObject $script:Ctx.Restore -Depth 10 -Compress) | Should -BeExactly $before
    }

    It 'raises RestoreCleanupRefNotFound and creates no ref for a ref that was never recorded' {
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreCleanupRefNotFound'
        $thrown.Exception.GetType().Name | Should -BeExactly 'RestoreCleanupRefNotFound'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'raises RestoreCleanupRefNotFound for a ref that was recorded under another kind' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'storage-account' -ResourceId $script:Id1
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreCleanupRefNotFound'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        $script:Ctx.Restore.CleanupRefs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty
    }

    It 'refuses the kind <Kind> at the parameter, so a call can never differ from a recorded kind in letter case' -ForEach @(
        @{ Kind = 'Scope-Set' }
        @{ Kind = 'SCOPE-SET' }
    ) {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind $Kind -ResourceId $script:Id1 -Proof @{ jobId = 'j' } }
        $thrown.FullyQualifiedErrorId | Should -Match '^ParameterArgumentValidationError'
        $script:Ctx.Restore.CleanupRefs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty
    }

    It 'matches the kind ordinally, so a recorded ref whose kind is <Recorded> is another kind than scope-set and is not found' -ForEach @(
        @{ Recorded = 'Scope-Set' }
        @{ Recorded = 'SCOPE-SET' }
    ) {
        $script:Ctx.Restore.CleanupRefs = @([pscustomobject]@{ kind = $Recorded; resourceId = $script:Id1; createdByRunId = $script:Run })
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreCleanupRefNotFound'
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        $script:Ctx.Restore.CleanupRefs[0].kind | Should -BeExactly $Recorded
        $script:Ctx.Restore.CleanupRefs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty
    }

    It 'does not find a ref whose <Member> is a list that holds the right text, and sets no proof on it' -ForEach @(
        @{ Member = 'kind' }
        @{ Member = 'resourceId' }
    ) {
        $ref = [pscustomobject]@{ kind = 'scope-set'; resourceId = $script:Id1; createdByRunId = $script:Run }
        $ref.$Member = @($ref.$Member)
        $script:Ctx.Restore.CleanupRefs = @($ref)
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreCleanupRefNotFound'
        $script:Ctx.Restore.CleanupRefs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty
    }

    It 'sets the proof on the ref of exactly that kind, although a ref of the same id and another letter case comes first' {
        $script:Ctx.Restore.CleanupRefs = @(
            [pscustomobject]@{ kind = 'Scope-Set'; resourceId = $script:Id1; createdByRunId = $script:Run }
            [pscustomobject]@{ kind = 'scope-set'; resourceId = $script:Id1; createdByRunId = $script:Run }
        )
        $ref = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' }
        $ref.kind | Should -BeExactly 'scope-set'
        $ref.jobId | Should -BeExactly 'j'
        $script:Ctx.Restore.CleanupRefs[0].PSObject.Properties['jobId'] | Should -BeNullOrEmpty -Because 'the ref of the other letter case is another kind'
        $script:Ctx.Restore.CleanupRefs[1].jobId | Should -BeExactly 'j'
    }

    It 'refuses <Name> with an ArgumentException that names the context and the run id, and sets no proof' -ForEach $script:NoRunIdCases {
        $recorded = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1
        if ($Drop) { $script:Ctx.PSObject.Properties.Remove('RunId') } else { $script:Ctx.RunId = $RunId }
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' } }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception | Should -BeOfType ([System.ArgumentException])
        $thrown.Exception.ParamName | Should -BeExactly 'Context'
        $thrown.Exception.Message | Should -Match 'RunId'
        $recorded.PSObject.Properties['jobId'] | Should -BeNullOrEmpty
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
    }

    It 'matches the kind ordinally: <Name>' -ForEach @(
        @{ Name = 'a zero-width space in the id'; Id = ("/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.RecoveryServices/vaults/vault1" + [string][char]0x200B) }
        @{ Name = 'a soft hyphen in the id'; Id = ("/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.RecoveryServices/vaults/va" + [string][char]0x00AD + "ult1") }
    ) {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $Id -Proof @{ jobId = 'j' } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreCleanupRefNotFound'
    }

    It 'refuses the proof <Name> and leaves the ref and the context unchanged' -ForEach $script:ProofRefusedCases {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ requestedAt = '2026-10-22T08:00:00Z' }
        $before = ConvertTo-Json -InputObject $script:Ctx.Restore -Depth 10 -Compress
        $thrown = Get-ThrownError { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof $Proof }
        $thrown | Should -Not -BeNullOrEmpty
        (ConvertTo-Json -InputObject $script:Ctx.Restore -Depth 10 -Compress) | Should -BeExactly $before
    }

    It 'produces a result that validates against the restore-provider result schema' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ requestedAt = '2026-10-22T08:00:00Z' }
        $ref = Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j-1' }
        Test-AgainstSchema -Value (New-C203 -Override @{ cleanupRefs = @($ref) }) -Schema $script:C203Schema | Should -BeTrue
    }

    It 'calls no Azure: neither function reaches the stand-in az that throws' {
        $null = Add-RestoreCleanupRef -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1
        { Set-RestoreCleanupProof -Context $script:Ctx -Kind 'scope-set' -ResourceId $script:Id1 -Proof @{ jobId = 'j' } } | Should -Not -Throw
    }
}

Describe 'Invoke-RestoreProvider' {

    BeforeEach {
        Set-CleanupDouble
        $script:Root = New-ProviderRoot
        $script:Ctx = New-TestContext -Manifest (New-Manifest -RestoreOptions @{ timeoutMinutes = 45 })
        $script:Id1 = "/subscriptions/$($script:Sub)/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/st1"
        $script:Plan = [pscustomobject]@{ chosen = 'prov'; chosenKind = 'native'; skipped = @([pscustomobject]@{ id = 'other'; reason = 'lower-precedence' }); warnings = @() }
        $okBody = @'
$Context.Spy.Add($(if ($Preflight) { 'preflight' } else { 'main' }))
if ($Preflight) { return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) } }
$Context.Spy.Add('options=' + $(if ($Options.ContainsKey('timeoutMinutes')) { $Options['timeoutMinutes'] } else { 'none' }))
return $Context.Result
'@
        Write-ProviderScript -Root $script:Root -Id 'prov' -Body $okBody
        $script:Ctx.Result = [pscustomobject](New-C203 -Override @{ provider = [pscustomobject]@{ id = 'prov'; version = '1.0.0'; kind = 'native' } })
    }

    It 'runs the pre-flight first and then the provider once, and hands the options of spec.restore to it' {
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        (@($script:Ctx.Spy) -join ',') | Should -BeExactly 'preflight,main,options=45'
        $result.provider.id | Should -BeExactly 'prov'
    }

    It 'preserves an explicit caller safety marker for both the provider pre-flight and body' {
        $body = @'
$mode = if ($null -eq $Context.PSObject.Properties['PreflightMode']) { '' } else { [string]$Context.PreflightMode }
$Context.Spy.Add($(if ($Preflight) { 'preflight:' + $mode } else { 'main:' + $mode }))
if ($Preflight) { return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) } }
return $Context.Result
'@
        Write-ProviderScript -Root $script:Root -Id 'prov' -Body $body
        Add-Member -InputObject $script:Ctx -NotePropertyName 'PreflightMode' -NotePropertyValue 'plan' -Force
        $null = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        (@($script:Ctx.Spy) -join ',') | Should -BeExactly 'preflight:plan,main:plan'
        $script:Ctx.PreflightMode | Should -BeExactly 'plan'
    }

    It 'adds the resolution of the plan to the result and the result still validates' {
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        $result.resolution.chosen | Should -BeExactly 'prov'
        @($result.resolution.skipped).Count | Should -Be 1
        $result.resolution.skipped[0].id | Should -BeExactly 'other'
        $result.resolution.skipped[0].reason | Should -BeExactly 'lower-precedence'
        Test-AgainstSchema -Value $result -Schema $script:C203Schema | Should -BeTrue
    }

    It 'never calls the cleanup executor for a call that completed' {
        $null = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        @(Get-CleanupSpy).Count | Should -Be 0
    }

    It 'never invokes a second provider' {
        Write-ProviderScript -Root $script:Root -Id 'other' -Body '$Context.Spy.Add("OTHER-RAN"); return $Context.Result'
        $null = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        @($script:Ctx.Spy) | Should -Not -Contain 'OTHER-RAN'
    }

    It 'lets the provider script record a ref with a proof and add a proof to it (a script that this module runs sees the functions of this module, and none of its variables)' {
        $recording = @'
if ($Preflight) { return [pscustomobject]@{ checks = @() } }
$null = Add-RestoreCleanupRef -Context $Context -Kind 'scope-set' -ResourceId $Context.Spy[0] -Proof @{ requestedAt = '2026-10-22T08:00:00Z' }
$null = Set-RestoreCleanupProof -Context $Context -Kind 'scope-set' -ResourceId $Context.Spy[0] -Proof @{ jobId = 'j-7' }
return $Context.Result
'@
        Write-ProviderScript -Root $script:Root -Id 'prov' -Body $recording
        $script:Ctx.Spy.Add($script:Id1)
        $null = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        $script:Ctx.Restore.CleanupRefs[0].kind | Should -BeExactly 'scope-set'
        $script:Ctx.Restore.CleanupRefs[0].requestedAt | Should -BeExactly '2026-10-22T08:00:00Z'
        $script:Ctx.Restore.CleanupRefs[0].jobId | Should -BeExactly 'j-7'
    }

    It 'calls Assert-NotSourceCellRg before it looks at any provider: <Name>' -ForEach @(
        @{ Name = 'the same group'; Twin = 'rg-source-cell' }
        @{ Name = 'the same group in capitals'; Twin = 'RG-SOURCE-CELL' }
        @{ Name = 'the same group with a trailing space'; Twin = 'rg-source-cell ' }
    ) {
        $context = New-TestContext -TwinRg $Twin
        $context.Result = $script:Ctx.Result
        $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $context -ProviderRoot $script:Root }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -Match 'SAFETY GUARD'
        @($context.Spy).Count | Should -Be 0
    }

    It 'refuses a <Member> that is <Name>: an ArgumentException that names the member and not its value, before the source-group guard, and nothing runs' -ForEach $script:GroupNotTextCases {
        $context = New-TestContext
        $context.Result = $script:Ctx.Result
        if ($Absent) { $context.PSObject.Properties.Remove($Member) }
        else { $context.$Member = $Value }
        $thrown = Get-ThrownError { $null = Invoke-RestoreProvider -Plan $script:Plan -Context $context -ProviderRoot $script:Root }
        $thrown | Should -Not -BeNullOrEmpty -Because 'a group that is not text is refused'
        $thrown.Exception.GetType().Name | Should -BeExactly 'ArgumentException' -Because 'the refusal is the typed ArgumentException of the group, and not the SAFETY GUARD that a cast would let the guard raise'
        $thrown.Exception.ParamName | Should -BeExactly 'Context'
        $thrown.Exception.Message | Should -Match ('\b' + $Member + '\b')
        $thrown.Exception.Message | Should -Not -Match ('\b' + $OtherMember + '\b') -Because 'the message names the member that is wrong and no other'
        if ($null -ne $Canary) { $thrown.Exception.Message | Should -Not -Match ([regex]::Escape($Canary)) -Because 'the message never repeats the value' }
        @($context.Spy).Count | Should -Be 0 -Because 'no provider script runs, the pre-flight included'
        @(Get-CleanupSpy).Count | Should -Be 0 -Because 'no cleanup runs'
    }

    It 'still gives a group that is text to the source-group guard, which decides: <Name>' -ForEach @(
        @{ Name = 'the same group in the twin member and the source member'; Twin = 'rg-same'; Source = 'rg-same'; Refused = $true }
        @{ Name = 'a source group with a trailing space'; Twin = 'rg-twin'; Source = 'rg-twin '; Refused = $true }
        @{ Name = 'two other groups'; Twin = 'rg-twin'; Source = 'rg-source-cell'; Refused = $false }
        @{ Name = 'a group name with a space inside it'; Twin = 'rg twin'; Source = 'rg-source-cell'; Refused = $false }
    ) {
        $context = New-TestContext -TwinRg $Twin -SourceCellRg $Source
        $context.Result = $script:Ctx.Result
        $thrown = Get-ThrownError { $null = Invoke-RestoreProvider -Plan $script:Plan -Context $context -ProviderRoot $script:Root }
        if ($Refused) {
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception.Message | Should -Match 'SAFETY GUARD'
            @($context.Spy).Count | Should -Be 0
        }
        else {
            $thrown | Should -BeNullOrEmpty
            (@($context.Spy) -join ',') | Should -BeExactly 'preflight,main,options=none'
        }
    }

    It 'returns a result with empty refs and no timings when the pre-flight is unavailable, and never runs the provider' {
        $unavailable = @'
$Context.Spy.Add($(if ($Preflight) { 'preflight' } else { 'MAIN-RAN' }))
if ($Preflight) { return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'no virtual network in the twin group' }, [pscustomobject]@{ id = 'quota'; state = 'pass'; reason = $null }) } }
return $Context.Result
'@
        Write-ProviderScript -Root $script:Root -Id 'prov' -Body $unavailable
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        (@($script:Ctx.Spy) -join ',') | Should -BeExactly 'preflight'
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        $result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($member in @('requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')) { $result.$member | Should -BeNullOrEmpty -Because $member }
        @($result.preflight.checks).Count | Should -Be 2
        $result.preflight.checks[0].state | Should -BeExactly 'unavailable'
        $result.provider.id | Should -BeExactly 'prov'
        $result.provider.kind | Should -BeExactly 'native'
        $result.resolution.chosen | Should -BeExactly 'prov'
        Test-AgainstSchema -Value $result -Schema $script:C203Schema | Should -BeTrue
        @(Get-CleanupSpy).Count | Should -Be 0
    }

    It 'treats a pre-flight that throws as unavailable(check-error) and creates nothing' {
        Write-ProviderScript -Root $script:Root -Id 'prov' -Body 'if ($Preflight) { throw "the check blew up" } ; $Context.Spy.Add("MAIN-RAN"); return $Context.Result'
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        @($script:Ctx.Spy) | Should -Not -Contain 'MAIN-RAN'
        $result.preflight.checks[0].state | Should -BeExactly 'unavailable'
        $result.preflight.checks[0].reason | Should -BeExactly 'check-error'
        Test-AgainstSchema -Value $result -Schema $script:C203Schema | Should -BeTrue
    }

    It 'treats a pre-flight that returns no checks as unavailable(check-error)' {
        Write-ProviderScript -Root $script:Root -Id 'prov' -Body 'if ($Preflight) { return $null } ; $Context.Spy.Add("MAIN-RAN"); return $Context.Result'
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
        @($script:Ctx.Spy) | Should -Not -Contain 'MAIN-RAN'
        $result.preflight.checks[0].reason | Should -BeExactly 'check-error'
    }

    Context 'a pre-flight whose answer is not one object that holds well-formed checks' {

        BeforeAll {
            # The pre-flight answers whatever -Answer is (an array item by item, as a script that writes several objects does) and the main run
            # only records that it ran. The answer travels on the context, so that a number or a null reaches the module as it is.
            function Invoke-WithPreflightAnswer {
                param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Answer)
                Add-Member -InputObject $script:Ctx -NotePropertyName 'Answer' -NotePropertyValue $Answer -Force
                $body = @'
$Context.Spy.Add($(if ($Preflight) { 'preflight' } else { 'MAIN-RAN' }))
if ($Preflight) { return $Context.Answer }
return $Context.Result
'@
                Write-ProviderScript -Root $script:Root -Id 'prov' -Body $body
                Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
            }

            function Assert-RefusedAsCheckError {
                param([Parameter(Mandatory)][pscustomobject]$Result)
                (@($script:Ctx.Spy) -join ',') | Should -BeExactly 'preflight' -Because 'the provider is never run after a pre-flight that gave no usable answer'
                @($Result.preflight.checks).Count | Should -Be 1
                $Result.preflight.checks[0].state | Should -BeExactly 'unavailable'
                $Result.preflight.checks[0].reason | Should -BeExactly 'check-error'
                Test-AgainstSchema -Value $Result -Schema $script:C203Schema | Should -BeTrue
            }
        }

        It 'lets the provider run after one object with one well-formed check (the control of the cases below)' {
            $answer = [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) }
            $result = Invoke-WithPreflightAnswer -Answer $answer
            (@($script:Ctx.Spy) -join ',') | Should -BeExactly 'preflight,MAIN-RAN'
            $result.provider.id | Should -BeExactly 'prov'
        }

        It 'answers unavailable(check-error) for a pre-flight that gives <Name>, and never runs the provider' -ForEach $script:NotOneObjectAnswerCases {
            Assert-RefusedAsCheckError -Result (Invoke-WithPreflightAnswer -Answer $Answer)
        }

        # The invoker catches whatever the conversion throws, so only the conversion itself shows that an answer with no member is refused and not tripped over.
        It 'refuses one object that has no member at all without throwing: the conversion answers null' {
            $converted = & (Get-Module RestoreProvider) { ConvertTo-RestorePreflightCheck -Answer @([pscustomobject]@{}) }
            $converted | Should -BeNullOrEmpty
        }

        It 'answers unavailable(check-error) for a check that has <Name>, and never runs the provider' -ForEach $script:CheckStateRefusedCases {
            $answer = [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = $State; reason = $null }) }
            Assert-RefusedAsCheckError -Result (Invoke-WithPreflightAnswer -Answer $answer)
        }

        It 'answers unavailable(check-error) for a check that has <Name>, and never runs the provider' -ForEach $script:CheckIdRefusedCases {
            $answer = [pscustomobject]@{ checks = @([pscustomobject]@{ id = $Id; state = 'pass'; reason = $null }) }
            Assert-RefusedAsCheckError -Result (Invoke-WithPreflightAnswer -Answer $answer)
        }

        It 'keeps the reason of an unavailable check only when it is text: <Name> gives the reason <Expected>' -ForEach $script:CheckReasonCases {
            $answer = [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = $Reason }) }
            $result = Invoke-WithPreflightAnswer -Answer $answer
            (@($script:Ctx.Spy) -join ',') | Should -BeExactly 'preflight' -Because 'an unavailable check stops the call'
            @($result.preflight.checks).Count | Should -Be 1
            $result.preflight.checks[0].state | Should -BeExactly 'unavailable'
            $result.preflight.checks[0].reason | Should -BeExactly $Expected
            Test-AgainstSchema -Value $result -Schema $script:C203Schema | Should -BeTrue
        }
    }

    Context 'a provider failure' {

        BeforeEach {
            $failBody = @'
if ($Preflight) { return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) } }
$null = Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId ($Context.Spy[0])
$null = Add-RestoreCleanupRef -Context $Context -Kind 'private-endpoint' -ResourceId ($Context.Spy[0] + '/pe') -Proof @{ jobId = 'j-9' }
throw 'the creation call failed with Authorization: Bearer SECRETVALUE and key=SECRETVALUE'
'@
            Write-ProviderScript -Root $script:Root -Id 'prov' -Body $failBody
            $script:Ctx.Spy.Add($script:Id1)
        }

        It 'calls the executor once for the refs recorded so far and raises the typed RestoreProviderError' {
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $thrown.Exception.GetType().Name | Should -BeExactly 'RestoreProviderError'
            $calls = @(Get-CleanupSpy)
            $calls.Count | Should -Be 1
            (@($calls[0].Refs | ForEach-Object { $_.kind }) -join ',') | Should -BeExactly 'storage-account,private-endpoint'
            [object]::ReferenceEquals($calls[0].Context, $script:Ctx) | Should -BeTrue
        }

        It 'passes -Confirm:$false to the executor, as every other caller of it does: a handler whose wrapper asks a question at ConfirmImpact High would otherwise ask it of a run that nobody can answer, and every ref would stay' {
            $null = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $calls = @(Get-CleanupSpy)
            $calls.Count | Should -Be 1
            $calls[0].Confirm | Should -BeOfType ([bool]) -Because 'the call did not say -Confirm at all'
            $calls[0].Confirm | Should -BeFalse
        }

        It 'carries the partial restore-provider-result result with failure{reason, detail} and a redacted detail' {
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $result = $thrown.Exception.Result
            $result.failure.reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$'
            $result.failure.reason | Should -BeExactly 'provider-error'
            $thrown.Exception.Reason | Should -BeExactly 'provider-error'
            $result.failure.detail | Should -Not -Match 'SECRETVALUE'
            $result.failure.detail.Length | Should -BeLessOrEqual 303
            $result.provider.id | Should -BeExactly 'prov'
            $result.provider.kind | Should -BeExactly 'native'
            $result.resolution.chosen | Should -BeExactly 'prov'
            $result.recoveryPoint | Should -BeNullOrEmpty
            Test-AgainstSchema -Value $result -Schema $script:C203Schema | Should -BeTrue
            $thrown.Exception.Message | Should -Not -Match 'SECRETVALUE'
        }

        It 'puts into cleanupRefs only the refs that the executor could not remove, with their proofs' {
            $answer = [pscustomobject]@{
                removed     = @([pscustomobject]@{ kind = 'storage-account'; resourceId = $script:Id1; reason = $null })
                failed      = @([pscustomobject]@{ kind = 'private-endpoint'; resourceId = ($script:Id1 + '/PE'); reason = 'conflict' })
                skipped     = @()
                wouldRemove = @()
            }
            Set-CleanupDouble -Answer $answer
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $left = @($thrown.Exception.Result.cleanupRefs)
            $left.Count | Should -Be 1
            $left[0].kind | Should -BeExactly 'private-endpoint'
            $left[0].jobId | Should -BeExactly 'j-9'
            $left[0].createdByRunId | Should -BeExactly $script:Run
        }

        It 'leaves cleanupRefs empty when the executor removed or skipped every ref' {
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            @($thrown.Exception.Result.cleanupRefs).Count | Should -Be 0
        }

        It 'does the second cleanup for a provider that returns a result with failure set, and raises too' {
            $returns = @'
if ($Preflight) { return [pscustomobject]@{ checks = @([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null }) } }
$null = Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $Context.Spy[0]
$Context.Result.failure = [pscustomobject]@{ reason = 'vault-identity'; detail = 'the vault has no identity' }
return $Context.Result
'@
            Write-ProviderScript -Root $script:Root -Id 'prov' -Body $returns
            $script:Ctx.Result = [pscustomobject](New-C203 -Override @{ failure = $null; provider = [pscustomobject]@{ id = 'prov'; version = '1.0.0'; kind = 'native' } })
            $script:Ctx.Result.PSObject.Properties.Remove('failure')
            Add-Member -InputObject $script:Ctx.Result -NotePropertyName failure -NotePropertyValue $null
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $thrown.Exception.Result.failure.reason | Should -BeExactly 'vault-identity'
            Test-AgainstSchema -Value $thrown.Exception.Result -Schema $script:C203Schema | Should -BeTrue -Because 'the result that is raised for a failure that the provider returned is a valid restore-provider-result result, with its empty lists still lists'
            @(Get-CleanupSpy).Count | Should -Be 1
        }
    }

    Context 'the reason of a failure that the provider returns' {

        It 'is kept when it is <Name>' -ForEach $script:ReturnedReasonKeptCases {
            $script:Ctx.Result = [pscustomobject](New-C203 -Override @{ failure = [pscustomobject]@{ reason = $Reason; detail = 'the vault has no identity' } })
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $thrown.Exception.Reason | Should -BeExactly $Reason
            $thrown.Exception.Result.failure.reason | Should -BeExactly $Reason
        }

        It 'becomes provider-error when it is <Name>' -ForEach $script:ReturnedReasonReplacedCases {
            $script:Ctx.Result = [pscustomobject](New-C203 -Override @{ failure = [pscustomobject]@{ reason = $Reason; detail = 'the vault has no identity' } })
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $thrown.Exception.Reason | Should -BeExactly 'provider-error'
            $thrown.Exception.Result.failure.reason | Should -BeExactly 'provider-error'
            $thrown.Exception.Message | Should -Match 'did not complete: provider-error\.'
        }
    }

    Context 'the list members of a restore-provider-result result, empty or holding one item' {

        It 'keeps <Member> a list when it is <Shape> (<Path>): the result is valid against the schema of the restore-provider-result contract and converts to a valid stage result' -ForEach $script:ListPathCases {
            $failing = $Path.StartsWith('failure-', [System.StringComparison]::Ordinal)
            $override = @{}
            $plan = $script:Plan
            # checks is the list of the pre-flight that the result carries, and skipped the list of the resolution that the plan hands over.
            switch ($Member) {
                'checks' { $override['preflight'] = [ordered]@{ checks = (New-ListMember -Member $Member -Shape $Shape) } }
                'skipped' { $plan = [pscustomobject]@{ chosen = 'prov'; chosenKind = 'native'; skipped = (New-ListMember -Member $Member -Shape $Shape); warnings = @() } }
                default { $override[$Member] = New-ListMember -Member $Member -Shape $Shape }
            }
            if ($failing) { $override['failure'] = [pscustomobject]@{ reason = 'vault-identity'; detail = 'the vault has no identity' } }
            $result = New-C203 -Override $override
            $script:Ctx.Result = $(if ($Path.EndsWith('-object', [System.StringComparison]::Ordinal)) { [pscustomobject]$result } else { $result })
            if ($failing) {
                $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:Root }
                $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
                $given = $thrown.Exception.Result
            }
            else { $given = Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:Root }
            # A failed call hands its refs to the cleanup executor (the second line of defence), which removes them, so none is left to report.
            $expected = $(if ($Shape -ceq 'one' -and -not ($failing -and $Member -ceq 'cleanupRefs')) { 1 } else { 0 })
            $list = $(if ($Member -ceq 'checks') { , $given.preflight.checks } elseif ($Member -ceq 'skipped') { , $given.resolution.skipped } else { , $given.$Member })
            (ConvertTo-Json -InputObject $list -Depth 10 -Compress) | Should -Match '^\[' -Because "$Member is a list, whatever it holds"
            @($list).Count | Should -Be $expected
            Test-AgainstSchema -Value $given -Schema $script:C203Schema | Should -BeTrue
            Test-AgainstSchema -Value (ConvertTo-RestoreModuleResult -Result $given) -Schema $script:C201Schema | Should -BeTrue
        }

        It 'keeps cleanupRefs a list when the provider throws and the executor leaves <Remaining> ref(s): the raised result is valid against the schema of the restore-provider-result contract' -ForEach @(
            @{ Remaining = 0 }
            @{ Remaining = 1 }
        ) {
            Write-ProviderScript -Root $script:Root -Id 'prov' -Body @'
if ($Preflight) { return [pscustomobject]@{ checks = @() } }
$null = Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $Context.Spy[0]
throw 'the creation call failed'
'@
            $script:Ctx.Spy.Add($script:Id1)
            if ($Remaining -gt 0) {
                Set-CleanupDouble -Answer ([pscustomobject]@{ removed = @(); failed = @([pscustomobject]@{ kind = 'storage-account'; resourceId = $script:Id1; reason = 'conflict' }); skipped = @(); wouldRemove = @() })
            }
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $leftOver = $thrown.Exception.Result.cleanupRefs
            (ConvertTo-Json -InputObject $leftOver -Depth 10 -Compress) | Should -Match '^\['
            @($leftOver).Count | Should -Be $Remaining
            Test-AgainstSchema -Value $thrown.Exception.Result -Schema $script:C203Schema | Should -BeTrue
        }

        It 'hands the options of spec.restore to the provider as they are: a list stays a list, an empty list stays an empty list, a one-item list stays a list' {
            $script:Ctx = New-TestContext -Manifest (New-Manifest -RestoreOptions @{ include = @('a'); none = @(); pair = @('a', 'b'); text = 'x'; count = 3 })
            $script:Ctx.Result = [pscustomobject](New-C203)
            Write-ProviderScript -Root $script:Root -Id 'prov' -Body @'
if ($Preflight) { return [pscustomobject]@{ checks = @() } }
foreach ($key in @($Options.Keys | Sort-Object)) { $Context.Spy.Add('option:' + $key + '=' + (ConvertTo-Json -InputObject $Options[$key] -Compress)) }
return $Context.Result
'@
            $null = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
            (@($script:Ctx.Spy) -join '|') | Should -BeExactly 'option:count=3|option:include=["a"]|option:none=[]|option:pair=["a","b"]|option:text="x"'
        }

        It 'hands the options of spec.restore to the provider as they are when they are <Holder>: <Name> stays as it is' -ForEach $script:DictionaryOptionCases {
            switch ($Holder) {
                'an ordered dictionary' { $options = [ordered]@{ include = $Value } }
                default { $options = @{ include = $Value } }
            }
            $manifest = New-Manifest -RestoreOptions @{ placeholder = 1 }
            $manifest.spec.restore.options = $options
            ($manifest.spec.restore.options -is [System.Collections.IDictionary]) | Should -BeTrue -Because 'the case has to put a dictionary where the options belong'
            (ConvertTo-Json -InputObject $manifest.spec.restore.options['include'] -Compress) | Should -BeExactly $Expected -Because 'the case has to put this list in the dictionary'
            $script:Ctx = New-TestContext -Manifest $manifest
            $script:Ctx.Result = [pscustomobject](New-C203)
            Write-ProviderScript -Root $script:Root -Id 'prov' -Body @'
if ($Preflight) { return [pscustomobject]@{ checks = @() } }
foreach ($key in @($Options.Keys | Sort-Object)) { $Context.Spy.Add('option:' + $key + '=' + (ConvertTo-Json -InputObject $Options[$key] -Compress)) }
return $Context.Result
'@
            $null = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
            (@($script:Ctx.Spy) -join '|') | Should -BeExactly ('option:include=' + $Expected)
        }

        It 'hands an empty set of options to the provider when spec.restore.options is <Name>, a list and not an object' -ForEach @(
            @{ Name = 'a list of two texts'; Options = @('a', 'b') }
            @{ Name = 'a list of one text'; Options = @('a') }
            @{ Name = 'a list of one object'; Options = @([pscustomobject]@{ include = 'x' }) }
            @{ Name = 'an empty list'; Options = @() }
        ) {
            $manifest = New-Manifest -RestoreOptions @{ placeholder = 1 }
            $manifest.spec.restore.options = $Options
            ($manifest.spec.restore.options -is [System.Array]) | Should -BeTrue -Because 'the case has to put a list where the options belong'
            $script:Ctx = New-TestContext -Manifest $manifest
            $script:Ctx.Result = [pscustomobject](New-C203)
            Write-ProviderScript -Root $script:Root -Id 'prov' -Body @'
if ($Preflight) { return [pscustomobject]@{ checks = @() } }
$Context.Spy.Add('options=' + @($Options.Keys).Count)
return $Context.Result
'@
            $null = Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root
            (@($script:Ctx.Spy) -join '|') | Should -BeExactly 'options=0'
        }

        It 'treats a failure that is <Name> as a failure and never as a success' -ForEach @(
            @{ Name = 'an empty list'; Failure = @() }
            @{ Name = 'a list that holds a failure'; Failure = @([pscustomobject]@{ reason = 'vault-identity'; detail = 'the vault has no identity' }) }
        ) {
            $override = @{}
            $override['failure'] = $Failure
            $script:Ctx.Result = [pscustomobject](New-C203 -Override $override)
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx -ProviderRoot $script:Root }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
            $thrown.Exception.Reason | Should -BeExactly 'provider-error' -Because 'a failure that is not an object has no reason to keep'
        }

        It 'refuses a plan whose chosenKind is <Name>, before it loads anything' -ForEach @(
            @{ Name = 'a list that holds native'; Kind = @('native') }
            @{ Name = 'an empty list'; Kind = @() }
            @{ Name = 'a text that is no kind'; Kind = 'sauce' }
        ) {
            $plan = [pscustomobject]@{ chosen = 'prov'; chosenKind = $Kind; skipped = @(); warnings = @() }
            $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:Root }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.Exception | Should -BeOfType ([System.ArgumentException])
            @($script:Ctx.Spy).Count | Should -Be 0
        }
    }

    It 'raises RestoreProviderError with the reason not-implemented when the provider script does not exist, and calls no executor' {
        $plan = [pscustomobject]@{ chosen = 'ghost'; chosenKind = 'oss'; skipped = @(); warnings = @() }
        $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:Root }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderError'
        $thrown.Exception.Result.failure.reason | Should -BeExactly 'not-implemented'
        $thrown.Exception.Result.provider.kind | Should -BeExactly 'oss'
        Test-AgainstSchema -Value $thrown.Exception.Result -Schema $script:C203Schema | Should -BeTrue
        @(Get-CleanupSpy).Count | Should -Be 0
    }

    It 'refuses a plan with no chosen provider, and an id that could reach outside the provider root, before it loads anything' -ForEach $script:UnsafeChosenCases {
        $plan = [pscustomobject]@{ chosen = $Chosen; chosenKind = 'native'; skipped = @(); warnings = @() }
        $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $plan -Context $script:Ctx -ProviderRoot $script:Root }
        $thrown | Should -Not -BeNullOrEmpty
        @($script:Ctx.Spy).Count | Should -Be 0
    }

    It 'uses the default provider root of the module, not the working directory, when -ProviderRoot is not given' {
        Push-Location $script:Root
        try { $thrown = Get-ThrownError { Invoke-RestoreProvider -Plan $script:Plan -Context $script:Ctx } }
        finally { Pop-Location }
        $thrown | Should -Not -BeNullOrEmpty -Because 'the provider script exists only in the temporary folder, which is the working directory here'
        @($script:Ctx.Spy).Count | Should -Be 0
    }
}

Describe 'ConvertTo-RestoreModuleResult' {

    It 'turns a completed result into a native stage module result of the restore stage' {
        $stage = ConvertTo-RestoreModuleResult -Result (New-C203)
        $stage.schemaVersion | Should -BeExactly '2.0'
        $stage.stage | Should -BeExactly 'restore'
        $stage.module.id | Should -BeExactly 'azure-backup-vm'
        $stage.module.version | Should -BeExactly '1.0.0'
        $stage.module.class | Should -BeExactly 'restore-provider'
        $stage.mode | Should -BeExactly 'gate'
        $stage.required | Should -BeFalse
        $stage.coverage.state | Should -BeExactly 'complete'
        $stage.coverage.fraction | Should -Be 1
        $stage.coverage.scope.unit | Should -BeExactly 'restore'
        $stage.coverage.scope.total | Should -Be 1
        $stage.coverage.scope.inspected | Should -Be 1
        @($stage.findings).Count | Should -Be 0
        $stage.startedAt | Should -BeExactly '2026-10-22T08:00:00Z'
        $stage.completedAt | Should -BeExactly '2026-10-22T08:11:00Z'
        $stage.durationMs | Should -Be 660000
        @($stage.PSObject.Properties.Name) | Should -Not -Contain 'scores'
        @($stage.PSObject.Properties.Name) | Should -Not -Contain 'score'
    }

    It 'passes -Mode and -Required through and refuses a mode that is neither gate nor advisory' {
        $stage = ConvertTo-RestoreModuleResult -Result (New-C203) -Mode advisory -Required $true
        $stage.mode | Should -BeExactly 'advisory'
        $stage.required | Should -BeTrue
        (Get-ThrownError { ConvertTo-RestoreModuleResult -Result (New-C203) -Mode 'enforce' }) | Should -Not -BeNullOrEmpty
    }

    Context 'the canonical measurements' {

        BeforeAll {
            $script:Stage = ConvertTo-RestoreModuleResult -Result (New-C203)
            $script:ByName = @{}
            foreach ($measurement in @($script:Stage.measurements)) { $script:ByName[$measurement.name] = $measurement }
        }

        It 'emits the seven canonical names in the documented order' {
            (@($script:Stage.measurements | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'restore.requested,restore.job.started,restore.job.completed,restore.data.ready,restore.job.duration,restore.recoverypoint.created,restore.recoverypoint.age'
        }

        It 'gives each timestamp as ISO 8601 UTC text with the unit utc, and each span as a number of seconds' {
            $script:ByName['restore.requested'].value | Should -BeExactly '2026-10-22T08:00:00Z'
            $script:ByName['restore.requested'].unit | Should -BeExactly 'utc'
            $script:ByName['restore.job.started'].value | Should -BeExactly '2026-10-22T08:00:05Z'
            $script:ByName['restore.job.completed'].value | Should -BeExactly '2026-10-22T08:10:17Z'
            $script:ByName['restore.data.ready'].value | Should -BeExactly '2026-10-22T08:11:00Z'
            $script:ByName['restore.recoverypoint.created'].value | Should -BeExactly '2026-10-22T07:30:00Z'
            $script:ByName['restore.job.duration'].value | Should -Be 612
            $script:ByName['restore.job.duration'].unit | Should -BeExactly 's'
            $script:ByName['restore.recoverypoint.age'].value | Should -Be 1800
            $script:ByName['restore.recoverypoint.age'].unit | Should -BeExactly 's'
        }

        It 'names the source of each: platform for the job and the recovery point, forge-timer for the request and the data-ready time' {
            foreach ($name in @('restore.job.started', 'restore.job.completed', 'restore.job.duration', 'restore.recoverypoint.created', 'restore.recoverypoint.age')) {
                $script:ByName[$name].source | Should -BeExactly 'platform' -Because $name
            }
            foreach ($name in @('restore.requested', 'restore.data.ready')) { $script:ByName[$name].source | Should -BeExactly 'forge-timer' -Because $name }
        }

        It 'observes a forge-timer value at its own instant and a platform value when the stage completed' {
            $script:ByName['restore.requested'].observedAt | Should -BeExactly '2026-10-22T08:00:00Z'
            $script:ByName['restore.data.ready'].observedAt | Should -BeExactly '2026-10-22T08:11:00Z'
            $script:ByName['restore.job.duration'].observedAt | Should -BeExactly '2026-10-22T08:11:00Z'
        }

        It 'omits a time that is unknown and never guesses one' -ForEach @(
            @{ Name = 'jobStartedAt'; Gone = @('restore.job.started', 'restore.job.duration') }
            @{ Name = 'jobCompletedAt'; Gone = @('restore.job.completed', 'restore.job.duration') }
            @{ Name = 'dataReadyAt'; Gone = @('restore.data.ready') }
            @{ Name = 'requestedAt'; Gone = @('restore.requested', 'restore.recoverypoint.age') }
        ) {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ $Name = $null })
            $names = @($stage.measurements | ForEach-Object { $_.name })
            foreach ($gone in $Gone) { $names | Should -Not -Contain $gone }
            foreach ($kept in @('restore.recoverypoint.created')) { $names | Should -Contain $kept }
        }

        It 'omits the age when the recovery point is newer than the request (a clock that disagrees is no RPO)' {
            $point = (New-C203).recoveryPoint
            $point['createdAt'] = '2026-10-22T09:00:00Z'
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ recoveryPoint = $point })
            @($stage.measurements | ForEach-Object { $_.name }) | Should -Not -Contain 'restore.recoverypoint.age'
        }

        It 'reads an offset or a fractional second and writes UTC' {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ requestedAt = '2026-10-22T01:00:00-07:00'; jobStartedAt = '2026-10-22T08:00:05.5Z' })
            $by = @{}
            foreach ($measurement in @($stage.measurements)) { $by[$measurement.name] = $measurement }
            $by['restore.requested'].value | Should -BeExactly '2026-10-22T08:00:00Z'
            $by['restore.job.started'].value | Should -BeExactly '2026-10-22T08:00:05.5Z'
        }

        It 'reads a result that came from ConvertFrom-Json, where the timestamps are dates' {
            $json = ConvertTo-Json -InputObject (New-C203) -Depth 20 -Compress
            $parsed = ConvertFrom-Json -InputObject $json
            $parsed.requestedAt | Should -BeOfType [datetime] -Because 'this is the very case the pitfall describes'
            $stage = ConvertTo-RestoreModuleResult -Result $parsed
            $by = @{}
            foreach ($measurement in @($stage.measurements)) { $by[$measurement.name] = $measurement }
            $by['restore.requested'].value | Should -BeExactly '2026-10-22T08:00:00Z'
            $by['restore.job.duration'].value | Should -Be 612
        }
    }

    Context 'the durations and the times of the stage result' {

        BeforeAll {
            function Get-MeasurementTable {
                param([Parameter(Mandatory)][pscustomobject]$Stage)
                $table = @{}
                foreach ($measurement in @($Stage.measurements)) { $table[$measurement.name] = $measurement }
                $table
            }
        }

        It 'gives a job that completed in the very instant that it started a duration of 0 seconds' {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ jobStartedAt = '2026-10-22T08:00:05Z'; jobCompletedAt = '2026-10-22T08:00:05Z' })
            $by = Get-MeasurementTable -Stage $stage
            $by.ContainsKey('restore.job.duration') | Should -BeTrue
            $by['restore.job.duration'].value | Should -Be 0
            $by['restore.job.duration'].unit | Should -BeExactly 's'
        }

        It 'leaves the duration out when the job completed before it started (clocks that disagree), and still gives both of its times' {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ jobStartedAt = '2026-10-22T08:10:00Z'; jobCompletedAt = '2026-10-22T08:05:00Z' })
            $by = Get-MeasurementTable -Stage $stage
            $by.ContainsKey('restore.job.duration') | Should -BeFalse -Because 'a negative duration is no measurement, as a negative recovery point age is none'
            $by['restore.job.started'].value | Should -BeExactly '2026-10-22T08:10:00Z'
            $by['restore.job.completed'].value | Should -BeExactly '2026-10-22T08:05:00Z'
        }

        It 'keeps three decimals of the duration and of the age, and reads a time of seven fractional digits as it is' {
            $point = (New-C203).recoveryPoint
            $point['createdAt'] = '2026-10-22T07:30:00.1234567Z'
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ jobStartedAt = '2026-10-22T08:00:05.1234567Z'; jobCompletedAt = '2026-10-22T08:10:17.5801567Z'; recoveryPoint = $point })
            $by = Get-MeasurementTable -Stage $stage
            $by['restore.job.started'].value | Should -BeExactly '2026-10-22T08:00:05.1234567Z'
            $by['restore.job.completed'].value | Should -BeExactly '2026-10-22T08:10:17.5801567Z'
            $by['restore.recoverypoint.created'].value | Should -BeExactly '2026-10-22T07:30:00.1234567Z'
            $by['restore.job.duration'].value | Should -Be 612.457 -Because '612.4567 seconds, to three decimals'
            $by['restore.recoverypoint.age'].value | Should -Be 1799.877 -Because '1799.8765433 seconds, to three decimals'
        }

        It 'runs from the request, or else the earliest known time, to the latest known time, and never ends before it starts: <Name>' -ForEach $script:StageTimeCases {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override $Override)
            $stage.startedAt | Should -BeExactly $StartedAt
            $stage.completedAt | Should -BeExactly $CompletedAt
            $stage.durationMs | Should -Be $DurationMs
            $stage.durationMs | Should -BeGreaterOrEqual 0
        }
    }

    Context 'the cost of the provider result' {

        It 'is copied unchanged into the stage result, which still validates' {
            $cost = [ordered]@{ estimatedUsd = 12.5; meteredUnits = 3; unit = 'GB' }
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ cost = $cost })
            @($stage.PSObject.Properties.Name) | Should -Contain 'cost'
            (ConvertTo-Json -InputObject $stage.cost -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $cost -Compress)
            Test-AgainstSchema -Value $stage -Schema $script:C201Schema | Should -BeTrue
        }

        It 'leaves the stage result without a cost member when the cost of the provider result is empty: <Name>' -ForEach @(
            @{ Name = 'an empty dictionary'; Cost = ([ordered]@{}) }
            @{ Name = 'an empty object that was read back from JSON'; Cost = (ConvertFrom-Json -InputObject '{}') }
        ) {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ cost = $Cost })
            @($stage.PSObject.Properties.Name) | Should -Not -Contain 'cost'
        }
    }

    It 'copies the measurements of the result after the canonical ones, unchanged' {
        $own = [ordered]@{ name = 'restore.warmshell.swap'; value = 42; unit = 's'; source = 'forge-timer'; observedAt = '2026-10-22T08:10:30Z' }
        $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ measurements = @($own) })
        $last = @($stage.measurements)[-1]
        $last.name | Should -BeExactly 'restore.warmshell.swap'
        $last.value | Should -Be 42
        $last.unit | Should -BeExactly 's'
        $last.source | Should -BeExactly 'forge-timer'
        $last.observedAt | Should -BeExactly '2026-10-22T08:10:30Z'
        @($stage.measurements).Count | Should -Be 8
    }

    It 'rejects a result that has no member at all with RestoreProviderResultInvalid, naming the first member that the schema requires' {
        $thrown = Get-ThrownError { ConvertTo-RestoreModuleResult -Result ([pscustomobject]@{}) }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderResultInvalid'
        $thrown.Exception.GetType().Name | Should -BeExactly 'RestoreProviderResultInvalid'
        $thrown.Exception.Member | Should -BeExactly '/provider'
    }

    Context 'the findings of the provider' {

        It 'arrives unchanged, in order and with every member it had: <Severity>' -ForEach @(
            @{ Severity = 'info' }
            @{ Severity = 'low' }
            @{ Severity = 'medium' }
        ) {
            $finding = New-Finding -Id "f-$Severity" -Severity $Severity
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ findings = @($finding) })
            @($stage.findings).Count | Should -Be 1
            (ConvertTo-Json -InputObject $stage.findings[0] -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $finding -Compress)
        }

        It 'converts a result with two findings to exactly those two, in order' {
            $first = New-Finding -Id 'tagging-failed' -Severity 'low'
            $second = New-Finding -Id 'operator-managed-note' -Severity 'info'
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ findings = @($first, $second) })
            (@($stage.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'tagging-failed,operator-managed-note'
            @($stage.findings).Count | Should -Be 2
        }

        It 'adds no finding of its own: a result with no findings converts to none, whatever else it says: <Name>' -ForEach $script:NoOwnFindingCases {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override $Override)
            @($stage.findings).Count | Should -Be 0
        }

        It 'rejects a malformed finding with RestoreProviderResultInvalid, naming the member and never its content' -ForEach @(
            @{ Name = 'a missing title'; Finding = ([ordered]@{ id = 'CANARY-ID'; severity = 'low'; category = 'configuration' }) }
            @{ Name = 'an unknown severity'; Finding = ([ordered]@{ id = 'CANARY-ID'; severity = 'banana'; category = 'configuration'; title = 'CANARY-TITLE' }) }
            @{ Name = 'an extra member'; Finding = ([ordered]@{ id = 'CANARY-ID'; severity = 'low'; category = 'configuration'; title = 'CANARY-TITLE'; secret = 'CANARY-SECRET' }) }
            @{ Name = 'an advisory finding that is not info'; Finding = ([ordered]@{ id = 'CANARY-ID'; severity = 'high'; category = 'advisory'; title = 'CANARY-TITLE' }) }
        ) {
            $thrown = Get-ThrownError { ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ findings = @($Finding) }) }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderResultInvalid'
            $thrown.Exception.GetType().Name | Should -BeExactly 'RestoreProviderResultInvalid'
            $thrown.Exception.Message | Should -Match 'findings'
            $thrown.Exception.Message | Should -Not -Match 'CANARY'
            $thrown.Exception.Member | Should -Match '^/findings/0'
        }
    }

    Context 'coverage' {

        It 'turns a failure with a reason and a detail into unavailable coverage with that reason and keeps what is known' {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ failure = [ordered]@{ reason = 'vault-identity'; detail = 'The vault has no identity' }; jobCompletedAt = $null; dataReadyAt = $null })
            $stage.coverage.state | Should -BeExactly 'unavailable'
            $stage.coverage.reason | Should -BeExactly 'vault-identity'
            $stage.coverage.fraction | Should -Be 0
            $names = @($stage.measurements | ForEach-Object { $_.name })
            $names | Should -Contain 'restore.requested'
            $names | Should -Not -Contain 'restore.job.duration'
        }

        It 'turns an unavailable pre-flight into unavailable coverage with the id of the first unavailable check and emits no timing' {
            $preflight = [ordered]@{ checks = @([ordered]@{ id = 'quota'; state = 'pass'; reason = $null }, [ordered]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'no virtual network' }, [ordered]@{ id = 'role'; state = 'unavailable'; reason = 'no role' }) }
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ preflight = $preflight; recoveryPoint = $null; requestedAt = $null; jobStartedAt = $null; jobCompletedAt = $null; dataReadyAt = $null })
            $stage.coverage.state | Should -BeExactly 'unavailable'
            $stage.coverage.reason | Should -BeExactly 'target-vnet'
            @($stage.measurements).Count | Should -Be 0
            $stage.durationMs | Should -Be 0
            $stage.startedAt | Should -BeExactly $stage.completedAt
            ([datetime]::Parse($stage.startedAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)) | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(-2))
        }

        It 'lets the failure win when both a failure and an unavailable pre-flight are present' {
            $preflight = [ordered]@{ checks = @([ordered]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'none' }) }
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ preflight = $preflight; failure = [ordered]@{ reason = 'creation-failed'; detail = 'x' }; recoveryPoint = $null; requestedAt = $null; jobStartedAt = $null; jobCompletedAt = $null; dataReadyAt = $null })
            $stage.coverage.reason | Should -BeExactly 'creation-failed'
        }
    }

    Context 'validation' {

        It 'validates the converted result, with every utc value as the text that the converter wrote, against the stage module result schema' {
            $stage = ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ measurements = @([ordered]@{ name = 'restore.warmshell.swap'; value = 42; unit = 's'; source = 'forge-timer'; observedAt = '2026-10-22T08:10:30Z' }); findings = @((New-Finding)) })
            # The schema takes a string for the unit utc, and only one whose zone is Z (a number or an offset is refused), so the
            # result is judged exactly as the converter made it. A result with no timestamp would prove nothing about their text.
            @($stage.measurements | Where-Object { $_.unit -ceq 'utc' }).Count | Should -Be 5
            Test-AgainstSchema -Value $stage -Schema $script:C201Schema | Should -BeTrue
        }

        It 'writes every utc measurement as text that ends in Z and parses as an instant, from a result with an offset and a fraction of a second and from one that was read back from JSON' {
            $fromJson = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (New-C203) -Depth 20 -Compress)
            $results = @(
                (New-C203)
                (New-C203 -Override @{ requestedAt = '2026-10-22T01:00:00-07:00'; jobStartedAt = '2026-10-22T08:00:05.5Z' })
                $fromJson
            )
            $formats = [string[]]@('yyyy-MM-dd\THH:mm:ss\Z', 'yyyy-MM-dd\THH:mm:ss.FFFFFFF\Z')
            $checked = 0
            foreach ($result in $results) {
                foreach ($measurement in @((ConvertTo-RestoreModuleResult -Result $result).measurements | Where-Object { $_.unit -ceq 'utc' })) {
                    $measurement.value | Should -BeOfType [string] -Because $measurement.name
                    $measurement.value.EndsWith('Z', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $measurement.name
                    $instant = [datetimeoffset]::MinValue
                    [datetimeoffset]::TryParseExact($measurement.value, $formats, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$instant) | Should -BeTrue -Because $measurement.name
                    $instant.Offset | Should -Be ([timespan]::Zero) -Because $measurement.name
                    $checked++
                }
            }
            $checked | Should -Be 15 -Because 'each of the three results has five timestamps'
        }

        It 'validates its input against the restore-provider result schema first: <Name>' -ForEach @(
            @{ Name = 'a missing provider'; Drop = 'provider' }
            @{ Name = 'a missing cleanupRefs'; Drop = 'cleanupRefs' }
            @{ Name = 'a missing preflight'; Drop = 'preflight' }
            @{ Name = 'a missing cost'; Drop = 'cost' }
        ) {
            $result = New-C203
            $result.Remove($Drop)
            $thrown = Get-ThrownError { ConvertTo-RestoreModuleResult -Result $result }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderResultInvalid'
        }

        # The conversion casts the id and the version of the provider, the reason of a failure and the state, the id and the reason of a check to text. It can
        # do so safely only because the schema has refused a list in any of them first, and these rows keep it so.
        It 'refuses <Name> with RestoreProviderResultInvalid at <Member>, so that none of these members is ever cast to text while it is a list' -ForEach @(
            @{ Name = 'a provider id that is a list that holds a token'; Member = '/provider'; Override = @{ provider = [ordered]@{ id = @('azure-backup-vm'); version = '1.0.0'; kind = 'native' } } }
            @{ Name = 'a provider version that is a list that holds a text'; Member = '/provider'; Override = @{ provider = [ordered]@{ id = 'azure-backup-vm'; version = @('1.0.0'); kind = 'native' } } }
            @{ Name = 'a failure reason that is a list that holds a text'; Member = '/failure'; Override = @{ failure = [ordered]@{ reason = @('vault-identity'); detail = 'x' } } }
            @{ Name = 'a failure reason that is an empty list'; Member = '/failure'; Override = @{ failure = [ordered]@{ reason = @(); detail = 'x' } } }
            @{ Name = 'a check state that is a list that holds pass'; Member = '/preflight'; Override = @{ preflight = [ordered]@{ checks = @([ordered]@{ id = 'target-vnet'; state = @('pass'); reason = $script:Nothing }) } } }
            @{ Name = 'a check state that is a list that holds unavailable'; Member = '/preflight'; Override = @{ preflight = [ordered]@{ checks = @([ordered]@{ id = 'target-vnet'; state = @('unavailable'); reason = 'x' }) } } }
            @{ Name = 'a check id that is a list that holds a token'; Member = '/preflight'; Override = @{ preflight = [ordered]@{ checks = @([ordered]@{ id = @('target-vnet'); state = 'pass'; reason = $script:Nothing }) } } }
        ) {
            $thrown = Get-ThrownError { $null = ConvertTo-RestoreModuleResult -Result (New-C203 -Override $Override) }
            $thrown | Should -Not -BeNullOrEmpty
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderResultInvalid'
            $thrown.Exception.Member | Should -BeExactly $Member
        }

        It 'rejects an unavailable pre-flight that still claims a recovery point (the rule of the schema)' {
            $preflight = [ordered]@{ checks = @([ordered]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'none' }) }
            $thrown = Get-ThrownError { ConvertTo-RestoreModuleResult -Result (New-C203 -Override @{ preflight = $preflight }) }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreProviderResultInvalid'
        }

        It 'changes nothing it is given' {
            $result = New-C203 -Override @{ findings = @((New-Finding)) }
            $before = ConvertTo-Json -InputObject $result -Depth 20 -Compress
            $null = ConvertTo-RestoreModuleResult -Result $result
            (ConvertTo-Json -InputObject $result -Depth 20 -Compress) | Should -BeExactly $before
        }

        It 'accepts the result as a custom object as well as a dictionary' {
            $object = ConvertTo-Json -InputObject (New-C203) -Depth 20 | ConvertFrom-Json
            { ConvertTo-RestoreModuleResult -Result $object } | Should -Not -Throw
        }
    }
}
