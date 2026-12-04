#Requires -Version 7.4
#Requires -Modules Pester

# The manifest validator and the restore resolver read the same manifest the same way.
# Test-ManifestExtension and Resolve-RestorePlan run over ONE table of manifests. The table is data and never computed by the code under test: for each row it says what the validator answers, which
# warnings it gives, which source the resolver reads, and which of the two fields (spec.source.backupProvider, spec.source.backupPartner) the error of each side names. "The same verdict" is: the
# validator says valid exactly when the resolver resolves. "The same warning" is: the same list of texts, compared ordinally, so the deprecation text lives in two modules and cannot drift.
# "The error subject" is the set of the two fields that an error names: the resolver names every field that the validator names (a disagreement names both). The first group is the rows on which the
# two agree. The second group pins where they differ today: the resolver validates no value (a text that is not blank is a provider as it stands, a blank one is no provider),
# the validator checks every one; when either side changes, a row of the second group goes red and moves to the first. Every comparison of text here is an ordinal Equals: -ceq ignores a zero-width
# space and a soft hyphen on this machine, which is the trap that the rows with those characters set.

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    $deprecation = "'backupPartner' is deprecated, use 'backupProvider'"
    # The note of the three rows on which an equal pair behaves like the lone field.
    $moved = 'A lone malformed backupProvider already resolves (see bare-prefix-alone and unknown-alone), so reading an equal pair as one provider only makes it behave like the lone field.'
    # The fields that an error names, sorted as Get-NamedField gives them.
    $none = @()
    $partnerField = @('backupPartner')
    $providerField = @('backupProvider')
    $bothField = @('backupPartner', 'backupProvider')

    # The rows on which the validator and the resolver give the same answer. Source is the text that the resolver has to read, which the descriptor of the test lists (nothing when the row is refused).
    $script:SameRow = @(
        @{ Id = 'agree'; Label = 'the pair agrees: partner:litware and litware'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $true; Source = 'partner:litware'; Warning = @($deprecation); ValidatorField = $none; ResolverField = $none }
        @{ Id = 'provider-only-partner'; Label = 'a provider that is a partner, and no partner field'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $false; Partner = ''; PartnerAs = 'text'; Valid = $true; Source = 'partner:litware'; Warning = @(); ValidatorField = $none; ResolverField = $none }
        @{ Id = 'provider-only-builtin'; Label = 'a built-in provider, and no partner field'; HasProvider = $true; Provider = 'azure-backup'; HasPartner = $false; Partner = ''; PartnerAs = 'text'; Valid = $true; Source = 'azure-backup'; Warning = @(); ValidatorField = $none; ResolverField = $none }
        @{ Id = 'partner-only'; Label = 'the partner field only'; HasProvider = $false; Provider = ''; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $true; Source = 'partner:litware'; Warning = @($deprecation); ValidatorField = $none; ResolverField = $none }
        @{ Id = 'disagree'; Label = 'the pair disagrees: partner:litware and tailspin'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = 'tailspin'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $bothField; ResolverField = $bothField }
        @{ Id = 'neither'; Label = 'neither field'; HasProvider = $false; Provider = ''; HasPartner = $false; Partner = ''; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @(); ValidatorField = $bothField; ResolverField = $bothField }
        @{ Id = 'builtin-with-partner'; Label = 'a provider that is another built-in, with a partner'; HasProvider = $true; Provider = 'azure-backup'; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $bothField; ResolverField = $bothField }
        @{ Id = 'partner-case'; Label = 'the agreeing pair with the partner in another letter case: partner:litware and Litware'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = 'Litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $partnerField; ResolverField = $bothField }
        @{ Id = 'prefix-case'; Label = 'the agreeing pair with the prefix in another letter case: Partner:litware and litware'; HasProvider = $true; Provider = 'Partner:litware'; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $providerField; ResolverField = $bothField }
        @{ Id = 'zwsp-partner'; Label = 'the agreeing pair with a zero-width space (U+200B) inside the partner'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = "coh${zeroWidth}esity"; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $partnerField; ResolverField = $bothField }
        @{ Id = 'zwsp-provider'; Label = 'the agreeing pair with a zero-width space (U+200B) inside the provider'; HasProvider = $true; Provider = "partner:coh${zeroWidth}esity"; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $providerField; ResolverField = $bothField }
        @{ Id = 'shy-partner'; Label = 'the agreeing pair with a soft hyphen (U+00AD) inside the partner'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = "co${softHyphen}hesity"; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $partnerField; ResolverField = $bothField }
        @{ Id = 'shy-provider'; Label = 'the agreeing pair with a soft hyphen (U+00AD) inside the provider'; HasProvider = $true; Provider = "partner:co${softHyphen}hesity"; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $providerField; ResolverField = $bothField }
        @{ Id = 'space-before-provider'; Label = 'the agreeing pair with a space in front of the provider'; HasProvider = $true; Provider = ' partner:litware'; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $providerField; ResolverField = $bothField }
        @{ Id = 'space-after-provider'; Label = 'the agreeing pair with a space behind the provider'; HasProvider = $true; Provider = 'partner:litware '; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $providerField; ResolverField = $bothField }
        @{ Id = 'space-before-partner'; Label = 'the agreeing pair with a space in front of the partner'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = ' litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $partnerField; ResolverField = $bothField }
        @{ Id = 'space-after-partner'; Label = 'the agreeing pair with a space behind the partner'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = 'litware '; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $partnerField; ResolverField = $bothField }
        @{ Id = 'bare-prefix-with-partner'; Label = 'a provider that is partner: with nothing after it, and a partner'; HasProvider = $true; Provider = 'partner:'; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Valid = $false; Source = ''; Warning = @($deprecation); ValidatorField = $providerField; ResolverField = $bothField }
    )

    # The rows on which they differ today. Valid is what the validator says (always false here) and the resolver always resolves; Source is the text that it reads, Warning what it warns with, and
    # ValidatorWarning what the validator warns with (the validator warns for every partner field that is there, whatever it holds).
    $script:DifferenceRow = @(
        @{ Id = 'blank-partner'; Note = ''; Label = 'a partner that is whitespace only, next to a provider that is a partner'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = '   '; PartnerAs = 'text'; Source = 'partner:litware'; Warning = @(); ValidatorWarning = @($deprecation); ValidatorField = $partnerField }
        @{ Id = 'empty-partner'; Note = ''; Label = 'a partner that is the empty text'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = ''; PartnerAs = 'text'; Source = 'partner:litware'; Warning = @(); ValidatorWarning = @($deprecation); ValidatorField = $partnerField }
        @{ Id = 'null-partner'; Note = ''; Label = 'a partner that is null'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = ''; PartnerAs = 'null'; Source = 'partner:litware'; Warning = @(); ValidatorWarning = @($deprecation); ValidatorField = $partnerField }
        @{ Id = 'list-partner'; Note = ''; Label = 'a partner that is a list of one id'; HasProvider = $true; Provider = 'partner:litware'; HasPartner = $true; Partner = 'litware'; PartnerAs = 'list'; Source = 'partner:litware'; Warning = @(); ValidatorWarning = @($deprecation); ValidatorField = $partnerField }
        @{ Id = 'blank-partner-builtin'; Note = ''; Label = 'a partner that is whitespace only, next to a built-in provider'; HasProvider = $true; Provider = 'azure-backup'; HasPartner = $true; Partner = '   '; PartnerAs = 'text'; Source = 'azure-backup'; Warning = @(); ValidatorWarning = @($deprecation); ValidatorField = $partnerField }
        @{ Id = 'blank-provider'; Note = ''; Label = 'a provider that is whitespace only, next to a partner'; HasProvider = $true; Provider = '   '; HasPartner = $true; Partner = 'litware'; PartnerAs = 'text'; Source = 'partner:litware'; Warning = @($deprecation); ValidatorWarning = @($deprecation); ValidatorField = $providerField }
        @{ Id = 'bare-prefix-alone'; Note = ''; Label = 'a provider that is partner: with nothing after it, and no partner'; HasProvider = $true; Provider = 'partner:'; HasPartner = $false; Partner = ''; PartnerAs = 'text'; Source = 'partner:'; Warning = @(); ValidatorWarning = @(); ValidatorField = $providerField }
        @{ Id = 'unknown-alone'; Note = ''; Label = 'a provider that no list names, and no partner'; HasProvider = $true; Provider = 'nonsense'; HasPartner = $false; Partner = ''; PartnerAs = 'text'; Source = 'nonsense'; Warning = @(); ValidatorWarning = @(); ValidatorField = $providerField }
        @{ Id = 'equal-capitals'; Note = $moved; Label = 'an equal pair of ids that are not lower case: partner:Litware and Litware'; HasProvider = $true; Provider = 'partner:Litware'; HasPartner = $true; Partner = 'Litware'; PartnerAs = 'text'; Source = 'partner:Litware'; Warning = @($deprecation); ValidatorWarning = @($deprecation); ValidatorField = $bothField }
        @{ Id = 'equal-zwsp'; Note = $moved; Label = 'an equal pair that carries a zero-width space (U+200B) in both'; HasProvider = $true; Provider = "partner:coh${zeroWidth}esity"; HasPartner = $true; Partner = "coh${zeroWidth}esity"; PartnerAs = 'text'; Source = "partner:coh${zeroWidth}esity"; Warning = @($deprecation); ValidatorWarning = @($deprecation); ValidatorField = $bothField }
        @{ Id = 'equal-space'; Note = $moved; Label = 'an equal pair that carries a space in front of the id in both'; HasProvider = $true; Provider = 'partner: litware'; HasPartner = $true; Partner = ' litware'; PartnerAs = 'text'; Source = 'partner: litware'; Warning = @($deprecation); ValidatorWarning = @($deprecation); ValidatorField = $bothField }
    )

    # The rows that the table has to hold, by id: a table that lost a row would go on running the others.
    $script:RequiredRow = @(
        @{ Required = @('agree', 'disagree', 'provider-only-builtin', 'partner-only', 'neither', 'partner-case', 'zwsp-partner', 'zwsp-provider', 'space-before-provider', 'space-after-provider', 'space-before-partner', 'space-after-partner', 'blank-partner', 'bare-prefix-with-partner', 'builtin-with-partner'); Present = @(@($script:SameRow) + @($script:DifferenceRow) | ForEach-Object { $_.Id }) }
    )

    # The one row whose two errors are compared as sentences (one fact, one text): the pair that disagrees. The manifest is the row of the table, not a second copy of it.
    $script:SentenceRow = @($script:SameRow | Where-Object { [string]::Equals($_.Id, 'disagree', [System.StringComparison]::Ordinal) })
}

BeforeAll {
    # CI runs every file of tests/unit in one Pester process: this file removes only the modules that it loaded itself.
    $script:LoadedBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    Import-Module (Join-Path $script:LibDir 'ManifestExtension.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -ErrorAction Stop

    function New-ParityManifest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([bool]$HasProvider, [string]$Provider, [bool]$HasPartner, [string]$Partner, [string]$PartnerAs)
        $members = [ordered]@{}
        if ($HasProvider) { $members['backupProvider'] = $Provider }
        if ($HasPartner) {
            if ([string]::Equals($PartnerAs, 'null', [System.StringComparison]::Ordinal)) { $members['backupPartner'] = $null }
            elseif ([string]::Equals($PartnerAs, 'list', [System.StringComparison]::Ordinal)) { $members['backupPartner'] = @($Partner) }
            else { $members['backupPartner'] = $Partner }
        }
        [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]$members } }
    }

    # The resolver on one manifest: the one provider 'p' lists the source that the table names, so a resolved source shows as chosen. Never throws.
    function Resolve-ParitySource {
        param([Parameter(Mandatory)][pscustomobject]$Manifest, [Parameter(Mandatory)][string]$Source)
        $answer = [ordered]@{ Resolves = $false; Chosen = ''; Warning = [string[]]@(); Message = '' }
        $row = [pscustomobject]@{ id = 'p'; stage = 'restore'; enabled = $true; mode = 'gate'; required = $false; options = [pscustomobject]@{}; source = 'default'; reason = '' }
        $descriptor = [pscustomobject]@{
            id = 'p'; stage = 'restore'; class = 'restore-provider'; tier = 'P1'; maturity = 'ga'; native = $false
            prerequisites = @([pscustomobject]@{ id = 'backup-provider'; kind = 'customer-config'; description = 'The backup source'; values = @($Source) })
            implementation = [pscustomobject]@{ script = 'p.ps1' }
        }
        try {
            $plan = Resolve-RestorePlan -Manifest $Manifest -Profile @($row) -Descriptor @($descriptor)
            $answer.Resolves = $true
            $answer.Chosen = [string]$plan.chosen
            $answer.Warning = [string[]]@($plan.warnings)
        }
        catch { $answer.Message = $_.Exception.Message }
        [pscustomobject]$answer
    }

    # The fields that a text names, as the sorted list.
    function Get-NamedField {
        [OutputType([string[]])]
        param([AllowEmptyString()][string]$Text)
        [string[]]@(@('backupPartner', 'backupProvider') | Where-Object { $Text.Contains($_, [System.StringComparison]::Ordinal) })
    }

    # Two lists of texts are the same when they have the same length and each pair is equal ordinally (never -ceq: it ignores a zero-width space).
    function Test-SameText {
        [OutputType([bool])]
        param([AllowEmptyCollection()][string[]]$Left, [AllowEmptyCollection()][string[]]$Right)
        if (@($Left).Count -ne @($Right).Count) { return $false }
        for ($index = 0; $index -lt @($Left).Count; $index++) {
            if (-not [string]::Equals($Left[$index], $Right[$index], [System.StringComparison]::Ordinal)) { return $false }
        }
        $true
    }
}

