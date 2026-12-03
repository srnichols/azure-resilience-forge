#Requires -Version 7.4
#Requires -Modules Pester

BeforeDiscovery {
    $script:PinnedFunction = @(
        @{ Name = 'Write-EvidenceBlob' }
        @{ Name = 'Read-EvidenceBlob' }
        @{ Name = 'Get-EvidenceContainerList' }
        @{ Name = 'Get-EvidenceBlobList' }
        @{ Name = 'Get-EvidenceBlobState' }
    )
}

BeforeAll {
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot 'EvidenceBundle.Support.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'EvidenceStore.psm1'
    $script:GroupProductPath = @(
        (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib')
        (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score')
    )
    Import-Module $script:ModulePath

    function Get-StoreParameterDefault {
        [CmdletBinding()]
        param([Parameter(Mandatory)][System.Management.Automation.CommandInfo]$Command, [Parameter(Mandatory)][string]$Name)

        $ast = $Command.ScriptBlock.Ast
        $parameter = @($ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq $Name })
        if ($parameter.Count -ne 1 -or $null -eq $parameter[0].DefaultValue) { return 'none' }
        [string]$parameter[0].DefaultValue.Extent.Text
    }

    function Get-StoreParameterRange {
        [CmdletBinding()]
        param([Parameter(Mandatory)][System.Management.Automation.CommandInfo]$Command, [Parameter(Mandatory)][string]$Name)

        $parameter = $Command.Parameters[$Name]
        $attribute = @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] } | Select-Object -First 1)
        if ($attribute.Count -eq 0) { return 'none' }
        '{0}..{1}' -f $attribute[0].MinRange, $attribute[0].MaxRange
    }

    function Get-StoreSurfaceText {
        [CmdletBinding()]
        param([Parameter(Mandatory)][System.Management.Automation.CommandInfo]$Command)

        $common = @([System.Management.Automation.Cmdlet]::CommonParameters) + @([System.Management.Automation.Cmdlet]::OptionalCommonParameters)
        $line = [System.Collections.Generic.List[string]]::new()
        $line.Add('name=' + $Command.Name)
        $line.Add('shouldProcess=' + $Command.Parameters.ContainsKey('WhatIf'))
        $sets = [string[]]@($Command.ParameterSets | ForEach-Object { $_.Name })
        [array]::Sort($sets, [System.StringComparer]::Ordinal)
        foreach ($setName in $sets) {
            $set = @($Command.ParameterSets | Where-Object { $_.Name -ceq $setName })[0]
            $line.Add('set=' + $set.Name + ' default=' + $set.IsDefault)
            $parameters = @($set.Parameters | Where-Object { $_.Name -cnotin $common })
            $names = [string[]]@($parameters | ForEach-Object { $_.Name })
            [array]::Sort($names, [System.StringComparer]::Ordinal)
            foreach ($name in $names) {
                $entry = @($parameters | Where-Object { $_.Name -ceq $name })[0]
                $position = if ($entry.Position -lt 0) { '-' } else { [string]$entry.Position }
                $parameterText = '  {0}:{1}:mandatory={2}:default={3}:position={4}:pipeline={5}:range={6}' -f @(
                    $entry.Name
                    $entry.ParameterType.FullName
                    $entry.IsMandatory
                    (Get-StoreParameterDefault -Command $Command -Name $entry.Name)
                    $position
                    ($entry.ValueFromPipeline -or $entry.ValueFromPipelineByPropertyName)
                    (Get-StoreParameterRange -Command $Command -Name $entry.Name)
                )
                $line.Add($parameterText)
            }
        }
        $line -join "`n"
    }

    $script:PinnedSurface = @{
        'Write-EvidenceBlob' = @(
            'name=Write-EvidenceBlob'
            'shouldProcess=True'
            'set=Content default=False'
            '  Account:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Container:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Content:System.Object:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Metadata:System.Collections.Hashtable:mandatory=False:default=none:position=-:pipeline=False:range=none'
            '  Name:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            'set=Path default=True'
            '  Account:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Container:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Metadata:System.Collections.Hashtable:mandatory=False:default=none:position=-:pipeline=False:range=none'
            '  Name:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Path:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
        ) -join "`n"
        'Read-EvidenceBlob' = @(
            'name=Read-EvidenceBlob'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Account:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Container:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  MaxBytes:System.Int32:mandatory=False:default=1048576:position=-:pipeline=False:range=1..20971520'
            '  Name:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
        ) -join "`n"
        'Get-EvidenceContainerList' = @(
            'name=Get-EvidenceContainerList'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Account:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  First:System.Int32:mandatory=False:default=50:position=-:pipeline=False:range=1..250'
            '  Prefix:System.String:mandatory=False:default=none:position=-:pipeline=False:range=none'
        ) -join "`n"
        'Get-EvidenceBlobList' = @(
            'name=Get-EvidenceBlobList'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Account:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Container:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  First:System.Int32:mandatory=False:default=100:position=-:pipeline=False:range=1..500'
            '  Prefix:System.String:mandatory=False:default=none:position=-:pipeline=False:range=none'
        ) -join "`n"
        'Get-EvidenceBlobState' = @(
            'name=Get-EvidenceBlobState'
            'shouldProcess=False'
            'set=__AllParameterSets default=False'
            '  Account:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Container:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
            '  Name:System.String:mandatory=True:default=none:position=-:pipeline=False:range=none'
        ) -join "`n"
    }
}

