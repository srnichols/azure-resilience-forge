#Requires -Version 7.4
#Requires -Modules Pester

# ForgeRunTag.psm1, the run and expiry tags and their one mapping to blob container
# metadata. What it guards: Get-ForgeRunTag writes drillId and forge-drill-id (the same run id), forge-ttl-minutes and forge-expires-utc
# (and, when given, the informational forge-role and forge-lab), every value a string, and refuses a run id, role, lab or TTL outside its
# rule; Test-ForgeRunTag is the pure proof that a tag set belongs to a run; Assert-OrchestratedRunId is the stricter rule of an orchestrated
# drill (case-sensitive, ASCII digits, anchored at the very end); Assert-ContainerMetadataName and ConvertTo-ContainerMetadata are the one
# mapping of the tags to the metadata names a blob container accepts (no hyphen). Every guard is tried with the three invisible-character
# variants (U+200B, U+00AD, U+212A) beside an exact-value control, because -eq, -ceq and a default regex treat them as equal. Nothing here
# calls Azure and every test writes only under $TestDrive.

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    $kelvin = [string][char]0x212A
    $arabicIndic = [string][char]0x0661

    $script:BadRunIdCases = @(
        @{ Name = 'an uppercase id'; Value = 'DR-20261020-0A1B2C3D' }
        @{ Name = 'one uppercase letter'; Value = 'drill-A1' }
        @{ Name = 'a leading dash'; Value = '-drill' }
        @{ Name = '41 characters'; Value = ('a' * 41) }
        @{ Name = 'a trailing line feed'; Value = "drill-1`n" }
        @{ Name = 'a trailing carriage return and line feed'; Value = "drill-1`r`n" }
        @{ Name = 'a space'; Value = 'drill 1' }
        @{ Name = 'an underscore'; Value = 'drill_1' }
        @{ Name = 'a dot'; Value = 'drill.1' }
        @{ Name = 'a zero-width space at the end'; Value = ('drill-1' + $zeroWidth) }
        @{ Name = 'a soft hyphen inside'; Value = ('dri' + $softHyphen + 'll-1') }
        @{ Name = 'a Kelvin sign in place of the letter k'; Value = ('drill-' + $kelvin + '1') }
        @{ Name = 'an Arabic-Indic digit'; Value = ('drill-' + $arabicIndic) }
        @{ Name = 'a non-ASCII letter'; Value = 'dr' + [string][char]0x00ED + 'll' }
    )
    $script:GoodRunIdCases = @(
        @{ Name = 'one letter'; Value = 'a' }
        @{ Name = 'one digit'; Value = '7' }
        @{ Name = 'an orchestrated id'; Value = 'dr-20261020-0a1b2c3d' }
        @{ Name = 'dashes inside'; Value = 'a-b-c' }
        @{ Name = 'a trailing dash'; Value = 'drill-' }
        @{ Name = '40 characters'; Value = ('a' * 40) }
        @{ Name = 'a spike id'; Value = 'spike-13a-20261020' }
    )
    $script:BadTtlCases = @(
        @{ Name = '0'; Value = 0 }
        @{ Name = '-1'; Value = -1 }
        @{ Name = '20161'; Value = 20161 }
    )
    $script:GoodTtlCases = @(
        @{ Name = '1'; Value = 1; Expected = '2026-10-22T08:01:00Z' }
        @{ Name = '480'; Value = 480; Expected = '2026-10-22T16:00:00Z' }
        @{ Name = '20160'; Value = 20160; Expected = '2026-11-05T08:00:00Z' }
    )
    $script:BadLabelCases = @(
        @{ Name = 'an uppercase letter'; Value = 'Incell' }
        @{ Name = 'a space'; Value = 'in cell' }
        @{ Name = 'an empty string'; Value = '' }
        @{ Name = 'an underscore'; Value = 'in_cell' }
        @{ Name = 'a leading dash'; Value = '-incell' }
        @{ Name = '64 characters'; Value = ('a' * 64) }
        @{ Name = 'a trailing line feed'; Value = "incell`n" }
        @{ Name = 'a zero-width space'; Value = ('incell' + $zeroWidth) }
        @{ Name = 'a soft hyphen'; Value = ('in' + $softHyphen + 'cell') }
        @{ Name = 'a Kelvin sign'; Value = ('in' + $kelvin + 'ell') }
    )
    $script:BadOrchestratedCases = @(
        @{ Name = 'an uppercase id'; Value = 'DR-20261020-0A1B2C3D' }
        @{ Name = 'an uppercase suffix only'; Value = 'dr-20261020-0A1B2C3D' }
        @{ Name = 'an Arabic-Indic digit in the date'; Value = ('dr-2026102' + $arabicIndic + '-0a1b2c3d') }
        @{ Name = 'a trailing line feed'; Value = "dr-20261020-0a1b2c3d`n" }
        @{ Name = 'a trailing space'; Value = 'dr-20261020-0a1b2c3d ' }
        @{ Name = 'a leading space'; Value = ' dr-20261020-0a1b2c3d' }
        @{ Name = 'a short date'; Value = 'dr-2026102-0a1b2c3d' }
        @{ Name = 'a long date'; Value = 'dr-202610200-0a1b2c3d' }
        @{ Name = 'a short suffix'; Value = 'dr-20261020-0a1b2c3' }
        @{ Name = 'a long suffix'; Value = 'dr-20261020-0a1b2c3d4' }
        @{ Name = 'a non-hex suffix'; Value = 'dr-20261020-0a1b2c3g' }
        @{ Name = 'an empty id'; Value = '' }
        @{ Name = 'a null id'; Value = $null }
        @{ Name = 'a spike id'; Value = 'spike-13a-20261020' }
        @{ Name = 'a zero-width space at the end'; Value = ('dr-20261020-0a1b2c3d' + $zeroWidth) }
        @{ Name = 'a soft hyphen inside'; Value = ('dr-2026' + $softHyphen + '1020-0a1b2c3d') }
        @{ Name = 'a full-width digit'; Value = ('dr-2026102' + [string][char]0xFF10 + '-0a1b2c3d') }
        @{ Name = 'a doubled id'; Value = 'dr-20261020-0a1b2c3ddr-20261020-0a1b2c3d' }
    )
    $script:GoodOrchestratedCases = @(
        @{ Name = 'the documented example'; Value = 'dr-20261020-0a1b2c3d' }
        @{ Name = 'all zeros'; Value = 'dr-00000000-00000000' }
        @{ Name = 'all f'; Value = 'dr-99991231-ffffffff' }
    )
    $script:BadMetadataNameCases = @(
        @{ Name = 'a hyphen (the run tag spelling)'; Value = 'forge-expires-utc' }
        @{ Name = 'a leading digit'; Value = '1drill' }
        @{ Name = 'an empty string'; Value = '' }
        @{ Name = 'a null name'; Value = $null }
        @{ Name = 'a space'; Value = 'forge expires' }
        @{ Name = 'a dot'; Value = 'forge.expires' }
        @{ Name = 'a non-ASCII letter'; Value = ('dr' + [string][char]0x00ED + 'll') }
        @{ Name = 'a trailing line feed'; Value = "drillId`n" }
        @{ Name = 'a trailing carriage return'; Value = "drillId`r" }
        @{ Name = 'a zero-width space at the end'; Value = ('drillId' + $zeroWidth) }
        @{ Name = 'a soft hyphen inside'; Value = ('dri' + $softHyphen + 'llId') }
        @{ Name = 'a Kelvin sign'; Value = ('forge_' + $kelvin) }
        @{ Name = 'an Arabic-Indic digit after the first character'; Value = ('x' + $arabicIndic) }
    )
    $script:GoodMetadataNameCases = @(
        @{ Name = 'drillId'; Value = 'drillId' }
        @{ Name = 'forge_expires_utc'; Value = 'forge_expires_utc' }
        @{ Name = '_x'; Value = '_x' }
        @{ Name = 'A1'; Value = 'A1' }
        @{ Name = 'a single underscore'; Value = '_' }
    )
    $script:UnknownKeyCases = @(
        @{ Name = 'forge-foo'; Key = 'forge-foo' }
        @{ Name = 'the metadata spelling forge_expires_utc'; Key = 'forge_expires_utc' }
        @{ Name = 'Owner'; Key = 'Owner' }
        @{ Name = 'a key that ends in a zero-width space'; Key = ('forge-expires-utc' + $zeroWidth) }
        @{ Name = 'a key with a soft hyphen'; Key = ('forge-expires' + $softHyphen + '-utc') }
        @{ Name = 'an empty key'; Key = '' }
    )
    $script:NonStringValueCases = @(
        @{ Name = 'a number'; Value = 5 }
        @{ Name = 'a null value'; Value = $null }
        @{ Name = 'an array'; Value = @('a') }
        @{ Name = 'a hashtable'; Value = @{ a = 'b' } }
        @{ Name = 'a date'; Value = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc) }
        @{ Name = 'a boolean'; Value = $true }
    )
    $script:NonAsciiValueCases = @(
        @{ Name = 'a line feed'; Value = "a`nb" }
        @{ Name = 'a carriage return'; Value = "a`rb" }
        @{ Name = 'a tab'; Value = "a`tb" }
        @{ Name = 'a bell character'; Value = ('a' + [string][char]7) }
        @{ Name = 'a non-ASCII letter'; Value = ('a' + [string][char]0x00E9) }
        @{ Name = 'a zero-width space'; Value = ('a' + $zeroWidth) }
        @{ Name = 'a delete character'; Value = ('a' + [string][char]0x7F) }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ForgeRunTag.psm1'
    $script:SurfacePath = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'restore' 'restore-surface.json'
    $script:Surface = Get-Content -LiteralPath $script:SurfacePath -Raw -ErrorAction Stop | ConvertFrom-Json
    Import-Module $script:ModulePath -Force -ErrorAction Stop

    # The module text without comments, for the "calls no Azure" scan.
    $script:ModuleCode = [regex]::Replace([regex]::Replace((Get-Content -LiteralPath $script:ModulePath -Raw), '(?s)<#.*?#>', ''), '(?m)^\s*#.*$', '')
    $script:Utc = [System.DateTimeKind]::Utc
    $script:Now = [datetime]::new(2026, 10, 22, 8, 0, 0, $script:Utc)

    function Get-ThrownError {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script; $null } catch { $_ }
    }

    function Get-ShownText {
        param([AllowNull()][string]$Text)
        if ($null -eq $Text) { return '' }
        [regex]::Replace($Text, '[^\x20-\x7E]', '?')
    }

    # A hashtable that tells two keys apart by letter case, which the literal @{} cannot do.
    function Get-OrdinalHashtable {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '')]
        param()
        [hashtable]::new([System.StringComparer]::Ordinal)
    }
}

