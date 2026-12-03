#Requires -Version 7.4
#Requires -Modules Pester

# Part 1 of 2: the canonical JSON, the one hash recipe and the date-safe reader of EvidenceCommon.psm1, typed here and never from the code
# under test. The nine shared golden vectors are in tests/evidence/fixtures/canonical-json/golden-vectors.json; this file pins their ids, byte counts and digests again, so that the
# fixture and the code cannot be changed together. Byte exactness is tested on bytes: byte arrays are compared as joined lower-case hex with -BeExactly (Should -Be on two arrays ignores letter case) and the
# expectations are built at run time with an explicit UTF8Encoding($false). Part 2 (the export surface against the pinned signatures, the rule that no other module defines the pinned names and the rules of the
# help of ConvertTo-CanonicalJson) is in EvidenceCommon.Surface.Tests.ps1; Get-EvidencePath and Assert-EvidenceContent are tested in EvidenceBundle.Common.Tests.ps1.

BeforeDiscovery {
    # id and byte count of the vectors, in the order of the contract.
    $script:VectorCase = @(
        @{ Id = 'G1'; ByteCount = 124 }
        @{ Id = 'G2'; ByteCount = 31 }
        @{ Id = 'G3a'; ByteCount = 70 }
        @{ Id = 'G3b'; ByteCount = 81 }
        @{ Id = 'G3'; ByteCount = 381 }
        @{ Id = 'G4'; ByteCount = 1084 }
        @{ Id = 'S1'; ByteCount = 16 }
        @{ Id = 'E1'; ByteCount = 130 }
        @{ Id = 'N1'; ByteCount = 77 }
    )

    # The vectors whose input has two keys or more at the top level: the fixture writes them in another order than the canonical one (G3b has one key: its nested objects are reordered).
    $script:ObjectVectorId = @('G1', 'G3a', 'G3', 'G4', 'E1', 'N1') | ForEach-Object { @{ Id = $_ } }

    # One code unit and the text that the canonical form writes for it (typed here).
    $script:EscapeCase = @(
        @{ Label = 'a quote'; Code = 0x22; Expected = '\"' }
        @{ Label = 'a backslash'; Code = 0x5C; Expected = '\\' }
        @{ Label = 'U+0000'; Code = 0x00; Expected = '\u0000' }
        @{ Label = 'U+0001'; Code = 0x01; Expected = '\u0001' }
        @{ Label = 'a backspace'; Code = 0x08; Expected = '\u0008' }
        @{ Label = 'a tab'; Code = 0x09; Expected = '\u0009' }
        @{ Label = 'a line feed'; Code = 0x0A; Expected = '\u000a' }
        @{ Label = 'a form feed'; Code = 0x0C; Expected = '\u000c' }
        @{ Label = 'a carriage return'; Code = 0x0D; Expected = '\u000d' }
        @{ Label = 'U+001F'; Code = 0x1F; Expected = '\u001f' }
        @{ Label = 'a space (the first character that is written as it is)'; Code = 0x20; Expected = ' ' }
        @{ Label = 'a slash (never escaped)'; Code = 0x2F; Expected = '/' }
        @{ Label = 'a tilde (the last ASCII character that is written as it is)'; Code = 0x7E; Expected = '~' }
        @{ Label = 'U+007F'; Code = 0x7F; Expected = '\u007f' }
        @{ Label = 'U+0080'; Code = 0x80; Expected = '\u0080' }
        @{ Label = 'e with an acute accent'; Code = 0xE9; Expected = '\u00e9' }
        @{ Label = 'U+00AB (hex letters are lower case)'; Code = 0xAB; Expected = '\u00ab' }
        @{ Label = 'U+00FF'; Code = 0xFF; Expected = '\u00ff' }
        @{ Label = 'U+2028'; Code = 0x2028; Expected = '\u2028' }
        @{ Label = 'U+FEFF (a byte order mark inside a string)'; Code = 0xFEFF; Expected = '\ufeff' }
        @{ Label = 'U+FFFF'; Code = 0xFFFF; Expected = '\uffff' }
        @{ Label = 'a lone high surrogate'; Code = 0xD800; Expected = '\ud800' }
        @{ Label = 'a lone low surrogate'; Code = 0xDC00; Expected = '\udc00' }
    )

    # A number made from its text (PowerShell converts invariantly) and the text that the contract writes.
    $script:NumberCase = @(
        @{ Label = 'a byte'; Type = 'System.Byte'; Text = '255'; Expected = '255' }
        @{ Label = 'an sbyte'; Type = 'System.SByte'; Text = '-128'; Expected = '-128' }
        @{ Label = 'an int16'; Type = 'System.Int16'; Text = '-32768'; Expected = '-32768' }
        @{ Label = 'a uint16'; Type = 'System.UInt16'; Text = '65535'; Expected = '65535' }
        @{ Label = 'an int32'; Type = 'System.Int32'; Text = '-2147483648'; Expected = '-2147483648' }
        @{ Label = 'a uint32'; Type = 'System.UInt32'; Text = '4294967295'; Expected = '4294967295' }
        @{ Label = 'an int64 beyond 2^53'; Type = 'System.Int64'; Text = '9007199254740993'; Expected = '9007199254740993' }
        @{ Label = 'the smallest int64'; Type = 'System.Int64'; Text = '-9223372036854775808'; Expected = '-9223372036854775808' }
        @{ Label = 'the largest uint64'; Type = 'System.UInt64'; Text = '18446744073709551615'; Expected = '18446744073709551615' }
        @{ Label = 'a BigInteger beyond every integer type'; Type = 'System.Numerics.BigInteger'; Text = '123456789012345678901234567890'; Expected = '123456789012345678901234567890' }
        @{ Label = 'a negative BigInteger'; Type = 'System.Numerics.BigInteger'; Text = '-123456789012345678901234567890'; Expected = '-123456789012345678901234567890' }
        @{ Label = 'a double with a fraction'; Type = 'System.Double'; Text = '91.2'; Expected = '91.2' }
        @{ Label = 'a double of four decimals'; Type = 'System.Double'; Text = '0.5667'; Expected = '0.5667' }
        @{ Label = 'an integral double (written without a fraction)'; Type = 'System.Double'; Text = '100'; Expected = '100' }
        @{ Label = 'a negative double'; Type = 'System.Double'; Text = '-1.5'; Expected = '-1.5' }
        @{ Label = 'a double that is not exact in binary'; Type = 'System.Double'; Text = '0.30000000000000004'; Expected = '0.30000000000000004' }
        @{ Label = 'a large double (the round-trip form has an exponent)'; Type = 'System.Double'; Text = '1E+20'; Expected = '1E+20' }
        @{ Label = 'a small double (the round-trip form has an exponent)'; Type = 'System.Double'; Text = '1E-07'; Expected = '1E-07' }
        @{ Label = 'the largest double'; Type = 'System.Double'; Text = '1.7976931348623157E+308'; Expected = '1.7976931348623157E+308' }
        @{ Label = 'the smallest positive double'; Type = 'System.Double'; Text = '5E-324'; Expected = '5E-324' }
        @{ Label = 'a single (converted to a double first)'; Type = 'System.Single'; Text = '0.1'; Expected = '0.10000000149011612' }
        @{ Label = 'a single that is whole'; Type = 'System.Single'; Text = '3'; Expected = '3' }
        @{ Label = 'a decimal (converted to a double first)'; Type = 'System.Decimal'; Text = '0.1'; Expected = '0.1' }
        @{ Label = 'a decimal with a trailing zero'; Type = 'System.Decimal'; Text = '1.10'; Expected = '1.1' }
        @{ Label = 'a whole decimal'; Type = 'System.Decimal'; Text = '12'; Expected = '12' }
    )

    # A set of keys in the order that the contract writes them: ordinal, by UTF-16 code unit. A culture sort puts them in another order.
    $script:KeyOrderCase = @(
        @{ Label = 'digits, upper case, an underscore, lower case and a letter with an accent'; KeyList = @('a', 'B', '_', ([string][char]0xE9), '1', 'Z'); Expected = @('1', 'B', 'Z', '_', 'a', '\u00e9') }
        @{ Label = 'upper case before lower case'; KeyList = @('b', 'a', 'B', 'A'); Expected = @('A', 'B', 'a', 'b') }
        @{ Label = 'a shorter key before a longer one that starts with it'; KeyList = @('ab', 'a', 'abc', 'aB'); Expected = @('a', 'aB', 'ab', 'abc') }
        @{ Label = 'an astral key (two surrogates, D83D) before a full-width tilde (FF5E): by code unit and not by code point'; KeyList = @(([string][char]0xFF5E), ([char]::ConvertFromUtf32(0x1F600))); Expected = @('\ud83d\ude00', '\uff5e') }
        @{ Label = 'an empty key first'; KeyList = @('a', ''); Expected = @('', 'a') }
    )

    # Values that have no canonical form: a type and the text that makes a value of it.
    $script:UnsupportedCase = @(
        @{ Label = 'a datetime'; Type = 'System.DateTime'; Text = '2026-10-20T10:00:00Z' }
        @{ Label = 'a datetimeoffset'; Type = 'System.DateTimeOffset'; Text = '2026-10-20T10:00:00+00:00' }
        @{ Label = 'a timespan'; Type = 'System.TimeSpan'; Text = '01:02:03' }
        @{ Label = 'a guid'; Type = 'System.Guid'; Text = '3f2504e0-4f89-11d3-9a0c-0305e82c3301' }
        @{ Label = 'a uri'; Type = 'System.Uri'; Text = 'https://example.invalid/x' }
        @{ Label = 'a char'; Type = 'System.Char'; Text = 'Q' }
        @{ Label = 'a version'; Type = 'System.Version'; Text = '1.2.3' }
        @{ Label = 'an enum'; Type = 'System.DayOfWeek'; Text = 'Monday' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'EvidenceCommon.psm1'
    $script:VectorPath = Join-Path $script:RepoRoot 'tests' 'evidence' 'fixtures' 'canonical-json' 'golden-vectors.json'
    # Recorded before the import: AfterAll removes the module only when this file was the one that loaded it.
    $script:WasLoaded = [bool](Get-Module -Name EvidenceCommon -All -ErrorAction SilentlyContinue)
    Import-Module $script:ModulePath

    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    # The pinned digests, typed here again.
    $script:PlanDigest = @{
        G1  = '0e04a7d468b997e580fa543f15f65633b7c74b8033a758abc2d762fb40df9475'
        G2  = '5ed378f0c2d4201c6b91d023198955226e9ee3d8d061a067fb88060c96342317'
        G3a = '430a05700b7457e20e5c81b7c51d5893d10682f21122821503ffbce64938fbea'
        G3b = 'd9b8075b2fba0daa743eddcdb106a85e7bd1a39a0e976a4852197f4d353d65e0'
        G3  = 'f20948daef91c8d53a168c2d57577e4d916175c8a3b26450ea464539ba724ca1'
        G4  = '74fe005384fedd4d3a22a809a0a4f54b5e16dd3eda4d4d02775691e563bcd107'
        S1  = '8f556012475a6846abe700b3c9247e3edd2168a87b739c3d003e0d3a60076857'
        E1  = '833a49754533b399e0d7e5288447ef2df850c91f90b52b6f2f77f5303bc6e82d'
        N1  = 'fb780daff9148587ad9ecaddda40a740542103a73d54252022c7ac5700af9385'
    }
    $script:AbcDigest = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    $script:EmptyDigest = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'

    $entries = Read-EvidenceJson -Path $script:VectorPath
    $script:Vector = @{}
    foreach ($entry in $entries) { $script:Vector[[string]$entry['id']] = $entry }
    $script:VectorOrder = @($entries | ForEach-Object { [string]$_['id'] })

    function Get-HexText {
        param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
        [System.Convert]::ToHexString($Bytes).ToLowerInvariant()
    }

    # A SHA-256 that does not use the module under test.
    function Get-PlainSha256 {
        param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
        [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    }

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch { return $_ }
        $null
    }

    function Get-TypedValue {
        param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Text)
        # PowerShell converts a string to a BigInteger through a double, so the digits are parsed here.
        if ([string]::Equals($Type, 'System.Numerics.BigInteger', [System.StringComparison]::Ordinal)) { return [System.Numerics.BigInteger]::Parse($Text, [System.Globalization.CultureInfo]::InvariantCulture) }
        [System.Management.Automation.LanguagePrimitives]::ConvertTo($Text, [type]$Type)
    }
}

AfterAll {
    if (-not $script:WasLoaded) { Remove-Module -Name EvidenceCommon -ErrorAction SilentlyContinue }
}

Describe 'Test-Json enforces JSON Schema 2020-12 on this pwsh (the probe that replaces the manifest read)' {
    It 'refuses a document that prefixItems forbids and accepts one that it allows: a schema that Test-Json cannot read would answer true for both' {
        $schema = '{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"array","prefixItems":[{"type":"integer"}]}'
        (Test-Json -Json '["x"]' -Schema $schema -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json '[1]' -Schema $schema -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'refuses a schema that is not JSON Schema: the probe can fail' {
        $notSchema = '{"type":"array","prefixItems":[{"type":"integer"}],"minItems":"x"}'
        { Test-Json -Json '[1]' -Schema $notSchema -ErrorAction Stop } | Should -Throw
    }
}

Describe 'the shared golden vectors: the fixture' {
    It 'holds exactly the nine pinned entries, in order, with the members id, description, input, canonicalJson and sha256' {
        ($script:VectorOrder -join ',') | Should -BeExactly 'G1,G2,G3a,G3b,G3,G4,S1,E1,N1'
        foreach ($id in $script:VectorOrder) {
            ((@($script:Vector[$id].Keys)) -join ',') | Should -BeExactly 'id,description,input,canonicalJson,sha256'
        }
    }

    It 'holds the pinned digest for <Id>' -ForEach $script:VectorCase {
        $script:Vector[$Id]['sha256'] | Should -BeExactly $script:PlanDigest[$Id]
    }

    It 'holds a canonical text for <Id> that has <ByteCount> UTF-8 bytes and hashes to its digest with a plain SHA-256' -ForEach $script:VectorCase {
        $textBytes = $script:Utf8.GetBytes([string]$script:Vector[$Id]['canonicalJson'])
        $textBytes.Length | Should -Be $ByteCount
        (Get-PlainSha256 -Bytes $textBytes) | Should -BeExactly $script:PlanDigest[$Id]
    }

    It 'writes the input of <Id> with its keys in another order than the canonical order' -ForEach $script:ObjectVectorId {
        $keys = [string[]]@($script:Vector[$Id]['input'].Keys)
        $sorted = [string[]]@($keys)
        [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
        ($keys -join ',') | Should -Not -BeExactly ($sorted -join ',')
    }

    It 'keeps the tokens -0.0 and 100.0 of N1 as doubles when the fixture is read through Read-EvidenceJson' {
        $vectorInput = $script:Vector['N1']['input']
        $vectorInput['zero'] | Should -BeOfType ([double])
        [double]::IsNegative($vectorInput['zero']) | Should -BeTrue
        $vectorInput['whole'] | Should -BeOfType ([double])
        $vectorInput['count'] | Should -BeOfType ([long])
        $vectorInput['count'] | Should -Be 9007199254740993
    }
}

Describe 'the shared golden vectors: the code' {
    It 'ConvertTo-CanonicalJson writes the canonical text of <Id>' -ForEach $script:VectorCase {
        (ConvertTo-CanonicalJson -InputObject $script:Vector[$Id]['input']) | Should -BeExactly $script:Vector[$Id]['canonicalJson']
    }

    It 'ConvertTo-CanonicalJson -AsBytes writes the <ByteCount> bytes of <Id>, equal to the UTF-8 bytes of its canonical text' -ForEach $script:VectorCase {
        $written = ConvertTo-CanonicalJson -InputObject $script:Vector[$Id]['input'] -AsBytes
        $written.Length | Should -Be $ByteCount
        (Get-HexText -Bytes $written) | Should -BeExactly (Get-HexText -Bytes $script:Utf8.GetBytes([string]$script:Vector[$Id]['canonicalJson']))
    }

    It 'Get-EvidenceHash -InputObject gives the digest of <Id>' -ForEach $script:VectorCase {
        (Get-EvidenceHash -InputObject $script:Vector[$Id]['input']) | Should -BeExactly $script:PlanDigest[$Id]
    }

    It 'Get-EvidenceHash -Bytes of the canonical bytes gives the digest of <Id>' -ForEach $script:VectorCase {
        $bytes = ConvertTo-CanonicalJson -InputObject $script:Vector[$Id]['input'] -AsBytes
        (Get-EvidenceHash -Bytes $bytes) | Should -BeExactly $script:PlanDigest[$Id]
    }

    It 'Get-EvidenceHash -Path of a file that holds the canonical bytes gives the digest of <Id>' -ForEach $script:VectorCase {
        $file = Join-Path $TestDrive "vector-$Id.json"
        [System.IO.File]::WriteAllBytes($file, (ConvertTo-CanonicalJson -InputObject $script:Vector[$Id]['input'] -AsBytes))
        (Get-EvidenceHash -Path $file) | Should -BeExactly $script:PlanDigest[$Id]
    }

    It 'canonicalizes what Read-EvidenceJson reads back from the canonical text of <Id> to the same text' -ForEach $script:VectorCase {
        $text = [string]$script:Vector[$Id]['canonicalJson']
        (ConvertTo-CanonicalJson -InputObject (Read-EvidenceJson -Json $text)) | Should -BeExactly $text
    }

    It 'hashes the incident id as the object @{incidentId = the id} (G2) and its first 16 hex characters are the pinned container suffix' {
        $hash = Get-EvidenceHash -InputObject @{ incidentId = 'synthetic-0001' }
        $hash | Should -BeExactly $script:PlanDigest['G2']
        $hash.Substring(0, 16) | Should -BeExactly '5ed378f0c2d4201c'
    }

    It 'hashes the bare string synthetic-0001 to S1, which differs from G2 and from the SHA-256 of the raw characters' {
        $hash = Get-EvidenceHash -InputObject 'synthetic-0001'
        $hash | Should -BeExactly $script:PlanDigest['S1']
        $hash | Should -Not -BeExactly $script:PlanDigest['G2']
        $hash | Should -Not -BeExactly (Get-PlainSha256 -Bytes $script:Utf8.GetBytes('synthetic-0001'))
    }

    It 'gives another digest for <Id> when the canonical text is passed to -InputObject (the double-canonicalization mistake): it hashes a JSON string' -ForEach @(@{ Id = 'G1' }, @{ Id = 'G3' }, @{ Id = 'G4' }) {
        $text = ConvertTo-CanonicalJson -InputObject $script:Vector[$Id]['input']
        $mistake = Get-EvidenceHash -InputObject $text
        $mistake | Should -Not -BeExactly $script:PlanDigest[$Id]
        $mistake | Should -BeExactly (Get-EvidenceHash -Bytes $script:Utf8.GetBytes((ConvertTo-CanonicalJson -InputObject $text)))
    }

    It 'hashes G4 without approval and evidence differently from G4 with both set to null: an absent member is not null (the one hash recipe)' {
        $without = Read-EvidenceJson -Json ([string]$script:Vector['G4']['canonicalJson'])
        $without.Remove('approval')
        $without.Remove('evidence')
        $withNull = Read-EvidenceJson -Json ([string]$script:Vector['G4']['canonicalJson'])
        $withNull['approval'] = $null
        $withNull['evidence'] = $null
        $first = Get-EvidenceHash -InputObject $without
        $second = Get-EvidenceHash -InputObject $withNull
        $first | Should -Not -BeExactly $second
        $first | Should -Not -BeExactly $script:PlanDigest['G4']
        (ConvertTo-CanonicalJson -InputObject $withNull) | Should -Match '"approval":null'
    }
}

Describe 'ConvertTo-CanonicalJson: strings' {
    It 'writes <Label> as <Expected>' -ForEach $script:EscapeCase {
        (ConvertTo-CanonicalJson -InputObject ('<' + [string][char]$Code + '>')) | Should -BeExactly ('"<' + $Expected + '>"')
    }

    It 'writes a string that holds every UTF-16 code unit from U+0000 to U+FFFF exactly as the rule says' {
        $builder = [System.Text.StringBuilder]::new()
        $expected = [System.Text.StringBuilder]::new()
        [void]$expected.Append('"')
        for ($code = 0; $code -le 0xFFFF; $code++) {
            [void]$builder.Append([char]$code)
            if ($code -eq 0x22) { [void]$expected.Append('\"') }
            elseif ($code -eq 0x5C) { [void]$expected.Append('\\') }
            elseif ($code -ge 0x20 -and $code -le 0x7E) { [void]$expected.Append([char]$code) }
            else { [void]$expected.Append('\u').Append($code.ToString('x4', [System.Globalization.CultureInfo]::InvariantCulture)) }
        }
        [void]$expected.Append('"')
        (ConvertTo-CanonicalJson -InputObject $builder.ToString()) | Should -BeExactly $expected.ToString()
    }

    It 'writes an astral character as two escaped surrogates' {
        (ConvertTo-CanonicalJson -InputObject ([char]::ConvertFromUtf32(0x1F600))) | Should -BeExactly '"\ud83d\ude00"'
    }

    It 'writes an empty string as two quotes and a key that holds a quote or a backslash escaped the same way' {
        (ConvertTo-CanonicalJson -InputObject '') | Should -BeExactly '""'
        (ConvertTo-CanonicalJson -InputObject @{ 'a"b\c' = 1 }) | Should -BeExactly '{"a\"b\\c":1}'
    }

    It 'writes only ASCII, so the bytes of the text are its ASCII bytes' {
        $text = ConvertTo-CanonicalJson -InputObject @{ ([string][char]0xE9) = ([string][char]0x20AC + [char]::ConvertFromUtf32(0x1F600)) }
        $text | Should -BeExactly '{"\u00e9":"\u20ac\ud83d\ude00"}'
        @($text.ToCharArray() | Where-Object { [int]$_ -gt 127 }).Count | Should -Be 0
    }
}

Describe 'ConvertTo-CanonicalJson: numbers' {
    It 'writes <Label> as <Expected>' -ForEach $script:NumberCase {
        $value = Get-TypedValue -Type $Type -Text $Text
        (ConvertTo-CanonicalJson -InputObject $value) | Should -BeExactly $Expected
    }

    It 'writes a negative zero as 0 and keeps 0 as 0' {
        $negative = [double]::Parse('-0', [System.Globalization.CultureInfo]::InvariantCulture)
        [double]::IsNegative($negative) | Should -BeTrue
        (ConvertTo-CanonicalJson -InputObject $negative) | Should -BeExactly '0'
        (ConvertTo-CanonicalJson -InputObject 0.0) | Should -BeExactly '0'
        (ConvertTo-CanonicalJson -InputObject @{ a = $negative }) | Should -BeExactly '{"a":0}'
    }

    It 'writes an integer beyond 2^53 with every digit, as a long and as a double that cannot hold it' {
        (ConvertTo-CanonicalJson -InputObject 9007199254740993L) | Should -BeExactly '9007199254740993'
        (ConvertTo-CanonicalJson -InputObject 9007199254740993.0) | Should -BeExactly '9007199254740992'
    }

    It 'writes the numbers the same under a culture that writes a comma and another minus sign' {
        $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            foreach ($name in @('sv-SE', 'de-DE', 'fi-FI')) {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($name)
                (ConvertTo-CanonicalJson -InputObject @(-5, 5L, -1.5, 0.25, [decimal]-2.5, [System.Numerics.BigInteger]::Parse('-123456789012345678901234567890'))) | Should -BeExactly '[-5,5,-1.5,0.25,-2.5,-123456789012345678901234567890]'
            }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
    }

    It 'throws CanonicalJsonUnsupportedType for NaN, positive and negative infinity (double and single)' -ForEach @(
        @{ Label = 'NaN'; Value = [double]::NaN }
        @{ Label = 'positive infinity'; Value = [double]::PositiveInfinity }
        @{ Label = 'negative infinity'; Value = [double]::NegativeInfinity }
        @{ Label = 'a single NaN'; Value = [single]::NaN }
        @{ Label = 'a single infinity'; Value = [single]::PositiveInfinity }
    ) {
        { ConvertTo-CanonicalJson -InputObject $Value } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
        { ConvertTo-CanonicalJson -InputObject @{ a = @($Value) } } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
    }
}

Describe 'ConvertTo-CanonicalJson: keys, containers and the object model' {
    It 'sorts keys ordinally by UTF-16 code unit: <Label>' -ForEach $script:KeyOrderCase {
        $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $number = 0
        foreach ($key in $KeyList) { $map[$key] = $number++ }
        $text = ConvertTo-CanonicalJson -InputObject $map
        $order = @([regex]::Matches($text, '"((?:[^"\\]|\\.)*)":') | ForEach-Object { $_.Groups[1].Value })
        ($order -join '|') | Should -BeExactly ($Expected -join '|')
    }

    It 'sorts at every depth, in objects inside arrays too' {
        $value = @{ z = @{ y = 1; b = @(@{ q = 1; a = 2 }) }; a = 1 }
        (ConvertTo-CanonicalJson -InputObject $value) | Should -BeExactly '{"a":1,"z":{"b":[{"a":2,"q":1}],"y":1}}'
    }

    It 'gives the same bytes for the same data in any key order' {
        $one = [ordered]@{ a = 1; b = [ordered]@{ x = 1; y = 2 }; c = @(1, 2) }
        $two = [ordered]@{ c = @(1, 2); b = [ordered]@{ y = 2; x = 1 }; a = 1 }
        (Get-HexText -Bytes (ConvertTo-CanonicalJson -InputObject $one -AsBytes)) | Should -BeExactly (Get-HexText -Bytes (ConvertTo-CanonicalJson -InputObject $two -AsBytes))
    }

    It 'keeps the order of an array and does not sort it' {
        (ConvertTo-CanonicalJson -InputObject @(3, 1, 2)) | Should -BeExactly '[3,1,2]'
        (ConvertTo-CanonicalJson -InputObject @('b', 'a', 'c')) | Should -BeExactly '["b","a","c"]'
        (ConvertTo-CanonicalJson -InputObject @(@{ b = 1 }, @{ a = 1 })) | Should -BeExactly '[{"b":1},{"a":1}]'
    }

    It 'keeps null, true, false and every empty container, and drops nothing' {
        (ConvertTo-CanonicalJson -InputObject $null) | Should -BeExactly 'null'
        (ConvertTo-CanonicalJson -InputObject $true) | Should -BeExactly 'true'
        (ConvertTo-CanonicalJson -InputObject $false) | Should -BeExactly 'false'
        (ConvertTo-CanonicalJson -InputObject @{}) | Should -BeExactly '{}'
        (ConvertTo-CanonicalJson -InputObject @()) | Should -BeExactly '[]'
        (ConvertTo-CanonicalJson -InputObject ([ordered]@{ n = $null; e = @{}; a = @(); t = $true; f = $false; s = '' })) | Should -BeExactly '{"a":[],"e":{},"f":false,"n":null,"s":"","t":true}'
        (ConvertTo-CanonicalJson -InputObject @($null, @(), @{})) | Should -BeExactly '[null,[],{}]'
    }

    It 'writes the same text for a plain hashtable, an ordered hashtable, a custom object, a dictionary and a list of the same data' {
        $expected = '{"a":[1,"x",null],"b":{"c":true}}'
        $plain = @{ b = @{ c = $true }; a = @(1, 'x', $null) }
        $ordered = [ordered]@{ b = [ordered]@{ c = $true }; a = [object[]]@(1, 'x', $null) }
        $custom = [pscustomobject]@{ b = [pscustomobject]@{ c = $true }; a = @(1, 'x', $null) }
        $dictionary = [System.Collections.Generic.Dictionary[string, object]]::new()
        $dictionary['b'] = [System.Collections.Generic.Dictionary[string, object]]::new()
        $dictionary['b']['c'] = $true
        $list = [System.Collections.Generic.List[object]]::new()
        $list.Add(1); $list.Add('x'); $list.Add($null)
        $dictionary['a'] = $list
        foreach ($value in @($plain, $ordered, $custom, $dictionary)) { (ConvertTo-CanonicalJson -InputObject $value) | Should -BeExactly $expected }
        (ConvertTo-CanonicalJson -InputObject ([System.Collections.ArrayList]::new(@(1, 2)))) | Should -BeExactly '[1,2]'
        (ConvertTo-CanonicalJson -InputObject ([string[]]@('a', 'b'))) | Should -BeExactly '["a","b"]'
        (ConvertTo-CanonicalJson -InputObject ([int[]]@(1, 2))) | Should -BeExactly '[1,2]'
    }

    It 'writes the properties of a custom object read by ConvertFrom-Json as the same canonical text as its ordered hashtable' {
        $fromJson = '{"b":{"d":1,"c":[1,2]},"a":"x"}' | ConvertFrom-Json
        (ConvertTo-CanonicalJson -InputObject $fromJson) | Should -BeExactly '{"a":"x","b":{"c":[1,2],"d":1}}'
    }

    It 'writes a value that PowerShell wraps in a PSObject as the value itself' {
        $wrapped = [psobject]'text'
        (ConvertTo-CanonicalJson -InputObject $wrapped) | Should -BeExactly '"text"'
        (ConvertTo-CanonicalJson -InputObject @{ a = [psobject]5; b = [psobject]@(1, 2) }) | Should -BeExactly '{"a":5,"b":[1,2]}'
    }

    It 'throws CanonicalJsonUnsupportedType for a key that is not a string, and the message holds no key' {
        $thrown = Get-ErrorOf { ConvertTo-CanonicalJson -InputObject @{ 987654 = 'x' } }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CanonicalJsonUnsupportedType'
        $thrown.Exception.Message | Should -Not -Match '987654'
    }
}

Describe 'ConvertTo-CanonicalJson: the bytes, the parameters and the refused values' {
    It 'returns a string by default and a byte array with -AsBytes' {
        (ConvertTo-CanonicalJson -InputObject @{ a = 1 }) | Should -BeOfType ([string])
        $bytes = ConvertTo-CanonicalJson -InputObject @{ a = 1 } -AsBytes
        , $bytes | Should -BeOfType ([byte[]])
    }

    It 'returns the byte array as one object, also for a value that is one byte long' {
        $one = ConvertTo-CanonicalJson -InputObject 5 -AsBytes
        , $one | Should -BeOfType ([byte[]])
        $one.Length | Should -Be 1
        $one[0] | Should -Be 53
    }

    It 'writes no byte order mark and no trailing newline: the bytes start with the first character and end with the last' {
        $bytes = ConvertTo-CanonicalJson -InputObject @{ a = 'b' } -AsBytes
        (Get-HexText -Bytes $bytes) | Should -BeExactly (Get-HexText -Bytes $script:Utf8.GetBytes('{"a":"b"}'))
        $bytes[0] | Should -Be 0x7B
        $bytes[$bytes.Length - 1] | Should -Be 0x7D
        $text = ConvertTo-CanonicalJson -InputObject @{ a = 'b' }
        $text.EndsWith("`n", [System.StringComparison]::Ordinal) | Should -BeFalse
        $text.EndsWith("`r", [System.StringComparison]::Ordinal) | Should -BeFalse
        $text[0] | Should -Not -Be ([char]0xFEFF)
    }

    It 'writes no whitespace outside strings' {
        $text = ConvertTo-CanonicalJson -InputObject ([ordered]@{ a = @(1, @{ b = 'x y' }); c = @{} })
        $text | Should -BeExactly '{"a":[1,{"b":"x y"}],"c":{}}'
        ($text -replace '"(?:[^"\\]|\\.)*"', '""') | Should -Not -Match '\s'
    }

    It 'takes the value at position 0 and not from the pipeline' {
        (ConvertTo-CanonicalJson @{ a = 1 }) | Should -BeExactly '{"a":1}'
        $attribute = (Get-Command -Name ConvertTo-CanonicalJson).Parameters['InputObject'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] }
        $attribute.Position | Should -Be 0
        $attribute.ValueFromPipeline | Should -BeFalse
        $attribute.ValueFromPipelineByPropertyName | Should -BeFalse
    }

    It 'throws CanonicalJsonUnsupportedType for <Label>, alone and inside a container, and the message holds no value' -ForEach $script:UnsupportedCase {
        $value = Get-TypedValue -Type $Type -Text $Text
        $thrown = Get-ErrorOf { ConvertTo-CanonicalJson -InputObject $value }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'CanonicalJsonUnsupportedType'
        $thrown.Exception.Message | Should -Not -MatchExactly ([regex]::Escape($Text))
        { ConvertTo-CanonicalJson -InputObject @{ a = @(1, $value) } } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
    }

    It 'throws CanonicalJsonUnsupportedType for a datetime read by ConvertFrom-Json from a timestamp (Assumption 23)' {
        $read = '{"at":"2026-10-20T10:00:00Z"}' | ConvertFrom-Json
        $read.at | Should -BeOfType ([datetime])
        { ConvertTo-CanonicalJson -InputObject $read } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
    }

    It 'throws CanonicalJsonUnsupportedType for a byte array, a script block, a hash set and an object that is not a value' {
        { ConvertTo-CanonicalJson -InputObject ([byte[]]@(1, 2)) } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
        { ConvertTo-CanonicalJson -InputObject @{ a = [byte[]]@(1, 2) } } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
        { ConvertTo-CanonicalJson -InputObject { 1 } } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
        { ConvertTo-CanonicalJson -InputObject @{ a = { 1 } } } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
        { ConvertTo-CanonicalJson -InputObject ([System.Collections.Generic.HashSet[string]]::new([string[]]@('a'))) } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
        { ConvertTo-CanonicalJson -InputObject (Get-Item -LiteralPath $TestDrive) } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
    }

    It 'accepts 64 nested levels and throws CanonicalJsonUnsupportedType from 65, a circular reference included' {
        $deep = 1
        for ($level = 1; $level -le 64; $level++) { $deep = , $deep }
        $text = ConvertTo-CanonicalJson -InputObject $deep
        $text.Length | Should -Be (64 + 1 + 64)
        $tooDeep = , $deep
        { ConvertTo-CanonicalJson -InputObject $tooDeep } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
        $circle = @{}
        $circle['self'] = $circle
        { ConvertTo-CanonicalJson -InputObject $circle } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
    }
}

Describe 'Get-EvidenceHash' {
    It 'returns the lower-case SHA-256 of abc as 64 hexadecimal characters from -Bytes and from -Path, and the digest of an empty input' {
        $abc = $script:Utf8.GetBytes('abc')
        (Get-EvidenceHash -Bytes $abc) | Should -BeExactly $script:AbcDigest
        $file = Join-Path $TestDrive 'abc.bin'
        [System.IO.File]::WriteAllBytes($file, $abc)
        (Get-EvidenceHash -Path $file) | Should -BeExactly $script:AbcDigest
        (Get-EvidenceHash -Bytes ([byte[]]@())) | Should -BeExactly $script:EmptyDigest
        $empty = Join-Path $TestDrive 'empty.bin'
        [System.IO.File]::WriteAllBytes($empty, [byte[]]@())
        (Get-EvidenceHash -Path $empty) | Should -BeExactly $script:EmptyDigest
        (Get-EvidenceHash -Bytes $abc) | Should -MatchExactly '^[0-9a-f]{64}$'
    }

    It 'agrees across the Object, Bytes and Path sets on the same bytes' {
        $value = [ordered]@{ run = 'drill-1'; list = @(1, 2, 3); nested = @{ k = 'v' } }
        $bytes = ConvertTo-CanonicalJson -InputObject $value -AsBytes
        $file = Join-Path $TestDrive 'bundle-like.json'
        [System.IO.File]::WriteAllBytes($file, $bytes)
        $byObject = Get-EvidenceHash -InputObject $value
        $byObject | Should -BeExactly (Get-EvidenceHash -Bytes $bytes)
        $byObject | Should -BeExactly (Get-EvidenceHash -Path $file)
        $byObject | Should -BeExactly (Get-PlainSha256 -Bytes $bytes)
    }

    It 'hashes the exact bytes of a file: a trailing newline gives another digest' {
        $bytes = ConvertTo-CanonicalJson -InputObject @{ a = 1 } -AsBytes
        $file = Join-Path $TestDrive 'newline.json'
        [System.IO.File]::WriteAllBytes($file, ([byte[]]@($bytes) + [byte[]]@(10)))
        (Get-EvidenceHash -Path $file) | Should -Not -BeExactly (Get-EvidenceHash -InputObject @{ a = 1 })
        (Get-EvidenceHash -Path $file) | Should -BeExactly (Get-PlainSha256 -Bytes ([byte[]]@($bytes) + [byte[]]@(10)))
    }

    It 'hashes the exact bytes of a file, never its text: a byte order mark, bytes that are not UTF-8 and CRLF line endings are kept' {
        $odd = [byte[]]@(0xEF, 0xBB, 0xBF, 0x41, 0x0D, 0x0A, 0xFF, 0xFE, 0x80, 0x0A)
        $file = Join-Path $TestDrive 'not-text.bin'
        [System.IO.File]::WriteAllBytes($file, $odd)
        (Get-EvidenceHash -Path $file) | Should -BeExactly (Get-PlainSha256 -Bytes $odd)
        $withBom = [byte[]]@(0xEF, 0xBB, 0xBF) + $script:Utf8.GetBytes('{}')
        $bom = Join-Path $TestDrive 'bom.json'
        [System.IO.File]::WriteAllBytes($bom, $withBom)
        (Get-EvidenceHash -Path $bom) | Should -BeExactly (Get-PlainSha256 -Bytes $withBom)
        (Get-EvidenceHash -Path $bom) | Should -Not -BeExactly (Get-PlainSha256 -Bytes $script:Utf8.GetBytes('{}'))
    }

    It 'reads -Path as a literal path (a name with brackets) and a relative path from the current location of PowerShell' {
        $folder = Join-Path $TestDrive 'literal'
        $null = New-Item -ItemType Directory -Path $folder
        $name = 'a[1].json'
        [System.IO.File]::WriteAllBytes((Join-Path $folder $name), $script:Utf8.GetBytes('abc'))
        (Get-EvidenceHash -Path (Join-Path $folder $name)) | Should -BeExactly $script:AbcDigest
        Push-Location -LiteralPath $folder
        try { (Get-EvidenceHash -Path $name) | Should -BeExactly $script:AbcDigest }
        finally { Pop-Location }
    }

    It 'throws for a file that does not exist and for an empty path, and never reads a path through a wildcard' {
        { Get-EvidenceHash -Path (Join-Path $TestDrive 'missing.json') } | Should -Throw
        { Get-EvidenceHash -Path '' } | Should -Throw
        $folder = Join-Path $TestDrive 'wildcard'
        $null = New-Item -ItemType Directory -Path $folder
        [System.IO.File]::WriteAllBytes((Join-Path $folder 'real.json'), $script:Utf8.GetBytes('abc'))
        { Get-EvidenceHash -Path (Join-Path $folder '*.json') } | Should -Throw
    }

    It 'canonicalizes a null, an empty string and an empty array as objects (the Object set takes them)' {
        (Get-EvidenceHash -InputObject $null) | Should -BeExactly (Get-PlainSha256 -Bytes $script:Utf8.GetBytes('null'))
        (Get-EvidenceHash -InputObject '') | Should -BeExactly (Get-PlainSha256 -Bytes $script:Utf8.GetBytes('""'))
        (Get-EvidenceHash -InputObject @()) | Should -BeExactly (Get-PlainSha256 -Bytes $script:Utf8.GetBytes('[]'))
    }

    It 'refuses two parameter sets at once and a value without a name' {
        { Get-EvidenceHash -InputObject 'a' -Bytes ([byte[]]@(1)) } | Should -Throw
        { Get-EvidenceHash -Bytes ([byte[]]@(1)) -Path (Join-Path $TestDrive 'abc.bin') } | Should -Throw
        { Get-EvidenceHash 'abc' } | Should -Throw
    }

    It 'throws CanonicalJsonUnsupportedType for an object that has no canonical form instead of hashing something else' {
        { Get-EvidenceHash -InputObject @{ at = [datetime]::UtcNow } } | Should -Throw -ErrorId 'CanonicalJsonUnsupportedType'
    }
}

Describe 'Read-EvidenceJson: the date-safe reader (Assumption 23)' {
    It 'keeps a timestamp-shaped string a string, where ConvertFrom-Json makes a datetime' -ForEach @(
        @{ Text = '2026-10-20T10:00:00Z' }
        @{ Text = '2026-10-20T10:00:00.1234567+02:00' }
        @{ Text = '2026-10-20' }
        @{ Text = '2026-10-20T10:00:00' }
    ) {
        $read = Read-EvidenceJson -Json ('{"at":"' + $Text + '"}')
        $read['at'] | Should -BeOfType ([string])
        $read['at'] | Should -BeExactly $Text
    }

    It 'reads an integer beyond 2^53 as an exact long and a larger one as an exact BigInteger, never as a double' {
        $read = Read-EvidenceJson -Json '{"a":9007199254740993,"b":123456789012345678901234567890,"c":-9223372036854775808}'
        $read['a'] | Should -BeOfType ([long])
        $read['a'] | Should -Be 9007199254740993
        $read['b'] | Should -BeOfType ([System.Numerics.BigInteger])
        $read['b'].ToString() | Should -BeExactly '123456789012345678901234567890'
        $read['c'] | Should -Be ([long]::MinValue)
        (ConvertTo-CanonicalJson -InputObject $read) | Should -BeExactly '{"a":9007199254740993,"b":123456789012345678901234567890,"c":-9223372036854775808}'
    }

    It 'reads the other numbers as doubles, a negative zero included, and refuses a number outside the range of a double' {
        $read = Read-EvidenceJson -Json '{"a":1.5,"b":100.0,"c":-0.0,"d":1e2,"e":0.5667}'
        foreach ($name in 'a', 'b', 'c', 'd', 'e') { $read[$name] | Should -BeOfType ([double]) }
        $read['b'] | Should -Be 100
        [double]::IsNegative($read['c']) | Should -BeTrue
        $read['d'] | Should -Be 100
        { Read-EvidenceJson -Json '{"a":1e999}' } | Should -Throw -ErrorId 'EvidenceJsonInvalid'
    }

    It 'reads an object as an ordered hashtable in document order, an array as an object array, null as null and a boolean as a boolean' {
        $read = Read-EvidenceJson -Json '{"z":1,"a":{"m":[1,"x",null,true,false,{},[]]},"M":2}'
        $read | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        (@($read.Keys) -join ',') | Should -BeExactly 'z,a,M'
        $read['a'] | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        $list = $read['a']['m']
        , $list | Should -BeOfType ([object[]])
        $list.Count | Should -Be 7
        $list[2] | Should -BeNullOrEmpty
        $list[3] | Should -BeTrue
        $list[4] | Should -BeFalse
        $list[5] | Should -BeOfType ([System.Collections.Specialized.OrderedDictionary])
        $list[5].Count | Should -Be 0
        , $list[6] | Should -BeOfType ([object[]])
        $list[6].Count | Should -Be 0
    }

    It 'keeps two keys that differ only in letter case apart, as the canonical form does' {
        $read = Read-EvidenceJson -Json '{"a":1,"A":2}'
        $read.Count | Should -Be 2
        $read['a'] | Should -Be 1
        $read['A'] | Should -Be 2
        (ConvertTo-CanonicalJson -InputObject $read) | Should -BeExactly '{"A":2,"a":1}'
    }

    It 'unescapes the strings and reads the top-level scalars and arrays as one value' {
        (Read-EvidenceJson -Json '"a\u00e9\n\"q\""') | Should -BeExactly ("a$([char]0xE9)`n" + '"q"')
        (Read-EvidenceJson -Json '7') | Should -Be 7
        (Read-EvidenceJson -Json 'null') | Should -BeNullOrEmpty
        (Read-EvidenceJson -Json 'true') | Should -BeTrue
        $array = Read-EvidenceJson -Json '[1,2]'
        , $array | Should -BeOfType ([object[]])
        $array.Count | Should -Be 2
        $empty = Read-EvidenceJson -Json '[]'
        , $empty | Should -BeOfType ([object[]])
        $empty.Count | Should -Be 0
        @(Read-EvidenceJson -Json '{"a":1}').Count | Should -Be 1
    }

    It 'throws EvidenceJsonInvalid for <Label>' -ForEach @(
        @{ Label = 'an empty text'; Text = '' }
        @{ Label = 'a text of white space only'; Text = '  ' }
        @{ Label = 'a truncated object'; Text = '{"a":1' }
        @{ Label = 'a trailing comma'; Text = '{"a":1,}' }
        @{ Label = 'single quotes'; Text = "{'a':1}" }
        @{ Label = 'a comment'; Text = '{"a":1 /* c */}' }
        @{ Label = 'content after the value'; Text = '{"a":1} x' }
        @{ Label = 'two values'; Text = '{"a":1}{"b":2}' }
        @{ Label = 'NaN'; Text = '{"a":NaN}' }
        @{ Label = 'a leading zero'; Text = '{"a":01}' }
        @{ Label = 'a lone surrogate escape'; Text = '{"a":"\ud800"}' }
        @{ Label = 'a member written twice'; Text = '{"a":1,"a":2}' }
    ) {
        $thrown = Get-ErrorOf { Read-EvidenceJson -Json $Text }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'EvidenceJsonInvalid'
    }

    It 'throws EvidenceJsonInvalid beyond 64 nested levels and reads 64' {
        $open = ('[' * 64) + ('1') + (']' * 64)
        $read = Read-EvidenceJson -Json $open
        (ConvertTo-CanonicalJson -InputObject $read) | Should -BeExactly $open
        { Read-EvidenceJson -Json ('[' + $open + ']') } | Should -Throw -ErrorId 'EvidenceJsonInvalid'
    }

    It 'gives a result that canonicalizes without CanonicalJsonUnsupportedType, whatever the document' {
        $text = '{"at":"2026-10-20T10:00:00Z","n":[1,1.5,null,{"d":"2026-01-01"}],"s":"x"}'
        (ConvertTo-CanonicalJson -InputObject (Read-EvidenceJson -Json $text)) | Should -BeExactly '{"at":"2026-10-20T10:00:00Z","n":[1,1.5,null,{"d":"2026-01-01"}],"s":"x"}'
    }

    It 'reads a file through -Path as a literal path, tolerates a UTF-8 byte order mark and refuses bytes that are not UTF-8' {
        $folder = Join-Path $TestDrive 'reader'
        $null = New-Item -ItemType Directory -Path $folder
        $plain = Join-Path $folder 'a[1].json'
        [System.IO.File]::WriteAllBytes($plain, $script:Utf8.GetBytes('{"a":"2026-10-20T10:00:00Z"}'))
        (Read-EvidenceJson -Path $plain)['a'] | Should -BeExactly '2026-10-20T10:00:00Z'
        $bom = Join-Path $folder 'bom.json'
        [System.IO.File]::WriteAllBytes($bom, ([byte[]]@(0xEF, 0xBB, 0xBF) + $script:Utf8.GetBytes('{"a":1}')))
        (Read-EvidenceJson -Path $bom)['a'] | Should -Be 1
        $bad = Join-Path $folder 'bad.json'
        [System.IO.File]::WriteAllBytes($bad, ([byte[]]@(0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xFF, 0x22, 0x7D)))
        { Read-EvidenceJson -Path $bad } | Should -Throw -ErrorId 'EvidenceJsonInvalid'
        { Read-EvidenceJson -Path (Join-Path $folder 'missing.json') } | Should -Throw -ErrorId 'EvidenceJsonInvalid'
    }

    It 'binds Text with -Json and Path with -Path, and refuses both together' {
        { Read-EvidenceJson -Json '{}' -Path (Join-Path $TestDrive 'abc.bin') } | Should -Throw
        (Read-EvidenceJson -Json '{}').Count | Should -Be 0
    }

    It 'carries the reason of a refusal in the typed error and names no value of the document' {
        $thrown = Get-ErrorOf { Read-EvidenceJson -Json '{"secret987":1,"secret987":2}' }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'EvidenceJsonInvalid'
        $thrown.Exception.Data['Reason'] | Should -BeExactly 'duplicate-key'
        $thrown.Exception.Message | Should -Not -Match 'secret987'
    }
}
