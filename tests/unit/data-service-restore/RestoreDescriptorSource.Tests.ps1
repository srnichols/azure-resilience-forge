#Requires -Version 7.4
#Requires -Modules Pester

# Resolve-RestorePlan skips a restore row as not-applicable unless its descriptor has a prerequisite with the id backup-provider whose values hold the backup source of the manifest
# (spec.source.backupProvider), so a restore descriptor without one is never chosen for any manifest.
# This file is the guard for that rule. It reads EVERY restore descriptor of the catalog, as it is on disk, and the manifest schema, and requires that each one carries the
# prerequisite with at least one value and that every value is valid under $defs.backupProvider of src/manifests/schema/manifest-extension.schema.json (a member of its enum, or
# partner:<id>). Four scratch descriptors (no prerequisite, an empty list of values, a value that the schema refuses, a prerequisite with another id) go through the same function and show
# that it can fail. The third Describe pins the six data-service restore descriptors to the backup source that each of them serves. Nothing here reaches Azure or the network; the scratch files are written under $TestDrive.

BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $restoreFolder = Join-Path $repoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore'

    # One test for each restore descriptor that is on disk when the file is discovered, so that a descriptor that is added later is guarded without a change here.
    $script:DescriptorCase = @(Get-ChildItem -LiteralPath $restoreFolder -Filter '*.json' -File | Sort-Object -Property Name | ForEach-Object { @{ Id = $_.BaseName } })

    # The descriptors that exist today: a descriptor that is lost, or a folder that cannot be read, fails here and never passes by generating no test.
    $script:ExpectedCase = @(
        'aks-backup-restore', 'asr-test-failover', 'azure-backup-blob', 'azure-backup-disk', 'azure-backup-files', 'azure-backup-vm', 'azure-local-asr', 'azure-sql-restore',
        'cosmos-restore', 'mabs-restore', 'mars-restore', 'migrate-test-migration', 'mysql-flex-restore', 'postgres-flex-restore', 'sql-vm-restore'
    ) | ForEach-Object { @{ Id = $_ } }

    # The backup source that each of the six data-service restore providers serves.
    $script:SixCase = @(
        @{ Id = 'azure-sql-restore'; Value = 'azure-sql'; Named = 'the automated backups and the long-term retention of Azure SQL Database and SQL Managed Instance' }
        @{ Id = 'cosmos-restore'; Value = 'azure-cosmos-db'; Named = 'the continuous backup of Azure Cosmos DB' }
        @{ Id = 'postgres-flex-restore'; Value = 'azure-postgresql'; Named = 'the built-in backups of Azure Database for PostgreSQL flexible server' }
        @{ Id = 'mysql-flex-restore'; Value = 'azure-mysql'; Named = 'the built-in backups of Azure Database for MySQL flexible server' }
        @{ Id = 'sql-vm-restore'; Value = 'azure-backup'; Named = 'Azure Backup' }
        @{ Id = 'aks-backup-restore'; Value = 'azure-backup'; Named = 'Azure Backup' }
    )

    # Values that the manifest schema refuses, each with what is wrong with it. The guard has to say so when a descriptor lists one.
    $script:RefusedValue = @(
        @{ Text = 'azure-sql-database'; Because = 'a service name that no value of the vocabulary spells' }
        @{ Text = 'tape-library'; Because = 'a value that nothing in the vocabulary names' }
        @{ Text = 'Azure-Backup'; Because = 'the letter case is part of the value' }
        @{ Text = 'AZURE-SQL'; Because = 'the letter case is part of the value' }
        @{ Text = 'azure-backup '; Because = 'a space at the end is part of the value' }
        @{ Text = ('azure-backup' + [char]0x200B); Because = 'a zero-width space is part of the value' }
        @{ Text = 'partner:'; Because = 'a partner id of no characters' }
        @{ Text = 'partner:Contoso'; Because = 'a partner id in capitals' }
        @{ Text = ''; Because = 'an empty value' }
    )

    # Spellings of the id that the resolver does not read as backup-provider (it compares the id with an ordinal Equals).
    $script:OtherIdCase = @(
        @{ Text = 'backup-providers' }
        @{ Text = 'Backup-Provider' }
        @{ Text = 'backupProvider' }
        @{ Text = 'backup-source' }
        @{ Text = 'backup-provider ' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:RestoreFolder = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore'
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'manifest-extension.schema.json'))
    $script:ScratchCount = 0

    # An exact compare: Should -BeExactly and -ceq are culture-sensitive and let a zero-width space or a soft hyphen through.
    function Test-SameText {
        [CmdletBinding()]
        [OutputType([bool])]
        param([AllowNull()][string]$Actual, [AllowNull()][string]$Expected)

        [string]::Equals($Actual, $Expected, [System.StringComparison]::Ordinal)
    }

    # A member of a parsed JSON object by name, as it is stored: nothing at all when the object has none (a list that is empty is nothing too, so a caller wraps the call in @()).
    function Get-JsonMember {
        [CmdletBinding()]
        param([AllowNull()][object]$Object, [Parameter(Mandatory)][string]$Name)

        if ($null -eq $Object) { return }
        $property = $Object.PSObject.Properties[$Name]
        if ($null -eq $property) { return }
        $property.Value
    }

    # Whether the manifest schema accepts a value as spec.source.backupProvider. Test-Json takes the schema as TEXT (a path makes it say true for every instance).
    function Test-SchemaAcceptsSource {
        [CmdletBinding()]
        [OutputType([bool])]
        param([AllowNull()][object]$Value)

        $json = '{"spec":{"source":{"backupProvider":' + (ConvertTo-Json -InputObject $Value -Compress -Depth 5) + '}}}'
        [bool]($json | Test-Json -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }

    # What is wrong with the backup-provider prerequisite of ONE restore descriptor: one text for each problem, and nothing when it is right. The id is compared as the resolver compares it
    # (ordinal, exactly), and each value has to be valid under the manifest schema.
    function Get-BackupProviderProblem {
        [CmdletBinding()]
        param([AllowNull()][object]$Descriptor)

        $row = @(@(Get-JsonMember -Object $Descriptor -Name 'prerequisites') | Where-Object {
                $id = Get-JsonMember -Object $_ -Name 'id'
                $id -is [string] -and [string]::Equals($id, 'backup-provider', [System.StringComparison]::Ordinal)
            })
        if ($row.Count -eq 0) { 'has no prerequisite with the id backup-provider, so the resolver skips it for every source (not-applicable)'; return }
        $value = @(foreach ($item in $row) { @(Get-JsonMember -Object $item -Name 'values') })
        if ($value.Count -eq 0) { 'has a backup-provider prerequisite with no value, so the resolver skips it for every source (not-applicable)' }
        foreach ($entry in $value) {
            if ($entry -isnot [string]) { 'lists a backup-provider value that is not a text'; continue }
            if (-not (Test-SchemaAcceptsSource -Value $entry)) { "lists the backup-provider value '$entry', which the manifest schema refuses" }
        }
    }

    # The same rule over every restore descriptor in a folder: 'id: problem' for each one that fails.
    function Get-RestoreSourceProblem {
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Folder)

        foreach ($file in @(Get-ChildItem -LiteralPath $Folder -Filter '*.json' -File | Sort-Object -Property Name)) {
            $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.FullName)) -Depth 50
            $stage = Get-JsonMember -Object $descriptor -Name 'stage'
            if (-not ($stage -is [string] -and [string]::Equals($stage, 'restore', [System.StringComparison]::Ordinal))) { continue }
            foreach ($problem in @(Get-BackupProviderProblem -Descriptor $descriptor)) { '{0}: {1}' -f $file.BaseName, $problem }
        }
    }

    # A scratch folder that holds one changed copy of a good descriptor (mars-restore.json, which carries the prerequisite). -Change gets the parsed copy and edits it.
    function Write-ScratchFolder {
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][scriptblock]$Change)

        $script:ScratchCount++
        $folder = Join-Path $TestDrive ('scratch-{0}' -f $script:ScratchCount)
        [void][System.IO.Directory]::CreateDirectory($folder)
        $copy = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RestoreFolder 'mars-restore.json'))) -Depth 50
        & $Change $copy
        [System.IO.File]::WriteAllText((Join-Path $folder 'mars-restore.json'), (ConvertTo-Json -InputObject $copy -Depth 50), [System.Text.UTF8Encoding]::new($false))
        $folder
    }
}

