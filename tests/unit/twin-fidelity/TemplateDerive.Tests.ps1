#Requires -Version 7.4
#Requires -Modules Pester

# TemplateDerive.psm1, the entrypoint template-derive.ps1 and its descriptor (the best-effort derivation of a template from the source group).
# Offline: Invoke-ScanAzGraph, Invoke-TemplateExportCli and Invoke-TemplateDecompileCli are mocked inside the module, and the wrapper itself is tried against a stand-in az that the test puts first on the PATH (it records
# its arguments and prints what the test says, so the exact argument array and the two streams are checked without a network). The export is a documentation fixture (tests/twin-fidelity/fixtures/derive, "source":
# "documentation": the schema address, the content version and the planted values are markers that the test replaces, because a committed fixture holds no Azure host, no address-shaped text and no secret-shaped value).
# What it guards: the group name before it reaches a command line; the wrapper (one argument form, the two streams apart); the export (the count and the limit of 200, complete, partial, the failures and their details, a
# passed deadline); the scrub (the defaults of the secret types and the secret names are gone, a count and no value, every other value as it was read, the document is labelled derived); the derived files (the header of the
# Bicep, the hashes, the fixed warning words, no stale file); the review gate (the record, the hash, every refusal at every position); the option deploy; the entrypoint; the descriptor; and the scans of the files.

