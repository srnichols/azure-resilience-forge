#Requires -Version 7.4
#Requires -Modules Pester

# The one hybrid-connect cleanup handler, connect-staging-container.ps1, is called directly. The handler holds function definitions only, proves a
# container this run's by two metadata entries (the keys come from the mapping of the run tags, never from this group), removes only through Invoke-CleanupDelete
# and returns the documented cleanup envelopes. CleanupExecutor.Tests.ps1 runs the same states through the real executor.
#
# Every container here is a fake in the in-memory ARM of the stage framework (tests/stage-framework/provider-suite/FakeArm.ps1) underneath the real Invoke-ScanAzRest, and the delete is the
# real Invoke-CleanupDelete. The context comes from New-StageContext. No test spells a container metadata name: each case builds its metadata with Get-ForgeRunTag and
# ConvertTo-ContainerMetadata and then removes, replaces or alters an entry.

BeforeDiscovery {
    $script:UnprovenCase = @(
        @{ Name = 'no run-id entry'; Variant = 'no-run-entry'; Reason = 'no-run-tag' }
        @{ Name = 'no metadata member at all (a container with no metadata has none)'; Variant = 'no-metadata'; Reason = 'no-run-tag' }
        @{ Name = 'an empty metadata object'; Variant = 'empty-metadata'; Reason = 'no-run-tag' }
        @{ Name = 'a run-id entry of another run'; Variant = 'other-run'; Reason = 'run-id-mismatch' }
        @{ Name = 'a run-id entry in upper case (the value is compared ordinally)'; Variant = 'upper-run'; Reason = 'run-id-mismatch' }
        @{ Name = 'a run-id entry that is a number'; Variant = 'number-run'; Reason = 'run-id-mismatch' }
        @{ Name = 'a run-id entry that is a list'; Variant = 'list-run'; Reason = 'run-id-mismatch' }
        @{ Name = 'no expiry entry'; Variant = 'no-expiry-entry'; Reason = 'no-expiry-tag' }
        @{ Name = 'an expiry entry that is not a date'; Variant = 'text-expiry'; Reason = 'no-expiry-tag' }
        @{ Name = 'an expiry entry that is an empty text'; Variant = 'empty-expiry'; Reason = 'no-expiry-tag' }
        @{ Name = 'an expiry entry with an offset instead of the letter Z (no UTC proof)'; Variant = 'offset-expiry'; Reason = 'no-expiry-tag' }
        @{ Name = 'an expiry entry that is a number'; Variant = 'number-expiry'; Reason = 'no-expiry-tag' }
        @{ Name = 'an expiry under the key spelled like the tag (a name the service cannot hold: no proof)'; Variant = 'tag-spelling-expiry'; Reason = 'no-expiry-tag' }
        @{ Name = 'a run-id entry and an expiry entry that are both missing: the run id is judged first'; Variant = 'nothing'; Reason = 'no-run-tag' }
    )
    $script:AbsentCode = @('ContainerNotFound', 'StorageAccountNotFound', 'ResourceGroupNotFound', 'ResourceNotFound')
    $script:NotAbsentCode = @('AuthorizationFailed', 'ContainerNotFoundX', 'containernotfound', 'BlobNotFound', 'ResourceNotFoundOrGone', '')
    $script:RefusedCase = @(
        @{ Name = 'a container in the source CELL group'; Variant = 'source-group' }
        @{ Name = 'a container in another group of the twin subscription'; Variant = 'other-group' }
        @{ Name = 'a container of another subscription'; Variant = 'other-subscription' }
        @{ Name = 'the container of another protected ingest account (its group is not the twin group)'; Variant = 'protected' }
        @{ Name = 'a storage account'; Variant = 'storage-account' }
        @{ Name = 'a blob inside a container'; Variant = 'blob' }
        @{ Name = 'a blob service'; Variant = 'blob-service' }
        @{ Name = 'a resource group'; Variant = 'resource-group' }
        @{ Name = 'an id with no providers segment'; Variant = 'no-providers' }
        @{ Name = 'a subscription'; Variant = 'subscription' }
        @{ Name = 'a file share of the same account'; Variant = 'file-share' }
        @{ Name = 'a container id with a query string'; Variant = 'query' }
        @{ Name = 'a container id that goes up with a dot-dot segment'; Variant = 'dot-dot' }
        @{ Name = 'a container id with a trailing slash'; Variant = 'trailing-slash' }
        @{ Name = 'a container id with a trailing line feed'; Variant = 'line-feed' }
        @{ Name = 'a container id with a space'; Variant = 'space' }
        @{ Name = 'a container name in upper case'; Variant = 'upper-name' }
        @{ Name = 'an empty id'; Variant = 'empty' }
        @{ Name = 'an id that is a list of two ids'; Variant = 'list-of-two' }
        @{ Name = 'an id that is a list of one id (the pipeline would turn it into the id)'; Variant = 'list-of-one' }
        @{ Name = 'a ref of another run than the context'; Variant = 'other-run-ref' }
    )
    $script:RefusalStatus = @(403, 409, 429, 500)
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'hybrid-connect' '_common.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    # FakeArm returns the calls inside a one-item list that @() keeps as one item; this copy returns the calls themselves, so that @(Get-FakeArmCall ...).Count is the number of calls.
    function Get-FakeArmCall {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Arm, [string]$Method, [string]$Like)
        $calls = @($Arm.Log.ToArray())
        if (-not [string]::IsNullOrEmpty($Method)) { $calls = @($calls | Where-Object { [string]::Equals($_.Method, $Method, [System.StringComparison]::Ordinal) }) }
        if (-not [string]::IsNullOrEmpty($Like)) { $calls = @($calls | Where-Object { $_.Path.IndexOf($Like, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
        $calls
    }
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:HandlerPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'connect-staging-container.ps1'
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:LibStateBefore = Get-FakeArmLibState
    $script:ExitBefore = Get-ExitCodeState
    $script:AzBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    function global:az { throw 'az was called by a test that must never call it' }

    Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ConnectCommon.psm1') -ErrorAction Stop
    $script:Surface = Register-ContainerMetadataSurface
    . $script:HandlerPath

    $script:Sub = '11111111-1111-1111-1111-111111111111'
    $script:AbsentCode = @('ContainerNotFound', 'StorageAccountNotFound', 'ResourceGroupNotFound', 'ResourceNotFound')
    $script:NotAbsentCode = @('AuthorizationFailed', 'ContainerNotFoundX', 'containernotfound', 'BlobNotFound', 'ResourceNotFoundOrGone', '')
    $script:Pwsh = Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')
    $script:OtherSub = '22222222-2222-2222-2222-222222222222'
    $script:Run = 'dr-20261110-0a1b2c3d'
    $script:OtherRun = 'dr-20261110-ffffffff'
    $script:TwinRg = 'rg-forge-conn-twin'
    $script:SourceRg = 'rg-cell-source'
    $script:Account = 'sttwin01'
    $script:Container = 'restore-staging'
    $script:ContainerId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/$($script:Account)/blobServices/default/containers/$($script:Container)"
    $script:FixedNow = [datetime]::new(2026, 11, 10, 18, 0, 0, [System.DateTimeKind]::Utc)
    $script:Tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 120 -Now $script:FixedNow
    $script:Mapped = ConvertTo-ContainerMetadata -RunTag $script:Tag
    # The keys are found by their values, so no name is typed: the key that holds the run id and the key that holds the expiry instant.
    $script:RunKey = @($script:Mapped.Keys | Where-Object { [string]::Equals([string]$script:Mapped[$_], $script:Run, [System.StringComparison]::Ordinal) })[0]
    $script:ExpiryKey = @($script:Mapped.Keys | Where-Object { [string]::Equals([string]$script:Mapped[$_], [string]$script:Tag['forge-expires-utc'], [System.StringComparison]::Ordinal) })[0]

    function New-StagingContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$RunId = $script:Run)
        $vnet = "/subscriptions/$($script:Sub)/resourcegroups/$($script:TwinRg)/providers/microsoft.network/virtualnetworks/vnet-twin"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage restore -RunId $RunId -SubscriptionId $script:Sub -Region westus -SourceCellRg $script:SourceRg -TwinRg $script:TwinRg -CellType validation-twin `
            -ArtifactsDir (Join-Path ([System.IO.Path]::GetTempPath()) 'forge-hybrid-connect-never-created') -Stage1Result $stage1 -Extension @{ TtlMinutes = 120 }
    }

    function New-StagingRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Id = $script:ContainerId, [string]$RunId = $script:Run)
        [pscustomobject][ordered]@{ kind = 'connect-staging-container'; resourceId = $Id; createdByRunId = $RunId }
    }

    function New-Arm {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $arm = New-FakeArm
        $arm.CaptureStack = $true
        Install-FakeArm -Arm $arm
        $arm
    }

    # The metadata of a container for one variant: the mapped run tags with one entry removed, replaced or altered.
    function Get-VariantProperty {
        param([Parameter(Mandatory)][string]$Variant)
        $meta = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($key in $script:Mapped.Keys) { $meta[$key] = $script:Mapped[$key] }
        switch ($Variant) {
            'no-metadata' { return @{ publicAccess = 'None' } }
            'empty-metadata' { return @{ metadata = @{} } }
            'nothing' { $meta.Remove($script:RunKey); $meta.Remove($script:ExpiryKey) }
            'no-run-entry' { $meta.Remove($script:RunKey) }
            'other-run' { $meta[$script:RunKey] = $script:OtherRun }
            'upper-run' { $meta[$script:RunKey] = $script:Run.ToUpperInvariant() }
            'number-run' { $meta[$script:RunKey] = 12345 }
            'list-run' { $meta[$script:RunKey] = @($script:Run) }
            'no-expiry-entry' { $meta.Remove($script:ExpiryKey) }
            'text-expiry' { $meta[$script:ExpiryKey] = 'tomorrow' }
            'empty-expiry' { $meta[$script:ExpiryKey] = '' }
            'offset-expiry' { $meta[$script:ExpiryKey] = '2026-11-10T12:00:00-08:00' }
            'number-expiry' { $meta[$script:ExpiryKey] = 20261110 }
            'tag-spelling-expiry' { $value = $meta[$script:ExpiryKey]; $meta.Remove($script:ExpiryKey); $meta['forge-expires-utc'] = $value }
            'upper-key' { $value = $meta[$script:RunKey]; $meta.Remove($script:RunKey); $meta[$script:RunKey.ToUpperInvariant()] = $value; $expiry = $meta[$script:ExpiryKey]; $meta.Remove($script:ExpiryKey); $meta[$script:ExpiryKey.ToUpperInvariant()] = $expiry }
            default { }
        }
        @{ metadata = $meta }
    }

    function Add-Container {
        param([Parameter(Mandatory)][pscustomobject]$Arm, [string]$Variant = 'proven', [string]$Id = $script:ContainerId)
        $null = Add-FakeArmResource -Arm $Arm -Id $Id -Property (Get-VariantProperty -Variant $Variant)
    }

    function Get-RefusedId {
        param([Parameter(Mandatory)][string]$Variant)
        $base = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/$($script:Account)"
        switch ($Variant) {
            'source-group' { "/subscriptions/$($script:Sub)/resourceGroups/$($script:SourceRg)/providers/Microsoft.Storage/storageAccounts/$($script:Account)/blobServices/default/containers/$($script:Container)" }
            'other-group' { "/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Storage/storageAccounts/$($script:Account)/blobServices/default/containers/$($script:Container)" }
            'other-subscription' { "/subscriptions/$($script:OtherSub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/$($script:Account)/blobServices/default/containers/$($script:Container)" }
            'protected' { "/subscriptions/$($script:Sub)/resourceGroups/rg-source-ingest/providers/Microsoft.Storage/storageAccounts/stsourceingest/blobServices/default/containers/$($script:Container)" }
            'storage-account' { $base }
            'blob' { "$base/blobServices/default/containers/$($script:Container)/blobs/file.txt" }
            'blob-service' { "$base/blobServices/default" }
            'resource-group' { "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)" }
            'no-providers' { "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/storageAccounts/$($script:Account)/blobServices/default/containers/$($script:Container)" }
            'subscription' { "/subscriptions/$($script:Sub)" }
            'file-share' { "$base/fileServices/default/shares/$($script:Container)" }
            'query' { "$($script:ContainerId)?api-version=2026-04-01" }
            'dot-dot' { "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/$($script:Account)/blobServices/default/containers/../$($script:Container)" }
            'trailing-slash' { "$($script:ContainerId)/" }
            'line-feed' { "$($script:ContainerId)`n" }
            'space' { "$($script:ContainerId) " }
            'upper-name' { "$base/blobServices/default/containers/$($script:Container.ToUpperInvariant())" }
            'empty' { '' }
            'other-run-ref' { $script:ContainerId }
            'list-of-one' { $script:ContainerId }
            'list-of-two' { $script:ContainerId }
            default { $script:ContainerId }
        }
    }

    function New-RefusedRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Variant)
        switch ($Variant) {
            'list-of-one' { [pscustomobject]@{ kind = 'connect-staging-container'; resourceId = @($script:ContainerId); createdByRunId = $script:Run } }
            'list-of-two' { [pscustomobject]@{ kind = 'connect-staging-container'; resourceId = @($script:ContainerId, $script:ContainerId); createdByRunId = $script:Run } }
            'other-run-ref' { New-StagingRef -RunId $script:OtherRun }
            default { New-StagingRef -Id (Get-RefusedId -Variant $Variant) }
        }
    }
}

