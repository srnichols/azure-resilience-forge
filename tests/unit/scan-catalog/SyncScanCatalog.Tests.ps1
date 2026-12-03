#Requires -Version 7.4
#Requires -Modules Pester

# scripts/Sync-ScanCatalog.ps1, the only writer of the descriptor copy that the control plane ships
# (src/control-plane/src/Forge.ControlPlane/Catalog/scan-engines). What it guards: the copy is made byte for
# byte (line endings and a BOM included, because -Check compares hashes), a descriptor that left the source leaves the copy,
# -WhatIf and -Check never write, -Check exits 1 and names each file that differs, is missing or is extra (and 0 when the
# copy is current), an empty or missing source is refused so a wrong path cannot wipe the copy, and the copy committed in
# this repository is current. Every case works in a folder of its own under $TestDrive; the committed copy is only read.

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:sync = Join-Path $script:repoRoot 'scripts' 'Sync-ScanCatalog.ps1'

    # A child process, because -Check reports through its exit code and a real run is how the harness and CI call it.
    function Invoke-Sync {
        param([Parameter(Mandatory)][string[]]$Argument)
        $output = & pwsh -NoProfile -NonInteractive -File $script:sync @Argument 2>&1
        $exitCode = $LASTEXITCODE
        [pscustomobject]@{ ExitCode = $exitCode; Output = @($output | ForEach-Object { [string]$_ }) }
    }

    function New-Workspace {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        # A folder of its own: TestDrive keeps the files of one case for the next.
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $src = Join-Path $root 'src'
        $dst = Join-Path $root 'dst'
        New-Item -ItemType Directory -Path $src -Force | Out-Null
        [pscustomobject]@{ Root = $root; Src = $src; Dst = $dst }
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

    # Name and hash of every file of a folder, so a test can prove that a run changed nothing.
    function Get-FolderState {
        param([Parameter(Mandatory)][string]$Path)
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return @('(no folder)') }
        @(Get-ChildItem -LiteralPath $Path -File -Recurse | Sort-Object -Property FullName | ForEach-Object {
                '{0}={1}' -f $_.Name, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
    }

    $script:utf8 = [System.Text.UTF8Encoding]::new($false)
    $script:crlf = $script:utf8.GetBytes("{`r`n  `"id`": `"a`"`r`n}`r`n")
    $script:lf = $script:utf8.GetBytes("{`n  `"id`": `"b`"`n}`n")
    $script:bom = [byte[]]@(0xEF, 0xBB, 0xBF) + $script:utf8.GetBytes('{"id":"c"}')
    $script:bare = $script:utf8.GetBytes('{"id":"d"}')
}

Describe 'Sync-ScanCatalog - copy' {

    It 'copies every descriptor byte for byte, whatever its line endings or BOM' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Src 'b.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Src 'c.json') -Byte $script:bom
        Set-FileBytes -Path (Join-Path $w.Src 'd.json') -Byte $script:bare

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst)

        $run.ExitCode | Should -Be 0
        foreach ($name in 'a.json', 'b.json', 'c.json', 'd.json') {
            Get-FileHex -Path (Join-Path $w.Dst $name) | Should -BeExactly (Get-FileHex -Path (Join-Path $w.Src $name))
        }
        $check = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-Check')
        $check.ExitCode | Should -Be 0
    }

    It 'creates the destination folder when it does not exist' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf

        (Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst)).ExitCode | Should -Be 0

        Test-Path -LiteralPath (Join-Path $w.Dst 'a.json') -PathType Leaf | Should -BeTrue
    }

    It 'overwrites a descriptor that differs' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'a.json') -Byte $script:crlf

        (Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst)).ExitCode | Should -Be 0

        Get-FileHex -Path (Join-Path $w.Dst 'a.json') | Should -BeExactly (Get-FileHex -Path (Join-Path $w.Src 'a.json'))
    }

    It 'leaves a file that is already identical alone, time stamp included' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'a.json') -Byte $script:lf
        $old = [datetime]::new(2001, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        (Get-Item -LiteralPath (Join-Path $w.Dst 'a.json')).LastWriteTimeUtc = $old

        (Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst)).ExitCode | Should -Be 0

        (Get-Item -LiteralPath (Join-Path $w.Dst 'a.json')).LastWriteTimeUtc | Should -Be $old
    }

    It 'removes a descriptor that no longer exists at the source and leaves other file types alone' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'gone.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'notes.txt') -Byte $script:lf

        (Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst)).ExitCode | Should -Be 0

        Test-Path -LiteralPath (Join-Path $w.Dst 'gone.json') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $w.Dst 'notes.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $w.Dst 'a.json') | Should -BeTrue
    }

    It 'copies only descriptors: a file of another type at the source stays there' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Src 'README.md') -Byte $script:lf

        (Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst)).ExitCode | Should -Be 0

        Test-Path -LiteralPath (Join-Path $w.Dst 'README.md') | Should -BeFalse
    }

    It 'writes nothing under -WhatIf: no new file, no overwrite, no removal, no folder' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'new.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Src 'changed.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'changed.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Dst 'stale.json') -Byte $script:bom
        $before = Get-FolderState -Path $w.Dst

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-WhatIf')

        $run.ExitCode | Should -Be 0
        Get-FolderState -Path $w.Dst | Should -Be $before
        # Each action is announced by the script's own ShouldProcess call, not by the cmdlet it would have run.
        $announced = $run.Output -join "`n"
        $announced | Should -Match 'operation "Copy the descriptor" on target ".*new\.json"'
        $announced | Should -Match 'operation "Copy the descriptor" on target ".*changed\.json"'
        $announced | Should -Match 'operation "Remove a descriptor that is no longer at the source" on target ".*stale\.json"'

        $missing = Join-Path $w.Root 'not-created'
        $inMissing = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $missing, '-WhatIf')
        $inMissing.ExitCode | Should -Be 0
        Test-Path -LiteralPath $missing | Should -BeFalse
        ($inMissing.Output -join "`n") | Should -Match 'operation "Create the destination folder" on target ".*not-created"'
    }

    It 'refuses a source folder that holds no descriptor, so a wrong path cannot empty the copy' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Dst 'a.json') -Byte $script:lf

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst)

        $run.ExitCode | Should -Not -Be 0
        ($run.Output -join "`n") | Should -Match 'no descriptor'
        Test-Path -LiteralPath (Join-Path $w.Dst 'a.json') | Should -BeTrue
    }

    It 'refuses a source folder that does not exist' {
        $w = New-Workspace

        $run = Invoke-Sync -Argument @('-Source', (Join-Path $w.Root 'nope'), '-Destination', $w.Dst)

        $run.ExitCode | Should -Not -Be 0
        ($run.Output -join "`n") | Should -Match 'Source folder not found'
        Test-Path -LiteralPath $w.Dst | Should -BeFalse
    }
}