AfterAll {
    Remove-Module ForgeRunTag -Force -ErrorAction SilentlyContinue
}

Describe 'ForgeRunTag.psm1 module' {

    It 'exports exactly the five documented functions' {
        $exported = @((Get-Module ForgeRunTag).ExportedFunctions.Keys | Sort-Object)
        $exported -join ',' | Should -BeExactly (@($script:Surface.modules.'ForgeRunTag.psm1' | Sort-Object) -join ',')
    }

    It 'calls no Azure: the module text holds no az call, no REST wrapper and no network cmdlet' {
        $script:ModuleCode | Should -Not -Match '(?i)(^|[\s;(&|])az\s+\w'
        $script:ModuleCode | Should -Not -Match 'Invoke-ScanAzRest|Invoke-RestMethod|Invoke-WebRequest|Start-Process'
    }

    It 'begins with the #Requires line of the repository floor' {
        (Get-Content -LiteralPath $script:ModulePath -TotalCount 1) | Should -Match '^#Requires -Version 7\.4'
    }
}

Describe 'Get-ForgeRunTag' {

    It 'returns drillId and forge-drill-id (the same run id), forge-ttl-minutes and forge-expires-utc, and nothing else, without a role or a lab' {
        $tag = Get-ForgeRunTag -RunId 'dr-20261022-0a1b2c3d' -TtlMinutes 480 -Now $script:Now
        $tag | Should -BeOfType [hashtable]
        (@($tag.Keys | Sort-Object) -join ',') | Should -BeExactly 'drillId,forge-drill-id,forge-expires-utc,forge-ttl-minutes'
        $tag['drillId'] | Should -BeExactly 'dr-20261022-0a1b2c3d'
        $tag['forge-drill-id'] | Should -BeExactly 'dr-20261022-0a1b2c3d'
        $tag['forge-ttl-minutes'] | Should -BeExactly '480'
        $tag['forge-expires-utc'] | Should -BeExactly '2026-10-22T16:00:00Z'
    }

    It 'adds the informational forge-role and forge-lab when they are given, each on its own' {
        $both = Get-ForgeRunTag -RunId 'run1' -TtlMinutes 30 -Now $script:Now -Role 'incell-runner' -Lab 'ad-forest-recovery'
        (@($both.Keys | Sort-Object) -join ',') | Should -BeExactly 'drillId,forge-drill-id,forge-expires-utc,forge-lab,forge-role,forge-ttl-minutes'
        $both['forge-role'] | Should -BeExactly 'incell-runner'
        $both['forge-lab'] | Should -BeExactly 'ad-forest-recovery'
        $roleOnly = Get-ForgeRunTag -RunId 'run1' -TtlMinutes 30 -Now $script:Now -Role 'incell-runner'
        $roleOnly.ContainsKey('forge-lab') | Should -BeFalse
        $labOnly = Get-ForgeRunTag -RunId 'run1' -TtlMinutes 30 -Now $script:Now -Lab 'ad-forest-recovery'
        $labOnly.ContainsKey('forge-role') | Should -BeFalse
    }

    It 'returns only strings, so a driver can hand the map to az or to Bicep as it is' {
        $tag = Get-ForgeRunTag -RunId 'run1' -TtlMinutes 480 -Now $script:Now -Role 'r' -Lab 'l'
        foreach ($key in $tag.Keys) { $tag[$key] | Should -BeOfType [string] -Because "the value of $key" }
    }

    It 'writes the expiry as the instant plus the TTL: <Name> minutes' -ForEach $script:GoodTtlCases {
        (Get-ForgeRunTag -RunId 'run1' -TtlMinutes $Value -Now $script:Now)['forge-expires-utc'] | Should -BeExactly $Expected
    }

    It 'refuses a TTL of <Name> and names the parameter TtlMinutes' -ForEach $script:BadTtlCases {
        $thrown = Get-ThrownError { Get-ForgeRunTag -RunId 'run1' -TtlMinutes $Value -Now $script:Now }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -Match 'TtlMinutes'
    }

    It 'uses the current UTC time when -Now is not given' {
        $before = [datetime]::UtcNow
        $tag = Get-ForgeRunTag -RunId 'run1' -TtlMinutes 60
        $after = [datetime]::UtcNow
        $expires = [datetime]::ParseExact($tag['forge-expires-utc'], 'yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        $expires | Should -BeGreaterOrEqual $before.AddMinutes(60).AddSeconds(-1)
        $expires | Should -BeLessOrEqual $after.AddMinutes(60)
    }

    It 'drops the fraction of a second of -Now and never rounds the expiry up' {
        $now = [datetime]::new(2026, 10, 22, 8, 0, 0, 999, $script:Utc)
        (Get-ForgeRunTag -RunId 'run1' -TtlMinutes 1 -Now $now)['forge-expires-utc'] | Should -BeExactly '2026-10-22T08:01:00Z'
    }

    It 'converts a local -Now to the same instant in UTC' {
        $local = [datetime]::new(2026, 10, 22, 8, 0, 0, $script:Utc).ToLocalTime()
        $local.Kind | Should -Be ([System.DateTimeKind]::Local)
        (Get-ForgeRunTag -RunId 'run1' -TtlMinutes 480 -Now $local)['forge-expires-utc'] | Should -BeExactly '2026-10-22T16:00:00Z'
    }

    It 'refuses a -Now of unspecified kind (it could be read as an hour too early) and names the parameter' {
        $unspecified = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Unspecified)
        $thrown = Get-ThrownError { Get-ForgeRunTag -RunId 'run1' -TtlMinutes 480 -Now $unspecified }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -Match 'Now'
    }

    It 'accepts the run id <Name>' -ForEach $script:GoodRunIdCases {
        (Get-ForgeRunTag -RunId $Value -TtlMinutes 30 -Now $script:Now)['drillId'] | Should -BeExactly $Value
    }

    It 'refuses the run id <Name> and names the parameter RunId' -ForEach $script:BadRunIdCases {
        $thrown = Get-ThrownError { Get-ForgeRunTag -RunId $Value -TtlMinutes 30 -Now $script:Now }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.Exception.Message | Should -Match 'RunId'
    }

    It 'refuses the role and the lab <Name> and names the parameter' -ForEach $script:BadLabelCases {
        $role = Get-ThrownError { Get-ForgeRunTag -RunId 'run1' -TtlMinutes 30 -Now $script:Now -Role $Value }
        $role | Should -Not -BeNullOrEmpty
        $role.Exception.Message | Should -Match 'Role'
        $lab = Get-ThrownError { Get-ForgeRunTag -RunId 'run1' -TtlMinutes 30 -Now $script:Now -Lab $Value }
        $lab | Should -Not -BeNullOrEmpty
        $lab.Exception.Message | Should -Match 'Lab'
    }

    It 'accepts the run id <Name> of an orchestrated drill: every id that Assert-OrchestratedRunId accepts is accepted here too' -ForEach $script:GoodOrchestratedCases {
        $accepted = Assert-OrchestratedRunId -RunId $Value
        { Get-ForgeRunTag -RunId $accepted -TtlMinutes 30 -Now $script:Now } | Should -Not -Throw
    }
}

