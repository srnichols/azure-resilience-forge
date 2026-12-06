#Requires -Version 7.4
#Requires -Modules Pester

# AvmBlocks.psm1, the entrypoint avm-blocks.ps1 and its descriptor (the AVM flavour of the twin network, maturity preview).
# Offline: the probe is a script block that the test gives (the default probe is tried against a fake Bicep cache and a mocked Invoke-WebRequest), and the compile is mocked inside the module.
# What it guards: the pins (exactly three numbers; latest, every range form, a wildcard, an empty, missing or non-text version and a missing pin are unpinned-module, naming the module and never the value; the other
# refusals at every position); the plan (probe asked once for each pin, cache or registry serves, compile only when both are served, skipped(registry-unreachable) otherwise, the plan members); the default probe (cache
# layout, one GET of the tag list, 5 seconds, no redirect, exact version in the list); the entrypoint; the descriptor (preview, never required, egress, the option schema); and the scans of the files.

BeforeDiscovery {
    $script:BadVersion = @(
        @{ Name = 'latest'; Make = { 'latest' } }
        @{ Name = 'a caret range'; Make = { '^0.10.2' } }
        @{ Name = 'a tilde range'; Make = { '~0.10.2' } }
        @{ Name = 'a star'; Make = { '*' } }
        @{ Name = 'a greater-than-or-equal range'; Make = { '>=0.10.2' } }
        @{ Name = 'a greater-than range'; Make = { '>0.10.2' } }
        @{ Name = 'a less-than range'; Make = { '<1.0.0' } }
        @{ Name = 'a wildcard in the patch'; Make = { '0.10.*' } }
        @{ Name = 'an x wildcard'; Make = { '0.10.x' } }
        @{ Name = 'a wildcard in the minor'; Make = { '0.*.2' } }
        @{ Name = 'a comma list'; Make = { '0.10.2,0.10.3' } }
        @{ Name = 'a space-separated range'; Make = { '>=0.10.2 <0.11.0' } }
        @{ Name = 'an or range'; Make = { '0.10.2 || 0.10.3' } }
        @{ Name = 'a hyphen range'; Make = { '0.10.2 - 0.10.3' } }
        @{ Name = 'an empty text'; Make = { '' } }
        @{ Name = 'white space'; Make = { '   ' } }
        @{ Name = 'two numbers'; Make = { '0.10' } }
        @{ Name = 'one number'; Make = { '0' } }
        @{ Name = 'four numbers'; Make = { '0.10.2.1' } }
        @{ Name = 'a v prefix'; Make = { 'v0.10.2' } }
        @{ Name = 'a pre-release part'; Make = { '0.10.2-beta' } }
        @{ Name = 'a build part'; Make = { '0.10.2+build5' } }
        @{ Name = 'a leading space'; Make = { ' 0.10.2' } }
        @{ Name = 'a trailing space'; Make = { '0.10.2 ' } }
        @{ Name = 'a trailing line feed'; Make = { "0.10.2`n" } }
        @{ Name = 'a leading zero in the major'; Make = { '00.10.2' } }
        @{ Name = 'a leading zero in the minor'; Make = { '0.010.2' } }
        @{ Name = 'a leading zero in the patch'; Make = { '0.10.02' } }
        @{ Name = 'ten digits in the major'; Make = { '1234567890.0.0' } }
        @{ Name = 'ten digits in the patch'; Make = { '0.0.1234567890' } }
        @{ Name = 'an Arabic-Indic digit'; Make = { '0.10.' + [char]0x0662 } }
        @{ Name = 'a full-width digit'; Make = { '0.10.' + [char]0xFF12 } }
        @{ Name = 'a zero-width space'; Make = { '0.10.2' + [char]0x200B } }
        @{ Name = 'a number that is not text'; Make = { 0.1 } }
        @{ Name = 'an integer that is not text'; Make = { 5 } }
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'a list'; Make = { , @('0.10.2') } }
        @{ Name = 'a boolean'; Make = { $true } }
    )
    $script:GoodVersion = @(
        @{ Name = '0.10.2'; Version = '0.10.2' }
        @{ Name = '0.0.0'; Version = '0.0.0' }
        @{ Name = '1.0.0'; Version = '1.0.0' }
        @{ Name = '10.20.30'; Version = '10.20.30' }
        @{ Name = 'nine digits in every part'; Version = '999999999.999999999.999999999' }
    )
    $script:BadModule = @(
        @{ Name = 'another module'; Module = 'br/public:avm/res/network/public-ip-address' }
        @{ Name = 'a name in another letter case'; Module = 'BR/public:avm/res/network/virtual-network' }
        @{ Name = 'a name with a trailing space'; Module = 'br/public:avm/res/network/virtual-network ' }
        @{ Name = 'a name without the registry alias'; Module = 'avm/res/network/virtual-network' }
        @{ Name = 'a name with a version in it'; Module = 'br/public:avm/res/network/virtual-network:0.10.2' }
        @{ Name = 'an empty name'; Module = '' }
        @{ Name = 'a name with a letter that is not ASCII'; Module = ('br/public:avm/res/network/virtual-network' + [char]0x00E9) }
    )
    $script:BadOptionName = @(
        @{ Name = 'Pins'; Key = 'Pins' }
        @{ Name = 'PINS'; Key = 'PINS' }
        @{ Name = 'a trailing space'; Key = 'pins ' }
        @{ Name = 'an empty name'; Key = '' }
        @{ Name = 'a zero-width space'; Key = ('pins' + [char]0x200B) }
        @{ Name = 'another option'; Key = 'pin' }
    )
    $script:BadPinsValue = @(
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'a text'; Make = { 'pins' } }
        @{ Name = 'a number'; Make = { 5 } }
        @{ Name = 'a dictionary'; Make = { @{ module = 'x'; version = '1.0.0' } } }
        @{ Name = 'a boolean'; Make = { $true } }
    )
    $script:BadPinItem = @(
        @{ Name = 'a text'; Make = { , @('br/public:avm/res/network/virtual-network') } }
        @{ Name = 'a number'; Make = { , @(5) } }
        @{ Name = 'null'; Make = { , @($null) } }
        @{ Name = 'an item without a module'; Make = { , @(@{ version = '0.10.2' }) } }
        @{ Name = 'a module that is not text'; Make = { , @(@{ module = 5; version = '0.10.2' }) } }
        @{ Name = 'a member that is not module or version'; Make = { , @(@{ module = 'br/public:avm/res/network/virtual-network'; version = '0.10.2'; note = 'x' }) } }
        @{ Name = 'a third member named extra'; Make = { , @(@{ module = 'br/public:avm/res/network/virtual-network'; version = '0.10.2'; extra = 'x' }) } }
        @{ Name = 'a third member named registry'; Make = { , @(@{ module = 'br/public:avm/res/network/virtual-network'; version = '0.10.2'; registry = 'br/public' }) } }
        @{ Name = 'the member Module in another letter case'; Make = { , @(@{ Module = 'br/public:avm/res/network/virtual-network'; version = '0.10.2' }) } }
        @{ Name = 'the member Version in another letter case'; Make = { , @(@{ module = 'br/public:avm/res/network/virtual-network'; Version = '0.10.2' }) } }
    )
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'AvmBlocks.psm1'
    $script:EntryPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'avm-blocks.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'avm-blocks.json'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:TwinBuilderDir = Join-Path $script:RepoRoot 'src' 'bicep' 'foundation' 'twin-builder'
    $script:AvmBicepPath = Join-Path $script:TwinBuilderDir 'network.avm.bicep'
    $script:PlainBicepPath = Join-Path $script:TwinBuilderDir 'network.bicep'
    $script:FixturePath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'avm' 'tag-list.json'
    Import-Module (Join-Path $script:Lib 'ScanJson.psm1')
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageOrchestrator.psm1')
    Import-Module $script:ModulePath

    $script:Vnet = 'br/public:avm/res/network/virtual-network'
    $script:Nsg = 'br/public:avm/res/network/network-security-group'
    $script:CellTypeName = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
    $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
    $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 20
    $script:Utf8 = [System.Text.UTF8Encoding]::new($false)

    function Get-Pin {
        param([object]$VnetVersion = '0.10.2', [object]$NsgVersion = '0.5.4')
        , @(@{ module = $script:Vnet; version = $VnetVersion }, @{ module = $script:Nsg; version = $NsgVersion })
    }
    function Get-GoodOption { param([object[]]$Pin = (Get-Pin)) @{ pins = $Pin } }
    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Action)
        try { $null = & $Action } catch { return $_.Exception }
        $null
    }

    function New-AvmContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([datetime]$Deadline = ([datetime]::UtcNow.AddMinutes(30)), [string]$ArtifactsDir = (Join-Path $TestDrive 'artifacts'))
        $group = 'rg-twin-run-1'
        $sub = [guid]::NewGuid().ToString()
        # A twin network id that lies in the twin group: any other id makes New-StageContext read the networks of the group through az (an az rest GET that the offline runners count as a blocked call).
        $vnet = "/subscriptions/$sub/resourceGroups/$group/providers/Microsoft.Network/virtualNetworks/vnet-1"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage deploy -RunId 'run-1' -SubscriptionId $sub -Region westus -SourceCellRg 'rg-source-1' -TwinRg $group -CellType validation-twin -ArtifactsDir $ArtifactsDir -Stage1Result $stage1 -DeadlineUtc $Deadline
    }

    # A scripted world for the module-scope mocks: the answer of the probe for each pin (by module: an object, or the word throw), what the compile says (an object, or the word throw) and what the default probe says. Every call is logged.
    function New-AvmWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        $served = [pscustomobject]@{ Cache = $true; Registry = $false }
        [pscustomobject]@{
            Probe = @{ 'br/public:avm/res/network/virtual-network' = $served; 'br/public:avm/res/network/network-security-group' = $served }
            ProbeCall = [System.Collections.Generic.List[object]]::new()
            Compile = [pscustomobject]@{ Passed = $true; Detail = '' }
            CompileCall = [System.Collections.Generic.List[string]]::new()
        }
    }
    function Install-AvmMock {
        param([Parameter(Mandatory)]$World)
        $w = $World
        Mock Invoke-AvmRegistryProbe -ModuleName AvmBlocks -MockWith {
            param($Pin)
            $w.ProbeCall.Add($Pin)
            $step = $w.Probe[[string]$Pin.module]
            if ($step -is [string] -and $step -ceq 'throw') { throw [System.InvalidOperationException]::new('the probe blew up') }
            $step
        }.GetNewClosure()
        Mock Invoke-AvmCompile -ModuleName AvmBlocks -MockWith {
            param($Path)
            $w.CompileCall.Add([string]$Path)
            if ($w.Compile -is [string] -and $w.Compile -ceq 'throw') { throw [System.InvalidOperationException]::new('the compile blew up') }
            $w.Compile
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
    function Get-EnclosingFunction {
        param([Parameter(Mandatory)]$Ast)
        for ($parent = $Ast.Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name }
        }
        ''
    }
    function Get-AllFile { param([string]$Root) @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName.Substring($Root.Length) }) }

    # The top-level blocks of a Bicep file (separated by blank lines), by the declaration that starts them: param x, output y, resource z, module m, var v.
    function Get-BicepBlock {
        param([Parameter(Mandatory)][string]$Text)
        $blocks = @{}
        foreach ($block in ($Text.Replace("`r`n", "`n") -split "`n\s*`n")) {
            $declaration = [regex]::Match($block, '(?m)^(param|output|resource|module|var)\s+(\w+)')
            if ($declaration.Success) { $blocks[$declaration.Groups[1].Value + ' ' + $declaration.Groups[2].Value] = $block.Trim() }
        }
        $blocks
    }
    function Get-BicepLine {
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Pattern)
        @($Text.Replace("`r`n", "`n") -split "`n" | Where-Object { $_ -match $Pattern })
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-AvmPins accepts exactly three numbers and names the module of every pin that is not' {
    It 'accepts the pins of the descriptor and returns them in the order of the closed set, as {module, version} objects' {
        $verdict = Test-AvmPins -Pin (Get-Pin)
        $verdict.Valid | Should -BeTrue
        $verdict.Reason | Should -BeNullOrEmpty
        $verdict.Detail | Should -BeNullOrEmpty
        @($verdict.Pin | ForEach-Object { $_.module }) | Should -Be @($script:Vnet, $script:Nsg)
        @($verdict.Pin | ForEach-Object { $_.version }) | Should -Be @('0.10.2', '0.5.4')
        @($verdict.PSObject.Properties.Name) | Should -Be @('Valid', 'Reason', 'Detail', 'Key', 'Pin')
    }

    It 'returns the pins in the order of the closed set whatever the order of the input' {
        $verdict = Test-AvmPins -Pin @(@{ module = $script:Nsg; version = '0.5.4' }, @{ module = $script:Vnet; version = '0.10.2' })
        $verdict.Valid | Should -BeTrue
        @($verdict.Pin | ForEach-Object { $_.module }) | Should -Be @($script:Vnet, $script:Nsg)
    }

    It 'reads pins that are objects (a descriptor read with ConvertFrom-Json) and pins that are dictionaries (read with -AsHashtable)' {
        $objects = (ConvertFrom-Json -InputObject $script:DescriptorText -Depth 20).options.defaults.pins
        (Test-AvmPins -Pin $objects).Valid | Should -BeTrue
        $dictionaries = (ConvertFrom-Json -InputObject $script:DescriptorText -AsHashtable -Depth 20).options.defaults.pins
        (Test-AvmPins -Pin $dictionaries).Valid | Should -BeTrue
    }

    It 'accepts the version <Name> for either module' -ForEach $script:GoodVersion {
        (Test-AvmPins -Pin (Get-Pin -VnetVersion $Version)).Valid | Should -BeTrue
        (Test-AvmPins -Pin (Get-Pin -NsgVersion $Version)).Valid | Should -BeTrue
    }

    It 'refuses the version <Name> as unpinned-module, naming the module and never the value, for either module' -ForEach $script:BadVersion {
        $bad = & $Make
        $first = Test-AvmPins -Pin (Get-Pin -VnetVersion $bad)
        $first.Valid | Should -BeFalse
        $first.Reason | Should -BeExactly 'unpinned-module'
        $first.Detail | Should -BeExactly $script:Vnet
        $second = Test-AvmPins -Pin (Get-Pin -NsgVersion $bad)
        $second.Valid | Should -BeFalse
        $second.Reason | Should -BeExactly 'unpinned-module'
        $second.Detail | Should -BeExactly $script:Nsg
        @($second.Pin) | Should -HaveCount 0
    }

    It 'never shows the version in the verdict' {
        $verdict = Test-AvmPins -Pin (Get-Pin -VnetVersion '^9.9.9-secret-xyz')
        (ConvertTo-Json -InputObject $verdict -Depth 5) | Should -Not -Match 'secret-xyz'
    }

    It 'reports the virtual network first when both pins are loose' {
        (Test-AvmPins -Pin (Get-Pin -VnetVersion 'latest' -NsgVersion 'latest')).Detail | Should -BeExactly $script:Vnet
    }

    It 'refuses a missing pin as unpinned-module, naming the module that is missing: <Name>' -ForEach @(
        @{ Name = 'the virtual network'; Keep = 1; Missing = 'br/public:avm/res/network/virtual-network' }
        @{ Name = 'the security group'; Keep = 0; Missing = 'br/public:avm/res/network/network-security-group' }
    ) {
        $pins = @((Get-Pin)[$Keep])
        $verdict = Test-AvmPins -Pin $pins
        $verdict.Reason | Should -BeExactly 'unpinned-module'
        $verdict.Detail | Should -BeExactly $Missing
    }

    It 'refuses an empty list as unpinned-module for the virtual network, and a pin with no version member as unpinned-module' {
        $empty = Test-AvmPins -Pin @()
        $empty.Reason | Should -BeExactly 'unpinned-module'
        $empty.Detail | Should -BeExactly $script:Vnet
        $noVersion = Test-AvmPins -Pin @(@{ module = $script:Vnet }, @{ module = $script:Nsg; version = '0.5.4' })
        $noVersion.Reason | Should -BeExactly 'unpinned-module'
        $noVersion.Detail | Should -BeExactly $script:Vnet
    }

    It 'refuses pins that are not a list as customer-config with the detail pins-option: <Name>' -ForEach $script:BadPinsValue {
        $verdict = Test-AvmPins -Pin (& $Make)
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'pins-option'
    }

    It 'refuses a pin that is not an object with the members module and version as customer-config with the detail pin-shape: <Name>' -ForEach $script:BadPinItem {
        $verdict = Test-AvmPins -Pin (& $Make)
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'pin-shape'
    }

    It 'refuses a module that is not one of the two as customer-config with the detail unknown-module and the shown name: <Name>' -ForEach $script:BadModule {
        $verdict = Test-AvmPins -Pin @(@{ module = $Module; version = '1.0.0' }, @{ module = $script:Nsg; version = '0.5.4' })
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'unknown-module'
        $verdict.Key | Should -Match '\A[\x20-\x7E]*\z'
        $verdict.Key | Should -Not -Match '1\.0\.0'
    }

    It 'cuts a long module name in the key to 40 characters' {
        $verdict = Test-AvmPins -Pin @(@{ module = ('x' * 60); version = '1.0.0' })
        $verdict.Key | Should -BeExactly (('x' * 40) + '...')
    }

    It 'refuses a module that is pinned twice, even with the same version, as customer-config with the detail duplicate-pin' {
        $verdict = Test-AvmPins -Pin @(@{ module = $script:Vnet; version = '0.10.2' }, @{ module = $script:Vnet; version = '0.10.2' }, @{ module = $script:Nsg; version = '0.5.4' })
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'duplicate-pin'
    }

    It 'refuses a shape or a name problem before a loose version: the customer-config checks come first' {
        $verdict = Test-AvmPins -Pin @(@{ module = $script:Vnet; version = 'latest' }, @{ module = 'x'; version = '1.0.0' })
        $verdict.Detail | Should -BeExactly 'unknown-module'
    }

    It 'does not change the pins that it is given' {
        $pins = Get-Pin
        $before = ConvertTo-Json -InputObject $pins -Depth 5 -Compress
        $null = Test-AvmPins -Pin $pins
        (ConvertTo-Json -InputObject $pins -Depth 5 -Compress) | Should -BeExactly $before
    }
}

