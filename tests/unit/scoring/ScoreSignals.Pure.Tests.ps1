#Requires -Version 7.4

# ScoreSignals.psm1, the pure core: the constants block against its sources, the rules that the three modules share (the next link, the text of a title, the resource type, the severity
# tables, the options, the prerequisite row, the subscription id, the failure policy and the builder of a result). Nothing here calls Azure: the functions are pure. No member path of an answer of
# Advisor or of the secure scores is a live observation of a signal module: the paths were read once, read-only, in a live subscription (on 2026-11-11 and 2026-11-12), and the first enabled run checks them again.

BeforeDiscovery {
    $script:TitleKept = @(
        @{ Title = 'an ordinary sentence'; Text = 'Deploy the virtual machine across availability zones'; Expected = 'Deploy the virtual machine across availability zones' }
        @{ Title = 'one character'; Text = 'x'; Expected = 'x' }
        @{ Title = 'a text of 200 characters that ends in a space (the space is cut off, so the title has 199)'; Text = ('abcdefghi ' * 20); Expected = ('abcdefghi ' * 20).Trim() }
        @{ Title = 'a text with spaces around it (they are cut off)'; Text = '  Enable backup  '; Expected = 'Enable backup' }
        @{ Title = 'a word of 19 letters'; Text = 'Abcdefghijklmnopqrs is a word'; Expected = 'Abcdefghijklmnopqrs is a word' }
        @{ Title = 'a resource type'; Text = 'Microsoft.Compute/virtualMachines'; Expected = 'Microsoft.Compute/virtualMachines' }
        @{ Title = 'a version number'; Text = 'Use TLS 1.2 or later'; Expected = 'Use TLS 1.2 or later' }
        @{ Title = 'punctuation'; Text = 'Enable zone redundancy (ZRS), if possible: it costs more'; Expected = 'Enable zone redundancy (ZRS), if possible: it costs more' }
        @{ Title = 'the word subscription with no path'; Text = 'Move the subscription to a management group'; Expected = 'Move the subscription to a management group' }
        @{ Title = 'an at sign between spaces'; Text = 'Call the on-call group @ night'; Expected = 'Call the on-call group @ night' }
        @{ Title = 'a letter with an accent'; Text = ('Enable the ' + [char]0xE9 + 'quipe alert'); Expected = ('Enable the ' + [char]0xE9 + 'quipe alert') }
        @{ Title = 'a dotted number with three parts'; Text = 'Upgrade to version 1.27.3 of the cluster'; Expected = 'Upgrade to version 1.27.3 of the cluster' }
    )
    $script:TitleRefused = @(
        @{ Title = '$null'; Text = $null }
        @{ Title = 'the empty text'; Text = '' }
        @{ Title = 'white space only'; Text = '   ' }
        @{ Title = 'a text of 201 characters'; Text = (('abcdefghi ' * 20) + 'x') }
        @{ Title = 'a text of 201 characters with spaces around it that are cut off first'; Text = ('  ' + ('abcdefghi ' * 20).Trim() + 'xy  ') }
        @{ Title = 'a tab inside'; Text = "Enable`tbackup" }
        @{ Title = 'a line feed inside'; Text = "Enable`nbackup" }
        @{ Title = 'a carriage return inside'; Text = "Enable`rbackup" }
        @{ Title = 'a bell character'; Text = ('Enable' + [char]7 + 'backup') }
        @{ Title = 'a delete character'; Text = ('Enable' + [char]0x7F + 'backup') }
        @{ Title = 'a zero-width space'; Text = ('Enable' + [char]0x200B + 'backup') }
        @{ Title = 'a soft hyphen'; Text = ('Enable' + [char]0xAD + 'backup') }
        @{ Title = 'a GUID'; Text = 'Fix 00000000-0000-0000-0000-000000000006 now' }
        @{ Title = 'a GUID in capitals'; Text = 'Fix 00000000-0000-0000-0000-00000000000A now' }
        @{ Title = 'a GUID alone'; Text = '00000000-0000-0000-0000-000000000006' }
        @{ Title = 'a subscription path'; Text = 'Move /subscriptions/abc to a group' }
        @{ Title = 'a subscription path in capitals'; Text = 'Move /SUBSCRIPTIONS/abc to a group' }
        @{ Title = 'a URL with a scheme'; Text = 'Read https://example.org/page first' }
        @{ Title = 'a scheme of another kind'; Text = 'Open ftp://example.org first' }
        @{ Title = 'an email address'; Text = 'Contact ops@example.org first' }
        @{ Title = 'an at sign between two letters'; Text = 'a@b' }
        @{ Title = 'an IPv4 address'; Text = 'Open the port on 192.0.2.4 first' }
        @{ Title = 'an IPv4 address alone'; Text = '192.0.2.1' }
        @{ Title = 'a host name'; Text = 'Check name.database.example.org first' }
        @{ Title = 'a host name of three labels'; Text = 'foo.bar.baz' }
        @{ Title = 'a run of 20 letters'; Text = 'Key abcdefghijklmnopqrst here' }
        @{ Title = 'a run of 20 digits'; Text = 'Key 12345678901234567890 here' }
        @{ Title = 'a run of 32 hexadecimal digits'; Text = 'Key 0123456789abcdef0123456789abcdef here' }
        @{ Title = 'a run of 20 mixed letters and digits'; Text = 'Key a1b2c3d4e5f6g7h8i9j0 here' }
        @{ Title = 'a number'; Text = 5 }
        @{ Title = 'a Boolean'; Text = $true }
        @{ Title = 'a list of one text'; Text = @('Enable backup') }
        @{ Title = 'an object'; Text = ([pscustomobject]@{ text = 'Enable backup' }) }
    )

    $script:TypeKept = @(
        @{ Title = 'a virtual machine'; Text = 'Microsoft.Compute/virtualMachines' }
        @{ Title = 'a type in capitals'; Text = 'MICROSOFT.NETWORK/VIRTUALNETWORKS' }
        @{ Title = 'a type of a namespace that does not exist'; Text = 'Microsoft.Networking/virtualNetworks' }
        @{ Title = 'a type of two type segments'; Text = 'Microsoft.Sql/servers/databases' }
        @{ Title = 'a type of three type segments'; Text = 'Microsoft.Sql/servers/databases/transparentDataEncryption' }
        @{ Title = 'a type in lower case'; Text = 'microsoft.web/sites' }
        @{ Title = 'a namespace with one dot'; Text = 'Microsoft.App/containerApps' }
        @{ Title = 'the longest real type name'; Text = 'Microsoft.Network/applicationGatewayWebApplicationFirewallPolicies' }
    )
    $script:TypeRefused = @(
        @{ Title = '$null'; Text = $null }
        @{ Title = 'the empty text'; Text = '' }
        @{ Title = 'a number'; Text = 5 }
        @{ Title = 'a name with no slash'; Text = 'vm-synthetic-01' }
        @{ Title = 'a namespace with no type'; Text = 'Microsoft.Compute' }
        @{ Title = 'a namespace and a slash'; Text = 'Microsoft.Compute/' }
        @{ Title = 'a type with no namespace'; Text = '/virtualMachines' }
        @{ Title = 'an empty segment'; Text = 'Microsoft.Compute//virtualMachines' }
        @{ Title = 'a resource id'; Text = '/subscriptions/abc/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm' }
        @{ Title = 'a space inside'; Text = 'Microsoft.Compute/virtual Machines' }
        @{ Title = 'a trailing space'; Text = 'Microsoft.Compute/virtualMachines ' }
        @{ Title = 'a leading space'; Text = ' Microsoft.Compute/virtualMachines' }
        @{ Title = 'a GUID as a segment'; Text = 'Microsoft.Compute/00000000-0000-0000-0000-000000000007' }
        @{ Title = 'four type segments'; Text = 'Microsoft.Sql/servers/databases/extensions/more' }
        @{ Title = 'a segment that starts with a digit'; Text = 'Microsoft.Compute/1virtualMachines' }
        @{ Title = 'a line feed'; Text = "Microsoft.Compute/virtual`nMachines" }
        @{ Title = 'a zero-width space'; Text = ('Microsoft.Compute/virtual' + [char]0x200B + 'Machines') }
        @{ Title = 'a text of 101 characters'; Text = ('Microsoft.Compute/' + ('a' * 83)) }
        @{ Title = 'a list of one type'; Text = @('Microsoft.Compute/virtualMachines') }
    )

    $script:ImpactAdvisor = @(
        @{ Title = 'High'; Impact = 'High'; Severity = 'medium' }
        @{ Title = 'Medium'; Impact = 'Medium'; Severity = 'low' }
        @{ Title = 'Low'; Impact = 'Low'; Severity = 'info' }
        @{ Title = 'high in lower case'; Impact = 'high'; Severity = 'info' }
        @{ Title = 'HIGH in capitals'; Impact = 'HIGH'; Severity = 'info' }
        @{ Title = 'Critical'; Impact = 'Critical'; Severity = 'info' }
        @{ Title = 'None'; Impact = 'None'; Severity = 'info' }
        @{ Title = 'High with a trailing space'; Impact = 'High '; Severity = 'info' }
        @{ Title = 'High with a zero-width space'; Impact = ('High' + [char]0x200B); Severity = 'info' }
        @{ Title = 'the empty text'; Impact = ''; Severity = 'info' }
        @{ Title = '$null'; Impact = $null; Severity = 'info' }
        @{ Title = 'a number'; Impact = 1; Severity = 'info' }
        @{ Title = 'a Boolean'; Impact = $true; Severity = 'info' }
        @{ Title = 'a list of one word'; Impact = @('High'); Severity = 'info' }
    )
    $script:ImpactFile = @(
        @{ Title = 'high'; Impact = 'high'; Severity = 'medium' }
        @{ Title = 'medium'; Impact = 'medium'; Severity = 'low' }
        @{ Title = 'low'; Impact = 'low'; Severity = 'info' }
        @{ Title = 'High in capitals'; Impact = 'High'; Severity = 'info' }
        @{ Title = 'critical'; Impact = 'critical'; Severity = 'info' }
        @{ Title = '$null'; Impact = $null; Severity = 'info' }
    )

    $script:SubscriptionOk = @(
        @{ Title = 'a lower-case GUID'; Value = '00000000-0000-0000-0000-000000000006'; Expected = '00000000-0000-0000-0000-000000000006' }
        @{ Title = 'the all-zero GUID'; Value = '00000000-0000-0000-0000-000000000000'; Expected = '00000000-0000-0000-0000-000000000000' }
        @{ Title = 'a GUID in capitals, which is written in lower case'; Value = '00000000-0000-0000-0000-00000000000A'; Expected = '00000000-0000-0000-0000-00000000000a' }
    )
    $script:SubscriptionRefused = @(
        @{ Title = 'a GUID with braces'; Value = '{00000000-0000-0000-0000-000000000006}' }
        @{ Title = 'a GUID with no hyphens'; Value = '11111111222243338444555555555555' }
        @{ Title = 'a GUID with a trailing space'; Value = '00000000-0000-0000-0000-000000000006 ' }
        @{ Title = 'a GUID with a path after it'; Value = '00000000-0000-0000-0000-000000000006/providers' }
        @{ Title = 'a GUID with a query after it'; Value = '00000000-0000-0000-0000-000000000006?x=1' }
        @{ Title = 'a word'; Value = 'not-a-guid' }
        @{ Title = 'a text of 36 characters that has a letter that is no hexadecimal digit'; Value = '1111111g-2222-4333-8444-555555555555' }
        @{ Title = 'a text of 36 characters whose hyphens are in the wrong places'; Value = '1111111122-22-4333-8444-555555555555' }
        @{ Title = 'the empty text'; Value = '' }
        @{ Title = '$null'; Value = $null }
        @{ Title = 'a number'; Value = 5 }
        @{ Title = 'a [guid] object'; Value = [guid]'00000000-0000-0000-0000-000000000006' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-SignalModule
    $script:RepoRoot = Get-SignalRepoRoot
    $script:ModulePath = Get-SignalLibPath -Name 'ScoreSignals'
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    $script:Definition = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'scoring' 'fixtures' 'score' 'definition.json'))) -Depth 20
    $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'))) -Depth 20
    function Get-SignalCodeOutside {
        # The text of the module without its constants block, its help blocks and its comments: what the pattern tests read.
        param([Parameter(Mandatory)][string]$Text)
        $start = $Text.IndexOf('# ---- constants block', [System.StringComparison]::Ordinal)
        $end = $Text.IndexOf('# ---- end of the constants block', [System.StringComparison]::Ordinal)
        $outside = $Text.Substring(0, $start) + $Text.Substring($end)
        $outside = [regex]::Replace($outside, '(?s)<#.*?#>', '')
        [regex]::Replace($outside, '(?m)^\s*#.*$', '')
    }
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'the constants block of the module against its sources' {

    It 'holds the ids of the three modules, which are the ids that corroborationModules of definition.json lists, the stage, the class, the maturity and the version' {
        $ids = InModuleScope ScoreSignals { @($script:WaraModuleId, $script:AdvisorModuleId, $script:SecureScoreModuleId) }
        @($ids | Sort-Object) | Should -Be @($script:Definition.corroborationModules | Sort-Object)
        $ids | Should -Be @('wara-benchmark', 'advisor-signal', 'secure-score-signal')
        (InModuleScope ScoreSignals { $script:ResultStage }) | Should -BeExactly 'score'
        (InModuleScope ScoreSignals { $script:ResultClass }) | Should -BeExactly 'metrics-collector'
        (InModuleScope ScoreSignals { $script:ResultMaturity }) | Should -BeExactly 'ga'
        (InModuleScope ScoreSignals { $script:ResultVersion }) | Should -BeExactly '1.0.0'
    }

    It 'holds the two api-versions of the library, one named constant each, written as dates' {
        (InModuleScope ScoreSignals { $script:AdvisorApiVersion }) | Should -BeExactly '2025-01-01'
        (InModuleScope ScoreSignals { $script:SecureScoreApiVersion }) | Should -BeExactly '2020-01-01'
        (InModuleScope ScoreSignals { $script:AdvisorApiVersion }) | Should -MatchExactly '\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z'
        (InModuleScope ScoreSignals { $script:SecureScoreApiVersion }) | Should -MatchExactly '\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z'
    }

    It 'holds the category word of Advisor, HighAvailability, and the filter text that is built from it, and the two paths below the subscription' {
        (InModuleScope ScoreSignals { $script:AdvisorCategory }) | Should -BeExactly 'HighAvailability'
        (InModuleScope ScoreSignals { $script:AdvisorFilter }) | Should -BeExactly "Category eq 'HighAvailability'"
        (InModuleScope ScoreSignals { $script:FilterParameter }) | Should -BeExactly '$filter'
        (InModuleScope ScoreSignals { $script:AdvisorPathSuffix }) | Should -BeExactly '/providers/Microsoft.Advisor/recommendations'
        (InModuleScope ScoreSignals { $script:SecureScorePathSuffix }) | Should -BeExactly '/providers/Microsoft.Security/secureScores'
    }

    It 'holds the bounds of the plan: 500 items, 50 pages for Advisor, 5 for the secure scores, a file of 5,242,880 bytes, a path of 512 characters, a title of 200 characters' {
        (InModuleScope ScoreSignals { $script:MaxItems }) | Should -Be 500
        (InModuleScope ScoreSignals { $script:AdvisorMaxPages }) | Should -Be 50
        (InModuleScope ScoreSignals { $script:SecureScoreMaxPages }) | Should -Be 5
        (InModuleScope ScoreSignals { $script:MaxFileBytes }) | Should -Be 5242880
        (InModuleScope ScoreSignals { $script:MaxResultPathLength }) | Should -Be 512
        (InModuleScope ScoreSignals { $script:TitleMaxLength }) | Should -Be 200
    }

    It 'holds the range and the default of timeoutMinutes, which are the numbers of the descriptors (they only check it: the deadline is the one of the context)' {
        $range = InModuleScope ScoreSignals { $script:TimeoutMinutesRange }
        $range | Should -Be @(1, 240)
        (InModuleScope ScoreSignals { $script:DefaultTimeoutMinutes }) | Should -Be 15
    }

    It 'holds the severity table of Advisor (High gives medium, Medium gives low, Low gives info) and the table of the benchmark file (the same words in lower case), and no severity above medium in either' {
        $advisor = InModuleScope ScoreSignals { $script:AdvisorImpactSeverity }
        $file = InModuleScope ScoreSignals { $script:WaraImpactSeverity }
        @($advisor.Keys | Sort-Object) | Should -Be @('High', 'Low', 'Medium')
        @($file.Keys | Sort-Object) | Should -Be @('high', 'low', 'medium')
        $advisor['High'] | Should -BeExactly 'medium'
        $advisor['Medium'] | Should -BeExactly 'low'
        $advisor['Low'] | Should -BeExactly 'info'
        $file['high'] | Should -BeExactly 'medium'
        $file['medium'] | Should -BeExactly 'low'
        $file['low'] | Should -BeExactly 'info'
        foreach ($severity in @($advisor.Values) + @($file.Values) + @(InModuleScope ScoreSignals { $script:SeverityInfo })) { $severity | Should -BeIn @('medium', 'low', 'info') }
        $both = @($advisor.Values) + @($file.Values)
        $both | Should -Not -Contain 'critical'
        $both | Should -Not -Contain 'high'
    }

    It 'compares the words of both tables ordinally: a key in another letter case is another word' {
        $advisor = InModuleScope ScoreSignals { $script:AdvisorImpactSeverity }
        $advisor.ContainsKey('HIGH') | Should -BeFalse
        $advisor.ContainsKey('high') | Should -BeFalse
        ($advisor.Comparer -is [System.StringComparer]) | Should -BeTrue
        $advisor.Comparer.Equals('High', 'high') | Should -BeFalse
    }

    It 'lists the reasons that the signals add, input-format, item-limit and not-assessed, which the registry does not know, and uses the canonical ones as they are' {
        $added = InModuleScope ScoreSignals { $script:AddedReason }
        @($added | Sort-Object) | Should -Be @('input-format', 'item-limit', 'not-assessed')
        foreach ($reason in $added) { $script:Registry.unavailableReasons | Should -Not -Contain $reason }
        foreach ($reason in @('role', 'timeout', 'customer-config', 'engine-error')) { $script:Registry.unavailableReasons | Should -Contain $reason }
        (InModuleScope ScoreSignals { @($script:ReasonRole, $script:ReasonTimeout, $script:ReasonCustomerConfig, $script:ReasonEngineError) }) | Should -Be @('role', 'timeout', 'customer-config', 'engine-error')
    }

    It 'names the one built-in role of the two Azure reads, Reader, at the scope of the subscription' {
        (InModuleScope ScoreSignals { $script:RoleName }) | Should -BeExactly 'Reader'
        (InModuleScope ScoreSignals { $script:RoleScopeWord }) | Should -BeExactly 'subscription'
    }

    It 'finds no api-version date and none of the numbers of the bounds outside the constants block' {
        $start = $script:ModuleText.IndexOf('# ---- constants block', [System.StringComparison]::Ordinal)
        $end = $script:ModuleText.IndexOf('# ---- end of the constants block', [System.StringComparison]::Ordinal)
        $start | Should -BeGreaterThan 0
        $end | Should -BeGreaterThan $start
        $outside = Get-SignalCodeOutside -Text $script:ModuleText
        [regex]::IsMatch($outside, '\b20[0-9]{2}-[0-9]{2}-[0-9]{2}\b') | Should -BeFalse -Because 'an api-version is one named constant'
        foreach ($number in '500', '5242880', '512', '240', '200', '100', '50', '15') {
            [regex]::IsMatch($outside, "(?<![0-9.])$number(?![0-9.])") | Should -BeFalse -Because "the bound $number is a named constant of the block"
        }
    }

    It 'reads no other API than Advisor and the secure scores: no Activity Log, no Resource Graph, no Log Analytics and no other provider path' {
        $code = Get-SignalCodeOutside -Text $script:ModuleText
        $code | Should -Not -Match '(?i)Microsoft\.Insights|eventtypes|resourceGraph|operationalinsights|loganalytics'
        $paths = [regex]::Matches($script:ModuleText, '/providers/Microsoft\.[A-Za-z]+/[A-Za-z]+') | ForEach-Object { $_.Value }
        @($paths | Sort-Object -Unique) | Should -Be @('/providers/Microsoft.Advisor/recommendations', '/providers/Microsoft.Security/secureScores')
    }

    It 'says in the header what the module is for and that nothing here is a score' {
        $script:ModuleText | Should -Match '(?s)<#.*corroborat.*#>'
    }
}

