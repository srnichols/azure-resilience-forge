#Requires -Version 7.4
#Requires -Modules Pester

BeforeDiscovery {
    $script:PinnedName = @(
        'Get-LedgerIdentityCertificate'
        'New-LedgerHttpClient'
        'Invoke-LedgerRequest'
        'Add-LedgerEntry'
        'Wait-LedgerCommit'
        'Get-LedgerReceipt'
        'Find-LedgerEntryByTag'
        'Test-LedgerReceipt'
        'New-LedgerAnchor'
        'Test-LedgerAnchor'
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'LedgerAnchor.psm1'
    $script:PinnedName = @(
        'Get-LedgerIdentityCertificate', 'New-LedgerHttpClient', 'Invoke-LedgerRequest', 'Add-LedgerEntry',
        'Wait-LedgerCommit', 'Get-LedgerReceipt', 'Find-LedgerEntryByTag', 'Test-LedgerReceipt',
        'New-LedgerAnchor', 'Test-LedgerAnchor'
    )
    $script:ExpectedSurface = [ordered]@{
        'Get-LedgerIdentityCertificate' = @(
            'name=Get-LedgerIdentityCertificate'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  IdentityServiceUri:System.Uri:mandatory=False:position=-:pipeline=False'
            '  LedgerName:System.String:mandatory=True:position=-:pipeline=False'
        ) -join "`n"
        'New-LedgerHttpClient' = @(
            'name=New-LedgerHttpClient'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  IdentityCertificatePem:System.String:mandatory=True:position=-:pipeline=False'
            '  LedgerUri:System.Uri:mandatory=True:position=-:pipeline=False'
            '  TimeoutSeconds:System.Int32:mandatory=False:position=-:pipeline=False'
        ) -join "`n"
        'Invoke-LedgerRequest' = @(
            'name=Invoke-LedgerRequest'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Body:System.String:mandatory=False:position=-:pipeline=False'
            '  Client:System.Net.Http.HttpClient:mandatory=True:position=-:pipeline=False'
            '  Method:System.String:mandatory=True:position=-:pipeline=False'
            '  Path:System.String:mandatory=True:position=-:pipeline=False'
            '  Query:System.Collections.Hashtable:mandatory=False:position=-:pipeline=False'
        ) -join "`n"
        'Add-LedgerEntry' = @(
            'name=Add-LedgerEntry'
            'shouldProcess=True'
            'set=__AllParameterSets default=False'
            '  Client:System.Net.Http.HttpClient:mandatory=True:position=-:pipeline=False'
            '  CollectionId:System.String:mandatory=True:position=-:pipeline=False'
            '  Contents:System.Object:mandatory=True:position=-:pipeline=False'
            '  Tags:System.String[]:mandatory=False:position=-:pipeline=False'
        ) -join "`n"
        'Wait-LedgerCommit' = @(
            'name=Wait-LedgerCommit'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Client:System.Net.Http.HttpClient:mandatory=True:position=-:pipeline=False'
            '  TimeoutSeconds:System.Int32:mandatory=False:position=-:pipeline=False'
            '  TransactionId:System.String:mandatory=True:position=-:pipeline=False'
        ) -join "`n"
        'Get-LedgerReceipt' = @(
            'name=Get-LedgerReceipt'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Client:System.Net.Http.HttpClient:mandatory=True:position=-:pipeline=False'
            '  TimeoutSeconds:System.Int32:mandatory=False:position=-:pipeline=False'
            '  TransactionId:System.String:mandatory=True:position=-:pipeline=False'
        ) -join "`n"
        'Find-LedgerEntryByTag' = @(
            'name=Find-LedgerEntryByTag'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Client:System.Net.Http.HttpClient:mandatory=True:position=-:pipeline=False'
            '  CollectionId:System.String:mandatory=False:position=-:pipeline=False'
            '  First:System.Int32:mandatory=False:position=-:pipeline=False'
            '  Tag:System.String:mandatory=True:position=-:pipeline=False'
        ) -join "`n"
        'Test-LedgerReceipt' = @(
            'name=Test-LedgerReceipt'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  ExpectedCollectionId:System.String:mandatory=False:position=-:pipeline=False'
            '  ExpectedContents:System.Object:mandatory=False:position=-:pipeline=False'
            '  Receipt:System.Object:mandatory=True:position=-:pipeline=False'
            '  ServiceCertificatePem:System.String:mandatory=True:position=-:pipeline=False'
        ) -join "`n"
        'New-LedgerAnchor' = @(
            'name=New-LedgerAnchor'
            'shouldProcess=True'
            'set=__AllParameterSets default=False'
            '  BundleDir:System.String:mandatory=True:position=-:pipeline=False'
            '  Client:System.Net.Http.HttpClient:mandatory=True:position=-:pipeline=False'
            '  CollectionId:System.String:mandatory=True:position=-:pipeline=False'
            '  ServiceCertificatePem:System.String:mandatory=True:position=-:pipeline=False'
            '  SettleSeconds:System.Int32:mandatory=False:position=-:pipeline=False'
            '  TimeoutSeconds:System.Int32:mandatory=False:position=-:pipeline=False'
        ) -join "`n"
        'Test-LedgerAnchor' = @(
            'name=Test-LedgerAnchor'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  BundleDir:System.String:mandatory=True:position=-:pipeline=False'
            '  ServiceCertificatePem:System.String:mandatory=False:position=-:pipeline=False'
        ) -join "`n"
    }

    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    Import-Module $script:ModulePath -ErrorAction Stop
}

AfterAll {
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'the pinned export surface of LedgerAnchor.psm1' {
    It 'exports exactly the ten pinned names' {
        $actual = @(Get-Command -Module LedgerAnchor | Where-Object { $_.CommandType -eq 'Function' } | ForEach-Object { $_.Name })
        [System.Array]::Sort($actual, [System.StringComparer]::Ordinal)
        $expected = [string[]]@($script:PinnedName)
        [System.Array]::Sort($expected, [System.StringComparer]::Ordinal)
        ($actual -join ',') | Should -BeExactly ($expected -join ',')
    }

    It 'has the pinned surface of <_>' -ForEach $script:PinnedName {
        (Get-EvidenceSurfaceText -Command (Get-Command $_ -Module LedgerAnchor)) |
            Should -BeExactly $script:ExpectedSurface[$_]
    }

    It 'does not export the access-token or tag helper' {
        @(Get-Command -Module LedgerAnchor | Where-Object { $_.Name -in @('Get-LedgerAccessToken', 'Get-LedgerAnchorTag') }).Count |
            Should -Be 0
    }
}

Describe 'the pinned ledger client constants and definitions' {
    It 'defines the stable API version and audience exactly once each' {
        $source = [System.IO.File]::ReadAllText($script:ModulePath)
        @([regex]::Matches($source, '2026-02-23')).Count | Should -Be 1
        @([regex]::Matches($source, [regex]::Escape('https://confidential-ledger.azure.com'))).Count | Should -Be 1
    }

    It 'uses no preview API version or disallowed HTTP write verb' {
        $source = [System.IO.File]::ReadAllText($script:ModulePath)
        $source | Should -Not -Match '(?i)202[0-9]-[0-9]{2}-[0-9]{2}-preview'
        $source | Should -Not -Match '["''](?:PUT|DELETE|PATCH)["'']'
    }

    It 'defines each pinned name in LedgerAnchor.psm1 and nowhere else under lib' {
        $found = @(Get-PinnedNameDefinition -Directory $script:LibDir -Name $script:PinnedName)
        $wrongOwner = @($found | Where-Object { $_.File -cne 'LedgerAnchor.psm1' })
        $wrongOwner.Count | Should -Be 0
        $found.Count | Should -Be $script:PinnedName.Count
    }

    It 'has no -NoTags parameter on New-LedgerAnchor' {
        (Get-Command New-LedgerAnchor -Module LedgerAnchor).Parameters.ContainsKey('NoTags') |
            Should -BeFalse
    }
}