Describe 'Test-AvmOption checks the option pins by name and type' {
    It 'accepts the pins and returns them' {
        $verdict = Test-AvmOption -Options (Get-GoodOption)
        $verdict.Valid | Should -BeTrue
        @($verdict.Pin) | Should -HaveCount 2
    }

    It 'refuses an option name that is not exactly pins, naming it and never a value: <Name>' -ForEach $script:BadOptionName {
        $options = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $options['pins'] = (Get-Pin)
        $options[$Key] = 'a-value-that-must-not-be-shown'
        $verdict = Test-AvmOption -Options $options
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'unknown-option'
        $verdict.Key | Should -Not -Match 'must-not-be-shown'
        $verdict.Key | Should -Match '\A[\x20-\x7E]*\z'
    }

    It 'refuses a missing pins option and null options as pins-option, and options that are not a dictionary as options' {
        (Test-AvmOption -Options @{}).Detail | Should -BeExactly 'pins-option'
        (Test-AvmOption -Options $null).Detail | Should -BeExactly 'pins-option'
        foreach ($value in @('pins', 5, @('pins'), $true)) { (Test-AvmOption -Options $value).Detail | Should -BeExactly 'options' }
    }

    It 'passes on the refusals of the pins: unpinned-module and the customer-config details' {
        (Test-AvmOption -Options (Get-GoodOption -Pin (Get-Pin -VnetVersion 'latest'))).Reason | Should -BeExactly 'unpinned-module'
        (Test-AvmOption -Options @{ pins = 'x' }).Detail | Should -BeExactly 'pins-option'
        (Test-AvmOption -Options @{ pins = @('x') }).Detail | Should -BeExactly 'pin-shape'
    }
}