Describe 'the catalog of restore descriptors (the guard)' {

    It 'holds the descriptor <Id>' -ForEach $script:ExpectedCase {
        Test-Path -LiteralPath (Join-Path $script:RestoreFolder "$Id.json") -PathType Leaf | Should -BeTrue
    }

    It 'has a test for each descriptor on disk, and at least the fifteen that exist today' {
        @(Get-ChildItem -LiteralPath $script:RestoreFolder -Filter '*.json' -File).Count | Should -BeGreaterOrEqual 15
    }

    It '<Id> carries the prerequisite backup-provider with at least one value that the manifest schema accepts' -ForEach $script:DescriptorCase {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RestoreFolder "$Id.json"))) -Depth 50
        (Get-JsonMember -Object $descriptor -Name 'stage') | Should -BeExactly 'restore'
        $problem = @(Get-BackupProviderProblem -Descriptor $descriptor)
        $problem | Should -BeNullOrEmpty -Because "$Id $($problem -join '; ')"
    }

    It 'finds no problem in the folder as a whole' {
        @(Get-RestoreSourceProblem -Folder $script:RestoreFolder) | Should -BeNullOrEmpty
    }
}

Describe 'the guard can fail (four scratch descriptors, each a changed copy of a good one, through the same function)' {

    It 'finds nothing wrong with an unchanged copy of a good descriptor (the control)' {
        $folder = Write-ScratchFolder -Change { param($d) $null = $d }
        @(Get-RestoreSourceProblem -Folder $folder) | Should -BeNullOrEmpty
    }

    It 'fails a descriptor that has no backup-provider prerequisite at all' {
        $folder = Write-ScratchFolder -Change { param($d) $d.prerequisites = @($d.prerequisites | Where-Object { $_.id -cne 'backup-provider' }) }
        $problem = @(Get-RestoreSourceProblem -Folder $folder)
        $problem.Count | Should -Be 1
        Test-SameText -Actual $problem[0] -Expected 'mars-restore: has no prerequisite with the id backup-provider, so the resolver skips it for every source (not-applicable)' | Should -BeTrue -Because $problem[0]
    }

    It 'fails a descriptor that has no prerequisites member at all' {
        $folder = Write-ScratchFolder -Change { param($d) $d.PSObject.Properties.Remove('prerequisites') }
        @(Get-RestoreSourceProblem -Folder $folder).Count | Should -Be 1
    }

    It 'fails a descriptor whose backup-provider prerequisite has an empty list of values' {
        $folder = Write-ScratchFolder -Change { param($d) @($d.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0].values = @() }
        $problem = @(Get-RestoreSourceProblem -Folder $folder)
        $problem.Count | Should -Be 1
        Test-SameText -Actual $problem[0] -Expected 'mars-restore: has a backup-provider prerequisite with no value, so the resolver skips it for every source (not-applicable)' | Should -BeTrue -Because $problem[0]
    }

    It 'fails a descriptor whose backup-provider prerequisite has no values member' {
        $folder = Write-ScratchFolder -Change { param($d) @($d.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0].PSObject.Properties.Remove('values') }
        @(Get-RestoreSourceProblem -Folder $folder).Count | Should -Be 1
    }

    It 'fails a descriptor that lists the value <Text> next to a good one, because the schema refuses it: <Because>' -ForEach $script:RefusedValue {
        $folder = Write-ScratchFolder -Change { param($d) @($d.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0].values = @('mars', $Text) }.GetNewClosure()
        $problem = @(Get-RestoreSourceProblem -Folder $folder)
        $problem.Count | Should -Be 1
        Test-SameText -Actual $problem[0] -Expected ("mars-restore: lists the backup-provider value '{0}', which the manifest schema refuses" -f $Text) | Should -BeTrue -Because $problem[0]
    }

    It 'fails a descriptor that lists only a number as its value' {
        $folder = Write-ScratchFolder -Change { param($d) @($d.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0].values = @(5) }
        $problem = @(Get-RestoreSourceProblem -Folder $folder)
        $problem.Count | Should -Be 1
        Test-SameText -Actual $problem[0] -Expected 'mars-restore: lists a backup-provider value that is not a text' | Should -BeTrue -Because $problem[0]
    }

    It 'fails a descriptor whose prerequisite has the id <Text> and not backup-provider' -ForEach $script:OtherIdCase {
        $folder = Write-ScratchFolder -Change { param($d) @($d.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0].id = $Text }.GetNewClosure()
        $problem = @(Get-RestoreSourceProblem -Folder $folder)
        $problem.Count | Should -Be 1
        Test-SameText -Actual $problem[0] -Expected 'mars-restore: has no prerequisite with the id backup-provider, so the resolver skips it for every source (not-applicable)' | Should -BeTrue -Because $problem[0]
    }

    It 'accepts every value that the vocabulary has, a partner id included' -ForEach @(
        @{ Text = 'azure-backup' }, @{ Text = 'azure-site-recovery' }, @{ Text = 'mars' }, @{ Text = 'mabs' }, @{ Text = 'restic' }, @{ Text = 'kopia' }, @{ Text = 'velero' }
        @{ Text = 'pgbackrest' }, @{ Text = 'walg' }, @{ Text = 'azure-sql' }, @{ Text = 'azure-cosmos-db' }, @{ Text = 'azure-postgresql' }, @{ Text = 'azure-mysql' }, @{ Text = 'partner:contoso-backup' }
    ) {
        $folder = Write-ScratchFolder -Change { param($d) @($d.prerequisites | Where-Object { $_.id -ceq 'backup-provider' })[0].values = @($Text) }.GetNewClosure()
        @(Get-RestoreSourceProblem -Folder $folder) | Should -BeNullOrEmpty
    }

    It 'skips a file whose stage is not restore, as the catalog folder does not hold one' {
        $folder = Write-ScratchFolder -Change { param($d) $d.stage = 'integrity'; $d.prerequisites = @() }
        @(Get-RestoreSourceProblem -Folder $folder) | Should -BeNullOrEmpty
    }
}

