#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/stage-modules/protect/asr-hybrid-prereqs.ps1, the read-only protect module that reports whether the hybrid sources of
# one Recovery Services vault are fit for a drill: the modernized replication appliance (VMware and physical), the Hyper-V and other recovery services providers, and the classic
# path (retired in March 2026, never covered), as one stage-module result. It installs, changes and registers nothing (installing is what Forge Connect does).
# What it guards: the coverage matrix (every source evaluated is complete; a classic item or configuration server is unavailable(classic-retired) when nothing else was
# evaluated and partial(classic-retired) when something was, and is never counted as covered; a vault with no hybrid source is not-applicable(no-hybrid-source) with no
# finding; a provider with no site type is partial(provider-type-unconfirmed); more sources than maxItems is partial(item-limit) with the count that was not evaluated in
# scope.skipped; a list that the deadline kept the module from reading is partial(timeout), one unreached source in the scope for each list; a 401 or 403 is
# unavailable(rbac)); the findings of an appliance (health other than Normal, no heartbeat within heartbeatStaleMinutes, health errors, a usage status other than Healthy:
# all medium) and of a provider (a connection status other than Connected is high, a stale heartbeat and health errors are medium, a version that expires within
# versionExpiryWarnDays is medium and an expired one is high); the words that read as healthy (documented only, unverified: Normal, Connected and Healthy are compared ordinally, the
# documented spelling only, so that a word that is not one of them, in another letter case, with a space or an invisible character, empty or missing, is unknown and never
# healthy; the site type word VMware alone is compared without regard to letter case, as the client classifies it); the classic path (one high finding that points to the
# modernized appliance); the
# options and their bounds; -Preflight; no log line with a machine name; no call but a GET; no measurement. Every test writes only under $TestDrive.
# The fixtures are documented, hand-written from the Learn schemas (tests/replication-restore/fixtures/modules/asr-hybrid-prereqs):
# no appliance, provider or fabric of a hybrid source was ever observed, so every shape here is fixture-verified.

