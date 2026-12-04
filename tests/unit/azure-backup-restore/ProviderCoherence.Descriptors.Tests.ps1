#Requires -Version 7.4
#Requires -Modules Pester

# The four descriptors of the Azure Backup restore providers, azure-backup-vm, azure-backup-disk, azure-backup-files and
# azure-backup-blob (src/manifests/catalog/stage-modules/restore/<id>.json).
# What it guards: each descriptor is valid against stage-module-descriptor.schema.json, sits in the folder of its stage and is named after its id, holds the fixed members (stage,
# class, maturity, tier, group, status, native, egress and billing, no GUID, ASCII, one kind of line end), names a partner capability that exists, points at its own script, carries the
# prerequisite backup-provider with the value azure-backup (without it and without implementation.script no manifest ever chooses it), declares the options that its provider reads one
# to one (the syntax tree of the option reader against options.schema.properties, a closed object, the defaults and the bounds that the provider applies), lists the checks of the provider as
# prerequisites and every other word that it can write as a reason (a word that is added to a script or removed from it fails here), names its roles in the shape that Get-RestoreRolePlan
# and Get-RestoreRoleDefinition read, is chosen by Resolve-RestorePlan for a manifest with backupProvider azure-backup (the VM provider by default, the named one when spec.restore.provider names
# it), requires no preview module and has its row in the Stage modules table of the catalog README. unverified: no provider was run against Azure; every value that rests on
# documentation is still documentation. Nothing here reaches Azure or the network; every test writes only under $TestDrive.