BeforeDiscovery {
    $script:BadGroup = @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = '91 characters'; Value = ('a' * 91) }
        @{ Name = 'a trailing period'; Value = 'rg-a.' }
        @{ Name = 'a space'; Value = 'rg a' }
        @{ Name = 'a single quote that would end the Kusto string'; Value = "rg-a'b" }
        @{ Name = 'an ampersand'; Value = 'rg&a' }
        @{ Name = 'a percent sign'; Value = 'rg%a' }
        @{ Name = 'a caret'; Value = 'rg^a' }
        @{ Name = 'a pipe'; Value = 'rg|a' }
        @{ Name = 'a less-than sign'; Value = 'rg<a' }
        @{ Name = 'a greater-than sign'; Value = 'rg>a' }
        @{ Name = 'a double quote'; Value = 'rg"a' }
        @{ Name = 'a trailing line feed'; Value = "rg-a`n" }
        @{ Name = 'a leading line feed'; Value = "`nrg-a" }
        @{ Name = 'a carriage return'; Value = "rg`ra" }
        @{ Name = 'a tab'; Value = "rg`ta" }
        @{ Name = 'a slash'; Value = 'rg/a' }
        @{ Name = 'a backslash'; Value = 'rg\a' }
        @{ Name = 'a comma'; Value = 'rg,a' }
        @{ Name = 'a semicolon'; Value = 'rg;a' }
        @{ Name = 'a non-ASCII letter'; Value = ('rg-' + [char]0x00E9) }
        @{ Name = 'the Kelvin sign'; Value = ('rg-' + [char]0x212A) }
        @{ Name = 'a full-width digit'; Value = ('rg-' + [char]0xFF11) }
        @{ Name = 'a zero-width space'; Value = ('rg-a' + [char]0x200B) }
        @{ Name = 'a soft hyphen'; Value = ('rg' + [char]0x00AD + 'a') }
        @{ Name = 'a NUL character'; Value = ('rg' + [char]0 + 'a') }
    )
    $script:ParenGroup = @(
        @{ Name = 'parentheses inside'; Value = 'rg-(a)' }
        @{ Name = 'one opening parenthesis'; Value = '(' }
        @{ Name = 'one closing parenthesis'; Value = ')' }
    )
    $script:GoodGroup = @(
        @{ Name = 'one letter'; Value = 'a' }
        @{ Name = 'upper case'; Value = 'RG-A' }
        @{ Name = 'a digit'; Value = '0' }
        @{ Name = 'an underscore, a hyphen and a period inside'; Value = 'rg_a-b.c' }
        @{ Name = '90 characters'; Value = ('a' * 90) }
        @{ Name = 'a trailing underscore'; Value = 'rg-a_' }
        @{ Name = 'a trailing hyphen'; Value = 'rg-a-' }
    )
    $script:SecretName = @(
        @{ Name = 'password'; Param = 'password' }
        @{ Name = 'password in upper case'; Param = 'ADMINPASSWORD' }
        @{ Name = 'secret inside a name'; Param = 'clientSecretValue' }
        @{ Name = 'key at the end of a name'; Param = 'storageAccountKey' }
        @{ Name = 'key inside another word'; Param = 'monkeyBusiness' }
        @{ Name = 'token'; Param = 'apiToken' }
        @{ Name = 'credential in the plural'; Param = 'serviceCredentials' }
        @{ Name = 'connection'; Param = 'sqlConnectionString' }
    )
    $script:PlainName = @(
        @{ Name = 'location'; Param = 'location' }
        @{ Name = 'a user name'; Param = 'adminUsername' }
        @{ Name = 'a passphrase (not the word password)'; Param = 'passphrase' }
        @{ Name = 'sec'; Param = 'sec' }
        @{ Name = 'tok'; Param = 'tok' }
        @{ Name = 'cred'; Param = 'cred' }
        @{ Name = 'connect'; Param = 'connect' }
        @{ Name = 'a name with a letter between the parts of key'; Param = 'k_e_y' }
    )
    $script:SecureType = @(
        @{ Name = 'securestring'; Type = 'securestring' }
        @{ Name = 'SecureString'; Type = 'SecureString' }
        @{ Name = 'SECURESTRING'; Type = 'SECURESTRING' }
        @{ Name = 'secureObject'; Type = 'secureObject' }
        @{ Name = 'SecureObject'; Type = 'SecureObject' }
        @{ Name = 'SECUREOBJECT'; Type = 'SECUREOBJECT' }
    )
    $script:PlainType = @(
        @{ Name = 'string'; Type = 'string' }
        @{ Name = 'String'; Type = 'String' }
        @{ Name = 'int'; Type = 'int' }
        @{ Name = 'bool'; Type = 'bool' }
        @{ Name = 'object'; Type = 'object' }
        @{ Name = 'array'; Type = 'array' }
        @{ Name = 'a type that only starts like a secure one'; Type = 'securestrings' }
        @{ Name = 'a secure type with a space before it'; Type = ' securestring' }
        @{ Name = 'a type that is cut short'; Type = 'secure' }
    )
    $script:BadTemplateText = @(
        @{ Name = 'empty'; Make = { '' } }
        @{ Name = 'white space'; Make = { "  `n" } }
        @{ Name = 'not JSON'; Make = { 'not json' } }
        @{ Name = 'a JSON array'; Make = { '[]' } }
        @{ Name = 'JSON null'; Make = { 'null' } }
        @{ Name = 'a JSON number'; Make = { '5' } }
        @{ Name = 'a JSON string'; Make = { '"x"' } }
        @{ Name = 'a trailing comma'; Make = { '{"a":1,}' } }
        @{ Name = 'a comment'; Make = { '{"a":1 /* c */}' } }
        @{ Name = 'text after the object'; Make = { '{"a":1} x' } }
        @{ Name = 'nesting of 300 levels'; Make = { ('{"a":' * 300) + '1' + ('}' * 300) } }
        @{ Name = 'parameters that are a list'; Make = { '{"parameters":[]}' } }
        @{ Name = 'parameters that are a text'; Make = { '{"parameters":"x"}' } }
        @{ Name = 'a parameter that is a number'; Make = { '{"parameters":{"a":5}}' } }
        @{ Name = 'a parameter that is null'; Make = { '{"parameters":{"a":null}}' } }
        @{ Name = 'metadata that is a list'; Make = { '{"metadata":[]}' } }
        @{ Name = 'metadata that is a number'; Make = { '{"metadata":5}' } }
        @{ Name = 'a repeated parameter name'; Make = { '{"parameters":{"a":{"type":"string","defaultValue":"x"},"a":{"type":"string"}}}' } }
        @{ Name = 'a repeated defaultValue'; Make = { '{"parameters":{"password":{"defaultValue":"a","defaultValue":"b"}}}' } }
        @{ Name = 'a repeated type'; Make = { '{"parameters":{"p":{"type":"string","type":"securestring","defaultValue":"x"}}}' } }
        @{ Name = 'a repeated parameters member'; Make = { '{"parameters":{},"parameters":{}}' } }
        @{ Name = 'a repeated metadata member'; Make = { '{"metadata":{},"metadata":{}}' } }
    )
    $script:NotATemplate = @(
        @{ Name = 'text that is not JSON'; Make = { , @('not json') } }
        @{ Name = 'an empty output'; Make = { , [string[]]@() } }
        @{ Name = 'white space only'; Make = { , @('  ', '') } }
        @{ Name = 'a JSON array'; Make = { , @('[]') } }
        @{ Name = 'an object without a schema'; Make = { , @('{"resources":[]}') } }
        @{ Name = 'a schema that is a number'; Make = { , @('{"$schema":5,"resources":[]}') } }
        @{ Name = 'an object without resources'; Make = { , @('{"$schema":"s"}') } }
        @{ Name = 'resources that are an object'; Make = { , @('{"$schema":"s","resources":{}}') } }
        @{ Name = 'a schema with another letter case'; Make = { , @('{"$Schema":"s","resources":[]}') } }
        @{ Name = 'a template with text after it'; Make = { , @('{"$schema":"s","resources":[]}', 'trailing text') } }
        @{ Name = 'a cut template'; Make = { , @('{"$schema":"s","resources":[') } }
    )
    $script:BadDeploy = @(
        @{ Name = 'the text true'; Make = { 'true' } }
        @{ Name = 'the text false'; Make = { 'false' } }
        @{ Name = 'the number 1'; Make = { 1 } }
        @{ Name = 'the number 0'; Make = { 0 } }
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'a list with true'; Make = { , @($true) } }
        @{ Name = 'an empty text'; Make = { '' } }
    )
    $script:BadOptionName = @(
        @{ Name = 'Deploy'; Key = 'Deploy' }
        @{ Name = 'DEPLOY'; Key = 'DEPLOY' }
        @{ Name = 'a trailing space'; Key = 'deploy ' }
        @{ Name = 'a leading space'; Key = ' deploy' }
        @{ Name = 'an empty name'; Key = '' }
        @{ Name = 'a zero-width space'; Key = ('deploy' + [char]0x200B) }
        @{ Name = 'a soft hyphen'; Key = ('depl' + [char]0x00AD + 'oy') }
        @{ Name = 'another option'; Key = 'review' }
    )

    # A record of the review as the text of a JSON file: the escapes are JSON escapes, {{hash}} is the hash of the template, {{HASH}} its upper-case form, {{flip}} the hash with the last digit changed
    # and {{other}} the hash of another content.
    $record = { param([string]$By = 'Ann', [string]$At = '2026-11-13T10:11:12Z', [string]$Hash = '{{hash}}') '{"reviewedBy":"' + $By + '","reviewedAt":"' + $At + '","templateSha256":"' + $Hash + '"}' }
    $script:GoodRecord = @(
        @{ Name = 'a plain record'; Raw = (& $record) }
        @{ Name = 'a name of one character'; Raw = (& $record -By 'A') }
        @{ Name = 'a name of 128 characters'; Raw = (& $record -By ('a' * 128)) }
        @{ Name = 'a name with a space and an accent'; Raw = (& $record -By 'Ana M\u00e9ndez') }
        @{ Name = 'a name of 64 emoji, which are 128 UTF-16 units'; Raw = (& $record -By ('\ud83d\ude00' * 64)) }
        @{ Name = 'a leap day'; Raw = (& $record -At '2024-02-29T23:59:59Z') }
        @{ Name = 'the first second of the year 1'; Raw = (& $record -At '0001-01-01T00:00:00Z') }
        @{ Name = 'the last second of the year 9999'; Raw = (& $record -At '9999-12-31T23:59:59Z') }
        @{ Name = 'the members in another order'; Raw = '{"templateSha256":"{{hash}}","reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z"}' }
        @{ Name = 'a pretty-printed record'; Raw = "{`n  `"reviewedBy`": `"Ann`",`n  `"reviewedAt`": `"2026-11-13T10:11:12Z`",`n  `"templateSha256`": `"{{hash}}`"`n}`n" }
    )
    $script:BadRecord = @(
        @{ Name = 'an empty file'; Raw = '' }
        @{ Name = 'text that is not JSON'; Raw = 'reviewed' }
        @{ Name = 'a JSON array'; Raw = '[]' }
        @{ Name = 'JSON null'; Raw = 'null' }
        @{ Name = 'a JSON string'; Raw = '"x"' }
        @{ Name = 'a cut record'; Raw = '{"reviewedBy":"Ann"' }
        @{ Name = 'a missing reviewedBy'; Raw = '{"reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}"}' }
        @{ Name = 'a missing reviewedAt'; Raw = '{"reviewedBy":"Ann","templateSha256":"{{hash}}"}' }
        @{ Name = 'a missing templateSha256'; Raw = '{"reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z"}' }
        @{ Name = 'a fourth member'; Raw = '{"reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}","note":"x"}' }
        @{ Name = 'a repeated member in place of a missing one'; Raw = '{"reviewedBy":"Ann","reviewedBy":"Bob","templateSha256":"{{hash}}"}' }
        @{ Name = 'a repeated member beside the three that are needed, with another value'; Raw = '{"reviewedBy":"Ann","reviewedBy":"Bob","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}"}' }
        @{ Name = 'a repeated member beside the three that are needed, with the same value'; Raw = '{"reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}","reviewedAt":"2026-11-13T10:11:12Z"}' }
        @{ Name = 'a member name in another letter case'; Raw = '{"ReviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}"}' }
        @{ Name = 'a reviewedBy that is a number'; Raw = '{"reviewedBy":5,"reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}"}' }
        @{ Name = 'a reviewedBy that is null'; Raw = '{"reviewedBy":null,"reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}"}' }
        @{ Name = 'a reviewedAt that is a number'; Raw = '{"reviewedBy":"Ann","reviewedAt":5,"templateSha256":"{{hash}}"}' }
        @{ Name = 'a templateSha256 that is an object'; Raw = '{"reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":{}}' }
        @{ Name = 'a name that is empty'; Raw = (& $record -By '') }
        @{ Name = 'a name of spaces only'; Raw = (& $record -By '   ') }
        @{ Name = 'a name of a tab only'; Raw = (& $record -By '\t') }
        @{ Name = 'a name of a no-break space only'; Raw = (& $record -By '\u00a0') }
        @{ Name = 'a name of an em space only'; Raw = (& $record -By '\u2003') }
        @{ Name = 'a name of 129 characters'; Raw = (& $record -By ('a' * 129)) }
        @{ Name = 'a name of 65 emoji, which are 130 UTF-16 units'; Raw = (& $record -By ('\ud83d\ude00' * 65)) }
        @{ Name = 'a name with a trailing line feed'; Raw = (& $record -By 'Ann\n') }
        @{ Name = 'a name with a carriage return'; Raw = (& $record -By 'A\rnn') }
        @{ Name = 'a name with a tab inside'; Raw = (& $record -By 'A\tnn') }
        @{ Name = 'a name with a NUL character'; Raw = (& $record -By 'Ann\u0000') }
        @{ Name = 'a name with a zero-width space'; Raw = (& $record -By 'Ann\u200b') }
        @{ Name = 'a name with a soft hyphen'; Raw = (& $record -By 'A\u00adnn') }
        @{ Name = 'a name with a next-line character'; Raw = (& $record -By 'Ann\u0085') }
        @{ Name = 'a name with a line separator'; Raw = (& $record -By 'Ann\u2028') }
        @{ Name = 'a name with a paragraph separator'; Raw = (& $record -By 'Ann\u2029') }
        @{ Name = 'a name with a lone surrogate'; Raw = (& $record -By 'Ann\ud800') }
        @{ Name = 'a time with a fraction'; Raw = (& $record -At '2026-11-13T10:11:12.5Z') }
        @{ Name = 'a time with an offset'; Raw = (& $record -At '2026-11-13T10:11:12+00:00') }
        @{ Name = 'a time with a lower-case t and z'; Raw = (& $record -At '2026-11-13t10:11:12z') }
        @{ Name = 'a time without the letter Z'; Raw = (& $record -At '2026-11-13T10:11:12') }
        @{ Name = 'a date only'; Raw = (& $record -At '2026-11-13') }
        @{ Name = 'a month 13'; Raw = (& $record -At '2026-13-13T10:11:12Z') }
        @{ Name = 'a day 32'; Raw = (& $record -At '2026-11-32T10:11:12Z') }
        @{ Name = 'a 29th of February in a year that is not a leap year'; Raw = (& $record -At '2026-02-29T10:11:12Z') }
        @{ Name = 'an hour 24'; Raw = (& $record -At '2026-11-13T24:00:00Z') }
        @{ Name = 'a minute 60'; Raw = (& $record -At '2026-11-13T10:60:12Z') }
        @{ Name = 'a second 60'; Raw = (& $record -At '2026-11-13T10:11:60Z') }
        @{ Name = 'a space before the time'; Raw = (& $record -At ' 2026-11-13T10:11:12Z') }
        @{ Name = 'a space after the time'; Raw = (& $record -At '2026-11-13T10:11:12Z ') }
        @{ Name = 'a line feed after the time'; Raw = (& $record -At '2026-11-13T10:11:12Z\n') }
        @{ Name = 'an Arabic-Indic digit in the year'; Raw = (& $record -At '\u0662026-11-13T10:11:12Z') }
        @{ Name = 'an empty time'; Raw = (& $record -At '') }
        @{ Name = 'a hash of 63 digits'; Raw = (& $record -Hash ('a' * 63)) }
        @{ Name = 'a hash of 65 digits'; Raw = (& $record -Hash ('a' * 65)) }
        @{ Name = 'a hash in upper case'; Raw = (& $record -Hash '{{HASH}}') }
        @{ Name = 'a hash with a digit that is not hexadecimal'; Raw = (& $record -Hash ('g' * 64)) }
        @{ Name = 'a hash with a trailing line feed'; Raw = (& $record -Hash '{{hash}}\n') }
        @{ Name = 'a hash with a space before it'; Raw = (& $record -Hash ' {{hash}}') }
        @{ Name = 'a hash with a 0x prefix'; Raw = (& $record -Hash '0x{{hash}}') }
        @{ Name = 'an empty hash'; Raw = (& $record -Hash '') }
    )
    $script:MismatchRecord = @(
        @{ Name = 'a hash of zeros'; Raw = (& $record -Hash ('0' * 64)) }
        @{ Name = 'the hash with its last digit changed'; Raw = (& $record -Hash '{{flip}}') }
        @{ Name = 'the hash of another content'; Raw = (& $record -Hash '{{other}}') }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'TemplateDerive.psm1'
    $script:EntryPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'template-derive.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'template-derive.json'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:FixturePath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'derive' 'export-template.json'
    Import-Module (Join-Path $script:Lib 'ScanJson.psm1')
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageOrchestrator.psm1')
    Import-Module (Join-Path $script:Lib 'TwinStack.psm1')
    Import-Module $script:ModulePath

    $script:Sub = [guid]::NewGuid().ToString()
    $script:Salt = [guid]::NewGuid().ToString('N')
    $script:SchemaUrl = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
    $script:Planted = @(1..8 | ForEach-Object { 'planted-value-' + $_ + '-' + $script:Salt })
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
    $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 20

    # The export of the fixture with its markers replaced: the schema address, the content version (four dotted numbers, which the leak check reads as an address) and the eight planted values, which no output may hold after the scrub.
    function Get-ExportText {
        $text = [System.IO.File]::ReadAllText($script:FixturePath).Replace('<template-schema-url>', $script:SchemaUrl).Replace('<content-version>', '1.0.0.0')
        for ($index = 1; $index -le 8; $index++) { $text = $text.Replace("<planted-$index>", $script:Planted[$index - 1]) }
        $text
    }
    function Get-ExportLine { param([string]$Text = (Get-ExportText)) [string[]]@($Text.TrimEnd() -split '\r?\n') }
    function Get-Hash { param([Parameter(Mandatory)][byte[]]$Byte) [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Byte)).ToLowerInvariant() }
    function ConvertTo-Node { param([Parameter(Mandatory)][string]$Text) , [System.Text.Json.Nodes.JsonNode]::Parse($Text) }
    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Action)
        try { $null = & $Action } catch { return $_.Exception }
        $null
    }

    function Get-GoodOption { param([hashtable]$Change = @{}) $o = @{ deploy = $false }; foreach ($key in $Change.Keys) { $o[$key] = $Change[$key] }; $o }

    function New-DeriveContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$RunId = 'run-1', [string]$SourceGroup = 'rg-source-1', [datetime]$Deadline = ([datetime]::UtcNow.AddMinutes(30)), [string]$ArtifactsDir = (Join-Path $TestDrive 'artifacts'))
        $group = Get-TwinGroupName -RunId $RunId
        $vnet = "/subscriptions/$($script:Sub)/resourceGroups/$group/providers/Microsoft.Network/virtualNetworks/vnet-1"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage deploy -RunId $RunId -SubscriptionId $script:Sub -Region westus -SourceCellRg $SourceGroup -TwinRg $group -CellType validation-twin -ArtifactsDir $ArtifactsDir -Stage1Result $stage1 -DeadlineUtc $Deadline
    }

    # A scripted world for the module-scope mocks: the Resource Graph count (a number, or the word fail, deadline, truncated, truncatedrow, norows, tworows or a text), what the export wrapper returns (an object, or the word
    # refused or missing) and what the decompile does (ok, fail, nofile or throw); ExpireAfterCount makes the deadline of the context pass during the count. Every call is logged.
    function New-DeriveWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([int]$Count = 2)
        [pscustomobject]@{
            Count = $Count; GraphCall = [System.Collections.Generic.List[object]]::new(); ExpireAfterCount = $false
            Export = [pscustomobject]@{ ExitCode = 0; Output = (Get-ExportLine); ErrorOutput = [string[]]@() }; ExportCall = [System.Collections.Generic.List[string]]::new()
            Decompile = 'ok'; DecompileCall = [System.Collections.Generic.List[string]]::new()
        }
    }
    function Install-DeriveMock {
        param([Parameter(Mandatory)]$World)
        $w = $World
        Mock Invoke-ScanAzGraph -ModuleName TemplateDerive -MockWith {
            param($Context, $Query, $SubscriptionId)
            $w.GraphCall.Add([pscustomobject]@{ Query = $Query; Subscription = $SubscriptionId })
            if ($w.ExpireAfterCount) { $Context.DeadlineUtc = [datetime]::UtcNow.AddMinutes(-1) }
            $step = $w.Count
            if ($step -is [string] -and $step -ceq 'fail') {
                $exception = [ScanAzRestFailed]::new(1, 500, 'Code', [string[]]@(), 'az rest failed: exit code 1, status 500, service code Code.')
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if ($step -is [string] -and $step -ceq 'deadline') {
                throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if ($step -is [string] -and $step -ceq 'truncated') { return [pscustomobject]@{ Rows = @(); Truncated = $true } }
            if ($step -is [string] -and $step -ceq 'truncatedrow') { return [pscustomobject]@{ Rows = @([pscustomobject]@{ ResourceCount = 5 }); Truncated = $true } }
            if ($step -is [string] -and $step -ceq 'norows') { return [pscustomobject]@{ Rows = @(); Truncated = $false } }
            if ($step -is [string] -and $step -ceq 'tworows') { return [pscustomobject]@{ Rows = @([pscustomobject]@{ ResourceCount = 1 }, [pscustomobject]@{ ResourceCount = 1 }); Truncated = $false } }
            if ($step -is [string]) { return [pscustomobject]@{ Rows = @([pscustomobject]@{ ResourceCount = $step }); Truncated = $false } }
            [pscustomobject]@{ Rows = @([pscustomobject]@{ ResourceCount = $step }); Truncated = $false }
        }.GetNewClosure()
        Mock Invoke-TemplateExportCli -ModuleName TemplateDerive -MockWith {
            param($Group)
            $w.ExportCall.Add([string]$Group)
            $step = $w.Export
            if ($step -is [string] -and $step -ceq 'refused') {
                throw [System.Management.Automation.ErrorRecord]::new([TemplateExportRefused]::new('argument', 'refused'), 'TemplateExportRefused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
            }
            if ($step -is [string] -and $step -ceq 'missing') { throw [System.Management.Automation.CommandNotFoundException]::new('az is not installed') }
            $step
        }.GetNewClosure()
        Mock Invoke-TemplateDecompileCli -ModuleName TemplateDerive -MockWith {
            param($Path)
            $w.DecompileCall.Add([string]$Path)
            $bicep = [System.IO.Path]::ChangeExtension($Path, '.bicep')
            if ($w.Decompile -ceq 'throw') { throw [System.InvalidOperationException]::new('decompile blew up') }
            if ($w.Decompile -ceq 'ok') {
                [System.IO.File]::WriteAllText($bicep, "param location string = 'westus'`r`nresource vnet 'Microsoft.Network/virtualNetworks@2023-09-01' = {`r`n  name: 'vnet-app'`r`n}`r`n")
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@(); ErrorOutput = [string[]]@('WARNING: Decompilation is a best-effort process') }
            }
            if ($w.Decompile -ceq 'fail') {
                [System.IO.File]::WriteAllText($bicep, 'half of a file')
                return [pscustomobject]@{ ExitCode = 1; Output = [string[]]@(); ErrorOutput = [string[]]@('Decompilation failed with fatal error') }
            }
            [pscustomobject]@{ ExitCode = 0; Output = [string[]]@(); ErrorOutput = [string[]]@() }
        }.GetNewClosure()
    }

    # A stand-in az that is first on the PATH: it logs its arguments, one on each line, prints the lines of an output file and of an error file, and exits with the code that the test says.
    function Install-StandIn {
        param([string[]]$Out = @(), [string[]]$Err = @(), [int]$ExitCode = 0)
        $dir = Join-Path $TestDrive ('standin-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $dir
        if ($IsWindows) {
            $batch = @'
@echo off
for %%A in (%*) do >>"%STANDIN_LOG%" echo %%~A
if exist "%STANDIN_OUT%" type "%STANDIN_OUT%"
if exist "%STANDIN_ERR%" type "%STANDIN_ERR%" 1>&2
exit /b %STANDIN_EXIT%
'@
            [System.IO.File]::WriteAllText((Join-Path $dir 'az.cmd'), $batch.Replace("`r`n", "`n").Replace("`n", "`r`n") + "`r`n")
        }
        else {
            $shell = @'
#!/bin/sh
for a in "$@"; do printf '%s\n' "$a" >> "$STANDIN_LOG"; done
[ -f "$STANDIN_OUT" ] && cat "$STANDIN_OUT"
[ -f "$STANDIN_ERR" ] && cat "$STANDIN_ERR" 1>&2
exit "${STANDIN_EXIT:-0}"
'@
            $path = Join-Path $dir 'az'
            [System.IO.File]::WriteAllText($path, $shell.Replace("`r`n", "`n") + "`n")
            [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
        $outFile = Join-Path $dir 'stdout.txt'
        $errFile = Join-Path $dir 'stderr.txt'
        if ($Out.Count -gt 0) { [System.IO.File]::WriteAllText($outFile, ($Out -join "`n") + "`n") }
        if ($Err.Count -gt 0) { [System.IO.File]::WriteAllText($errFile, ($Err -join "`n") + "`n") }
        $script:StandIn = [pscustomobject]@{ Dir = $dir; Log = (Join-Path $dir 'args.log'); PathBefore = $env:PATH }
        $env:PATH = $dir + [System.IO.Path]::PathSeparator + $env:PATH
        $env:STANDIN_LOG = $script:StandIn.Log
        $env:STANDIN_OUT = $outFile
        $env:STANDIN_ERR = $errFile
        $env:STANDIN_EXIT = [string]$ExitCode
    }
    function Uninstall-StandIn {
        if ($null -ne $script:StandIn) { $env:PATH = $script:StandIn.PathBefore; $script:StandIn = $null }
        foreach ($name in @('STANDIN_LOG', 'STANDIN_OUT', 'STANDIN_ERR', 'STANDIN_EXIT')) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
    }
    $script:StandIn = $null

    function Write-ReviewCase {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Raw, [string]$Content = "{`"resources`":[]}`n")
        $dir = Join-Path $TestDrive ('review-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $dir
        $template = Join-Path $dir 'template.json'
        [System.IO.File]::WriteAllText($template, $Content, $script:Utf8)
        $hash = Get-Hash -Byte ([System.IO.File]::ReadAllBytes($template))
        $other = Get-Hash -Byte ([byte[]](1, 2, 3))
        $flip = $hash.Substring(0, 63) + $(if ($hash[63] -ceq '0') { '1' } else { '0' })
        $body = $Raw.Replace('{{hash}}', $hash).Replace('{{HASH}}', $hash.ToUpperInvariant()).Replace('{{flip}}', $flip).Replace('{{other}}', $other)
        $recordPath = Join-Path $dir 'review.json'
        [System.IO.File]::WriteAllText($recordPath, $body, $script:Utf8)
        [pscustomobject]@{ Template = $template; Record = $recordPath; Hash = $hash }
    }

    function ConvertTo-ScanTree {
        param([Parameter(Mandatory)][string]$Text)
        $tokens = $null; $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
        $tree
    }
    function Find-StringLiteral {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$Pattern)
        $isText = { param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
        @($Tree.FindAll($isText, $true) | Where-Object { $_.Value -match $Pattern } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Text = $_.Value } })
    }
    function Find-CommandCall {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$NamePattern)
        @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.GetCommandName() -match $NamePattern } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Text = $_.GetCommandName(); Ast = $_ } })
    }
    function Get-EnclosingFunction {
        param([Parameter(Mandatory)]$Ast)
        for ($parent = $Ast.Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name }
        }
        ''
    }
    function Get-AllFile { param([string]$Root) @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName.Substring($Root.Length) }) }
}