Describe 'the source of the module obeys the rules of the group' {

    It 'requires pwsh 7.4, turns strict mode on, stops on an error, and imports its two libraries plainly through the folder of the module, with no -Force and no -Global' {
        $script:ModuleText | Should -Match '(?m)^#Requires -Version 7\.4'
        $script:ModuleText | Should -Match '(?m)^Set-StrictMode -Version Latest'
        $script:ModuleText | Should -Match "(?m)^\`$ErrorActionPreference = 'Stop'"
        $imports = @([regex]::Matches($script:ModuleText, '(?m)^Import-Module [^\r\n]*') | ForEach-Object { $_.Value })
        $imports | Should -HaveCount 2
        $imports[0] | Should -BeExactly "Import-Module (Join-Path `$PSScriptRoot 'ScanEngine.Common.psm1')"
        $imports[1] | Should -BeExactly "Import-Module (Join-Path `$PSScriptRoot 'StageModule.Common.psm1')"
        Get-SignalCodeOutside -Text $script:ModuleText | Should -Not -Match '(?i)\s-Force\b|\s-Global\b'
    }

    It 'is ASCII only, holds no Write-Host, no GUID literal and no empty catch' {
        [regex]::IsMatch($script:ModuleText, '[^\x00-\x7F]') | Should -BeFalse
        $script:ModuleText | Should -Not -Match 'Write-Host'
        [regex]::IsMatch($script:ModuleText, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | Should -BeFalse
        $script:ModuleText | Should -Not -Match 'catch\s*\{\s*\}'
    }

    It 'has CmdletBinding on every function' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        @($errors) | Should -HaveCount 0
        $functions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions.Count | Should -BeGreaterThan 10
        foreach ($function in $functions) {
            $attribute = @($function.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
            $attribute | Should -HaveCount 1 -Because "$($function.Name) has CmdletBinding"
        }
    }
}

Describe 'ConvertTo-SignalTitle: one rule for every text that reaches a result' {

    It 'keeps <Title>' -ForEach $script:TitleKept {
        $title = InModuleScope ScoreSignals -Parameters @{ Text = $Text } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'Azure Advisor recommendation' -Position 3 }
        $title | Should -BeExactly $Expected
    }

    It 'replaces <Title> with the fixed text and the position' -ForEach $script:TitleRefused {
        $title = InModuleScope ScoreSignals -Parameters @{ Text = $Text } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'Azure Advisor recommendation' -Position 3 }
        $title | Should -BeExactly 'Azure Advisor recommendation 3'
    }

    It 'writes the position in the invariant culture, as a plain number, and uses the fallback that it is given' {
        $text = InModuleScope ScoreSignals { ConvertTo-SignalTitle -Text $null -Fallback 'Well-Architected benchmark item' -Position 12 }
        $text | Should -BeExactly 'Well-Architected benchmark item 12'
        $text = InModuleScope ScoreSignals { ConvertTo-SignalTitle -Text 'x' -Fallback 'Well-Architected benchmark item' -Position 12 }
        $text | Should -BeExactly 'x'
    }

    It 'keeps a text of 199 and of 200 characters and refuses one of 201' {
        $at = ('abcdefghi ' * 19) + 'abcdefghi'
        $at.Length | Should -Be 199
        $edge = $at + 'x'
        $edge.Length | Should -Be 200
        (InModuleScope ScoreSignals -Parameters @{ Text = $at } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'F' -Position 1 }) | Should -BeExactly $at
        (InModuleScope ScoreSignals -Parameters @{ Text = $edge } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'F' -Position 1 }) | Should -BeExactly $edge
        $over = $edge + 'y'
        $over.Length | Should -Be 201
        (InModuleScope ScoreSignals -Parameters @{ Text = $over } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'F' -Position 1 }) | Should -BeExactly 'F 1'
    }

    It 'refuses the run of 20 and keeps the run of 19, for letters and for digits, in either letter case' {
        foreach ($sample in @(('a' * 20), ('A' * 20), ('0' * 20), ('aB3' * 7))) {
            (InModuleScope ScoreSignals -Parameters @{ Text = "x $sample y" } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'F' -Position 1 }) | Should -BeExactly 'F 1'
        }
        foreach ($sample in @(('a' * 19), ('A' * 19), ('0' * 19))) {
            (InModuleScope ScoreSignals -Parameters @{ Text = "x $sample y" } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'F' -Position 1 }) | Should -BeExactly "x $sample y"
        }
    }

    It 'keeps a sentence that holds a name as it is: the rule has no way to see a name inside a sentence, so the sources never pass a member that holds one (the tests of the three modules plant a name in each such member)' {
        $name = Get-SignalCanaryName -Prefix 'vm-'
        $title = InModuleScope ScoreSignals -Parameters @{ Text = "Enable backup for $name" } { param($Text) ConvertTo-SignalTitle -Text $Text -Fallback 'F' -Position 1 }
        $title | Should -BeExactly "Enable backup for $name"
    }
}

