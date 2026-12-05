#Requires -Version 7.4
#Requires -Modules Pester

# spec.source.backupProvider has the four values of the built-in backups of the Azure data services besides the nine values of the Azure services and the open-source tools:
# azure-sql (Azure SQL Database and SQL Managed Instance: the automated backups and the long-term retention), azure-cosmos-db (continuous backup), azure-postgresql and azure-mysql (the
# built-in backups of the flexible servers). Test-ManifestExtension (ManifestExtension.psm1) and the schema (manifest-extension.schema.json, $defs.backupProvider) accept each of the four,
# accept the nine others and the partner ids, and refuse an unknown value and a misspelled one (the compare is exact: the letter case, a space, a line feed, a zero-width space and a soft
# hyphen are part of the value). Nothing here reaches Azure or the network.

BeforeDiscovery {
    $script:NewValueCase = @(
        @{ Value = 'azure-sql' }
        @{ Value = 'azure-cosmos-db' }
        @{ Value = 'azure-postgresql' }
        @{ Value = 'azure-mysql' }
    )
    $script:OldValueCase = @(
        @{ Value = 'azure-backup' }, @{ Value = 'azure-site-recovery' }, @{ Value = 'mars' }, @{ Value = 'mabs' }, @{ Value = 'restic' }, @{ Value = 'kopia' }, @{ Value = 'velero' }
        @{ Value = 'pgbackrest' }, @{ Value = 'walg' }, @{ Value = 'partner:contoso-backup' }, @{ Value = 'partner:ab' }
    )
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    $script:RefusedCase = @(
        @{ Label = 'a name that is not a value: azure-sql-database'; Text = 'azure-sql-database' }
        @{ Label = 'a name that is not a value: azure-cosmosdb'; Text = 'azure-cosmosdb' }
        @{ Label = 'a name that is not a value: azure-cosmos'; Text = 'azure-cosmos' }
        @{ Label = 'a name that is not a value: azure-postgres'; Text = 'azure-postgres' }
        @{ Label = 'a name that is not a value: azure-mysql-flexible'; Text = 'azure-mysql-flexible' }
        @{ Label = 'a name that is not a value: azure-redis'; Text = 'azure-redis' }
        @{ Label = 'a name that is not a value: azure-sqlserver'; Text = 'azure-sqlserver' }
        @{ Label = 'a name that is not a value: azure'; Text = 'azure' }
        @{ Label = 'a name that is not a value: sql'; Text = 'sql' }
        @{ Label = 'a name that is not a value: tape-library'; Text = 'tape-library' }
        @{ Label = 'azure-sql in capitals'; Text = 'AZURE-SQL' }
        @{ Label = 'azure-sql with a capital first letter of each word'; Text = 'Azure-Sql' }
        @{ Label = 'azure-sql with a capital in the middle'; Text = 'azure-Sql' }
        @{ Label = 'azure-sql with an underscore'; Text = 'azure_sql' }
        @{ Label = 'azure-cosmos-db with capitals'; Text = 'Azure-Cosmos-Db' }
        @{ Label = 'azure-cosmos-db with a capital at the end'; Text = 'azure-cosmos-DB' }
        @{ Label = 'azure-postgresql in capitals'; Text = 'AZURE-POSTGRESQL' }
        @{ Label = 'azure-postgresql spelled as the product'; Text = 'azure-PostgreSQL' }
        @{ Label = 'azure-mysql spelled as the product'; Text = 'azure-MySQL' }
        @{ Label = 'azure-mysql in capitals'; Text = 'AZURE-MYSQL' }
        @{ Label = 'azure-sql with a space at the end'; Text = 'azure-sql ' }
        @{ Label = 'azure-sql with a space at the start'; Text = ' azure-sql' }
        @{ Label = 'azure-sql with a line feed at the end'; Text = "azure-sql`n" }
        @{ Label = 'azure-sql with a zero-width space at the end'; Text = ('azure-sql' + $zeroWidth) }
        @{ Label = 'azure-mysql with a zero-width space inside'; Text = ('azure-' + $zeroWidth + 'mysql') }
        @{ Label = 'azure-cosmos-db with a soft hyphen inside'; Text = ('azure-cosmos' + $softHyphen + '-db') }
        @{ Label = 'azure-postgresql with a soft hyphen inside'; Text = ('azure-post' + $softHyphen + 'gresql') }
        @{ Label = 'the empty text'; Text = '' }
        @{ Label = 'a partner id that is not lower case'; Text = 'partner:Azure-Sql' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleState = Get-DataRestoreModuleState
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ManifestExtension.psm1'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'manifest-extension.schema.json'))
    Import-Module $script:ModulePath -ErrorAction Stop

    # The manifest that carries one value as spec.source.backupProvider, as JSON text (so that the schema and the validator read the same document).
    function Get-SourceJson {
        [CmdletBinding()]
        [OutputType([string])]
        param([AllowNull()][string]$Value)

        '{"spec":{"source":{"backupProvider":' + (ConvertTo-Json -InputObject $Value -Compress) + '}}}'
    }

    # Test-Json takes the schema as TEXT: a path, or text that it cannot read, makes it say true for every instance.
    function Test-SchemaAcceptance {
        [CmdletBinding()]
        [OutputType([bool])]
        param([Parameter(Mandatory)][string]$Json)

        [bool]($Json | Test-Json -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }

    function Test-SameText {
        [CmdletBinding()]
        [OutputType([bool])]
        param([AllowNull()][string]$Actual, [AllowNull()][string]$Expected)

        [string]::Equals($Actual, $Expected, [System.StringComparison]::Ordinal)
    }

}

AfterAll {
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'the four data-service values of backupProvider are accepted' {

    It 'accepts <Value> in the schema' -ForEach $script:NewValueCase {
        Test-SchemaAcceptance -Json (Get-SourceJson -Value $Value) | Should -BeTrue
    }

    It 'accepts <Value> in Test-ManifestExtension with no error and no warning' -ForEach $script:NewValueCase {
        $result = Test-ManifestExtension -Manifest (ConvertFrom-Json -InputObject (Get-SourceJson -Value $Value))
        $result.valid | Should -BeTrue -Because ($result.errors -join '; ')
        @($result.errors).Count | Should -Be 0
        @($result.warnings).Count | Should -Be 0
    }

    It 'accepts <Value> in a manifest that also names a restore provider and options, as a CELL manifest does' -ForEach $script:NewValueCase {
        $manifest = ConvertFrom-Json -InputObject ('{"spec":{"source":{"production":"prod-example-rg","backupProvider":"' + $Value + '"},"restore":{"provider":"azure-sql-restore","options":{"sourceResourceId":"x"}}}}')
        (Test-ManifestExtension -Manifest $manifest).valid | Should -BeTrue
    }
}

Describe 'the nine other values and the partner ids are accepted too, and the module and the schema list the same values' {

    It 'accepts <Value> in the schema and in Test-ManifestExtension with no warning' -ForEach $script:OldValueCase {
        Test-SchemaAcceptance -Json (Get-SourceJson -Value $Value) | Should -BeTrue
        $result = Test-ManifestExtension -Manifest (ConvertFrom-Json -InputObject (Get-SourceJson -Value $Value))
        $result.valid | Should -BeTrue -Because ($result.errors -join '; ')
        @($result.warnings).Count | Should -Be 0
    }

    It 'lists the nine values of the Azure services and the open-source tools in their order and the four data-service values after them, in the module and in the schema, so that the two lists are equal' {
        $rule = & (Get-Module ManifestExtension) { $script:ExtensionRule }
        $schema = ConvertFrom-Json -InputObject $script:SchemaText -AsHashtable -Depth 50
        $enum = @($schema['$defs']['backupProvider']['anyOf'][0]['enum'])
        $expected = @('azure-backup', 'azure-site-recovery', 'mars', 'mabs', 'restic', 'kopia', 'velero', 'pgbackrest', 'walg', 'azure-sql', 'azure-cosmos-db', 'azure-postgresql', 'azure-mysql')
        Test-SameText -Actual (@($rule.BackupProviders) -join '|') -Expected ($expected -join '|') | Should -BeTrue -Because (@($rule.BackupProviders) -join '|')
        Test-SameText -Actual ($enum -join '|') -Expected ($expected -join '|') | Should -BeTrue -Because ($enum -join '|')
    }

    It 'names the four data-service values in the description of the schema definition and in the message of the validator' {
        $schema = ConvertFrom-Json -InputObject $script:SchemaText -AsHashtable -Depth 50
        $description = [string]$schema['$defs']['backupProvider']['description']
        $message = [string]@((Test-ManifestExtension -Manifest (ConvertFrom-Json -InputObject (Get-SourceJson -Value 'tape-library'))).errors)[0]
        foreach ($value in @('azure-sql', 'azure-cosmos-db', 'azure-postgresql', 'azure-mysql')) {
            $description.Contains($value, [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the description names $value"
            $message.Contains($value, [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the message names $value"
        }
    }
}

Describe 'an unknown value and a misspelled one are refused, exactly' {

    It 'refuses <Label> in the schema' -ForEach $script:RefusedCase {
        Test-SchemaAcceptance -Json (Get-SourceJson -Value $Text) | Should -BeFalse
    }

    It 'refuses <Label> in Test-ManifestExtension with the one error that names the member' -ForEach $script:RefusedCase {
        $result = Test-ManifestExtension -Manifest (ConvertFrom-Json -InputObject (Get-SourceJson -Value $Text))
        $result.valid | Should -BeFalse
        @($result.errors).Count | Should -Be 1
        ([string]@($result.errors)[0]).StartsWith('spec.source.backupProvider must be one of ', [System.StringComparison]::Ordinal) | Should -BeTrue -Because ([string]@($result.errors)[0])
    }

    It 'refuses a value that is not a text: a number, a list, an object, true and null' -ForEach @(
        @{ Json = '{"spec":{"source":{"backupProvider":5}}}' }
        @{ Json = '{"spec":{"source":{"backupProvider":["azure-sql"]}}}' }
        @{ Json = '{"spec":{"source":{"backupProvider":{"id":"azure-sql"}}}}' }
        @{ Json = '{"spec":{"source":{"backupProvider":true}}}' }
        @{ Json = '{"spec":{"source":{"backupProvider":null}}}' }
    ) {
        Test-SchemaAcceptance -Json $Json | Should -BeFalse
        (Test-ManifestExtension -Manifest (ConvertFrom-Json -InputObject $Json)).valid | Should -BeFalse
    }
}