Describe 'Test-ForgeRunTag' {

    BeforeAll {
        $script:Run = 'dr-20261022-0a1b2c3d'
        function Get-GoodTag { Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480 -Now $script:Now }
    }

    It 'is true for the output of Get-ForgeRunTag, with and without a role and a lab' {
        Test-ForgeRunTag -RunTag (Get-GoodTag) -RunId $script:Run | Should -BeTrue
        $full = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480 -Now $script:Now -Role 'incell-runner' -Lab 'ad-forest-recovery'
        Test-ForgeRunTag -RunTag $full -RunId $script:Run | Should -BeTrue
    }

    It 'returns a boolean' {
        Test-ForgeRunTag -RunTag (Get-GoodTag) -RunId $script:Run | Should -BeOfType [bool]
        Test-ForgeRunTag -RunTag $null -RunId $script:Run | Should -BeOfType [bool]
    }

    It 'is true for a set that carries the three tags and no forge-drill-id at all' {
        $tag = Get-GoodTag
        $tag.Remove('forge-drill-id')
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeTrue
    }

    It 'is false when drillId is another run' {
        $tag = Get-GoodTag
        $tag['drillId'] = 'dr-20261022-ffffffff'
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeFalse
    }

    It 'is false when forge-drill-id is present and differs, even if drillId matches' {
        $tag = Get-GoodTag
        $tag['forge-drill-id'] = 'dr-20261022-ffffffff'
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeFalse
    }

    It 'is false without <Missing>' -ForEach @(
        @{ Missing = 'drillId' }
        @{ Missing = 'forge-ttl-minutes' }
        @{ Missing = 'forge-expires-utc' }
    ) {
        $tag = Get-GoodTag
        $tag.Remove($Missing)
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeFalse
    }

    It 'is false for a malformed <Member>' -ForEach @(
        @{ Member = 'forge-role'; Value = 'Incell Runner' }
        @{ Member = 'forge-lab'; Value = 'Lab_One' }
        @{ Member = 'forge-expires-utc'; Value = 'tomorrow' }
        @{ Member = 'forge-expires-utc'; Value = '2026-10-22T16:00:00+01:00' }
        @{ Member = 'forge-expires-utc'; Value = '2026-10-22 16:00:00Z' }
        @{ Member = 'forge-expires-utc'; Value = "2026-10-22T16:00:00Z`n" }
        @{ Member = 'forge-ttl-minutes'; Value = 'many' }
        @{ Member = 'forge-ttl-minutes'; Value = '' }
        @{ Member = 'forge-ttl-minutes'; Value = '4 80' }
    ) {
        $tag = Get-GoodTag
        $tag[$Member] = $Value
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeFalse
    }

    It 'is false for a value that is not a string' -ForEach @(
        @{ Member = 'drillId'; Value = 5 }
        @{ Member = 'forge-ttl-minutes'; Value = 480 }
        @{ Member = 'forge-expires-utc'; Value = ([datetime]::new(2026, 10, 22, 16, 0, 0, [System.DateTimeKind]::Utc)) }
    ) {
        $tag = Get-GoodTag
        $tag[$Member] = $Value
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeFalse
    }

    It 'never throws, whatever it is given: <Name>' -ForEach @(
        @{ Name = 'a null set'; Tag = $null; Run = 'x' }
        @{ Name = 'a number'; Tag = 42; Run = 'x' }
        @{ Name = 'a string'; Tag = 'drillId=x'; Run = 'x' }
        @{ Name = 'an empty array'; Tag = @(); Run = 'x' }
        @{ Name = 'an empty hashtable'; Tag = @{}; Run = 'x' }
        @{ Name = 'a hashtable of nested objects'; Tag = @{ drillId = @{ a = 1 }; 'forge-ttl-minutes' = @(1, 2); 'forge-expires-utc' = $null }; Run = 'x' }
        @{ Name = 'a null run id'; Tag = @{ drillId = 'x' }; Run = $null }
        @{ Name = 'an empty run id'; Tag = @{ drillId = '' }; Run = '' }
    ) {
        { Test-ForgeRunTag -RunTag $Tag -RunId $Run } | Should -Not -Throw
        Test-ForgeRunTag -RunTag $Tag -RunId $Run | Should -BeFalse
    }

    It 'is false for a null or empty run id even when the set holds an empty drillId' {
        $tag = Get-GoodTag
        $tag['drillId'] = ''
        $tag['forge-drill-id'] = ''
        Test-ForgeRunTag -RunTag $tag -RunId '' | Should -BeFalse
        Test-ForgeRunTag -RunTag $tag -RunId $null | Should -BeFalse
    }

    It 'reads a tag name without regard to letter case, as Azure does, and refuses two names that differ only by case' {
        $tag = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        foreach ($key in @('DRILLID', 'FORGE-TTL-MINUTES', 'Forge-Expires-Utc')) { $tag[$key] = $null }
        $tag['DRILLID'] = $script:Run
        $tag['FORGE-TTL-MINUTES'] = '480'
        $tag['Forge-Expires-Utc'] = '2026-10-22T16:00:00Z'
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeTrue
        $tag['drillId'] = $script:Run
        Test-ForgeRunTag -RunTag $tag -RunId $script:Run | Should -BeFalse -Because 'two names that differ only by case are ambiguous'
    }

    It 'accepts a tag set that is a custom object, as a JSON document gives it' {
        $object = [pscustomobject]@{ drillId = $script:Run; 'forge-ttl-minutes' = '480'; 'forge-expires-utc' = '2026-10-22T16:00:00Z' }
        Test-ForgeRunTag -RunTag $object -RunId $script:Run | Should -BeTrue
    }

    Context 'compares the run id ordinally' {

        It 'is true for the exact run id and false for the same id with <Name>' -ForEach @(
            @{ Name = 'a zero-width space (U+200B)'; Run = 'drill-k1'; Variant = ('drill-k1' + [string][char]0x200B) }
            @{ Name = 'a soft hyphen (U+00AD)'; Run = 'drill-k1'; Variant = ('drill-' + [string][char]0x00AD + 'k1') }
            @{ Name = 'the Kelvin sign (U+212A) in place of K'; Run = 'DRILL-K1'; Variant = ('DRILL-' + [string][char]0x212A + '1') }
        ) {
            $control = @{ drillId = $Run; 'forge-ttl-minutes' = '30'; 'forge-expires-utc' = '2026-10-22T08:30:00Z' }
            Test-ForgeRunTag -RunTag $control -RunId $Run | Should -BeTrue -Because 'the exact value is the control'
            $tagged = @{ drillId = $Variant; 'forge-ttl-minutes' = '30'; 'forge-expires-utc' = '2026-10-22T08:30:00Z' }
            Test-ForgeRunTag -RunTag $tagged -RunId $Run | Should -BeFalse
            $asked = @{ drillId = $Run; 'forge-ttl-minutes' = '30'; 'forge-expires-utc' = '2026-10-22T08:30:00Z' }
            Test-ForgeRunTag -RunTag $asked -RunId $Variant | Should -BeFalse
        }

        It 'is false when forge-drill-id carries the invisible variant of the run id' {
            $run = 'drill-k1'
            $tag = @{ drillId = $run; 'forge-drill-id' = ($run + [string][char]0x200B); 'forge-ttl-minutes' = '30'; 'forge-expires-utc' = '2026-10-22T08:30:00Z' }
            Test-ForgeRunTag -RunTag $tag -RunId $run | Should -BeFalse
        }
    }
}