AfterAll {
    Uninstall-StandIn
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-SourceGroupName checks the group name before it reaches a command line' {
    It 'accepts <Name>' -ForEach $script:GoodGroup {
        $verdict = Test-SourceGroupName -Group $Value
        $verdict.Valid | Should -BeTrue
        $verdict.Detail | Should -BeNullOrEmpty
    }

    It 'refuses <Name> with the detail group-name' -ForEach $script:BadGroup {
        $verdict = Test-SourceGroupName -Group $Value
        $verdict.Valid | Should -BeFalse
        $verdict.Detail | Should -BeExactly 'group-name'
    }

    It 'refuses <Name>, a name that the pattern allows, with the detail argument: the Windows az.cmd shim cannot pass it' -ForEach $script:ParenGroup {
        $verdict = Test-SourceGroupName -Group $Value
        $verdict.Valid | Should -BeFalse
        $verdict.Detail | Should -BeExactly 'argument'
    }

    It 'reads a null name as an empty one and never trims' {
        (Test-SourceGroupName -Group $null).Detail | Should -BeExactly 'group-name'
        (Test-SourceGroupName -Group ' rg-a').Detail | Should -BeExactly 'group-name'
        (Test-SourceGroupName -Group 'rg-a ').Detail | Should -BeExactly 'group-name'
    }
}

Describe 'Invoke-TemplateExportCli starts az group export in its one form and keeps the two streams apart' {
    AfterEach { Uninstall-StandIn }

    It 'finds az in the stand-in that the test puts first on the PATH' {
        Install-StandIn
        (Get-Command -Name az -CommandType Application | Select-Object -First 1).Source | Should -BeLike "$($script:StandIn.Dir)*"
    }

    It 'passes exactly group, export, --name, the group and --only-show-errors' {
        Install-StandIn -Out @('{}')
        $null = Invoke-TemplateExportCli -Group 'rg-source-1'
        @(Get-Content -LiteralPath $script:StandIn.Log) | Should -Be @('group', 'export', '--name', 'rg-source-1', '--only-show-errors')
    }

    It 'starts az once for one call' {
        Install-StandIn -Out @('{}')
        $null = Invoke-TemplateExportCli -Group 'rg-source-1'
        @(Get-Content -LiteralPath $script:StandIn.Log).Count | Should -Be 5
    }

    It 'returns the lines of the output stream and the lines of the error stream apart, and the exit code' {
        Install-StandIn -Out @('OUT-1', 'OUT-2') -Err @('ERR-1') -ExitCode 3
        $run = Invoke-TemplateExportCli -Group 'rg-source-1'
        $run.ExitCode | Should -Be 3
        @($run.Output) | Should -Be @('OUT-1', 'OUT-2')
        @($run.ErrorOutput) | Should -Be @('ERR-1')
        @($run.PSObject.Properties.Name) | Should -Be @('ExitCode', 'Output', 'ErrorOutput')
    }

    It 'returns an exit code of 0 and empty streams as they are' {
        Install-StandIn
        $run = Invoke-TemplateExportCli -Group 'rg-source-1'
        $run.ExitCode | Should -Be 0
        @($run.Output) | Should -HaveCount 0
        @($run.ErrorOutput) | Should -HaveCount 0
    }

    It 'never lets a line of the error stream into the output, or the other way round' {
        Install-StandIn -Out @('{"a":1}') -Err @('ERROR: something')
        $run = Invoke-TemplateExportCli -Group 'rg-source-1'
        ($run.Output -join '') | Should -Not -Match 'ERROR'
        ($run.ErrorOutput -join '') | Should -Not -Match '"a"'
    }

    It 'refuses <Name> before az starts, with TemplateExportRefused and the detail group-name' -ForEach $script:BadGroup {
        Install-StandIn
        $failure = Get-Refusal -Action { Invoke-TemplateExportCli -Group $Value }
        $failure | Should -BeOfType ([TemplateExportRefused])
        $failure.Detail | Should -BeExactly 'group-name'
        Test-Path -LiteralPath $script:StandIn.Log | Should -BeFalse
    }

    It 'refuses <Name> before az starts, with TemplateExportRefused and the detail argument' -ForEach $script:ParenGroup {
        Install-StandIn
        $failure = Get-Refusal -Action { Invoke-TemplateExportCli -Group $Value }
        $failure | Should -BeOfType ([TemplateExportRefused])
        $failure.Detail | Should -BeExactly 'argument'
        Test-Path -LiteralPath $script:StandIn.Log | Should -BeFalse
    }

    It 'does not name the group in the message of a refusal' {
        $failure = Get-Refusal -Action { Invoke-TemplateExportCli -Group "rg-secret-name'x" }
        $failure.Message | Should -Not -Match 'secret-name'
    }
}

