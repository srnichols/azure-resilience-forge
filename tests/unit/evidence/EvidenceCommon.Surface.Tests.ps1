#Requires -Version 7.4
#Requires -Modules Pester

# Part 2 of 2: the export surface of EvidenceCommon.psm1 against the pinned signatures (and the supporting exports), the rule that no other
# module defines the pinned names, and the rules that the help of ConvertTo-CanonicalJson states (the rules are written down in the module help and pinned). The surface is read by reflection
# (Get-EvidenceSurfaceText of EvidenceBundle.Support.ps1), so what is compared is what a caller sees; every negative control plants the defect and sees the comparison fail.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:ExportedName = @('ConvertTo-CanonicalJson', 'Get-EvidenceHash', 'Read-EvidenceJson', 'Get-EvidencePath', 'Assert-EvidenceContent') | ForEach-Object { @{ Name = $_ } }
    $script:HelpRule = @(Get-CanonicalHelpRule) | ForEach-Object { @{ Id = $_.Id } }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDirectory = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDirectory 'EvidenceCommon.psm1'
    $script:WasLoaded = [bool](Get-Module -Name EvidenceCommon -All -ErrorAction SilentlyContinue)
    Import-Module $script:ModulePath

    # The pinned surface, typed here (ConvertTo-CanonicalJson with InputObject at position 0, not from the pipeline, and -AsBytes; Get-EvidenceHash with the sets Object (default), Bytes and
    # Path, each parameter mandatory in its set) and the supporting exports. Format: Get-EvidenceSurfaceText (sets and parameters in ordinal order).
    $script:PinnedSurface = @{
        'ConvertTo-CanonicalJson' = @(
            'name=ConvertTo-CanonicalJson'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  AsBytes:System.Management.Automation.SwitchParameter:mandatory=False:position=-:pipeline=False'
            '  InputObject:System.Object:mandatory=True:position=0:pipeline=False'
        ) -join "`n"
        'Get-EvidenceHash'        = @(
            'name=Get-EvidenceHash'
            'shouldProcess=False'
            'set=Bytes default=False'
            '  Bytes:System.Byte[]:mandatory=True:position=-:pipeline=False'
            'set=Object default=True'
            '  InputObject:System.Object:mandatory=True:position=-:pipeline=False'
            'set=Path default=False'
            '  Path:System.String:mandatory=True:position=-:pipeline=False'
        ) -join "`n"
        'Read-EvidenceJson'       = @(
            'name=Read-EvidenceJson'
            'shouldProcess=False'
            'set=Path default=False'
            '  Path:System.String:mandatory=True:position=-:pipeline=False'
            'set=Text default=True'
            '  Json:System.String:mandatory=True:position=-:pipeline=False'
        ) -join "`n"
        'Get-EvidencePath'        = @(
            'name=Get-EvidencePath'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  BaseDirectory:System.String:mandatory=False:position=-:pipeline=False'
            '  Name:System.String:mandatory=False:position=-:pipeline=False'
        ) -join "`n"
        'Assert-EvidenceContent'  = @(
            'name=Assert-EvidenceContent'
            'shouldProcess=False'
            'set=Artifact default=False'
            '  Bytes:System.Byte[]:mandatory=True:position=-:pipeline=False'
            '  Name:System.String:mandatory=True:position=-:pipeline=False'
            'set=Bundle default=False'
            '  TotalBytes:System.Int64:mandatory=True:position=-:pipeline=False'
            'set=Value default=True'
            '  InputObject:System.Object:mandatory=True:position=-:pipeline=False'
            '  Name:System.String:mandatory=False:position=-:pipeline=False'
        ) -join "`n"
    }
}

AfterAll {
    if (-not $script:WasLoaded) { Remove-Module -Name EvidenceCommon -ErrorAction SilentlyContinue }
}