Describe 'Assert-OrchestratedRunId' {

    It 'returns the id <Name>' -ForEach $script:GoodOrchestratedCases {
        Assert-OrchestratedRunId -RunId $Value | Should -BeExactly $Value
    }

    It 'refuses <Name> with the typed OrchestratedRunIdError that names the rule' -ForEach $script:BadOrchestratedCases {
        $thrown = Get-ThrownError { Assert-OrchestratedRunId -RunId $Value }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'OrchestratedRunIdError'
        $thrown.Exception.GetType().Name | Should -BeExactly 'OrchestratedRunIdError'
        $thrown.Exception.Message | Should -Match ([regex]::Escape('^dr-[0-9]{8}-[0-9a-f]{8}'))
    }

    It 'never puts the refused value into the message' {
        $canary = 'dr-20261020-CANARY99'
        $thrown = Get-ThrownError { Assert-OrchestratedRunId -RunId $canary }
        $thrown.Exception.Message | Should -Not -Match 'CANARY99'
    }

    It 'accepts the control and refuses its Kelvin variant in the hex part' {
        Assert-OrchestratedRunId -RunId 'dr-20261020-0a1b2c3d' | Should -BeExactly 'dr-20261020-0a1b2c3d'
        { Assert-OrchestratedRunId -RunId ('dr-20261020-0a1b2c3' + [string][char]0x212A) } | Should -Throw -ErrorId 'OrchestratedRunIdError'
    }
}