BeforeDiscovery {
    # The calls of a run, in order: the providers, the fabrics only when no provider names its site type, the appliances, then the replicated items.
    $withFabric = @('replicationRecoveryServicesProviders', 'replicationFabrics', 'replicationAppliances', 'replicationProtectedItems')
    $withoutFabric = @('replicationRecoveryServicesProviders', 'replicationAppliances', 'replicationProtectedItems')

    # The coverage matrix, written once as data. Appliance and Provider are how many of the two of the fixture the vault lists; ProviderType replaces the site type of the providers ('' keeps
    # HyperVSite, '<empty>' empties it and '<second-empty>' empties the second one only); Fabric lists the fabrics of the fixture that the vault holds (0 Azure, 1 Hyper-V site, 2 classic VMware,
    # 3 modernized VMware) and Item the kinds of the replicated items. ExpTotal -1 means that the result carries no scope. A finding is written id:severity, in the order of the result.
    $script:MatrixCase = @(
        @{ Label = 'one healthy appliance'; Appliance = 1; Provider = 0; ProviderType = ''; Fabric = @(0); Item = @('modern'); ExpState = 'complete'; ExpReason = 'none'; ExpTotal = 1; ExpInspected = 1; ExpSkipped = 0; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @('documented-shapes:info') }
        @{ Label = 'one healthy provider'; Appliance = 0; Provider = 1; ProviderType = ''; Fabric = @(1); Item = @('hyperv'); ExpState = 'complete'; ExpReason = 'none'; ExpTotal = 1; ExpInspected = 1; ExpSkipped = 0; ExpTimedOut = 0; ExpCall = $withoutFabric; ExpFinding = @('documented-shapes:info') }
        @{ Label = 'a healthy appliance and a healthy provider'; Appliance = 1; Provider = 1; ProviderType = ''; Fabric = @(1); Item = @('modern', 'hyperv'); ExpState = 'complete'; ExpReason = 'none'; ExpTotal = 2; ExpInspected = 2; ExpSkipped = 0; ExpTimedOut = 0; ExpCall = $withoutFabric; ExpFinding = @('documented-shapes:info') }
        @{ Label = 'an Azure-to-Azure vault: no hybrid source'; Appliance = 0; Provider = 0; ProviderType = ''; Fabric = @(0); Item = @('a2a', 'a2a'); ExpState = 'not-applicable'; ExpReason = 'no-hybrid-source'; ExpTotal = -1; ExpInspected = 0; ExpSkipped = 0; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @() }
        @{ Label = 'an empty vault'; Appliance = 0; Provider = 0; ProviderType = ''; Fabric = @(); Item = @(); ExpState = 'not-applicable'; ExpReason = 'no-hybrid-source'; ExpTotal = -1; ExpInspected = 0; ExpSkipped = 0; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @() }
        @{ Label = 'modernized and Hyper-V items and fabrics, but no appliance and no provider'; Appliance = 0; Provider = 0; ProviderType = ''; Fabric = @(1, 3); Item = @('modern', 'hyperv'); ExpState = 'not-applicable'; ExpReason = 'no-hybrid-source'; ExpTotal = -1; ExpInspected = 0; ExpSkipped = 0; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @() }
        @{ Label = 'one classic item'; Appliance = 0; Provider = 0; ProviderType = ''; Fabric = @(0); Item = @('classic'); ExpState = 'unavailable'; ExpReason = 'classic-retired'; ExpTotal = 1; ExpInspected = 0; ExpSkipped = 1; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @('classic-retired:high', 'documented-shapes:info') }
        @{ Label = 'the classic configuration server in the fabrics'; Appliance = 0; Provider = 0; ProviderType = ''; Fabric = @(0, 2); Item = @('a2a'); ExpState = 'unavailable'; ExpReason = 'classic-retired'; ExpTotal = 1; ExpInspected = 0; ExpSkipped = 1; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @('classic-retired:high', 'documented-shapes:info') }
        @{ Label = 'a provider of the classic site type'; Appliance = 0; Provider = 1; ProviderType = 'VMware'; Fabric = @(2); Item = @('a2a'); ExpState = 'unavailable'; ExpReason = 'classic-retired'; ExpTotal = 1; ExpInspected = 0; ExpSkipped = 1; ExpTimedOut = 0; ExpCall = $withoutFabric; ExpFinding = @('classic-retired:high', 'documented-shapes:info') }
        @{ Label = 'a healthy appliance next to a classic item'; Appliance = 1; Provider = 0; ProviderType = ''; Fabric = @(0); Item = @('modern', 'classic'); ExpState = 'partial'; ExpReason = 'classic-retired'; ExpTotal = 2; ExpInspected = 1; ExpSkipped = 1; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @('classic-retired:high', 'documented-shapes:info') }
        @{ Label = 'a healthy provider next to two classic items'; Appliance = 0; Provider = 1; ProviderType = ''; Fabric = @(2); Item = @('classic', 'classic'); ExpState = 'partial'; ExpReason = 'classic-retired'; ExpTotal = 3; ExpInspected = 1; ExpSkipped = 2; ExpTimedOut = 0; ExpCall = $withoutFabric; ExpFinding = @('classic-retired:high', 'documented-shapes:info') }
        @{ Label = 'a provider that names no site type next to a healthy appliance'; Appliance = 1; Provider = 1; ProviderType = '<empty>'; Fabric = @(0); Item = @('modern'); ExpState = 'partial'; ExpReason = 'provider-type-unconfirmed'; ExpTotal = 2; ExpInspected = 1; ExpSkipped = 1; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @('provider-type-unconfirmed:info', 'documented-shapes:info') }
        @{ Label = 'one provider that names no site type, and nothing else'; Appliance = 0; Provider = 1; ProviderType = '<empty>'; Fabric = @(0); Item = @('a2a'); ExpState = 'partial'; ExpReason = 'provider-type-unconfirmed'; ExpTotal = 1; ExpInspected = 0; ExpSkipped = 1; ExpTimedOut = 0; ExpCall = $withFabric; ExpFinding = @('provider-type-unconfirmed:info', 'documented-shapes:info') }
        @{ Label = 'two providers of which one names no site type'; Appliance = 0; Provider = 2; ProviderType = '<second-empty>'; Fabric = @(1); Item = @('hyperv'); ExpState = 'partial'; ExpReason = 'provider-type-unconfirmed'; ExpTotal = 2; ExpInspected = 1; ExpSkipped = 1; ExpTimedOut = 0; ExpCall = $withoutFabric; ExpFinding = @('provider-connection:high', 'provider-heartbeat:medium', 'provider-errors:medium', 'provider-version-expiring:medium', 'provider-type-unconfirmed:info', 'documented-shapes:info') }
    )

    # The reading of the words of ProtectionHealth (the health of a component of the appliance): Normal is the healthy one and is compared ordinally, the documented spelling only (a service
    # word that is not one of its documented spellings is unknown and never healthy); every other word, another letter case, a space, an invisible character, an empty text and an absent
    # member are a finding.
    $script:HealthWordCase = @(
        @{ Word = 'Normal'; ExpFinding = @() }
        @{ Word = 'normal'; ExpFinding = @('appliance-health:medium') }
        @{ Word = 'NORMAL'; ExpFinding = @('appliance-health:medium') }
        @{ Word = 'Warning'; ExpFinding = @('appliance-health:medium') }
        @{ Word = 'Critical'; ExpFinding = @('appliance-health:medium') }
        @{ Word = 'None'; ExpFinding = @('appliance-health:medium') }
        @{ Word = 'Degraded'; ExpFinding = @('appliance-health:medium') }
        @{ Word = ''; ExpFinding = @('appliance-health:medium') }
        @{ Word = '<absent>'; ExpFinding = @('appliance-health:medium') }
        @{ Word = ('Normal' + [char]0x200B); ExpFinding = @('appliance-health:medium') }
        @{ Word = ('Nor' + [char]0xAD + 'mal'); ExpFinding = @('appliance-health:medium') }
        @{ Word = ([string][char]0x200B + 'Normal'); ExpFinding = @('appliance-health:medium') }
        @{ Word = 'Normal '; ExpFinding = @('appliance-health:medium') }
        @{ Word = ' Normal'; ExpFinding = @('appliance-health:medium') }
    )

    # The reading of the words of RcmComponentStatus (the usage statuses of the process server): Healthy is the healthy one and is compared exactly (the note names no letter-case rule for it,
    # so the compare is ordinal); every other word, an empty one and an absent member are a finding. The table is made once for the five members.
    $usageWord = @(
        @{ Word = 'Healthy'; Finding = $false }
        @{ Word = 'healthy'; Finding = $true }
        @{ Word = 'HEALTHY'; Finding = $true }
        @{ Word = 'Warning'; Finding = $true }
        @{ Word = 'Critical'; Finding = $true }
        @{ Word = 'Unknown'; Finding = $true }
        @{ Word = ''; Finding = $true }
        @{ Word = '<absent>'; Finding = $true }
        @{ Word = ('Healthy' + [char]0x200B); Finding = $true }
        @{ Word = ('Heal' + [char]0xAD + 'thy'); Finding = $true }
        @{ Word = 'Healthy '; Finding = $true }
    )
    $script:UsageCase = @(
        foreach ($member in @(@{ Member = 'diskUsageStatus'; Label = 'disk usage' }, @{ Member = 'memoryUsageStatus'; Label = 'memory usage' }, @{ Member = 'processorUsageStatus'; Label = 'processor usage' }, @{ Member = 'systemLoadStatus'; Label = 'system load' }, @{ Member = 'throughputStatus'; Label = 'throughput' })) {
            foreach ($word in $usageWord) { @{ Member = $member.Member; Part = $member.Label; Word = $word.Word; ExpFinding = $word.Finding } }
        }
    )

    # The heartbeat of a component against heartbeatStaleMinutes (default 30; Minutes 0 stands for the default): older than the minutes is stale, exactly the minutes is not, a heartbeat in the future is
    # not, and none at all is unknown and read as stale (fail closed). Age is in seconds before the clock of the test.
    $script:HeartbeatCase = @(
        @{ Minutes = 0; Age = 0; Stale = $false; Absent = $false }
        @{ Minutes = 0; Age = 1740; Stale = $false; Absent = $false }
        @{ Minutes = 0; Age = 1800; Stale = $false; Absent = $false }
        @{ Minutes = 0; Age = 1801; Stale = $true; Absent = $false }
        @{ Minutes = 0; Age = 3600; Stale = $true; Absent = $false }
        @{ Minutes = 0; Age = -1; Stale = $false; Absent = $false }
        @{ Minutes = 0; Age = -60; Stale = $false; Absent = $false }
        @{ Minutes = 0; Age = 0; Stale = $true; Absent = $true }
        @{ Minutes = 5; Age = 300; Stale = $false; Absent = $false }
        @{ Minutes = 5; Age = 301; Stale = $true; Absent = $false }
        @{ Minutes = 1440; Age = 86400; Stale = $false; Absent = $false }
        @{ Minutes = 1440; Age = 86401; Stale = $true; Absent = $false }
    )

    # The connection status of a provider: Connected is the healthy word and is compared ordinally, the documented spelling only; every other word, another letter case, a space, an
    # invisible character, an empty text and an absent member are high.
    $script:ConnectionWordCase = @(
        @{ Word = 'Connected'; ExpFinding = @() }
        @{ Word = 'connected'; ExpFinding = @('provider-connection:high') }
        @{ Word = 'CONNECTED'; ExpFinding = @('provider-connection:high') }
        @{ Word = 'Disconnected'; ExpFinding = @('provider-connection:high') }
        @{ Word = 'NotConnected'; ExpFinding = @('provider-connection:high') }
        @{ Word = ''; ExpFinding = @('provider-connection:high') }
        @{ Word = '<absent>'; ExpFinding = @('provider-connection:high') }
        @{ Word = ('Connected' + [char]0x200B); ExpFinding = @('provider-connection:high') }
        @{ Word = ('Con' + [char]0xAD + 'nected'); ExpFinding = @('provider-connection:high') }
        @{ Word = 'Connected '; ExpFinding = @('provider-connection:high') }
    )

    # The expiry of the version of a provider against versionExpiryWarnDays (default 30). A and B are the two members that hold it (providerVersionExpiryDate and providerVersionDetails.expiryDate), in
    # seconds from the clock of the test (a number) or absent ('x'); the earlier of the two counts; an instant that is not after the clock has expired (high), one within the days is expiring (medium).
    $day = 86400
    $script:ExpiryCase = @(
        @{ Label = 'no instant at all'; Days = 0; A = 'x'; B = 'x'; ExpFinding = @() }
        @{ Label = 'a year ahead'; Days = 0; A = (365 * $day); B = (365 * $day); ExpFinding = @() }
        @{ Label = 'exactly the warning days ahead'; Days = 0; A = (30 * $day); B = 'x'; ExpFinding = @('provider-version-expiring:medium') }
        @{ Label = 'one second beyond the warning days'; Days = 0; A = (30 * $day + 1); B = 'x'; ExpFinding = @() }
        @{ Label = 'one second ahead'; Days = 0; A = 1; B = 'x'; ExpFinding = @('provider-version-expiring:medium') }
        @{ Label = 'this very instant'; Days = 0; A = 0; B = 'x'; ExpFinding = @('provider-version-expired:high') }
        @{ Label = 'a second ago'; Days = 0; A = -1; B = 'x'; ExpFinding = @('provider-version-expired:high') }
        @{ Label = 'a year ago'; Days = 0; A = (-365 * $day); B = 'x'; ExpFinding = @('provider-version-expired:high') }
        @{ Label = 'one day ahead with one warning day'; Days = 1; A = $day; B = 'x'; ExpFinding = @('provider-version-expiring:medium') }
        @{ Label = 'one day and a second ahead with one warning day'; Days = 1; A = ($day + 1); B = 'x'; ExpFinding = @() }
        @{ Label = 'the largest warning days ahead'; Days = 365; A = (365 * $day); B = 'x'; ExpFinding = @('provider-version-expiring:medium') }
        @{ Label = 'a second beyond the largest warning days'; Days = 365; A = (365 * $day + 1); B = 'x'; ExpFinding = @() }
        @{ Label = 'only the member of the version details'; Days = 0; A = 'x'; B = (10 * $day); ExpFinding = @('provider-version-expiring:medium') }
        @{ Label = 'two instants, the later one far ahead and the earlier one soon'; Days = 0; A = (365 * $day); B = (10 * $day); ExpFinding = @('provider-version-expiring:medium') }
        @{ Label = 'two instants, the first soon and the second far ahead'; Days = 0; A = (10 * $day); B = (365 * $day); ExpFinding = @('provider-version-expiring:medium') }
        @{ Label = 'two instants, one expired and one far ahead'; Days = 0; A = (-1 * $day); B = (365 * $day); ExpFinding = @('provider-version-expired:high') }
        @{ Label = 'two instants, one far ahead and one expired'; Days = 0; A = (365 * $day); B = (-1 * $day); ExpFinding = @('provider-version-expired:high') }
    )

    # The options that make a run unavailable(customer-config) before any call, and the bounds that are still fine. {vault} stands for the vault id of the test.
    $script:BadOptionCase = @(
        @{ Label = 'vaultId is absent'; Given = @{ maxItems = 10 }; Problem = 'vaultId' }
        @{ Label = 'vaultId is null'; Given = @{ vaultId = $null }; Problem = 'vaultId' }
        @{ Label = 'vaultId is empty'; Given = @{ vaultId = '' }; Problem = 'vaultId' }
        @{ Label = 'vaultId is blank'; Given = @{ vaultId = '   ' }; Problem = 'vaultId' }
        @{ Label = 'vaultId is a number'; Given = @{ vaultId = 7 }; Problem = 'vaultId' }
        @{ Label = 'vaultId is a list'; Given = @{ vaultId = @('{vault}') }; Problem = 'vaultId' }
        @{ Label = 'vaultId is no resource id'; Given = @{ vaultId = 'not-an-id' }; Problem = 'vaultId'; Shape = $true }
        @{ Label = 'vaultId names a group and no vault'; Given = @{ vaultId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault-test' }; Problem = 'vaultId'; Shape = $true }
        @{ Label = 'vaultId is the id of a replicated item'; Given = @{ vaultId = '{item}' }; Problem = 'vaultId'; Shape = $true }
        @{ Label = 'heartbeatStaleMinutes is 4'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = 4 }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is 1441'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = 1441 }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is 0'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = 0 }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is negative'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = -30 }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is a text'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = '30' }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes has a fraction'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = 30.5 }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is a boolean'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = $true }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is null'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = $null }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is a list'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = @(30) }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'heartbeatStaleMinutes is beyond the range of an integer'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = 9223372036854775807 }; Problem = 'heartbeatStaleMinutes' }
        @{ Label = 'versionExpiryWarnDays is 0'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = 0 }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'versionExpiryWarnDays is 366'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = 366 }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'versionExpiryWarnDays is negative'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = -1 }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'versionExpiryWarnDays is a text'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = '30' }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'versionExpiryWarnDays has a fraction'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = 1.5 }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'versionExpiryWarnDays is a boolean'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = $false }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'versionExpiryWarnDays is null'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = $null }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'versionExpiryWarnDays is beyond the range of an integer'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = 9223372036854775807 }; Problem = 'versionExpiryWarnDays' }
        @{ Label = 'maxItems is 0'; Given = @{ vaultId = '{vault}'; maxItems = 0 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is 501'; Given = @{ vaultId = '{vault}'; maxItems = 501 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is negative'; Given = @{ vaultId = '{vault}'; maxItems = -1 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is a text'; Given = @{ vaultId = '{vault}'; maxItems = '100' }; Problem = 'maxItems' }
        @{ Label = 'maxItems has a fraction'; Given = @{ vaultId = '{vault}'; maxItems = 100.5 }; Problem = 'maxItems' }
        @{ Label = 'maxItems is a boolean'; Given = @{ vaultId = '{vault}'; maxItems = $true }; Problem = 'maxItems' }
        @{ Label = 'maxItems is null'; Given = @{ vaultId = '{vault}'; maxItems = $null }; Problem = 'maxItems' }
        @{ Label = 'maxItems is a list'; Given = @{ vaultId = '{vault}'; maxItems = @(5) }; Problem = 'maxItems' }
        @{ Label = 'maxItems is beyond the range of an integer'; Given = @{ vaultId = '{vault}'; maxItems = 9223372036854775807 }; Problem = 'maxItems' }
    )
    # The cases that -Preflight can judge: the shape of a vault id belongs to the client, so the module does not check it before a call.
    $script:BadOptionPreflightCase = @($script:BadOptionCase | Where-Object { -not $_.ContainsKey('Shape') })
    $script:BadOptionShapeCase = @($script:BadOptionCase | Where-Object { $_.ContainsKey('Shape') })
    $script:GoodOptionCase = @(
        @{ Label = 'only the vault'; Given = @{ vaultId = '{vault}' } }
        @{ Label = 'heartbeatStaleMinutes is 5'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = 5 } }
        @{ Label = 'heartbeatStaleMinutes is 1440'; Given = @{ vaultId = '{vault}'; heartbeatStaleMinutes = 1440 } }
        @{ Label = 'versionExpiryWarnDays is 1'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = 1 } }
        @{ Label = 'versionExpiryWarnDays is 365'; Given = @{ vaultId = '{vault}'; versionExpiryWarnDays = 365 } }
        @{ Label = 'maxItems is 1'; Given = @{ vaultId = '{vault}'; maxItems = 1 } }
        @{ Label = 'maxItems is 500'; Given = @{ vaultId = '{vault}'; maxItems = 500 } }
        @{ Label = 'a number arrives as a whole double'; Given = @{ vaultId = '{vault}'; maxItems = 50.0; heartbeatStaleMinutes = 60.0; versionExpiryWarnDays = 7.0 } }
        @{ Label = 'a number arrives as a long'; Given = @{ vaultId = '{vault}'; maxItems = [long]50; heartbeatStaleMinutes = [long]60; versionExpiryWarnDays = [long]7 } }
        @{ Label = 'an option that the module does not know is ignored'; Given = @{ vaultId = '{vault}'; somethingElse = 'x' } }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'fixtures' 'matrix' 'DefaultsProposal.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:Lib 'AsrReplication.psm1') -ErrorAction Stop
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'asr-hybrid-prereqs.ps1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'modules' 'asr-hybrid-prereqs'
    $script:KindInstanceType = @{ a2a = 'A2A'; classic = 'InMageAzureV2'; modern = 'InMageRcm'; hyperv = 'HyperVReplicaAzure' }

    function Get-HybridFixture {
        # The document of one fixture file with every token expanded to the ids of the test (the JSON holds tokens only: a fixture may not hold a GUID), as a hashtable that a test can change. A name is
        # host-secret-<n>, so that a test can look for it.
        param([Parameter(Mandatory)][string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Name))
        $vault = Get-AsrTestId -Kind 'vault'
        $text = [regex]::Replace($text, '<name-(?<n>[0-9]+)>', 'host-secret-${n}')
        $text = [regex]::Replace($text, '<appliance-id-(?<n>[0-9]+)>', 'appliance-id-${n}')
        $text = [regex]::Replace($text, '<dra-id-(?<n>[0-9]+)>', 'dra-id-${n}')
        $text = [regex]::Replace($text, '<provider-id-(?<n>[0-9]+)>', ($vault + '/replicationFabrics/asr-fabric-hv/replicationRecoveryServicesProviders/host-secret-${n}'))
        $text = [regex]::Replace($text, '<fabric-id-(?<n>[0-9]+)>', ($vault + '/replicationFabrics/host-secret-${n}'))
        ConvertFrom-Json -InputObject $text -AsHashtable
    }

    function Get-HybridApplianceList {
        # The entries of the appliance list, with the first Count appliances of the fixture in the one entry that holds them.
        param([int]$Count = 2)
        $document = Get-HybridFixture -Name 'appliances.json'
        $entry = $document['value'][0]
        $details = $entry['properties']['providerSpecificDetails']
        $details['appliances'] = @($details['appliances'][0..($Count - 1)])
        , @($entry)
    }

    function Get-HybridApplianceNode {
        # One appliance of an appliance list that Get-HybridApplianceList made (a hashtable: a test changes it in place).
        param([Parameter(Mandatory)][object[]]$List, [int]$Index = 0)
        $List[0]['properties']['providerSpecificDetails']['appliances'][$Index]
    }

    function Get-HybridProviderList {
        # The first Count providers of the fixture; Type replaces the site type of every one ('<empty>' empties it) and '<second-empty>' empties the second one only.
        param([int]$Count = 2, [string]$Type = '')
        $document = Get-HybridFixture -Name 'providers.json'
        $list = @($document['value'][0..($Count - 1)])
        for ($index = 0; $index -lt $list.Count; $index++) {
            if ($Type -ceq '<empty>') { $list[$index]['properties']['fabricType'] = '' }
            elseif ($Type -ceq '<second-empty>') { if ($index -eq 1) { $list[$index]['properties']['fabricType'] = '' } }
            elseif ($Type.Length -gt 0) { $list[$index]['properties']['fabricType'] = $Type }
        }
        , @($list)
    }

    function Get-HybridFabricList {
        # The fabrics of the fixture at the given indexes (0 Azure, 1 Hyper-V site, 2 classic VMware, 3 modernized VMware).
        param([int[]]$Index = @())
        $document = Get-HybridFixture -Name 'fabrics.json'
        $all = @($document['value'])
        , @(foreach ($position in $Index) { $all[$position] })
    }

    function Get-HybridItem {
        # One replicated item body for each kind of the list (a2a, classic, modern, hyperv), of the shape that the test support builds.
        param([string[]]$Kind = @())
        $container = Get-AsrTestId -Kind 'container'
        , @(for ($index = 0; $index -lt $Kind.Count; $index++) {
                $state = (New-AsrWorld).State
                $state.InstanceType = $script:KindInstanceType[$Kind[$index]]
                New-AsrItemBody -State $state -Id ($container + '/replicationProtectedItems/vm-' + $Kind[$index] + '-' + ($index + 1))
            })
    }

    function Install-HybridWorld {
        # A fake Site Recovery service whose four lists answer with the given entries (one page each), behind Invoke-ScanAzRest.
        param([AllowEmptyCollection()][object[]]$Appliance = @(), [AllowEmptyCollection()][object[]]$Provider = @(), [AllowEmptyCollection()][object[]]$Fabric = @(), [AllowEmptyCollection()][object[]]$Item = @())
        $world = New-AsrWorld
        $world.State.Pages = @(@{ Items = @($Item); Next = $null })
        $applianceValue = @($Appliance)
        $providerValue = @($Provider)
        $fabricValue = @($Fabric)
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationAppliances$' -Reply ({ @{ value = $applianceValue } }.GetNewClosure())
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationRecoveryServicesProviders$' -Reply ({ @{ value = $providerValue } }.GetNewClosure())
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationFabrics$' -Reply ({ @{ value = $fabricValue } }.GetNewClosure())
        Install-AsrWorld -World $world
        $world
    }

    function Install-HybridScenario {
        # The world of one row of the matrix.
        param([Parameter(Mandatory)][hashtable]$Scenario)
        $appliance = @(); if ($Scenario.Appliance -gt 0) { $appliance = Get-HybridApplianceList -Count $Scenario.Appliance }
        $provider = @(); if ($Scenario.Provider -gt 0) { $provider = Get-HybridProviderList -Count $Scenario.Provider -Type $Scenario.ProviderType }
        $fabric = @(); if (@($Scenario.Fabric).Count -gt 0) { $fabric = Get-HybridFabricList -Index $Scenario.Fabric }
        $item = @(); if (@($Scenario.Item).Count -gt 0) { $item = Get-HybridItem -Kind $Scenario.Item }
        Install-HybridWorld -Appliance $appliance -Provider $provider -Fabric $fabric -Item $item
    }

    function Install-HybridFailure {
        # One list of an installed world fails with the given HTTP status (no status is a transport failure). List is the last segment of its path.
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$List, [AllowNull()][object]$Status)
        $fail = ${function:New-AsrWrapperError}
        $failure = & $fail -Status $Status
        Add-AsrFakeRoute -World $World -Method GET -Pattern ('/' + $List + '$') -Reply ({ throw $failure }.GetNewClosure())
    }

    function Get-HybridContext {
        param([Nullable[datetime]]$DeadlineUtc)
        if ($null -ne $DeadlineUtc) { New-AsrTestContext -DeadlineUtc $DeadlineUtc } else { New-AsrTestContext }
    }

    function Get-HybridOption {
        # The options of a case with the stand-ins of the vault and of an item replaced by their ids.
        param([Parameter(Mandatory)][hashtable]$Given)
        $options = @{}
        foreach ($key in $Given.Keys) {
            $value = $Given[$key]
            if ($value -is [string] -and $value -ceq '{vault}') { $value = Get-AsrTestId -Kind 'vault' }
            elseif ($value -is [string] -and $value -ceq '{item}') { $value = Get-AsrTestId -Kind 'item' }
            elseif ($value -is [array] -and $value.Count -eq 1 -and $value[0] -ceq '{vault}') { $value = @((Get-AsrTestId -Kind 'vault')) }
            $options[$key] = $value
        }
        $options
    }

    function Invoke-HybridModule {
        # One run of the script: the options with the vault of the test unless they name their own (-Exact leaves them as they are). -Extra adds parameters of the script itself, such as Preflight.
        param([hashtable]$Option = @{}, [pscustomobject]$Context = (Get-HybridContext), [hashtable]$Extra = @{}, [switch]$Exact)
        $table = @{}
        if (-not $Exact) { $table['vaultId'] = Get-AsrTestId -Kind 'vault' }
        foreach ($key in $Option.Keys) { $table[$key] = $Option[$key] }
        & $script:ModulePath -Context $Context -Options $table @Extra
    }

    function Get-HybridFindingText {
        # The findings of a result as id:severity, in the order of the result.
        param([Parameter(Mandatory)][pscustomobject]$Result)
        @($Result.findings | ForEach-Object { $_.id + ':' + $_.severity })
    }

    function Get-HybridNoNoteFinding {
        # The findings that are about a source, without the notes of severity info.
        param([Parameter(Mandatory)][pscustomobject]$Result)
        @($Result.findings | Where-Object { -not [string]::Equals([string]$_.severity, 'info', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.id + ':' + $_.severity })
    }

    function Edit-HybridWord {
        # Sets a member of a hashtable to a word, or removes it for the stand-in of an absent member.
        param([Parameter(Mandatory)][hashtable]$Node, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowEmptyString()][string]$Word)
        if ($Word -ceq '<absent>') { $Node.Remove($Name) } else { $Node[$Name] = $Word }
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the coverage matrix of the module' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives <Label> the coverage <ExpState> with the reason <ExpReason> and the scope of its sources' -ForEach $script:MatrixCase {
        [void](Install-HybridScenario -Scenario @{ Appliance = $Appliance; Provider = $Provider; ProviderType = $ProviderType; Fabric = $Fabric; Item = $Item })
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly $ExpState
        if ($ExpReason -ceq 'none') { $result.coverage.PSObject.Properties['reason'] | Should -BeNullOrEmpty }
        else { $result.coverage.reason | Should -BeExactly $ExpReason }
        if ($ExpTotal -lt 0) { $result.coverage.PSObject.Properties['scope'] | Should -BeNullOrEmpty }
        else {
            $result.coverage.scope.unit | Should -BeExactly 'source'
            $result.coverage.scope.total | Should -Be $ExpTotal
            $result.coverage.scope.inspected | Should -Be $ExpInspected
            $result.coverage.scope.skipped | Should -Be $ExpSkipped
            $result.coverage.scope.timedOut | Should -Be $ExpTimedOut
            $result.coverage.scope.failed | Should -Be 0
            ($ExpInspected + $ExpSkipped + $ExpTimedOut) | Should -Be $ExpTotal
        }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.stage | Should -BeExactly 'protect'
        $result.module.id | Should -BeExactly 'asr-hybrid-prereqs'
    }

    It 'gives <Label> no measurement, and the findings in the order of the result' -ForEach $script:MatrixCase {
        [void](Install-HybridScenario -Scenario @{ Appliance = $Appliance; Provider = $Provider; ProviderType = $ProviderType; Fabric = $Fabric; Item = $Item })
        $result = Invoke-HybridModule
        @($result.measurements).Count | Should -Be 0
        (@(Get-HybridFindingText -Result $result) -join ',') | Should -BeExactly ($ExpFinding -join ',')
    }

    It 'sends the reads of <Label> in the order providers, fabrics (only when no provider names its site type), appliances, replicated items' -ForEach $script:MatrixCase {
        $world = Install-HybridScenario -Scenario @{ Appliance = $Appliance; Provider = $Provider; ProviderType = $ProviderType; Fabric = $Fabric; Item = $Item }
        [void](Invoke-HybridModule)
        $world.Calls.Count | Should -Be $ExpCall.Count
        for ($index = 0; $index -lt $ExpCall.Count; $index++) {
            $world.Calls[$index].Method | Should -BeExactly 'GET'
            $world.Calls[$index].Path | Should -BeExactly ((Get-AsrTestId -Kind 'vault') + '/' + $ExpCall[$index])
        }
    }

    It 'counts every source once: inspected, skipped and timed out add up to the total, whatever stands in the vault' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2 -Type '<second-empty>') -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('classic', 'classic', 'classic', 'modern')))
        $result = Invoke-HybridModule -Option @{ maxItems = 3 }
        $scope = $result.coverage.scope
        $scope.total | Should -Be 7
        ($scope.inspected + $scope.skipped + $scope.timedOut) | Should -Be $scope.total
        $result.coverage.fraction | Should -Be ([double]$scope.inspected / [double]$scope.total)
    }

    It 'treats a list of one source and a list of many alike: the one source is not unrolled into something else' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Provider (Get-HybridProviderList -Count 1) -Fabric @() -Item (Get-HybridItem -Kind @('modern')))
        $one = Invoke-HybridModule
        $one.coverage.state | Should -BeExactly 'complete'
        $one.coverage.scope.total | Should -Be 2
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Fabric @() -Item (Get-HybridItem -Kind @('modern', 'hyperv')))
        $many = Invoke-HybridModule
        $many.coverage.state | Should -BeExactly 'complete'
        $many.coverage.scope.total | Should -Be 4
    }

    It 'never counts a classic item or a classic configuration server as covered, whatever stands next to it' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Fabric @() -Item (Get-HybridItem -Kind @('classic', 'classic', 'modern')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'classic-retired'
        $result.coverage.scope.inspected | Should -Be 4
        $result.coverage.scope.skipped | Should -Be 2
        $result.coverage.scope.total | Should -Be 6
        $result.coverage.fraction | Should -BeLessThan 1
    }

    It 'does not read the fabrics when a provider names its site type, and reads them when none does' {
        $first = Install-HybridWorld -Provider (Get-HybridProviderList -Count 1) -Fabric (Get-HybridFabricList -Index @(2)) -Item (Get-HybridItem -Kind @('a2a'))
        [void](Invoke-HybridModule)
        @(Get-AsrWorldCall -World $first -Method GET -Pattern '/replicationFabrics$').Count | Should -Be 0
        $second = Install-HybridWorld -Provider (Get-HybridProviderList -Count 1 -Type '<empty>') -Fabric (Get-HybridFabricList -Index @(2)) -Item (Get-HybridItem -Kind @('a2a'))
        $result = Invoke-HybridModule
        @(Get-AsrWorldCall -World $second -Method GET -Pattern '/replicationFabrics$').Count | Should -Be 1
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.skipped | Should -Be 2
    }
}