Describe 'Get-AvmBlockPlan asks the probe for each pin and compiles only when every pin can be served' {
    BeforeEach {
        $script:World = New-AvmWorld
        Install-AvmMock -World $script:World
    }

    It 'asks the probe once for each pin, in the order of the closed set, with the pin as a {module, version} object' {
        $probeCall = [System.Collections.Generic.List[object]]::new()
        $probe = { param($Pin) $probeCall.Add($Pin); [pscustomobject]@{ Cache = $true; Registry = $false } }.GetNewClosure()
        $null = Get-AvmBlockPlan -Options (Get-GoodOption) -Probe $probe
        $probeCall | Should -HaveCount 2
        @($probeCall | ForEach-Object { $_.module }) | Should -Be @($script:Vnet, $script:Nsg)
        @($probeCall | ForEach-Object { $_.version }) | Should -Be @('0.10.2', '0.5.4')
    }

    It 'is complete, with compile passed, when the cache serves both pins; the registry is not needed' {
        $probe = { param($Pin) $null = $Pin; [pscustomobject]@{ Cache = $true; Registry = $false } }
        $result = Get-AvmBlockPlan -Options (Get-GoodOption) -Probe $probe
        $result.State | Should -BeExactly 'complete'
        $result.Reason | Should -BeNullOrEmpty
        $result.Detail | Should -BeNullOrEmpty
        $result.Plan.compile | Should -BeExactly 'passed'
        $script:World.CompileCall | Should -HaveCount 1
    }

    It 'is complete when the registry serves both pins, or the cache serves one and the registry the other, or both serve them' -ForEach @(
        @{ Name = 'the registry for both'; VnetAnswer = @{ Cache = $false; Registry = $true }; NsgAnswer = @{ Cache = $false; Registry = $true } }
        @{ Name = 'the cache for one and the registry for the other'; VnetAnswer = @{ Cache = $true; Registry = $false }; NsgAnswer = @{ Cache = $false; Registry = $true } }
        @{ Name = 'the cache and the registry for both'; VnetAnswer = @{ Cache = $true; Registry = $true }; NsgAnswer = @{ Cache = $true; Registry = $true } }
    ) {
        $script:World.Probe[$script:Vnet] = [pscustomobject]$VnetAnswer
        $script:World.Probe[$script:Nsg] = [pscustomobject]$NsgAnswer
        $result = Get-AvmBlockPlan -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'complete'
        $result.Plan.compile | Should -BeExactly 'passed'
    }

    It 'returns the plan members schemaVersion, flavor, pins and compile, in this order, with the pins in the order of the closed set' {
        $plan = (Get-AvmBlockPlan -Options (Get-GoodOption)).Plan
        @($plan.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'flavor', 'pins', 'compile')
        $plan.schemaVersion | Should -Be 1
        $plan.flavor | Should -BeExactly 'avm'
        @($plan.pins) | Should -HaveCount 2
        @($plan.pins | ForEach-Object { $_.module }) | Should -Be @($script:Vnet, $script:Nsg)
        @($plan.pins | ForEach-Object { $_.version }) | Should -Be @('0.10.2', '0.5.4')
        @($plan.pins[0].PSObject.Properties.Name) | Should -Be @('module', 'version')
    }

    It 'is skipped(registry-unreachable) with the module that could not be served as its detail, builds nothing, and still asks the probe for every pin: <Name>' -ForEach @(
        @{ Name = 'the security group is not served'; VnetAnswer = @{ Cache = $true; Registry = $false }; NsgAnswer = @{ Cache = $false; Registry = $false }; Unserved = 'br/public:avm/res/network/network-security-group' }
        @{ Name = 'the virtual network is not served'; VnetAnswer = @{ Cache = $false; Registry = $false }; NsgAnswer = @{ Cache = $false; Registry = $true }; Unserved = 'br/public:avm/res/network/virtual-network' }
        @{ Name = 'neither is served'; VnetAnswer = @{ Cache = $false; Registry = $false }; NsgAnswer = @{ Cache = $false; Registry = $false }; Unserved = 'br/public:avm/res/network/virtual-network' }
    ) {
        $script:World.Probe[$script:Vnet] = [pscustomobject]$VnetAnswer
        $script:World.Probe[$script:Nsg] = [pscustomobject]$NsgAnswer
        $result = Get-AvmBlockPlan -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'skipped'
        $result.Reason | Should -BeExactly 'registry-unreachable'
        $result.Detail | Should -BeExactly $Unserved
        $result.Plan.compile | Should -BeExactly 'skipped'
        $result.Plan.flavor | Should -BeExactly 'avm'
        $script:World.CompileCall | Should -HaveCount 0
        $script:World.ProbeCall | Should -HaveCount 2
    }

    It 'is unavailable(engine-error) with the detail compile-failed, and a plan that says compile failed, when the compile ran and failed' {
        $script:World.Compile = [pscustomobject]@{ Passed = $false; Detail = 'build-failed' }
        $result = Get-AvmBlockPlan -Options (Get-GoodOption)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'engine-error'
        $result.Detail | Should -BeExactly 'compile-failed'
        $result.Plan.compile | Should -BeExactly 'failed'
    }

    It 'reads an answer that is not an object with a true Cache or a true Registry as not served: <Name>' -ForEach @(
        @{ Name = 'null'; Answer = { $null } }
        @{ Name = 'a text'; Answer = { 'yes' } }
        @{ Name = 'a true that is a text'; Answer = { [pscustomobject]@{ Cache = 'true'; Registry = 'true' } } }
        @{ Name = 'a true that is a number'; Answer = { [pscustomobject]@{ Cache = 1; Registry = 1 } } }
        @{ Name = 'two false members'; Answer = { [pscustomobject]@{ Cache = $false; Registry = $false } } }
        @{ Name = 'members in another letter case'; Answer = { [pscustomobject]@{ cache = $true; registry = $true } } }
        @{ Name = 'another member'; Answer = { [pscustomobject]@{ Served = $true } } }
        @{ Name = 'a list of answers'; Answer = { , @([pscustomobject]@{ Cache = $true; Registry = $true }) } }
    ) {
        $answer = $Answer
        $probe = { param($Pin) $null = $Pin; & $answer }.GetNewClosure()
        $result = Get-AvmBlockPlan -Options (Get-GoodOption) -Probe $probe
        $result.State | Should -BeExactly 'skipped'
        $result.Reason | Should -BeExactly 'registry-unreachable'
        $script:World.CompileCall | Should -HaveCount 0
    }

    It 'reads a probe that throws as not served, and does not let the exception out' {
        $probe = { param($Pin) $null = $Pin; throw [System.InvalidOperationException]::new('the probe blew up') }
        $result = Get-AvmBlockPlan -Options (Get-GoodOption) -Probe $probe
        $result.State | Should -BeExactly 'skipped'
        $result.Detail | Should -BeExactly $script:Vnet
    }

    It 'returns unavailable with the reason and the detail of the options, no plan, and asks and compiles nothing: <Name>' -ForEach @(
        @{ Name = 'a loose pin'; Options = { Get-GoodOption -Pin (Get-Pin -NsgVersion '^0.5.4') }; Reason = 'unpinned-module'; Detail = 'br/public:avm/res/network/network-security-group' }
        @{ Name = 'an unknown option'; Options = { @{ pins = (Get-Pin); extra = 1 } }; Reason = 'customer-config'; Detail = 'unknown-option' }
        @{ Name = 'no pins'; Options = { @{} }; Reason = 'customer-config'; Detail = 'pins-option' }
    ) {
        $result = Get-AvmBlockPlan -Options (& $Options)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly $Reason
        $result.Detail | Should -BeExactly $Detail
        $result.Plan | Should -BeNullOrEmpty
        $script:World.ProbeCall | Should -HaveCount 0
        $script:World.CompileCall | Should -HaveCount 0
    }

    It 'uses the default probe, Invoke-AvmRegistryProbe, once for each pin when none is given' {
        $null = Get-AvmBlockPlan -Options (Get-GoodOption)
        Should -Invoke Invoke-AvmRegistryProbe -ModuleName AvmBlocks -Times 2 -Exactly
    }

    It 'does not use the default probe when one is given' {
        $null = Get-AvmBlockPlan -Options (Get-GoodOption) -Probe { param($Pin) $null = $Pin; [pscustomobject]@{ Cache = $true; Registry = $true } }
        Should -Invoke Invoke-AvmRegistryProbe -ModuleName AvmBlocks -Times 0 -Exactly
    }

    It 'compiles network.avm.bicep beside the other Bicep files of the twin builder by default, and the file that it is given otherwise' {
        $null = Get-AvmBlockPlan -Options (Get-GoodOption)
        @($script:World.CompileCall) | Should -Be @($script:AvmBicepPath)
        $script:World.CompileCall.Clear()
        $null = Get-AvmBlockPlan -Options (Get-GoodOption) -BicepPath 'C:\other\file.bicep'
        @($script:World.CompileCall) | Should -Be @('C:\other\file.bicep')
    }

    It 'does not change the options' {
        $options = Get-GoodOption
        $before = ConvertTo-Json -InputObject $options -Depth 6 -Compress
        $null = Get-AvmBlockPlan -Options $options
        (ConvertTo-Json -InputObject $options -Depth 6 -Compress) | Should -BeExactly $before
    }
}

