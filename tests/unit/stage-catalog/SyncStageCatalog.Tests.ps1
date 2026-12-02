#Requires -Version 7.4
#Requires -Modules Pester

# scripts/Sync-StageCatalog.ps1, the only writer of the two copies that the control plane ships
# (Catalog/stage-modules and Catalog/scenarios under src/control-plane/src/Forge.ControlPlane; the pattern of Sync-ScanCatalog.ps1). What it
# guards: a copy is made byte for byte (line endings and a BOM included, because -Check compares hashes) at any depth for the stage
# modules and at the top level for the scenarios, a file that left the source leaves the copy and takes the folder it empties with it,
# -WhatIf and -Check never write, -Check exits 1 and names each file that differs, is missing or is extra (and 0 when the copies are
# current), an empty or missing source is refused so a wrong path cannot wipe a copy, and the copies committed in this repository are
# current. Every case works in a folder of its own under $TestDrive; the committed copies are only read.

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:sync = Join-Path $script:repoRoot 'scripts' 'Sync-StageCatalog.ps1'

    # A child process, because -Check reports through its exit code and a real run is how the harness and CI call it.
    function Invoke-Sync {
        param([Parameter(Mandatory)][string[]]$Argument)
        $output = & pwsh -NoProfile -NonInteractive -File $script:sync @Argument 2>&1
        $exitCode = $LASTEXITCODE
        [pscustomobject]@{ ExitCode = $exitCode; Output = @($output | ForEach-Object { [string]$_ }) }
    }

    function New-Workspace {
        # A folder of its own: TestDrive keeps the files of one case for the next. It only makes folders under $TestDrive.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()

        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $workspace = [pscustomobject]@{
            Root = $root
            Modules = Join-Path $root 'src' 'stage-modules'
            Scenarios = Join-Path $root 'src' 'scenarios'
            CopyOfModules = Join-Path $root 'dst' 'stage-modules'
            CopyOfScenarios = Join-Path $root 'dst' 'scenarios'
        }
        New-Item -ItemType Directory -Path $workspace.Modules, $workspace.Scenarios -Force | Out-Null
        $workspace
    }

    function Get-SyncArgument {
        param([Parameter(Mandatory)]$Workspace, [string[]]$Extra = @())
        @('-StageModulesSource', $Workspace.Modules, '-StageModulesDestination', $Workspace.CopyOfModules, '-ScenariosSource', $Workspace.Scenarios, '-ScenariosDestination', $Workspace.CopyOfScenarios) + $Extra
    }

    function Set-FileBytes {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][byte[]]$Byte)
        $parent = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        [System.IO.File]::WriteAllBytes($Path, $Byte)
    }

    function Get-FileHex {
        param([Parameter(Mandatory)][string]$Path)
        [System.Convert]::ToHexString([System.IO.File]::ReadAllBytes($Path))
    }

    # Relative path and hash of every file under a folder, so a test can prove that a run changed nothing.
    function Get-FolderState {
        param([Parameter(Mandatory)][string]$Path)
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return @('(no folder)') }
        @(Get-ChildItem -LiteralPath $Path -File -Recurse | Sort-Object -Property FullName | ForEach-Object {
                '{0}={1}' -f [System.IO.Path]::GetRelativePath($Path, $_.FullName), (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
    }

    $script:utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:crlf = $script:utf8.GetBytes("{`r`n  `"id`": `"a`"`r`n}`r`n")
    $script:lf = $script:utf8.GetBytes("{`n  `"id`": `"b`"`n}`n")
    $script:bom = [byte[]]@(0xEF, 0xBB, 0xBF) + $script:utf8.GetBytes('{"id":"c"}')
    $script:bare = $script:utf8.GetBytes('{"id":"d"}')
}

Describe 'Sync-StageCatalog - copy' {

    It 'copies every descriptor and scenario byte for byte, at any depth for the stage modules, whatever the line endings or BOM' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Modules 'restore' 'b.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Modules 'canonical-registry.json') -Byte $script:bom
        Set-FileBytes -Path (Join-Path $w.Modules 'deep' 'er' 'c.json') -Byte $script:bare
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:crlf

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)

        $run.ExitCode | Should -Be 0
        foreach ($relative in @(@('protect', 'a.json'), @('restore', 'b.json'), @('canonical-registry.json'), @('deep', 'er', 'c.json'))) {
            Get-FileHex -Path (Join-Path $w.CopyOfModules @relative) | Should -BeExactly (Get-FileHex -Path (Join-Path $w.Modules @relative))
        }
        Get-FileHex -Path (Join-Path $w.CopyOfScenarios 's.json') | Should -BeExactly (Get-FileHex -Path (Join-Path $w.Scenarios 's.json'))
        (Invoke-Sync -Argument (Get-SyncArgument -Workspace $w -Extra '-Check')).ExitCode | Should -Be 0
    }

    It 'creates the destination folders when they do not exist' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf

        (Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)).ExitCode | Should -Be 0

        Test-Path -LiteralPath (Join-Path $w.CopyOfModules 'protect' 'a.json') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $w.CopyOfScenarios 's.json') -PathType Leaf | Should -BeTrue
    }

    It 'overwrites a file that differs' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.CopyOfScenarios 's.json') -Byte $script:crlf

        (Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)).ExitCode | Should -Be 0

        Get-FileHex -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') | Should -BeExactly (Get-FileHex -Path (Join-Path $w.Modules 'protect' 'a.json'))
        Get-FileHex -Path (Join-Path $w.CopyOfScenarios 's.json') | Should -BeExactly (Get-FileHex -Path (Join-Path $w.Scenarios 's.json'))
    }

    It 'leaves a file that is already identical alone, time stamp included' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfScenarios 's.json') -Byte $script:lf
        $old = [datetime]::new(2001, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        (Get-Item -LiteralPath (Join-Path $w.CopyOfModules 'protect' 'a.json')).LastWriteTimeUtc = $old
        (Get-Item -LiteralPath (Join-Path $w.CopyOfScenarios 's.json')).LastWriteTimeUtc = $old

        (Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)).ExitCode | Should -Be 0

        (Get-Item -LiteralPath (Join-Path $w.CopyOfModules 'protect' 'a.json')).LastWriteTimeUtc | Should -Be $old
        (Get-Item -LiteralPath (Join-Path $w.CopyOfScenarios 's.json')).LastWriteTimeUtc | Should -Be $old
    }

    It 'removes a file that left the source, and the folder that this empties, and leaves other file types alone' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'gone.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'retired' 'old.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'notes.txt') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfScenarios 'gone.json') -Byte $script:lf

        (Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)).ExitCode | Should -Be 0

        Test-Path -LiteralPath (Join-Path $w.CopyOfModules 'protect' 'gone.json') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $w.CopyOfModules 'retired') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $w.CopyOfScenarios 'gone.json') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $w.CopyOfModules 'protect' 'notes.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $w.CopyOfModules 'protect' 'a.json') | Should -BeTrue
    }

    It 'copies only JSON: a file of another type stays at the source, and a scenario in a subfolder is not a scenario' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Modules 'README.md') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 'README.md') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 'nested' 'x.json') -Byte $script:lf

        (Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)).ExitCode | Should -Be 0

        Test-Path -LiteralPath (Join-Path $w.CopyOfModules 'README.md') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $w.CopyOfScenarios 'README.md') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $w.CopyOfScenarios 'nested') | Should -BeFalse
    }

    It 'writes nothing under -WhatIf: no new file, no overwrite, no removal, no folder' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'new.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'changed.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'changed.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'stale.json') -Byte $script:bom
        $before = @(Get-FolderState -Path $w.CopyOfModules) + @(Get-FolderState -Path $w.CopyOfScenarios)

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w -Extra '-WhatIf')

        $run.ExitCode | Should -Be 0
        (@(Get-FolderState -Path $w.CopyOfModules) + @(Get-FolderState -Path $w.CopyOfScenarios)) | Should -Be $before
        Test-Path -LiteralPath $w.CopyOfScenarios | Should -BeFalse
        # Each action is announced by the script's own ShouldProcess call, not by the cmdlet it would have run.
        $announced = $run.Output -join "`n"
        $announced | Should -Match 'operation "Copy the file" on target ".*new\.json"'
        $announced | Should -Match 'operation "Copy the file" on target ".*changed\.json"'
        $announced | Should -Match 'operation "Copy the file" on target ".*s\.json"'
        $announced | Should -Match 'operation "Remove a file that is no longer at the source" on target ".*stale\.json"'
    }

    It 'refuses a source folder that holds no JSON file, so a wrong path cannot empty a copy' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') -Byte $script:lf

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)

        $run.ExitCode | Should -Not -Be 0
        ($run.Output -join "`n") | Should -Match 'holds no file'
        Test-Path -LiteralPath (Join-Path $w.CopyOfModules 'protect' 'a.json') | Should -BeTrue
        Test-Path -LiteralPath $w.CopyOfScenarios | Should -BeFalse
    }

    It 'refuses a source folder that does not exist' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Remove-Item -LiteralPath $w.Scenarios -Recurse

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w)

        $run.ExitCode | Should -Not -Be 0
        ($run.Output -join "`n") | Should -Match 'Source folder not found'
        Test-Path -LiteralPath $w.CopyOfModules | Should -BeFalse
    }
}

