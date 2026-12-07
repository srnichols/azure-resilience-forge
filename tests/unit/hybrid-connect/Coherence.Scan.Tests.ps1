#Requires -Version 7.4
#Requires -Modules Pester

# The hybrid-connect file scans read the retained public source, descriptors, fixtures and tests, with a proof that each rule refuses made-up bad input.
#   - Registry reader: no code, descriptor, fixture or test file defines, copies or parses the registry of measurement names.
#   - Container metadata: no metadata name that the one mapping returns, other than a tag name, and no fragment of the name rule, outside the stub of the kit and the scans.
#   - Preview: a preview source or item exists only with the option allowPreviewSources and is labelled preview; no script uses the Run Command of Azure Arc.
# The files are read from the file system, so the suite needs no git history. Nothing here reaches Azure.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    . (Join-Path $PSScriptRoot 'Coherence.Support.ps1')
    # What the file loads is put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($name in @('ForgeRunTag', 'ConnectRecommend', 'IngestPath')) { Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop }
    $script:GroupFile = @(Get-CoherenceGroupFile -RepoRoot $script:RepoRoot)
    $script:Surface = Register-ContainerMetadataSurface
    $script:Self = [System.IO.Path]::GetFullPath($PSCommandPath)

    function Get-GroupRelative {
        param([Parameter(Mandatory)][string]$Path)
        [System.IO.Path]::GetRelativePath($script:RepoRoot, $Path).Replace('\', '/')
    }
}