Describe 'Invoke-AvmRegistryProbe looks in the Bicep module cache first and then makes one GET of the tag list' {
    BeforeAll {
        function Get-VnetPin { param([string]$Version = '0.10.2') [pscustomobject]@{ module = 'br/public:avm/res/network/virtual-network'; version = $Version } }
        function New-CachedModule {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([string]$Root, [string]$Repository = 'bicep$avm$res$network$virtual-network', [string]$Tag = '0.10.2$', [switch]$NoFile)
            $folder = Join-Path $Root 'br' 'mcr.microsoft.com' $Repository $Tag
            $null = New-Item -ItemType Directory -Force -Path $folder
            if (-not $NoFile) { [System.IO.File]::WriteAllText((Join-Path $folder 'main.json'), '{}') }
        }
    }

    BeforeEach {
        $script:Cache = Join-Path $TestDrive ('cache-' + [guid]::NewGuid().ToString('N'))
        $script:Web = [pscustomobject]@{ Call = [System.Collections.Generic.List[object]]::new(); Answer = $null }
        $w = $script:Web
        Mock Invoke-WebRequest -ModuleName AvmBlocks -MockWith {
            param($Uri, $Method, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds, $MaximumRedirection)
            $w.Call.Add([pscustomobject]@{ Uri = [string]$Uri; Method = [string]$Method; ConnectionTimeout = $ConnectionTimeoutSeconds; OperationTimeout = $OperationTimeoutSeconds; MaximumRedirection = $MaximumRedirection })
            if ($w.Answer -is [string] -and $w.Answer -ceq 'throw') { throw [System.Net.Http.HttpRequestException]::new('no route') }
            $w.Answer
        }.GetNewClosure()
        $script:TagList = [System.IO.File]::ReadAllText($script:FixturePath)
    }

    It 'finds the pin in the cache layout (the registry folder, the repository with a dollar sign for each slash, the tag and a dollar sign, main.json) and makes no web call' {
        New-CachedModule -Root $script:Cache
        $result = Invoke-AvmRegistryProbe -Pin (Get-VnetPin) -CacheRoot $script:Cache
        $result.Cache | Should -BeTrue
        $result.Registry | Should -BeFalse
        $script:Web.Call | Should -HaveCount 0
        @($result.PSObject.Properties.Name) | Should -Be @('Cache', 'Registry')
    }

    It 'finds the security group in the cache under its own repository folder' {
        New-CachedModule -Root $script:Cache -Repository 'bicep$avm$res$network$network-security-group' -Tag '0.5.4$'
        $pin = [pscustomobject]@{ module = 'br/public:avm/res/network/network-security-group'; version = '0.5.4' }
        (Invoke-AvmRegistryProbe -Pin $pin -CacheRoot $script:Cache).Cache | Should -BeTrue
        $script:Web.Call | Should -HaveCount 0
    }

    It 'does not take a cache that holds another version, another module or a folder without main.json, and asks the registry instead: <Name>' -ForEach @(
        @{ Name = 'another version'; Setup = { param($c) New-CachedModule -Root $c -Tag '0.10.1$' } }
        @{ Name = 'another module'; Setup = { param($c) New-CachedModule -Root $c -Repository 'bicep$avm$res$network$network-security-group' } }
        @{ Name = 'a version folder without the dollar sign'; Setup = { param($c) New-CachedModule -Root $c -Tag '0.10.2' } }
        @{ Name = 'a folder without main.json'; Setup = { param($c) New-CachedModule -Root $c -NoFile } }
        @{ Name = 'no cache at all'; Setup = { param($c) $null = $c } }
    ) {
        & $Setup $script:Cache
        $script:Web.Answer = [pscustomobject]@{ StatusCode = 200; Content = $script:TagList }
        $result = Invoke-AvmRegistryProbe -Pin (Get-VnetPin) -CacheRoot $script:Cache
        $result.Cache | Should -BeFalse
        $result.Registry | Should -BeTrue
        $script:Web.Call | Should -HaveCount 1
    }

    It 'makes one GET of the tag list of the pinned module, with 5 seconds to connect and 5 for each read, and no redirect' {
        $script:Web.Answer = [pscustomobject]@{ StatusCode = 200; Content = $script:TagList }
        $null = Invoke-AvmRegistryProbe -Pin (Get-VnetPin) -CacheRoot $script:Cache
        $script:Web.Call | Should -HaveCount 1
        $script:Web.Call[0].Uri | Should -BeExactly 'https://mcr.microsoft.com/v2/bicep/avm/res/network/virtual-network/tags/list'
        $script:Web.Call[0].Method | Should -BeExactly 'Get'
        $script:Web.Call[0].ConnectionTimeout | Should -Be 5
        $script:Web.Call[0].OperationTimeout | Should -Be 5
        $script:Web.Call[0].MaximumRedirection | Should -Be 0
        Should -Invoke Invoke-WebRequest -ModuleName AvmBlocks -Times 1 -Exactly
    }

    It 'builds the address of the security group from its own repository' {
        $script:Web.Answer = [pscustomobject]@{ StatusCode = 200; Content = '{"name":"x","tags":["0.5.4"]}' }
        $pin = [pscustomobject]@{ module = 'br/public:avm/res/network/network-security-group'; version = '0.5.4' }
        (Invoke-AvmRegistryProbe -Pin $pin -CacheRoot $script:Cache).Registry | Should -BeTrue
        $script:Web.Call[0].Uri | Should -BeExactly 'https://mcr.microsoft.com/v2/bicep/avm/res/network/network-security-group/tags/list'
    }

    It 'says Registry true only for an answer 200 whose tags list holds the version exactly, and false otherwise: <Name>' -ForEach @(
        @{ Name = 'the version is in the list'; Status = 200; Content = '{"name":"x","tags":["0.10.1","0.10.2"]}'; Expect = $true }
        @{ Name = 'the version is not in the list'; Status = 200; Content = '{"name":"x","tags":["0.10.1","0.10.3"]}'; Expect = $false }
        @{ Name = 'a longer tag that starts with the version'; Status = 200; Content = '{"name":"x","tags":["0.10.20"]}'; Expect = $false }
        @{ Name = 'a tag with another letter case'; Status = 200; Content = '{"name":"x","tags":["0.10.2-RC"]}'; Expect = $false }
        @{ Name = 'an empty list'; Status = 200; Content = '{"name":"x","tags":[]}'; Expect = $false }
        @{ Name = 'a tags member that is a text'; Status = 200; Content = '{"name":"x","tags":"0.10.2"}'; Expect = $false }
        @{ Name = 'no tags member'; Status = 200; Content = '{"name":"x"}'; Expect = $false }
        @{ Name = 'text that is not JSON'; Status = 200; Content = 'not json'; Expect = $false }
        @{ Name = 'an empty body'; Status = 200; Content = ''; Expect = $false }
        @{ Name = 'a status 404 with the right list'; Status = 404; Content = '{"name":"x","tags":["0.10.2"]}'; Expect = $false }
        @{ Name = 'a status 500 with the right list'; Status = 500; Content = '{"name":"x","tags":["0.10.2"]}'; Expect = $false }
        @{ Name = 'a status 204 with the right list'; Status = 204; Content = '{"name":"x","tags":["0.10.2"]}'; Expect = $false }
    ) {
        $script:Web.Answer = [pscustomobject]@{ StatusCode = $Status; Content = $Content }
        $result = Invoke-AvmRegistryProbe -Pin (Get-VnetPin) -CacheRoot $script:Cache
        $result.Registry | Should -Be $Expect
        $result.Cache | Should -BeFalse
    }

    It 'says Registry false, and does not throw, when the call fails' {
        $script:Web.Answer = 'throw'
        $result = Invoke-AvmRegistryProbe -Pin (Get-VnetPin) -CacheRoot $script:Cache
        $result.Registry | Should -BeFalse
        $result.Cache | Should -BeFalse
    }

    It 'refuses a pin that is not one of the two modules with an exact version, before it looks anywhere: <Name>' -ForEach @(
        @{ Name = 'another module'; Pin = ([pscustomobject]@{ module = 'br/public:avm/res/network/public-ip-address'; version = '0.1.0' }) }
        @{ Name = 'a loose version'; Pin = ([pscustomobject]@{ module = 'br/public:avm/res/network/virtual-network'; version = '^0.10.2' }) }
        @{ Name = 'latest'; Pin = ([pscustomobject]@{ module = 'br/public:avm/res/network/virtual-network'; version = 'latest' }) }
        @{ Name = 'a version with a path in it'; Pin = ([pscustomobject]@{ module = 'br/public:avm/res/network/virtual-network'; version = '../../x' }) }
        @{ Name = 'a pin without a version'; Pin = ([pscustomobject]@{ module = 'br/public:avm/res/network/virtual-network' }) }
    ) {
        $failure = Get-Refusal -Action { Invoke-AvmRegistryProbe -Pin $Pin -CacheRoot $script:Cache }
        $failure | Should -BeOfType ([System.ArgumentException])
        $script:Web.Call | Should -HaveCount 0
    }

    It 'defaults the cache to the .bicep folder of the home of the user' {
        $default = (Get-Command Invoke-AvmRegistryProbe).Parameters['CacheRoot']
        $default | Should -Not -BeNullOrEmpty
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Match ([regex]::Escape("[System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile), '.bicep')"))
    }
}

