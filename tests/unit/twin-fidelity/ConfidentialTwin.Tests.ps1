#Requires -Version 7.4
#Requires -Modules Pester

# ConfidentialTwin.psm1, the entrypoint confidential-twin.ps1 and its descriptor (the optional confidential shell, maturity preview).
# Offline: Invoke-ScanAzRest is mocked inside the module (no process is started); every answer is a documentation fixture (tests/twin-fidelity/fixtures/confidential, "source": "documentation": the committed
# SKU fixture is cut and shows no ConfidentialComputingType) or is built from one in the test.
# What it guards: the size is read from the SKU rows and never from a constant (virtual machines that carry ConfidentialComputingType, no restriction for the region other than a zone restriction, a name that
# matches the option sizePattern, the fewest vCPUs, ties by name in ordinal order); the quota of the family and of the region; the refusals of the option and of the region at every position; the reads (two GET
# calls, the filter in -UriParameter, the two api-versions marked unverified); the entrypoint (the pre-flight rows, the plan file, the coverage that says that nothing was deployed); the descriptor (preview, weight 0,
# required true refused in all five CELL types); and the scans of the files.

BeforeDiscovery {
    $script:BadRegion = @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = 'upper case'; Value = 'WestUS' }
        @{ Name = 'a space'; Value = 'west us' }
        @{ Name = 'a quote that would end the filter'; Value = "west'us" }
        @{ Name = 'two characters'; Value = 'ab' }
        @{ Name = '31 characters'; Value = ('a' * 31) }
        @{ Name = 'a leading digit'; Value = '1westus' }
        @{ Name = 'a trailing line feed'; Value = "westus`n" }
        @{ Name = 'a zero-width space'; Value = ('westus' + [char]0x200B) }
        @{ Name = 'a soft hyphen inside'; Value = ('wes' + [char]0x00AD + 'tus') }
        @{ Name = 'the Kelvin sign'; Value = ('wes' + [char]0x212A + 'us') }
        @{ Name = 'a non-ASCII digit'; Value = ('westus' + [char]0x0663) }
    )
    $script:BadPattern = @(
        @{ Name = 'empty'; Make = { '' } }
        @{ Name = '201 characters'; Make = { 'a' * 201 } }
        @{ Name = 'a tab'; Make = { "^Standard`t" } }
        @{ Name = 'a line feed'; Make = { "^Standard`n" } }
        @{ Name = 'a trailing line feed'; Make = { "^Standard_v6`n" } }
        @{ Name = 'a non-ASCII letter'; Make = { '^Standard_' + [char]0x00E9 } }
        @{ Name = 'a zero-width space'; Make = { '^Standard' + [char]0x200B } }
        @{ Name = 'an unclosed group'; Make = { '^(Standard' } }
        @{ Name = 'an unclosed class'; Make = { '^[Standard' } }
        @{ Name = 'a quantifier with nothing before it'; Make = { '*Standard' } }
        @{ Name = 'a bad group name'; Make = { '(?<1x>a)' } }
        @{ Name = 'a number'; Make = { 5 } }
        @{ Name = 'a boolean'; Make = { $true } }
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'a list'; Make = { , @('^Standard') } }
    )
    $script:BadOptionName = @(
        @{ Name = 'sizepattern'; Key = 'sizepattern' }
        @{ Name = 'SizePattern'; Key = 'SizePattern' }
        @{ Name = 'a trailing space'; Key = 'sizePattern ' }
        @{ Name = 'another option'; Key = 'size' }
        @{ Name = 'an empty name'; Key = '' }
        @{ Name = 'a zero-width space'; Key = ('sizePattern' + [char]0x200B) }
        @{ Name = 'a soft hyphen'; Key = ('size' + [char]0x00AD + 'Pattern') }
    )
    $script:BadVCpu = @(
        @{ Name = 'a missing capability'; Value = $null }
        @{ Name = 'zero'; Value = '0' }
        @{ Name = 'a negative number'; Value = '-2' }
        @{ Name = 'a fraction'; Value = '2.5' }
        @{ Name = 'a leading space'; Value = ' 2' }
        @{ Name = 'a trailing line feed'; Value = "2`n" }
        @{ Name = 'a word'; Value = 'two' }
        @{ Name = 'empty'; Value = '' }
        @{ Name = 'ten digits'; Value = '2222222222' }
        @{ Name = 'a non-ASCII digit'; Value = ([string][char]0x0662) }
    )
    $script:BadRestriction = @(
        @{ Name = 'a Location restriction'; Make = { , @([pscustomobject]@{ type = 'Location'; values = @('westus'); reasonCode = 'NotAvailableForSubscription' }) } }
        @{ Name = 'a Location restriction in lower case'; Make = { , @([pscustomobject]@{ type = 'location'; values = @('westus') }) } }
        @{ Name = 'a restriction of an unknown type'; Make = { , @([pscustomobject]@{ type = 'Other'; values = @('westus') }) } }
        @{ Name = 'a restriction without a type'; Make = { , @([pscustomobject]@{ values = @('westus') }) } }
        @{ Name = 'a restriction that is not an object'; Make = { , @('Location') } }
        @{ Name = 'a zone restriction and a Location restriction'; Make = { , @([pscustomobject]@{ type = 'Zone' }, [pscustomobject]@{ type = 'Location' }) } }
        @{ Name = 'restrictions that are not a list'; Make = { 'Location' } }
    )
    $script:ReadFailure = @(
        @{ Name = '401'; Status = 401; Reason = 'role'; Detail = 'read-refused' }
        @{ Name = '403'; Status = 403; Reason = 'role'; Detail = 'read-refused' }
        @{ Name = '404'; Status = 404; Reason = 'engine-error'; Detail = 'FAIL' }
        @{ Name = '429'; Status = 429; Reason = 'engine-error'; Detail = 'FAIL' }
        @{ Name = '500'; Status = 500; Reason = 'engine-error'; Detail = 'FAIL' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'ConfidentialTwin.psm1'
    $script:EntryPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'confidential-twin.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'confidential-twin.json'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'confidential'
    Import-Module (Join-Path $script:Lib 'ScanJson.psm1')
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageOrchestrator.psm1')
    Import-Module (Join-Path $script:Lib 'TwinStack.psm1')
    Import-Module $script:ModulePath

    $script:Sub = [guid]::NewGuid().ToString()
    $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
    $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 20
    $script:DefaultPattern = [string]$script:Descriptor.options.defaults.sizePattern

    function Get-GoodOption { param([hashtable]$Change = @{}) $o = @{ sizePattern = $script:DefaultPattern }; foreach ($key in $Change.Keys) { $o[$key] = $Change[$key] }; $o }

    function New-ConfContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$RunId = 'run-1', [datetime]$Deadline = ([datetime]::UtcNow.AddMinutes(30)), [string]$ArtifactsDir = (Join-Path $TestDrive 'artifacts'))
        $group = Get-TwinGroupName -RunId $RunId
        $vnet = "/subscriptions/$($script:Sub)/resourceGroups/$group/providers/Microsoft.Network/virtualNetworks/vnet-1"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage deploy -RunId $RunId -SubscriptionId $script:Sub -Region westus -SourceCellRg 'rg-source-1' -TwinRg $group -CellType validation-twin -ArtifactsDir $ArtifactsDir -Stage1Result $stage1 -DeadlineUtc $Deadline
    }

    function Read-ConfFixture { param([Parameter(Mandatory)][string]$Name) ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Name))) -Depth 30 }

    # The row of a SKU answer by name, to change in a copy.
    function Get-Row { param($Answer, [string]$Name) @($Answer.value | Where-Object { $_.name -ceq $Name })[0] }
    function Remove-Row {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param($Answer, [string[]]$Name)
        $Answer.value = @($Answer.value | Where-Object { $_.name -cnotin $Name })
        $Answer
    }
    function Set-VCpu {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param($Row, [AllowNull()][object]$Value)
        $capability = @($Row.capabilities | Where-Object { $_.name -cne 'vCPUs' })
        if ($null -ne $Value) { $capability = @([pscustomobject]@{ name = 'vCPUs'; value = $Value }) + $capability }
        $Row.capabilities = $capability
    }
    # Functions, not variables in the -ForEach tables: the meta suite refuses a variable in such a table that only run-phase blocks assign.
    function Get-OnlyRowAnswer {
        param([string[]]$Name)
        $only = Read-ConfFixture -Name 'skus-westus.json'
        $only.value = @($only.value | Where-Object { $_.name -cin $Name })
        $only
    }
    function Get-NoAnswer { $null }

    # A scripted world for the two reads: the answer of each URI part (skus, usages) is a value, a status that fails, or the word deadline. Every call is logged with its filter.
    function New-ConfWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        [pscustomobject]@{ Call = [System.Collections.Generic.List[string]]::new(); Filter = [System.Collections.Generic.List[string]]::new(); Skus = (Read-ConfFixture -Name 'skus-westus.json'); Usages = (Read-ConfFixture -Name 'usages-westus.json') }
    }
    function Install-ConfRest {
        param([Parameter(Mandatory)]$World)
        $w = $World
        Mock Invoke-ScanAzRest -ModuleName ConfidentialTwin -MockWith {
            param($Uri, $Method, $UriParameter)
            $verb = $(if ($Method) { [string]$Method } else { 'GET' })
            $w.Call.Add("$verb $Uri")
            $w.Filter.Add($(if ($null -ne $UriParameter -and $UriParameter.ContainsKey('$filter')) { [string]$UriParameter['$filter'] } else { '' }))
            $step = $(if ($Uri -match '/skus\?') { $w.Skus } elseif ($Uri -match '/usages\?') { $w.Usages } else { throw "unexpected rest call: $Uri" })
            if ($step -is [int]) {
                $exception = [ScanAzRestFailed]::new(1, $step, 'Code', [string[]]@(), "az rest failed: exit code 1, status $step, service code Code.")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if ($step -is [string] -and $step -ceq 'deadline') {
                throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $step
        }.GetNewClosure()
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
    function Get-AllFile { param([string]$Root) @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName.Substring($Root.Length) }) }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-ConfidentialOption checks sizePattern by name, type and range' {
    It 'accepts the default of the descriptor and returns a regular expression with a match timeout of one second' {
        $verdict = Test-ConfidentialOption -Options (Get-GoodOption)
        $verdict.Valid | Should -BeTrue
        $verdict.Option.SizePattern | Should -BeOfType [regex]
        $verdict.Option.SizePattern.MatchTimeout | Should -Be ([timespan]::FromSeconds(1))
    }

    It 'accepts a pattern of 1 and of 200 characters and refuses one of 201' {
        (Test-ConfidentialOption -Options (Get-GoodOption -Change @{ sizePattern = 'a' })).Valid | Should -BeTrue
        (Test-ConfidentialOption -Options (Get-GoodOption -Change @{ sizePattern = ('a' * 200) })).Valid | Should -BeTrue
        (Test-ConfidentialOption -Options (Get-GoodOption -Change @{ sizePattern = ('a' * 201) })).Valid | Should -BeFalse
    }

    It 'refuses a pattern that is not printable ASCII of 1 to 200 characters that compiles, with the detail size-pattern-option: <Name>' -ForEach $script:BadPattern {
        $verdict = Test-ConfidentialOption -Options (Get-GoodOption -Change @{ sizePattern = (& $Make) })
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'size-pattern-option'
        $verdict.Key | Should -BeExactly 'sizePattern'
    }

    It 'refuses an option name that is not exactly sizePattern, naming it and never a value: <Name>' -ForEach $script:BadOptionName {
        $options = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $options['sizePattern'] = $script:DefaultPattern
        $options[$Key] = 'a-value-that-must-not-be-shown'
        $verdict = Test-ConfidentialOption -Options $options
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'unknown-option'
        $verdict.Key | Should -Not -Match 'must-not-be-shown'
        $verdict.Key | Should -Match '\A[\x20-\x7E]*\z'
    }

    It 'refuses a missing option and options that are not a dictionary' {
        (Test-ConfidentialOption -Options @{}).Detail | Should -BeExactly 'size-pattern-option'
        (Test-ConfidentialOption -Options $null).Detail | Should -BeExactly 'size-pattern-option'
        foreach ($value in @('sizePattern', 5, @('sizePattern'))) { (Test-ConfidentialOption -Options $value).Detail | Should -BeExactly 'options' }
    }

    It 'compiles a pattern once and does not change the options' {
        $options = Get-GoodOption
        $before = ConvertTo-Json -InputObject $options -Compress
        $null = Test-ConfidentialOption -Options $options
        (ConvertTo-Json -InputObject $options -Compress) | Should -BeExactly $before
    }
}