BeforeDiscovery {
    function ConvertTo-WordList { param([string]$Text) @($Text -split '\s+' | Where-Object { $_.Length -gt 0 }) }

    # The facts that the descriptors must hold, one table each. Option: the names that the provider reads (the option reader, the variable that it reads them from), the defaults that are
    # safe to pass explicitly (options.defaults), the defaults that only the schema names (index 0, sharedScope false: an explicit index is refused for a batch and sharedScope is private), and the
    # bounds. Check: the ids of the checks of the pre-flight (every one is a prerequisite id) and Reason: every other word that the provider, or the library that it calls, can write as a check
    # reason or a failure reason and that canonical-registry.json does not hold; the words of the stage-module framework core checks are the stage-module framework's and are not listed.
    $csr = 'subscription-unknown cross-tenant csr-snapshot-tier csr-tier-unknown csr-vault-disabled csr-vault-permanently-disabled csr-vault-state-unknown csr-ade csr-cmk csr-unmanaged-disk csr-fact-unknown'
    $judge = 'custom-role-missing custom-role-ambiguous role-definition-privileged role-definition-invalid'
    $network = 'vault-network-unreadable no-private-endpoint private-endpoint-not-approved private-dns-not-evaluated vault-not-found'
    # The words that are fixed for every descriptor (a row carries them: a variable of BeforeDiscovery is not there when a test runs).
    $fixed = @{ stage = 'restore'; class = 'restore-provider'; maturity = 'ga'; tier = 'P1'; group = 'azure-backup-restore'; status = 'in-development'; native = $true; verdictSource = 'control-plane'; weight = 0 }
    $script:Provider = @(
        @{
            Fixed = $fixed; Id = 'azure-backup-vm'; Script = 'azure-backup-vm.ps1'; AppliesTo = @('vm-disk'); Reader = 'Get-VmOption'; ReaderVariable = 'Options'; RoleConstant = 'Forge Backup VM Restore Target'
            Option = (ConvertTo-WordList 'diskEncryptionSetId index propagationBudgetSeconds recoveryPoint restoreIdentity scheduler sharedScope sourceVmId sourceVmIds stagingProfile subnetId timeoutMinutes vaultId vmCreation warmShell')
            Default = [ordered]@{ vmCreation = 'attach'; stagingProfile = 'closed'; restoreIdentity = 'auto'; timeoutMinutes = 360; propagationBudgetSeconds = 900; scheduler = 'Threads' }
            SchemaDefault = [ordered]@{ index = 0; sharedScope = $false }
            Enum = [ordered]@{ vmCreation = @('attach', 'backup-service'); stagingProfile = @('closed', 'shared-key'); restoreIdentity = @('auto', 'caller', 'vault-system-identity'); scheduler = @('Threads', 'InProcess') }
            Bound = [ordered]@{ timeoutMinutes = @(1, 1440); propagationBudgetSeconds = @(1, 3600); index = @(0, 499) }
            Check = (ConvertTo-WordList 'backup-provider retention role quota region target-group target-vnet key-access vault-identity staging-storage csr-constraint shell-incompatible')
            Reason = (ConvertTo-WordList ("vault-id-missing recovery-point-missing recovery-point-invalid recovery-point-not-of-vault recovery-point-of-another-vm recovery-point-not-found recovery-point-unusable no-recovery-point protected-item-not-found recovery-point-list-incomplete recovery-point-preference-invalid recovery-point-at-invalid retention-no-usable-copy retention-tier-gone $judge vm-size-unknown sku-unknown sku-restricted region-unknown region-mismatch target-group-unknown subnet-unresolved subnet-ambiguous target-vnet-unknown no-system-identity closed-needs-vault-identity twin-region-unknown $csr"))
            Role = @(
                @{ Kind = 'builtin'; Name = 'Backup Operator'; Scope = 'vault' }
                @{ Kind = 'builtin'; Name = 'Reader'; Scope = 'source' }
                @{ Kind = 'custom'; Name = 'Forge Backup VM Restore Target'; Scope = 'twin-rg' }
                @{ Kind = 'custom'; Name = 'Forge Backup VM Twin Writer'; Scope = 'twin-rg' }
            )
        }
        @{
            Fixed = $fixed; Id = 'azure-backup-disk'; Script = 'azure-backup-disk.ps1'; AppliesTo = @('vm-disk'); Reader = 'Get-DiskOption'; ReaderVariable = 'Options'; RoleConstant = 'Forge Backup Disk Restore Target'
            Option = (ConvertTo-WordList 'index propagationBudgetSeconds recoveryPoint sourceDiskId targetDiskName timeoutMinutes vaultId')
            Default = [ordered]@{ timeoutMinutes = 360; propagationBudgetSeconds = 900 }
            SchemaDefault = [ordered]@{ index = 0 }
            Enum = [ordered]@{}
            Bound = [ordered]@{ timeoutMinutes = @(1, 1440); propagationBudgetSeconds = @(1, 3600); index = @(0, 499) }
            Check = (ConvertTo-WordList 'backup-provider customer-config retention vault-identity region target-group key-access role private-endpoint private-dns csr-constraint')
            Reason = (ConvertTo-WordList ("vault-id-missing vault-id-invalid source-disk-id-invalid index-invalid target-disk-name-invalid timeout-minutes-invalid propagation-budget-invalid recovery-point-preference-invalid recovery-point-at-invalid recovery-point-not-of-vault instance-not-found instance-not-of-source-disk no-recovery-point recovery-point-not-restorable tier-not-supported protected-item-not-found protected-item-list-incomplete recovery-point-list-incomplete retention-no-usable-copy retention-tier-gone no-system-identity source-disk-not-found region-unknown region-mismatch target-group-unknown $judge $network $csr"))
            Role = @(
                @{ Kind = 'builtin'; Name = 'Backup Operator'; Scope = 'vault' }
                @{ Kind = 'builtin'; Name = 'Reader'; Scope = 'source' }
                @{ Kind = 'custom'; Name = 'Forge Backup Disk Restore Target'; Scope = 'twin-rg' }
                @{ Kind = 'custom'; Name = 'Forge Backup Disk Twin Writer'; Scope = 'twin-rg' }
            )
        }
        @{
            Fixed = $fixed; Id = 'azure-backup-files'; Script = 'azure-backup-files.ps1'; AppliesTo = @('files'); Reader = 'Get-FilesOption'; ReaderVariable = 'Options'; RoleConstant = ''
            Option = (ConvertTo-WordList 'index items recoveryPoint shareName sourceStorageAccountId stagingProfile timeoutMinutes vaultId')
            Default = [ordered]@{ stagingProfile = 'closed'; timeoutMinutes = 360 }
            SchemaDefault = [ordered]@{ index = 0 }
            Enum = [ordered]@{ stagingProfile = @('closed', 'shared-key') }
            Bound = [ordered]@{ timeoutMinutes = @(1, 1440); index = @(0, 499) }
            Check = (ConvertTo-WordList 'backup-provider customer-config retention region target-group role quota private-endpoint private-dns csr-constraint')
            Reason = (ConvertTo-WordList ("source-account-id-invalid share-name-invalid vault-id-missing vault-id-invalid index-invalid items-invalid items-too-many staging-profile-invalid timeout-minutes-invalid recovery-point-invalid recovery-point-preference-invalid recovery-point-at-invalid recovery-point-not-of-vault source-account-not-found vault-not-found item-not-found item-not-of-source-account item-not-of-share item-level-needs-snapshot-tier source-shared-key-off-for-vault-tier staging-storage no-recovery-point recovery-point-not-restorable tier-not-supported protected-item-not-found protected-item-list-incomplete recovery-point-list-incomplete retention-no-usable-copy retention-tier-gone vault-region-unknown region-unknown region-mismatch vault-unknown target-group-unknown restores-per-day job-list-unreadable $csr"))
            Role = @(
                @{ Kind = 'builtin'; Name = 'Backup Operator'; Scope = 'vault' }
                @{ Kind = 'builtin'; Name = 'Reader'; Scope = 'source' }
                @{ Kind = 'custom'; Name = 'Forge Backup Files Twin Writer'; Scope = 'twin-rg' }
            )
        }
        @{
            Fixed = $fixed; Id = 'azure-backup-blob'; Script = 'azure-backup-blob.ps1'; AppliesTo = @('files'); Reader = 'Get-BlobOptionSet'; ReaderVariable = 'Value'; RoleConstant = 'Forge Backup Blob Restore Target'
            Option = (ConvertTo-WordList 'containers index prefixes propagationBudgetSeconds recoveryPoint sourceStorageAccountId stagingProfile timeoutMinutes vaultId')
            Default = [ordered]@{ stagingProfile = 'closed'; timeoutMinutes = 360; propagationBudgetSeconds = 900 }
            SchemaDefault = [ordered]@{ index = 0 }
            Enum = [ordered]@{ stagingProfile = @('closed', 'shared-key') }
            Bound = [ordered]@{ propagationBudgetSeconds = @(1, 3600); index = @(0, 499) }
            Check = (ConvertTo-WordList 'backup-provider customer-config in-place-only retention vault-identity role private-endpoint private-dns region target-group csr-constraint timeout')
            Reason = (ConvertTo-WordList ("vault-id-missing vault-id-invalid source-account-id-missing source-account-id-invalid index-invalid containers-invalid container-name-invalid containers-limit prefixes-invalid prefix-invalid prefixes-limit staging-profile-invalid timeout-invalid budget-invalid recovery-point-preference-invalid recovery-point-at-invalid recovery-point-list-incomplete recovery-point-not-in-vault recovery-point-not-of-vault backup-instance-source-mismatch backup-instance-not-found backup-instance-ambiguous backup-instance-list-incomplete containers-required target-is-source system-identity-missing check-missing unspecified $judge $network no-recovery-point region-unknown region-mismatch target-group-unknown $csr"))
            Role = @(
                @{ Kind = 'builtin'; Name = 'Backup Operator'; Scope = 'vault' }
                @{ Kind = 'builtin'; Name = 'Reader'; Scope = 'source' }
                @{ Kind = 'custom'; Name = 'Forge Backup Blob Restore Target'; Scope = 'twin-rg' }
                @{ Kind = 'custom'; Name = 'Forge Backup Blob Twin Writer'; Scope = 'twin-rg' }
            )
        }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = Get-RestoreTestRepoRoot
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    $lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($name in @('ScanEngine.Common', 'RestoreProvider', 'RestorePreflight', 'RestoreRole')) { Import-Module (Join-Path $lib "$name.psm1") -ErrorAction Stop }
    $script:CatalogDir = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules'
    $script:RestoreDir = Join-Path $script:CatalogDir 'restore'
    $script:ProviderDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    $script:ProviderId = @('azure-backup-blob', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-vm')
    $script:ReadmeText = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir 'README.md'))

    function Get-DescriptorPath { param([Parameter(Mandatory)][string]$Id) Join-Path $script:RestoreDir "$Id.json" }

    function Read-Descriptor {
        param([Parameter(Mandatory)][string]$Id)
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-DescriptorPath -Id $Id)))
    }

    function Get-AllDescriptor { @($script:ProviderId | ForEach-Object { Read-Descriptor -Id $_ }) }

    # What is wrong with the line ends of a text: a file has one kind of line end (CRLF in a Windows working tree, LF in the index and on Linux) and no lone carriage return.
    function Get-LineEndProblem {
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        $crlf = [regex]::Matches($Text, "`r`n").Count
        $bareLf = [regex]::Matches($Text, "(?<!`r)`n").Count
        $bareCr = [regex]::Matches($Text, "`r(?!`n)").Count
        if ($crlf -gt 0 -and $bareLf -gt 0) { "mixes $crlf CRLF and $bareLf bare LF line ends" }
        if ($bareCr -gt 0) { "holds $bareCr lone carriage returns" }
    }

    function Get-ScriptAst {
        param([Parameter(Mandatory)][string]$Path)
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        if (@($errors).Count -gt 0) { throw "The script $Path does not parse." }
        $tree
    }

    # The names read with a literal key from one variable inside one function: $Variable['name'].
    function Get-LiteralKeyRead {
        param([Parameter(Mandatory)]$Ast, [Parameter(Mandatory)][string]$Function, [Parameter(Mandatory)][string]$Variable)
        $definition = @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and [string]::Equals($node.Name, $Function, [System.StringComparison]::Ordinal) }, $true))
        if ($definition.Count -ne 1) { throw "The script defines $($definition.Count) functions named $Function." }
        $name = [System.Collections.Generic.List[string]]::new()
        foreach ($node in $definition[0].FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.IndexExpressionAst] }, $true)) {
            if ($node.Target -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
            if (-not [string]::Equals($node.Target.VariablePath.UserPath, $Variable, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            if ($node.Index -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { throw "A read of $Variable in $Function has a key that is not a literal." }
            $name.Add($node.Index.Value)
        }
        @($name | Sort-Object -Unique -CaseSensitive)
    }

    function Get-StringConstantOf {
        param([Parameter(Mandatory)]$Ast)
        @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
    }

    # A profile row as Resolve-RestorePlan reads it, from a descriptor's defaults for one CELL type, with the enabled flag as asked.
    function New-ProfileRow {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory and changes no state.')]
        param([Parameter(Mandatory)]$Descriptor, [string]$CellType = 'recovery-twin-ephemeral', [AllowNull()][object]$Enabled = $null)
        $default = $Descriptor.defaults.byCellType.$CellType
        [pscustomobject]@{ id = [string]$Descriptor.id; stage = 'restore'; enabled = $(if ($null -ne $Enabled) { [bool]$Enabled } else { [bool]$default.enabled }); mode = [string]$default.mode; required = [bool]$default.required; options = @{}; source = 'default'; reason = $null }
    }

    function New-ManifestFor {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory and changes no state.')]
        param([string]$Named = '')
        $restore = $(if ($Named.Length -gt 0) { @{ provider = $Named } } else { @{} })
        [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]@{ backupProvider = 'azure-backup' }; restore = [pscustomobject]$restore } }
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the four descriptors of the Azure Backup restore providers' {

    It 'ships <Id> as a file of the restore folder, named after its id, in ASCII with one kind of line end, with no GUID in it' -ForEach $script:Provider {
        $path = Get-DescriptorPath -Id $Id
        Test-Path -LiteralPath $path | Should -BeTrue
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
        [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse
        @(Get-LineEndProblem -Text $text) | Should -BeNullOrEmpty -Because 'one kind of line end: CRLF in a Windows working tree, LF on Linux'
        [regex]::IsMatch($text, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | Should -BeFalse
        (Get-Item -LiteralPath $path).Directory.Name | Should -BeExactly 'restore'
        (Read-Descriptor -Id $Id).id | Should -BeExactly $Id
    }

    It 'finds a text that mixes line ends or holds a lone carriage return, and accepts LF only, CRLF only and nothing (the proof of the rule on made-up text)' {
        @(Get-LineEndProblem -Text "a`nb`n") | Should -BeNullOrEmpty
        @(Get-LineEndProblem -Text "a`r`nb`r`n") | Should -BeNullOrEmpty
        @(Get-LineEndProblem -Text '') | Should -BeNullOrEmpty
        (@(Get-LineEndProblem -Text "a`r`nb`n") -join ' | ') | Should -BeLike '*mixes 1 CRLF and 1 bare LF*'
        (@(Get-LineEndProblem -Text "a`nb`r`nc`n") -join ' | ') | Should -BeLike '*mixes 1 CRLF and 2 bare LF*'
        (@(Get-LineEndProblem -Text "a`rb`n") -join ' | ') | Should -BeLike '*holds 1 lone carriage returns*'
    }

    It 'validates <Id> against stage-module-descriptor.schema.json (a 5-second regex timeout of Test-Json that fails only under load is the machine)' -ForEach $script:Provider {
        $text = [System.IO.File]::ReadAllText((Get-DescriptorPath -Id $Id))
        Test-Json -Json $text -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeTrue
    }

    It 'holds the fixed members for <Id>: stage, class, maturity, tier, group, status, native, weight, verdict source, appliesTo and the docs' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        foreach ($name in $Fixed.Keys) { $descriptor.$name | Should -BeExactly $Fixed[$name] -Because "member $name" }
        @($descriptor.appliesTo) | Should -Be $AppliesTo
        @($descriptor.docs) | Should -Be @('S04', 'S05')
        @($descriptor.retires).Count | Should -Be 0
        $descriptor.PSObject.Properties.Name | Should -Not -Contain 'parity'
    }

    It 'sets egress to the empty list and billing.model to none with the cost of the customer in the notes for <Id>' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        @($descriptor.egress).Count | Should -Be 0
        $descriptor.billing.model | Should -BeExactly 'none'
        $descriptor.billing.notes | Should -Match 'storage'
        $descriptor.billing.notes | Should -Match 'protected'
    }

    It 'names a partner capability that exists as what <Id> replaces' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        if (-not (Test-Path -LiteralPath (Join-Path $script:CatalogDir '..' 'partner-capabilities.json'))) {
            Set-ItResult -Skipped -Because 'the catalog of partner capabilities is not part of this repository'
            return
        }
        $capabilities = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogDir '..' 'partner-capabilities.json')))
        @($capabilities.partnerCapabilities | ForEach-Object { $_.id }) | Should -Contain $descriptor.replaces
    }

    It 'points <Id> at its own provider script, which exists, and carries the prerequisite backup-provider with the value azure-backup, so that a manifest can choose it' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        $descriptor.implementation.script | Should -BeExactly $Script
        Test-Path -LiteralPath (Join-Path $script:ProviderDir $Script) | Should -BeTrue
        $row = @($descriptor.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })
        $row.Count | Should -Be 1
        $row[0].kind | Should -BeExactly 'customer-config'
        @($row[0].values) | Should -Be @('azure-backup')
    }

    It 'enables only the VM provider by default, in the three recovery CELL types and forensic as the synthetic provider of the stage-module framework does, and none of the others in any CELL type' {
        $cell = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
        $vm = Read-Descriptor -Id 'azure-backup-vm'
        @($cell | Where-Object { $vm.defaults.byCellType.$_.enabled -eq $true }) | Should -Be @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic')
        foreach ($id in @('azure-backup-blob', 'azure-backup-disk', 'azure-backup-files')) {
            $descriptor = Read-Descriptor -Id $id
            foreach ($name in $cell) {
                $descriptor.defaults.byCellType.$name.enabled | Should -BeFalse -Because "$id is a provider of the fixtures only until a live restore of its kind has been seen (a live validation enables a descriptor)"
                $descriptor.defaults.byCellType.$name.required | Should -BeFalse
            }
        }
    }

    It 'requires no module that is a preview: no descriptor of the restore folder is maturity preview with a CELL type that requires it' {
        $problem = foreach ($file in @(Get-ChildItem -LiteralPath $script:RestoreDir -Filter '*.json' -File)) {
            $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.FullName))
            if ($descriptor.maturity -cne 'preview') { continue }
            foreach ($cell in $descriptor.defaults.byCellType.PSObject.Properties) { if ($cell.Value.required -eq $true) { "$($descriptor.id) requires itself in $($cell.Name)" } }
        }
        @($problem).Count | Should -Be 0 -Because (@($problem) -join '; ')
        foreach ($id in $script:ProviderId) { (Read-Descriptor -Id $id).maturity | Should -BeExactly 'ga' }
    }
}