Describe 'ConvertTo-SignalResourceType: the type of a resource, and nothing that could be a name' {

    It 'keeps <Title>' -ForEach $script:TypeKept {
        $type = InModuleScope ScoreSignals -Parameters @{ Text = $Text } { param($Text) ConvertTo-SignalResourceType -Text $Text }
        $type | Should -BeExactly $Text
    }

    It 'gives $null for <Title>' -ForEach $script:TypeRefused {
        $type = InModuleScope ScoreSignals -Parameters @{ Text = $Text } { param($Text) ConvertTo-SignalResourceType -Text $Text }
        $type | Should -BeNullOrEmpty
    }

    It 'keeps a text of 100 characters and refuses one of 101' {
        $edge = 'Microsoft.Compute/' + ('a' * 82)
        $edge.Length | Should -Be 100
        (InModuleScope ScoreSignals -Parameters @{ Text = $edge } { param($Text) ConvertTo-SignalResourceType -Text $Text }) | Should -BeExactly $edge
        (InModuleScope ScoreSignals -Parameters @{ Text = ($edge + 'a') } { param($Text) ConvertTo-SignalResourceType -Text $Text }) | Should -BeNullOrEmpty
    }
}

Describe 'Get-SignalSeverity: the severity table, and never above medium' {

    It 'gives <Severity> for the Advisor impact <Title>' -ForEach $script:ImpactAdvisor {
        $severity = InModuleScope ScoreSignals -Parameters @{ Impact = $Impact } { param($Impact) Get-SignalSeverity -Impact $Impact -Table $script:AdvisorImpactSeverity }
        $severity | Should -BeExactly $Severity
    }

    It 'gives <Severity> for the benchmark impact <Title>' -ForEach $script:ImpactFile {
        $severity = InModuleScope ScoreSignals -Parameters @{ Impact = $Impact } { param($Impact) Get-SignalSeverity -Impact $Impact -Table $script:WaraImpactSeverity }
        $severity | Should -BeExactly $Severity
    }

    It 'never gives critical or high, whatever it is given' {
        $words = @('High', 'high', 'Critical', 'critical', 'Severe', 'Medium', 'Low', '', 'x')
        foreach ($word in $words) {
            $one = InModuleScope ScoreSignals -Parameters @{ Impact = $word } { param($Impact) Get-SignalSeverity -Impact $Impact -Table $script:AdvisorImpactSeverity }
            $two = InModuleScope ScoreSignals -Parameters @{ Impact = $word } { param($Impact) Get-SignalSeverity -Impact $Impact -Table $script:WaraImpactSeverity }
            $one | Should -BeIn @('medium', 'low', 'info')
            $two | Should -BeIn @('medium', 'low', 'info')
        }
    }
}