Describe 'the health of the components of an appliance (a health value other than the healthy one is medium)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives the health word <Word> of the replication agent the findings <ExpFinding>' -ForEach $script:HealthWordCase {
        $list = Get-HybridApplianceList -Count 1
        Edit-HybridWord -Node (Get-HybridApplianceNode -List $list)['dra'] -Name 'health' -Word $Word
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        (@(Get-HybridNoNoteFinding -Result $result) -join ',') | Should -BeExactly ($ExpFinding -join ',')
        if ($ExpFinding.Count -gt 0) {
            $finding = @($result.findings)[0]
            $finding.title | Should -BeLike 'Appliance 1: the health of the replication agent*'
            $finding.resourceRef | Should -BeExactly 'appliance-id-1'
        }
    }

    It 'gives the health word <Word> of the process server the findings <ExpFinding>' -ForEach $script:HealthWordCase {
        $list = Get-HybridApplianceList -Count 1
        Edit-HybridWord -Node (Get-HybridApplianceNode -List $list)['processServer'] -Name 'health' -Word $Word
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        (@(Get-HybridNoNoteFinding -Result $result) -join ',') | Should -BeExactly ($ExpFinding -join ',')
        if ($ExpFinding.Count -gt 0) { @($result.findings)[0].title | Should -BeLike 'Appliance 1: the health of the process server*' }
    }

    It 'reads a component that the answer does not carry as unknown and never as healthy: health, heartbeat and the five statuses' -ForEach @(@{ Part = 'dra' }, @{ Part = 'processServer' }) {
        $list = Get-HybridApplianceList -Count 1
        (Get-HybridApplianceNode -List $list).Remove($Part)
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'complete'
        $ids = @(Get-HybridNoNoteFinding -Result $result)
        $ids | Should -Contain 'appliance-health:medium'
        $ids | Should -Contain 'appliance-heartbeat:medium'
        if ($Part -ceq 'processServer') { @($ids | Where-Object { $_ -ceq 'appliance-usage:medium' }).Count | Should -Be 5 }
    }

    It 'gives the <Part> status <Word> the finding of its own: <ExpFinding>' -ForEach $script:UsageCase {
        $list = Get-HybridApplianceList -Count 1
        Edit-HybridWord -Node (Get-HybridApplianceNode -List $list)['processServer'] -Name $Member -Word $Word
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        $found = @(Get-HybridNoNoteFinding -Result $result)
        if ($ExpFinding) {
            $found.Count | Should -Be 1
            $found[0] | Should -BeExactly 'appliance-usage:medium'
            @($result.findings)[0].title | Should -BeLike "Appliance 1: the $Part of the process server*"
        }
        else { $found.Count | Should -Be 0 }
    }

    It 'gives the findings of the unhealthy appliance of the fixture in order, one finding for each fault and a fixed text for each' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        $expected = @(
            'appliance-health:medium', 'appliance-heartbeat:medium', 'appliance-errors:medium'
            'appliance-health:medium', 'appliance-errors:medium'
            'appliance-usage:medium', 'appliance-usage:medium', 'appliance-usage:medium', 'appliance-usage:medium', 'appliance-usage:medium'
        )
        (@(Get-HybridNoNoteFinding -Result $result) -join ',') | Should -BeExactly ($expected -join ',')
        $titles = @($result.findings | Where-Object { $_.severity -ceq 'medium' } | ForEach-Object { $_.title })
        $titles[0] | Should -BeExactly 'Appliance 2: the health of the replication agent does not read as Normal.'
        $titles[1] | Should -BeExactly 'Appliance 2: the replication agent sent no heartbeat in the last 30 minutes, or reports none.'
        $titles[2] | Should -BeExactly 'Appliance 2: the replication agent reports health errors.'
        $titles[3] | Should -BeExactly 'Appliance 2: the health of the process server does not read as Normal.'
        $titles[4] | Should -BeExactly 'Appliance 2: the process server reports health errors.'
        $titles[5] | Should -BeExactly 'Appliance 2: the disk usage of the process server does not read as Healthy.'
        $titles[6] | Should -BeExactly 'Appliance 2: the memory usage of the process server does not read as Healthy.'
        $titles[7] | Should -BeExactly 'Appliance 2: the processor usage of the process server does not read as Healthy.'
        $titles[8] | Should -BeExactly 'Appliance 2: the system load of the process server does not read as Healthy.'
        $titles[9] | Should -BeExactly 'Appliance 2: the throughput of the process server does not read as Healthy.'
        foreach ($finding in @($result.findings | Where-Object { $_.severity -ceq 'medium' })) {
            $finding.category | Should -BeIn @('recovery', 'performance')
            $finding.remediation | Should -Not -BeNullOrEmpty
            $finding.resourceRef | Should -BeExactly 'appliance-id-2'
        }
    }

    It 'gives a health error of a component one finding, whatever its health says, and none for an empty list' -ForEach @(
        @{ Part = 'dra'; Errors = 0; Expected = 0 }
        @{ Part = 'dra'; Errors = 1; Expected = 1 }
        @{ Part = 'dra'; Errors = 3; Expected = 1 }
        @{ Part = 'processServer'; Errors = 0; Expected = 0 }
        @{ Part = 'processServer'; Errors = 1; Expected = 1 }
        @{ Part = 'processServer'; Errors = 3; Expected = 1 }
    ) {
        $list = Get-HybridApplianceList -Count 1
        $node = (Get-HybridApplianceNode -List $list)[$Part]
        $node['healthErrors'] = @(for ($index = 0; $index -lt $Errors; $index++) { @{ errorCode = "code-$index"; errorLevel = 'Error'; errorMessage = '<text>' } })
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        @($result.findings | Where-Object { $_.id -ceq 'appliance-errors' }).Count | Should -Be $Expected
    }

    It 'numbers the appliances in the order of the list, in the title and in the reference of each finding' {
        $list = Get-HybridApplianceList -Count 2
        Edit-HybridWord -Node (Get-HybridApplianceNode -List $list -Index 0)['dra'] -Name 'health' -Word 'Critical'
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        $first = @($result.findings | Where-Object { $_.title -like 'Appliance 1:*' })
        $first.Count | Should -Be 1
        $first[0].resourceRef | Should -BeExactly 'appliance-id-1'
        @($result.findings | Where-Object { $_.title -like 'Appliance 2:*' }).Count | Should -BeGreaterThan 1
    }

    It 'points a finding of an appliance that has no id at the vault, and names no machine in its words' {
        $list = Get-HybridApplianceList -Count 1
        $node = Get-HybridApplianceNode -List $list
        $node.Remove('id')
        $node['dra']['health'] = 'Warning'
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule
        $finding = @($result.findings | Where-Object { $_.id -ceq 'appliance-health' })
        $finding.Count | Should -Be 1
        $finding[0].resourceRef | Should -BeExactly (Get-AsrTestId -Kind 'vault')
        (ConvertTo-Json -InputObject @($result.findings | ForEach-Object { $_.title }) -Compress) | Should -Not -Match 'host-secret|appliance-id'
    }

    It 'reads only the appliances of the modernized type: an entry of another type holds none that this module reads' {
        $list = Get-HybridApplianceList -Count 1
        $list[0]['properties']['providerSpecificDetails']['instanceType'] = 'SomethingElse'
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('a2a')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'not-applicable'
    }
}

Describe 'the heartbeat of a component (older than heartbeatStaleMinutes is medium; an unknown heartbeat is read as stale)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'reads the heartbeat of the replication agent <Age> seconds ago with the limit of <Minutes> minutes (stale: <Stale>, absent: <Absent>)' -ForEach $script:HeartbeatCase {
        $list = Get-HybridApplianceList -Count 1
        $node = (Get-HybridApplianceNode -List $list)['dra']
        if ($Absent) { $node.Remove('lastHeartbeatUtc') } else { $node['lastHeartbeatUtc'] = $script:Clock.Now.AddSeconds(-$Age) }
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $option = $(if ($Minutes -gt 0) { @{ heartbeatStaleMinutes = $Minutes } } else { @{} })
        $result = Invoke-HybridModule -Option $option
        $found = @($result.findings | Where-Object { $_.id -ceq 'appliance-heartbeat' })
        $found.Count | Should -Be $(if ($Stale) { 1 } else { 0 })
        if ($Stale) {
            $limit = $(if ($Minutes -gt 0) { $Minutes } else { 30 })
            $found[0].severity | Should -BeExactly 'medium'
            $found[0].title | Should -BeExactly "Appliance 1: the replication agent sent no heartbeat in the last $limit minutes, or reports none."
        }
    }

    It 'reads the heartbeat of the process server <Age> seconds ago with the limit of <Minutes> minutes (stale: <Stale>, absent: <Absent>)' -ForEach $script:HeartbeatCase {
        $list = Get-HybridApplianceList -Count 1
        $node = (Get-HybridApplianceNode -List $list)['processServer']
        if ($Absent) { $node.Remove('lastHeartbeatUtc') } else { $node['lastHeartbeatUtc'] = $script:Clock.Now.AddSeconds(-$Age) }
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $option = $(if ($Minutes -gt 0) { @{ heartbeatStaleMinutes = $Minutes } } else { @{} })
        $result = Invoke-HybridModule -Option $option
        $found = @($result.findings | Where-Object { $_.id -ceq 'appliance-heartbeat' })
        $found.Count | Should -Be $(if ($Stale) { 1 } else { 0 })
        if ($Stale) { $found[0].title | Should -BeLike 'Appliance 1: the process server sent no heartbeat*' }
    }

    It 'reads the heartbeat of a provider <Age> seconds ago with the limit of <Minutes> minutes (stale: <Stale>, absent: <Absent>)' -ForEach $script:HeartbeatCase {
        $list = Get-HybridProviderList -Count 1
        $node = $list[0]['properties']
        if ($Absent) { $node.Remove('lastHeartBeat') } else { $node['lastHeartBeat'] = $script:Clock.Now.AddSeconds(-$Age) }
        [void](Install-HybridWorld -Provider $list -Item (Get-HybridItem -Kind @('hyperv')))
        $option = $(if ($Minutes -gt 0) { @{ heartbeatStaleMinutes = $Minutes } } else { @{} })
        $result = Invoke-HybridModule -Option $option
        $found = @($result.findings | Where-Object { $_.id -ceq 'provider-heartbeat' })
        $found.Count | Should -Be $(if ($Stale) { 1 } else { 0 })
        if ($Stale) {
            $limit = $(if ($Minutes -gt 0) { $Minutes } else { 30 })
            $found[0].severity | Should -BeExactly 'medium'
            $found[0].title | Should -BeExactly "Recovery services provider 1: no heartbeat in the last $limit minutes, or none is reported."
        }
    }

    It 'reads an instant that carries an offset as the instant that it is, and a text that carries no zone as unknown' {
        # The wall clock of the test with +02:00 is two hours before the clock: stale. A wall clock 40 minutes behind it with -02:00 is 80 minutes ahead of the clock: not stale.
        $stamp = { param($Moment, $Offset) $Moment.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) + $Offset }
        $list = Get-HybridApplianceList -Count 1
        (Get-HybridApplianceNode -List $list)['dra']['lastHeartbeatUtc'] = (& $stamp $script:Clock.Now '+02:00')
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'appliance-heartbeat' }).Count | Should -Be 1
        $second = Get-HybridApplianceList -Count 1
        (Get-HybridApplianceNode -List $second)['dra']['lastHeartbeatUtc'] = (& $stamp $script:Clock.Now.AddMinutes(-40) '-02:00')
        [void](Install-HybridWorld -Appliance $second -Item (Get-HybridItem -Kind @('modern')))
        @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'appliance-heartbeat' }).Count | Should -Be 0
        $third = Get-HybridApplianceList -Count 1
        (Get-HybridApplianceNode -List $third)['dra']['lastHeartbeatUtc'] = (& $stamp $script:Clock.Now.AddMinutes(-1) '')
        [void](Install-HybridWorld -Appliance $third -Item (Get-HybridItem -Kind @('modern')))
        @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'appliance-heartbeat' }).Count | Should -Be 1
    }
}