Describe 'Export-SourceTemplate counts the resources, exports the group and says how complete the export is' {
    BeforeEach {
        $script:World = New-DeriveWorld
        Install-DeriveMock -World $script:World
        $script:Context = New-DeriveContext
    }

    It 'counts with one Resource Graph query scoped to the subscription of the context, with the group in the query' {
        $null = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $script:World.GraphCall | Should -HaveCount 1
        $script:World.GraphCall[0].Query | Should -BeExactly "resources | where resourceGroup =~ 'rg-source-1' | summarize ResourceCount = count()"
        $script:World.GraphCall[0].Subscription | Should -BeExactly $script:Sub
        Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 1 -Exactly
    }

    It 'runs the wrapper once for the group and returns complete for an exit code of 0, a template and an empty error stream' {
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        @($script:World.ExportCall) | Should -Be @('rg-source-1')
        $result.State | Should -BeExactly 'complete'
        $result.Reason | Should -BeNullOrEmpty
        $result.Detail | Should -BeNullOrEmpty
        $result.ResourceCount | Should -Be 2
        $result.ExportedCount | Should -Be 2
        $result.ErrorLineCount | Should -Be 0
        @($result.PSObject.Properties.Name) | Should -Be @('State', 'Reason', 'Detail', 'Text', 'ResourceCount', 'ErrorLineCount', 'ExportedCount')
    }

    It 'returns the exported text as the output lines joined with a line feed, and the template in it' {
        $lines = Get-ExportLine
        $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = $lines; ErrorOutput = [string[]]@() }
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $result.Text | Should -BeExactly ($lines -join "`n")
        $result.Text | Should -Not -Match "`r"
    }

    It 'passes a group of exactly 200 resources and refuses 201 with export-limit, without running the export' {
        $script:World.Count = 200
        (Export-SourceTemplate -Context $script:Context -Group 'rg-source-1').State | Should -BeExactly 'complete'
        Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 1 -Exactly
        $script:World.Count = 201
        $over = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $over.State | Should -BeExactly 'unavailable'
        $over.Reason | Should -BeExactly 'export-limit'
        $over.Detail | Should -BeExactly 'over-limit'
        $over.ResourceCount | Should -Be 201
        Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 1 -Exactly
    }

    It 'exports a group with no resource: the count is 0 and the answer is complete with 0 exported' {
        $script:World.Count = 0
        $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('{"$schema":"s","contentVersion":"1.0.0.0","resources":[]}'); ErrorOutput = [string[]]@() }
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $result.State | Should -BeExactly 'complete'
        $result.ResourceCount | Should -Be 0
        $result.ExportedCount | Should -Be 0
    }

    It 'reads a count that is a long as well as an int' {
        $script:World.Count = 7
        (Export-SourceTemplate -Context $script:Context -Group 'rg-source-1').ResourceCount | Should -Be 7
    }

    It 'is unavailable(export-error) with the detail count-failed, and runs no export, when the count cannot be read: <Name>' -ForEach @(
        @{ Name = 'the read fails'; Count = 'fail' }
        @{ Name = 'the answer is truncated'; Count = 'truncated' }
        @{ Name = 'the answer is truncated and still holds one count (the deadline has not passed)'; Count = 'truncatedrow' }
        @{ Name = 'the answer has no row'; Count = 'norows' }
        @{ Name = 'the answer has two rows'; Count = 'tworows' }
        @{ Name = 'the count is text'; Count = '5' }
        @{ Name = 'the count is negative'; Count = -1 }
    ) {
        $script:World.Count = $Count
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'export-error'
        $result.Detail | Should -BeExactly 'count-failed'
        Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
    }

    It 'lets ScanDeadlineExceeded through when the read raises it, and when a truncated answer comes after the deadline' {
        $script:World.Count = 'deadline'
        $failure = Get-Refusal -Action { Export-SourceTemplate -Context $script:Context -Group 'rg-source-1' }
        $failure | Should -BeOfType ([ScanDeadlineExceeded])
        $script:World.Count = 'truncated'
        $late = New-DeriveContext -Deadline ([datetime]::UtcNow.AddMinutes(-1))
        $failure = Get-Refusal -Action { Export-SourceTemplate -Context $late -Group 'rg-source-1' }
        $failure | Should -BeOfType ([ScanDeadlineExceeded])
        Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
    }

    It 'checks the group first, with customer-config and a detail, and reads nothing: <Name>' -ForEach @(
        @{ Name = 'a name that is not a group name'; Group = "rg-a'b"; Detail = 'group-name' }
        @{ Name = 'an empty name'; Group = ''; Detail = 'group-name' }
        @{ Name = 'a name with a parenthesis'; Group = 'rg-(a)'; Detail = 'argument' }
    ) {
        $result = Export-SourceTemplate -Context $script:Context -Group $Group
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly $Detail
        Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 0 -Exactly
        Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
    }

    It 'checks the subscription of the context and reads nothing: <Name>' -ForEach @(
        @{ Name = 'an empty subscription'; Value = '' }
        @{ Name = 'text that is not a GUID'; Value = 'sub-1' }
        @{ Name = 'a GUID in upper case'; Value = ([guid]::NewGuid().ToString().ToUpperInvariant()) }
        @{ Name = 'a GUID with a trailing line feed'; Value = ([guid]::NewGuid().ToString() + "`n") }
    ) {
        $context = New-DeriveContext
        $context.SubscriptionId = $Value
        $result = Export-SourceTemplate -Context $context -Group 'rg-source-1'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'subscription'
        Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 0 -Exactly
    }

    It 'is partial with the detail completed-with-errors and the number of error lines for an exit code of 0, a template and an error stream that holds a line' {
        $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = (Get-ExportLine); ErrorOutput = [string[]]@('ERROR: first line', '', '   ', 'ERROR: second line') }
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $result.State | Should -BeExactly 'partial'
        $result.Reason | Should -BeExactly 'export-error'
        $result.Detail | Should -BeExactly 'completed-with-errors'
        $result.ErrorLineCount | Should -Be 2
        $result.ExportedCount | Should -Be 2
        $result.Text | Should -Not -BeNullOrEmpty
        (ConvertTo-Json -InputObject $result -Depth 5) | Should -Not -Match 'ERROR: first'
    }

    It 'is complete when the error stream holds only empty or white-space lines' {
        $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = (Get-ExportLine); ErrorOutput = [string[]]@('', '  ', "`t") }
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $result.State | Should -BeExactly 'complete'
        $result.ErrorLineCount | Should -Be 0
    }

    It 'is unavailable(export-error) with the exit code as its detail for an exit code other than 0, whatever the output: <Code>' -ForEach @(@{ Code = 1 }, @{ Code = 2 }, @{ Code = 255 }, @{ Code = -1 }) {
        $script:World.Export = [pscustomobject]@{ ExitCode = $Code; Output = (Get-ExportLine); ErrorOutput = [string[]]@() }
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'export-error'
        $result.Detail | Should -BeExactly "exit-$Code"
        $result.Text | Should -BeExactly ''
    }

    It 'is unavailable(export-error) with the detail not-a-template for an exit code of 0 and an output that is not a template: <Name>' -ForEach $script:NotATemplate {
        $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = [string[]](& $Make); ErrorOutput = [string[]]@() }
        $result = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'export-error'
        $result.Detail | Should -BeExactly 'not-a-template'
    }

    It 'reports the exit code, and not the template check, when a failed export also shows an error line' {
        $script:World.Export = [pscustomobject]@{ ExitCode = 1; Output = [string[]]@(); ErrorOutput = [string[]]@('ERROR: x') }
        (Export-SourceTemplate -Context $script:Context -Group 'rg-source-1').Detail | Should -BeExactly 'exit-1'
    }

    It 'answers a refusal of the wrapper as customer-config with its detail, and any other failure of it as export-error with the detail cli-failed' {
        $script:World.Export = 'refused'
        $refused = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $refused.Reason | Should -BeExactly 'customer-config'
        $refused.Detail | Should -BeExactly 'argument'
        $script:World.Export = 'missing'
        $missing = Export-SourceTemplate -Context $script:Context -Group 'rg-source-1'
        $missing.Reason | Should -BeExactly 'export-error'
        $missing.Detail | Should -BeExactly 'cli-failed'
    }

    It 'raises ScanDeadlineExceeded, and runs no export, when the deadline passes after the count' {
        $script:World.ExpireAfterCount = $true
        $failure = Get-Refusal -Action { Export-SourceTemplate -Context $script:Context -Group 'rg-source-1' }
        $failure | Should -BeOfType ([ScanDeadlineExceeded])
        Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 1 -Exactly
        Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
    }
}

Describe 'ConvertTo-ScrubbedTemplate removes the secret defaults, labels the document derived and leaves everything else as it was read' {
    BeforeAll {
        # A template whose one parameter has the given name and type and a default.
        function Get-ScrubbedParameter {
            param([Parameter(Mandatory)][string]$Param, [string]$Type = 'string')
            $template = [ordered]@{ '$schema' = 's'; resources = @(); parameters = [ordered]@{ $Param = [ordered]@{ type = $Type; defaultValue = 'a-default-value' } } }
            ConvertTo-ScrubbedTemplate -Text (ConvertTo-Json -InputObject $template -Depth 10)
        }
    }

    It 'removes the default of each of the eight parameters of the fixture that carry one of the secret types or names, and reports 8' {
        $result = ConvertTo-ScrubbedTemplate -Text (Get-ExportText)
        $result.Valid | Should -BeTrue
        $result.ScrubbedCount | Should -Be 8
        $after = ConvertTo-Node -Text $result.Text
        foreach ($name in @('adminPassword', 'bootstrapSettings', 'storageAccountKey', 'sqlConnectionString', 'clientSecretValue', 'apiTokenValue', 'serviceCredentialName', 'licenseText')) {
            $after['parameters'][$name].AsObject().ContainsKey('defaultValue') | Should -BeFalse -Because $name
            $after['parameters'][$name]['type'] | Should -Not -BeNullOrEmpty
        }
    }

    It 'keeps the four other parameters of the fixture exactly as they were, with their defaults' {
        $result = ConvertTo-ScrubbedTemplate -Text (Get-ExportText)
        $before = ConvertTo-Node -Text (Get-ExportText)
        $after = ConvertTo-Node -Text $result.Text
        foreach ($name in @('virtualNetworks_vnet_app_name', 'virtualMachines_vm_app_name', 'location', 'adminUsername')) {
            [System.Text.Json.Nodes.JsonNode]::DeepEquals($before['parameters'][$name], $after['parameters'][$name]) | Should -BeTrue -Because $name
            $after['parameters'][$name].AsObject().ContainsKey('defaultValue') | Should -BeTrue -Because $name
        }
    }

    It 'holds no planted value in the text that it returns, and returns a count and no name or value' {
        $result = ConvertTo-ScrubbedTemplate -Text (Get-ExportText)
        foreach ($value in $script:Planted) { $result.Text | Should -Not -Match ([regex]::Escape($value)) }
        @($result.PSObject.Properties.Name) | Should -Be @('Valid', 'Text', 'ScrubbedCount')
        $result.ScrubbedCount | Should -BeOfType [int]
    }

    It 'leaves the schema, the version, the variables, the resources and the outputs as they were read' {
        $result = ConvertTo-ScrubbedTemplate -Text (Get-ExportText)
        $before = ConvertTo-Node -Text (Get-ExportText)
        $after = ConvertTo-Node -Text $result.Text
        $after['$schema'].GetValue[string]() | Should -BeExactly $script:SchemaUrl
        foreach ($name in @('contentVersion', 'variables', 'resources', 'outputs')) {
            [System.Text.Json.Nodes.JsonNode]::DeepEquals($before[$name], $after[$name]) | Should -BeTrue -Because $name
        }
    }

    It 'writes a number and a date-like text as they were read: 1.0, 1E2, a number beyond a double, and a date text stay what they are' {
        $result = ConvertTo-ScrubbedTemplate -Text (Get-ExportText)
        $result.Text | Should -Match '"ratio": 1\.0,'
        $result.Text | Should -Match '"scale": 1E2,'
        $result.Text | Should -Match '"orderNumber": 12345678901234567890,'
        $result.Text | Should -Match '"createdOn": "2026-11-05T10:20:30Z"'
        $result.Text | Should -Match '"retentionDays": 30,'
    }

    It 'writes indented text with LF line ends, one line feed at the end, and no carriage return' {
        $text = (ConvertTo-ScrubbedTemplate -Text (Get-ExportText)).Text
        $text | Should -Not -Match "`r"
        $text.EndsWith("}`n") | Should -BeTrue
        $text.EndsWith("`n`n") | Should -BeFalse
        @($text -split "`n").Count | Should -BeGreaterThan 20
    }

    It 'labels the document derived and not reviewed in its metadata and keeps the other members of the metadata' {
        $after = ConvertTo-Node -Text (ConvertTo-ScrubbedTemplate -Text (Get-ExportText)).Text
        $after['metadata']['label'].GetValue[string]() | Should -BeExactly 'derived'
        $after['metadata']['reviewed'].GetValue[bool]() | Should -BeFalse
        $after['metadata']['source'].GetValue[string]() | Should -BeExactly 'documentation'
    }

    It 'adds the metadata when the template has none, and replaces a metadata that is null' {
        foreach ($text in @('{"$schema":"s","resources":[]}', '{"$schema":"s","resources":[],"metadata":null}')) {
            $result = ConvertTo-ScrubbedTemplate -Text $text
            $result.Valid | Should -BeTrue
            $after = ConvertTo-Node -Text $result.Text
            $after['metadata']['label'].GetValue[string]() | Should -BeExactly 'derived'
            $after['metadata']['reviewed'].GetValue[bool]() | Should -BeFalse
        }
    }

    It 'overwrites a label and a reviewed that the export already carries' {
        $result = ConvertTo-ScrubbedTemplate -Text '{"$schema":"s","resources":[],"metadata":{"label":"reviewed","reviewed":true}}'
        $after = ConvertTo-Node -Text $result.Text
        $after['metadata']['label'].GetValue[string]() | Should -BeExactly 'derived'
        $after['metadata']['reviewed'].GetValue[bool]() | Should -BeFalse
    }

    It 'is idempotent: a second pass returns the same text and a count of 0' {
        $first = ConvertTo-ScrubbedTemplate -Text (Get-ExportText)
        $second = ConvertTo-ScrubbedTemplate -Text $first.Text
        $second.Text | Should -BeExactly $first.Text
        $second.ScrubbedCount | Should -Be 0
    }

    It 'scrubs a parameter whose name has <Name> (the name contains the word, ignoring case)' -ForEach $script:SecretName {
        $result = Get-ScrubbedParameter -Param $Param
        $result.ScrubbedCount | Should -Be 1
        $result.Text | Should -Not -Match 'a-default-value'
    }

    It 'keeps the default of a parameter whose name is <Name>' -ForEach $script:PlainName {
        $result = Get-ScrubbedParameter -Param $Param
        $result.ScrubbedCount | Should -Be 0
        $result.Text | Should -Match 'a-default-value'
    }

    It 'scrubs a parameter of the type <Name> whatever its name' -ForEach $script:SecureType {
        $result = Get-ScrubbedParameter -Param 'plainName' -Type $Type
        $result.ScrubbedCount | Should -Be 1
        $result.Text | Should -Not -Match 'a-default-value'
    }

    It 'keeps the default of a parameter of the type <Name>' -ForEach $script:PlainType {
        $result = Get-ScrubbedParameter -Param 'plainName' -Type $Type
        $result.ScrubbedCount | Should -Be 0
        $result.Text | Should -Match 'a-default-value'
    }

    It 'counts a parameter once when both its type and its name are secret, and counts nothing for a parameter that has no default' {
        $result = ConvertTo-ScrubbedTemplate -Text '{"$schema":"s","resources":[],"parameters":{"adminPassword":{"type":"securestring","defaultValue":"x"},"apiKey":{"type":"securestring"},"plain":{"type":"string"}}}'
        $result.ScrubbedCount | Should -Be 1
    }

    It 'keeps a parameter without a type when its name is not secret, and scrubs it when its name is' {
        $result = ConvertTo-ScrubbedTemplate -Text '{"$schema":"s","resources":[],"parameters":{"plain":{"defaultValue":"keep-me"},"apiToken":{"defaultValue":"drop-me"}}}'
        $result.ScrubbedCount | Should -Be 1
        $result.Text | Should -Match 'keep-me'
        $result.Text | Should -Not -Match 'drop-me'
    }

    It 'does not read a type that is not text: a type that is a number or a list leaves the default' {
        $result = ConvertTo-ScrubbedTemplate -Text '{"$schema":"s","resources":[],"parameters":{"a":{"type":5,"defaultValue":"keep-a"},"b":{"type":["securestring"],"defaultValue":"keep-b"}}}'
        $result.ScrubbedCount | Should -Be 0
        $result.Text | Should -Match 'keep-a'
        $result.Text | Should -Match 'keep-b'
    }

    It 'does not touch a value outside the parameters: a default-like member of a resource or a variable named password stays' {
        $result = ConvertTo-ScrubbedTemplate -Text '{"$schema":"s","variables":{"password":"in-a-variable"},"resources":[{"name":"x","properties":{"defaultValue":"in-a-resource"}}]}'
        $result.ScrubbedCount | Should -Be 0
        $result.Text | Should -Match 'in-a-variable'
        $result.Text | Should -Match 'in-a-resource'
    }

    It 'is not valid, with an empty text and a count of 0, for a text that is not a template object: <Name>' -ForEach $script:BadTemplateText {
        $result = ConvertTo-ScrubbedTemplate -Text (& $Make)
        $result.Valid | Should -BeFalse
        $result.Text | Should -BeExactly ''
        $result.ScrubbedCount | Should -Be 0
    }

    It 'accepts nesting of 256 levels, refuses 257, and accepts a template with 2000 parameters' {
        (ConvertTo-ScrubbedTemplate -Text (('{"a":' * 256) + '1' + ('}' * 256))).Valid | Should -BeTrue
        (ConvertTo-ScrubbedTemplate -Text (('{"a":' * 257) + '1' + ('}' * 257))).Valid | Should -BeFalse
        $members = @(1..2000 | ForEach-Object { '"p' + $_ + '":{"type":"string","defaultValue":"v"}' }) -join ','
        $result = ConvertTo-ScrubbedTemplate -Text ('{"$schema":"s","resources":[],"parameters":{' + $members + '}}')
        $result.Valid | Should -BeTrue
        $result.ScrubbedCount | Should -Be 0
    }
}