Describe 'Get-SignalSubscriptionId: the subscription of the context, as a lower-case GUID, or nothing' {

    It 'reads <Title>' -ForEach $script:SubscriptionOk {
        $context = [pscustomobject]@{ SubscriptionId = $Value }
        $id = InModuleScope ScoreSignals -Parameters @{ Context = $context } { param($Context) Get-SignalSubscriptionId -Context $Context }
        $id | Should -BeExactly $Expected
    }

    It 'gives nothing for <Title>' -ForEach $script:SubscriptionRefused {
        $context = [pscustomobject]@{ SubscriptionId = $Value }
        $id = InModuleScope ScoreSignals -Parameters @{ Context = $context } { param($Context) Get-SignalSubscriptionId -Context $Context }
        $id | Should -BeNullOrEmpty
    }

    It 'gives nothing for a context that has no SubscriptionId and for $null, and reads the member of a dictionary' {
        foreach ($context in @(([pscustomobject]@{ Other = 1 }), $null, @{ SubscriptionId = '00000000-0000-0000-0000-000000000006' })) {
            $id = InModuleScope ScoreSignals -Parameters @{ Context = $context } { param($Context) Get-SignalSubscriptionId -Context $Context }
            if ($context -is [hashtable]) { $id | Should -BeExactly '00000000-0000-0000-0000-000000000006' }
            else { $id | Should -BeNullOrEmpty }
        }
    }
}