Describe 'Invoke-AvmCompile builds and lints with the local az bicep and keeps the text of az out of its answer' {
    BeforeAll {
        $script:CompileRun = [pscustomobject]@{ Call = [System.Collections.Generic.List[object]]::new(); Build = $null; Lint = $null }
        function Invoke-CompileInModule { param([Parameter(Mandatory)][string]$Path) & (Get-Module AvmBlocks) { param($p) Invoke-AvmCompile -Path $p } $Path }
    }

    BeforeEach {
        $script:CompileRun.Call.Clear()
        $script:CompileRun.Build = [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('WARNING: a notice', '{ "$schema": "s", "resources": [] }'); ErrorOutput = [string[]]@() }
        $script:CompileRun.Lint = [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('{ "runs": [] }'); ErrorOutput = [string[]]@() }
        $run = $script:CompileRun
        Mock Invoke-AvmBicepCommand -ModuleName AvmBlocks -MockWith {
            param($Argument)
            $run.Call.Add([string[]]$Argument)
            if ($Argument[1] -ceq 'build') { return $run.Build }
            $run.Lint
        }.GetNewClosure()
        $script:File = Join-Path $TestDrive 'network.avm.bicep'
        [System.IO.File]::WriteAllText($script:File, "param x string`n")
    }

    It 'builds with az bicep build --file <path> --stdout, then lints with az bicep lint --file <path> --diagnostics-format sarif, and passes' {
        $result = Invoke-CompileInModule -Path $script:File
        $result.Passed | Should -BeTrue
        $result.Detail | Should -BeExactly ''
        $script:CompileRun.Call | Should -HaveCount 2
        $script:CompileRun.Call[0] | Should -Be @('bicep', 'build', '--file', $script:File, '--stdout')
        $script:CompileRun.Call[1] | Should -Be @('bicep', 'lint', '--file', $script:File, '--diagnostics-format', 'sarif')
        @($result.PSObject.Properties.Name) | Should -Be @('Passed', 'Detail')
    }

    It 'fails with the detail build-failed, and does not lint, when the build exits with a code other than 0' {
        $script:CompileRun.Build = [pscustomobject]@{ ExitCode = 1; Output = [string[]]@('{ "a": 1 }'); ErrorOutput = [string[]]@('ERROR: BCP192') }
        $result = Invoke-CompileInModule -Path $script:File
        $result.Passed | Should -BeFalse
        $result.Detail | Should -BeExactly 'build-failed'
        $script:CompileRun.Call | Should -HaveCount 1
    }

    It 'fails with the detail build-failed when the build exits with 0 and prints no JSON: <Name>' -ForEach @(
        @{ Name = 'nothing'; Output = [string[]]@() }
        @{ Name = 'text'; Output = [string[]]@('built it') }
        @{ Name = 'a brace and then text that is not JSON'; Output = [string[]]@('{ not json') }
    ) {
        $script:CompileRun.Build = [pscustomobject]@{ ExitCode = 0; Output = $Output; ErrorOutput = [string[]]@() }
        $result = Invoke-CompileInModule -Path $script:File
        $result.Passed | Should -BeFalse
        $result.Detail | Should -BeExactly 'build-failed'
    }

    It 'fails with the detail lint-failed when the lint exits with a code other than 0, and passes a lint that only warns' {
        $script:CompileRun.Lint = [pscustomobject]@{ ExitCode = 1; Output = [string[]]@(); ErrorOutput = [string[]]@('ERROR: x') }
        $failed = Invoke-CompileInModule -Path $script:File
        $failed.Passed | Should -BeFalse
        $failed.Detail | Should -BeExactly 'lint-failed'
        $script:CompileRun.Lint = [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('{ "runs": [ { "results": [ { "ruleId": "no-unused-params" } ] } ] }'); ErrorOutput = [string[]]@('Warning: x') }
        (Invoke-CompileInModule -Path $script:File).Passed | Should -BeTrue
    }

    It 'fails with the detail file-missing, without starting az, for a file that is not there' {
        $result = Invoke-CompileInModule -Path (Join-Path $TestDrive 'no-such-file.bicep')
        $result.Passed | Should -BeFalse
        $result.Detail | Should -BeExactly 'file-missing'
        $script:CompileRun.Call | Should -HaveCount 0
    }

    It 'fails with the detail unsafe-path, without starting az, for a path with a character that the Windows az.cmd shim damages: <Name>' -ForEach @(
        @{ Name = 'an ampersand'; Path = 'C:\x&y\a.bicep' }
        @{ Name = 'a percent sign'; Path = 'C:\x%y\a.bicep' }
        @{ Name = 'a caret'; Path = 'C:\x^y\a.bicep' }
        @{ Name = 'a pipe'; Path = 'C:\x|y\a.bicep' }
        @{ Name = 'a redirection'; Path = 'C:\x>y\a.bicep' }
        @{ Name = 'a double quote'; Path = 'C:\x"y\a.bicep' }
        @{ Name = 'a line feed'; Path = "C:\x`ny\a.bicep" }
    ) {
        $result = Invoke-CompileInModule -Path $Path
        $result.Detail | Should -BeExactly 'unsafe-path'
        $script:CompileRun.Call | Should -HaveCount 0
    }
}