AfterAll {
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'the pinned EvidenceStore export surface' {
    It 'exports exactly the five pinned functions and nothing else' {
        $module = Get-Module -Name EvidenceStore
        (@($module.ExportedFunctions.Keys | Sort-Object) -join ',') |
            Should -BeExactly 'Get-EvidenceBlobList,Get-EvidenceBlobState,Get-EvidenceContainerList,Read-EvidenceBlob,Write-EvidenceBlob'
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'matches the pinned surface of <Name>' -ForEach $script:PinnedFunction {
        $text = Get-StoreSurfaceText -Command (Get-Command -Name $Name -Module EvidenceStore)
        $text | Should -BeExactly $script:PinnedSurface[$Name]
    }

    It 'rejects an in-memory extra key, SAS, connection-string, auth-mode or overwrite parameter' -ForEach @(
        @{ Name = 'AccountKey'; Parameter = '[string]$AccountKey' }
        @{ Name = 'SasToken'; Parameter = '[string]$SasToken' }
        @{ Name = 'ConnectionString'; Parameter = '[string]$ConnectionString' }
        @{ Name = 'AuthMode'; Parameter = '[string]$AuthMode' }
        @{ Name = 'Overwrite'; Parameter = '[switch]$Overwrite' }
    ) {
        $code = "function Write-EvidenceBlob { [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName='Path', PositionalBinding=`$false)] param([Parameter(Mandatory)][string]`$Account,[Parameter(Mandatory)][string]`$Container,[Parameter(Mandatory)][string]`$Name,[Parameter(Mandatory,ParameterSetName='Path')][string]`$Path,[Parameter(Mandatory,ParameterSetName='Content')][object]`$Content,[hashtable]`$Metadata,$Parameter) }"
        $command = & ([scriptblock]::Create($code + '; Get-Command -Name Write-EvidenceBlob -CommandType Function'))
        (Get-StoreSurfaceText -Command $command) | Should -Not -BeExactly $script:PinnedSurface['Write-EvidenceBlob']
    }

    It 'rejects in-memory mutations of mandatory flags, parameter sets and defaults' -ForEach @(
        @{ Label = 'mandatory'; Code = 'function Read-EvidenceBlob { [CmdletBinding(PositionalBinding = $false)] param([string]$Account,[Parameter(Mandatory)][string]$Container,[Parameter(Mandatory)][string]$Name,[ValidateRange(1,20971520)][int]$MaxBytes=1048576) }' }
        @{ Label = 'parameter-set'; Code = 'function Write-EvidenceBlob { [CmdletBinding(SupportsShouldProcess,DefaultParameterSetName="Path",PositionalBinding=$false)] param([Parameter(Mandatory)][string]$Account,[Parameter(Mandatory)][string]$Container,[Parameter(Mandatory)][string]$Name,[Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)][object]$Content,[hashtable]$Metadata) }' }
        @{ Label = 'default'; Code = 'function Read-EvidenceBlob { [CmdletBinding(PositionalBinding=$false)] param([Parameter(Mandatory)][string]$Account,[Parameter(Mandatory)][string]$Container,[Parameter(Mandatory)][string]$Name,[ValidateRange(1,20971520)][int]$MaxBytes=999) }' }
    ) {
        $command = & ([scriptblock]::Create($Code + '; Get-Command -Name ' + $(if ($Code.StartsWith('function Write')) { 'Write-EvidenceBlob' } else { 'Read-EvidenceBlob' }) + ' -CommandType Function'))
        $expected = $(if ($command.Name -ceq 'Write-EvidenceBlob') { $script:PinnedSurface['Write-EvidenceBlob'] } else { $script:PinnedSurface['Read-EvidenceBlob'] })
        (Get-StoreSurfaceText -Command $command) | Should -Not -BeExactly $expected
    }
}

Describe 'the ownership and typed-error rules' {
    It 'defines every pinned typed error with the same public error name' -ForEach @(
        'EvidenceStoreArgumentInvalid'
        'EvidenceStoreAuthModeRefused'
        'EvidenceBlobNotFound'
        'EvidenceBlobTooLarge'
        'EvidenceStoreCallFailed'
    ) {
        ($_ -as [type]) | Should -Not -BeNullOrEmpty
    }

    It 'does not redefine the stage-module framework metadata functions' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
        @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in @('Assert-ContainerMetadataName', 'ConvertTo-ContainerMetadata') }, $true)).Count |
            Should -Be 0
    }

    It 'keeps az storage argument construction and blob flags out of every other the evidence group product file' {
        $violation = [System.Collections.Generic.List[string]]::new()
        foreach ($directory in $script:GroupProductPath) {
            foreach ($file in @(Get-ChildItem -LiteralPath $directory -File | Where-Object { $_.Extension -in @('.ps1', '.psm1') -and $_.FullName -cne $script:ModulePath })) {
                $text = [System.IO.File]::ReadAllText($file.FullName)
                if ($file.Name -match '^Evidence|^ReportSigner|^LedgerAnchor|^ComplianceMapping|^AuditorReport' -or $file.DirectoryName -match 'stage-modules[\\/]score$') {
                    foreach ($pattern in @('\baz\s+storage\b', '--account-key', '--sas-token', '--connection-string', '--blob-url', '--auth-mode')) {
                        if ([regex]::IsMatch($text, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
                            $violation.Add(($file.FullName.Substring($script:RepoRoot.Length + 1) + ': ' + $pattern))
                        }
                    }
                }
            }
        }
        $violation -join "`n" | Should -BeExactly ''
    }
}