Describe 'the export surface of EvidenceCommon.psm1' {
    It 'exports exactly the five functions and nothing else: no cmdlet, variable or alias' {
        $module = Get-Module -Name EvidenceCommon
        (@($module.ExportedFunctions.Keys | Sort-Object { $_ }) -join ',') | Should -BeExactly 'Assert-EvidenceContent,ConvertTo-CanonicalJson,Get-EvidenceHash,Get-EvidencePath,Read-EvidenceJson'
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'exports <Name> with the pinned surface: name, parameters, types, mandatory flags, positions, parameter sets and SupportsShouldProcess' -ForEach $script:ExportedName {
        (Get-EvidenceSurfaceText -Command (Get-Command -Name $Name -Module EvidenceCommon)) | Should -BeExactly $script:PinnedSurface[$Name]
    }

    It 'compares the pieces that the contract pins: a renamed parameter, a flipped mandatory flag, a dropped parameter set, a changed type and ShouldProcess each change the text' -ForEach @(
        @{ Label = 'a renamed parameter'; Code = 'function ConvertTo-CanonicalJson { [CmdletBinding(PositionalBinding = $false)] param([Parameter(Mandatory, Position = 0)][object]$Value, [switch]$AsBytes) }' }
        @{ Label = 'a flipped mandatory flag'; Code = 'function ConvertTo-CanonicalJson { [CmdletBinding(PositionalBinding = $false)] param([Parameter(Position = 0)][object]$InputObject, [switch]$AsBytes) }' }
        @{ Label = 'a parameter that is not positional'; Code = 'function ConvertTo-CanonicalJson { [CmdletBinding(PositionalBinding = $false)] param([Parameter(Mandatory)][object]$InputObject, [switch]$AsBytes) }' }
        @{ Label = 'a parameter taken from the pipeline'; Code = 'function ConvertTo-CanonicalJson { [CmdletBinding(PositionalBinding = $false)] param([Parameter(Mandatory, Position = 0, ValueFromPipeline)][object]$InputObject, [switch]$AsBytes) }' }
        @{ Label = 'a changed type'; Code = 'function ConvertTo-CanonicalJson { [CmdletBinding(PositionalBinding = $false)] param([Parameter(Mandatory, Position = 0)][string]$InputObject, [switch]$AsBytes) }' }
        @{ Label = 'a dropped parameter'; Code = 'function ConvertTo-CanonicalJson { [CmdletBinding(PositionalBinding = $false)] param([Parameter(Mandatory, Position = 0)][object]$InputObject) }' }
        @{ Label = 'SupportsShouldProcess'; Code = 'function ConvertTo-CanonicalJson { [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)] param([Parameter(Mandatory, Position = 0)][object]$InputObject, [switch]$AsBytes) }' }
    ) {
        $command = & ([scriptblock]::Create("$Code; Get-Command -Name ConvertTo-CanonicalJson -CommandType Function"))
        (Get-EvidenceSurfaceText -Command $command) | Should -Not -BeExactly $script:PinnedSurface['ConvertTo-CanonicalJson']
    }

    It 'compares the parameter sets of Get-EvidenceHash: a dropped set, a renamed set and another default set each change the text' -ForEach @(
        @{ Label = 'a dropped set'; Code = 'function Get-EvidenceHash { [CmdletBinding(DefaultParameterSetName = ''Object'', PositionalBinding = $false)] param([Parameter(Mandatory, ParameterSetName = ''Object'')][object]$InputObject, [Parameter(Mandatory, ParameterSetName = ''Bytes'')][byte[]]$Bytes) }' }
        @{ Label = 'a renamed set'; Code = 'function Get-EvidenceHash { [CmdletBinding(DefaultParameterSetName = ''Object'', PositionalBinding = $false)] param([Parameter(Mandatory, ParameterSetName = ''Object'')][object]$InputObject, [Parameter(Mandatory, ParameterSetName = ''Raw'')][byte[]]$Bytes, [Parameter(Mandatory, ParameterSetName = ''Path'')][string]$Path) }' }
        @{ Label = 'another default set'; Code = 'function Get-EvidenceHash { [CmdletBinding(DefaultParameterSetName = ''Path'', PositionalBinding = $false)] param([Parameter(Mandatory, ParameterSetName = ''Object'')][object]$InputObject, [Parameter(Mandatory, ParameterSetName = ''Bytes'')][byte[]]$Bytes, [Parameter(Mandatory, ParameterSetName = ''Path'')][string]$Path) }' }
        @{ Label = 'an algorithm parameter'; Code = 'function Get-EvidenceHash { [CmdletBinding(DefaultParameterSetName = ''Object'', PositionalBinding = $false)] param([Parameter(Mandatory, ParameterSetName = ''Object'')][object]$InputObject, [Parameter(Mandatory, ParameterSetName = ''Bytes'')][byte[]]$Bytes, [Parameter(Mandatory, ParameterSetName = ''Path'')][string]$Path, [string]$Algorithm) }' }
    ) {
        $command = & ([scriptblock]::Create("$Code; Get-Command -Name Get-EvidenceHash -CommandType Function"))
        (Get-EvidenceSurfaceText -Command $command) | Should -Not -BeExactly $script:PinnedSurface['Get-EvidenceHash']
    }

    It 'has no algorithm parameter, no key or secret parameter and no pipeline input on any export' {
        foreach ($command in @(Get-Command -Module EvidenceCommon)) {
            $names = @($command.Parameters.Keys)
            foreach ($forbidden in 'Algorithm', 'Key', 'Secret', 'Token', 'Password') { ($names -contains $forbidden) | Should -BeFalse }
            foreach ($parameter in $command.Parameters.Values) {
                foreach ($attribute in @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] })) { $attribute.ValueFromPipeline | Should -BeFalse }
            }
        }
    }
}