Describe 'the options of the descriptors, one to one with what the providers read' {

    It 'declares for <Id> exactly the options that the provider reads with a literal key in <Reader>' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        $read = @(Get-LiteralKeyRead -Ast (Get-ScriptAst -Path (Join-Path $script:ProviderDir $Script)) -Function $Reader -Variable $ReaderVariable)
        $read | Should -Be @($Option | Sort-Object -CaseSensitive) -Because 'the option names that the table of this test holds and the provider reads'
        @($descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object -CaseSensitive) | Should -Be $read
    }

    It 'closes the options of <Id> to the declared names and has no required member (a missing option is a check of the provider, never a refusal of the schema)' -ForEach $script:Provider {
        $schema = (Read-Descriptor -Id $Id).options.schema
        $schema.type | Should -BeExactly 'object'
        $schema.additionalProperties | Should -BeFalse
        $schema.PSObject.Properties.Name | Should -Not -Contain 'required'
    }

    It 'keeps the defaults that <Id> applies in options.defaults, and only those that are safe to pass explicitly' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        $defaults = $descriptor.options.defaults
        @($defaults.PSObject.Properties.Name | Sort-Object -CaseSensitive) | Should -Be @($Default.Keys | Sort-Object -CaseSensitive)
        foreach ($name in $Default.Keys) { $defaults.$name | Should -BeExactly $Default[$name] -Because "default of $name" }
        # the provider holds each default as a constant: the number or the word is in its text
        $constant = Get-StringConstantOf -Ast (Get-ScriptAst -Path (Join-Path $script:ProviderDir $Script))
        $text = [System.IO.File]::ReadAllText((Join-Path $script:ProviderDir $Script))
        foreach ($name in $Default.Keys) {
            $value = $Default[$name]
            if ($value -is [string]) { $constant | Should -Contain $value -Because "the provider writes the default $value of $name" }
            else { $text | Should -Match ('(?<![0-9])' + [regex]::Escape([string]$value) + '(?![0-9])') -Because "the provider writes the default $value of $name" }
        }
        foreach ($name in $SchemaDefault.Keys) { $descriptor.options.schema.properties.$name.default | Should -BeExactly $SchemaDefault[$name] -Because "the schema names the default of $name" }
    }

    It 'bounds the options of <Id> as its provider does: the integers by minimum and maximum, the words by enum' -ForEach $script:Provider {
        $properties = (Read-Descriptor -Id $Id).options.schema.properties
        foreach ($name in $Bound.Keys) {
            $property = $properties.$name
            $property.type | Should -BeIn @('integer', 'number')
            $property.minimum | Should -Be $Bound[$name][0] -Because "minimum of $name"
            $property.maximum | Should -Be $Bound[$name][1] -Because "maximum of $name"
        }
        foreach ($name in $Enum.Keys) { @($properties.$name.enum) | Should -Be $Enum[$name] -Because "the words of $name" }
    }

    It 'bounds the lists that the providers take: sourceVmIds 1 to 100 and distinct, containers 100 and prefixes 5, and the timeout of Blob up to 10080 minutes' {
        $ids = (Read-Descriptor -Id 'azure-backup-vm').options.schema.properties.sourceVmIds
        $ids.type | Should -BeExactly 'array'
        $ids.minItems | Should -Be 1
        $ids.maxItems | Should -Be 100
        $ids.uniqueItems | Should -BeTrue
        $items = (Read-Descriptor -Id 'azure-backup-files').options.schema.properties.items
        $items.type | Should -BeExactly 'array'
        $items.maxItems | Should -Be 99
        $blob = (Read-Descriptor -Id 'azure-backup-blob').options.schema.properties
        $blob.containers.maxItems | Should -Be 100
        $blob.prefixes.maxItems | Should -Be 5
        $blob.timeoutMinutes.exclusiveMinimum | Should -Be 0
        $blob.timeoutMinutes.maximum | Should -Be 10080
    }

    It 'declares recoveryPoint as an object with id, selection, tierPreference and at in <Id>, with the words of spec.restore.recoveryPoint, and nothing else' -ForEach $script:Provider {
        $point = (Read-Descriptor -Id $Id).options.schema.properties.recoveryPoint
        $point.type | Should -BeExactly 'object'
        $point.additionalProperties | Should -BeFalse
        @($point.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('at', 'id', 'selection', 'tierPreference')
        @($point.properties.selection.enum) | Should -Be @('latest', 'at')
        @($point.properties.tierPreference.enum) | Should -Be @('snapshot', 'vault', 'any')
    }

    It 'declares sharedScope as the private signal of a batch, and scheduler, warmShell and sourceVmIds as public options of the VM provider' {
        $properties = (Read-Descriptor -Id 'azure-backup-vm').options.schema.properties
        $properties.sharedScope.type | Should -BeExactly 'boolean'
        $properties.sharedScope.description | Should -Match '^PRIVATE'
        foreach ($name in @('scheduler', 'warmShell', 'sourceVmIds', 'sourceVmId', 'vaultId', 'recoveryPoint', 'index')) { $properties.$name.description | Should -Not -Match '^PRIVATE' -Because "$name is public" }
        @($properties.warmShell.properties.mode.enum) | Should -Be @('off', 'prefer', 'require')
        $properties.warmShell.additionalProperties | Should -BeFalse
        @($properties.warmShell.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('mode', 'stopBeforeSwap', 'vmId')
        $properties.scheduler.description | Should -Match 'one after the other' -Because 'the fallback InProcess runs the items one after the other, and the descriptor says so'
    }
}

Describe 'the prerequisites and the reasons of the descriptors' {

    It 'lists as prerequisites of <Id> every check of its pre-flight and backup-provider, each with a kind and a description' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        @($descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Be $Check
        foreach ($prerequisite in @($descriptor.prerequisites)) {
            $prerequisite.kind | Should -BeIn @('defender-plan', 'policy', 'rbac', 'region', 'license', 'customer-config', 'network', 'quota', 'tool')
            $prerequisite.description.Length | Should -BeGreaterThan 20
        }
    }

    It 'lists in reasons[] of <Id> every other word that the provider can write as a reason and that the canonical registry does not hold, and none of the canonical ones or of the prerequisite ids' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogDir 'canonical-registry.json')))
        @($descriptor.reasons | Sort-Object -CaseSensitive) | Should -Be @($Reason | Sort-Object -CaseSensitive)
        @($descriptor.reasons).Count | Should -BeLessOrEqual 64
        foreach ($word in @($descriptor.reasons)) {
            @($registry.unavailableReasons) | Should -Not -Contain $word -Because "$word is canonical and is not repeated"
            @($descriptor.prerequisites | ForEach-Object { $_.id }) | Should -Not -Contain $word
        }
    }

    It 'holds each word of the table of <Id> as a string constant of its script or of the libraries that it calls, so that a word that is removed fails here' -ForEach $script:Provider {
        $constant = foreach ($path in @((Join-Path $script:ProviderDir $Script), (Join-Path $script:ProviderDir '..' '..' 'lib' 'AzureBackupRest.psm1'), (Join-Path $script:ProviderDir '..' '..' 'lib' 'AzureBackupRecoveryPoint.psm1'))) { Get-StringConstantOf -Ast (Get-ScriptAst -Path $path) }
        foreach ($word in @($Reason)) { @($constant) | Should -Contain $word -Because "the provider or its libraries write $word" }
    }

    It 'finds no string constant in the script of <Id> that looks like a reason and is in none of its tables: a word that is added fails here until it is listed' -ForEach $script:Provider {
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:CatalogDir 'canonical-registry.json')))
        $known = @($Reason) + @($Check) + @($registry.unavailableReasons)
        # words of the script that are not reasons: option words, the kinds and the shapes of the refs, the ids of the findings, the ids of the providers and the api-version key
        $notReason = @('api-version', 'azure-backup', 'azure-backup-vm', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-blob', 'backup-service', 'blob-container', 'file-share', 'network-interface', 'restore-staging', 'restored-disk-set', 'shared-key', 'storage-account', 'snapshot-first', 'subnet-unresolved', 'vault-only', 'vault-system-identity', 'vm-disk',
            'backup-job-running', 'cleanup-failed', 'completed-with-warnings', 'disk-lun-order-assumed', 'restore-batch-report', 'restore-item-failed', 'restore-job-ambiguous', 'trigger-response-lost', 'restore-completed-with-warnings', 'blob-operational-range', 'blob-restore-warnings', 'blob-target-account-left')
        $found = @(Get-StringConstantOf -Ast (Get-ScriptAst -Path (Join-Path $script:ProviderDir $Script)) | Where-Object { $_ -cmatch '\A[a-z][a-z0-9]*(-[a-z0-9]+)+\z' } | Sort-Object -Unique -CaseSensitive)
        @($found | Where-Object { $known -cnotcontains $_ -and $notReason -cnotcontains $_ }) | Should -Be @()
    }
}