Describe 'ConvertTo-DerivedBicep decompiles locally and never leaves a Bicep file that did not come from a decompile' {
    BeforeEach {
        $script:World = New-DeriveWorld
        Install-DeriveMock -World $script:World
        $script:Dir = Join-Path $TestDrive ('derive-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $script:Dir
        $script:Template = Join-Path $script:Dir 'template.json'
        [System.IO.File]::WriteAllText($script:Template, "{}`n")
        $script:Bicep = Join-Path $script:Dir 'template.bicep'
    }

    It 'writes template.bicep with the header first, a blank line, and the decompiled text, LF line ends, no BOM' {
        $result = ConvertTo-DerivedBicep -TemplatePath $script:Template
        $result.Succeeded | Should -BeTrue
        $result.Path | Should -BeExactly $script:Bicep
        $bytes = [System.IO.File]::ReadAllBytes($script:Bicep)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        @($bytes | Where-Object { $_ -eq 13 }) | Should -HaveCount 0
        $lines = @([System.IO.File]::ReadAllText($script:Bicep) -split "`n")
        $lines[0] | Should -Match '^// DERIVED: .*unreviewed.*NOT DEPLOYABLE'
        $lines[1] | Should -Match '^// A person must review it'
        $lines[2] | Should -Match '^// az bicep decompile has no guaranteed mapping'
        $lines[3] | Should -BeExactly ''
        $lines[4] | Should -BeExactly "param location string = 'westus'"
        @($lines | Where-Object { $_ -match '^//' }) | Should -HaveCount 3
    }

    It 'runs the decompile once, on the template that it was given' {
        $null = ConvertTo-DerivedBicep -TemplatePath $script:Template
        @($script:World.DecompileCall) | Should -Be @($script:Template)
    }

    It 'is not a success, and leaves no Bicep file, when the decompile exits with a code other than 0 (even after it wrote a part of a file)' {
        $script:World.Decompile = 'fail'
        $result = ConvertTo-DerivedBicep -TemplatePath $script:Template
        $result.Succeeded | Should -BeFalse
        Test-Path -LiteralPath $script:Bicep | Should -BeFalse
    }

    It 'is not a success when the decompile exits with 0 and wrote no file' {
        $script:World.Decompile = 'nofile'
        (ConvertTo-DerivedBicep -TemplatePath $script:Template).Succeeded | Should -BeFalse
        Test-Path -LiteralPath $script:Bicep | Should -BeFalse
    }

    It 'is not a success when the decompile raises an exception, and the exception does not escape' {
        $script:World.Decompile = 'throw'
        { ConvertTo-DerivedBicep -TemplatePath $script:Template } | Should -Not -Throw
        (ConvertTo-DerivedBicep -TemplatePath $script:Template).Succeeded | Should -BeFalse
    }

    It 'removes a Bicep file of an earlier run before it decompiles, so a failure never leaves it behind' {
        [System.IO.File]::WriteAllText($script:Bicep, 'an earlier derivation')
        $script:World.Decompile = 'nofile'
        (ConvertTo-DerivedBicep -TemplatePath $script:Template).Succeeded | Should -BeFalse
        Test-Path -LiteralPath $script:Bicep | Should -BeFalse
    }

    It 'keeps the text of az out of the result: only Succeeded and Path' {
        @((ConvertTo-DerivedBicep -TemplatePath $script:Template).PSObject.Properties.Name) | Should -Be @('Succeeded', 'Path')
    }
}

Describe 'The decompile wrapper starts az bicep decompile in its one form' {
    AfterEach { Uninstall-StandIn }

    It 'passes exactly bicep, decompile, --file, the path and --force' {
        Install-StandIn
        $path = Join-Path $TestDrive 'template.json'
        $null = & (Get-Module TemplateDerive) { param($p) Invoke-TemplateDecompileCli -Path $p } $path
        @(Get-Content -LiteralPath $script:StandIn.Log) | Should -Be @('bicep', 'decompile', '--file', $path, '--force')
    }

    It 'returns the exit code and the two streams apart' {
        Install-StandIn -Out @('OUT-1') -Err @('WARNING: best effort') -ExitCode 1
        $run = & (Get-Module TemplateDerive) { param($p) Invoke-TemplateDecompileCli -Path $p } (Join-Path $TestDrive 'template.json')
        $run.ExitCode | Should -Be 1
        @($run.Output) | Should -Be @('OUT-1')
        @($run.ErrorOutput) | Should -Be @('WARNING: best effort')
    }

    It 'refuses a path with a character that the Windows az.cmd shim damages, before az starts: <Name>' -ForEach @(
        @{ Name = 'an ampersand'; Path = 'C:\x&y\template.json' }
        @{ Name = 'a percent sign'; Path = 'C:\x%y\template.json' }
        @{ Name = 'a caret'; Path = 'C:\x^y\template.json' }
        @{ Name = 'a pipe'; Path = 'C:\x|y\template.json' }
        @{ Name = 'a redirection'; Path = 'C:\x>y\template.json' }
        @{ Name = 'a double quote'; Path = 'C:\x"y\template.json' }
        @{ Name = 'a line feed'; Path = "C:\x`ny\template.json" }
    ) {
        Install-StandIn
        $failure = Get-Refusal -Action { & (Get-Module TemplateDerive) { param($p) Invoke-TemplateDecompileCli -Path $p } $Path }
        $failure | Should -BeOfType ([System.ArgumentException])
        Test-Path -LiteralPath $script:StandIn.Log | Should -BeFalse
    }
}

Describe 'Write-DerivedArtifact and Clear-DerivedArtifact write template.json, template.bicep and derived.json and nothing else' {
    BeforeEach {
        $script:World = New-DeriveWorld
        Install-DeriveMock -World $script:World
        $script:Folder = Join-Path $TestDrive ('derived-' + [guid]::NewGuid().ToString('N'))
        $script:Export = [pscustomobject]@{ State = 'complete'; Text = ((Get-ExportLine) -join "`n"); ResourceCount = 2; ExportedCount = 2; ErrorLineCount = 0 }
    }

    It 'writes the three files, and returns the facts of the derivation' {
        $result = Write-DerivedArtifact -Folder $script:Folder -Export $script:Export
        $result.Valid | Should -BeTrue
        $result.Decompile | Should -BeExactly 'succeeded'
        $result.ScrubbedCount | Should -Be 8
        @(Get-AllFile -Root $script:Folder | Sort-Object) | Should -Be @(
            [System.IO.Path]::DirectorySeparatorChar + 'derived.json'
            [System.IO.Path]::DirectorySeparatorChar + 'template.bicep'
            [System.IO.Path]::DirectorySeparatorChar + 'template.json')
        @($result.PSObject.Properties.Name) | Should -Be @('Valid', 'Decompile', 'ScrubbedCount', 'Warning', 'TemplateSha256', 'SourceDigest')
    }

    It 'writes template.json as the scrubbed text, UTF-8 without a BOM' {
        $null = Write-DerivedArtifact -Folder $script:Folder -Export $script:Export
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $script:Folder 'template.json'))
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        $script:Utf8.GetString($bytes) | Should -BeExactly (ConvertTo-ScrubbedTemplate -Text $script:Export.Text).Text
        foreach ($value in $script:Planted) { $script:Utf8.GetString($bytes) | Should -Not -Match ([regex]::Escape($value)) }
    }

    It 'writes derived.json with the seven members in order, the label derived, the two hashes and reviewed false' {
        $result = Write-DerivedArtifact -Folder $script:Folder -Export $script:Export
        $path = Join-Path $script:Folder 'derived.json'
        $bytes = [System.IO.File]::ReadAllBytes($path)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        $bytes[-1] | Should -Be 10
        $bytes[-2] | Should -Not -Be 10
        @($bytes | Where-Object { $_ -eq 13 }) | Should -HaveCount 0
        $derived = ConvertFrom-Json -InputObject ($script:Utf8.GetString($bytes))
        @($derived.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'label', 'sourceDigest', 'templateSha256', 'decompile', 'warnings', 'reviewed')
        $derived.schemaVersion | Should -Be 1
        $derived.label | Should -BeExactly 'derived'
        $derived.decompile | Should -BeExactly 'succeeded'
        $derived.reviewed | Should -BeFalse
        $derived.sourceDigest | Should -MatchExactly '\A[0-9a-f]{64}\z'
        $derived.templateSha256 | Should -MatchExactly '\A[0-9a-f]{64}\z'
        $derived.sourceDigest | Should -BeExactly $result.SourceDigest
        $derived.templateSha256 | Should -BeExactly $result.TemplateSha256
    }

    It 'names in sourceDigest the hash of the exported text before the scrub, and in templateSha256 the hash of the bytes of template.json, which is what a review record must name' {
        $result = Write-DerivedArtifact -Folder $script:Folder -Export $script:Export
        $result.SourceDigest | Should -BeExactly (Get-Hash -Byte ($script:Utf8.GetBytes($script:Export.Text)))
        $result.TemplateSha256 | Should -BeExactly (Get-Hash -Byte ([System.IO.File]::ReadAllBytes((Join-Path $script:Folder 'template.json'))))
        $result.SourceDigest | Should -Not -BeExactly $result.TemplateSha256
        (Get-FileHash -LiteralPath (Join-Path $script:Folder 'template.json') -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $result.TemplateSha256
    }

    It 'warns with fixed words, in the order export-completed-with-errors, decompile-failed, secrets-scrubbed, and never with a message of az: <Name>' -ForEach @(
        @{ Name = 'a complete export that decompiled and had secrets'; State = 'complete'; Decompile = 'ok'; Text = 'fixture'; Expect = @('secrets-scrubbed') }
        @{ Name = 'a partial export that decompiled and had secrets'; State = 'partial'; Decompile = 'ok'; Text = 'fixture'; Expect = @('export-completed-with-errors', 'secrets-scrubbed') }
        @{ Name = 'a complete export whose decompile failed'; State = 'complete'; Decompile = 'fail'; Text = 'fixture'; Expect = @('decompile-failed', 'secrets-scrubbed') }
        @{ Name = 'a partial export whose decompile failed'; State = 'partial'; Decompile = 'fail'; Text = 'fixture'; Expect = @('export-completed-with-errors', 'decompile-failed', 'secrets-scrubbed') }
        @{ Name = 'a complete export with no secret that decompiled'; State = 'complete'; Decompile = 'ok'; Text = 'plain'; Expect = @() }
    ) {
        $script:World.Decompile = $Decompile
        $text = $(if ($Text -ceq 'fixture') { $script:Export.Text } else { '{"$schema":"s","resources":[],"parameters":{"location":{"type":"string","defaultValue":"westus"}}}' })
        $export = [pscustomobject]@{ State = $State; Text = $text }
        $result = Write-DerivedArtifact -Folder $script:Folder -Export $export
        $result.Warning.Count | Should -Be $Expect.Count
        if ($Expect.Count -gt 0) { @($result.Warning) | Should -Be $Expect }
        $derived = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Folder 'derived.json')))
        @($derived.warnings).Count | Should -Be $Expect.Count
        if ($Expect.Count -gt 0) { @($derived.warnings) | Should -Be $Expect }
        ($derived | ConvertTo-Json -Depth 5) | Should -Not -MatchExactly 'Decompilation|WARNING|best-effort'
    }

    It 'writes no template.bicep, and says decompile failed, when the decompile fails' {
        $script:World.Decompile = 'fail'
        $result = Write-DerivedArtifact -Folder $script:Folder -Export $script:Export
        $result.Valid | Should -BeTrue
        $result.Decompile | Should -BeExactly 'failed'
        Test-Path -LiteralPath (Join-Path $script:Folder 'template.bicep') | Should -BeFalse
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Folder 'derived.json')))).decompile | Should -BeExactly 'failed'
    }

    It 'returns Valid false and writes nothing for an export that is not complete or partial, or that has no text, or whose text does not scrub: <Name>' -ForEach @(
        @{ Name = 'an unavailable export'; Export = ([pscustomobject]@{ State = 'unavailable'; Text = '{"$schema":"s","resources":[]}' }) }
        @{ Name = 'an export without a state'; Export = ([pscustomobject]@{ Text = '{"$schema":"s","resources":[]}' }) }
        @{ Name = 'an export without a text'; Export = ([pscustomobject]@{ State = 'complete' }) }
        @{ Name = 'an export whose state is in another letter case'; Export = ([pscustomobject]@{ State = 'Complete'; Text = '{"$schema":"s","resources":[]}' }) }
        @{ Name = 'a text that is not a template object'; Export = ([pscustomobject]@{ State = 'complete'; Text = '[]' }) }
        @{ Name = 'a text whose parameters are a list'; Export = ([pscustomobject]@{ State = 'complete'; Text = '{"$schema":"s","resources":[],"parameters":[]}' }) }
    ) {
        $result = Write-DerivedArtifact -Folder $script:Folder -Export $Export
        $result.Valid | Should -BeFalse
        Test-Path -LiteralPath $script:Folder | Should -BeFalse
        Should -Invoke Invoke-TemplateDecompileCli -ModuleName TemplateDerive -Times 0 -Exactly
    }

    It 'clears the three files of an earlier derivation and nothing else, and does not fail for a folder that is not there' {
        $null = New-Item -ItemType Directory -Force -Path $script:Folder
        foreach ($name in @('template.json', 'template.bicep', 'derived.json', 'notes.txt')) { [System.IO.File]::WriteAllText((Join-Path $script:Folder $name), 'x') }
        Clear-DerivedArtifact -Folder $script:Folder
        @(Get-AllFile -Root $script:Folder) | Should -Be @([System.IO.Path]::DirectorySeparatorChar + 'notes.txt')
        { Clear-DerivedArtifact -Folder (Join-Path $TestDrive 'no-such-folder') } | Should -Not -Throw
    }

    It 'replaces the three files of an earlier derivation, so a derived.json never describes other files than the ones beside it' {
        $null = New-Item -ItemType Directory -Force -Path $script:Folder
        [System.IO.File]::WriteAllText((Join-Path $script:Folder 'template.bicep'), 'a Bicep file of an earlier run')
        $script:World.Decompile = 'nofile'
        $null = Write-DerivedArtifact -Folder $script:Folder -Export $script:Export
        Test-Path -LiteralPath (Join-Path $script:Folder 'template.bicep') | Should -BeFalse
    }

    It 'leaves no derived.json and no template.bicep of an earlier derivation beside the new template.json when the writing stops after it' {
        $null = New-Item -ItemType Directory -Force -Path $script:Folder
        foreach ($name in @('template.json', 'template.bicep', 'derived.json')) { [System.IO.File]::WriteAllText((Join-Path $script:Folder $name), 'of an earlier run') }
        Mock ConvertTo-DerivedBicep -ModuleName TemplateDerive -MockWith { throw [System.InvalidOperationException]::new('the writing stopped') }
        $failure = Get-Refusal -Action { Write-DerivedArtifact -Folder $script:Folder -Export $script:Export }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Message | Should -BeLike '*the writing stopped*'
        Test-Path -LiteralPath (Join-Path $script:Folder 'derived.json') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Folder 'template.bicep') | Should -BeFalse
        [System.IO.File]::ReadAllText((Join-Path $script:Folder 'template.json')) | Should -Not -BeExactly 'of an earlier run'
    }
}