Describe 'the providers (a connection status other than connected is high, a stale heartbeat is medium, a version that expires within the warning days is medium and an expired one is high)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives the connection status <Word> the findings <ExpFinding>' -ForEach $script:ConnectionWordCase {
        $list = Get-HybridProviderList -Count 1
        Edit-HybridWord -Node $list[0]['properties'] -Name 'connectionStatus' -Word $Word
        [void](Install-HybridWorld -Provider $list -Item (Get-HybridItem -Kind @('hyperv')))
        $result = Invoke-HybridModule
        (@(Get-HybridNoNoteFinding -Result $result) -join ',') | Should -BeExactly ($ExpFinding -join ',')
        if ($ExpFinding.Count -gt 0) {
            $finding = @($result.findings)[0]
            $finding.title | Should -BeExactly 'Recovery services provider 1: the connection status does not read as Connected.'
            $finding.category | Should -BeExactly 'recovery'
            $finding.resourceRef | Should -BeExactly ((Get-AsrTestId -Kind 'vault') + '/replicationFabrics/asr-fabric-hv/replicationRecoveryServicesProviders/host-secret-1')
        }
    }

    It 'reads the expiry of the version when <Label> (warning days: <Days>)' -ForEach $script:ExpiryCase {
        $list = Get-HybridProviderList -Count 1
        $properties = $list[0]['properties']
        if ($A -is [string]) { $properties.Remove('providerVersionExpiryDate') } else { $properties['providerVersionExpiryDate'] = $script:Clock.Now.AddSeconds([double]$A) }
        if ($B -is [string]) { $properties['providerVersionDetails'].Remove('expiryDate') } else { $properties['providerVersionDetails']['expiryDate'] = $script:Clock.Now.AddSeconds([double]$B) }
        [void](Install-HybridWorld -Provider $list -Item (Get-HybridItem -Kind @('hyperv')))
        $option = $(if ($Days -gt 0) { @{ versionExpiryWarnDays = $Days } } else { @{} })
        $result = Invoke-HybridModule -Option $option
        (@(Get-HybridNoNoteFinding -Result $result) -join ',') | Should -BeExactly ($ExpFinding -join ',')
        $found = @($result.findings | Where-Object { $_.id -like 'provider-version-*' })
        if ($ExpFinding.Count -gt 0) {
            $limit = $(if ($Days -gt 0) { $Days } else { 30 })
            if ($found[0].id -ceq 'provider-version-expiring') { $found[0].title | Should -BeExactly "Recovery services provider 1: its version expires within $limit days." }
            else { $found[0].title | Should -BeExactly 'Recovery services provider 1: its version has expired.' }
        }
    }

    It 'gives the findings of the unhealthy provider of the fixture in order, with fixed texts and the category of each' {
        [void](Install-HybridWorld -Provider (Get-HybridProviderList -Count 2) -Item (Get-HybridItem -Kind @('hyperv')))
        $result = Invoke-HybridModule
        $expected = @('provider-connection:high', 'provider-heartbeat:medium', 'provider-errors:medium', 'provider-version-expiring:medium')
        (@(Get-HybridNoNoteFinding -Result $result) -join ',') | Should -BeExactly ($expected -join ',')
        $found = @($result.findings | Where-Object { $_.severity -ne 'info' })
        $found[2].title | Should -BeExactly 'Recovery services provider 2: it reports health errors.'
        $found[1].category | Should -BeExactly 'recovery'
        $found[3].category | Should -BeExactly 'posture'
        foreach ($finding in $found) {
            $finding.remediation | Should -Not -BeNullOrEmpty
            $finding.resourceRef | Should -BeExactly ((Get-AsrTestId -Kind 'vault') + '/replicationFabrics/asr-fabric-hv/replicationRecoveryServicesProviders/host-secret-2')
        }
    }

    It 'reads the expiry of the version of the details and of the provider as two members, and takes the earlier one' {
        $list = Get-HybridProviderList -Count 1
        $list[0]['properties']['providerVersionExpiryDate'] = $script:Clock.Now.AddDays(200)
        $list[0]['properties']['providerVersionDetails']['expiryDate'] = $script:Clock.Now.AddDays(5)
        [void](Install-HybridWorld -Provider $list -Item (Get-HybridItem -Kind @('hyperv')))
        (@(Get-HybridNoNoteFinding -Result (Invoke-HybridModule)) -join ',') | Should -BeExactly 'provider-version-expiring:medium'
    }

    It 'gives a health error of a provider one finding, whatever its connection says, and none for an empty list' -ForEach @(
        @{ Errors = 0; Expected = 0 }
        @{ Errors = 1; Expected = 1 }
        @{ Errors = 3; Expected = 1 }
    ) {
        $list = Get-HybridProviderList -Count 1
        $list[0]['properties']['healthErrorDetails'] = @(for ($index = 0; $index -lt $Errors; $index++) { @{ errorCode = "code-$index"; errorLevel = 'Error'; errorMessage = '<text>' } })
        [void](Install-HybridWorld -Provider $list -Item (Get-HybridItem -Kind @('hyperv')))
        @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'provider-errors' }).Count | Should -Be $Expected
    }

    It 'evaluates a provider of a site type that it does not know like any other provider, and names the site type nowhere' -ForEach @(@{ Type = 'VMM' }, @{ Type = 'SomethingNew' }) {
        $list = Get-HybridProviderList -Count 1 -Type $Type
        $list[0]['properties']['connectionStatus'] = 'Disconnected'
        [void](Install-HybridWorld -Provider $list -Item (Get-HybridItem -Kind @('hyperv')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'complete'
        (@(Get-HybridNoNoteFinding -Result $result) -join ',') | Should -BeExactly 'provider-connection:high'
        (ConvertTo-Json -InputObject $result -Depth 10 -Compress) | Should -Not -Match $Type
    }

    It 'points a finding of a provider that has no id at the vault' {
        $list = Get-HybridProviderList -Count 1
        $list[0].Remove('id')
        $list[0]['properties']['connectionStatus'] = 'Disconnected'
        [void](Install-HybridWorld -Provider $list -Item (Get-HybridItem -Kind @('hyperv')))
        @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'provider-connection' })[0].resourceRef | Should -BeExactly (Get-AsrTestId -Kind 'vault')
    }
}

Describe 'the classic path (one high finding that points to the modernized appliance, and a classic source is never counted as covered)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives <Label> exactly one high finding with the counts of the classic items and servers and what to do' -ForEach @(
        @{ Label = 'one classic item'; Item = @('classic'); Fabric = @(0); Items = 1; Servers = 0 }
        @{ Label = 'three classic items'; Item = @('classic', 'classic', 'classic'); Fabric = @(0); Items = 3; Servers = 0 }
        @{ Label = 'the classic configuration server and two classic items'; Item = @('classic', 'classic'); Fabric = @(0, 2); Items = 2; Servers = 1 }
        @{ Label = 'the classic configuration server alone'; Item = @('a2a'); Fabric = @(2); Items = 0; Servers = 1 }
    ) {
        [void](Install-HybridWorld -Fabric (Get-HybridFabricList -Index $Fabric) -Item (Get-HybridItem -Kind $Item))
        $result = Invoke-HybridModule
        $found = @($result.findings | Where-Object { $_.id -ceq 'classic-retired' })
        $found.Count | Should -Be 1
        $found[0].severity | Should -BeExactly 'high'
        $found[0].category | Should -BeExactly 'posture'
        $found[0].title | Should -BeExactly "This vault holds classic VMware or physical replication (replicated items: $Items, configuration servers: $Servers): it was retired in March 2026 and is not covered."
        $found[0].remediation | Should -BeLike '*modernized replication appliance*'
        $found[0].resourceRef | Should -BeExactly (Get-AsrTestId -Kind 'vault')
        $result.coverage.scope.skipped | Should -Be ($Items + $Servers)
        $result.coverage.scope.inspected | Should -Be 0
    }

    It 'reads the kind of an item from the client, so that only the classic type counts: a modernized item, a Hyper-V item and an Azure-to-Azure item are no classic source' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Fabric @() -Item (Get-HybridItem -Kind @('modern', 'hyperv', 'a2a')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings | Where-Object { $_.id -ceq 'classic-retired' }).Count | Should -Be 0
    }

    It 'finds the classic configuration server in the providers when one provider names the classic site type, in any letter case' -ForEach @(@{ Word = 'VMware' }, @{ Word = 'vmware' }, @{ Word = 'VMWARE' }) {
        [void](Install-HybridWorld -Provider (Get-HybridProviderList -Count 1 -Type $Word) -Fabric @() -Item (Get-HybridItem -Kind @('a2a')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'classic-retired'
    }

    It 'does not take a site type that only the culture equates with the classic one for the classic one: <Label>' -ForEach @(
        @{ Label = 'a zero-width space after it'; Word = ('VMware' + [char]0x200B) }
        @{ Label = 'a soft hyphen inside it'; Word = ('VM' + [char]0xAD + 'ware') }
        @{ Label = 'a space after it'; Word = 'VMware ' }
        @{ Label = 'the second classic-looking type VMwareV2'; Word = 'VMwareV2' }
    ) {
        [void](Install-HybridWorld -Provider (Get-HybridProviderList -Count 1 -Type $Word) -Fabric @() -Item (Get-HybridItem -Kind @('a2a')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings | Where-Object { $_.id -ceq 'classic-retired' }).Count | Should -Be 0
    }

    It 'finds the classic configuration server in the fabrics only when no provider names a site type, in any letter case' -ForEach @(@{ Word = 'VMware' }, @{ Word = 'vmware' }) {
        $fabric = Get-HybridFabricList -Index @(2)
        $fabric[0]['properties']['customDetails']['instanceType'] = $Word
        [void](Install-HybridWorld -Fabric $fabric -Item (Get-HybridItem -Kind @('a2a')))
        $result = Invoke-HybridModule
        $result.coverage.reason | Should -BeExactly 'classic-retired'
        $result.coverage.scope.total | Should -Be 1
    }

    It 'does not look at the fabrics for a classic server when a provider names a site type: the providers are the source then' {
        $world = Install-HybridWorld -Provider (Get-HybridProviderList -Count 1) -Fabric (Get-HybridFabricList -Index @(2)) -Item (Get-HybridItem -Kind @('a2a'))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings | Where-Object { $_.id -ceq 'classic-retired' }).Count | Should -Be 0
        @(Get-AsrWorldCall -World $world -Method GET -Pattern '/replicationFabrics$').Count | Should -Be 0
    }

    It 'does not take a fabric of the modernized, the Hyper-V or the Azure type for a classic one' {
        [void](Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0, 1, 3)) -Item (Get-HybridItem -Kind @('a2a')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'not-applicable'
    }

    It 'adds the classic finding after the findings of the sources that were evaluated, and before the notes' {
        $list = Get-HybridApplianceList -Count 1
        (Get-HybridApplianceNode -List $list)['dra']['health'] = 'Warning'
        [void](Install-HybridWorld -Appliance $list -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern', 'classic')))
        $result = Invoke-HybridModule
        (@(Get-HybridFindingText -Result $result) -join ',') | Should -BeExactly 'appliance-health:medium,classic-retired:high,documented-shapes:info'
    }
}

Describe 'the deadline of the context (partial(timeout), one unreached source in the scope for each list that was not read)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        Add-Member -InputObject $script:Clock -NotePropertyName Step -NotePropertyValue 0
        $clock = $script:Clock
        # The module reads the clock once at its start, once before each list that it reads while a deadline is set (and once more when a read got no answer) and once at its end, and each of its reads
        # moves the clock on by Step seconds (a test sets $script:Clock.Step). The reads of the client do not move it, so that their number cannot change the instant at which a list is reached.
        Mock -CommandName Get-AsrNow -MockWith ({
                $clock.Reads++
                if ($clock.Reads -gt $clock.MaxReads) { throw 'the fake clock was read too often: a loop that never ends' }
                $moment = $clock.Now
                $clock.Now = $moment.AddSeconds($clock.Step)
                $moment
            }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Start }.GetNewClosure())
    }

    It 'ends as partial(timeout) with no call when the deadline <Label>' -ForEach @(
        @{ Label = 'passed an hour ago'; Seconds = -3600 }
        @{ Label = 'passed a second ago'; Seconds = -1 }
        @{ Label = 'is this very instant'; Seconds = 0 }
    ) {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Item (Get-HybridItem -Kind @('modern'))
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds($Seconds))
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.unit | Should -BeExactly 'source'
        $result.coverage.scope.total | Should -Be 0
        $result.coverage.scope.inspected | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be 0
        $result.coverage.fraction | Should -Be 0
        $world.Calls.Count | Should -Be 0
        @($result.findings).Count | Should -Be 0
        @($result.measurements).Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'reads the lists when the deadline is one second ahead and the clock does not move' {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Provider (Get-HybridProviderList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(1))
        $result.coverage.state | Should -BeExactly 'complete'
        $world.Calls.Count | Should -Be 3
    }

    It 'keeps what was read before a deadline that is <Offset> seconds after the start, with the clock moving 10 seconds at each read of the module (calls <ExpCall>, timed out <ExpTimedOut>)' -ForEach @(
        @{ Offset = 35; ExpState = 'complete'; ExpTotal = 4; ExpInspected = 4; ExpTimedOut = 0; ExpCall = 3 }
        @{ Offset = 31; ExpState = 'complete'; ExpTotal = 4; ExpInspected = 4; ExpTimedOut = 0; ExpCall = 3 }
        @{ Offset = 30; ExpState = 'partial'; ExpTotal = 5; ExpInspected = 4; ExpTimedOut = 1; ExpCall = 2 }
        @{ Offset = 25; ExpState = 'partial'; ExpTotal = 5; ExpInspected = 4; ExpTimedOut = 1; ExpCall = 2 }
        @{ Offset = 21; ExpState = 'partial'; ExpTotal = 5; ExpInspected = 4; ExpTimedOut = 1; ExpCall = 2 }
        @{ Offset = 20; ExpState = 'partial'; ExpTotal = 4; ExpInspected = 2; ExpTimedOut = 2; ExpCall = 1 }
        @{ Offset = 15; ExpState = 'partial'; ExpTotal = 4; ExpInspected = 2; ExpTimedOut = 2; ExpCall = 1 }
        @{ Offset = 10; ExpState = 'partial'; ExpTotal = 4; ExpInspected = 0; ExpTimedOut = 4; ExpCall = 0 }
        @{ Offset = 5; ExpState = 'partial'; ExpTotal = 4; ExpInspected = 0; ExpTimedOut = 4; ExpCall = 0 }
    ) {
        $script:Clock.Step = 10
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Item (Get-HybridItem -Kind @('modern'))
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds($Offset))
        $result.coverage.state | Should -BeExactly $ExpState
        if ($ExpState -ceq 'partial') { $result.coverage.reason | Should -BeExactly 'timeout' }
        $result.coverage.scope.unit | Should -BeExactly 'source'
        $result.coverage.scope.total | Should -Be $ExpTotal
        $result.coverage.scope.inspected | Should -Be $ExpInspected
        $result.coverage.scope.skipped | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be $ExpTimedOut
        $result.coverage.fraction | Should -Be ([double]$ExpInspected / [double]$ExpTotal)
        $world.Calls.Count | Should -Be $ExpCall
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'keeps the findings of the sources that were read before the deadline, and writes the note of the shapes only when a source was read' {
        $script:Clock.Step = 10
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Item (Get-HybridItem -Kind @('modern')))
        $partial = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(20))
        $partial.coverage.reason | Should -BeExactly 'timeout'
        (@(Get-HybridFindingText -Result $partial) -join ',') | Should -BeExactly 'provider-connection:high,provider-heartbeat:medium,provider-errors:medium,provider-version-expiring:medium,documented-shapes:info'
        $script:Clock.Now = $script:Clock.Start
        $none = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(10))
        $none.coverage.reason | Should -BeExactly 'timeout'
        @($none.findings).Count | Should -Be 0
    }

    It 'counts the fabrics as a list that was not read when the deadline came before the providers could say that they are not needed' {
        $script:Clock.Step = 10
        $world = Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('a2a'))
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(5))
        $result.coverage.scope.total | Should -Be 4
        $result.coverage.scope.timedOut | Should -Be 4
        $world.Calls.Count | Should -Be 0
    }

    It 'does not count the fabrics when a provider that was read names its site type' {
        $script:Clock.Step = 10
        [void](Install-HybridWorld -Provider (Get-HybridProviderList -Count 1) -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('hyperv')))
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(15))
        $result.coverage.scope.total | Should -Be 3
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.scope.timedOut | Should -Be 2
    }

    It 'turns a read that got no answer into partial(timeout) when the deadline had passed by then, and lets it go as Asr.NoResponse when it had not' -ForEach @(
        @{ Status = 500 }
        @{ Status = 503 }
        @{ Status = $null }
    ) {
        $script:Clock.Step = 10
        $world = Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List 'replicationRecoveryServicesProviders' -Status $Status
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(15))
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.total | Should -Be 4
        $result.coverage.scope.timedOut | Should -Be 4
        $world.Calls.Count | Should -Be 1
        $script:Clock.Step = 0
        $script:Clock.Now = $script:Clock.Start
        { Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(3600)) } | Should -Throw -ErrorId 'Asr.NoResponse'
        { Invoke-HybridModule } | Should -Throw -ErrorId 'Asr.NoResponse'
    }

    It 'does not turn a refused read into a timeout, even when the deadline has passed by then' {
        $script:Clock.Step = 10
        $world = Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List 'replicationRecoveryServicesProviders' -Status 403
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(15))
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'rbac'
    }

    It 'refuses a deadline that is not a date, as an error of the call and not as a missing deadline' {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $context = Get-HybridContext
        $context | Add-Member -NotePropertyName DeadlineUtc -NotePropertyValue 'tomorrow'
        { Invoke-HybridModule -Context $context } | Should -Throw -ExceptionType ([System.ArgumentException])
        $world.Calls.Count | Should -Be 0
    }

    It 'reads a deadline of the kind <Kind> as the instant that it is' -ForEach @(
        @{ Kind = 'Local' }
        @{ Kind = 'Unspecified' }
        @{ Kind = 'Utc' }
    ) {
        $instant = $script:Clock.Start.AddSeconds(-1)
        $deadline = $(if ($Kind -ceq 'Local') { $instant.ToLocalTime() } elseif ($Kind -ceq 'Unspecified') { [datetime]::SpecifyKind($instant, [System.DateTimeKind]::Unspecified) } else { $instant })
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $result = Invoke-HybridModule -Context (Get-HybridContext -DeadlineUtc $deadline)
        $result.coverage.reason | Should -BeExactly 'timeout'
        $world.Calls.Count | Should -Be 0
    }

    It 'has no deadline when the context has none, or when it holds null' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern')))
        (Invoke-HybridModule).coverage.state | Should -BeExactly 'complete'
        $context = Get-HybridContext
        $context | Add-Member -NotePropertyName DeadlineUtc -NotePropertyValue $null
        (Invoke-HybridModule -Context $context).coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'the source limit maxItems (the sources that were not evaluated are counted in scope.skipped)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'evaluates the first <Limit> of the four sources, appliances before providers, and counts the rest as skipped' -ForEach @(
        @{ Limit = 5; ExpState = 'complete'; ExpInspected = 4; ExpSkipped = 0; ExpApplianceFinding = 10; ExpProviderFinding = 4; ExpNote = $false }
        @{ Limit = 4; ExpState = 'complete'; ExpInspected = 4; ExpSkipped = 0; ExpApplianceFinding = 10; ExpProviderFinding = 4; ExpNote = $false }
        @{ Limit = 3; ExpState = 'partial'; ExpInspected = 3; ExpSkipped = 1; ExpApplianceFinding = 10; ExpProviderFinding = 0; ExpNote = $true }
        @{ Limit = 2; ExpState = 'partial'; ExpInspected = 2; ExpSkipped = 2; ExpApplianceFinding = 10; ExpProviderFinding = 0; ExpNote = $true }
        @{ Limit = 1; ExpState = 'partial'; ExpInspected = 1; ExpSkipped = 3; ExpApplianceFinding = 0; ExpProviderFinding = 0; ExpNote = $true }
    ) {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule -Option @{ maxItems = $Limit }
        $result.coverage.state | Should -BeExactly $ExpState
        if ($ExpState -ceq 'partial') { $result.coverage.reason | Should -BeExactly 'item-limit' }
        $result.coverage.scope.total | Should -Be 4
        $result.coverage.scope.inspected | Should -Be $ExpInspected
        $result.coverage.scope.skipped | Should -Be $ExpSkipped
        $result.coverage.scope.timedOut | Should -Be 0
        @($result.findings | Where-Object { $_.id -like 'appliance-*' }).Count | Should -Be $ExpApplianceFinding
        @($result.findings | Where-Object { $_.id -like 'provider-*' -and $_.id -cne 'provider-type-unconfirmed' }).Count | Should -Be $ExpProviderFinding
        $note = @($result.findings | Where-Object { $_.id -ceq 'item-limit' })
        $note.Count | Should -Be $(if ($ExpNote) { 1 } else { 0 })
        if ($ExpNote) {
            $note[0].severity | Should -BeExactly 'info'
            $note[0].category | Should -BeExactly 'configuration'
            $note[0].title | Should -BeExactly "Only the first $Limit of 4 sources were evaluated."
            $note[0].remediation | Should -BeLike '*options.maxItems*'
        }
    }

    It 'does not let a classic source use up the limit: five classic items next to one appliance with maxItems 1' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('classic', 'classic', 'classic', 'classic', 'classic', 'modern')))
        $result = Invoke-HybridModule -Option @{ maxItems = 1 }
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'classic-retired'
        $result.coverage.scope.total | Should -Be 6
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.scope.skipped | Should -Be 5
    }

    It 'gives the reason item-limit before the reason classic-retired when both hold, and keeps the classic finding' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('classic')))
        $result = Invoke-HybridModule -Option @{ maxItems = 1 }
        $result.coverage.reason | Should -BeExactly 'item-limit'
        $result.coverage.scope.total | Should -Be 3
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.scope.skipped | Should -Be 2
        (@(Get-HybridFindingText -Result $result) -join ',') | Should -BeExactly 'classic-retired:high,item-limit:info,documented-shapes:info'
    }

    It 'applies the default of 100 sources and the largest limit of 500: <Count> appliances with <Option>' -ForEach @(
        @{ Count = 100; Option = 'no limit'; Given = @{}; ExpState = 'complete'; ExpInspected = 100 }
        @{ Count = 101; Option = 'no limit'; Given = @{}; ExpState = 'partial'; ExpInspected = 100 }
        @{ Count = 500; Option = 'maxItems 500'; Given = @{ maxItems = 500 }; ExpState = 'complete'; ExpInspected = 500 }
        @{ Count = 501; Option = 'maxItems 500'; Given = @{ maxItems = 500 }; ExpState = 'partial'; ExpInspected = 500 }
    ) {
        $list = Get-HybridApplianceList -Count 1
        $node = Get-HybridApplianceNode -List $list
        $list[0]['properties']['providerSpecificDetails']['appliances'] = @(for ($index = 0; $index -lt $Count; $index++) { $node })
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule -Option $Given
        $result.coverage.state | Should -BeExactly $ExpState
        $result.coverage.scope.total | Should -Be $Count
        $result.coverage.scope.inspected | Should -Be $ExpInspected
        $result.coverage.scope.skipped | Should -Be ($Count - $ExpInspected)
    }

    It 'gives the reason timeout before the reason item-limit when both hold, and counts every source once' {
        $script:Clock = New-AsrFakeClock
        Add-Member -InputObject $script:Clock -NotePropertyName Step -NotePropertyValue 10
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $moment = $clock.Now; $clock.Now = $moment.AddSeconds($clock.Step); $moment }.GetNewClosure())
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Item (Get-HybridItem -Kind @('modern')))
        $result = Invoke-HybridModule -Option @{ maxItems = 3 } -Context (Get-HybridContext -DeadlineUtc $script:Clock.Start.AddSeconds(25))
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 3
        $result.coverage.scope.skipped | Should -Be 1
        $result.coverage.scope.timedOut | Should -Be 1
    }

    It 'gives the reason classic-retired before the reason provider-type-unconfirmed when both hold, and keeps the note' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Provider (Get-HybridProviderList -Count 1 -Type '<empty>') -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('classic')))
        $result = Invoke-HybridModule
        $result.coverage.reason | Should -BeExactly 'classic-retired'
        (@(Get-HybridFindingText -Result $result) -join ',') | Should -BeExactly 'classic-retired:high,provider-type-unconfirmed:info,documented-shapes:info'
    }
}