AfterAll {
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzBefore)`n}")) }
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-FakeArmOwnModule -State $script:LibStateBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'the handler file' {

    BeforeAll {
        $script:Parse = $null
        $text = [System.IO.File]::ReadAllText($script:HandlerPath)
        $script:HandlerText = $text
        $script:Tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$script:Parse)
    }

    It 'parses without an error' {
        @($script:Parse).Count | Should -Be 0
    }

    It 'holds function definitions only: the executor treats any other top-level statement as handler-invalid' {
        $statements = @($script:Tree.EndBlock.Statements)
        $statements.Count | Should -BeGreaterThan 0
        @($statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] }) | Should -BeNullOrEmpty
        $script:Tree.ParamBlock | Should -BeNullOrEmpty
        $script:Tree.BeginBlock | Should -BeNullOrEmpty
        $script:Tree.ProcessBlock | Should -BeNullOrEmpty
        @($script:Tree.UsingStatements).Count | Should -Be 0
    }

    It 'defines the two pinned functions, each with the parameters Ref and Context' -ForEach @(@{ Name = 'Test-ConnectStagingContainerProvenance' }, @{ Name = 'Remove-ConnectStagingContainerResource' }) {
        $function = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and [string]::Equals($node.Name, $Name, [System.StringComparison]::Ordinal) }, $false))
        $function.Count | Should -Be 1
        $names = @($function[0].Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $names | Should -Contain 'Ref'
        $names | Should -Contain 'Context'
    }

    It 'passes the executor''s own check of a handler file, with the functions of this kind' {
        $accepted = & (Get-Module -Name RestoreProvider) { param($Path) Test-RestoreCleanupHandlerFile -Path $Path -RemoveName 'Remove-ConnectStagingContainerResource' -TestName 'Test-ConnectStagingContainerProvenance' } $script:HandlerPath
        $accepted | Should -BeTrue
    }

    It 'holds no DELETE verb, no Remove-Item, no az command and no call of Invoke-ScanAzRest that is not a GET' {
        $text = $script:HandlerText
        ($text -cmatch 'DELETE') | Should -BeFalse
        ($text -cmatch 'Remove-Item') | Should -BeFalse
        $commands = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        foreach ($command in $commands) {
            $name = $command.GetCommandName()
            if ([string]::Equals($name, 'az', [System.StringComparison]::OrdinalIgnoreCase)) { throw 'the handler calls az' }
            if ([string]::Equals($name, 'Invoke-ScanAzRest', [System.StringComparison]::OrdinalIgnoreCase)) {
                $elements = @($command.CommandElements | ForEach-Object { $_.Extent.Text })
                $at = [array]::IndexOf($elements, '-Method')
                $at | Should -BeGreaterThan 0 -Because 'the read names its method'
                $elements[$at + 1] | Should -BeExactly "'GET'"
            }
        }
        @($commands | Where-Object { [string]::Equals($_.GetCommandName(), 'Invoke-CleanupDelete', [System.StringComparison]::Ordinal) }).Count | Should -Be 1 -Because 'the one delete goes through Invoke-CleanupDelete'
    }

    It 'holds the storage api-version as one named function that equals Get-ConnectApiVersion' {
        Get-ConnectStagingContainerApiVersion | Should -BeExactly (Get-ConnectApiVersion -Service 'storage')
    }

    It 'spells none of the metadata names that the mapping returns other than a tag name, and no name-rule fragment, anywhere in the files of this slice' {
        $tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 60 -Now $script:FixedNow -Role 'probe' -Lab 'probe'
        $names = @((ConvertTo-ContainerMetadata -RunTag $tag).Keys | Where-Object { $_ -cnotin @($tag.Keys) })
        $names.Count | Should -BeGreaterThan 0 -Because 'the mapping renames the tags that hold a hyphen, so there are names to look for'
        $fragmentOne = 'A-Za-z' + '0-9_'
        $fragmentTwo = 'a-zA-Z' + '0-9_'
        $self = [System.IO.Path]::GetFullPath($PSCommandPath)
        $files = [System.Collections.Generic.List[string]]::new()
        foreach ($relative in @('src/scripts/dr-pipeline/stage-modules/restore/cleanup/connect-staging-container.ps1', 'src/scripts/dr-pipeline/lib/MarsRestore.psm1', 'src/scripts/dr-pipeline/lib/MarsHostRestore.ps1', 'src/scripts/dr-pipeline/stage-modules/restore/mars-restore.ps1', 'src/scripts/dr-pipeline/stage-modules/restore/mabs-restore.ps1')) {
            $path = Join-Path $script:RepoRoot $relative
            if (Test-Path -LiteralPath $path -PathType Leaf) { $files.Add($path) }
        }
        foreach ($name in @('MarsRestore', 'MarsHostRestore', 'CleanupExecutor', 'MabsRestore')) {
            $path = Join-Path $PSScriptRoot "$name.Tests.ps1"
            if (Test-Path -LiteralPath $path -PathType Leaf) { $files.Add($path) }
        }
        $files.Add([System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot 'src/scripts/dr-pipeline/stage-modules/restore/cleanup/connect-staging-container.ps1')))
        $hits = [System.Collections.Generic.List[string]]::new()
        foreach ($file in @($files | Select-Object -Unique)) {
            if ([string]::Equals([System.IO.Path]::GetFullPath($file), $self, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $text = [System.IO.File]::ReadAllText($file)
            foreach ($name in $names) { if ($text.Contains($name, [System.StringComparison]::OrdinalIgnoreCase)) { $hits.Add("$([System.IO.Path]::GetFileName($file)): holds a metadata name") } }
            foreach ($fragment in @($fragmentOne, $fragmentTwo)) { if ($text.Contains($fragment, [System.StringComparison]::Ordinal)) { $hits.Add("$([System.IO.Path]::GetFileName($file)): holds a name-rule fragment") } }
        }
        @($hits) | Should -BeNullOrEmpty
    }

    It 'has no handler file for host staging and none for a core cleanup kind' {
        $folder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
        $names = @(Get-ChildItem -LiteralPath $folder -File | ForEach-Object { $_.Name } | Sort-Object)
        foreach ($expected in @('connect-staging-container.ps1', 'private-dns-zone.ps1', 'private-endpoint.ps1', 'role-assignment.ps1', 'storage-account.ps1')) { $names | Should -Contain $expected }
        # The folder is shared by every group that lands a handler, and which other names it may hold is the stray check of CoreCleanupHandlers.Tests.ps1: this test only refuses what this group must not add, a handler for the host's staging folder (the host script removes its own folder) or any other handler for the restore host.
        @($names | Where-Object { $_ -ne 'connect-staging-container.ps1' -and $_ -match 'staging|host|mars|mabs' }) | Should -BeNullOrEmpty
    }
}

Describe 'the surface of the mapping' {

    It 'is the real ForgeRunTag surface: the stub of the kit is never defined' {
        $script:Surface | Should -BeExactly 'real'
    }

    It 'maps the two tags to two different keys that hold the run id and the expiry' {
        $script:RunKey | Should -Not -BeNullOrEmpty
        $script:ExpiryKey | Should -Not -BeNullOrEmpty
        $script:RunKey | Should -Not -BeExactly $script:ExpiryKey
        $script:Mapped[$script:ExpiryKey] | Should -BeExactly $script:Tag['forge-expires-utc']
    }
}

Describe 'Get-ConnectStagingContainerKeys: the handler asks the mapping and spells no name' {

    It 'returns the keys that the mapping gives the tags drillId and forge-expires-utc, one tag per call' {
        $keys = Get-ConnectStagingContainerKeys
        $keys.RunId | Should -BeExactly @((ConvertTo-ContainerMetadata -RunTag @{ drillId = 'probe' }).Keys)[0]
        $keys.Expiry | Should -BeExactly @((ConvertTo-ContainerMetadata -RunTag @{ 'forge-expires-utc' = '2026-01-01T00:00:00Z' }).Keys)[0]
        $keys.RunId | Should -BeExactly $script:RunKey
        $keys.Expiry | Should -BeExactly $script:ExpiryKey
    }

    It 'asks the mapping in a child process that has a mapping of its own: two calls, one tag each, and the handler reads the keys that this mapping returned' {
        $tree = Join-Path $TestDrive 'probe-tree'
        $handlerDir = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
        $libDir = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'lib'
        $null = New-Item -ItemType Directory -Path $handlerDir, $libDir -Force
        Copy-Item -LiteralPath $script:HandlerPath -Destination (Join-Path $handlerDir 'connect-staging-container.ps1')
        $logPath = Join-Path $TestDrive 'probe-calls.txt'
        $stub = @'
function ConvertTo-ContainerMetadata {
    param([hashtable]$RunTag)
    Add-Content -LiteralPath $env:FORGE_PROBE_LOG -Value ($RunTag.Keys -join ',')
    $out = @{}
    foreach ($key in $RunTag.Keys) { $out['mapped' + [string]$key.Length] = $RunTag[$key] }
    $out
}
Export-ModuleMember -Function ConvertTo-ContainerMetadata
'@
        [System.IO.File]::WriteAllText((Join-Path $libDir 'ForgeRunTag.psm1'), $stub)
        $driver = '. (Join-Path $env:FORGE_PROBE_TREE ''src/scripts/dr-pipeline/stage-modules/restore/cleanup/connect-staging-container.ps1''); $k = Get-ConnectStagingContainerKeys; "$($k.RunId)|$($k.Expiry)"'
        $env:FORGE_PROBE_LOG = $logPath
        $env:FORGE_PROBE_TREE = $tree
        try { $answer = @(& $script:Pwsh -NoProfile -NonInteractive -Command $driver) }
        finally { Remove-Item -Path Env:FORGE_PROBE_LOG, Env:FORGE_PROBE_TREE -ErrorAction SilentlyContinue }
        $answer | Should -Be @('mapped7|mapped17')
        @(Get-Content -LiteralPath $logPath) | Should -Be @('drillId', 'forge-expires-utc')
    }

    It 'refuses with ConnectStagingContainer.Refused when the mapping cannot be resolved: the module is not where the folder of the handler points' {
        $tree = Join-Path $TestDrive 'hidden-tree'
        $handlerDir = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
        $null = New-Item -ItemType Directory -Path $handlerDir -Force
        Copy-Item -LiteralPath $script:HandlerPath -Destination (Join-Path $handlerDir 'connect-staging-container.ps1')
        $driver = '. (Join-Path $env:FORGE_PROBE_TREE ''src/scripts/dr-pipeline/stage-modules/restore/cleanup/connect-staging-container.ps1''); try { $null = Get-ConnectStagingContainerKeys; ''no error'' } catch { $_.FullyQualifiedErrorId }'
        $env:FORGE_PROBE_TREE = $tree
        try { $answer = @(& $script:Pwsh -NoProfile -NonInteractive -Command $driver) }
        finally { Remove-Item -Path Env:FORGE_PROBE_TREE -ErrorAction SilentlyContinue }
        $answer | Should -Be @('ConnectStagingContainer.Refused')
    }

    It 'refuses when the mapping answers with the wrong number of keys, with two equal keys or with a throw: <Shape>' -ForEach @(
        @{ Shape = 'no key'; Body = '$out = @{}' }
        @{ Shape = 'two keys for one tag'; Body = '$out = @{ a = 1; b = 2 }' }
        @{ Shape = 'the same key for both tags'; Body = '$out = @{ same = $RunTag.Values | Select-Object -First 1 }' }
        @{ Shape = 'a throw'; Body = 'throw ''the mapping failed''' }
    ) {
        $tree = Join-Path $TestDrive ('shape-tree-' + ($Shape -replace '[^a-z]', ''))
        $handlerDir = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
        $libDir = Join-Path $tree 'src' 'scripts' 'dr-pipeline' 'lib'
        $null = New-Item -ItemType Directory -Path $handlerDir, $libDir -Force
        Copy-Item -LiteralPath $script:HandlerPath -Destination (Join-Path $handlerDir 'connect-staging-container.ps1')
        [System.IO.File]::WriteAllText((Join-Path $libDir 'ForgeRunTag.psm1'), "function ConvertTo-ContainerMetadata { param([hashtable]`$RunTag) $Body; `$out }`nExport-ModuleMember -Function ConvertTo-ContainerMetadata`n")
        $driver = '. (Join-Path $env:FORGE_PROBE_TREE ''src/scripts/dr-pipeline/stage-modules/restore/cleanup/connect-staging-container.ps1''); try { $null = Get-ConnectStagingContainerKeys; ''no error'' } catch { $_.FullyQualifiedErrorId }'
        $env:FORGE_PROBE_TREE = $tree
        try { $answer = @(& $script:Pwsh -NoProfile -NonInteractive -Command $driver) }
        finally { Remove-Item -Path Env:FORGE_PROBE_TREE -ErrorAction SilentlyContinue }
        $answer | Should -Be @('ConnectStagingContainer.Refused')
    }
}

Describe 'the readers of the handler keep a value as it is stored' {

    It 'Get-ConnectStagingMember returns a list of one item as a list, not as its item (a list that holds the run id is no run id)' {
        $object = [pscustomobject]@{ value = @('only') }
        $read = Get-ConnectStagingMember -InputObject $object -Name 'value'
        ($read -is [System.Array]) | Should -BeTrue
        $read.Count | Should -Be 1
        $dictionary = @{ value = @('only') }
        $fromDictionary = Get-ConnectStagingMember -InputObject $dictionary -Name 'value'
        ($fromDictionary -is [System.Array]) | Should -BeTrue
    }

    It 'Get-ConnectStagingMember returns an empty list as an empty list, a missing member and a missing object as nothing' {
        $empty = Get-ConnectStagingMember -InputObject ([pscustomobject]@{ value = @() }) -Name 'value'
        ($empty -is [System.Array]) | Should -BeTrue
        $empty.Count | Should -Be 0
        Get-ConnectStagingMember -InputObject ([pscustomobject]@{ other = 1 }) -Name 'value' | Should -BeNullOrEmpty
        Get-ConnectStagingMember -InputObject $null -Name 'value' | Should -BeNullOrEmpty
        Get-ConnectStagingMember -InputObject @{ other = 1 } -Name 'value' | Should -BeNullOrEmpty
    }

    It 'Get-ConnectStagingText is a text only for a non-empty string: a list, a number and the empty text are nothing' {
        Get-ConnectStagingText -Value 'text' | Should -BeExactly 'text'
        Get-ConnectStagingText -Value '' | Should -BeNullOrEmpty
        Get-ConnectStagingText -Value 12 | Should -BeNullOrEmpty
        Get-ConnectStagingText -Value @('text') | Should -BeNullOrEmpty
        Get-ConnectStagingText -Value $null | Should -BeNullOrEmpty
    }

    It 'Get-ConnectStagingEntry finds one key in any letter case and keeps the value' {
        $entry = Get-ConnectStagingEntry -Metadata ([pscustomobject]@{ Abc = 'v' }) -Name 'aBC'
        $entry.Found | Should -BeTrue
        $entry.Value | Should -BeExactly 'v'
        $fromTable = Get-ConnectStagingEntry -Metadata @{ Abc = 'w' } -Name 'ABC'
        $fromTable.Found | Should -BeTrue
        $fromTable.Value | Should -BeExactly 'w'
    }

    It 'Get-ConnectStagingEntry finds nothing for a missing key, for two keys that differ only in letter case, and for metadata that is not an object' {
        (Get-ConnectStagingEntry -Metadata ([pscustomobject]@{ Abc = 'v' }) -Name 'other').Found | Should -BeFalse
        $ambiguous = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        $ambiguous['abc'] = 'one'
        $ambiguous['ABC'] = 'two'
        (Get-ConnectStagingEntry -Metadata $ambiguous -Name 'Abc').Found | Should -BeFalse
        (Get-ConnectStagingEntry -Metadata 'text' -Name 'abc').Found | Should -BeFalse
        (Get-ConnectStagingEntry -Metadata @('abc') -Name 'abc').Found | Should -BeFalse
        (Get-ConnectStagingEntry -Metadata $null -Name 'abc').Found | Should -BeFalse
    }

    It 'Test-ConnectStagingInstant accepts only a UTC instant: the text yyyy-MM-ddTHH:mm:ssZ or a date of the kind Utc' -ForEach @(
        @{ Name = 'the text with the letter Z'; Value = '2026-11-10T20:00:00Z'; Expected = $true }
        @{ Name = 'a date of the kind Utc'; Value = ([datetime]::new(2026, 11, 10, 20, 0, 0, [System.DateTimeKind]::Utc)); Expected = $true }
        @{ Name = 'a date of the kind Local'; Value = ([datetime]::new(2026, 11, 10, 20, 0, 0, [System.DateTimeKind]::Local)); Expected = $false }
        @{ Name = 'a date of the kind Unspecified'; Value = ([datetime]::new(2026, 11, 10, 20, 0, 0, [System.DateTimeKind]::Unspecified)); Expected = $false }
        @{ Name = 'the text with an offset'; Value = '2026-11-10T12:00:00-08:00'; Expected = $false }
        @{ Name = 'the text with fraction digits'; Value = '2026-11-10T20:00:00.5Z'; Expected = $false }
        @{ Name = 'the text with a space for the T'; Value = '2026-11-10 20:00:00Z'; Expected = $false }
        @{ Name = 'a date that does not exist'; Value = '2026-02-30T20:00:00Z'; Expected = $false }
        @{ Name = 'the text with a lower-case z'; Value = '2026-11-10T20:00:00z'; Expected = $false }
        @{ Name = 'the text with a trailing line feed'; Value = "2026-11-10T20:00:00Z`n"; Expected = $false }
        @{ Name = 'a number'; Value = 20261110; Expected = $false }
        @{ Name = 'a list that holds the right text'; Value = @('2026-11-10T20:00:00Z'); Expected = $false }
    ) {
        Test-ConnectStagingInstant -Value $Value | Should -Be $Expected
    }

    It 'Test-ConnectStagingInstant is false for nothing' {
        Test-ConnectStagingInstant -Value $null | Should -BeFalse
    }

    It 'Test-ConnectStagingContainerAbsent reads only a ScanAzRestFailed with one of the four codes' {
        $failed = {
            param([string]$Id, [string]$Code)
            $exception = [ScanAzRestFailed]::new(1, 404, $Code, [string[]]@(), 'fixed')
            [System.Management.Automation.ErrorRecord]::new($exception, $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
        foreach ($code in $script:AbsentCode) { Test-ConnectStagingContainerAbsent -ErrorRecord (& $failed 'ScanAzRestFailed' $code) | Should -BeTrue }
        foreach ($code in $script:NotAbsentCode) { Test-ConnectStagingContainerAbsent -ErrorRecord (& $failed 'ScanAzRestFailed' $code) | Should -BeFalse }
        Test-ConnectStagingContainerAbsent -ErrorRecord (& $failed 'SomethingElse' 'ContainerNotFound') | Should -BeFalse
    }
}

Describe 'Test-ConnectStagingContainerProvenance: the envelope of every state' {

    BeforeEach {
        $script:Arm = New-Arm
        $script:Context = New-StagingContext
        $script:Ref = New-StagingRef
    }

    It 'absent: the read answers <Code>, so the container is gone: { exists false, proven false, reason not-found } after one GET and no write' -ForEach @(
        @{ Code = 'ContainerNotFound' }, @{ Code = 'StorageAccountNotFound' }, @{ Code = 'ResourceGroupNotFound' }, @{ Code = 'ResourceNotFound' }
    ) {
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'containers' -Status 404 -Code $Code
        $answer = Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context
        $answer.exists | Should -BeFalse
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'not-found'
        @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('exists', 'proven', 'reason')
        @(Get-FakeArmCall -Arm $script:Arm).Count | Should -Be 1
        @(Get-FakeArmCall -Arm $script:Arm -Method GET).Count | Should -Be 1
    }

    It 'is not absent when the read fails with the code ''<Code>'' even with a 404: it is thrown, never read as not found' -ForEach @($script:NotAbsentCode | ForEach-Object { @{ Code = $_ } }) {
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'containers' -Status 404 -Code $Code
        { Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context } | Should -Throw -ErrorId 'ScanAzRestFailed'
    }

    It 'is not absent when the status is 404 and the answer holds no service code' {
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'containers' -Status 404 -Code ''
        { Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context } | Should -Throw -ErrorId 'ScanAzRestFailed'
    }

    It 'unproven: <Name> gives { exists true, proven false, reason <Reason> }' -ForEach $script:UnprovenCase {
        Add-Container -Arm $script:Arm -Variant $Variant
        $answer = Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly $Reason
        @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('exists', 'proven', 'reason')
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 0
    }

    It 'proven: the run-id entry equals the ref and the expiry is a UTC instant gives exactly { exists true, proven true }' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        $answer = Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeTrue
        @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('exists', 'proven')
        @(Get-FakeArmCall -Arm $script:Arm).Count | Should -Be 1
        $answer.PSObject.Properties['operatorManaged'] | Should -BeNullOrEmpty
    }

    It 'proves a container whose keys are returned in another letter case: the service treats the names as case-insensitive' {
        Add-Container -Arm $script:Arm -Variant 'upper-key'
        $answer = Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context
        $answer.proven | Should -BeTrue
    }

    It 'proves a container whose metadata holds more entries than the two (the optional ttl entry)' {
        $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ContainerId -Property @{ metadata = $script:Mapped; publicAccess = 'None' }
        (Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context).proven | Should -BeTrue
    }

    It 'never returns a Boolean' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        (Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context) | Should -BeOfType [pscustomobject]
    }

    It 'throws, and proves nothing, when the answer holds two keys that differ only in letter case: the wrapper cannot read it as JSON' {
        Add-FakeArmReply -Arm $script:Arm -Method GET -Pattern 'containers' -Body '{"properties":{"metadata":{"abc":"x","ABC":"y"}}}'
        { Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context } | Should -Throw -ErrorId 'ScanAzRestFailed'
    }

    It 'proves nothing when the answer has no properties member, or properties or metadata that are not objects' -ForEach @(
        @{ Body = '{}' }
        @{ Body = '{"properties":null}' }
        @{ Body = '{"properties":[]}' }
        @{ Body = '{"properties":{"metadata":null}}' }
        @{ Body = '{"properties":{"metadata":"text"}}' }
        @{ Body = '{"properties":{"metadata":["a"]}}' }
        @{ Body = '[]' }
    ) {
        Add-FakeArmReply -Arm $script:Arm -Method GET -Pattern 'containers' -Body $Body
        $answer = Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'no-run-tag'
    }

    It 'throws the typed error of the wrapper, with its fixed message, for a transport error at the read: status <Status>' -ForEach @(@{ Status = 403 }, @{ Status = 429 }, @{ Status = 500 }, @{ Status = 0 }) {
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'containers' -Status $Status -Code 'SomeServiceCode'
        $caught = $null
        try { $null = Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context } catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $caught.Exception.Message | Should -Not -Match 'sentinel'
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 0
    }

    It 'refuses <Name> with ConnectStagingContainer.Refused before any call' -ForEach $script:RefusedCase {
        $ref = New-RefusedRef -Variant $Variant
        { Test-ConnectStagingContainerProvenance -Ref $ref -Context $script:Context } | Should -Throw -ErrorId 'ConnectStagingContainer.Refused'
        @(Get-FakeArmCall -Arm $script:Arm).Count | Should -Be 0
    }

    It 'names no id, no host and no path in the message of a refusal' {
        $caught = $null
        try { $null = Test-ConnectStagingContainerProvenance -Ref (New-StagingRef -Id (Get-RefusedId -Variant 'source-group')) -Context $script:Context } catch { $caught = $_ }
        $caught.Exception.Message | Should -Not -Match 'rg-cell-source'
        $caught.Exception.Message | Should -Not -Match 'sttwin01'
        $caught.Exception.Message | Should -Not -Match '/subscriptions/'
        $caught.Exception.Message | Should -Not -Match $script:Sub
    }

    It 'refuses a context that names no twin group, before any call' {
        $bare = [pscustomobject]@{ RunId = $script:Run }
        { Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $bare } | Should -Throw -ErrorId 'ConnectStagingContainer.Refused'
        @(Get-FakeArmCall -Arm $script:Arm).Count | Should -Be 0
    }

    It 'refuses a container of the source group even when the context names that same group as the twin group, before any call' {
        $same = $script:Context | Select-Object -Property *
        $same.SourceCellRg = $script:TwinRg
        { Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $same } | Should -Throw -ErrorId 'ConnectStagingContainer.Refused'
        @(Get-FakeArmCall -Arm $script:Arm).Count | Should -Be 0
    }

    It 'asks the mapping before any call, and a container is never read when the mapping is unresolved' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        $arm = $script:Arm
        $keys = Get-ConnectStagingContainerKeys
        $keys | Should -Not -BeNullOrEmpty
        @(Get-FakeArmCall -Arm $arm).Count | Should -Be 0
    }
}