AfterAll {
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'the group file list that these scans read' {

    It 'holds the code, the descriptors, the fixtures and the tests of the group and none of its documents' {
        $relative = @($script:GroupFile | ForEach-Object { Get-GroupRelative -Path $_ })
        $relative.Count | Should -Be 119
        foreach ($expected in @('src/scripts/dr-pipeline/lib/ConnectCommon.psm1', 'src/manifests/catalog/stage-modules/restore/mars-restore.json', 'tests/hybrid-connect/_common.ps1', 'tests/hybrid-connect/fixtures/chain/plan.json', 'tests/unit/hybrid-connect/Coherence.Scan.Tests.ps1')) {
            $relative | Should -Contain $expected
        }
        @($relative | Where-Object { $_ -match '\.md\z|^docs/|^artifacts/' }) | Should -HaveCount 0
    }
}

Describe 'registry reader: the group holds no reader, copy or table parser of the measurement registry' {

    It 'finds none in any file of the group' {
        { Assert-NoRegistryReaderCopy -Path $script:GroupFile } | Should -Not -Throw
    }

    It 'refuses a planted file that <Case>' -ForEach @(
        @{ Case = 'defines a function named like the one reader'; Text = ('function Get-Canonical' + "MeasurementName { }`n"); Hit = 'defines Get-CanonicalMeasurementName' }
        @{ Case = 'holds the heading of the measurement table'; Text = ('# Canonical measurement ' + "names`n"); Hit = 'holds the heading of the measurement table' }
        @{ Case = 'names the registry file'; Text = ('$p = ' + "'canonical-" + "registry.json'`n"); Hit = 'names the registry file' }
    ) {
        $folder = Join-Path $TestDrive 'planted-registry'
        $null = New-Item -ItemType Directory -Path $folder -Force
        $file = Join-Path $folder 'Planted.ps1'
        [System.IO.File]::WriteAllText($file, $Text)
        { Assert-NoRegistryReaderCopy -Path $file -RepoRoot $TestDrive } | Should -Throw -ExpectedMessage "*$Hit*"
    }

    It 'accepts a planted file that only calls the one reader' {
        $file = Join-Path $TestDrive 'Calls.ps1'
        [System.IO.File]::WriteAllText($file, "`$rows = Get-Canonical" + "MeasurementName`n")
        { Assert-NoRegistryReaderCopy -Path $file -RepoRoot $TestDrive } | Should -Not -Throw
    }
}

Describe 'container metadata: no metadata name, no fragment of the name rule and one mapping' {

    BeforeAll {
        $tag = Get-ForgeRunTag -RunId 'dr-20261110-0a1b2c3d' -TtlMinutes 60 -Now ([datetime]::new(2026, 11, 10, 18, 0, 0, [System.DateTimeKind]::Utc)) -Role 'probe' -Lab 'probe'
        $mapped = ConvertTo-ContainerMetadata -RunTag $tag
        $script:TagName = @($tag.Keys | ForEach-Object { [string]$_ })
        $script:MetadataName = @($mapped.Keys | ForEach-Object { [string]$_ } | Where-Object { $_ -cnotin $script:TagName })
        # The helper stub and these scan files spell names on purpose.
        $script:Exempt = @('tests/hybrid-connect/_common.ps1', 'tests/unit/hybrid-connect/CleanupHandler.Tests.ps1', 'tests/unit/hybrid-connect/Coherence.Scan.Tests.ps1', 'tests/unit/hybrid-connect/Coherence.Support.ps1')
    }

    It 'asks the shared mapping for the names and uses the real metadata surface' {
        $script:Surface | Should -BeExactly 'real'
        $script:MetadataName.Count | Should -BeGreaterThan 2
        foreach ($name in $script:MetadataName) { $name | Should -Not -Match '-' }
    }

    It 'finds no such name and no fragment of the name rule in any file of the group but the stub and the scans' {
        $hit = [System.Collections.Generic.List[string]]::new()
        foreach ($file in $script:GroupFile) {
            $relative = Get-GroupRelative -Path $file
            if ($relative -in $script:Exempt) { continue }
            $problem = Get-CoherenceMetadataProblem -Text ([System.IO.File]::ReadAllText($file)) -MetadataName $script:MetadataName
            foreach ($entry in $problem) { $hit.Add("${relative}: $entry") }
        }
        @($hit) | Should -HaveCount 0 -Because ($hit -join '; ')
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a metadata name in the text of a file'; Make = { param($Name) "`$key = '$($Name[0])'" }; Hit = 'holds a metadata name' }
        @{ Case = 'a metadata name in another letter case'; Make = { param($Name) "`$key = '$($Name[0].ToUpperInvariant())'" }; Hit = 'holds a metadata name' }
        @{ Case = 'the fragment of the name rule'; Make = { ('$rule = ' + "'^[A-Za-z" + '_][A-Za-z' + "0-9_]*'") }; Hit = 'holds a name-rule fragment' }
        @{ Case = 'the fragment of the name rule with the classes in the other order of letters'; Make = { ('$rule = ' + "'^[a-zA-Z" + '_][a-zA-Z' + "0-9_]*'") }; Hit = 'holds a name-rule fragment' }
    ) {
        $text = & $Make $script:MetadataName
        (Get-CoherenceMetadataProblem -Text $text -MetadataName $script:MetadataName) -join ';' | Should -Match ([regex]::Escape($Hit))
    }

    It 'accepts <Case>' -ForEach @(
        @{ Case = 'the tag names themselves'; Text = "`$t = @{ 'forge-expires-utc' = 'x'; 'forge-ttl-minutes' = 'y'; drillId = 'z' }" }
        @{ Case = 'a class that other rules of the group use (a token, a resource group name)'; Text = ('$r = ' + "'^[A-Za-z" + '0-9_-]{1,64}\z' + "'") }
        @{ Case = 'an empty file'; Text = '' }
    ) {
        (Get-CoherenceMetadataProblem -Text $Text -MetadataName $script:MetadataName) | Should -BeNullOrEmpty
    }

    It 'has the provider ask the one mapping and check every key with the one name check, and the handler ask the mapping for the keys that it reads' {
        $provider = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'mars-restore.ps1'))
        $handler = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'connect-staging-container.ps1'))
        $call = {
            param([string]$Text, [string]$Name)
            $wanted = $Name
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq $wanted }, $true)).Count
        }
        (& $call $provider 'ConvertTo-ContainerMetadata') | Should -BeGreaterThan 0
        (& $call $provider 'Assert-ContainerMetadataName') | Should -BeGreaterThan 0
        (& $call $handler 'ConvertTo-ContainerMetadata') | Should -BeGreaterThan 0
        (& $call $handler 'Add-RestoreCleanupRef') | Should -Be 0
    }

}