AfterAll {
    foreach ($name in @('RestoreProvider', 'ManifestExtension')) {
        if ($name -notin $script:LoadedBefore) { Remove-Module -Name $name -ErrorAction SilentlyContinue }
    }
}

Describe 'the manifest validator and the restore resolver on the same manifests' {

    Context 'the table' {

        It 'holds every required row, once' -ForEach $script:RequiredRow {
            foreach ($id in $Required) { $Present | Should -Contain $id -Because "the table has to hold the row '$id'" }
            @($Present | Select-Object -Unique).Count | Should -Be @($Present).Count -Because 'an id names one row'
        }
    }

    Context 'the rows on which they give the same answer' {

        It '<Id>: <Label>: valid for both or refused by both, the same warnings, an error about the same fields' -ForEach $script:SameRow {
            $manifest = New-ParityManifest -HasProvider $HasProvider -Provider $Provider -HasPartner $HasPartner -Partner $Partner -PartnerAs $PartnerAs
            $validator = Test-ManifestExtension -Manifest $manifest
            $resolver = Resolve-ParitySource -Manifest $manifest -Source $(if ($Valid) { $Source } else { 'unused' })

            $validator.valid | Should -Be $Valid -Because "the table says what the validator answers; it said: $(@($validator.errors) -join ' | ')"
            $resolver.Resolves | Should -Be $validator.valid -Because "the resolver has to resolve exactly the manifests that the validator accepts (G1a-4); it said: $($resolver.Message)"
            Test-SameText -Left @($validator.warnings) -Right $Warning | Should -BeTrue -Because "the validator warns with the list in the table; it gave: $(@($validator.warnings) -join ' | ')"
            if ($Valid) {
                $resolver.Chosen | Should -BeExactly 'p' -Because 'the resolver reads the source that the table names, and the provider that lists it is chosen'
                Test-SameText -Left $resolver.Warning -Right @($validator.warnings) | Should -BeTrue -Because "the two modules give one text for the deprecation; the resolver gave: $($resolver.Warning -join ' | ')"
            }
            else {
                $resolver.Message | Should -Not -BeNullOrEmpty -Because 'the resolver refuses with an error'
                $namedByValidator = Get-NamedField -Text (@($validator.errors) -join ' ')
                $namedByResolver = Get-NamedField -Text $resolver.Message
                ($namedByValidator -join '+') | Should -BeExactly ($ValidatorField -join '+') -Because 'the table says which fields the errors of the validator name'
                ($namedByResolver -join '+') | Should -BeExactly ($ResolverField -join '+') -Because 'the table says which fields the error of the resolver names'
                foreach ($field in $namedByValidator) { $namedByResolver | Should -Contain $field -Because "the error of the resolver names every field that the validator's names ($field)" }
            }
        }
    }

    Context 'the rows on which they differ today (second finding G1a-4b: the resolver validates no value)' {

        It '<Id>: <Label>: the validator refuses it and the resolver reads it as it stands' -ForEach $script:DifferenceRow {
            $manifest = New-ParityManifest -HasProvider $HasProvider -Provider $Provider -HasPartner $HasPartner -Partner $Partner -PartnerAs $PartnerAs
            $validator = Test-ManifestExtension -Manifest $manifest
            $resolver = Resolve-ParitySource -Manifest $manifest -Source $Source

            $validator.valid | Should -BeFalse -Because 'the validator refuses a value that is not a good id or a listed provider'
            Test-SameText -Left @($validator.warnings) -Right $ValidatorWarning | Should -BeTrue -Because "the validator warns for every partner field that is there; it gave: $(@($validator.warnings) -join ' | ')"
            ((Get-NamedField -Text (@($validator.errors) -join ' ')) -join '+') | Should -BeExactly ($ValidatorField -join '+') -Because 'the table says which fields the errors of the validator name'
            $resolver.Resolves | Should -BeTrue -Because "the resolver resolves a value that it does not validate. If it refuses this row now, the difference is closed: move the row to the rows that agree. $Note It said: $($resolver.Message)"
            $resolver.Chosen | Should -BeExactly 'p' -Because 'the source that it reads is the text of the table, as it stands'
            Test-SameText -Left $resolver.Warning -Right $Warning | Should -BeTrue -Because "the resolver warns with the list in the table; it gave: $($resolver.Warning -join ' | ')"
        }
    }

    Context 'the sentence of a disagreement (one fact, one text)' {

        It '<Id>: the error of the resolver starts with the first sentence of the error of the validator for the same manifest, compared ordinally' -ForEach $script:SentenceRow {
            $manifest = New-ParityManifest -HasProvider $HasProvider -Provider $Provider -HasPartner $HasPartner -Partner $Partner -PartnerAs $PartnerAs
            $validator = Test-ManifestExtension -Manifest $manifest
            $resolver = Resolve-ParitySource -Manifest $manifest -Source 'unused'

            $namingBoth = @($validator.errors | Where-Object { @(Get-NamedField -Text $_).Count -eq 2 })
            $namingBoth.Count | Should -Be 1 -Because "the validator gives one error that names both fields for this pair; it gave: $(@($validator.errors) -join ' | ')"
            # The sentence comes from the output of the validator, never from a copy in this file, so the row goes red when either module changes its words. It ends at the first full stop that is
            # followed by white space or by the end of the text: the full stops inside spec.source.backupProvider are followed by a letter.
            $sentence = [regex]::Match([string]$namingBoth[0], '\A.*?\.(?=\s|\z)', [System.Text.RegularExpressions.RegexOptions]::Singleline).Value
            ((Get-NamedField -Text $sentence) -join '+') | Should -BeExactly ($ValidatorField -join '+') -Because "the sentence taken from the validator has to name the fields of the table, or the row would compare nothing; it took: '$sentence'"
            $resolver.Resolves | Should -BeFalse -Because 'the resolver refuses a pair that disagrees'
            $resolver.Message.StartsWith($sentence, [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the two modules say one text for one fact; the validator said: '$sentence', the resolver said: '$($resolver.Message)'"
        }
    }
}
