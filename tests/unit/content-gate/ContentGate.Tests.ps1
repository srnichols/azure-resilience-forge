#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

Describe 'Test-ContentGate' {
    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:GateScript = Join-Path $script:RepoRoot 'scripts' 'Test-ContentGate.ps1'

        function Initialize-GateFixture {
            param(
                [Parameter(Mandatory)]
                [hashtable]$File
            )

            $fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('content-gate-' + [guid]::NewGuid().ToString('N'))
            $configFolder = Join-Path $fixtureRoot '.content-gate'
            $null = New-Item -ItemType Directory -Path $configFolder -Force
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot '.content-gate' 'patterns.txt') -Destination $configFolder
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot '.content-gate' 'allowlist.txt') -Destination $configFolder

            foreach ($name in $File.Keys) {
                $fullPath = Join-Path $fixtureRoot $name
                $null = New-Item -ItemType Directory -Path (Split-Path -Parent $fullPath) -Force
                Set-Content -LiteralPath $fullPath -Value $File[$name] -Encoding utf8
            }

            return $fixtureRoot
        }

        function Invoke-Gate {
            param(
                [Parameter(Mandatory)]
                [string]$Root
            )

            return @(& $script:GateScript -Path $Root -AllFiles)
        }

        # Sensitive-looking samples are assembled at runtime so this file passes the gate.
        $script:CorporateEmail = 'someone' + '@' + 'microsoft' + '.com'
        $script:AllowedEmail = 'opencode' + '@' + 'microsoft' + '.com'
        $script:PrivateKeyHeader = '-----BEGIN ' + 'PRIVATE KEY-----'
        $script:TailnetUrl = 'https://host-01.tail' + '0000' + '.ts' + '.net'
        $script:InternalFeedUrl = 'https://contoso-feed' + '.pkgs' + '.visualstudio' + '.com/_packaging/npm/registry/astro/-/astro-1.0.0.tgz'
        $script:FakeGuid = '12345678-1234-1234-1234-' + '123456789abc'
        $script:ZeroGuid = '00000000-0000-0000-0000-' + '000000000000'
    }

    BeforeEach {
        $script:SavedDenyList = $env:CONTENT_GATE_DENYLIST
        $env:CONTENT_GATE_DENYLIST = $null
        $script:Fixture = $null
    }

    AfterEach {
        $env:CONTENT_GATE_DENYLIST = $script:SavedDenyList
        if ($script:Fixture -and (Test-Path -LiteralPath $script:Fixture)) {
            Remove-Item -LiteralPath $script:Fixture -Recurse -Force
        }
    }

    It 'returns no findings for clean content' {
        $script:Fixture = Initialize-GateFixture -File @{
            'docs/clean.md' = 'Deploy a Confidential VM and record drill evidence in Azure Confidential Ledger.'
        }

        (Invoke-Gate -Root $script:Fixture).Count | Should -Be 0
    }

    It 'flags corporate email addresses and masks the value' {
        $script:Fixture = Initialize-GateFixture -File @{
            'src/owner.bicepparam' = "param ownerContact = '$($script:CorporateEmail)'"
        }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'CorporateEmail'
        $findings[0].File | Should -Be 'src/owner.bicepparam'
        $findings[0].Line | Should -Be 1
        $findings[0].Match | Should -Not -Be $script:CorporateEmail
    }

    It 'flags private network hostnames' {
        $script:Fixture = Initialize-GateFixture -File @{ 'scripts/sync.ps1' = "`$baseUrl = '$($script:TailnetUrl)'" }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'TailnetHostname'
    }

    It 'flags internal package feed URLs in lockfiles' {
        $script:Fixture = Initialize-GateFixture -File @{ 'site/package-lock.json' = "`"resolved`": `"$($script:InternalFeedUrl)`"" }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'InternalPackageFeed'
    }

    It 'flags real subscription IDs in resource IDs but allows placeholder IDs' {
        $script:Fixture = Initialize-GateFixture -File @{
            'infra/real.bicepparam'        = "param vmId = '/subscriptions/$($script:FakeGuid)/resourceGroups/rg-demo'"
            'infra/placeholder.bicepparam' = "param vmId = '/subscriptions/$($script:ZeroGuid)/resourceGroups/rg-demo'"
        }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'SubscriptionResourceId'
        $findings[0].File | Should -Be 'infra/real.bicepparam'
    }

    It 'allows the all-zero placeholder GUID with a one-digit counter in every form of a subscription id, and flags any other GUID' {
        $counterGuid = '00000000-0000-0000-0000-' + '000000000002'
        $twoDigitCounterGuid = '00000000-0000-0000-0000-' + '0000000000a2'
        $leadingDigitGuid = '10000000-0000-0000-0000-' + '000000000002'
        $script:Fixture = Initialize-GateFixture -File @{
            'infra/resource-id.bicepparam'   = "param vmId = '/subscriptions/$counterGuid/resourceGroups/rg-demo'"
            'infra/member.bicepparam'        = "param settings = { subscriptionId: '$counterGuid' }"
            'scripts/account.ps1'            = "az account set --subscription $counterGuid"
            'infra/two-digits.bicepparam'    = "param vmId = '/subscriptions/$twoDigitCounterGuid/resourceGroups/rg-demo'"
            'infra/leading-digit.bicepparam' = "param vmId = '/subscriptions/$leadingDigitGuid/resourceGroups/rg-demo'"
        }

        $findings = Invoke-Gate -Root $script:Fixture

        @($findings | ForEach-Object { $_.File } | Sort-Object) | Should -Be @('infra/leading-digit.bicepparam', 'infra/two-digits.bicepparam')
    }

    It 'flags hardcoded tenant IDs' {
        $script:Fixture = Initialize-GateFixture -File @{ 'scripts/env.psm1' = "TenantId = '$($script:FakeGuid)'" }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'SubscriptionOrTenantIdValue'
    }

    It 'flags private key blocks' {
        $script:Fixture = Initialize-GateFixture -File @{ 'certs/cert.txt' = $script:PrivateKeyHeader }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'PrivateKeyBlock'
    }

    It 'redacts matches from the deny-list environment variable' {
        $env:CONTENT_GATE_DENYLIST = "zz-internal-literal`nsecond-literal"
        $script:Fixture = Initialize-GateFixture -File @{ 'infra/main.bicep' = '// target: zz-internal-literal' }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'PrivateDenyList'
        $findings[0].Match | Should -Be '[redacted]'
    }

    It 'reads the local deny-list file without scanning the configuration folder' {
        $script:Fixture = Initialize-GateFixture -File @{ 'README.md' = 'Owner alias: zz-test-alias' }
        Set-Content -LiteralPath (Join-Path $script:Fixture '.content-gate' 'local-denylist.txt') -Value 'zz-test-alias'

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].File | Should -Be 'README.md'
        $findings[0].Rule | Should -Be 'PrivateDenyList'
    }

    It 'matches deny-list literals as whole words only' {
        $env:CONTENT_GATE_DENYLIST = 'zz'
        $script:Fixture = Initialize-GateFixture -File @{ 'docs/words.md' = 'The puzzzle buzzword is not a match.' }

        (Invoke-Gate -Root $script:Fixture).Count | Should -Be 0
    }

    It 'matches deny-list literals prefixed with ~ inside identifiers' {
        $env:CONTENT_GATE_DENYLIST = "~zzbrand`nzzword"
        $script:Fixture = Initialize-GateFixture -File @{
            'src/tables.json' = '"name": "ZzBrandBackupStatus_CL", "other": "PrefixZzwordSuffix"'
        }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'PrivateDenyList'
        $findings[0].Match | Should -Be '[redacted]'
    }

    It 'flags deny-list literals hidden in base64 data URIs' {
        $env:CONTENT_GATE_DENYLIST = 'zz-embedded-brand'
        $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("<svg>`n  <text>zz-embedded-brand</text>`n</svg>"))
        $script:Fixture = Initialize-GateFixture -File @{
            'docs/diagram.svg' = "<svg>`n<image href=`"data:image/svg+xml;base64,$payload`"/>`n</svg>"
        }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].File | Should -Be 'docs/diagram.svg'
        $findings[0].Line | Should -Be 2
        $findings[0].Rule | Should -Be 'PrivateDenyList (embedded)'
        $findings[0].Match | Should -Be '[redacted]'
    }

    It 'ignores clean, binary, and malformed base64 data URIs' {
        $env:CONTENT_GATE_DENYLIST = 'zz-embedded-brand'
        $clean = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('<svg><text>Azure</text></svg>'))
        $binary = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('zz-embedded-brand'))
        $script:Fixture = Initialize-GateFixture -File @{
            'docs/diagram.svg' = "<image href=`"data:image/svg+xml;base64,$clean`"/><image href=`"data:image/png;base64,$binary`"/><image href=`"data:image/svg+xml;base64,abc`"/>"
        }

        (Invoke-Gate -Root $script:Fixture).Count | Should -Be 0
    }

    It 'honors the allow-list' {
        $script:Fixture = Initialize-GateFixture -File @{ 'CODE_OF_CONDUCT.md' = "Contact $($script:AllowedEmail) with questions." }

        (Invoke-Gate -Root $script:Fixture).Count | Should -Be 0
    }

    It 'allows a deny-list match inside a token on the token allow-list but still reports the literal on its own' {
        $env:CONTENT_GATE_DENYLIST = "~zzprotect`nzzbrand"
        $script:Fixture = Initialize-GateFixture -File @{
            'src/keys.cs' = "builder.AddZzProtection();`nvar product = `"ZzProtect`";`nAddZzProtection(); ZzProtect();`nZzProtectionOptions zzbrand"
        }
        Add-Content -LiteralPath (Join-Path $script:Fixture '.content-gate' 'allowlist.txt') -Value 'token:[\w.-]*zzprotection[\w.-]*'

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 3
        ($findings.Line | Sort-Object) | Should -Be @(2, 3, 4)
        ($findings.Rule | Sort-Object -Unique) | Should -Be 'PrivateDenyList'
    }

    It 'honors value and token allow-list entries together, whatever the case of the prefix' {
        $env:CONTENT_GATE_DENYLIST = '~zzprotect'
        $script:Fixture = Initialize-GateFixture -File @{
            'docs/notes.md' = "Contact $($script:AllowedEmail) about AddZzProtection."
        }
        Add-Content -LiteralPath (Join-Path $script:Fixture '.content-gate' 'allowlist.txt') -Value 'TOKEN:[\w.-]*zzprotection[\w.-]*'

        (Invoke-Gate -Root $script:Fixture).Count | Should -Be 0
    }

    It 'does not allow a match that only partly overlaps an allowed token' {
        $env:CONTENT_GATE_DENYLIST = '~onfoo'
        $script:Fixture = Initialize-GateFixture -File @{ 'src/overlap.txt' = 'zzprotectionfoo' }
        Add-Content -LiteralPath (Join-Path $script:Fixture '.content-gate' 'allowlist.txt') -Value 'token:zzprotection'

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'PrivateDenyList'
    }

    It 'blocks unscannable document formats' {
        $script:Fixture = Initialize-GateFixture -File @{ 'docs/briefing.docx' = 'placeholder' }

        $findings = Invoke-Gate -Root $script:Fixture

        $findings.Count | Should -Be 1
        $findings[0].Rule | Should -Be 'UnscannableDocument'
    }

    It 'scans another folder using an external configuration folder' {
        $script:Fixture = Initialize-GateFixture -File @{ 'README.md' = 'clean' }
        $external = Join-Path ([System.IO.Path]::GetTempPath()) ('content-gate-source-' + [guid]::NewGuid().ToString('N'))
        try {
            $null = New-Item -ItemType Directory -Path $external -Force
            Set-Content -LiteralPath (Join-Path $external 'owner.bicepparam') -Value "param ownerContact = '$($script:CorporateEmail)'"

            $findings = @(& $script:GateScript -Path $external -AllFiles -ConfigPath (Join-Path $script:Fixture '.content-gate'))

            $findings.Count | Should -Be 1
            $findings[0].Rule | Should -Be 'CorporateEmail'
            $findings[0].File | Should -Be 'owner.bicepparam'
        }
        finally {
            Remove-Item -LiteralPath $external -Recurse -Force
        }
    }

    It 'fails loudly when the pattern file is missing' {
        $script:Fixture = Initialize-GateFixture -File @{ 'README.md' = 'clean' }
        Remove-Item -LiteralPath (Join-Path $script:Fixture '.content-gate' 'patterns.txt')

        { & $script:GateScript -Path $script:Fixture -AllFiles } | Should -Throw '*pattern file not found*'
    }

    It 'passes on this repository' {
        @(& $script:GateScript -Path $script:RepoRoot).Count | Should -Be 0
    }
}
