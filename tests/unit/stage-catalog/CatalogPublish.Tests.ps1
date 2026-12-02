#Requires -Version 7.4
#Requires -Modules Pester

# The generated catalog copies stay current, and a publish of the control plane carries them. What it guards: -Check of
# Sync-StageCatalog.ps1 and of Sync-ScanCatalog.ps1 exits 0 and prints nothing, and a publish of the control plane (Release, --no-restore,
# into $TestDrive) holds the four catalog folders (stage-modules, scenarios, demo-results and scan-engines) byte for byte. The publish case
# skips itself when dotnet is not on PATH or the control plane is not restored, because it runs with --no-restore: a runner that has not
# restored loses that one case and not the suite.

BeforeAll {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $script:AppProject = Join-Path $script:RepoRoot 'src' 'control-plane' 'src' 'Forge.ControlPlane' 'Forge.ControlPlane.csproj'
    $script:SyncStage = Join-Path $script:RepoRoot 'scripts' 'Sync-StageCatalog.ps1'
    $script:SyncScan = Join-Path $script:RepoRoot 'scripts' 'Sync-ScanCatalog.ps1'
    $script:StageDescriptorRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules'
    $script:ScenarioRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scenarios'
    $script:ScanDescriptorRoot = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines'
    $script:DemoResultsRoot = Join-Path $script:RepoRoot 'src' 'control-plane' 'src' 'Forge.ControlPlane' 'Catalog' 'demo-results'

    function Invoke-Native {
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param(
            [Parameter(Mandatory)][string]$FilePath,
            [string[]]$Argument = @(),
            [string]$WorkingDirectory = $script:RepoRoot
        )

        $previousPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        Push-Location -LiteralPath $WorkingDirectory
        try {
            $line = @(& $FilePath @Argument 2>&1 | ForEach-Object { [string]$_ })
            $exitCode = $LASTEXITCODE
        }
        finally {
            Pop-Location
            $ErrorActionPreference = $previousPreference
        }
        [pscustomobject]@{ ExitCode = $exitCode; Line = [string[]]$line }
    }

    # Relative path and SHA-256 of every .json file under a folder, in ordinal order.
    function Get-JsonHash {
        [CmdletBinding()]
        [OutputType([System.Collections.Generic.SortedDictionary[string, string]])]
        param([Parameter(Mandatory)][string]$Folder)

        $map = [System.Collections.Generic.SortedDictionary[string, string]]::new([System.StringComparer]::Ordinal)
        if (Test-Path -LiteralPath $Folder -PathType Container) {
            foreach ($file in Get-ChildItem -LiteralPath $Folder -Recurse -File -Filter '*.json') {
                $relative = [System.IO.Path]::GetRelativePath($Folder, $file.FullName).Replace('\', '/')
                $map.Add($relative, (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
            }
        }
        , $map
    }

    function Assert-FolderCopy {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Expected,
            [Parameter(Mandatory)][string]$Actual,
            [Parameter(Mandatory)][string]$Name
        )

        $expectedHash = Get-JsonHash -Folder $Expected
        $actualHash = Get-JsonHash -Folder $Actual
        $expectedHash.Count | Should -BeGreaterThan 0 -Because "$Name must not be an empty catalog"
        ($actualHash.Keys -join "`n") | Should -BeExactly ($expectedHash.Keys -join "`n") -Because "$Name must hold the same files"
        foreach ($relative in $expectedHash.Keys) {
            $actualHash[$relative] | Should -BeExactly $expectedHash[$relative] -Because "$Name/$relative must be byte-identical"
        }
    }

    function Get-PublishState {
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param()

        $command = Get-Command -Name 'dotnet' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $command) {
            return [pscustomobject]@{ Usable = $false; Reason = 'the dotnet command is not on PATH' }
        }
        $assets = Join-Path (Split-Path -Parent $script:AppProject) 'obj' 'project.assets.json'
        if (-not (Test-Path -LiteralPath $assets -PathType Leaf)) {
            return [pscustomobject]@{ Usable = $false; Reason = 'the control plane is not restored and the publish runs with --no-restore' }
        }
        [pscustomobject]@{ Usable = $true; Reason = '' }
    }

    $script:PublishState = Get-PublishState
}

Describe 'Catalog copies and publish' {
    It 'keeps both generated catalog copies current with -Check' {
        foreach ($sync in @($script:SyncStage, $script:SyncScan)) {
            $run = Invoke-Native -FilePath $script:Pwsh -Argument @('-NoProfile', '-NonInteractive', '-File', $sync, '-Check')
            $run.ExitCode | Should -Be 0 -Because (($run.Line -join ' | '))
            @($run.Line | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Should -BeNullOrEmpty
        }
    }

    It 'publishes all four catalog folders byte for byte into a temporary output' {
        if (-not $script:PublishState.Usable) {
            Set-ItResult -Skipped -Because "skipped: dotnet publish is not possible ($($script:PublishState.Reason))"
            return
        }

        $output = Join-Path $TestDrive 'publish'
        $run = Invoke-Native -FilePath 'dotnet' -Argument @(
            'publish', $script:AppProject,
            '--configuration', 'Release',
            '--no-restore',
            '--output', $output,
            '--nologo',
            '-v', 'q'
        )
        $run.ExitCode | Should -Be 0 -Because (($run.Line | Select-Object -Last 20) -join ' | ')

        Assert-FolderCopy -Name 'stage-modules' -Expected $script:StageDescriptorRoot -Actual (Join-Path $output 'Catalog' 'stage-modules')
        Assert-FolderCopy -Name 'scenarios' -Expected $script:ScenarioRoot -Actual (Join-Path $output 'Catalog' 'scenarios')
        Assert-FolderCopy -Name 'demo-results' -Expected $script:DemoResultsRoot -Actual (Join-Path $output 'Catalog' 'demo-results')
        Assert-FolderCopy -Name 'scan-engines' -Expected $script:ScanDescriptorRoot -Actual (Join-Path $output 'Catalog' 'scan-engines')
    }
}