Describe 'the notes of the module (the coverage text: what the result rests on and what to do)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'says in one note that the shapes are the documented ones, fixture-verified, that the healthy words are those of the samples and that two type mappings are assumed' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern')))
        $note = @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'documented-shapes' })
        $note.Count | Should -Be 1
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'configuration'
        $note[0].PSObject.Properties['resourceRef'] | Should -BeNullOrEmpty
        $note[0].title | Should -BeExactly 'The shapes that this module reads are the documented ones, fixture-verified: no appliance, provider or fabric list of a live vault has been observed. The words that read as healthy (Normal, Healthy, Connected) are those of the documentation samples, and the type words InMageRcm (modernized) and InMageAzureV2 (classic) are assumed, not confirmed.'
        $note[0].remediation | Should -Not -BeNullOrEmpty
    }

    It 'writes the note of the shapes when a source was found, and not otherwise: <Label>' -ForEach @(
        @{ Label = 'a healthy appliance'; Scenario = @{ Appliance = 1; Provider = 0; ProviderType = ''; Fabric = @(0); Item = @('modern') }; Expected = 1 }
        @{ Label = 'a classic item only'; Scenario = @{ Appliance = 0; Provider = 0; ProviderType = ''; Fabric = @(0); Item = @('classic') }; Expected = 1 }
        @{ Label = 'a provider that names no site type'; Scenario = @{ Appliance = 0; Provider = 1; ProviderType = '<empty>'; Fabric = @(0); Item = @('a2a') }; Expected = 1 }
        @{ Label = 'no hybrid source'; Scenario = @{ Appliance = 0; Provider = 0; ProviderType = ''; Fabric = @(0); Item = @('a2a') }; Expected = 0 }
    ) {
        [void](Install-HybridScenario -Scenario $Scenario)
        @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'documented-shapes' }).Count | Should -Be $Expected
    }

    It 'writes no finding at all for a vault with no hybrid source (a not-applicable result carries none)' {
        [void](Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('a2a')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'not-applicable'
        @($result.findings).Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'says in the note of the providers how many of them name no site type, and what to check' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Provider (Get-HybridProviderList -Count 2 -Type '<empty>') -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern')))
        $note = @((Invoke-HybridModule).findings | Where-Object { $_.id -ceq 'provider-type-unconfirmed' })
        $note.Count | Should -Be 1
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'configuration'
        $note[0].title | Should -BeExactly '2 recovery services providers report no site type, so the module cannot tell whether they belong to the classic path.'
        $note[0].remediation | Should -Not -BeNullOrEmpty
    }
}

Describe 'the options: a bad option is unavailable(customer-config) before any call, and the note names the option and quotes no value' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives <Label> unavailable(customer-config) with a note that names <Problem>, and makes no call' -ForEach $script:BadOptionCase {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $result = Invoke-HybridModule -Option (Get-HybridOption -Given $Given) -Exact
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.coverage.PSObject.Properties['scope'] | Should -BeNullOrEmpty
        @($result.measurements).Count | Should -Be 0
        $world.Calls.Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $note = @($result.findings)
        $note.Count | Should -Be 1
        $note[0].id | Should -BeExactly 'customer-config'
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'configuration'
        $note[0].title | Should -BeLike "*$Problem*"
        $note[0].remediation | Should -BeLike "*options.$Problem*"
        (ConvertTo-Json -InputObject $result -Depth 10 -Compress) | Should -Not -Match 'rg-vault-test|rsv-test-01|00000000-0000-0000-0000'
    }

    It 'reports the first of several bad options, in the order vaultId, heartbeatStaleMinutes, versionExpiryWarnDays, maxItems' {
        $result = Invoke-HybridModule -Option @{ vaultId = (Get-AsrTestId -Kind 'vault'); heartbeatStaleMinutes = 'x'; versionExpiryWarnDays = 'x'; maxItems = 'x' } -Exact
        @($result.findings)[0].title | Should -BeLike '*heartbeatStaleMinutes*'
        $second = Invoke-HybridModule -Option @{ vaultId = (Get-AsrTestId -Kind 'vault'); versionExpiryWarnDays = 'x'; maxItems = 'x' } -Exact
        @($second.findings)[0].title | Should -BeLike '*versionExpiryWarnDays*'
        $third = Invoke-HybridModule -Option @{ vaultId = $null; heartbeatStaleMinutes = 'x'; versionExpiryWarnDays = 'x'; maxItems = 'x' } -Exact
        @($third.findings)[0].title | Should -BeLike '*vaultId*'
    }

    It 'leaves the shape of the vault id to the client, which refuses <Label> as an argument error about the vault before any call' -ForEach $script:BadOptionShapeCase {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $result = Invoke-HybridModule -Option (Get-HybridOption -Given $Given) -Exact
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $world.Calls.Count | Should -Be 0
    }

    It 'accepts <Label> and goes on to read the vault' -ForEach $script:GoodOptionCase {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $result = Invoke-HybridModule -Option (Get-HybridOption -Given $Given) -Exact
        $result.coverage.state | Should -BeExactly 'complete'
        $world.Calls.Count | Should -BeGreaterThan 0
    }

    It 'is unavailable(customer-config) with the defaults of the descriptor alone, which name no vault' {
        $result = Invoke-HybridModule -Option @{ heartbeatStaleMinutes = 30; versionExpiryWarnDays = 30; maxItems = 100 } -Exact
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
    }

    It 'runs with no options at all as unavailable(customer-config), and with null as the options' {
        (& $script:ModulePath -Context (Get-HybridContext)).coverage.reason | Should -BeExactly 'customer-config'
        (& $script:ModulePath -Context (Get-HybridContext) -Options $null).coverage.reason | Should -BeExactly 'customer-config'
    }

    It 'takes the options as they are given and not their text: a whole number that arrives as a double is a whole number' {
        $list = Get-HybridApplianceList -Count 1
        (Get-HybridApplianceNode -List $list)['dra']['lastHeartbeatUtc'] = $script:Clock.Now.AddMinutes(-7)
        [void](Install-HybridWorld -Appliance $list -Item (Get-HybridItem -Kind @('modern')))
        @((Invoke-HybridModule -Option @{ heartbeatStaleMinutes = 5.0 }).findings | Where-Object { $_.id -ceq 'appliance-heartbeat' }).Count | Should -Be 1
        @((Invoke-HybridModule -Option @{ heartbeatStaleMinutes = 10.0 }).findings | Where-Object { $_.id -ceq 'appliance-heartbeat' }).Count | Should -Be 0
    }
}