Describe 'the roles of the descriptors, in the shape that Get-RestoreRolePlan and Get-RestoreRoleDefinition read' {

    It 'names the roles of <Id> as the table says, each with a reason, and custom roles with explicit actions and no star' -ForEach $script:Provider {
        $descriptor = Read-Descriptor -Id $Id
        @($descriptor.identityRoles | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.name, $_.scope }) | Should -Be @($Role | ForEach-Object { '{0}|{1}|{2}' -f $_.Kind, $_.Name, $_.Scope })
        foreach ($entry in @($descriptor.identityRoles)) {
            $entry.reason.Length | Should -BeGreaterThan 20
            if ($entry.kind -ceq 'custom') {
                @($entry.actions).Count | Should -BeGreaterThan 0
                @($entry.actions | Where-Object { $_ -match '\*' }).Count | Should -Be 0
                @($entry.actions | Where-Object { $_ -match '^Microsoft\.Authorization/' -and $_ -cnotmatch '/read$' }).Count | Should -Be 0
                @($entry.actions | Select-Object -Unique).Count | Should -Be @($entry.actions).Count
            }
            else { $entry.PSObject.Properties.Name | Should -Not -Contain 'actions' }
        }
    }

    It 'has the provider read its custom role by the name that the descriptor gives it: <RoleConstant>' -ForEach @($script:Provider | Where-Object { $_.RoleConstant.Length -gt 0 }) {
        $descriptor = Read-Descriptor -Id $Id
        @($descriptor.identityRoles | Where-Object { $_.name -ceq $RoleConstant }).Count | Should -Be 1
        Get-StringConstantOf -Ast (Get-ScriptAst -Path (Join-Path $script:ProviderDir $Script)) | Should -Contain $RoleConstant
    }

    It 'gives the Files provider no custom role of a vault identity and never has it call the role helper (it assigns nothing)' {
        $files = Read-Descriptor -Id 'azure-backup-files'
        @($files.identityRoles | Where-Object { $_.name -clike '*Restore Target' }).Count | Should -Be 0
        (Get-ScriptAst -Path (Join-Path $script:ProviderDir 'azure-backup-files.ps1')).FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-WithRestoreRole' }, $true).Count | Should -Be 0
    }

    It 'is accepted by Get-RestoreRolePlan for the four providers together, as standing roles at the vault and at the source and run roles at the twin group, with the five privileged names nowhere' {
        $plan = @(Get-RestoreRolePlan -Descriptor (Get-AllDescriptor) -EnabledProviderId $script:ProviderId)
        $plan.Count | Should -BeGreaterThan 0
        @($plan | Where-Object { $_.Scope -ceq 'twin-rg' } | ForEach-Object { $_.Lifetime } | Sort-Object -Unique) | Should -Be @('run')
        @($plan | Where-Object { $_.Scope -cne 'twin-rg' } | ForEach-Object { $_.Lifetime } | Sort-Object -Unique) | Should -Be @('standing')
        $backupOperator = @($plan | Where-Object { $_.Role -ceq 'Backup Operator' -and $_.Scope -ceq 'vault' })
        $backupOperator.Count | Should -Be 1
        @($backupOperator[0].ProviderId) | Should -Be $script:ProviderId
        foreach ($privileged in @('Owner', 'Contributor', 'User Access Administrator', 'Role Based Access Control Administrator', 'Security Admin')) { @($plan | Where-Object { $_.Role -ceq $privileged }).Count | Should -Be 0 }
    }

    It 'builds one custom role definition for each custom role of the four providers, assignable at the subscription of the twin only, with explicit actions' -ForEach @(@{ Table = $script:Provider }) {
        $definition = @(Get-RestoreRoleDefinition -Descriptor (Get-AllDescriptor) -EnabledProviderId $script:ProviderId -SubscriptionId '00000000-0000-0000-0000-000000000003')
        $expected = @($Table | ForEach-Object { $_.Role } | Where-Object { $_.Kind -ceq 'custom' } | ForEach-Object { $_.Name } | Sort-Object -CaseSensitive)
        @($definition | ForEach-Object { $_.Name }) | Should -Be $expected
        foreach ($one in $definition) {
            @($one.AssignableScopes) | Should -Be @('/subscriptions/00000000-0000-0000-0000-000000000003')
            @($one.Actions | Where-Object { $_ -match '\*' }).Count | Should -Be 0
            @($one.DataActions).Count | Should -Be 0
        }
    }
}