Describe 'Assert-TemplateReviewed throws the typed ReviewRequired unless a review record names the current hash of the file' {
    It 'returns nothing for a record that names the hash of the file: <Name>' -ForEach $script:GoodRecord {
        $case = Write-ReviewCase -Raw $Raw
        $outcome = Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record
        $outcome | Should -BeNullOrEmpty
    }

    It 'refuses with ReviewRequired and the detail record-invalid: <Name>' -ForEach $script:BadRecord {
        $case = Write-ReviewCase -Raw $Raw
        $failure = Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record }
        $failure | Should -BeOfType ([ReviewRequired])
        $failure.Detail | Should -BeExactly 'record-invalid'
    }

    It 'refuses with ReviewRequired and the detail hash-mismatch: <Name>' -ForEach $script:MismatchRecord {
        $case = Write-ReviewCase -Raw $Raw
        $failure = Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record }
        $failure | Should -BeOfType ([ReviewRequired])
        $failure.Detail | Should -BeExactly 'hash-mismatch'
    }

    It 'refuses with the detail record-missing when there is no record file, or the record path is a folder' {
        $case = Write-ReviewCase -Raw '{}'
        Remove-Item -LiteralPath $case.Record
        (Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record }).Detail | Should -BeExactly 'record-missing'
        (Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath (Split-Path -Parent $case.Record) }).Detail | Should -BeExactly 'record-missing'
    }

    It 'throws an ArgumentException, not a refusal, for a template file that is not there' {
        $case = Write-ReviewCase -Raw '{{hash}}'
        $failure = Get-Refusal -Action { Assert-TemplateReviewed -Path (Join-Path $TestDrive 'no-such-template.json') -ReviewRecordPath $case.Record }
        $failure | Should -BeOfType ([System.ArgumentException])
        $failure | Should -Not -BeOfType ([ReviewRequired])
    }

    It 'refuses a record that is not valid UTF-8 as record-invalid, and reads one with a BOM' {
        $case = Write-ReviewCase -Raw '{"reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}"}'
        $good = [System.IO.File]::ReadAllBytes($case.Record)
        [System.IO.File]::WriteAllBytes($case.Record, [byte[]](0xEF, 0xBB, 0xBF) + $good)
        Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record
        # An invalid byte inside a string value is read as the replacement character unless the decoder throws, and the JSON around it is well formed: only a strict decoder makes this record invalid.
        $head = [System.Text.Encoding]::ASCII.GetBytes('{"reviewedBy":"A')
        $tail = [System.Text.Encoding]::ASCII.GetBytes('","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"' + $case.Hash + '"}')
        [System.IO.File]::WriteAllBytes($case.Record, [byte[]]($head + [byte[]](0xC3, 0x28) + $tail))
        (Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record }).Detail | Should -BeExactly 'record-invalid'
        [System.IO.File]::WriteAllBytes($case.Record, [byte[]](0x7B, 0xC3, 0x28, 0x7D))
        (Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record }).Detail | Should -BeExactly 'record-invalid'
    }

    It 'compares the hash with the bytes of the file as they are now: a change of one byte of the template is a mismatch' {
        $case = Write-ReviewCase -Raw '{"reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{hash}}"}'
        Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record
        [System.IO.File]::AppendAllText($case.Template, ' ')
        (Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record }).Detail | Should -BeExactly 'hash-mismatch'
    }

    It 'names no value of the record in the message of a refusal' {
        $case = Write-ReviewCase -Raw '{"reviewedBy":"Quincy Q. Reviewer","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"{{flip}}"}'
        $failure = Get-Refusal -Action { Assert-TemplateReviewed -Path $case.Template -ReviewRecordPath $case.Record }
        $failure.Message | Should -Not -Match 'Quincy'
        $failure.Message | Should -Not -Match $case.Hash.Substring(0, 12)
        $failure.Message | Should -Match 'hash-mismatch'
    }

    It 'accepts the record that Write-DerivedArtifact makes possible: the hash in derived.json, copied into a record, passes' {
        $world = New-DeriveWorld
        Install-DeriveMock -World $world
        $folder = Join-Path $TestDrive ('derived-' + [guid]::NewGuid().ToString('N'))
        $result = Write-DerivedArtifact -Folder $folder -Export ([pscustomobject]@{ State = 'complete'; Text = ((Get-ExportLine) -join "`n") })
        $recordPath = Join-Path $folder 'review.json'
        [System.IO.File]::WriteAllText($recordPath, '{"reviewedBy":"Ann","reviewedAt":"2026-11-13T10:11:12Z","templateSha256":"' + $result.TemplateSha256 + '"}')
        Assert-TemplateReviewed -Path (Join-Path $folder 'template.json') -ReviewRecordPath $recordPath
    }
}