Describe '-Preflight (the stage-module framework contract: rows, no call, no file, never a throw)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'answers one row customer-config that is ok when the options are good, and makes no call' {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $rows = @(Invoke-HybridModule -Extra @{ Preflight = $true })
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].kind | Should -BeExactly 'customer-config'
        ($rows[0].ok -is [bool]) | Should -BeTrue
        $rows[0].ok | Should -BeTrue
        $rows[0].message | Should -Not -BeNullOrEmpty
        $rows[0].PSObject.Properties['remediation'] | Should -BeNullOrEmpty
        $world.Calls.Count | Should -Be 0
    }

    It 'answers ok = false for <Label>, with a message and a remediation that name the option and quote no value' -ForEach $script:BadOptionPreflightCase {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $rows = @(Invoke-HybridModule -Option (Get-HybridOption -Given $Given) -Exact -Extra @{ Preflight = $true })
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].kind | Should -BeExactly 'customer-config'
        ($rows[0].ok -is [bool]) | Should -BeTrue
        $rows[0].ok | Should -BeFalse
        $rows[0].message | Should -BeLike "*$Problem*"
        $rows[0].remediation | Should -BeLike "*options.$Problem*"
        $world.Calls.Count | Should -Be 0
    }

    It 'leaves the shape of the vault id to the client, which is asked in the run and not in the preflight' {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        $rows = @(Invoke-HybridModule -Option @{ vaultId = 'not-an-id' } -Exact -Extra @{ Preflight = $true })
        $rows[0].ok | Should -BeTrue
        $world.Calls.Count | Should -Be 0
    }

    It 'never throws, whatever the context and the options are: <Label>' -ForEach @(
        @{ Label = 'a bare context'; Bare = $true; Given = @{ vaultId = '{vault}' } }
        @{ Label = 'options that are all bad'; Bare = $false; Given = @{ vaultId = $null; heartbeatStaleMinutes = 'x'; versionExpiryWarnDays = @(1, 2); maxItems = 'x' } }
        @{ Label = 'options that hold more than the module knows'; Bare = $false; Given = @{ vaultId = '{vault}'; other = @{ nested = 1 } } }
    ) {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern')))
        $context = $(if ($Bare) { [pscustomobject]@{} } else { Get-HybridContext })
        { $script:Rows = @(Invoke-HybridModule -Option (Get-HybridOption -Given $Given) -Context $context -Exact -Extra @{ Preflight = $true }) } | Should -Not -Throw
        @($script:Rows).Count | Should -Be 1
    }

    It 'answers with no options at all' {
        $rows = @(& $script:ModulePath -Context (Get-HybridContext) -Preflight)
        $rows.Count | Should -Be 1
        $rows[0].ok | Should -BeFalse
    }

    It 'writes nothing and does not create the artifacts folder' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Item (Get-HybridItem -Kind @('modern')))
        $artifacts = Join-Path $TestDrive 'preflight-none'
        $context = Get-HybridContext
        $context.ArtifactsDir = $artifacts
        [void](Invoke-HybridModule -Context $context -Extra @{ Preflight = $true })
        [void](Invoke-HybridModule -Context $context)
        Test-Path -LiteralPath $artifacts | Should -BeFalse
    }
}

Describe 'the log lines of the module (no machine name, no id, no host output)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'writes verbose lines that name no machine, appliance, provider, vault, group or subscription: <Label>' -ForEach @(
        @{ Label = 'unhealthy appliances and providers'; Appliance = 2; Provider = 2; Item = @('modern', 'hyperv'); Failure = 0; Option = @{} }
        @{ Label = 'a classic item next to an appliance'; Appliance = 1; Provider = 0; Item = @('classic', 'modern'); Failure = 0; Option = @{} }
        @{ Label = 'a source limit'; Appliance = 2; Provider = 2; Item = @('modern'); Failure = 0; Option = @{ maxItems = 1 } }
        @{ Label = 'a read that is refused'; Appliance = 1; Provider = 1; Item = @('modern'); Failure = 403; Option = @{} }
        @{ Label = 'a bad option'; Appliance = 1; Provider = 1; Item = @('modern'); Failure = 0; Option = @{ maxItems = 0 } }
    ) {
        $world = Install-HybridScenario -Scenario @{ Appliance = $Appliance; Provider = $Provider; ProviderType = ''; Fabric = @(); Item = $Item }
        if ($Failure -gt 0) { Install-HybridFailure -World $world -List 'replicationAppliances' -Status $Failure }
        $VerbosePreference = 'Continue'
        $InformationPreference = 'Continue'
        $WarningPreference = 'Continue'
        $stream = @(& { Invoke-HybridModule -Option $Option } *>&1)
        $record = @($stream | Where-Object { $null -eq $_.PSObject.Properties['schemaVersion'] })
        @($record | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }).Count | Should -BeGreaterThan 0
        @($record | Where-Object { $_ -is [System.Management.Automation.InformationRecord] }).Count | Should -Be 0 -Because 'a module never writes to the host'
        @($record | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -Be 0
        @($record | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 0
        $text = (@($record | ForEach-Object { [string]$_ }) -join "`n")
        $text | Should -Not -Match 'host-secret|appliance-id|dra-id|vm-modern|vm-hyperv|vm-classic|rsv-test-01|rg-vault-test|rg-src-test|rg-dr-test|00000000-0000-0000-0000|/subscriptions'
    }
}

Describe 'the module reads and nothing else (call set: GET only; the module is read-only and emits no measurement)' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'sends GET requests to the four lists of the vault and no other request, whatever the vault holds' {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2 -Type '<second-empty>') -Fabric (Get-HybridFabricList -Index @(0, 1, 2, 3)) -Item (Get-HybridItem -Kind @('classic', 'modern', 'hyperv', 'a2a'))
        [void](Invoke-HybridModule)
        $world.Calls.Count | Should -BeGreaterThan 0
        foreach ($call in $world.Calls) { $call.Method | Should -BeExactly 'GET' }
        $allowed = @('replicationAppliances', 'replicationFabrics', 'replicationProtectedItems', 'replicationRecoveryServicesProviders')
        foreach ($call in $world.Calls) { ($call.Path.Substring($call.Path.LastIndexOf('/') + 1)) | Should -BeIn $allowed }
    }

    It 'calls no writer of the client: a reprotect, a failback, a test failover, a cleanup, a tag and a lease are never started' {
        $writer = @('Start-AsrTestFailover', 'Start-AsrTestFailoverCleanup', 'Start-AsrTestMigrate', 'Start-AsrTestMigrateCleanup', 'Set-AsrRunTags', 'Write-AsrLease')
        foreach ($name in $writer) {
            Mock -CommandName $name -MockWith { throw 'a writer of the client was called' }
            Mock -CommandName $name -ModuleName AsrReplication -MockWith { throw 'a writer of the client was called' }
        }
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider (Get-HybridProviderList -Count 2) -Fabric @() -Item (Get-HybridItem -Kind @('classic', 'modern')))
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'partial'
        foreach ($name in $writer) {
            Should -Invoke -CommandName $name -Exactly -Times 0
            Should -Invoke -CommandName $name -ModuleName AsrReplication -Exactly -Times 0
        }
    }

    It 'emits no measurement, whatever the vault holds, because the registry has no appliance row' -ForEach @(
        @{ Appliance = 1; Provider = 1; Item = @('modern', 'hyperv') }
        @{ Appliance = 2; Provider = 2; Item = @('classic', 'modern') }
        @{ Appliance = 0; Provider = 0; Item = @('a2a') }
    ) {
        [void](Install-HybridScenario -Scenario @{ Appliance = $Appliance; Provider = $Provider; ProviderType = ''; Fabric = @(); Item = $Item })
        @((Invoke-HybridModule).measurements).Count | Should -Be 0
    }
}

Describe 'the premises of the module that the client library and the recorded manifest settle, restated so that a change of them fails here' {

    BeforeAll {
        $script:ManifestPath = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'api' 'outcome.json'
        $script:Manifest = $null
        if (Test-Path -LiteralPath $script:ManifestPath) { $script:Manifest = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:ManifestPath)) -Depth 50 }
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'has the three readers of the hybrid lists and the clock in the client, each with -Context and -VaultId where it reads' -ForEach @(
        @{ Name = 'Get-AsrRecoveryServicesProvider'; Parameter = @('Context', 'VaultId') }
        @{ Name = 'Get-AsrReplicationAppliance'; Parameter = @('Context', 'VaultId') }
        @{ Name = 'Get-AsrReplicationFabric'; Parameter = @('Context', 'VaultId') }
        @{ Name = 'Get-AsrReplicatedItem'; Parameter = @('Context', 'VaultId') }
        @{ Name = 'ConvertTo-AsrItemSummary'; Parameter = @('Item') }
        @{ Name = 'Get-AsrNow'; Parameter = @() }
    ) {
        $command = Get-Command -Module AsrReplication -Name $Name
        $command | Should -Not -BeNullOrEmpty
        foreach ($parameter in $Parameter) { $command.Parameters.Keys | Should -Contain $parameter }
    }

    It 'reads the item kind of the client: InMageAzureV2 is vmware-classic, InMageRcm vmware-modernized, HyperVReplicaAzure hyperv and A2A a2a, and nothing else is classic' -ForEach @(
        @{ Kind = 'classic'; Expected = 'vmware-classic' }
        @{ Kind = 'modern'; Expected = 'vmware-modernized' }
        @{ Kind = 'hyperv'; Expected = 'hyperv' }
        @{ Kind = 'a2a'; Expected = 'a2a' }
    ) {
        $body = (Get-HybridItem -Kind @($Kind))[0]
        (ConvertTo-AsrItemSummary -Item $body).Kind | Should -BeExactly $Expected
    }

    It 'reads the type word of a fabric in the client as the quoted word: VMware is the classic fabric (unverified: the client table) and InMageRcm the modernized one' {
        [void](Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0, 1, 2, 3)) -Item @())
        $summary = @(Get-AsrReplicationFabric -Context (Get-HybridContext) -VaultId (Get-AsrTestId -Kind 'vault'))
        ($summary | ForEach-Object { $_.InstanceType + '=' + $_.Kind }) -join ',' | Should -BeExactly 'Azure=azure,HyperVSite=hyperv,VMware=vmware-classic,InMageRcm=vmware-modernized'
    }

    It 'reads the members of the summaries that the module reads, in the shape that the fixtures hold' {
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Provider (Get-HybridProviderList -Count 1) -Fabric @() -Item @())
        $context = Get-HybridContext
        $vault = Get-AsrTestId -Kind 'vault'
        $appliance = @(Get-AsrReplicationAppliance -Context $context -VaultId $vault)[0]
        $appliance.PSObject.Properties.Name | Should -Contain 'Dra'
        foreach ($name in @('Health', 'LastHeartbeatUtc', 'Version', 'Errors')) { $appliance.Dra.PSObject.Properties.Name | Should -Contain $name }
        foreach ($name in @('Health', 'LastHeartbeatUtc', 'Version', 'Errors', 'DiskUsageStatus', 'MemoryUsageStatus', 'ProcessorUsageStatus', 'SystemLoadStatus', 'ThroughputStatus')) { $appliance.ProcessServer.PSObject.Properties.Name | Should -Contain $name }
        $provider = @(Get-AsrRecoveryServicesProvider -Context $context -VaultId $vault)[0]
        foreach ($name in @('Id', 'FabricType', 'ConnectionStatus', 'LastHeartbeatUtc', 'ProviderVersionExpiryUtc', 'VersionDetails', 'HealthErrors')) { $provider.PSObject.Properties.Name | Should -Contain $name }
        $provider.VersionDetails.PSObject.Properties.Name | Should -Contain 'ExpiryUtc'
    }

    It 'has the type mappings of the manifest that the note of the shapes relies on: A2A and HyperVReplicaAzure confirmed, InMageRcm and InMageAzureV2 assumed' {
        if (Skip-WhenNoRecording -Path $script:ManifestPath) { return }
        $mapping = $script:Manifest.learn.providerTypeMapping.value
        $mapping.A2A | Should -BeExactly 'confirmed'
        $mapping.HyperVReplicaAzure | Should -BeExactly 'confirmed'
        $mapping.InMageRcm | Should -BeExactly 'assumed'
        $mapping.InMageAzureV2 | Should -BeExactly 'assumed'
    }

    It 'has no hybrid provider type in the manifest, so that no hybrid member is named there and every shape of the lists is the documented one' {
        if (Skip-WhenNoRecording -Path $script:ManifestPath) { return }
        @($script:Manifest.vaults.providerTypes).Count | Should -Be 0
        $script:Manifest.vaults.counts.appliances | Should -Be 0
        $script:Manifest.vaults.counts.providers | Should -Be 0
    }

    It 'has the Site Recovery Reader in the evidence of the manifest and finds that the reads need a custom role, which is the premise of the custom role of the descriptor' {
        if (Skip-WhenNoRecording -Path $script:ManifestPath) { return }
        $names = @($script:Manifest.roles.roleEvidence.roles | ForEach-Object { $_.roleName })
        $names | Should -Contain 'Site Recovery Reader'
        $script:Manifest.roles.roleFinding.reads | Should -BeExactly 'custom-needed'
    }

    It 'passes the fixture checker of the group: every fixture is documented and holds no id, host or secret, and the call set is no fixture' {
        @(Get-AsrFixtureProblem -Root $script:FixtureRoot).Count | Should -Be 0
    }

    It 'says in every fixture that it is documented and was never observed: the shapes are fixture-verified and no populated list was seen' {
        $file = @(Get-ChildItem -LiteralPath $script:FixtureRoot -Filter '*.json' -File | Where-Object { $_.Name -cne 'callset.json' })
        $file.Count | Should -Be 3
        foreach ($one in $file) {
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($one.FullName)) -Depth 50
            $document.provenance | Should -BeExactly 'documented' -Because $one.Name
            $document.note | Should -BeLike '*fixture-verified*' -Because $one.Name
            $document.note | Should -BeLike '*never observed*' -Because $one.Name
        }
    }
}