Describe 'The sources of AvmBlocks.psm1: one door for az, one web call in the probe, nothing that deploys' {
    BeforeAll {
        $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
        $script:ModuleTree = ConvertTo-ScanTree -Text $script:ModuleText
    }

    It 'calls az in one function and only there: Invoke-AvmBicepCommand' {
        $calls = @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(az|az\.cmd|az\.exe)\z')
        $calls | Should -HaveCount 1
        Get-EnclosingFunction -Ast $calls[0].Ast | Should -BeExactly 'Invoke-AvmBicepCommand'
        $script:ModuleText | Should -Match ([regex]::Escape('& az @Argument 2>&1'))
    }

    It 'holds exactly the two az bicep argument arrays, build and lint' {
        $script:ModuleText | Should -Match ([regex]::Escape("@('bicep', 'build', '--file', `$Path, '--stdout')"))
        $script:ModuleText | Should -Match ([regex]::Escape("@('bicep', 'lint', '--file', `$Path, '--diagnostics-format', 'sarif')"))
    }

    It 'makes one web call, Invoke-WebRequest, and only in the probe Invoke-AvmRegistryProbe; no Invoke-RestMethod, no process, no runner of text' {
        $web = @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(Invoke-WebRequest|iwr|curl|wget)\z')
        $web | Should -HaveCount 1
        Get-EnclosingFunction -Ast $web[0].Ast | Should -BeExactly 'Invoke-AvmRegistryProbe'
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(Invoke-RestMethod|irm|Start-Process|Invoke-Expression|iex|cmd|cmd\.exe|powershell|pwsh|bash|sh)\z') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match 'System\.Diagnostics\.Process|Net\.Http\.HttpClient|WebClient'
    }

    It 'reaches one host only, the registry, and builds the address from the closed set: the host is a constant and the only https literal is the address of the tag list' {
        $script:ModuleText | Should -Match ([regex]::Escape("`$script:RegistryHost = 'mcr.microsoft.com'"))
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern '(?i)https?://') | Should -HaveCount 1
        $script:ModuleText | Should -Not -Match '(?i)blob\.core|azurecr\.io|github\.com|login\.microsoftonline'
    }

    It 'deploys nothing and imports nothing: no deployment word, no Import-Module, no stack or Azure cmdlet' {
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern '(?i)deployment|what-if|template-file') | Should -HaveCount 0
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(Import-Module|New-Az\w*|Invoke-TwinStack\w*)\z') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match '(?i)TwinStack|--parameters'
    }

    It 'has no Write-Host, no empty catch block, no deferred-work marker, no GUID, and is ASCII' {
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AWrite-Host\z') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match 'catch\s*\{\s*\}'
        $script:ModuleText | Should -Not -Match '(?i)\b(TODO|FIXME|HACK|XXX)\b'
        $script:ModuleText | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        @([System.IO.File]::ReadAllBytes($script:ModulePath) | Where-Object { $_ -gt 127 }) | Should -HaveCount 0
    }

    It 'marks the compile of network.avm.bicep as unverified in the header' {
        $script:ModuleText | Should -Match '(?m)^\s*unverified: that a run that has the registry'
    }

    It 'exports exactly the four functions' {
        @((Get-Module AvmBlocks).ExportedFunctions.Keys | Sort-Object) | Should -Be @('Get-AvmBlockPlan', 'Invoke-AvmRegistryProbe', 'Test-AvmOption', 'Test-AvmPins')
    }

    It 'finds a planted second az call, a planted second web call and a planted Import-Module with the scans above (control)' {
        $planted = ConvertTo-ScanTree -Text "function Get-X { az group export; Invoke-WebRequest 'x'; Import-Module 'a' } function Invoke-AvmRegistryProbe { Invoke-WebRequest 'y' }"
        @(Find-CommandCall -Tree $planted -NamePattern '\Aaz\z').Count | Should -Be 1
        @(Find-CommandCall -Tree $planted -NamePattern '\AInvoke-WebRequest\z').Count | Should -Be 2
        @(Find-CommandCall -Tree $planted -NamePattern '\AImport-Module\z').Count | Should -Be 1
    }
}