Describe 'Test-TemplateDeriveOption checks the option deploy by name and type' {
    It 'accepts deploy false and returns Deploy false, and accepts deploy true and returns Deploy true: the refusal of true is the caller''s' {
        $false1 = Test-TemplateDeriveOption -Options (Get-GoodOption)
        $false1.Valid | Should -BeTrue
        $false1.Deploy | Should -BeFalse
        $false1.Reason | Should -BeNullOrEmpty
        $false1.Detail | Should -BeNullOrEmpty
        $true1 = Test-TemplateDeriveOption -Options (Get-GoodOption -Change @{ deploy = $true })
        $true1.Valid | Should -BeTrue
        $true1.Deploy | Should -BeTrue
        @($false1.PSObject.Properties.Name) | Should -Be @('Valid', 'Reason', 'Detail', 'Key', 'Deploy')
    }

    It 'refuses a deploy that is not exactly a boolean, with the detail deploy-option: <Name>' -ForEach $script:BadDeploy {
        $verdict = Test-TemplateDeriveOption -Options @{ deploy = (& $Make) }
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'deploy-option'
        $verdict.Key | Should -BeExactly 'deploy'
        $verdict.Deploy | Should -BeFalse
    }

    It 'refuses an option name that is not exactly deploy, naming it and never a value: <Name>' -ForEach $script:BadOptionName {
        $options = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $options['deploy'] = $false
        $options[$Key] = 'a-value-that-must-not-be-shown'
        $verdict = Test-TemplateDeriveOption -Options $options
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'unknown-option'
        $verdict.Key | Should -Not -Match 'must-not-be-shown'
        $verdict.Key | Should -Match '\A[\x20-\x7E]*\z'
    }

    It 'reports an unknown option before a deploy that is wrong' {
        (Test-TemplateDeriveOption -Options @{ deploy = 'x'; other = 1 }).Detail | Should -BeExactly 'unknown-option'
    }

    It 'refuses a missing deploy and null options as deploy-option, and options that are not a dictionary as options' {
        (Test-TemplateDeriveOption -Options @{}).Detail | Should -BeExactly 'deploy-option'
        (Test-TemplateDeriveOption -Options $null).Detail | Should -BeExactly 'deploy-option'
        foreach ($value in @('deploy', 5, @('deploy'), $true)) { (Test-TemplateDeriveOption -Options $value).Detail | Should -BeExactly 'options' }
    }

    It 'cuts a long option name in the detail to 40 characters and shows a name that is not text as empty' {
        $options = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $options['deploy'] = $false
        $options[('x' * 60)] = 1
        (Test-TemplateDeriveOption -Options $options).Key | Should -BeExactly (('x' * 40) + '...')
        $keyed = [System.Collections.Generic.Dictionary[object, object]]::new()
        $keyed[5] = 1
        (Test-TemplateDeriveOption -Options $keyed).Key | Should -BeExactly ''
    }

    It 'does not change the options' {
        $options = Get-GoodOption
        $before = ConvertTo-Json -InputObject $options -Compress
        $null = Test-TemplateDeriveOption -Options $options
        (ConvertTo-Json -InputObject $options -Compress) | Should -BeExactly $before
    }
}

Describe 'The sources of TemplateDerive.psm1: one door for az group export, one for the local decompile, nothing that deploys' {
    BeforeAll {
        $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
        $script:ModuleTree = ConvertTo-ScanTree -Text $script:ModuleText
    }

    It 'calls az in two functions and only there: Invoke-TemplateExportCli (group export) and Invoke-TemplateDecompileCli (bicep decompile)' {
        $calls = @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(az|az\.cmd|az\.exe)\z')
        $calls | Should -HaveCount 2
        @($calls | ForEach-Object { Get-EnclosingFunction -Ast $_.Ast } | Sort-Object) | Should -Be @('Invoke-TemplateDecompileCli', 'Invoke-TemplateExportCli')
    }

    It 'holds the exact argument array of the export and the exact command of the decompile' {
        $script:ModuleText | Should -Match ([regex]::Escape("`$argument = [string[]]@('group', 'export', '--name', `$Group, '--only-show-errors')"))
        $script:ModuleText | Should -Match ([regex]::Escape('& az @argument 2>&1'))
        $script:ModuleText | Should -Match ([regex]::Escape('& az bicep decompile --file $Path --force 2>&1'))
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern '\Aexport\z' | Where-Object { $_.Text -ceq 'export' }) | Should -HaveCount 1
    }

    It 'starts no other process, makes no web call, and runs nothing from text' {
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex|cmd|cmd\.exe|powershell|pwsh|bash|sh)\z') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match 'System\.Diagnostics\.Process'
        $script:ModuleText | Should -Not -Match '(?i)Net\.Http|WebClient|HttpClient'
    }

    It 'deploys nothing: no deployment or what-if word, no template-file or parameters argument, no import of the module that builds the twin' {
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern '(?i)deployment|what-if|template-file') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match '(?i)TwinStack|New-Az|Invoke-TwinStack|--template-file|--parameters'
    }

    It 'imports only ScanJson, ScanEngine.Common and ScanQuery, plainly, and has no Write-Host, no empty catch block and no deferred-work marker' {
        $imports = @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AImport-Module\z')
        @($imports | ForEach-Object { [regex]::Match($_.Ast.Extent.Text, '([\w.]+)\.psm1').Groups[1].Value }) | Should -Be @('ScanJson', 'ScanEngine.Common', 'ScanQuery')
        $script:ModuleText | Should -Not -Match '(?i)import-module[^\r\n]*-(Force|Global)'
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AWrite-Host\z') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match 'catch\s*\{\s*\}'
        $script:ModuleText | Should -Not -Match '(?i)\b(TODO|FIXME|HACK|XXX)\b'
    }

    It 'holds no GUID-shaped text and is ASCII' {
        $script:ModuleText | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        @([System.IO.File]::ReadAllBytes($script:ModulePath) | Where-Object { $_ -gt 127 }) | Should -HaveCount 0
    }

    It 'marks the partial signal of the command line as unverified, in the header of the module' {
        $script:ModuleText | Should -Match '(?m)^\s*unverified: that the command line reports a completed-with-errors export'
    }

    It 'exports exactly the nine functions, and none of them takes a parameter that could carry a derived path into a deployment' {
        $commands = @(Get-Command -Module TemplateDerive)
        @($commands | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Assert-TemplateReviewed', 'Clear-DerivedArtifact', 'ConvertTo-DerivedBicep', 'ConvertTo-ScrubbedTemplate', 'Export-SourceTemplate', 'Invoke-TemplateExportCli', 'Test-SourceGroupName', 'Test-TemplateDeriveOption', 'Write-DerivedArtifact')
        $common = [System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
        $names = @($commands | ForEach-Object { $_.Parameters.Keys } | Where-Object { $_ -notin $common } | Sort-Object -Unique)
        $names | Should -Be @('Context', 'Export', 'Folder', 'Group', 'Options', 'Path', 'ReviewRecordPath', 'TemplatePath', 'Text')
    }

    It 'finds a planted deployment, a planted second az call and a planted Start-Process with the scans above (control)' {
        $planted = ConvertTo-ScanTree -Text "function Get-X { az deployment group create --template-file `$derived; Start-Process 'x'; `$a = 'deployment' } function Get-Y { az group export }"
        @(Find-CommandCall -Tree $planted -NamePattern '\Aaz\z').Count | Should -Be 2
        @(Find-CommandCall -Tree $planted -NamePattern '\AStart-Process\z').Count | Should -Be 1
        @(Find-StringLiteral -Tree $planted -Pattern '(?i)deployment').Count | Should -Be 2
    }
}

Describe 'the module entrypoint template-derive.ps1 answers the pre-flight and returns one stage-module result' {
    BeforeAll {
        function Get-DescriptorDefault { ConvertFrom-Json -InputObject $script:DescriptorText -AsHashtable -Depth 20 | ForEach-Object { $_['options']['defaults'] } }
        function Invoke-Entry {
            param([Parameter(Mandatory)]$Context, [hashtable]$Options, [switch]$Preflight)
            if ($null -eq $Options) { $Options = Get-DescriptorDefault }
            if ($Preflight) { return , @(& $script:EntryPath -Context $Context -Options $Options -Preflight) }
            & $script:EntryPath -Context $Context -Options $Options
        }
    }

    BeforeEach {
        $script:World = New-DeriveWorld
        Install-DeriveMock -World $script:World
        $script:Dir = Join-Path $TestDrive ('run-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $script:Dir
        $script:Context = New-DeriveContext -ArtifactsDir $script:Dir
        $script:Folder = Join-Path $script:Dir 'stage-modules' 'deploy' 'derived'
    }

    Context 'the pre-flight' {
        It 'answers one ok row for each of the two checks, in the order customer-config, review-required, and reads nothing' {
            $rows = Invoke-Entry -Context $script:Context -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'review-required')
            @($rows | ForEach-Object { $_.kind }) | Should -Be @('customer-config', 'customer-config')
            foreach ($row in $rows) { $row.ok | Should -BeTrue; $row.message | Should -Not -BeNullOrEmpty }
            Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 0 -Exactly
            Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
        }

        It 'ends at customer-config for a refused option, naming the option and never its value' {
            $rows = Invoke-Entry -Context $script:Context -Options @{ deploy = 'false' } -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].message | Should -Match 'deploy'
            $rows[0].remediation | Should -Not -BeNullOrEmpty
        }

        It 'names an option that the module does not have and never its value: <Key>' -ForEach @(@{ Key = 'Deploy' }, @{ Key = 'phase' }) {
            $options = Get-DescriptorDefault
            $options[$Key] = 'value-that-must-not-be-shown'
            $rows = Invoke-Entry -Context $script:Context -Options $options -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].message | Should -Not -Match 'must-not-be-shown'
            $rows[0].message | Should -Match ([regex]::Escape($Key))
        }

        It 'ends at customer-config for a source group that is not a group name or that holds a parenthesis' -ForEach @(@{ Group = "rg-a'b" }, @{ Group = 'rg-(a)' }, @{ Group = '' }) {
            $context = New-DeriveContext -ArtifactsDir $script:Dir
            $context.SourceCellRg = $Group
            $rows = Invoke-Entry -Context $context -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].message | Should -Match 'source resource group'
        }

        It 'answers review-required, not ok, when deploy is true, after an ok customer-config row' {
            $rows = Invoke-Entry -Context $script:Context -Options @{ deploy = $true } -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'review-required')
            $rows[0].ok | Should -BeTrue
            $rows[1].ok | Should -BeFalse
            $rows[1].remediation | Should -Not -BeNullOrEmpty
        }

        It 'reports a refused option before a deploy that is true, and the group before the deploy' {
            $rows = Invoke-Entry -Context $script:Context -Options @{ deploy = $true; extra = 1 } -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $context = New-DeriveContext -ArtifactsDir $script:Dir
            $context.SourceCellRg = ''
            $rows = Invoke-Entry -Context $context -Options @{ deploy = $true } -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
        }

        It 'has no side effect: nothing is written, not even for a refusal' {
            $null = Invoke-Entry -Context $script:Context -Preflight
            $null = Invoke-Entry -Context $script:Context -Options @{ deploy = $true } -Preflight
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
        }
    }

    Context 'the body: a derivation' {
        It 'returns a valid complete result: advisory, not required, scope resource, and the artifact path of derived.json' {
            $result = Invoke-Entry -Context $script:Context
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'template-derive'
            $result.module.class | Should -BeExactly 'twin-builder'
            $result.module.maturity | Should -BeExactly 'ga'
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.unit | Should -BeExactly 'resource'
            $result.coverage.scope.total | Should -Be 2
            $result.coverage.scope.inspected | Should -Be 2
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/derived/derived.json'
            @($result.findings) | Should -HaveCount 0
            @($result.measurements) | Should -HaveCount 0
        }

        It 'writes template.json, template.bicep and derived.json under stage-modules/deploy/derived, and nothing else' {
            $null = Invoke-Entry -Context $script:Context
            $sep = [System.IO.Path]::DirectorySeparatorChar
            @(Get-AllFile -Root $script:Dir | Sort-Object) | Should -Be @(
                "${sep}stage-modules${sep}deploy${sep}derived${sep}derived.json"
                "${sep}stage-modules${sep}deploy${sep}derived${sep}template.bicep"
                "${sep}stage-modules${sep}deploy${sep}derived${sep}template.json")
        }

        It 'exports the source group of the run, counts it first, and decompiles the template that it wrote' {
            $null = Invoke-Entry -Context $script:Context
            @($script:World.ExportCall) | Should -Be @('rg-source-1')
            $script:World.GraphCall | Should -HaveCount 1
            $script:World.GraphCall[0].Query | Should -Match "resourceGroup =~ 'rg-source-1'"
            @($script:World.DecompileCall) | Should -Be @((Join-Path $script:Folder 'template.json'))
        }

        It 'labels what it wrote derived: the document, the header of the Bicep and derived.json, with no planted value in any of them' {
            $null = Invoke-Entry -Context $script:Context
            $template = [System.IO.File]::ReadAllText((Join-Path $script:Folder 'template.json'))
            $bicep = [System.IO.File]::ReadAllText((Join-Path $script:Folder 'template.bicep'))
            $derived = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Folder 'derived.json')))
            (ConvertTo-Node -Text $template)['metadata']['label'].GetValue[string]() | Should -BeExactly 'derived'
            $bicep | Should -Match '(?s)\A// DERIVED: .*NOT DEPLOYABLE'
            $derived.label | Should -BeExactly 'derived'
            $derived.reviewed | Should -BeFalse
            $derived.templateSha256 | Should -BeExactly (Get-Hash -Byte ([System.IO.File]::ReadAllBytes((Join-Path $script:Folder 'template.json'))))
            @($derived.warnings) | Should -Be @('secrets-scrubbed')
            foreach ($value in $script:Planted) {
                foreach ($text in @($template, $bicep, (ConvertTo-Json -InputObject $derived -Depth 5))) { $text | Should -Not -Match ([regex]::Escape($value)) }
            }
        }

        It 'is partial with the reason export-error, and warns, when the export finished with errors; inspected is what the export holds' {
            $script:World.Count = 5
            $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = (Get-ExportLine); ErrorOutput = [string[]]@('ERROR: a resource could not be exported') }
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'export-error'
            $result.coverage.scope.total | Should -Be 5
            $result.coverage.scope.inspected | Should -Be 2
            $result.coverage.fraction | Should -Be 0.4
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/derived/derived.json'
            $derived = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Folder 'derived.json')))
            @($derived.warnings) | Should -Be @('export-completed-with-errors', 'secrets-scrubbed')
            ($derived | ConvertTo-Json -Depth 5) | Should -Not -Match 'a resource could not'
        }

        It 'never counts more inspected than total, when the export holds more resources than the count said' {
            $script:World.Count = 1
            $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = (Get-ExportLine); ErrorOutput = [string[]]@('ERROR: x') }
            $result = Invoke-Entry -Context $script:Context
            $result.coverage.scope.total | Should -Be 1
            $result.coverage.scope.inspected | Should -Be 1
        }

        It 'is partial with the reason export-error, with no template.bicep, when the decompile fails; the export itself was complete' {
            $script:World.Decompile = 'fail'
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'export-error'
            $result.coverage.scope.inspected | Should -Be 2
            Test-Path -LiteralPath (Join-Path $script:Folder 'template.bicep') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Folder 'template.json') | Should -BeTrue
            $derived = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Folder 'derived.json')))
            $derived.decompile | Should -BeExactly 'failed'
            @($derived.warnings) | Should -Be @('decompile-failed', 'secrets-scrubbed')
        }

        It 'is complete for a group with no resource, with a scope of 0 of 0' {
            $script:World.Count = 0
            $script:World.Export = [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('{"$schema":"s","contentVersion":"1.0.0.0","resources":[]}'); ErrorOutput = [string[]]@() }
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 0
        }

        It 'does not change the context or the options that it is given' {
            $options = Get-DescriptorDefault
            $beforeOptions = ConvertTo-Json -InputObject $options -Depth 10 -Compress
            $beforeContext = ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress
            $null = Invoke-Entry -Context $script:Context -Options $options
            (ConvertTo-Json -InputObject $options -Depth 10 -Compress) | Should -BeExactly $beforeOptions
            (ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress) | Should -BeExactly $beforeContext
        }
    }

    Context 'the body: a refusal leaves no file that looks current' {
        BeforeEach {
            $null = New-Item -ItemType Directory -Force -Path $script:Folder
            foreach ($name in @('template.json', 'template.bicep', 'derived.json')) { [System.IO.File]::WriteAllText((Join-Path $script:Folder $name), 'from an earlier run') }
        }

        It 'is unavailable(review-required), before any call, for deploy true, and removes the files of an earlier derivation' {
            $result = Invoke-Entry -Context $script:Context -Options @{ deploy = $true }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'review-required'
            $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
            Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 0 -Exactly
            Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
            Get-AllFile -Root $script:Folder | Should -HaveCount 0
        }

        It 'is unavailable(<Reason>) and removes the files of an earlier derivation: <Name>' -ForEach @(
            @{ Name = 'more than 200 resources'; Reason = 'export-limit'; Setup = { param($fakeWorld) $fakeWorld.Count = 201 } }
            @{ Name = 'a count that cannot be read'; Reason = 'export-error'; Setup = { param($fakeWorld) $fakeWorld.Count = 'fail' } }
            @{ Name = 'a failed export'; Reason = 'export-error'; Setup = { param($fakeWorld) $fakeWorld.Export = [pscustomobject]@{ ExitCode = 1; Output = [string[]]@(); ErrorOutput = [string[]]@('ERROR: x') } } }
            @{ Name = 'an output that is not a template'; Reason = 'export-error'; Setup = { param($fakeWorld) $fakeWorld.Export = [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('not json'); ErrorOutput = [string[]]@() } } }
            @{ Name = 'a template whose parameters are a list, which does not scrub'; Reason = 'export-error'; Setup = { param($fakeWorld) $fakeWorld.Export = [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('{"$schema":"s","resources":[],"parameters":[]}'); ErrorOutput = [string[]]@() } } }
            @{ Name = 'an az that is not installed'; Reason = 'export-error'; Setup = { param($fakeWorld) $fakeWorld.Export = 'missing' } }
        ) {
            & $Setup $script:World
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly $Reason
            $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
            Get-AllFile -Root $script:Folder | Should -HaveCount 0
        }

        It 'is unavailable(customer-config) for a refused option, a refused source group or no artifacts folder, reads nothing, and leaves the earlier files alone' {
            (Invoke-Entry -Context $script:Context -Options @{ deploy = 'x' }).coverage.reason | Should -BeExactly 'customer-config'
            $context = New-DeriveContext -ArtifactsDir $script:Dir
            $context.SourceCellRg = "rg-a'b"
            (Invoke-Entry -Context $context).coverage.reason | Should -BeExactly 'customer-config'
            $context = New-DeriveContext -ArtifactsDir $script:Dir
            $context.ArtifactsDir = ''
            (Invoke-Entry -Context $context).coverage.reason | Should -BeExactly 'customer-config'
            Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 0 -Exactly
            Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
            Get-AllFile -Root $script:Folder | Should -HaveCount 3
        }

        It 'is unavailable(customer-config) for a subscription that is not a GUID, from the export, and removes the earlier files' {
            $context = New-DeriveContext -ArtifactsDir $script:Dir
            $context.SubscriptionId = 'not-a-guid'
            (Invoke-Entry -Context $context).coverage.reason | Should -BeExactly 'customer-config'
            Get-AllFile -Root $script:Folder | Should -HaveCount 0
        }

        It 'is unavailable(timeout), reading nothing, when the deadline has passed; when a read raises ScanDeadlineExceeded; and when the deadline passes after the count' {
            $late = New-DeriveContext -ArtifactsDir $script:Dir -Deadline ([datetime]::UtcNow.AddMinutes(-1))
            (Invoke-Entry -Context $late).coverage.reason | Should -BeExactly 'timeout'
            Should -Invoke Invoke-ScanAzGraph -ModuleName TemplateDerive -Times 0 -Exactly
            Get-AllFile -Root $script:Folder | Should -HaveCount 3
            $script:World.Count = 'deadline'
            (Invoke-Entry -Context $script:Context).coverage.reason | Should -BeExactly 'timeout'
            $script:World.Count = 2
            $script:World.ExpireAfterCount = $true
            (Invoke-Entry -Context $script:Context).coverage.reason | Should -BeExactly 'timeout'
            Should -Invoke Invoke-TemplateExportCli -ModuleName TemplateDerive -Times 0 -Exactly
        }
    }

    Context 'the file' {
        It 'follows the entrypoint (-Context mandatory, -Options a hashtable, -Preflight a switch), calls no az and no Invoke-RestMethod, and holds no GUID' {
            $text = [System.IO.File]::ReadAllText($script:EntryPath)
            $tree = ConvertTo-ScanTree -Text $text
            (@($tree.ParamBlock.Parameters) | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',' | Should -BeExactly 'Context,Options,Preflight'
            @(Find-CommandCall -Tree $tree -NamePattern '\A(az|az\.cmd|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex|Write-Host)\z') | Should -HaveCount 0
            $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
            $text | Should -Not -Match '(?i)import-module[^\r\n]*-(Force|Global)'
            $text | Should -Not -Match '(?i)--template-file|--parameters'
        }
    }
}