Describe 'Get-ConfidentialShellPlan picks the size from the SKU rows and checks the quota' {
    BeforeEach {
        $script:World = New-ConfWorld
        Install-ConfRest -World $script:World
        $script:Context = New-ConfContext
    }

    It 'picks the size with the fewest vCPUs that carries ConfidentialComputingType, has no restriction for the region and matches the v6 pattern, ties by name in ordinal order' {
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'complete'
        $result.Reason | Should -BeNullOrEmpty
        $result.Detail | Should -BeNullOrEmpty
        $result.Plan.size | Should -BeExactly 'Standard_DC2ads_v6'
        $result.Plan.vCpus | Should -Be 2
        $result.Plan.vCpus | Should -BeOfType [int]
    }

    It 'returns the plan members schemaVersion, region, size, vCpus and securityType, in this order' {
        $plan = (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan
        @($plan.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'region', 'size', 'vCpus', 'securityType')
        $plan.schemaVersion | Should -Be 1
        $plan.region | Should -BeExactly 'westus'
        $plan.securityType | Should -BeExactly 'ConfidentialVM'
    }

    It 'makes two GET calls: the SKUs with the location filter in -UriParameter and one query parameter in the path, then the usages of the region' {
        $null = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        @($script:World.Call) | Should -Be @(
            "GET /subscriptions/$($script:Sub)/providers/Microsoft.Compute/skus?api-version=2021-07-01"
            "GET /subscriptions/$($script:Sub)/providers/Microsoft.Compute/locations/westus/usages?api-version=2026-04-01")
        @($script:World.Filter) | Should -Be @("location eq 'westus'", '')
        Should -Invoke Invoke-ScanAzRest -ModuleName ConfidentialTwin -Times 2 -Exactly
    }

    It 'takes the next size by name when the first of the tie is gone: DC2ads, DC2as, DC2es, then EC2as, then the 8-vCPU size' {
        $expected = @('Standard_DC2as_v6', 'Standard_DC2es_v6', 'Standard_EC2as_v6', 'Standard_DC8as_v6')
        $gone = @()
        foreach ($name in @('Standard_DC2ads_v6', 'Standard_DC2as_v6', 'Standard_DC2es_v6', 'Standard_EC2as_v6')) {
            $gone += $name
            $script:World.Skus = Remove-Row -Answer (Read-ConfFixture -Name 'skus-westus.json') -Name $gone
            $script:World.Usages = Read-ConfFixture -Name 'usages-westus.json'
            $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
            $result.Plan.size | Should -BeExactly $expected[$gone.Count - 1]
        }
    }

    It 'does not let a size from another family or a bigger one win over the smallest, whatever the order of the rows' {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        $answer.value = @($answer.value | Sort-Object { $_.name } -Descending)
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2ads_v6'
        $answer.value = @($answer.value | Sort-Object { $_.name })
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2ads_v6'
    }

    It 'excludes a size that has a restriction for the region, and takes the next one: <Name>' -ForEach $script:BadRestriction {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').restrictions = & $Make
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2as_v6'
    }

    It 'keeps a size whose restriction is of the type Zone only, in any letter case, and one with no restrictions member at all' {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').restrictions = @([pscustomobject]@{ type = 'Zone'; values = @('westus') }, [pscustomobject]@{ type = 'zone'; values = @('westus') })
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2ads_v6'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').PSObject.Properties.Remove('restrictions')
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2ads_v6'
    }

    It 'is unavailable(customer-config) with the detail size-pattern-option, after the one read of the SKUs, for a size pattern that runs past its one-second match timeout' {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').name = ('a' * 60) + '!'
        $script:World.Skus = $answer
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption -Change @{ sizePattern = '^(a|aa)+$' })
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'size-pattern-option'
        $result.Plan | Should -BeNullOrEmpty
        @($script:World.Call) | Should -HaveCount 1
    }

    It 'skips a size whose vCPUs is not a whole number of 1 to 9 digits above zero: <Name>' -ForEach $script:BadVCpu {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        Set-VCpu -Row (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6') -Value $Value
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2as_v6'
    }

    It 'reads a one-digit and a nine-digit vCPUs as numbers: the size with 1 vCPU wins over 2' {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        Set-VCpu -Row (Get-Row -Answer $answer -Name 'Standard_DC1as_v6') -Value '1'
        $script:World.Skus = $answer
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.Plan.size | Should -BeExactly 'Standard_DC1as_v6'
        $result.Plan.vCpus | Should -Be 1
    }

    It 'takes only rows of the resource type virtualMachines (a disk row with the capability and a winning name is ignored), in any letter case of the type word' {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        $row = Get-Row -Answer $answer -Name 'Premium_LRS'
        $row.name = 'Standard_DC0a_v6'
        $row.family = 'standardDCasv6Family'
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2ads_v6'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').resourceType = 'VIRTUALMACHINES'
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2ads_v6'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').resourceType = 'disks'
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2as_v6'
    }

    It 'takes only rows that carry the capability ConfidentialComputingType with a value, spelled as it is: <Name>' -ForEach @(
        @{ Name = 'no capability'; Make = { @([pscustomobject]@{ name = 'vCPUs'; value = '2' }) } }
        @{ Name = 'an empty value'; Make = { @([pscustomobject]@{ name = 'vCPUs'; value = '2' }, [pscustomobject]@{ name = 'ConfidentialComputingType'; value = '' }) } }
        @{ Name = 'a value that is not a text'; Make = { @([pscustomobject]@{ name = 'vCPUs'; value = '2' }, [pscustomobject]@{ name = 'ConfidentialComputingType'; value = 5 }) } }
        @{ Name = 'the name in lower case'; Make = { @([pscustomobject]@{ name = 'vCPUs'; value = '2' }, [pscustomobject]@{ name = 'confidentialcomputingtype'; value = 'SNP' }) } }
        @{ Name = 'a zero-width space in the name'; Make = { @([pscustomobject]@{ name = 'vCPUs'; value = '2' }, [pscustomobject]@{ name = ('ConfidentialComputingType' + [char]0x200B); value = 'SNP' }) } }
        @{ Name = 'capabilities that are not a list'; Make = { 'ConfidentialComputingType' } }
    ) {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').capabilities = & $Make
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2as_v6'
    }

    It 'reads the vCPUs capability by its exact name: a lower-case name is no vCPUs, so the size is skipped' {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').capabilities | ForEach-Object { if ($_.name -ceq 'vCPUs') { $_.name = 'vcpus' } }
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2as_v6'
    }

    It 'skips a row without a name or without a family, and a row that is not an object' {
        $answer = Read-ConfFixture -Name 'skus-westus.json'
        (Get-Row -Answer $answer -Name 'Standard_DC2ads_v6').family = ''
        (Get-Row -Answer $answer -Name 'Standard_DC2as_v6').PSObject.Properties.Remove('family')
        $answer.value = @($answer.value) + @('text', 5, $null, [pscustomobject]@{ resourceType = 'virtualMachines' })
        $script:World.Skus = $answer
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Plan.size | Should -BeExactly 'Standard_DC2es_v6'
    }

    It 'selects by the option sizePattern, case-sensitively: a v5 pattern gives the v5 size, a pattern that matches nothing is unavailable(region)' {
        $v5 = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption -Change @{ sizePattern = '_v5\z' })
        $v5.State | Should -BeExactly 'complete'
        $v5.Plan.size | Should -BeExactly 'Standard_DC4as_v5'
        $v5.Plan.vCpus | Should -Be 4
        foreach ($pattern in @('^standard_dc', '^Standard_ZZ', '^Standard_(DC|EC)[0-9]+[a-z]+_v7\z')) {
            $none = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption -Change @{ sizePattern = $pattern })
            $none.State | Should -BeExactly 'unavailable'
            $none.Reason | Should -BeExactly 'region'
            $none.Detail | Should -BeExactly 'no-size'
        }
    }

    It 'is unavailable(region) when no row qualifies, and reads no usages then: <Name>' -ForEach @(
        @{ Name = 'an empty list'; Make = { [pscustomobject]@{ value = @() } } }
        @{ Name = 'only a size that is not confidential'; Make = { Get-OnlyRowAnswer -Name 'Standard_D4s_v5' } }
        @{ Name = 'only restricted sizes'; Make = { Get-OnlyRowAnswer -Name 'Standard_DC2eds_v6' } }
    ) {
        $script:World.Skus = & $Make
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'region'
        $result.Plan | Should -BeNullOrEmpty
        @($script:World.Call) | Should -HaveCount 1
    }

    It 'passes the quota when the family and the region leave exactly the vCPUs of the size, and refuses with one less: <Row>' -ForEach @(
        @{ Row = 'family'; Name = 'standardDCadsv6Family'; Detail = 'family-quota' }
        @{ Row = 'regional'; Name = 'cores'; Detail = 'regional-quota' }
    ) {
        $usage = @($script:World.Usages.value | Where-Object { $_.name.value -ceq $Name })[0]
        $usage.limit = 10
        $usage.currentValue = 8
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).State | Should -BeExactly 'complete'
        $usage.currentValue = 9
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'quota'
        $result.Detail | Should -BeExactly $Detail
        $usage.currentValue = 10
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Reason | Should -BeExactly 'quota'
    }

    It 'matches the usages row by the family of the size itself, ignoring letter case, and not by the family of another size' {
        $usage = @($script:World.Usages.value | Where-Object { $_.name.value -ceq 'standardDCadsv6Family' })[0]
        $usage.name.value = 'STANDARDDCADSV6FAMILY'
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).State | Should -BeExactly 'complete'
        $usage.name.value = 'standardDCasv6Family-other'
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.Reason | Should -BeExactly 'quota'
        $result.Detail | Should -BeExactly 'usage-missing'
        $script:World.Usages = Read-ConfFixture -Name 'usages-westus.json'
        (@($script:World.Usages.value | Where-Object { $_.name.value -ceq 'standardDCadsv6Family' })[0]).limit = 1
        (Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)).Detail | Should -BeExactly 'family-quota'
    }

    It 'is unavailable(quota) with the detail usage-missing when a usages row is absent or its numbers are not whole numbers: <Name>' -ForEach @(
        @{ Name = 'the family row is absent'; Row = 'standardDCadsv6Family'; Action = 'remove'; Value = $false }
        @{ Name = 'the cores row is absent'; Row = 'cores'; Action = 'remove'; Value = $false }
        @{ Name = 'a text limit'; Row = 'standardDCadsv6Family'; Action = 'limit'; Value = '20' }
        @{ Name = 'a fractional limit'; Row = 'standardDCadsv6Family'; Action = 'limit'; Value = 20.5 }
        @{ Name = 'a boolean limit'; Row = 'cores'; Action = 'limit'; Value = $true }
        @{ Name = 'a negative current value'; Row = 'cores'; Action = 'current'; Value = -1 }
        @{ Name = 'a text current value'; Row = 'cores'; Action = 'current'; Value = '4' }
    ) {
        $rows = @($script:World.Usages.value)
        $target = @($rows | Where-Object { $_.name.value -ceq $Row })[0]
        switch ($Action) {
            'remove' { $script:World.Usages.value = @($rows | Where-Object { $_.name.value -cne $Row }) }
            'limit' { $target.limit = $Value }
            default { $target.currentValue = $Value }
        }
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'quota'
        $result.Detail | Should -BeExactly 'usage-missing'
    }

    It 'is unavailable(quota) for the size that it chose and does not try a bigger one: the smallest has no quota' {
        (@($script:World.Usages.value | Where-Object { $_.name.value -ceq 'standardDCadsv6Family' })[0]).limit = 0
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.Reason | Should -BeExactly 'quota'
        $result.Detail | Should -BeExactly 'family-quota'
        @($script:World.Call) | Should -HaveCount 2
    }

    It 'is unavailable with a reason for a failed read of the SKUs and of the usages: <Name>' -ForEach $script:ReadFailure {
        foreach ($which in @('Skus', 'Usages')) {
            $script:World = New-ConfWorld
            Install-ConfRest -World $script:World
            $script:World.$which = $Status
            $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly $Reason
            $result.Detail | Should -BeExactly $(if ($Detail -ceq 'FAIL') { $which.ToLowerInvariant() + '-read-failed' } else { $Detail })
            $result.Plan | Should -BeNullOrEmpty
        }
    }

    It 'is unavailable(engine-error) with the detail paged for a next page of the SKUs or of the usages' {
        foreach ($which in @('Skus', 'Usages')) {
            $script:World = New-ConfWorld
            Install-ConfRest -World $script:World
            $script:World.$which | Add-Member -NotePropertyName nextLink -NotePropertyValue 'next-page-token'
            $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
            $result.Reason | Should -BeExactly 'engine-error'
            $result.Detail | Should -BeExactly 'paged'
        }
    }

    It 'is unavailable(engine-error) with the detail read-shape for an answer without a value list: <Name>' -ForEach @(
        @{ Name = 'null'; Make = { Get-NoAnswer } }
        @{ Name = 'no value member'; Make = { [pscustomobject]@{ items = @() } } }
        @{ Name = 'a text value'; Make = { [pscustomobject]@{ value = 'x' } } }
    ) {
        $script:World.Skus = & $Make
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption)
        $result.Reason | Should -BeExactly 'engine-error'
        $result.Detail | Should -BeExactly 'read-shape'
    }

    It 'lets a passed deadline through as ScanDeadlineExceeded, on the SKUs and on the usages' {
        foreach ($which in @('Skus', 'Usages')) {
            $script:World = New-ConfWorld
            Install-ConfRest -World $script:World
            $script:World.$which = 'deadline'
            { Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption) } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        }
    }

    It 'refuses a region that is not a region word, with the reason region, and makes no call: <Name>' -ForEach $script:BadRegion {
        $result = Get-ConfidentialShellPlan -Context $script:Context -Region $Value -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'region'
        $result.Detail | Should -BeExactly 'region-word'
        Should -Invoke Invoke-ScanAzRest -ModuleName ConfidentialTwin -Times 0 -Exactly
    }

    It 'refuses a refused option with customer-config and a context without a valid subscription, and makes no call' {
        $bad = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options (Get-GoodOption -Change @{ sizePattern = '(' })
        $bad.Reason | Should -BeExactly 'customer-config'
        $bad.Detail | Should -BeExactly 'size-pattern-option'
        foreach ($subscription in @('', '00000000-0000-0000-0000-00000000000A', 'x')) {
            $context = [pscustomobject]@{ SubscriptionId = $subscription }
            $result = Get-ConfidentialShellPlan -Context $context -Region 'westus' -Options (Get-GoodOption)
            $result.Reason | Should -BeExactly 'customer-config'
            $result.Detail | Should -BeExactly 'subscription'
        }
        Should -Invoke Invoke-ScanAzRest -ModuleName ConfidentialTwin -Times 0 -Exactly
    }

    It 'accepts the boundary regions: 3 and 30 characters' {
        foreach ($region in @('abc', ('a' + ('b' * 29)))) {
            (Get-ConfidentialShellPlan -Context $script:Context -Region $region -Options (Get-GoodOption)).State | Should -BeExactly 'complete'
        }
    }

    It 'does not change the options, the context or the answers that it reads' {
        $options = Get-GoodOption
        $before = ConvertTo-Json -InputObject @($options, $script:Context, $script:World.Skus, $script:World.Usages) -Depth 12 -Compress
        $null = Get-ConfidentialShellPlan -Context $script:Context -Region 'westus' -Options $options
        (ConvertTo-Json -InputObject @($options, $script:Context, $script:World.Skus, $script:World.Usages) -Depth 12 -Compress) | Should -BeExactly $before
    }
}