Describe 'no other module defines the pinned names' {
    It 'finds ConvertTo-CanonicalJson and Get-EvidenceHash defined once each, in EvidenceCommon.psm1, under src/scripts/dr-pipeline/lib' {
        $found = @(Get-PinnedNameDefinition -Directory $script:LibDirectory -Name @('ConvertTo-CanonicalJson', 'Get-EvidenceHash'))
        $found.Count | Should -Be 2
        (@($found | ForEach-Object { $_.File } | Sort-Object -Unique) -join ',') | Should -BeExactly 'EvidenceCommon.psm1'
        (@($found | ForEach-Object { $_.Name } | Sort-Object { $_ }) -join ',') | Should -BeExactly 'ConvertTo-CanonicalJson,Get-EvidenceHash'
    }

    It 'finds a planted second definition in a .ps1 or a .psm1 file, whatever the letter case of its name, and reads no other extension' -ForEach @(
        @{ File = 'planted.ps1'; Text = 'function ConvertTo-CanonicalJson { 1 }' }
        @{ File = 'planted.psm1'; Text = 'function Get-EvidenceHash { param($x) 1 }' }
        @{ File = 'planted.psm1'; Text = 'function convertto-canonicaljson { 1 }' }
        @{ File = 'planted.ps1'; Text = 'if ($true) { function global:Get-EvidenceHash { 1 } }' }
    ) {
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        [System.IO.File]::WriteAllText((Join-Path $directory $File), $Text)
        [System.IO.File]::WriteAllText((Join-Path $directory 'notes.txt'), 'function ConvertTo-CanonicalJson { 1 }')
        $found = @(Get-PinnedNameDefinition -Directory $directory -Name @('ConvertTo-CanonicalJson', 'Get-EvidenceHash'))
        $found.Count | Should -Be 1
        $found[0].File | Should -BeExactly $File
    }

    It 'does not count a call or a mention of the names as a definition' {
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        [System.IO.File]::WriteAllText((Join-Path $directory 'caller.psm1'), "function Use-It { ConvertTo-CanonicalJson -InputObject 1; Get-EvidenceHash -Bytes @(1) }`n# function Get-EvidenceHash { }")
        @(Get-PinnedNameDefinition -Directory $directory -Name @('ConvertTo-CanonicalJson', 'Get-EvidenceHash')).Count | Should -Be 0
    }
}

Describe 'the help of ConvertTo-CanonicalJson states every canonical rule' {
    BeforeAll {
        $script:HelpText = (@((Get-Help -Name ConvertTo-CanonicalJson -Full).description | ForEach-Object { $_.Text }) -join "`n")
    }

    It 'has a help text at all' {
        $script:HelpText.Length | Should -BeGreaterThan 1000
    }

    It 'states rule <Id>' -ForEach $script:HelpRule {
        @(Get-CanonicalHelpMissing -HelpText $script:HelpText) | Should -Not -Contain $Id
    }

    It 'states all the rules: nothing is missing' {
        @(Get-CanonicalHelpMissing -HelpText $script:HelpText).Count | Should -Be 0
    }

    It 'reports rule <Id> as missing from a help that lacks it, and only that rule' -ForEach $script:HelpRule {
        $rule = @(Get-CanonicalHelpRule | Where-Object { [string]::Equals($_.Id, $Id, [System.StringComparison]::Ordinal) })[0]
        $planted = $script:HelpText -replace $rule.Pattern[0], 'X'
        $planted | Should -Not -BeExactly $script:HelpText
        $missing = @(Get-CanonicalHelpMissing -HelpText $planted)
        ($missing -join ',') | Should -BeExactly $Id
    }

    It 'lists the rules in the order of the contract: object model, key order, arrays, strings, numbers, values, whitespace, bytes, depth' {
        ((@(Get-CanonicalHelpRule | ForEach-Object { $_.Id })) -join ',') | Should -BeExactly 'object-model,key-order,arrays,strings,numbers,values,whitespace,bytes,depth'
        $positions = @(Get-CanonicalHelpRule | ForEach-Object { $script:HelpText.IndexOf(($_.Pattern[0] -replace '\\', ''), [System.StringComparison]::Ordinal) })
        $positions | Should -Not -Contain -1
        ($positions -join ',') | Should -BeExactly ((@($positions | Sort-Object)) -join ',')
    }
}