Describe 'the module entrypoint avm-blocks.ps1 answers the pre-flight and returns one stage-module result' {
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
        $script:World = New-AvmWorld
        Install-AvmMock -World $script:World
        $script:Dir = Join-Path $TestDrive ('run-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $script:Dir
        $script:Context = New-AvmContext -ArtifactsDir $script:Dir
        $script:PlanFile = Join-Path $script:Dir 'stage-modules' 'deploy' 'avm-blocks.plan.json'
    }

    Context 'the pre-flight' {
        It 'answers one ok row for each of the two checks, in the order customer-config, unpinned-module, and reads and asks nothing' {
            $rows = Invoke-Entry -Context $script:Context -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'unpinned-module')
            @($rows | ForEach-Object { $_.kind }) | Should -Be @('customer-config', 'customer-config')
            foreach ($row in $rows) { $row.ok | Should -BeTrue; $row.message | Should -Not -BeNullOrEmpty }
            Should -Invoke Invoke-AvmRegistryProbe -ModuleName AvmBlocks -Times 0 -Exactly
            Should -Invoke Invoke-AvmCompile -ModuleName AvmBlocks -Times 0 -Exactly
        }

        It 'ends at customer-config for an option or a pin that is refused, naming it and never its value: <Name>' -ForEach @(
            @{ Name = 'an unknown option'; Options = { @{ pins = (Get-Pin); other = 'value-that-must-not-be-shown' } }; Text = 'other' }
            @{ Name = 'pins that are not a list'; Options = { @{ pins = 'value-that-must-not-be-shown' } }; Text = 'pins' }
            @{ Name = 'a pin that is not an object'; Options = { @{ pins = @('value-that-must-not-be-shown') } }; Text = 'module' }
            @{ Name = 'a module that is not one of the two'; Options = { @{ pins = @(@{ module = 'br/public:avm/res/network/other'; version = 'value-that-must-not-be-shown' }) } }; Text = 'br/public:avm/res/network/other' }
            @{ Name = 'a module that is pinned twice'; Options = { @{ pins = @(@{ module = 'br/public:avm/res/network/virtual-network'; version = '1.0.0' }, @{ module = 'br/public:avm/res/network/virtual-network'; version = '1.0.0' }) } }; Text = 'twice' }
        ) {
            $rows = Invoke-Entry -Context $script:Context -Options (& $Options) -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].message | Should -Not -Match 'must-not-be-shown'
            $rows[0].message | Should -Match ([regex]::Escape($Text))
            $rows[0].remediation | Should -Not -BeNullOrEmpty
        }

        It 'ends at unpinned-module after an ok customer-config row, naming the module and never the version: <Name>' -ForEach @(
            @{ Name = 'latest'; Version = 'latest'; Module = 'br/public:avm/res/network/virtual-network' }
            @{ Name = 'a range'; Version = '^0.5.4'; Module = 'br/public:avm/res/network/virtual-network' }
        ) {
            $pins = @(@{ module = 'br/public:avm/res/network/virtual-network'; version = $Version }, @{ module = 'br/public:avm/res/network/network-security-group'; version = '0.5.4' })
            $rows = Invoke-Entry -Context $script:Context -Options @{ pins = $pins } -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'unpinned-module')
            $rows[0].ok | Should -BeTrue
            $rows[1].ok | Should -BeFalse
            $rows[1].message | Should -Match ([regex]::Escape($Module))
            if ($Version -cne 'latest') { $rows[1].message | Should -Not -Match ([regex]::Escape($Version)) }
            $rows[1].remediation | Should -Not -BeNullOrEmpty
        }

        It 'has no side effect: nothing is written' {
            $null = Invoke-Entry -Context $script:Context -Preflight
            $null = Invoke-Entry -Context $script:Context -Options @{ pins = 'x' } -Preflight
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
        }
    }

    Context 'the body' {
        It 'returns a valid complete result when the compile passed: preview, advisory, not required, scope module 2 of 2' {
            $result = Invoke-Entry -Context $script:Context
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'avm-blocks'
            $result.module.class | Should -BeExactly 'twin-builder'
            $result.module.maturity | Should -BeExactly 'preview'
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.unit | Should -BeExactly 'module'
            $result.coverage.scope.total | Should -Be 2
            $result.coverage.scope.inspected | Should -Be 2
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/avm-blocks.plan.json'
            @($result.findings) | Should -HaveCount 0
            @($result.measurements) | Should -HaveCount 0
        }

        It 'writes the plan with the four members, UTF-8 without a BOM, LF line ends and one line feed at the end, and nothing else' {
            $null = Invoke-Entry -Context $script:Context
            $sep = [System.IO.Path]::DirectorySeparatorChar
            @(Get-AllFile -Root $script:Dir) | Should -Be @("${sep}stage-modules${sep}deploy${sep}avm-blocks.plan.json")
            $bytes = [System.IO.File]::ReadAllBytes($script:PlanFile)
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            $bytes[-1] | Should -Be 10
            $bytes[-2] | Should -Not -Be 10
            @($bytes | Where-Object { $_ -eq 13 }) | Should -HaveCount 0
            $plan = ConvertFrom-Json -InputObject ([System.Text.Encoding]::UTF8.GetString($bytes))
            @($plan.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'flavor', 'pins', 'compile')
            $plan.flavor | Should -BeExactly 'avm'
            $plan.compile | Should -BeExactly 'passed'
            @($plan.pins) | Should -HaveCount 2
            @($plan.pins | ForEach-Object { $_.module }) | Should -Be @($script:Vnet, $script:Nsg)
            @($plan.pins | ForEach-Object { $_.version }) | Should -Be @('0.10.2', '0.5.4')
        }

        It 'is skipped(registry-unreachable), with the plan that says compile skipped and the artifact path, when a pin can be served by neither: the compile is not run' {
            $script:World.Probe[$script:Nsg] = [pscustomobject]@{ Cache = $false; Registry = $false }
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'skipped'
            $result.coverage.reason | Should -BeExactly 'registry-unreachable'
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/avm-blocks.plan.json'
            (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:PlanFile))).compile | Should -BeExactly 'skipped'
            $script:World.CompileCall | Should -HaveCount 0
        }

        It 'is unavailable(engine-error), with the plan that says compile failed, when the compile ran and failed' {
            $script:World.Compile = [pscustomobject]@{ Passed = $false; Detail = 'build-failed' }
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/avm-blocks.plan.json'
            (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:PlanFile))).compile | Should -BeExactly 'failed'
        }

        It 'removes the plan of an earlier run before it asks anything, so that a compile that blows up leaves no plan behind' {
            $folder = Join-Path $script:Dir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            [System.IO.File]::WriteAllText($script:PlanFile, "{}`n")
            $script:World.Compile = 'throw'
            $failure = Get-Refusal -Action { Invoke-Entry -Context $script:Context }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Message | Should -BeLike '*the compile blew up*'
            Test-Path -LiteralPath $script:PlanFile | Should -BeFalse
        }

        It 'overwrites the plan of an earlier run: the plan on disk is the one of this run' {
            $folder = Join-Path $script:Dir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            [System.IO.File]::WriteAllText($script:PlanFile, "{}`n")
            $script:World.Probe[$script:Vnet] = [pscustomobject]@{ Cache = $false; Registry = $false }
            $null = Invoke-Entry -Context $script:Context
            (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:PlanFile))).compile | Should -BeExactly 'skipped'
        }

        It 'is unavailable with the reason of the options, no evidence, and asks nothing: <Name>' -ForEach @(
            @{ Name = 'a loose pin'; Options = { @{ pins = @(@{ module = 'br/public:avm/res/network/virtual-network'; version = 'latest' }, @{ module = 'br/public:avm/res/network/network-security-group'; version = '0.5.4' }) } }; Reason = 'unpinned-module' }
            @{ Name = 'a missing pin'; Options = { @{ pins = @(@{ module = 'br/public:avm/res/network/virtual-network'; version = '0.10.2' }) } }; Reason = 'unpinned-module' }
            @{ Name = 'an unknown option'; Options = { @{ pins = (Get-Pin); extra = 1 } }; Reason = 'customer-config' }
        ) {
            $result = Invoke-Entry -Context $script:Context -Options (& $Options)
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly $Reason
            $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
            $script:World.ProbeCall | Should -HaveCount 0
            Should -Invoke Invoke-AvmCompile -ModuleName AvmBlocks -Times 0 -Exactly
        }

        It 'leaves the plan of an earlier run alone when it refuses before it knows what to write: TwinStage.psm1 reads a plan only through the evidence.artifactPath of a result that has one' {
            $folder = Join-Path $script:Dir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            [System.IO.File]::WriteAllText($script:PlanFile, "{}`n")
            $result = Invoke-Entry -Context $script:Context -Options @{ pins = 'x' }
            $result.coverage.reason | Should -BeExactly 'customer-config'
            $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
            [System.IO.File]::ReadAllText($script:PlanFile) | Should -BeExactly "{}`n"
        }

        It 'is unavailable(customer-config) for a context without an artifacts folder and reads nothing' {
            $context = New-AvmContext -ArtifactsDir $script:Dir
            $context.ArtifactsDir = ''
            (Invoke-Entry -Context $context).coverage.reason | Should -BeExactly 'customer-config'
            $script:World.ProbeCall | Should -HaveCount 0
        }

        It 'is unavailable(timeout), asking nothing, when the deadline has passed' {
            $late = New-AvmContext -ArtifactsDir $script:Dir -Deadline ([datetime]::UtcNow.AddMinutes(-1))
            (Invoke-Entry -Context $late).coverage.reason | Should -BeExactly 'timeout'
            $script:World.ProbeCall | Should -HaveCount 0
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
        It 'follows the entrypoint (-Context mandatory, -Options a hashtable, -Preflight a switch), calls no az and no web command, and holds no GUID' {
            $text = [System.IO.File]::ReadAllText($script:EntryPath)
            $tree = ConvertTo-ScanTree -Text $text
            (@($tree.ParamBlock.Parameters) | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',' | Should -BeExactly 'Context,Options,Preflight'
            @(Find-CommandCall -Tree $tree -NamePattern '\A(az|az\.cmd|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex|Write-Host)\z') | Should -HaveCount 0
            $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
            $text | Should -Not -Match '(?i)import-module[^\r\n]*-(Force|Global)'
        }
    }
}