Describe 'preview: a preview source or item needs the option allowPreviewSources and is labelled preview' {

    It 'gives no path for a preview Storage Mover source without the option, and says so' -ForEach @(
        @{ Kind = 'gcs-bucket' }
        @{ Kind = 'fsx-smb-share' }
    ) {
        $answer = Get-IngestPathRecommendation -Source @{ kind = $Kind }
        $answer.recommendation | Should -BeExactly 'none'
        @($answer.findings | ForEach-Object { $_.id }) | Should -Contain 'preview-source-disabled'
    }

    It 'gives a path labelled preview for the same sources with the option' -ForEach @(
        @{ Kind = 'gcs-bucket' }
        @{ Kind = 'fsx-smb-share' }
    ) {
        $answer = Get-IngestPathRecommendation -Source @{ kind = $Kind } -Options @{ allowPreviewSources = $true }
        $answer.recommendation | Should -BeExactly 'azure-storage-mover'
        $answer.maturity | Should -BeExactly 'preview'
    }

    It 'lists the two preview items of the recommender only with the option, labels them preview and never makes one a step' {
        $path = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'recommend' 'synthetic' 'everything.json'
        $report = Read-ConnectRecommendReport -Path $path
        $off = Get-ConnectRecommendation -Report $report -Options @{}
        $on = Get-ConnectRecommendation -Report $report -Options @{ allowPreviewSources = $true }
        @($off.optional | Where-Object { $_.maturity -ceq 'preview' }) | Should -HaveCount 0
        $preview = @($on.optional | Where-Object { $_.maturity -ceq 'preview' } | ForEach-Object { $_.id } | Sort-Object)
        ($preview -join ',') | Should -BeExactly 'arc-sql-backup,storage-mover-preview-sources'
        @($off.steps + $on.steps | Where-Object { $_.maturity -ceq 'preview' }) | Should -HaveCount 0
        @($off.steps | ForEach-Object { $_.id }) | Should -Be @($on.steps | ForEach-Object { $_.id })
    }
}

Describe 'preview: no script of the group uses the Run Command of Azure Arc' {

    It 'finds no use of it in any PowerShell script or module of the group' {
        $hit = [System.Collections.Generic.List[string]]::new()
        foreach ($file in $script:GroupFile) {
            $relative = Get-GroupRelative -Path $file
            if ($relative -notmatch '\.(ps1|psm1)\z' -or $relative -in @('tests/unit/hybrid-connect/Coherence.Support.ps1', 'tests/unit/hybrid-connect/Coherence.Scan.Tests.ps1')) { continue }
            foreach ($entry in @(Get-CoherenceArcRunCommandProblem -Text ([System.IO.File]::ReadAllText($file)))) { $hit.Add("${relative}: $entry") }
        }
        @($hit) | Should -HaveCount 0 -Because ($hit -join '; ')
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'the resource type of the run commands of an Arc machine'; Text = '$u = "/subscriptions/x/resourceGroups/g/providers/Microsoft.HybridCompute/machines/m/runCommands/r?api-version=1"'; Expect = 'the resource type of an Arc machine run command' }
        @{ Case = 'the run commands of the Arc service below a location, which only the REST path rule sees'; Text = '$u = "/providers/Microsoft.HybridCompute/locations/l/runCommands/r"'; Expect = 'an Arc run command in the REST path' }
        @{ Case = 'az connectedmachine run-command'; Text = 'az connectedmachine run-command create --name r'; Expect = 'az connectedmachine run-command' }
        @{ Case = 'az connectedmachine run-command in capital letters'; Text = 'AZ CONNECTEDMACHINE RUN-COMMAND create --name r'; Expect = 'az connectedmachine run-command' }
        @{ Case = 'the cmdlet that creates an Arc run command'; Text = 'New-AzConnectedMachineRunCommand -MachineName m'; Expect = 'a connectedmachine run command cmdlet' }
        @{ Case = 'the cmdlet that reads an Arc run command'; Text = 'Get-AzConnectedMachineRunCommand -MachineName m'; Expect = 'a connectedmachine run command cmdlet' }
        @{ Case = 'the cmdlet that removes an Arc run command'; Text = 'Remove-AzConnectedMachineRunCommand -MachineName m'; Expect = 'a connectedmachine run command cmdlet' }
        @{ Case = 'the cmdlet that updates an Arc run command'; Text = 'Update-AzConnectedMachineRunCommand -MachineName m'; Expect = 'a connectedmachine run command cmdlet' }
        @{ Case = 'the cmdlet that invokes an Arc run command'; Text = 'Invoke-AzConnectedMachineRunCommand -MachineName m'; Expect = 'a connectedmachine run command cmdlet' }
    ) {
        (Get-CoherenceArcRunCommandProblem -Text $Text) -join ';' | Should -Match ([regex]::Escape($Expect))
    }

    It 'accepts the Run Command of an Azure VM and the Arc agent commands' -ForEach @(
        @{ Text = '$u = "$host/providers/Microsoft.Compute/virtualMachines/vm-1/runCommand?api-version=2026-04-01"' }
        @{ Text = '$u = "$host/providers/Microsoft.Compute/virtualMachines/vm-1/runCommands/r1?api-version=2026-04-01"' }
        @{ Text = 'azcmagent show -j; azcmagent check --json' }
    ) {
        @(Get-CoherenceArcRunCommandProblem -Text $Text) | Should -HaveCount 0
    }
}