Describe 'Sync-ScanCatalog - Check' {

    It 'exits 0 and prints nothing when the copy is identical' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Dst 'a.json') -Byte $script:crlf

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-Check')

        $run.ExitCode | Should -Be 0
        $run.Output | Should -BeNullOrEmpty
    }

    It 'exits 1 and names each file that differs, is missing or is extra, in order' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Src 'b.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'c.json') -Byte $script:lf

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @('differs: a.json', 'missing: b.json', 'extra: c.json')
    }

    It 'lists the files of the source in ordinal order, not in the order the file system gives them' {
        $w = New-Workspace
        # NTFS lists alpha.json before Zeta.json (it ignores case); the ordinal order puts the capital first.
        Set-FileBytes -Path (Join-Path $w.Src 'alpha.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Src 'Zeta.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'omega.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'Delta.json') -Byte $script:lf

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @('missing: Zeta.json', 'missing: alpha.json', 'extra: Delta.json', 'extra: omega.json')
    }

    It 'treats a changed line ending as a difference' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Dst 'a.json') -Byte ($script:utf8.GetBytes([System.Text.Encoding]::UTF8.GetString($script:crlf).Replace("`r`n", "`n")))

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @('differs: a.json')
    }

    It 'never writes: a failing check leaves the destination as it was' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf
        Set-FileBytes -Path (Join-Path $w.Dst 'a.json') -Byte $script:crlf
        Set-FileBytes -Path (Join-Path $w.Dst 'stale.json') -Byte $script:bom
        $before = Get-FolderState -Path $w.Dst

        (Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-Check')).ExitCode | Should -Be 1

        Get-FolderState -Path $w.Dst | Should -Be $before
    }

    It 'exits 1 and writes no folder when the destination folder does not exist' {
        $w = New-Workspace
        Set-FileBytes -Path (Join-Path $w.Src 'a.json') -Byte $script:lf

        $run = Invoke-Sync -Argument @('-Source', $w.Src, '-Destination', $w.Dst, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @('missing: a.json')
        Test-Path -LiteralPath $w.Dst | Should -BeFalse
    }
}

Describe 'Sync-ScanCatalog - the copy committed in this repository' {

    It 'is current: -Check with the default folders exits 0' {
        $run = Invoke-Sync -Argument @('-Check')

        $run.ExitCode | Should -Be 0 -Because ($run.Output -join '; ')
    }

    It 'reports a descriptor that was changed in a copy of it' {
        $w = New-Workspace
        $source = Join-Path $script:repoRoot 'src' 'manifests' 'catalog' 'scan-engines'
        $first = @(Get-ChildItem -LiteralPath $source -Filter '*.json' -File | Sort-Object -Property Name)[0]
        Copy-Item -LiteralPath $source -Destination $w.Dst -Recurse
        [System.IO.File]::AppendAllText((Join-Path $w.Dst $first.Name), ' ')

        $run = Invoke-Sync -Argument @('-Source', $source, '-Destination', $w.Dst, '-Check')

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Be @("differs: $($first.Name)")
    }
}