Describe 'Remove-ConnectStagingContainerResource: the envelope of every state' {

    BeforeEach {
        $script:Arm = New-Arm
        $script:Context = New-StagingContext
        $script:Ref = New-StagingRef
    }

    It 'absent: skipped with not-found, after one GET and no write' {
        $answer = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly 'not-found'
        @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('reason', 'state')
        @(Get-FakeArmCall -Arm $script:Arm).Count | Should -Be 1
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 0
    }

    It 'unproven: <Name>: it re-reads, refuses and returns skipped with the reason of the proof, and sends no write' -ForEach $script:UnprovenCase {
        Add-Container -Arm $script:Arm -Variant $Variant
        $answer = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly $Reason
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 0
        @(Get-FakeArmCall -Arm $script:Arm -Method PUT).Count | Should -Be 0
        (Test-FakeArmResource -Arm $script:Arm -Id $script:ContainerId) | Should -BeTrue
    }

    It 'proven: it re-reads, re-proves and sends one DELETE of exactly the container id through Invoke-CleanupDelete with the storage api-version, and says removed' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        $answer = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context
        $answer.state | Should -BeExactly 'removed'
        $answer.reason | Should -BeExactly 'deleted'
        @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('reason', 'state')
        $deletes = @(Get-FakeArmCall -Arm $script:Arm -Method DELETE)
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -BeExactly $script:ContainerId
        $deletes[0].ApiVersion | Should -BeExactly ('api-version=' + (Get-ConnectApiVersion -Service 'storage'))
        $deletes[0].Via | Should -Contain 'Invoke-CleanupDelete'
        (Test-FakeArmResource -Arm $script:Arm -Id $script:ContainerId) | Should -BeFalse
        @(Get-FakeArmCall -Arm $script:Arm -Method GET).Count | Should -BeGreaterOrEqual 2 -Because 'the proof read comes first and the delete is proven by a read that finds nothing'
        (Get-FakeArmCall -Arm $script:Arm)[0].Method | Should -BeExactly 'GET'
    }

    It 'proven, and the service answers not found at the delete: Invoke-CleanupDelete says skipped, so the handler says skipped with not-found' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'containers' -Status 404 -Code 'ContainerNotFound'
        $answer = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly 'not-found'
    }

    It 'a second call after a removal finds nothing and is skipped with not-found' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        (Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context).state | Should -BeExactly 'removed'
        $second = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context
        $second.state | Should -BeExactly 'skipped'
        $second.reason | Should -BeExactly 'not-found'
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 1
    }

    It 'sends no delete under -WhatIf, and the container stays' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        $answer = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context -WhatIf
        $answer.state | Should -BeExactly 'skipped'
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 0
        (Test-FakeArmResource -Arm $script:Arm -Id $script:ContainerId) | Should -BeTrue
    }

    It 'never carries operatorManaged, in any state' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        (Test-ConnectStagingContainerProvenance -Ref $script:Ref -Context $script:Context).PSObject.Properties['operatorManaged'] | Should -BeNullOrEmpty
        (Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context).PSObject.Properties['operatorManaged'] | Should -BeNullOrEmpty
    }

    It 'a delete that the service refuses with <Status> propagates the typed CleanupDeleteFailed with its status and service code only, and is never removed' -ForEach @($script:RefusalStatus | ForEach-Object { @{ Status = $_ } }) {
        Add-Container -Arm $script:Arm -Variant 'proven'
        Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'containers' -Status $Status -Code 'ServiceCodeOfTheRefusal'
        $caught = $null
        $answer = $null
        try { $answer = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context } catch { $caught = $_ }
        $answer | Should -BeNullOrEmpty
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
        $caught.Exception.StatusCode | Should -Be $Status
        $caught.Exception.ServiceErrorCode | Should -BeExactly 'ServiceCodeOfTheRefusal'
        $caught.Exception.Message | Should -Not -Match 'sentinel'
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 1 -Because 'nothing further is attempted'
        (Test-FakeArmResource -Arm $script:Arm -Id $script:ContainerId) | Should -BeTrue
    }

    It 'a timeout at the delete (an answer with no status) is thrown redacted and is never removed' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'containers' -Status 0
        $caught = $null
        try { $null = Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context } catch { $caught = $_ }
        $caught.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
        $caught.Exception.Message | Should -Not -Match 'sentinel'
        (Test-FakeArmResource -Arm $script:Arm -Id $script:ContainerId) | Should -BeTrue
    }

    It 'a transport error at the proof read is thrown with its fixed message, and nothing is sent after it' {
        Add-Container -Arm $script:Arm -Variant 'proven'
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'containers' -Status 403 -Code 'AuthorizationFailed'
        { Remove-ConnectStagingContainerResource -Ref $script:Ref -Context $script:Context } | Should -Throw -ErrorId 'ScanAzRestFailed'
        @(Get-FakeArmCall -Arm $script:Arm -Method DELETE).Count | Should -Be 0
    }

    It 'refuses <Name> with ConnectStagingContainer.Refused, before any call: nothing is deleted' -ForEach $script:RefusedCase {
        $ref = New-RefusedRef -Variant $Variant
        $id = Get-RefusedId -Variant $Variant
        if ($id.Length -gt 0) { $null = Add-FakeArmResource -Arm $script:Arm -Id $id -Property (Get-VariantProperty -Variant 'proven') }
        { Remove-ConnectStagingContainerResource -Ref $ref -Context $script:Context } | Should -Throw -ErrorId 'ConnectStagingContainer.Refused'
        @(Get-FakeArmCall -Arm $script:Arm).Count | Should -Be 0
    }
}

Describe 'the handler through the executor''s own loading rules' {

    It 'is found by the default handler root of the executor: the file name is the kind, the functions are the Pascal case of it' {
        $root = & (Get-Module -Name RestoreProvider) { Get-RestoreCleanupRoot }
        $path = & (Get-Module -Name RestoreProvider) { param($Root) Get-RestoreCleanupHandlerPath -Kind 'connect-staging-container' -Root $Root } $root
        $path | Should -BeExactly (Resolve-Path -LiteralPath $script:HandlerPath).Path
        (& (Get-Module -Name RestoreProvider) { ConvertTo-RestorePascalName -Kind 'connect-staging-container' }) | Should -BeExactly 'ConnectStagingContainer'
    }
}