Describe 'the descriptor of the module (the stage-descriptor contract) and its row in the README' {

    BeforeAll {
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'asr-hybrid-prereqs.json'
        $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        $script:RegistryPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'
        $script:ReadmePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'README.md'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 50
        $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:RegistryPath)) -Depth 50
        Import-Module (Join-Path $script:Lib 'StageProfile.psm1') -ErrorAction Stop
        # A catalog of its own, so that the descriptor is judged alone and a defect of another descriptor cannot fail these tests.
        $script:CatalogRoot = Join-Path $TestDrive 'catalog'
        $folder = Join-Path $script:CatalogRoot 'stage-modules' 'protect'
        [void](New-Item -ItemType Directory -Path $folder -Force)
        Copy-Item -LiteralPath $script:DescriptorPath -Destination (Join-Path $folder 'asr-hybrid-prereqs.json')
        $script:Catalog = @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot)
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'validates against the descriptor schema' {
        Test-Json -Json $script:DescriptorText -Schema ([System.IO.File]::ReadAllText($script:SchemaPath)) | Should -BeTrue
    }

    It 'loads through the framework from a catalog of its own, as the one descriptor of the protect stage' {
        $script:Catalog.Count | Should -Be 1
        $script:Catalog[0].id | Should -BeExactly 'asr-hybrid-prereqs'
        $script:Catalog[0].stage | Should -BeExactly 'protect'
    }

    It 'names its script by a plain file name, and that script is the module that the tests run, in the folder of the stage' {
        $script:Descriptor.implementation.script | Should -BeExactly (Split-Path -Leaf $script:ModulePath)
        (Split-Path -Leaf (Split-Path -Parent $script:ModulePath)) | Should -BeExactly $script:Descriptor.stage
        Test-Path -LiteralPath $script:ModulePath -PathType Leaf | Should -BeTrue
    }

    It 'carries the identity of the module: stage protect, class protection-posture, in development, native, advisory by default' {
        $d = $script:Descriptor
        $d.id | Should -BeExactly 'asr-hybrid-prereqs'
        $d.stage | Should -BeExactly 'protect'
        $d.class | Should -BeExactly 'protection-posture'
        $d.status | Should -BeExactly 'in-development'
        $d.maturity | Should -BeExactly 'ga'
        $d.native | Should -BeTrue
        $d.tier | Should -BeExactly 'P1'
        $d.group | Should -BeExactly 'replication-restore'
        $d.weight | Should -Be 0
        $d.verdictSource | Should -BeExactly 'cloud-side'
        (@($d.appliesTo) -join ',') | Should -BeExactly 'vm-disk'
    }

    It 'has the defaults of the matrix in every CELL type, read from defaults-proposal.json: advisory, never required, and on only where the matrix says on' {
        $byType = $script:Descriptor.defaults.byCellType
        $matrix = Get-ProposedDefaultRow -Id 'asr-hybrid-prereqs'
        (@($byType.PSObject.Properties.Name) | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
        (@($matrix.Keys) | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
        foreach ($property in @($byType.PSObject.Properties)) {
            $property.Value.enabled | Should -Be $matrix[$property.Name].enabled -Because "the matrix says that the module is on: $($matrix[$property.Name].enabled) in $($property.Name)"
            $property.Value.mode | Should -BeExactly 'advisory'
            $property.Value.required | Should -BeFalse
        }
    }

    It 'names the customer-config prerequisite, the custom role at the vault that holds the three reads of the module, no billing and no egress' {
        $d = $script:Descriptor
        @($d.prerequisites).Count | Should -Be 1
        $d.prerequisites[0].id | Should -BeExactly 'customer-config'
        $d.prerequisites[0].kind | Should -BeExactly 'customer-config'
        @($d.identityRoles).Count | Should -Be 1
        $d.identityRoles[0].kind | Should -BeExactly 'custom'
        $d.identityRoles[0].name | Should -BeExactly 'Forge Site Recovery Hybrid Reader'
        $d.identityRoles[0].scope | Should -BeExactly 'vault'
        @($d.identityRoles[0].actions | Sort-Object -CaseSensitive) | Should -Be @('Microsoft.RecoveryServices/vaults/replicationFabrics/read', 'Microsoft.RecoveryServices/vaults/replicationProtectedItems/read', 'Microsoft.RecoveryServices/vaults/replicationRecoveryServicesProviders/read')
        $d.identityRoles[0].reason | Should -BeLike 'provisional until a live run confirms the role design*'
        $d.billing.model | Should -BeExactly 'none'
        $d.billing.unit | Should -BeExactly 'none'
        $d.billing.notes | Should -BeExactly 'reads only'
        @($d.egress).Count | Should -Be 0
        (@($d.docs) -join ',') | Should -BeExactly 'S04'
        @($d.retires).Count | Should -Be 0
    }

    It 'lists the reasons that are not canonical, and only those' {
        $listed = @($script:Descriptor.reasons)
        ($listed | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'item-limit,no-hybrid-source,provider-type-unconfirmed,rbac'
        foreach ($reason in $listed) { @($script:Registry.unavailableReasons) | Should -Not -Contain $reason -Because "$reason is listed because it is not canonical" }
        foreach ($reason in @('timeout', 'customer-config', 'classic-retired')) { @($script:Registry.unavailableReasons) | Should -Contain $reason }
    }

    It 'answers for <Label> a reason that is canonical or listed in the descriptor' -ForEach $script:MatrixCase {
        [void](Install-HybridScenario -Scenario @{ Appliance = $Appliance; Provider = $Provider; ProviderType = $ProviderType; Fabric = $Fabric; Item = $Item })
        $reason = (Invoke-HybridModule).coverage.PSObject.Properties['reason']
        if ($null -ne $reason) { (@($script:Registry.unavailableReasons) + @($script:Descriptor.reasons)) | Should -Contain $reason.Value }
    }

    It 'answers a 403 with a reason that is listed, and the source limit with one that is listed' {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List 'replicationRecoveryServicesProviders' -Status 403
        $rbac = (Invoke-HybridModule).coverage.reason
        [void](Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Item (Get-HybridItem -Kind @('modern')))
        $limit = (Invoke-HybridModule -Option @{ maxItems = 1 }).coverage.reason
        foreach ($reason in @($rbac, $limit)) { @($script:Descriptor.reasons) | Should -Contain $reason }
    }

    It 'closes its option schema and names the four options, with no list of required ones' {
        $schema = $script:Descriptor.options.schema
        $schema.type | Should -BeExactly 'object'
        $schema.additionalProperties | Should -BeFalse
        (@($schema.properties.PSObject.Properties.Name) | Sort-Object -CaseSensitive) -join ',' | Should -BeExactly 'heartbeatStaleMinutes,maxItems,vaultId,versionExpiryWarnDays'
        $schema.PSObject.Properties['required'] | Should -BeNullOrEmpty -Because 'a missing vault is the customer-config answer of the module, which a required option would turn into an error of the profile'
        $schema.properties.vaultId.type | Should -BeExactly 'string'
        $schema.properties.vaultId.minLength | Should -Be 1
    }

    It 'gives <Option> the bounds <Minimum> and <Maximum> and the default <Default>, in the schema and in the defaults' -ForEach @(
        @{ Option = 'heartbeatStaleMinutes'; Minimum = 5; Maximum = 1440; Default = 30 }
        @{ Option = 'versionExpiryWarnDays'; Minimum = 1; Maximum = 365; Default = 30 }
        @{ Option = 'maxItems'; Minimum = 1; Maximum = 500; Default = 100 }
    ) {
        $schema = $script:Descriptor.options.schema.properties.$Option
        $schema.type | Should -BeExactly 'integer'
        $schema.minimum | Should -Be $Minimum
        $schema.maximum | Should -Be $Maximum
        $schema.default | Should -Be $Default
        $script:Descriptor.options.defaults.$Option | Should -Be $Default
        @($script:Descriptor.options.defaults.PSObject.Properties).Count | Should -Be 3
    }

    It 'judges the options of a profile like the module does, with the same bounds: <Label>' -ForEach @(
        @{ Label = 'no option at all'; OptionJson = '{}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'the vault alone'; OptionJson = '{"vaultId":"x"}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'all bounds at their lowest'; OptionJson = '{"heartbeatStaleMinutes":5,"versionExpiryWarnDays":1,"maxItems":1}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'all bounds at their highest'; OptionJson = '{"heartbeatStaleMinutes":1440,"versionExpiryWarnDays":365,"maxItems":500}'; ExpValid = $true; ExpText = '' }
        @{ Label = 'heartbeatStaleMinutes 4'; OptionJson = '{"heartbeatStaleMinutes":4}'; ExpValid = $false; ExpText = "option 'heartbeatStaleMinutes' is invalid" }
        @{ Label = 'heartbeatStaleMinutes 1441'; OptionJson = '{"heartbeatStaleMinutes":1441}'; ExpValid = $false; ExpText = "option 'heartbeatStaleMinutes' is invalid" }
        @{ Label = 'heartbeatStaleMinutes as text'; OptionJson = '{"heartbeatStaleMinutes":"30"}'; ExpValid = $false; ExpText = "option 'heartbeatStaleMinutes' is invalid" }
        @{ Label = 'heartbeatStaleMinutes with a fraction'; OptionJson = '{"heartbeatStaleMinutes":30.5}'; ExpValid = $false; ExpText = "option 'heartbeatStaleMinutes' is invalid" }
        @{ Label = 'heartbeatStaleMinutes null'; OptionJson = '{"heartbeatStaleMinutes":null}'; ExpValid = $false; ExpText = "option 'heartbeatStaleMinutes' is invalid" }
        @{ Label = 'versionExpiryWarnDays 0'; OptionJson = '{"versionExpiryWarnDays":0}'; ExpValid = $false; ExpText = "option 'versionExpiryWarnDays' is invalid" }
        @{ Label = 'versionExpiryWarnDays 366'; OptionJson = '{"versionExpiryWarnDays":366}'; ExpValid = $false; ExpText = "option 'versionExpiryWarnDays' is invalid" }
        @{ Label = 'versionExpiryWarnDays as text'; OptionJson = '{"versionExpiryWarnDays":"30"}'; ExpValid = $false; ExpText = "option 'versionExpiryWarnDays' is invalid" }
        @{ Label = 'versionExpiryWarnDays with a fraction'; OptionJson = '{"versionExpiryWarnDays":1.5}'; ExpValid = $false; ExpText = "option 'versionExpiryWarnDays' is invalid" }
        @{ Label = 'maxItems 0'; OptionJson = '{"maxItems":0}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems 501'; OptionJson = '{"maxItems":501}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems as text'; OptionJson = '{"maxItems":"100"}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems with a fraction'; OptionJson = '{"maxItems":100.5}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'maxItems null'; OptionJson = '{"maxItems":null}'; ExpValid = $false; ExpText = "option 'maxItems' is invalid" }
        @{ Label = 'an empty vaultId'; OptionJson = '{"vaultId":""}'; ExpValid = $false; ExpText = "option 'vaultId' is invalid" }
        @{ Label = 'a vaultId that is a number'; OptionJson = '{"vaultId":7}'; ExpValid = $false; ExpText = "option 'vaultId' is invalid" }
        @{ Label = 'an option that the module does not know'; OptionJson = '{"somethingElse":1}'; ExpValid = $false; ExpText = "unknown option 'somethingElse'" }
    ) {
        $json = '{"spec":{"modules":{"asr-hybrid-prereqs":{"enabled":true,"options":' + $OptionJson + '}}}}'
        $check = Test-StageProfile -Document (ConvertFrom-Json -InputObject $json) -Catalog $script:Catalog
        $check.Valid | Should -Be $ExpValid
        if ($ExpText.Length -gt 0) { ($check.Errors -join '|') | Should -BeLike "*$ExpText*" }
    }

    It 'has its row in the Stage modules table of the README, once, with the stage, id, class, maturity and group of the descriptor' {
        $d = $script:Descriptor
        $expected = '| {0} | {1} | {2} | {3} | {4} |' -f $d.stage, $d.id, $d.class, $d.maturity, $d.group
        $expected | Should -BeExactly '| protect | asr-hybrid-prereqs | protection-posture | ga | replication-restore |'
        if ([System.IO.File]::ReadAllText($script:ReadmePath) -notmatch '(?m)^\| protect \|') {
            Set-ItResult -Skipped -Because 'the catalog README of this repository has no table of the stage modules'
            return
        }
        $line = @([System.IO.File]::ReadAllText($script:ReadmePath) -split '\r?\n')
        @($line | Where-Object { $_ -ceq $expected }).Count | Should -Be 1
        $at = [array]::IndexOf($line, $expected)
        $heading = [array]::IndexOf($line, '## Stage modules')
        $next = [array]::IndexOf($line, '## How to add a module')
        $at | Should -BeGreaterThan $heading
        $at | Should -BeLessThan $next
    }
}

Describe 'a read that fails: each of the four lists on its own' {

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'gives a <Status> on the <List> the coverage unavailable with the reason rbac, one note of what to grant, no scope and no measurement' -ForEach @(
        @{ List = 'replicationRecoveryServicesProviders'; Status = 403 }
        @{ List = 'replicationRecoveryServicesProviders'; Status = 401 }
        @{ List = 'replicationAppliances'; Status = 403 }
        @{ List = 'replicationAppliances'; Status = 401 }
        @{ List = 'replicationProtectedItems'; Status = 403 }
        @{ List = 'replicationProtectedItems'; Status = 401 }
        @{ List = 'replicationFabrics'; Status = 403 }
        @{ List = 'replicationFabrics'; Status = 401 }
    ) {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider @() -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List $List -Status $Status
        $result = Invoke-HybridModule
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'rbac'
        $result.coverage.PSObject.Properties['scope'] | Should -BeNullOrEmpty
        @($result.measurements).Count | Should -Be 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $note = @($result.findings)
        $note.Count | Should -Be 1
        $note[0].id | Should -BeExactly 'rbac'
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'configuration'
        $note[0].remediation | Should -BeLike '*Site Recovery*'
    }

    It 'lets a <Status> on the <List> go to the orchestrator as the typed error <ErrorId>, which it reports as engine-error' -ForEach @(
        @{ List = 'replicationRecoveryServicesProviders'; Status = 404; ErrorId = 'Asr.NotFound' }
        @{ List = 'replicationRecoveryServicesProviders'; Status = 409; ErrorId = 'Asr.Conflict' }
        @{ List = 'replicationRecoveryServicesProviders'; Status = 400; ErrorId = 'Asr.Refused' }
        @{ List = 'replicationRecoveryServicesProviders'; Status = 500; ErrorId = 'Asr.NoResponse' }
        @{ List = 'replicationAppliances'; Status = 404; ErrorId = 'Asr.NotFound' }
        @{ List = 'replicationAppliances'; Status = 429; ErrorId = 'Asr.Refused' }
        @{ List = 'replicationAppliances'; Status = 503; ErrorId = 'Asr.NoResponse' }
        @{ List = 'replicationProtectedItems'; Status = 404; ErrorId = 'Asr.NotFound' }
        @{ List = 'replicationProtectedItems'; Status = 409; ErrorId = 'Asr.Conflict' }
        @{ List = 'replicationProtectedItems'; Status = 500; ErrorId = 'Asr.NoResponse' }
        @{ List = 'replicationFabrics'; Status = 404; ErrorId = 'Asr.NotFound' }
        @{ List = 'replicationFabrics'; Status = 400; ErrorId = 'Asr.Refused' }
        @{ List = 'replicationFabrics'; Status = 502; ErrorId = 'Asr.NoResponse' }
    ) {
        $world = Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List $List -Status $Status
        { Invoke-HybridModule } | Should -Throw -ErrorId $ErrorId
    }

    It 'lets a transport failure with no status go as Asr.NoResponse, on every list' -ForEach @(
        @{ List = 'replicationRecoveryServicesProviders' }
        @{ List = 'replicationAppliances' }
        @{ List = 'replicationProtectedItems' }
        @{ List = 'replicationFabrics' }
    ) {
        $world = Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List $List -Status $null
        { Invoke-HybridModule } | Should -Throw -ErrorId 'Asr.NoResponse'
    }

    It 'lets an answer in a shape that the client refuses go as Asr.Refused' {
        $world = Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern'))
        Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationAppliances$' -Reply { @{ value = 'not a list' } }
        { Invoke-HybridModule } | Should -Throw -ErrorId 'Asr.Refused'
    }

    It 'lets an argument error that is not about the vault go as it is, and any other error with it' -ForEach @(
        @{ Label = 'an argument error about another parameter'; Kind = 'argument' }
        @{ Label = 'an error of no known kind'; Kind = 'invalid' }
    ) {
        if ($Kind -ceq 'argument') { Mock -CommandName Get-AsrRecoveryServicesProvider -MockWith { throw [System.ArgumentException]::new('a parameter of the call is wrong', 'Context') } }
        else { Mock -CommandName Get-AsrRecoveryServicesProvider -MockWith { throw [System.InvalidOperationException]::new('the client failed') } }
        $expected = $(if ($Kind -ceq 'argument') { [System.ArgumentException] } else { [System.InvalidOperationException] })
        { Invoke-HybridModule } | Should -Throw -ExceptionType $expected
    }

    It 'never maps a failure that is not a 401 or 403 to rbac' {
        $world = Install-HybridWorld -Fabric (Get-HybridFabricList -Index @(0)) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List 'replicationAppliances' -Status 404
        $failure = $null
        try { [void](Invoke-HybridModule) } catch { $failure = $_ }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.NotFound'
    }

    It 'stops at the first list that is refused: the lists after it are not read' {
        $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 1) -Provider (Get-HybridProviderList -Count 1) -Item (Get-HybridItem -Kind @('modern'))
        Install-HybridFailure -World $world -List 'replicationRecoveryServicesProviders' -Status 403
        $result = Invoke-HybridModule
        $result.coverage.reason | Should -BeExactly 'rbac'
        $world.Calls.Count | Should -Be 1
    }
}

BeforeDiscovery {
    # The planted violations of the pattern scan: a text for every rule that the scan must flag as that rule, and the texts that it must let through (so that a scan that flags everything proves nothing).
    $script:PlantedViolation = @(
        @{ Rule = 'site-recovery-path'; Text = '$uri = "$vault/replicationProtectedItems"' }
        @{ Rule = 'site-recovery-path'; Text = '$uri = "$vault/replicationAppliances"' }
        @{ Rule = 'site-recovery-path'; Text = '$uri = "$vault/replicationRecoveryServicesProviders"' }
        @{ Rule = 'site-recovery-path'; Text = '$uri = "https://management.azure.com$path"' }
        @{ Rule = 'site-recovery-path'; Text = '$query = "?api-version=2026-07-01"' }
        @{ Rule = 'site-recovery-path'; Text = '$type = "Microsoft.RecoveryServices/vaults"' }
        @{ Rule = 'asr-command'; Text = 'Start-AsrTestFailover -Context $Context -ItemId $id' }
        @{ Rule = 'asr-command'; Text = 'Set-AsrRunTags -Context $Context' }
        @{ Rule = 'asr-command'; Text = 'Wait-AsrJob -Context $Context' }
        @{ Rule = 'asr-command'; Text = 'Get-AsrMigrationItem -Context $Context -VaultId $v' }
        @{ Rule = 'azure-door'; Text = 'Invoke-ScanAzRest -Context $Context -Method GET -Uri $uri' }
        @{ Rule = 'azure-door'; Text = 'Invoke-RestMethod -Uri $uri' }
        @{ Rule = 'azure-door'; Text = 'az rest --url $uri' }
        @{ Rule = 'write-verb'; Text = 'Invoke-Thing -Method POST' }
        @{ Rule = 'write-verb'; Text = '$verb = ''DELETE''' }
        @{ Rule = 'write-verb'; Text = 'Invoke-Thing -Method Patch' }
        @{ Rule = 'write-host'; Text = 'Write-Host "hello"' }
        @{ Rule = 'empty-catch'; Text = 'try { Get-Thing } catch { }' }
        @{ Rule = 'empty-catch'; Text = "try { Get-Thing }`ncatch [System.IO.IOException] {`n    # nothing`n}" }
        @{ Rule = 'direct-clock'; Text = '$now = [datetime]::UtcNow' }
        @{ Rule = 'direct-clock'; Text = '$now = Get-Date' }
        @{ Rule = 'direct-clock'; Text = 'Start-Sleep -Seconds 1' }
        @{ Rule = 'own-measurement'; Text = 'New-StageMeasurement -Name x -Value 1 -Unit s -Source platform' }
        @{ Rule = 'own-measurement'; Text = '$name = ''replication.rpo''' }
        @{ Rule = 'forced-import'; Text = 'Import-Module $path -Force' }
        @{ Rule = 'log-variable'; Text = 'Write-Verbose "reading $($item.Name)"' }
        @{ Rule = 'log-variable'; Text = 'Write-Warning "could not write $file"' }
    )
    $script:CleanText = @(
        @{ Label = 'the clock seam, a reader and a log line of counts'; Text = ('$now = Get-AsrNow; $p = @(Get-AsrRecoveryServicesProvider -Context $Context -VaultId $v)' + "`n" + 'Write-Verbose "the lists name $total sources, $unread of them behind a list that was not read."') }
        @{ Label = 'a catch that says what happened'; Text = 'try { Get-Thing } catch { Write-Warning ''fixed text'' }' }
        @{ Label = 'a date that is made from a given one'; Text = '[datetime]::SpecifyKind($value, [System.DateTimeKind]::Utc)' }
        @{ Label = 'a plain import'; Text = 'Import-Module (Join-Path $libRoot ''x.psm1'')' }
        @{ Label = 'the words of the matrix'; Text = '$state = ''partial''; $reason = ''item-limit''' }
        @{ Label = 'the readers of the client that the module uses'; Text = 'ConvertTo-AsrItemSummary -Item $_; Get-AsrReplicationAppliance -Context $c -VaultId $v; Get-AsrReplicationFabric -Context $c -VaultId $v' }
    )
    $script:ScanRule = @(foreach ($rule in @('site-recovery-path', 'asr-command', 'azure-door', 'write-verb', 'write-host', 'empty-catch', 'direct-clock', 'own-measurement', 'forced-import', 'log-variable')) {
            @{ Rule = $rule; Proof = @($script:PlantedViolation | Where-Object { $_.Rule -ceq $rule }).Count }
        })
}

Describe 'the pattern scan of the module script, with its planted violations' {

    BeforeAll {
        function Find-ModuleScriptViolation {
            # The rows {Rule, Match} that the pattern scan finds in the text of the module script: a path, a host or an api-version of the service, a command of the client other than the readers of the
            # module, a way to the service that is not the client, an HTTP write verb, Write-Host, an empty catch, a read of the clock that is not Get-AsrNow, a measurement that is not the client's, a
            # forced import, and a log line that names anything but a count.
            param([Parameter(Mandatory)][string]$Text)
            $reader = @('Get-AsrRecoveryServicesProvider', 'Get-AsrReplicationFabric', 'Get-AsrReplicationAppliance', 'Get-AsrReplicatedItem', 'ConvertTo-AsrItemSummary', 'Get-AsrNow')
            $counted = @('total', 'unread', 'inspected', 'skipped', 'timedOut', 'state')
            $rule = [ordered]@{
                'site-recovery-path' = '(?i)replication(?:Fabrics|ProtectionContainers|ProtectedItems|MigrationItems|Jobs|Policies|RecoveryPlans|Alerts|Appliances|RecoveryServicesProviders|vCenters)|recoveryPoints|Microsoft\.RecoveryServices|management\.azure\.com|api-version|/subscriptions/'
                'azure-door'         = '(?i)\b(?:Invoke-ScanAzRest|Invoke-RestMethod|Invoke-WebRequest|Start-Process|Invoke-AzRestMethod|Invoke-AzResourceAction)\b|(?<![\w.$-])az\s+[a-z]'
                'write-verb'         = '(?i:-Method\s+[''"]?(?:Post|Put|Patch|Delete)\b)|\b(?:POST|PUT|PATCH|DELETE)\b'
                'write-host'         = '\bWrite-Host\b'
                'empty-catch'        = '(?s)catch\s*(?:\[[^\]]*\]\s*)*\{\s*(?:#[^\r\n]*\s*)*\}'
                'direct-clock'       = '(?i)\[(?:system\.)?datetime(?:offset)?\]::(?:utcnow|now|today)|\bGet-Date\b|\bStart-Sleep\b'
                'own-measurement'    = 'replication\.rpo|\bNew-StageMeasurement\b'
                'forced-import'      = '\bImport-Module\b[^\r\n]*\s-Force\b'
            }
            foreach ($name in $rule.Keys) {
                foreach ($hit in [regex]::Matches($Text, $rule[$name], [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { [pscustomobject]@{ Rule = $name; Match = $hit.Value } }
            }
            foreach ($hit in [regex]::Matches($Text, '\b[A-Za-z]+-Asr[A-Za-z]*\b', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
                if ($hit.Value -cnotin $reader) { [pscustomobject]@{ Rule = 'asr-command'; Match = $hit.Value } }
            }
            foreach ($line in ($Text -split '\r?\n')) {
                $log = [regex]::Match($line, '^\s*(?:Write-Verbose|Write-Warning|Write-Information|Write-Output|Write-Error)\b(?<rest>.*)$', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
                if (-not $log.Success) { continue }
                foreach ($variable in [regex]::Matches($log.Groups['rest'].Value, '\$(?:\(|\{)?(?<name>[A-Za-z_][A-Za-z0-9_]*)', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
                    if ($variable.Groups['name'].Value -cnotin $counted) { [pscustomobject]@{ Rule = 'log-variable'; Match = $variable.Value } }
                }
            }
        }
    }

    It 'finds nothing in the script of the module' {
        $found = @(Find-ModuleScriptViolation -Text ([System.IO.File]::ReadAllText($script:ModulePath)))
        $found.Count | Should -Be 0 -Because (($found | ForEach-Object { $_.Rule + ': ' + $_.Match }) -join '; ')
    }

    It 'flags the rule <Rule> in a text that breaks it: <Text>' -ForEach $script:PlantedViolation {
        @(Find-ModuleScriptViolation -Text $Text | Where-Object { $_.Rule -ceq $Rule }).Count | Should -BeGreaterThan 0
    }

    It 'flags nothing in a text that holds only what the module may hold: <Label>' -ForEach $script:CleanText {
        @(Find-ModuleScriptViolation -Text $Text).Count | Should -Be 0
    }

    It 'has a planted violation for the rule <Rule>, so that the rule has a proof that it can fail' -ForEach $script:ScanRule {
        $Proof | Should -BeGreaterThan 0
    }
}

Describe 'the call set of the module' {

    BeforeAll {
        $script:CallSetPath = Join-Path $script:FixtureRoot 'callset.json'

        function ConvertTo-CallPattern {
            # The path of a recorded call with every name replaced by the placeholder of its segment.
            param([Parameter(Mandatory)][string]$Path)
            $pattern = $Path
            $pattern = [regex]::Replace($pattern, '\A/subscriptions/[0-9A-Fa-f-]{36}', '/subscriptions/{subscriptionId}')
            $pattern = [regex]::Replace($pattern, '/resourceGroups/[^/]+', '/resourceGroups/{resourceGroup}')
            $pattern = [regex]::Replace($pattern, '/vaults/[^/]+', '/vaults/{vault}')
            $pattern = [regex]::Replace($pattern, '/replicationFabrics/[^/]+', '/replicationFabrics/{fabric}')
            $pattern = [regex]::Replace($pattern, '/replicationProtectionContainers/[^/]+', '/replicationProtectionContainers/{container}')
            $pattern = [regex]::Replace($pattern, '/(replicationProtectedItems|replicationMigrationItems)/[^/]+', '/$1/{item}')
            $pattern = [regex]::Replace($pattern, '/replicationJobs/[^/]+', '/replicationJobs/{job}')
            $pattern
        }

        function Get-SortedCallRow {
            # Distinct {method, pathPattern} rows ordered by pathPattern and then method, both ordinal, as the file orders them.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            $keyed = @($Row | ForEach-Object { [pscustomobject]@{ Key = ($_.pathPattern + [string][char]0 + $_.method); Row = $_ } })
            $keys = [string[]]@($keyed | ForEach-Object { $_.Key } | Select-Object -Unique)
            [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
            foreach ($key in $keys) { ($keyed | Where-Object { [string]::Equals($_.Key, $key, [System.StringComparison]::Ordinal) } | Select-Object -First 1).Row }
        }

        function Get-RecordedCallRow {
            param([Parameter(Mandatory)][pscustomobject]$World)
            $rows = @($World.Calls | ForEach-Object { [pscustomobject]@{ method = $_.Method; pathPattern = (ConvertTo-CallPattern -Path $_.Path) } })
            @(Get-SortedCallRow -Row $rows)
        }

        function Find-UnapprovedCall {
            # The rows that are not a read: the module sends no write at all.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            foreach ($row in $Row) { if (-not [string]::Equals([string]$row.method, 'GET', [System.StringComparison]::Ordinal)) { $row } }
        }

        function Invoke-CallSetFlow {
            # Every call that the module can make, in several runs against one world: the fabrics are read when no provider names its site type and left alone when one does, and -Preflight and a bad
            # option make no call.
            $untyped = Get-HybridProviderList -Count 2 -Type '<empty>'
            $world = Install-HybridWorld -Appliance (Get-HybridApplianceList -Count 2) -Provider $untyped -Fabric (Get-HybridFabricList -Index @(0, 1, 2, 3)) -Item (Get-HybridItem -Kind @('classic', 'modern', 'hyperv'))
            [void](Invoke-HybridModule)
            $typed = Get-HybridProviderList -Count 2
            Add-AsrFakeRoute -World $world -Method GET -Pattern '/replicationRecoveryServicesProviders$' -Reply ({ @{ value = $typed } }.GetNewClosure())
            [void](Invoke-HybridModule)
            [void](Invoke-HybridModule -Extra @{ Preflight = $true })
            [void](Invoke-HybridModule -Option @{ heartbeatStaleMinutes = 1 })
            $world
        }

        $script:CallSet = [System.IO.File]::ReadAllText($script:CallSetPath) | ConvertFrom-Json
    }

    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $clock = $script:Clock
        Mock -CommandName Get-AsrNow -MockWith ({ $clock.Now }.GetNewClosure())
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $clock.Now }.GetNewClosure())
    }

    It 'is the call set file: schema version 1, a restore list of four rows, an empty cleanup list, each row a method and a path pattern' {
        @($script:CallSet.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'restore', 'cleanup')
        $script:CallSet.schemaVersion | Should -Be 1
        @($script:CallSet.restore).Count | Should -Be 4
        @($script:CallSet.cleanup).Count | Should -Be 0
        foreach ($row in @($script:CallSet.restore)) { @($row.PSObject.Properties.Name) | Should -Be @('method', 'pathPattern') }
    }

    It 'has rows that are distinct and ordered by path pattern and then method, with no api-version or query and only the placeholders of the call sets' {
        $rows = @($script:CallSet.restore)
        $sorted = @(Get-SortedCallRow -Row $rows)
        $sorted.Count | Should -Be $rows.Count
        @($rows | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($sorted | ForEach-Object { $_.method + ' ' + $_.pathPattern })
        foreach ($row in $rows) {
            $row.pathPattern | Should -Not -Match '[?&=]|api-version'
            $row.pathPattern | Should -Match '\A/subscriptions/\{subscriptionId\}/resourceGroups/\{resourceGroup\}/providers/'
            ($row.pathPattern -replace '\{(?:subscriptionId|resourceGroup|vault|fabric|container|item|job)\}', '') | Should -Not -Match '[{}]'
        }
    }

    It 'names GET only, and the four paths of the lists of a vault' {
        foreach ($row in @($script:CallSet.restore)) { $row.method | Should -BeExactly 'GET' }
        @(Find-UnapprovedCall -Row @($script:CallSet.restore)).Count | Should -Be 0
        $prefix = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/'
        $expected = @('replicationAppliances', 'replicationFabrics', 'replicationProtectedItems', 'replicationRecoveryServicesProviders' | ForEach-Object { $prefix + $_ })
        @($script:CallSet.restore | ForEach-Object { $_.pathPattern }) | Should -Be $expected
    }

    It 'is what the module sends: every call recorded through the mock, normalised, equals the restore list' {
        $world = Invoke-CallSetFlow
        $recorded = @(Get-RecordedCallRow -World $world)
        @($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern })
        @(Find-UnapprovedCall -Row $recorded).Count | Should -Be 0
        $world.Calls.Count | Should -Be 7 -Because 'four lists in the first run, three in the second (no fabrics when a provider names its site type); -Preflight and a bad option make no call'
    }

    It 'never sends a request that carries a query other than the api-version, or any other host than the ARM host' {
        $world = Invoke-CallSetFlow
        foreach ($call in $world.Calls) {
            $call.Query | Should -Match '\Aapi-version=[0-9]{4}-[0-9]{2}-[0-9]{2}\z'
            $call.Uri | Should -BeLike 'https://management.azure.com/subscriptions/*'
        }
    }

    It 'passes exactly Context, Method and Uri to the wrapper, and nothing else' {
        $world = Invoke-CallSetFlow
        foreach ($call in $world.Calls) {
            @($call.BoundKey | Sort-Object) | Should -Be @('Context', 'Method', 'Uri') -Because "$($call.Method) $($call.Path)"
            @($call.Extra).Count | Should -Be 0
        }
    }

    It 'finds a call that the call set must not hold: <Label>' -ForEach @(
        @{ Label = 'a POST'; Method = 'POST'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/replicationFabrics/{fabric}/replicationProtectionContainers/{container}/replicationProtectedItems/{item}/testFailover' }
        @{ Label = 'a PATCH'; Method = 'PATCH'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}' }
        @{ Label = 'a PUT'; Method = 'PUT'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}' }
        @{ Label = 'a DELETE'; Method = 'DELETE'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}' }
    ) {
        @(Find-UnapprovedCall -Row @([pscustomobject]@{ method = $Method; pathPattern = $Path })).Count | Should -Be 1
    }

    It 'fails the comparison when a call is added or changed: a control over the recorded rows' {
        $world = Invoke-CallSetFlow
        $world.Calls.Add([pscustomobject]@{ Method = 'POST'; Path = ((Get-AsrTestId -Kind 'item') + '/plannedFailover'); Uri = ''; Query = ''; Body = $null; UriParameter = $null; Phase = 'restore'; ApiVersion = '' })
        $recorded = @(Get-RecordedCallRow -World $world)
        (@($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n") | Should -Not -BeExactly (@($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n")
        @(Find-UnapprovedCall -Row $recorded).Count | Should -Be 1
    }
}