Describe 'The constants and the sources of ConfidentialTwin.psm1: two api-versions marked unverified, no size, no door but the REST door' {
    BeforeAll {
        $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
        $script:ModuleTree = ConvertTo-ScanTree -Text $script:ModuleText
    }

    It 'reads no size from a constant: no string literal that looks like a size name' {
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern 'Standard_|\bDC[0-9]|\bEC[0-9]') | Should -HaveCount 0
    }

    It 'starts no process and calls no az, no Invoke-RestMethod and no Invoke-WebRequest, and sends no PUT, PATCH, DELETE or POST' {
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex)\z') | Should -HaveCount 0
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern '\A(?i:put|patch|delete|post)\z') | Should -HaveCount 0
    }

    It 'imports only ScanEngine.Common, plainly, and has no Write-Host, no empty catch block and no deferred-work marker' {
        $imports = @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AImport-Module\z')
        $imports | Should -HaveCount 1
        $imports[0].Ast.Extent.Text | Should -Match 'ScanEngine\.Common\.psm1'
        $script:ModuleText | Should -Not -Match '(?i)import-module[^\r\n]*-(Force|Global)'
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AWrite-Host\z') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match 'catch\s*\{\s*\}'
        $script:ModuleText | Should -Not -Match '(?i)\b(TODO|FIXME|HACK|XXX)\b'
    }

    It 'holds no GUID-shaped text and exports exactly the two functions' {
        $script:ModuleText | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        @((Get-Module ConfidentialTwin).ExportedFunctions.Keys | Sort-Object) | Should -Be @('Get-ConfidentialShellPlan', 'Test-ConfidentialOption')
    }

    It 'finds a planted size name, a planted az call and a planted second import with the scans above (control)' {
        $planted = ConvertTo-ScanTree -Text "function Get-X { `$size = 'Standard_DC4as_v5'; az vm list-skus; Invoke-WebRequest 'x'; Import-Module 'a'; Import-Module 'b' }"
        @(Find-StringLiteral -Tree $planted -Pattern 'Standard_|\bDC[0-9]|\bEC[0-9]').Count | Should -Be 1
        @(Find-CommandCall -Tree $planted -NamePattern '\A(az|Invoke-WebRequest)\z').Count | Should -Be 2
        @(Find-CommandCall -Tree $planted -NamePattern '\AImport-Module\z').Count | Should -Be 2
    }
}