Describe 'the choice among the providers (Resolve-RestorePlan over the real descriptors)' {

    It 'chooses the VM provider for a manifest with backupProvider azure-backup in each CELL type that enables it, and no provider where none is enabled' {
        $descriptor = Get-AllDescriptor
        foreach ($cell in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic')) {
            $row = @($descriptor | ForEach-Object { New-ProfileRow -Descriptor $_ -CellType $cell })
            $plan = Resolve-RestorePlan -Manifest (New-ManifestFor) -Profile $row -Descriptor $descriptor
            $plan.chosen | Should -BeExactly 'azure-backup-vm' -Because $cell
            @($plan.skipped | ForEach-Object { $_.reason } | Sort-Object -Unique) | Should -Be @('disabled')
        }
        $analytics = @($descriptor | ForEach-Object { New-ProfileRow -Descriptor $_ -CellType 'analytics' })
        (Resolve-RestorePlan -Manifest (New-ManifestFor) -Profile $analytics -Descriptor $descriptor).chosen | Should -BeNullOrEmpty
    }

    It 'chooses the provider that spec.restore.provider names when all four are enabled, and azure-backup-blob by the ordinal id when none is named (why the other three are off by default)' {
        $descriptor = Get-AllDescriptor
        $row = @($descriptor | ForEach-Object { New-ProfileRow -Descriptor $_ -Enabled $true })
        foreach ($id in $script:ProviderId) { (Resolve-RestorePlan -Manifest (New-ManifestFor -Named $id) -Profile $row -Descriptor $descriptor).chosen | Should -BeExactly $id }
        (Resolve-RestorePlan -Manifest (New-ManifestFor) -Profile $row -Descriptor $descriptor).chosen | Should -BeExactly 'azure-backup-blob'
    }

    It 'skips a descriptor with no backup-provider prerequisite as not-applicable and one with no implementation as not-implemented' {
        $vm = Read-Descriptor -Id 'azure-backup-vm'
        $row = @(New-ProfileRow -Descriptor $vm -Enabled $true)
        $noPrerequisite = $vm.PSObject.Copy()
        $noPrerequisite.prerequisites = @($vm.prerequisites | Where-Object { $_.id -cne 'backup-provider' })
        (Resolve-RestorePlan -Manifest (New-ManifestFor) -Profile $row -Descriptor @($noPrerequisite)).skipped[0].reason | Should -BeExactly 'not-applicable'
        $noScript = $vm.PSObject.Copy()
        $noScript.PSObject.Properties.Remove('implementation')
        (Resolve-RestorePlan -Manifest (New-ManifestFor) -Profile $row -Descriptor @($noScript)).skipped[0].reason | Should -BeExactly 'not-implemented'
    }
}

Describe 'the Stage modules table of the catalog README' {

    It 'has the row of <Id>: restore, the id, restore-provider, ga and the azure-backup-restore group' -ForEach $script:Provider {
        if ($script:ReadmeText -notmatch '(?m)^\| restore \|') {
            Set-ItResult -Skipped -Because 'the catalog README of this repository has no table of the stage modules'
            return
        }
        $row = "| restore | $Id | restore-provider | ga | azure-backup-restore |"
        @($script:ReadmeText -split "`r?`n" | Where-Object { $_ -ceq $row }).Count | Should -Be 1
    }
}