Describe 'Assert-ContainerMetadataName' {

    It 'returns the name <Name>' -ForEach $script:GoodMetadataNameCases {
        Assert-ContainerMetadataName -Name $Value | Should -BeExactly $Value
    }

    It 'refuses <Name> with the typed ContainerMetadataNameInvalid and the reason invalid-name' -ForEach $script:BadMetadataNameCases {
        $thrown = Get-ThrownError { Assert-ContainerMetadataName -Name $Value }
        $thrown | Should -Not -BeNullOrEmpty -Because 'a bad name raises the typed error and never a binding error'
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ContainerMetadataNameInvalid'
        $thrown.Exception.GetType().Name | Should -BeExactly 'ContainerMetadataNameInvalid'
        $thrown.Exception.Reason | Should -BeExactly 'invalid-name'
    }

    It 'shows the offending name with anything but printable ASCII as ? and never as the raw character' {
        $name = 'dr' + [string][char]0x00ED + 'll'
        $thrown = Get-ThrownError { Assert-ContainerMetadataName -Name $name }
        $thrown.Exception.Key | Should -BeExactly 'dr?ll'
        $thrown.Exception.Message | Should -Not -Match ([regex]::Escape([string][char]0x00ED))
    }
}

Describe 'ConvertTo-ContainerMetadata' {

    BeforeAll {
        $script:Map = [ordered]@{}
        foreach ($property in $script:Surface.containerMetadataMap.PSObject.Properties) { $script:Map[$property.Name] = $property.Value }
    }

    It 'maps <Tag> to <Metadata> and leaves the value unchanged' -ForEach @(
        @{ Tag = 'drillId'; Metadata = 'drillId' }
        @{ Tag = 'forge-expires-utc'; Metadata = 'forge_expires_utc' }
        @{ Tag = 'forge-ttl-minutes'; Metadata = 'forge_ttl_minutes' }
        @{ Tag = 'forge-role'; Metadata = 'forge_role' }
        @{ Tag = 'forge-lab'; Metadata = 'forge_lab' }
    ) {
        $result = ConvertTo-ContainerMetadata -RunTag @{ $Tag = 'value 1' }
        $result | Should -BeOfType [hashtable]
        $result.Count | Should -Be 1
        $result.ContainsKey($Metadata) | Should -BeTrue
        $result[$Metadata] | Should -BeExactly 'value 1'
    }

    It 'emits the pinned spelling even when the tag key came in another letter case' {
        $result = ConvertTo-ContainerMetadata -RunTag @{ 'FORGE-EXPIRES-UTC' = 'x'; DRILLID = 'y' }
        (@($result.Keys | Sort-Object) -join ',') | Should -BeExactly 'drillId,forge_expires_utc'
        $result['forge_expires_utc'] | Should -BeExactly 'x'
        $result['drillId'] | Should -BeExactly 'y'
    }

    It 'returns an empty hashtable for an empty tag set' {
        $result = ConvertTo-ContainerMetadata -RunTag @{}
        $result | Should -BeOfType [hashtable]
        $result.Count | Should -Be 0
    }

    It 'accepts forge-drill-id and drops it, the only key it accepts without a mapping' {
        $result = ConvertTo-ContainerMetadata -RunTag @{ 'forge-drill-id' = 'run1'; drillId = 'run1' }
        (@($result.Keys) -join ',') | Should -BeExactly 'drillId'
        (ConvertTo-ContainerMetadata -RunTag @{ 'FORGE-DRILL-ID' = 'run1' }).Count | Should -Be 0
    }

    It 'maps the whole output of Get-ForgeRunTag, forge-role and forge-lab included, to exactly the pinned names' {
        $tag = Get-ForgeRunTag -RunId 'dr-20261022-0a1b2c3d' -TtlMinutes 480 -Now $script:Now -Role 'incell-runner' -Lab 'ad-forest-recovery'
        $metadata = ConvertTo-ContainerMetadata -RunTag $tag
        $expected = @($script:Map.Values | Sort-Object)
        @($metadata.Keys | Sort-Object) | Should -Be $expected
        foreach ($name in $metadata.Keys) {
            { Assert-ContainerMetadataName -Name $name } | Should -Not -Throw
            $name | Should -Not -Match '-'
        }
    }

    It 'round-trips: the inverse of the pinned map restores the original tags and values (but for forge-drill-id)' {
        $tag = Get-ForgeRunTag -RunId 'dr-20261022-0a1b2c3d' -TtlMinutes 480 -Now $script:Now -Role 'incell-runner' -Lab 'ad-forest-recovery'
        $metadata = ConvertTo-ContainerMetadata -RunTag $tag
        $inverse = @{}
        foreach ($key in $script:Map.Keys) { $inverse[$script:Map[$key]] = $key }
        $restored = @{}
        foreach ($name in $metadata.Keys) { $restored[$inverse[$name]] = $metadata[$name] }
        $original = @{}
        foreach ($key in $tag.Keys) { if ($key -cne 'forge-drill-id') { $original[$key] = $tag[$key] } }
        (@($restored.Keys | Sort-Object) -join '|') | Should -BeExactly (@($original.Keys | Sort-Object) -join '|')
        foreach ($key in $original.Keys) { $restored[$key] | Should -BeExactly $original[$key] }
    }

    It 'round-trips each mapped key on its own: <Tag>' -ForEach @(
        @{ Tag = 'drillId' }
        @{ Tag = 'forge-expires-utc' }
        @{ Tag = 'forge-ttl-minutes' }
        @{ Tag = 'forge-role' }
        @{ Tag = 'forge-lab' }
    ) {
        $name = $script:Map[$Tag]
        $name | Should -Not -BeNullOrEmpty
        $result = ConvertTo-ContainerMetadata -RunTag @{ $Tag = 'v' }
        @($result.Keys)[0] | Should -BeExactly $name
        { Assert-ContainerMetadataName -Name $name } | Should -Not -Throw
    }

    It 'refuses the key <Name> with the reason unknown-key and names the key' -ForEach $script:UnknownKeyCases {
        $thrown = Get-ThrownError { ConvertTo-ContainerMetadata -RunTag @{ $Key = 'v' } }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ContainerMetadataNameInvalid'
        $thrown.Exception.Reason | Should -BeExactly 'unknown-key'
        $thrown.Exception.Key | Should -BeExactly (Get-ShownText -Text $Key)
    }

    It 'refuses two keys that differ only in letter case with the reason duplicate-name' {
        $dictionary = Get-OrdinalHashtable
        $dictionary['drillId'] = 'a'
        $dictionary['DRILLID'] = 'b'
        $thrown = Get-ThrownError { ConvertTo-ContainerMetadata -RunTag $dictionary }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ContainerMetadataNameInvalid'
        $thrown.Exception.Reason | Should -BeExactly 'duplicate-name'
    }

    It 'refuses a value that is <Name> with the reason non-string-value, naming the key and never the value' -ForEach $script:NonStringValueCases {
        $thrown = Get-ThrownError { ConvertTo-ContainerMetadata -RunTag @{ drillId = $Value } }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ContainerMetadataNameInvalid'
        $thrown.Exception.Reason | Should -BeExactly 'non-string-value'
        $thrown.Exception.Key | Should -BeExactly 'drillId'
    }

    It 'refuses a value that holds <Name> with the reason non-ascii-value and never repeats the value' -ForEach $script:NonAsciiValueCases {
        $thrown = Get-ThrownError { ConvertTo-ContainerMetadata -RunTag @{ 'forge-role' = $Value } }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ContainerMetadataNameInvalid'
        $thrown.Exception.Reason | Should -BeExactly 'non-ascii-value'
        $thrown.Exception.Key | Should -BeExactly 'forge-role'
        $thrown.Exception.Message.Contains($Value) | Should -BeFalse
    }

    It 'accepts a value of every printable ASCII character, a space included, and an empty value' {
        $printable = -join ([char[]](0x20..0x7E))
        $result = ConvertTo-ContainerMetadata -RunTag @{ 'forge-role' = $printable; 'forge-lab' = '' }
        $result['forge_role'] | Should -BeExactly $printable
        $result['forge_lab'] | Should -BeExactly ''
    }

    It 'is pure: it changes nothing it is given, returns a new hashtable and calls no Azure' {
        $tag = Get-ForgeRunTag -RunId 'run1' -TtlMinutes 30 -Now $script:Now -Role 'r'
        $before = ($tag.GetEnumerator() | Sort-Object Key | ForEach-Object { '{0}={1}' -f $_.Key, $_.Value }) -join '|'
        $result = ConvertTo-ContainerMetadata -RunTag $tag
        $after = ($tag.GetEnumerator() | Sort-Object Key | ForEach-Object { '{0}={1}' -f $_.Key, $_.Value }) -join '|'
        $after | Should -BeExactly $before
        [object]::ReferenceEquals($result, $tag) | Should -BeFalse
        $result.Remove('drillId')
        $tag.ContainsKey('drillId') | Should -BeTrue
    }

    Context 'a module whose private table differs (the table is private, so the mutant is built in memory)' {

        BeforeAll {
            function Get-ReasonOfChain {
                param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$Record)
                for ($exception = $Record.Exception; $null -ne $exception; $exception = $exception.InnerException) {
                    if ($null -ne $exception.PSObject.Properties['Reason']) { return [string]$exception.Reason }
                }
                ''
            }
        }

        It 'a table that keeps a hyphen in a result name is refused with the reason invalid-name' {
            $text = Get-Content -LiteralPath $script:ModulePath -Raw
            $find = "'forge_expires_utc'"
            [regex]::Matches($text, [regex]::Escape($find)).Count | Should -Be 1 -Because 'the table is the one place that spells the name'
            $mutant = New-Module -Name 'ForgeRunTagMutantHyphen' -ScriptBlock ([scriptblock]::Create($text.Replace($find, "'forge-expires-utc'"))) -AsCustomObject
            $thrown = Get-ThrownError { $mutant.'ConvertTo-ContainerMetadata'(@{ 'forge-expires-utc' = 'x' }) | Out-Null }
            $thrown | Should -Not -BeNullOrEmpty
            Get-ReasonOfChain -Record $thrown | Should -BeExactly 'invalid-name'
        }

        It 'the unmutated module accepts the same key (the control of the mutant above)' {
            $text = Get-Content -LiteralPath $script:ModulePath -Raw
            $control = New-Module -Name 'ForgeRunTagControl' -ScriptBlock ([scriptblock]::Create($text)) -AsCustomObject
            $result = $control.'ConvertTo-ContainerMetadata'(@{ 'forge-expires-utc' = 'x' })
            $result['forge_expires_utc'] | Should -BeExactly 'x'
        }
    }
}