Describe 'Get-SignalMember: the member of a record, and nothing for a name that the record does not have' {

    It 'gives nothing for <Title>' -ForEach @(
        @{ Title = 'a name that a hashtable does not have'; Holder = @{ a = 1 }; Name = 'b' }
        @{ Title = 'Count, which is a property of a hashtable and no member of the record'; Holder = @{ a = 1 }; Name = 'Count' }
        @{ Title = 'Keys, which is a property of a hashtable and no member of the record'; Holder = @{ a = 1 }; Name = 'Keys' }
        @{ Title = 'Count, which is a property of an ordered dictionary and no member of the record'; Holder = ([ordered]@{ a = 1 }); Name = 'Count' }
    ) {
        $answer = InModuleScope ScoreSignals -Parameters @{ Holder = $Holder; Name = $Name } { param($Holder, $Name) Get-SignalMember -InputObject $Holder -Name $Name }
        $answer | Should -BeNullOrEmpty
    }

    It 'gives the member of a dictionary and of an object, so that the rows above fail for the right reason' {
        $fromHashtable = InModuleScope ScoreSignals { Get-SignalMember -InputObject @{ a = 5 } -Name 'a' }
        $fromObject = InModuleScope ScoreSignals { Get-SignalMember -InputObject ([pscustomobject]@{ a = 6 }) -Name 'a' }
        $fromHashtable | Should -Be 5
        $fromObject | Should -Be 6
    }
}