Describe 'the descriptor template-derive.json: a best-effort module that never deploys' {
    BeforeAll {
        $script:CellType = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    }

    It 'validates under the descriptor schema of the catalog' {
        (Test-Json -Json $script:DescriptorText -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json $script:DescriptorText.Replace('"retires": []', '"retires": [], "extra": 1') -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'carries the members of the descriptor and the choices of the module: ga, weight 0, the three reasons, no egress, in-development, disabled and advisory everywhere' {
        $d = $script:Descriptor
        $d.id | Should -BeExactly 'template-derive'
        $d.stage | Should -BeExactly 'deploy'
        $d.class | Should -BeExactly 'twin-builder'
        $d.tier | Should -BeExactly 'P2'
        $d.native | Should -BeTrue
        $d.group | Should -BeExactly 'twin-fidelity'
        $d.status | Should -BeExactly 'in-development'
        $d.maturity | Should -BeExactly 'ga'
        $d.weight | Should -Be 0
        @($d.appliesTo) | Should -Be @('environment')
        $d.verdictSource | Should -BeExactly 'control-plane'
        @($d.retires) | Should -HaveCount 0
        $d.implementation.script | Should -BeExactly 'template-derive.ps1'
        @($d.docs) | Should -Be @('S01', 'S05', 'S06', 'S07')
        $d.billing.model | Should -BeExactly 'none'
        @($d.egress) | Should -HaveCount 0
        @($d.reasons) | Should -Be @('export-limit', 'export-error', 'review-required')
        foreach ($cell in $script:CellType) {
            $entry = $d.defaults.byCellType.$cell
            $entry.enabled | Should -BeFalse -Because $cell
            $entry.mode | Should -BeExactly 'advisory' -Because $cell
            $entry.required | Should -BeFalse -Because $cell
        }
    }

    It 'declares Reader at the source group and the custom role Forge Template Exporter at the source group with the one export action, as data' {
        @($script:Descriptor.identityRoles) | Should -HaveCount 2
        $reader = @($script:Descriptor.identityRoles)[0]
        $reader.kind | Should -BeExactly 'builtin'
        $reader.name | Should -BeExactly 'Reader'
        $reader.scope | Should -BeExactly 'source'
        $reader.PSObject.Properties['actions'] | Should -BeNullOrEmpty
        $exporter = @($script:Descriptor.identityRoles)[1]
        $exporter.kind | Should -BeExactly 'custom'
        $exporter.name | Should -BeExactly 'Forge Template Exporter'
        $exporter.scope | Should -BeExactly 'source'
        @($exporter.actions) | Should -Be @('Microsoft.Resources/subscriptions/resourceGroups/exportTemplate/action')
        foreach ($role in @($reader, $exporter)) { $role.reason | Should -Match 'Data only' }
        $script:DescriptorText | Should -Not -Match 'timeoutMinutes'
    }

    It 'closes the option schema with the one boolean option deploy, default false, no $id, and a default that the schema and the code accept' {
        $schema = $script:Descriptor.options.schema
        $schema.additionalProperties | Should -BeFalse
        $schema.PSObject.Properties['$id'] | Should -BeNullOrEmpty
        @($schema.properties.PSObject.Properties.Name) | Should -Be @('deploy')
        $schema.properties.deploy.type | Should -BeExactly 'boolean'
        $script:Descriptor.options.defaults.deploy | Should -BeFalse
        $schemaText = ConvertTo-Json -InputObject $schema -Depth 20
        (Test-Json -Json (ConvertTo-Json -InputObject $script:Descriptor.options.defaults -Depth 10) -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json '{"deploy":true}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json '{"deploy":"false"}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json '{"other":false}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-TemplateDeriveOption -Options (Get-GoodOption)).Valid | Should -BeTrue
    }

    It 'lists the prerequisites customer-config and export-role, and no id that is also a reason' {
        @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'export-role')
        foreach ($reason in @($script:Descriptor.reasons)) { @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Not -Contain $reason }
    }

}