Describe 'Sync-StageCatalog - Check' {

    It 'exits 0 and prints nothing when both copies are identical' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.CopyOfScenarios 's.json') -Byte $script:lf

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w -Extra '-Check')

        $run.ExitCode | Should -Be 0
        $run.Output | Should -BeNullOrEmpty
    }

    It 'exits 1 and names each file that differs, is missing or is extra, the stage modules first and then the scenarios' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Modules 'restore' 'b.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'retired' 'c.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfScenarios 's.json') -Byte $script:bom

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w -Extra '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @('differs: stage-modules/protect/a.json', 'missing: stage-modules/restore/b.json', 'extra: stage-modules/retired/c.json', 'differs: scenarios/s.json')
    }

    It 'lists the files in ordinal order, not in the order the file system gives them' {
        $w = New-Workspace
        # NTFS lists alpha.json before Zeta.json (it ignores case); the ordinal order puts the capital first.
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'alpha.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'Zeta.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfScenarios 's.json') -Byte $script:lf

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w -Extra '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @('missing: stage-modules/protect/Zeta.json', 'missing: stage-modules/protect/alpha.json')
    }

    It 'treats a changed line ending as a difference' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfScenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') -Byte ($script:utf8.GetBytes([System.Text.Encoding]::UTF8.GetString($script:crlf).Replace("`r`n", "`n")))

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w -Extra '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @('differs: stage-modules/protect/a.json')
    }

    It 'never writes: a failing check leaves both destinations as they were, and creates no folder' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Modules 'protect' 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Scenarios 's.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.CopyOfModules 'protect' 'stale.json') -Byte $script:bom
        $before = Get-FolderState -Path $w.CopyOfModules

        $run = Invoke-Sync -Argument (Get-SyncArgument -Workspace $w -Extra '-Check')

        $run.ExitCode | Should -Be 1
        Get-FolderState -Path $w.CopyOfModules | Should -Be $before
        Test-Path -LiteralPath $w.CopyOfScenarios | Should -BeFalse
        $run.Output | Should -Contain 'missing: scenarios/s.json'
    }
}