Describe 'Get-SignalNamedItem: the first record of a list that has the name, and nothing for what is no list' {

    It 'gives nothing when the list is <Title>' -ForEach @(
        @{ Title = 'a dictionary that has the member name (a record is no list)'; List = @{ name = 'ascScore' } }
        @{ Title = 'the text of the name'; List = 'ascScore' }
        @{ Title = 'a number'; List = 5 }
        @{ Title = '$null'; List = $null }
    ) {
        $item = InModuleScope ScoreSignals -Parameters @{ List = $List } { param($List) Get-SignalNamedItem -List $List -Name 'ascScore' }
        $item | Should -BeNullOrEmpty
    }

    It 'gives the first item whose name is exactly the text, and nothing for the name in another letter case or with a space after it' {
        $first = [pscustomobject]@{ name = 'other' }
        $named = [pscustomobject]@{ name = 'ascScore'; tag = 'second' }
        $again = [pscustomobject]@{ name = 'ascScore'; tag = 'third' }
        $found = InModuleScope ScoreSignals -Parameters @{ List = [object[]]@($first, $named, $again) } { param($List) Get-SignalNamedItem -List $List -Name 'ascScore' }
        $found.tag | Should -BeExactly 'second'
        foreach ($other in 'ASCSCORE', 'ascScore ') {
            $none = InModuleScope ScoreSignals -Parameters @{ List = [object[]]@($named); Name = $other } { param($List, $Name) Get-SignalNamedItem -List $List -Name $Name }
            $none | Should -BeNullOrEmpty
        }
    }
}

