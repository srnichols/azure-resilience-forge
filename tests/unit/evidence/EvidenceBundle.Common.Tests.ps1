#Requires -Version 7.4
#Requires -Modules Pester

# the two supporting exports of EvidenceCommon.psm1 that the bundle writer stands on. Get-EvidencePath is the one place that names the run directory, the
# hand-off files, the bundle files and the three detached seal files (typed here). Assert-EvidenceContent is the raw-content guard: a string
# value over 2,048 characters, an artifact over 1 MiB, a bundle over 20 MiB and the six canaries (a PEM private key block, AccountKey=, SharedAccessSignature, a bearer token, a JWT-shaped string,
# client_secret) raise EvidenceContentRejected. Every canary is BUILT AT RUN TIME from fragments, so that no secret-shaped literal is in the file or in a commit (rule 13 of the program).

BeforeDiscovery {
    # name and relative path of every Get-EvidencePath name, in order (the directory that each is relative to is in the comment).
    $script:PathCase = @(
        @{ Name = 'EvidenceDirectory'; Relative = 'evidence' }                           # artifacts folder
        @{ Name = 'WorkDirectory'; Relative = 'evidence/work' }                          # artifacts folder
        @{ Name = 'BundleDirectory'; Relative = 'evidence/bundle' }                      # artifacts folder
        @{ Name = 'RetentionState'; Relative = 'evidence/retention-state.json' }         # artifacts folder
        @{ Name = 'ExportState'; Relative = 'export-state.json' }                        # work directory
        @{ Name = 'ComplianceMapping'; Relative = 'compliance-mapping.json' }            # work directory
        @{ Name = 'OtelSpans'; Relative = 'otel/spans.json' }                            # work directory
        @{ Name = 'ReportFile'; Relative = 'report.html' }                               # work and bundle directory
        @{ Name = 'OscalDirectory'; Relative = 'oscal' }                                 # work and bundle directory
        @{ Name = 'CloudEventsFile'; Relative = 'cloudevents.ndjson' }                   # work and bundle directory
        @{ Name = 'BundleFile'; Relative = 'bundle.json' }                               # bundle directory
        @{ Name = 'ResultsDirectory'; Relative = 'results' }                             # bundle directory
        @{ Name = 'SealDirectory'; Relative = 'seal' }                                   # bundle directory
        @{ Name = 'SignatureFile'; Relative = 'seal/signature.json' }                    # bundle directory
        @{ Name = 'LedgerFile'; Relative = 'seal/ledger.json' }                          # bundle directory
        @{ Name = 'AttestationFile'; Relative = 'seal/attestation.json' }                # bundle directory
    )

    # The six canaries: the reason word and the fragments that make the text (joined at run time).
    $script:CanaryCase = @(
        @{ Reason = 'private-key'; Label = 'a PEM private key block'; Fragment = @('-----BEGIN ', 'PRIVATE KEY-----') }
        @{ Reason = 'private-key'; Label = 'a PEM RSA private key block'; Fragment = @('-----BEGIN RSA ', 'PRIVATE KEY-----') }
        @{ Reason = 'private-key'; Label = 'a PEM encrypted private key block'; Fragment = @('-----BEGIN ENCRYPTED ', 'PRIVATE KEY-----') }
        @{ Reason = 'account-key'; Label = 'a storage connection string with AccountKey='; Fragment = @('DefaultEndpointsProtocol=https;AccountName=synthetic;', 'Account', 'Key=', 'c3ludGhldGlj') }
        @{ Reason = 'account-key'; Label = 'AccountKey in another letter case and with a space'; Fragment = @('account', 'key', ' = c3ludGhldGlj') }
        @{ Reason = 'shared-access-signature'; Label = 'SharedAccessSignature'; Fragment = @('Shared', 'AccessSignature', '=sv=2024-01-01') }
        @{ Reason = 'shared-access-signature'; Label = 'sharedaccesssignature in lower case'; Fragment = @('shared', 'accesssignature') }
        @{ Reason = 'bearer-token'; Label = 'a bearer token'; Fragment = @('Bear', 'er ', ('A' * 20)) }
        @{ Reason = 'bearer-token'; Label = 'a bearer token in lower case'; Fragment = @('bear', 'er ', ('b' * 20), '==') }
        @{ Reason = 'jwt'; Label = 'a JWT-shaped string'; Fragment = @('eyJhbGciOiJIUzI1NiJ9', '.', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', '.', 'c2lnbmF0dXJl') }
        @{ Reason = 'jwt'; Label = 'a JWT-shaped string without a signature'; Fragment = @('eyJhbGciOiJub25lIn0', '.', 'eyJzdWIiOiIxIn0', '.') }
        @{ Reason = 'client-secret'; Label = 'client_secret'; Fragment = @('client', '_secret') }
        @{ Reason = 'client-secret'; Label = 'CLIENT_SECRET in upper case'; Fragment = @('CLIENT', '_SECRET') }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'EvidenceCommon.psm1'
    $script:WasLoaded = [bool](Get-Module -Name EvidenceCommon -All -ErrorAction SilentlyContinue)
    Import-Module $script:ModulePath
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch { return $_ }
        $null
    }

    function Join-Canary {
        param([Parameter(Mandatory)][string[]]$Fragment)
        -join $Fragment
    }
}

AfterAll {
    if (-not $script:WasLoaded) { Remove-Module -Name EvidenceCommon -ErrorAction SilentlyContinue }
}

Describe 'Get-EvidencePath' {
    It 'returns <Relative> for <Name>' -ForEach $script:PathCase {
        (Get-EvidencePath -Name $Name) | Should -BeExactly $Relative
    }

    It 'lists every name with its relative path, in order, when it is called without a name' -ForEach @(@{ Table = $script:PathCase }) {
        $all = Get-EvidencePath
        $all | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        ((@($all.Keys) -join ',')) | Should -BeExactly ((@($Table | ForEach-Object { $_.Name })) -join ',')
        ((@($all.Values) -join ',')) | Should -BeExactly ((@($Table | ForEach-Object { $_.Relative })) -join ',')
    }

    It 'returns a copy: changing the list changes nothing for the next call' -ForEach @(@{ Table = $script:PathCase }) {
        $all = Get-EvidencePath
        $all['BundleFile'] = 'changed.json'
        $all.Remove('SealDirectory')
        (Get-EvidencePath -Name BundleFile) | Should -BeExactly 'bundle.json'
        (Get-EvidencePath).Count | Should -Be $Table.Count
    }

    It 'puts a base directory in front of the relative path with the separator of the platform' {
        $base = Join-Path $TestDrive 'bundle'
        $separator = [System.IO.Path]::DirectorySeparatorChar
        (Get-EvidencePath -Name SignatureFile -BaseDirectory $base) | Should -BeExactly ($base + $separator + 'seal' + $separator + 'signature.json')
        (Get-EvidencePath -Name BundleFile -BaseDirectory $base) | Should -BeExactly ($base + $separator + 'bundle.json')
        (Get-EvidencePath -Name WorkDirectory -BaseDirectory $base) | Should -BeExactly ($base + $separator + 'evidence' + $separator + 'work')
    }

    It 'writes only forward slashes, no leading slash and no dot segment in a relative path' {
        foreach ($relative in @((Get-EvidencePath).Values)) {
            $relative | Should -Not -Match '\\'
            $relative | Should -Not -Match '^/'
            $relative | Should -Not -Match '(^|/)\.\.?(/|$)'
        }
    }

    It 'keeps the three detached seal files in the seal directory and the hand-off files out of it' {
        foreach ($name in 'SignatureFile', 'LedgerFile', 'AttestationFile') { (Get-EvidencePath -Name $name) | Should -BeLike ((Get-EvidencePath -Name SealDirectory) + '/*') }
        foreach ($name in 'ExportState', 'ComplianceMapping', 'RetentionState', 'BundleFile') { (Get-EvidencePath -Name $name) | Should -Not -BeLike ((Get-EvidencePath -Name SealDirectory) + '/*') }
    }

    It 'throws EvidencePathUnknownName for an unknown name, for a name in another letter case and for a base directory without a name' {
        { Get-EvidencePath -Name 'NoSuchName' } | Should -Throw -ErrorId 'EvidencePathUnknownName'
        { Get-EvidencePath -Name 'bundlefile' } | Should -Throw -ErrorId 'EvidencePathUnknownName'
        { Get-EvidencePath -Name '' } | Should -Throw -ErrorId 'EvidencePathUnknownName'
        { Get-EvidencePath -BaseDirectory $TestDrive } | Should -Throw -ErrorId 'EvidencePathUnknownName'
    }
}

Describe 'Assert-EvidenceContent: values' {
    It 'accepts a value that holds no canary and no long string, whatever its shape' {
        { Assert-EvidenceContent -InputObject ([ordered]@{ a = 'x'; b = @(1, 2.5, $null, $true, @{ c = 'y' }); d = [pscustomobject]@{ e = 'z' } }) } | Should -Not -Throw
        { Assert-EvidenceContent -InputObject $null } | Should -Not -Throw
        { Assert-EvidenceContent -InputObject '' } | Should -Not -Throw
        { Assert-EvidenceContent -InputObject @() } | Should -Not -Throw
    }

    It 'rejects <Label> as a string value with the reason <Reason>, and the message holds neither the text nor the key' -ForEach $script:CanaryCase {
        $canary = Join-Canary -Fragment $Fragment
        $thrown = Get-ErrorOf { Assert-EvidenceContent -InputObject @{ finding = @{ title = ('before ' + $canary + ' after') } } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $thrown.Exception.Data['Reason'] | Should -BeExactly $Reason
        $thrown.Exception.Message | Should -Match '/finding/title'
        $thrown.Exception.Message | Should -Not -Match ([regex]::Escape($canary))
    }

    It 'rejects <Label> in a key, in an array element and in a custom object, and in a bare string' -ForEach $script:CanaryCase {
        $canary = Join-Canary -Fragment $Fragment
        { Assert-EvidenceContent -InputObject @{ ($canary) = 1 } } | Should -Throw -ErrorId 'EvidenceContentRejected'
        { Assert-EvidenceContent -InputObject @('fine', @('fine', $canary)) } | Should -Throw -ErrorId 'EvidenceContentRejected'
        { Assert-EvidenceContent -InputObject ([pscustomobject]@{ value = $canary }) } | Should -Throw -ErrorId 'EvidenceContentRejected'
        { Assert-EvidenceContent -InputObject $canary } | Should -Throw -ErrorId 'EvidenceContentRejected'
    }

    It 'accepts words that only look like a canary: a short bearer, a JWT-like word without dots, a key name without an equals sign, a PEM certificate' {
        foreach ($text in @('the bearer of this report', 'Bearer abc', ('eyJhbGciOiJIUzI1NiJ9' + 'notajwt'), 'the account key is rotated', ('-----BEGIN ' + 'CERTIFICATE-----'), 'client secret', 'a shared access policy')) {
            { Assert-EvidenceContent -InputObject $text } | Should -Not -Throw
        }
    }

    It 'accepts a string of 2048 characters and rejects one of 2049 with the reason string-too-long, as a value and as a key' {
        { Assert-EvidenceContent -InputObject @{ a = ('x' * 2048) } } | Should -Not -Throw
        { Assert-EvidenceContent -InputObject @{ ('k' * 2048) = 1 } } | Should -Not -Throw
        $thrown = Get-ErrorOf { Assert-EvidenceContent -InputObject @{ a = @('ok', ('x' * 2049)) } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'string-too-long'
        $thrown.Exception.Message | Should -Match '/a/1'
        $thrown.Exception.Message | Should -Not -Match 'xxxxxxxxxx'
        { Assert-EvidenceContent -InputObject @{ ('k' * 2049) = 1 } } | Should -Throw -ErrorId 'EvidenceContentRejected'
    }

    It 'counts characters, not bytes: 2048 characters of two bytes each are accepted' {
        { Assert-EvidenceContent -InputObject ([string]([char]0xE9) * 2048) } | Should -Not -Throw
    }

    It 'labels a value with -Name in the message, and never a label that is not a plain path' {
        $named = Get-ErrorOf { Assert-EvidenceContent -InputObject @{ a = (Join-Canary -Fragment @('client', '_secret')) } -Name 'run' }
        $named.Exception.Message | Should -Match '^Evidence content rejected \(client-secret\) in run at /a\.$'
        $odd = Get-ErrorOf { Assert-EvidenceContent -InputObject @{ a = (Join-Canary -Fragment @('client', '_secret')) } -Name 'a label; with ''odd'' text' }
        $odd.Exception.Message | Should -Not -Match 'odd'
    }

    It 'names a key in the position only when it is short and plain' {
        $thrown = Get-ErrorOf { Assert-EvidenceContent -InputObject @{ ('odd key ' + ('k' * 70)) = @{ v = (Join-Canary -Fragment @('client', '_secret')) } } }
        $thrown.Exception.Message | Should -Match '/<key>/v'
        $thrown.Exception.Message | Should -Not -Match 'odd key'
    }

    It 'rejects a value nested more than 64 levels deep with the reason depth' {
        $deep = 'x'
        for ($level = 1; $level -le 65; $level++) { $deep = , $deep }
        $thrown = Get-ErrorOf { Assert-EvidenceContent -InputObject $deep }
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'depth'
        $ok = 'x'
        for ($level = 1; $level -le 64; $level++) { $ok = , $ok }
        { Assert-EvidenceContent -InputObject $ok } | Should -Not -Throw
    }
}

Describe 'Assert-EvidenceContent: artifacts' {
    It 'accepts a plain report, a stage result and an NDJSON file' {
        { Assert-EvidenceContent -Name 'report.html' -Bytes $script:Utf8.GetBytes('<html><body>report</body></html>') } | Should -Not -Throw
        { Assert-EvidenceContent -Name 'results/stage-2-restore.json' -Bytes $script:Utf8.GetBytes('{"stage":"restore","findings":[]}') } | Should -Not -Throw
        { Assert-EvidenceContent -Name 'cloudevents.ndjson' -Bytes $script:Utf8.GetBytes("{`"id`":`"1`"}`n{`"id`":`"2`"}`n") } | Should -Not -Throw
        { Assert-EvidenceContent -Name 'oscal/assessment-results.json' -Bytes $script:Utf8.GetBytes('[]') } | Should -Not -Throw
        { Assert-EvidenceContent -Name 'report.html' -Bytes ([byte[]]@()) } | Should -Not -Throw
    }

    It 'rejects <Label> in an HTML report, in a JSON artifact and in a line of an NDJSON file with the reason <Reason>, and the message holds no text' -ForEach $script:CanaryCase {
        $canary = Join-Canary -Fragment $Fragment
        foreach ($case in @(
                @{ Name = 'report.html'; Text = "<html><p>$canary</p></html>" }
                @{ Name = 'results/stage-3.json'; Text = '{"finding":{"title":"' + $canary + '"}}' }
                @{ Name = 'cloudevents.ndjson'; Text = "{`"id`":`"1`"}`n{`"data`":`"$canary`"}`n" }
            )) {
            $thrown = Get-ErrorOf { Assert-EvidenceContent -Name $case.Name -Bytes $script:Utf8.GetBytes($case.Text) }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
            $thrown.Exception.Data['Reason'] | Should -BeExactly $Reason
            $thrown.Exception.Message | Should -Match ([regex]::Escape($case.Name))
            $thrown.Exception.Message | Should -Not -Match ([regex]::Escape($canary))
        }
    }

    It 'rejects an AccountKey that a JSON escape hides from a text scan: the strings of a JSON artifact are checked after they are read' {
        $bytes = $script:Utf8.GetBytes('{"a":"Account' + 'Key\u003dc3ludGhldGlj"}')
        $thrown = Get-ErrorOf { Assert-EvidenceContent -Name 'results/x.json' -Bytes $bytes }
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'account-key'
    }

    It 'rejects a string over 2048 characters inside a JSON artifact and in a line of an NDJSON file, and accepts one of 2048' {
        { Assert-EvidenceContent -Name 'results/x.json' -Bytes $script:Utf8.GetBytes('{"a":"' + ('x' * 2048) + '"}') } | Should -Not -Throw
        $thrown = Get-ErrorOf { Assert-EvidenceContent -Name 'results/x.json' -Bytes $script:Utf8.GetBytes('{"a":["' + ('x' * 2049) + '"]}') }
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'string-too-long'
        $thrown.Exception.Message | Should -Match 'results/x\.json at /a/0'
        { Assert-EvidenceContent -Name 'cloudevents.ndjson' -Bytes $script:Utf8.GetBytes("{`"a`":1}`n{`"a`":`"" + ('x' * 2049) + "`"}`n") } | Should -Throw -ErrorId 'EvidenceContentRejected'
    }

    It 'does not apply the string limit to the text of an HTML report' {
        { Assert-EvidenceContent -Name 'report.html' -Bytes $script:Utf8.GetBytes('<p>' + ('x' * 5000) + '</p>') } | Should -Not -Throw
    }

    It 'accepts an artifact of 1 MiB and rejects one of 1 MiB plus a byte with the reason artifact-too-large' {
        { Assert-EvidenceContent -Name 'report.html' -Bytes ([byte[]]::new(1048576)) } | Should -Not -Throw
        $thrown = Get-ErrorOf { Assert-EvidenceContent -Name 'report.html' -Bytes ([byte[]]::new(1048577)) }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'artifact-too-large'
    }

    It 'rejects bytes that are not UTF-8 text (not-utf8) and a JSON artifact that is not JSON (json-invalid), in an NDJSON line too' {
        (Get-ErrorOf { Assert-EvidenceContent -Name 'report.html' -Bytes ([byte[]]@(0x3C, 0xFF, 0xFE, 0x3E)) }).Exception.Data['Reason'] | Should -BeExactly 'not-utf8'
        (Get-ErrorOf { Assert-EvidenceContent -Name 'results/x.json' -Bytes $script:Utf8.GetBytes('{"a":') }).Exception.Data['Reason'] | Should -BeExactly 'json-invalid'
        $line = Get-ErrorOf { Assert-EvidenceContent -Name 'cloudevents.ndjson' -Bytes $script:Utf8.GetBytes("{`"a`":1}`nnot json`n") }
        $line.Exception.Data['Reason'] | Should -BeExactly 'json-invalid'
        $line.Exception.Message | Should -Match 'line 2'
    }

    It 'reads a JSON artifact that starts with a byte order mark' {
        { Assert-EvidenceContent -Name 'results/x.json' -Bytes ([byte[]]@(0xEF, 0xBB, 0xBF) + $script:Utf8.GetBytes('{"a":1}')) } | Should -Not -Throw
    }

    It 'checks the artifact set with a name and refuses an empty name' {
        { Assert-EvidenceContent -Name '' -Bytes ([byte[]]@(1)) } | Should -Throw
    }
}

Describe 'Assert-EvidenceContent: the bundle' {
    It 'accepts a bundle of 20 MiB and rejects 20 MiB plus a byte with the reason bundle-too-large' {
        { Assert-EvidenceContent -TotalBytes 20971520 } | Should -Not -Throw
        { Assert-EvidenceContent -TotalBytes 0 } | Should -Not -Throw
        $thrown = Get-ErrorOf { Assert-EvidenceContent -TotalBytes 20971521 }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'EvidenceContentRejected'
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'bundle-too-large'
    }

    It 'refuses a negative size and two parameter sets at once' {
        { Assert-EvidenceContent -TotalBytes -1 } | Should -Throw
        { Assert-EvidenceContent -TotalBytes 1 -InputObject 'a' } | Should -Throw
    }
}