Describe 'the descriptor avm-blocks.json: a preview that is never required, with the one egress' {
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

    It 'carries the members of the descriptor and the choices of the module: weight 0, the two reasons, in-development, disabled and advisory everywhere' {
        $d = $script:Descriptor
        $d.id | Should -BeExactly 'avm-blocks'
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
        $d.implementation.script | Should -BeExactly 'avm-blocks.ps1'
        @($d.docs) | Should -Be @('S01', 'S05', 'S06', 'S07')
        $d.billing.model | Should -BeExactly 'none'
        @($d.reasons) | Should -Be @('registry-unreachable', 'unpinned-module')
        @($d.identityRoles) | Should -HaveCount 0
        foreach ($cell in $script:CellTypeName) {
            $entry = $d.defaults.byCellType.$cell
            $entry.enabled | Should -BeFalse -Because $cell
            $entry.mode | Should -BeExactly 'advisory' -Because $cell
            $entry.required | Should -BeFalse -Because $cell
        }
    }

    It 'declares the one egress, mcr.microsoft.com, and no other module of the catalog has a non-empty egress' {
        @($script:Descriptor.egress) | Should -Be @('mcr.microsoft.com')
        $catalog = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules'
        $others = @(Get-ChildItem -LiteralPath $catalog -Recurse -Filter '*.json' -File | Where-Object { $_.Name -cne 'avm-blocks.json' } | ForEach-Object { ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($_.FullName)) -Depth 20 } | Where-Object { $null -ne $_.PSObject.Properties['egress'] -and @($_.egress).Count -gt 0 })
        $others | Should -HaveCount 0
    }

    It 'closes the option schema with the one option pins, no $id, and a default that the schema and the code accept; the schema leaves a loose version to the code' {
        $schema = $script:Descriptor.options.schema
        $schema.additionalProperties | Should -BeFalse
        $schema.PSObject.Properties['$id'] | Should -BeNullOrEmpty
        @($schema.properties.PSObject.Properties.Name) | Should -Be @('pins')
        $schemaText = ConvertTo-Json -InputObject $schema -Depth 20
        (Test-Json -Json (ConvertTo-Json -InputObject $script:Descriptor.options.defaults -Depth 10) -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-AvmOption -Options (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $script:Descriptor.options.defaults -Depth 10) -AsHashtable)).Valid | Should -BeTrue
        (Test-Json -Json '{"other":1}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json '{"pins":"x"}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-Json -Json '{"pins":[{"module":"m","version":"latest"}]}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json '{"pins":[{"module":"m","extra":1}]}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
        (Test-AvmPins -Pin @(@{ module = $script:Vnet; version = 'latest' }, @{ module = $script:Nsg; version = '0.5.4' })).Reason | Should -BeExactly 'unpinned-module'
    }

    It 'lists the prerequisites customer-config and registry-access, and no id that is also a reason' {
        @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'registry-access')
        foreach ($reason in @($script:Descriptor.reasons)) { @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Not -Contain $reason }
    }

}