Describe 'Test-SignalRecord: a record of an answer or of a file is an object or a dictionary, and nothing else' {

    It 'says <Record> for <Title>' -ForEach @(
        @{ Title = 'a hashtable'; Value = @{ a = 1 }; Record = $true }
        @{ Title = 'an ordered dictionary'; Value = ([ordered]@{ a = 1 }); Record = $true }
        @{ Title = 'a generic dictionary'; Value = ([System.Collections.Generic.Dictionary[string, object]]::new()); Record = $true }
        @{ Title = 'an object that ConvertFrom-Json made'; Value = (ConvertFrom-Json -InputObject '{"a":1}'); Record = $true }
        @{ Title = 'an empty object that ConvertFrom-Json made'; Value = (ConvertFrom-Json -InputObject '{}'); Record = $true }
        @{ Title = 'a text'; Value = 'text'; Record = $false }
        @{ Title = 'an empty text'; Value = ''; Record = $false }
        @{ Title = 'a number'; Value = 5; Record = $false }
        @{ Title = 'a boolean'; Value = $true; Record = $false }
        @{ Title = 'a date'; Value = [datetime]'2026-11-12'; Record = $false }
        @{ Title = 'a list of numbers'; Value = [object[]]@(1, 2); Record = $false }
        @{ Title = 'a list of objects that ConvertFrom-Json made'; Value = (ConvertFrom-Json -InputObject '[{"a":1}]' -NoEnumerate); Record = $false }
        @{ Title = '$null'; Value = $null; Record = $false }
    ) {
        $answer = InModuleScope ScoreSignals -Parameters @{ Value = $Value } { param($Value) Test-SignalRecord -Value $Value }
        $answer | Should -BeOfType [bool]
        $answer | Should -Be $Record
    }
}