Describe 'Sync-StageCatalog - the copies committed in this repository' {

    It 'are current: -Check with the default folders exits 0' {
        $run = Invoke-Sync -Argument @('-Check')

        $run.ExitCode | Should -Be 0 -Because ($run.Output -join '; ')
    }

    It 'report a descriptor that was changed in a copy of them' {
        $w = New-Workspace
        $source = Join-Path $script:repoRoot 'src' 'manifests' 'catalog' 'stage-modules'
        $scenarios = Join-Path $script:repoRoot 'src' 'manifests' 'catalog' 'scenarios'
        $first = @(Get-ChildItem -LiteralPath $source -Filter '*.json' -File -Recurse | Sort-Object -Property FullName)[0]
        $relative = [System.IO.Path]::GetRelativePath($source, $first.FullName).Replace('\', '/')
        New-Item -ItemType Directory -Path (Join-Path $w.Root 'dst') -Force | Out-Null
        Copy-Item -LiteralPath $source -Destination $w.CopyOfModules -Recurse
        Copy-Item -LiteralPath $scenarios -Destination $w.CopyOfScenarios -Recurse
        [System.IO.File]::AppendAllText((Join-Path $w.CopyOfModules $relative), ' ')

        $run = Invoke-Sync -Argument @('-StageModulesSource', $source, '-StageModulesDestination', $w.CopyOfModules, '-ScenariosSource', $scenarios, '-ScenariosDestination', $w.CopyOfScenarios, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @("differs: stage-modules/$relative")
    }
}