Describe 'the six data-service restore descriptors serve the backup source that each is for' {

    It '<Id> has the backup-provider prerequisite first, of kind customer-config, with the one value <Value>' -ForEach $script:SixCase {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RestoreFolder "$Id.json"))) -Depth 50
        $first = @($descriptor.prerequisites)[0]
        $first.id | Should -BeExactly 'backup-provider'
        $first.kind | Should -BeExactly 'customer-config'
        @($first.values).Count | Should -Be 1
        @($first.values)[0] | Should -BeExactly $Value
        @($descriptor.prerequisites | Where-Object { $_.id -ceq 'backup-provider' }).Count | Should -Be 1
    }

    It '<Id> describes the prerequisite in the words of the other restore descriptors: the manifest names <Named> (spec.source.backupProvider <Value>), and a descriptor without it is never chosen' -ForEach $script:SixCase {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RestoreFolder "$Id.json"))) -Depth 50
        $text = [string]@($descriptor.prerequisites)[0].description
        $text.Contains("The manifest names $Named", [System.StringComparison]::Ordinal) | Should -BeTrue
        $text.Contains("(spec.source.backupProvider $Value)", [System.StringComparison]::Ordinal) | Should -BeTrue
        $text.Contains('A source that no descriptor lists is skipped as not-applicable, so a descriptor without this prerequisite is never chosen.', [System.StringComparison]::Ordinal) | Should -BeTrue
    }
}