Describe 'the module entrypoint confidential-twin.ps1 answers the pre-flight and returns one stage-module result' {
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
        $script:World = New-ConfWorld
        Install-ConfRest -World $script:World
        $script:Dir = Join-Path $TestDrive ('run-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $script:Dir
        $script:Context = New-ConfContext -ArtifactsDir $script:Dir
    }

    Context 'the pre-flight' {
        It 'answers one ok row for each of the two checks, in the order customer-config, region, and reads nothing' {
            $rows = Invoke-Entry -Context $script:Context -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'region')
            @($rows | ForEach-Object { $_.kind }) | Should -Be @('customer-config', 'region')
            foreach ($row in $rows) { $row.ok | Should -BeTrue; $row.message | Should -Not -BeNullOrEmpty }
            Should -Invoke Invoke-ScanAzRest -ModuleName ConfidentialTwin -Times 0 -Exactly
        }

        It 'ends at the first row that is not ok: customer-config for a refused option, naming the option and never its value' {
            $rows = Invoke-Entry -Context $script:Context -Options @{ sizePattern = '(' } -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].message | Should -Match 'sizePattern'
            $rows[0].remediation | Should -Not -BeNullOrEmpty
        }

        It 'names an option that the module does not have and never its value: <Key>' -ForEach @(@{ Key = 'SizePattern' }, @{ Key = 'effect' }) {
            $options = Get-DescriptorDefault
            $options[$Key] = 'value-that-must-not-be-shown'
            $rows = Invoke-Entry -Context $script:Context -Options $options -Preflight
            $rows[-1].id | Should -BeExactly 'customer-config'
            $rows[-1].ok | Should -BeFalse
            $rows[-1].message | Should -Not -Match 'must-not-be-shown'
        }

        It 'answers region when the region of the context is not a region word' {
            $context = New-ConfContext -ArtifactsDir $script:Dir
            $context.Region = 'West US'
            $rows = Invoke-Entry -Context $context -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'region')
            $rows[-1].ok | Should -BeFalse
        }

        It 'has no side effect: nothing is written' {
            $null = Invoke-Entry -Context $script:Context -Preflight
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
        }
    }

    Context 'the body' {
        It 'returns a valid complete result for the descriptor default: preview, advisory, not required, and a coverage that says that nothing was deployed' {
            $result = Invoke-Entry -Context $script:Context
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'confidential-twin'
            $result.module.class | Should -BeExactly 'twin-builder'
            $result.module.maturity | Should -BeExactly 'preview'
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.unit | Should -BeExactly 'plan-not-deployed'
            $result.coverage.scope.total | Should -Be 1
            $result.coverage.scope.inspected | Should -Be 1
            @($result.findings) | Should -HaveCount 0
            @($result.measurements) | Should -HaveCount 0
        }

        It 'writes the plan to stage-modules/deploy/confidential-twin.plan.json, names it in evidence.artifactPath, and writes nothing else' {
            $result = Invoke-Entry -Context $script:Context
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/confidential-twin.plan.json'
            @(Get-AllFile -Root $script:Dir) | Should -Be @([System.IO.Path]::DirectorySeparatorChar + (Join-Path 'stage-modules' (Join-Path 'deploy' 'confidential-twin.plan.json')))
        }

        It 'writes the five members, UTF-8 without a BOM, LF line ends and one line feed at the end' {
            $null = Invoke-Entry -Context $script:Context
            $path = Join-Path $script:Dir 'stage-modules' 'deploy' 'confidential-twin.plan.json'
            $bytes = [System.IO.File]::ReadAllBytes($path)
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            $bytes[-1] | Should -Be 10
            $bytes[-2] | Should -Not -Be 10
            @($bytes | Where-Object { $_ -eq 13 }) | Should -HaveCount 0
            $plan = ConvertFrom-Json -InputObject ([System.Text.Encoding]::UTF8.GetString($bytes))
            @($plan.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'region', 'size', 'vCpus', 'securityType')
            $plan.size | Should -BeExactly 'Standard_DC2ads_v6'
            $plan.vCpus | Should -Be 2
            $plan.securityType | Should -BeExactly 'ConfidentialVM'
            $plan.region | Should -BeExactly 'westus'
        }

        It 'is unavailable with the reason of the plan and without a plan, and removes the plan of an earlier run: <Name>' -ForEach @(
            @{ Name = 'no size in the region'; Reason = 'region'; Setup = { param($fakeWorld) $fakeWorld.Skus = [pscustomobject]@{ value = @() } } }
            @{ Name = 'too little quota'; Reason = 'quota'; Setup = { param($fakeWorld) (@($fakeWorld.Usages.value | Where-Object { $_.name.value -ceq 'cores' })[0]).limit = 0 } }
            @{ Name = 'a refused read'; Reason = 'role'; Setup = { param($fakeWorld) $fakeWorld.Skus = 403 } }
            @{ Name = 'a failed read'; Reason = 'engine-error'; Setup = { param($fakeWorld) $fakeWorld.Usages = 500 } }
        ) {
            $folder = Join-Path $script:Dir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            [System.IO.File]::WriteAllText((Join-Path $folder 'confidential-twin.plan.json'), "{}`n")
            & $Setup $script:World
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly $Reason
            $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $folder 'confidential-twin.plan.json') | Should -BeFalse
        }

        It 'is unavailable(customer-config) for a refused option and unavailable(region) for a region that is not a region word, and reads nothing' {
            $bad = Invoke-Entry -Context $script:Context -Options @{ sizePattern = '(' }
            $bad.coverage.reason | Should -BeExactly 'customer-config'
            $context = New-ConfContext -ArtifactsDir $script:Dir
            $context.Region = 'West US'
            (Invoke-Entry -Context $context).coverage.reason | Should -BeExactly 'region'
            Should -Invoke Invoke-ScanAzRest -ModuleName ConfidentialTwin -Times 0 -Exactly
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
        }

        It 'is unavailable(timeout), reading nothing, when the deadline has passed, and when a read raises ScanDeadlineExceeded' {
            $late = New-ConfContext -ArtifactsDir $script:Dir -Deadline ([datetime]::UtcNow.AddMinutes(-1))
            (Invoke-Entry -Context $late).coverage.reason | Should -BeExactly 'timeout'
            Should -Invoke Invoke-ScanAzRest -ModuleName ConfidentialTwin -Times 0 -Exactly
            $script:World.Skus = 'deadline'
            (Invoke-Entry -Context $script:Context).coverage.reason | Should -BeExactly 'timeout'
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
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

    Context 'the file' {
        It 'follows the entrypoint (-Context mandatory, -Options a hashtable, -Preflight a switch), calls no az and no Invoke-RestMethod, and holds no GUID' {
            $text = [System.IO.File]::ReadAllText($script:EntryPath)
            $tree = ConvertTo-ScanTree -Text $text
            (@($tree.ParamBlock.Parameters) | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',' | Should -BeExactly 'Context,Options,Preflight'
            @(Find-CommandCall -Tree $tree -NamePattern '\A(az|az\.cmd|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex|Write-Host)\z') | Should -HaveCount 0
            $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
            $text | Should -Not -Match '(?i)import-module[^\r\n]*-(Force|Global)'
        }
    }
}

Describe 'the descriptor confidential-twin.json: a preview that is never required' {
    BeforeAll {
        $script:CellType = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    }

    It 'validates under the descriptor schema of the catalog' {
        (Test-Json -Json $script:DescriptorText -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json $script:DescriptorText.Replace('"retires": []', '"retires": [], "extra": 1') -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'says preview, and the schema refuses required true in every CELL type, with mode gate and with mode advisory: <Cell>' -ForEach @(
        @{ Cell = 'validation-twin' }, @{ Cell = 'recovery-twin-ephemeral' }, @{ Cell = 'recovery-twin-persistent' }, @{ Cell = 'forensic' }, @{ Cell = 'analytics' }
    ) {
        $script:Descriptor.maturity | Should -BeExactly 'preview'
        $copy = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 20
        $copy.defaults.byCellType.$Cell.required = $true
        $copy.defaults.byCellType.$Cell.mode = 'gate'
        (Test-Json -Json (ConvertTo-Json -InputObject $copy -Depth 20) -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
        $advisory = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 20
        $advisory.defaults.byCellType.$Cell.required = $true
        (Test-Json -Json (ConvertTo-Json -InputObject $advisory -Depth 20) -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'carries the members of the descriptor and the choices of the module: weight 0, no reasons, no egress, in-development, disabled and advisory everywhere' {
        $d = $script:Descriptor
        $d.id | Should -BeExactly 'confidential-twin'
        $d.stage | Should -BeExactly 'deploy'
        $d.class | Should -BeExactly 'twin-builder'
        $d.tier | Should -BeExactly 'P2'
        $d.native | Should -BeTrue
        $d.group | Should -BeExactly 'twin-fidelity'
        $d.status | Should -BeExactly 'in-development'
        $d.weight | Should -Be 0
        @($d.appliesTo) | Should -Be @('environment')
        $d.verdictSource | Should -BeExactly 'control-plane'
        @($d.retires) | Should -HaveCount 0
        $d.implementation.script | Should -BeExactly 'confidential-twin.ps1'
        @($d.docs) | Should -Be @('S01', 'S05', 'S06', 'S07')
        $d.billing.model | Should -BeExactly 'none'
        @($d.egress) | Should -HaveCount 0
        @($d.reasons) | Should -HaveCount 0
        foreach ($cell in $script:CellType) {
            $entry = $d.defaults.byCellType.$cell
            $entry.enabled | Should -BeFalse -Because $cell
            $entry.mode | Should -BeExactly 'advisory' -Because $cell
            $entry.required | Should -BeFalse -Because $cell
        }
    }

    It 'keeps the preview restore constraints of Assumption 19 as prerequisites and not as code' {
        $ids = @($script:Descriptor.prerequisites | ForEach-Object { $_.id })
        $ids | Should -Contain 'restore-disk-encryption-set'
        $ids | Should -Contain 'restore-two-step'
        $ids | Should -Contain 'backup-series'
        $ids | Should -Contain 'customer-config'
        $ids | Should -Contain 'region'
        foreach ($prerequisite in @($script:Descriptor.prerequisites | Where-Object { $_.id -like 'restore-*' -or $_.id -ceq 'backup-series' })) { $prerequisite.description | Should -Match 'Assumption 19' }
    }

    It 'declares one identity role, Reader at the subscription, as data, and no timeoutMinutes' {
        @($script:Descriptor.identityRoles) | Should -HaveCount 1
        $role = @($script:Descriptor.identityRoles)[0]
        $role.kind | Should -BeExactly 'builtin'
        $role.name | Should -BeExactly 'Reader'
        $role.scope | Should -BeExactly 'subscription'
        $role.reason | Should -Match 'Data only'
        $script:DescriptorText | Should -Not -Match 'timeoutMinutes'
    }

    It 'closes the option schema with the one option sizePattern, no $id, a pattern that ends in (?![\s\S]), and a default that the schema and the code accept' {
        $schema = $script:Descriptor.options.schema
        $schema.additionalProperties | Should -BeFalse
        $schema.PSObject.Properties['$id'] | Should -BeNullOrEmpty
        @($schema.properties.PSObject.Properties.Name) | Should -Be @('sizePattern')
        $schema.properties.sizePattern.pattern.EndsWith('(?![\s\S])') | Should -BeTrue
        $schema.properties.sizePattern.pattern.Contains('\z') | Should -BeFalse
        $schemaText = ConvertTo-Json -InputObject $schema -Depth 20
        (Test-Json -Json (ConvertTo-Json -InputObject $script:Descriptor.options.defaults -Depth 10) -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-ConfidentialOption -Options (Get-GoodOption)).Valid | Should -BeTrue
        $script:DefaultPattern | Should -Match '_v6'
        (Test-Json -Json '{"sizePattern":""}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json '{"sizePattern":"a\n"}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json '{"other":"a"}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json ('{"sizePattern":"' + ('a' * 200) + '"}') -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json ('{"sizePattern":"' + ('a' * 201) + '"}') -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

}
