#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect ingest paths: src/scripts/dr-pipeline/lib/IngestPath.psm1, the right ingest path per source and the health of the two ingest services.
# Written from the public contract and dated documentation, not from the code: Get-IngestPathRecommendation (a NAS over SMB or NFS and an
# Amazon S3 source give Azure Storage Mover; a Windows Server with attached NTFS volumes gives Azure File Sync; a NAS, ReFS or FAT never gives File
# Sync; an SMB 1.x source gives the finding smb1-unsupported and no path; Google Cloud Storage and FSx for SMB appear only with the option
# allowPreviewSources and are labelled preview; offline seeding is a mention of Azure Data Box; every result carries the egress-estimate hook), and the
# two readers over synthetic fixtures (the shapes were never observed: the dev subscription holds no Storage Mover and no Storage Sync item).
# Nothing here reaches Azure: az is a stand-in that records every call and refuses anything that is not a GET. Every secret-shaped sample is built at run time.

BeforeDiscovery {
    $script:Kind = @('smb-share', 'nfs-export', 'windows-volume', 's3-bucket', 'gcs-bucket', 'fsx-smb-share', 'unknown')
    # Every valid source, and what the plan says each one gets (maturity ga unless it says preview).
    $script:Matrix = @(
        @{ Name = 'a NAS share over SMB 3'; Source = @{ kind = 'smb-share'; protocol = 'smb3' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a NAS share over SMB 2'; Source = @{ kind = 'smb-share'; protocol = 'smb2' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a NAS share with no protocol named'; Source = @{ kind = 'smb-share' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a NAS export over NFS 3'; Source = @{ kind = 'nfs-export'; protocol = 'nfs3' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a NAS export over NFS 4'; Source = @{ kind = 'nfs-export'; protocol = 'nfs4' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'an NFS export with no protocol named'; Source = @{ kind = 'nfs-export' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'an Amazon S3 bucket'; Source = @{ kind = 's3-bucket' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'cloud-to-cloud'; Maturity = 'ga' }
        @{ Name = 'a Windows Server NTFS volume'; Source = @{ kind = 'windows-volume'; fileSystem = 'ntfs' }; Options = @{}; Recommendation = 'azure-file-sync'; Service = 'file-sync'; Mode = 'server-endpoint'; Maturity = 'ga' }
        @{ Name = 'a Windows Server ReFS volume'; Source = @{ kind = 'windows-volume'; fileSystem = 'refs' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a Windows Server FAT volume'; Source = @{ kind = 'windows-volume'; fileSystem = 'fat' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a Windows Server volume of another file system'; Source = @{ kind = 'windows-volume'; fileSystem = 'other' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a NAS share that has a name (the name is ignored)'; Source = @{ kind = 'smb-share'; name = 'nas01'; protocol = 'smb3' }; Options = @{}; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'ga' }
        @{ Name = 'a Google Cloud Storage bucket with the preview option'; Source = @{ kind = 'gcs-bucket' }; Options = @{ allowPreviewSources = $true }; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'cloud-to-cloud'; Maturity = 'preview' }
        @{ Name = 'an FSx for SMB share with the preview option'; Source = @{ kind = 'fsx-smb-share'; protocol = 'smb3' }; Options = @{ allowPreviewSources = $true }; Recommendation = 'azure-storage-mover'; Service = 'storage-mover'; Mode = 'agent-based'; Maturity = 'preview' }
    )
    $script:UnknownKind = @(
        @{ Name = 'a source of the kind unknown'; Source = @{ kind = 'unknown' }; Options = @{} }
        @{ Name = 'a source of the kind unknown with a name'; Source = @{ kind = 'unknown'; name = 'nas01' }; Options = $null }
        @{ Name = 'a source of the kind unknown with the preview option'; Source = @{ kind = 'unknown' }; Options = @{ allowPreviewSources = $true } }
    )
    $script:PreviewOff = @(
        @{ Name = 'a Google Cloud Storage bucket, option not given'; Source = @{ kind = 'gcs-bucket' }; Options = $null }
        @{ Name = 'a Google Cloud Storage bucket, option empty'; Source = @{ kind = 'gcs-bucket' }; Options = @{} }
        @{ Name = 'a Google Cloud Storage bucket, option false'; Source = @{ kind = 'gcs-bucket' }; Options = @{ allowPreviewSources = $false } }
        @{ Name = 'an FSx for SMB share, option not given'; Source = @{ kind = 'fsx-smb-share'; protocol = 'smb3' }; Options = $null }
        @{ Name = 'an FSx for SMB share, option false'; Source = @{ kind = 'fsx-smb-share' }; Options = @{ allowPreviewSources = $false } }
    )
    $script:Smb1 = @(
        @{ Name = 'a NAS share over SMB 1'; Source = @{ kind = 'smb-share'; protocol = 'smb1' }; Options = @{} }
        @{ Name = 'an FSx for SMB share over SMB 1 with the preview option'; Source = @{ kind = 'fsx-smb-share'; protocol = 'smb1' }; Options = @{ allowPreviewSources = $true } }
    )
    $script:BadSource = @(
        @{ Case = 'null'; Source = $null }
        @{ Case = 'a text'; Source = 'smb-share' }
        @{ Case = 'a list'; Source = @(@{ kind = 'smb-share' }) }
        @{ Case = 'an empty dictionary'; Source = @{} }
        @{ Case = 'a kind that is not named'; Source = @{ kind = 'ftp-server' } }
        @{ Case = 'a kind in upper case'; Source = @{ kind = 'SMB-SHARE' } }
        @{ Case = 'a kind with a trailing space'; Source = @{ kind = 'smb-share ' } }
        @{ Case = 'a kind with a zero-width space'; Source = @{ kind = ('smb-share' + [char]0x200B) } }
        @{ Case = 'a kind that is a number'; Source = @{ kind = 5 } }
        @{ Case = 'an empty kind'; Source = @{ kind = '' } }
        @{ Case = 'an unknown protocol'; Source = @{ kind = 'smb-share'; protocol = 'smb4' } }
        @{ Case = 'a protocol in upper case'; Source = @{ kind = 'smb-share'; protocol = 'SMB3' } }
        @{ Case = 'an NFS protocol for an SMB share'; Source = @{ kind = 'smb-share'; protocol = 'nfs4' } }
        @{ Case = 'an SMB protocol for an NFS export'; Source = @{ kind = 'nfs-export'; protocol = 'smb3' } }
        @{ Case = 'a protocol for a bucket'; Source = @{ kind = 's3-bucket'; protocol = 'smb3' } }
        @{ Case = 'a protocol for a volume'; Source = @{ kind = 'windows-volume'; fileSystem = 'ntfs'; protocol = 'smb3' } }
        @{ Case = 'a protocol for the kind unknown'; Source = @{ kind = 'unknown'; protocol = 'smb3' } }
        @{ Case = 'a file system for the kind unknown'; Source = @{ kind = 'unknown'; fileSystem = 'ntfs' } }
        @{ Case = 'a volume with no file system'; Source = @{ kind = 'windows-volume' } }
        @{ Case = 'a volume with a file system that is not named'; Source = @{ kind = 'windows-volume'; fileSystem = 'ext4' } }
        @{ Case = 'a volume with the file system in upper case'; Source = @{ kind = 'windows-volume'; fileSystem = 'NTFS' } }
        @{ Case = 'a file system for a NAS share'; Source = @{ kind = 'smb-share'; fileSystem = 'ntfs' } }
        @{ Case = 'a file system for a bucket'; Source = @{ kind = 's3-bucket'; fileSystem = 'ntfs' } }
        @{ Case = 'a protocol that is a number'; Source = @{ kind = 'smb-share'; protocol = 3 } }
    )
    $script:BadOption = @(
        @{ Case = 'a text'; Options = 'true' }
        @{ Case = 'a number'; Options = 1 }
        @{ Case = 'a list'; Options = @(@{ allowPreviewSources = $true }) }
        @{ Case = 'an option that is not named'; Options = @{ allowPreview = $true } }
        @{ Case = 'the option with a capital'; Options = @{ AllowPreviewSources = $true; other = 1 } }
        @{ Case = 'a text for the option'; Options = @{ allowPreviewSources = 'true' } }
        @{ Case = 'a number for the option'; Options = @{ allowPreviewSources = 1 } }
        @{ Case = 'null for the option'; Options = @{ allowPreviewSources = $null } }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')

    # What the file loads, and the exit code it finds, are put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitCodeBefore = Get-ExitCodeState
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive

    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'IngestPath.psm1'
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop

    $script:Subscription = '00000000-0000-0000-0000-000000000000'
    $script:Now = [datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Utc)
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'ingest' 'synthetic'
    $script:MoverApi = 'api-version=2024-07-01'
    $script:SyncApi = 'api-version=2022-09-01'
    $script:MoverBase = "/subscriptions/$($script:Subscription)/resourceGroups/rg-source/providers/Microsoft.StorageMover"
    $script:SyncBase = "/subscriptions/$($script:Subscription)/resourceGroups/rg-source/providers/Microsoft.StorageSync"

    function Get-IngestTree {
        param([Parameter(Mandatory)][string]$Name)
        [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir "$Name.json")) | ConvertFrom-Json -AsHashtable
    }

    function Format-Stamp {
        param([AllowNull()][object]$Value)
        if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
        $Value
    }

    function Add-IngestRoute {
        # One list route that answers exactly the address Path with the api-version, and nothing that adds a query parameter.
        param([Parameter(Mandatory)]$Mock, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Api, [Parameter(Mandatory)]$Body)
        Add-ConnectMockRoute -Mock $Mock -PathPattern ([regex]::Escape("${Path}?$Api") + '\z') -Body $Body
    }

    function Add-MoverTree {
        param([Parameter(Mandatory)]$Mock, [Parameter(Mandatory)]$Tree)
        $api = $script:MoverApi
        $list = @($Tree.movers | ForEach-Object { @{ id = "$($script:MoverBase)/storageMovers/$($_.name)"; name = $_.name } })
        Add-IngestRoute -Mock $Mock -Path "/subscriptions/$($script:Subscription)/providers/Microsoft.StorageMover/storageMovers" -Api $api -Body @{ value = $list }
        foreach ($mover in $Tree.movers) {
            $moverId = "$($script:MoverBase)/storageMovers/$($mover.name)"
            Add-IngestRoute -Mock $Mock -Path $moverId -Api $api -Body @{ id = $moverId; name = $mover.name }
            $agents = @($mover.agents | ForEach-Object { @{ id = "$moverId/agents/$($_.name)"; name = $_.name; properties = @{ agentStatus = $_.agentStatus } } })
            Add-IngestRoute -Mock $Mock -Path "$moverId/agents" -Api $api -Body @{ value = $agents }
            $projects = @($mover.projects | ForEach-Object { @{ id = "$moverId/projects/$($_.name)"; name = $_.name } })
            Add-IngestRoute -Mock $Mock -Path "$moverId/projects" -Api $api -Body @{ value = $projects }
            foreach ($project in $mover.projects) {
                $projectId = "$moverId/projects/$($project.name)"
                $definitions = @($project.jobDefinitions | ForEach-Object { @{ id = "$projectId/jobDefinitions/$($_.name)"; name = $_.name } })
                Add-IngestRoute -Mock $Mock -Path "$projectId/jobDefinitions" -Api $api -Body @{ value = $definitions }
                foreach ($definition in $project.jobDefinitions) {
                    $definitionId = "$projectId/jobDefinitions/$($definition.name)"
                    $runs = @($definition.runs | ForEach-Object {
                            @{ id = "$definitionId/jobRuns/$($_.name)"; name = $_.name; properties = @{ status = $_.status; executionStartTime = (Format-Stamp $_.start); executionEndTime = (Format-Stamp $_.end); lastStatusUpdate = (Format-Stamp $_.end) } }
                        })
                    Add-IngestRoute -Mock $Mock -Path "$definitionId/jobRuns" -Api $api -Body @{ value = $runs }
                }
            }
        }
    }

    function Add-SyncTree {
        param([Parameter(Mandatory)]$Mock, [Parameter(Mandatory)]$Tree)
        $api = $script:SyncApi
        $list = @($Tree.services | ForEach-Object { @{ id = "$($script:SyncBase)/storageSyncServices/$($_.name)"; name = $_.name } })
        Add-IngestRoute -Mock $Mock -Path "/subscriptions/$($script:Subscription)/providers/Microsoft.StorageSync/storageSyncServices" -Api $api -Body @{ value = $list }
        foreach ($service in $Tree.services) {
            $serviceId = "$($script:SyncBase)/storageSyncServices/$($service.name)"
            Add-IngestRoute -Mock $Mock -Path $serviceId -Api $api -Body @{ id = $serviceId; name = $service.name }
            $servers = @($service.registeredServers | ForEach-Object { @{ id = "$serviceId/registeredServers/$($_.name)"; name = $_.name; properties = @{ lastHeartBeat = (Format-Stamp $_.lastHeartBeat) } } })
            Add-IngestRoute -Mock $Mock -Path "$serviceId/registeredServers" -Api $api -Body @{ value = $servers }
            $groups = @($service.syncGroups | ForEach-Object { @{ id = "$serviceId/syncGroups/$($_.name)"; name = $_.name } })
            Add-IngestRoute -Mock $Mock -Path "$serviceId/syncGroups" -Api $api -Body @{ value = $groups }
            foreach ($group in $service.syncGroups) {
                $groupId = "$serviceId/syncGroups/$($group.name)"
                $endpoints = @($group.serverEndpoints | ForEach-Object {
                        $status = @{ uploadStatus = @{ lastSyncSuccessTimestamp = (Format-Stamp $_.uploadSuccess) }; downloadStatus = @{ lastSyncSuccessTimestamp = (Format-Stamp $_.downloadSuccess) } }
                        if ($null -ne $_.combinedHealth) { $status['combinedHealth'] = $_.combinedHealth }
                        @{ id = "$groupId/serverEndpoints/$($_.name)"; name = $_.name; properties = @{ syncStatus = $status } }
                    })
                Add-IngestRoute -Mock $Mock -Path "$groupId/serverEndpoints" -Api $api -Body @{ value = $endpoints }
            }
        }
    }

    function New-IngestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Nullable[datetime]]$DeadlineUtc = $null)
        $base = "/subscriptions/$($script:Subscription)/resourceGroups/rg-twin/providers"
        $arguments = @{
            Stage          = 'protect'
            RunId          = 'ingest-001'
            SubscriptionId = $script:Subscription
            Region         = 'westus3'
            SourceCellRg   = 'rg-source'
            TwinRg         = 'rg-twin'
            CellType       = 'validation-twin'
            ArtifactsDir   = (Join-Path $TestDrive 'artifacts')
            Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-ingest" } } }
            DeadlineUtc    = $(if ($null -ne $DeadlineUtc) { $DeadlineUtc } else { [datetime]::UtcNow.AddMinutes(5) })
        }
        New-StageContext @arguments
    }

    function Read-Mover {
        # The reader over a tree of the Storage Mover fixture: { Result, Mock }. Routes is an optional scriptblock that adds or replaces routes before the tree's.
        param([AllowNull()]$Tree = $null, [hashtable]$Option = @{ rpoTarget = '3d' }, [AllowNull()]$Context = $null, [AllowNull()][scriptblock]$Extra = $null)
        $mock = New-ConnectMock
        if ($null -ne $Extra) { & $Extra $mock }
        Add-MoverTree -Mock $mock -Tree $(if ($null -ne $Tree) { $Tree } else { Get-IngestTree 'storage-mover' })
        $result = Get-StorageMoverIngestResult -Context $(if ($null -ne $Context) { $Context } else { New-IngestContext }) -Option $Option -Now $script:Now
        [pscustomobject]@{ Result = $result; Mock = $mock }
    }

    function Read-Sync {
        param([AllowNull()]$Tree = $null, [hashtable]$Option = @{ rpoTarget = '2d' }, [AllowNull()]$Context = $null, [AllowNull()][scriptblock]$Extra = $null)
        $mock = New-ConnectMock
        if ($null -ne $Extra) { & $Extra $mock }
        Add-SyncTree -Mock $mock -Tree $(if ($null -ne $Tree) { $Tree } else { Get-IngestTree 'file-sync' })
        $result = Get-FileSyncIngestResult -Context $(if ($null -ne $Context) { $Context } else { New-IngestContext }) -Option $Option -Now $script:Now
        [pscustomobject]@{ Result = $result; Mock = $mock }
    }

    function Assert-ValidStageResult {
        # A result that passes the check with no error. The reasons that this group adds (agent-offline, no-ingest-run) are not in the list of the canonical reasons,
        # so a result with one of them may carry that one warning; every other result carries none.
        param([Parameter(Mandatory)]$Result)
        $check = Test-StageModuleResult -Result $Result
        ($check.Errors -join '; ') | Should -BeNullOrEmpty
        $check.Valid | Should -BeTrue
        $reason = if ($null -ne $Result.coverage.PSObject.Properties['reason']) { [string]$Result.coverage.reason } else { '' }
        $allowed = if ($reason -ceq 'agent-offline' -or $reason -ceq 'no-ingest-run') { 1 } else { 0 }
        @($check.Warnings).Count | Should -BeLessOrEqual $allowed -Because ($check.Warnings -join '; ')
    }

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script } catch { return $_ }
        $null
    }
}

AfterAll {
    Restore-ExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -Root $script:RepoRoot
}

Describe 'Get-IngestPathRecommendation' {

    It 'gives the info finding source-unknown and no path for <Name>' -ForEach $script:UnknownKind {
        $answer = Get-IngestPathRecommendation -Source $Source -Options $Options
        $answer.recommendation | Should -BeExactly 'none'
        $answer.service | Should -BeNullOrEmpty
        @($answer.findings).Count | Should -Be 1
        $answer.findings[0].id | Should -BeExactly 'source-unknown'
        $answer.findings[0].severity | Should -BeExactly 'info'
        $answer.findings[0].category | Should -BeExactly 'configuration'
        $answer.findings[0].title | Should -Not -BeNullOrEmpty
        $answer.findings[0].remediation | Should -Not -BeNullOrEmpty
        ($answer | ConvertTo-Json -Depth 8) | Should -Not -Match 'nas01'
    }

    It 'does not repeat the name of a source in the answer' {
        $answer = Get-IngestPathRecommendation -Source @{ kind = 'smb-share'; name = 'nas01'; protocol = 'smb3' }
        ($answer | ConvertTo-Json -Depth 8) | Should -Not -Match 'nas01'
    }

    It 'gives <Name> the path <Recommendation> (<Mode>, <Maturity>)' -ForEach $script:Matrix {
        $answer = Get-IngestPathRecommendation -Source $Source -Options $Options
        $answer.recommendation | Should -BeExactly $Recommendation
        $answer.service | Should -BeExactly $Service
        $answer.mode | Should -BeExactly $Mode
        $answer.maturity | Should -BeExactly $Maturity
        $answer.ingestModule | Should -BeExactly $(if ($Service -ceq 'file-sync') { 'file-sync-ingest' } else { 'storage-mover-ingest' })
        @($answer.findings).Count | Should -Be 0
    }

    It 'never gives Azure File Sync to anything but a Windows Server NTFS volume' -ForEach @(@{ KindList = $script:Kind }) {
        foreach ($kind in $KindList) {
            foreach ($protocol in $null, 'smb1', 'smb2', 'smb3', 'nfs3', 'nfs4') {
                foreach ($fileSystem in $null, 'ntfs', 'refs', 'fat', 'other') {
                    $source = @{ kind = $kind }
                    if ($null -ne $protocol) { $source['protocol'] = $protocol }
                    if ($null -ne $fileSystem) { $source['fileSystem'] = $fileSystem }
                    $answer = $null
                    try { $answer = Get-IngestPathRecommendation -Source $source -Options @{ allowPreviewSources = $true } } catch { $answer = $null }
                    if ($null -eq $answer) { continue }
                    $isVolume = $kind -ceq 'windows-volume' -and $fileSystem -ceq 'ntfs'
                    ($answer.recommendation -ceq 'azure-file-sync') | Should -Be $isVolume -Because "kind $kind, protocol $protocol, file system $fileSystem"
                }
            }
        }
    }

    It 'does not recommend a preview source without the option, says so in an info finding, and gives no path: <Name>' -ForEach $script:PreviewOff {
        $answer = Get-IngestPathRecommendation -Source $Source -Options $Options
        $answer.recommendation | Should -BeExactly 'none'
        $answer.service | Should -BeNullOrEmpty
        $answer.mode | Should -BeNullOrEmpty
        $answer.maturity | Should -BeNullOrEmpty
        @($answer.findings).Count | Should -Be 1
        $answer.findings[0].id | Should -BeExactly 'preview-source-disabled'
        $answer.findings[0].severity | Should -BeExactly 'info'
        $answer.findings[0].category | Should -BeExactly 'configuration'
    }

    It 'gives the finding smb1-unsupported and no path for <Name>' -ForEach $script:Smb1 {
        $answer = Get-IngestPathRecommendation -Source $Source -Options $Options
        $answer.recommendation | Should -BeExactly 'none'
        $answer.service | Should -BeNullOrEmpty
        @($answer.findings).Count | Should -Be 1
        $answer.findings[0].id | Should -BeExactly 'smb1-unsupported'
        $answer.findings[0].severity | Should -BeExactly 'high'
        $answer.findings[0].title | Should -Not -BeNullOrEmpty
        $answer.findings[0].remediation | Should -Not -BeNullOrEmpty
    }

    It 'labels a path preview only for the two preview sources, and never a ga source' -ForEach @(@{ Rows = $script:Matrix }) {
        foreach ($row in $Rows) {
            $answer = Get-IngestPathRecommendation -Source $row.Source -Options $row.Options
            ($answer.maturity -ceq 'preview') | Should -Be ($row.Source.kind -in 'gcs-bucket', 'fsx-smb-share')
        }
    }

    It 'carries the egress-estimate hook in every result, with the cloud of the source and the direction out' -ForEach @(@{ Rows = @($script:Matrix + $script:PreviewOff + $script:Smb1 + $script:UnknownKind) }) {
        $expected = @{ 'smb-share' = 'internet'; 'nfs-export' = 'internet'; 'windows-volume' = 'internet'; 's3-bucket' = 'aws'; 'gcs-bucket' = 'gcp'; 'fsx-smb-share' = 'aws'; 'unknown' = 'internet' }
        foreach ($row in $Rows) {
            $answer = Get-IngestPathRecommendation -Source $row.Source -Options $row.Options
            ($answer.egressEstimate.PSObject.Properties.Name -join ',') | Should -BeExactly 'function,module,sourceCloud,direction,customerRatesRequired'
            $answer.egressEstimate.function | Should -BeExactly 'Get-ConnectEgressEstimate'
            $answer.egressEstimate.module | Should -BeExactly 'egress-cost-model'
            $answer.egressEstimate.sourceCloud | Should -BeExactly $expected[$row.Source.kind]
            $answer.egressEstimate.direction | Should -BeExactly 'out'
            $answer.egressEstimate.customerRatesRequired | Should -BeTrue
        }
    }

    It 'mentions Azure Data Box for offline seeding in a text and offers no module for it' {
        $answer = Get-IngestPathRecommendation -Source @{ kind = 'smb-share'; protocol = 'smb3' }
        @($answer.notes | Where-Object { $_.Contains('Azure Data Box') }).Count | Should -Be 1
        $answer.PSObject.Properties.Name | Should -Not -Contain 'dataBox'
    }

    It 'names agentless SMB with its two conditions, private connectivity and credentials in Key Vault, as a note of the NAS path' {
        $answer = Get-IngestPathRecommendation -Source @{ kind = 'smb-share'; protocol = 'smb3' }
        $note = @($answer.notes | Where-Object { $_.Contains('agentless') })
        $note.Count | Should -Be 1
        $note[0] | Should -BeLike '*private connectivity*'
        $note[0] | Should -BeLike '*Key Vault*'
        (Get-IngestPathRecommendation -Source @{ kind = 'windows-volume'; fileSystem = 'ntfs' }).notes | Where-Object { $_.Contains('agentless') } | Should -BeNullOrEmpty
    }

    It 'writes the members in order' {
        $answer = Get-IngestPathRecommendation -Source @{ kind = 's3-bucket' }
        ($answer.PSObject.Properties.Name -join ',') | Should -BeExactly 'recommendation,service,ingestModule,mode,maturity,notes,findings,egressEstimate'
        $answer.notes | Should -BeOfType [string]
    }

    It 'reads a source that is a custom object as well as one that is a dictionary' {
        (Get-IngestPathRecommendation -Source ([pscustomobject]@{ kind = 'windows-volume'; fileSystem = 'ntfs' })).recommendation | Should -BeExactly 'azure-file-sync'
    }

    It 'raises ConnectConfigError, with a fixed message, for a source that is <Case>' -ForEach $script:BadSource {
        $failure = Get-ErrorOf { Get-IngestPathRecommendation -Source $Source }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $failure.Exception.Message | Should -BeLike 'The source is not one that *'
        foreach ($word in 'smb-share', 'nfs-export', 'windows-volume', 's3-bucket', 'gcs-bucket', 'fsx-smb-share', 'unknown', 'smb1', 'smb2', 'smb3', 'nfs3', 'nfs4', 'ntfs', 'refs', 'fat', 'other') {
            $failure.Exception.Message | Should -BeLike "*$word*" -Because 'the message names every word that the source may use'
        }
    }

    It 'raises ConnectConfigError for options that are <Case>' -ForEach $script:BadOption {
        $failure = Get-ErrorOf { Get-IngestPathRecommendation -Source @{ kind = 'gcs-bucket' } -Options $Options }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $failure.Exception.Message | Should -BeLike 'The options are not ones that *'
    }

    It 'does not repeat a source name or a secret in an error' {
        $canary = New-ConnectCanary -Kind jwt
        $failure = Get-ErrorOf { Get-IngestPathRecommendation -Source @{ kind = $canary } }
        ($failure | Out-String) | Should -Not -Match ([regex]::Match($canary, '[0-9a-f]{20,}').Value)
    }

    It 'makes no call to az' {
        $mock = New-ConnectMock
        $null = Get-IngestPathRecommendation -Source @{ kind = 's3-bucket' }
        $mock.Calls.Count | Should -Be 0
    }
}

Describe 'IngestPath.psm1 as a module' {

    It 'exports the recommender, the two readers and the option check, and nothing else' {
        $module = Get-Module -Name IngestPath
        @($module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('Get-FileSyncIngestResult', 'Get-IngestPathRecommendation', 'Get-StorageMoverIngestResult', 'Test-IngestOption')
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'reads only through Invoke-ScanAzRest: no verb is named, no other way to the network, no process, no console output' {
        $script:ModuleText | Should -Match 'Invoke-ScanAzRest'
        foreach ($forbidden in '-Method', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Write-Host', 'Set-Content', 'Out-File', 'WriteAllText', 'Remove-Item', 'Invoke-Expression') {
            $script:ModuleText.Contains($forbidden) | Should -BeFalse -Because "the module text must not hold $forbidden"
        }
        $script:ModuleText | Should -Not -Match "(?i)'(PUT|POST|PATCH|DELETE)'"
    }

    It 'holds a GUID literal nowhere' {
        $script:ModuleText | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    }
}

Describe 'Test-IngestOption' {

    It 'accepts <Text> as the RPO target' -ForEach @(
        @{ Text = '' }, @{ Text = '1m' }, @{ Text = '30m' }, @{ Text = '1h' }, @{ Text = '24h' }, @{ Text = '1d' }, @{ Text = '99999d' }
    ) {
        (Test-IngestOption -Service storage-mover -Option @{ rpoTarget = $Text }).Valid | Should -BeTrue
        (Test-IngestOption -Service file-sync -Option @{ rpoTarget = $Text }).Valid | Should -BeTrue
    }

    It 'refuses the RPO target <Case> and names the option only' -ForEach @(
        @{ Case = 'with a space'; Value = '4 hours' }
        @{ Case = 'of zero'; Value = '0h' }
        @{ Case = 'with a leading zero'; Value = '01h' }
        @{ Case = 'without a number'; Value = 'h' }
        @{ Case = 'without a unit'; Value = '5' }
        @{ Case = 'in weeks'; Value = '1w' }
        @{ Case = 'of six digits'; Value = '100000d' }
        @{ Case = 'with a leading space'; Value = ' 1h' }
        @{ Case = 'with a trailing line feed'; Value = "1h`n" }
        @{ Case = 'in capitals'; Value = '1H' }
        @{ Case = 'with a fraction'; Value = '1.5h' }
        @{ Case = 'that is a number'; Value = 5 }
        @{ Case = 'that is a boolean'; Value = $true }
        @{ Case = 'with a zero-width space'; Value = ('1h' + [char]0x200B) }
        @{ Case = 'negative'; Value = '-1h' }
    ) {
        $check = Test-IngestOption -Service storage-mover -Option @{ rpoTarget = $Value }
        $check.Valid | Should -BeFalse
        $check.Problem | Should -Be @('rpoTarget')
    }

    It 'refuses a <Service> resource id that is <Case>' -ForEach @(
        @{ Service = 'storage-mover'; Name = 'storageMoverId'; Case = 'not an id'; Value = 'mover-a' }
        @{ Service = 'storage-mover'; Name = 'storageMoverId'; Case = 'the id of a Storage Sync service'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageSync/storageSyncServices/s1' }
        @{ Service = 'storage-mover'; Name = 'storageMoverId'; Case = 'an id with a query string'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageMover/storageMovers/m1?x=1' }
        @{ Service = 'storage-mover'; Name = 'storageMoverId'; Case = 'the id of a child'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageMover/storageMovers/m1/agents/a1' }
        @{ Service = 'storage-mover'; Name = 'storageMoverId'; Case = 'an id with a trailing space'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageMover/storageMovers/m1 ' }
        @{ Service = 'storage-mover'; Name = 'storageMoverId'; Case = 'an id with a name of 65 characters'; Value = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageMover/storageMovers/' + ('m' * 65)) }
        @{ Service = 'storage-mover'; Name = 'storageMoverId'; Case = 'a number'; Value = 5 }
        @{ Service = 'file-sync'; Name = 'storageSyncServiceId'; Case = 'not an id'; Value = 'sync-a' }
        @{ Service = 'file-sync'; Name = 'storageSyncServiceId'; Case = 'the id of a Storage Mover'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageMover/storageMovers/m1' }
        @{ Service = 'file-sync'; Name = 'storageSyncServiceId'; Case = 'an id with a line feed'; Value = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageSync/storageSyncServices/s1`n" }
    ) {
        $check = Test-IngestOption -Service $Service -Option @{ $Name = $Value }
        $check.Valid | Should -BeFalse
        $check.Problem | Should -Be @($Name)
    }

    It 'accepts an empty resource id (every service of the subscription) and a well-formed one' {
        (Test-IngestOption -Service storage-mover -Option @{ storageMoverId = '' }).Valid | Should -BeTrue
        (Test-IngestOption -Service storage-mover -Option @{ storageMoverId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-1/providers/Microsoft.StorageMover/storageMovers/m1' }).Valid | Should -BeTrue
        (Test-IngestOption -Service file-sync -Option @{ storageSyncServiceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-1/providers/Microsoft.StorageSync/storageSyncServices/s1' }).Valid | Should -BeTrue
        (Test-IngestOption -Service file-sync -Option $null).Valid | Should -BeTrue
    }
}

Describe 'Get-StorageMoverIngestResult' {

    It 'gives a complete result for the healthy fixture: no finding, one ingest.lag measurement of the age of the stalest last success' {
        $answer = Read-Mover
        $result = $answer.Result
        Assert-ValidStageResult -Result $result
        $result.stage | Should -BeExactly 'protect'
        $result.module.id | Should -BeExactly 'storage-mover-ingest'
        $result.module.class | Should -BeExactly 'protection-posture'
        $result.module.maturity | Should -BeExactly 'ga'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        ($result.coverage.scope.PSObject.Properties.Value -join ',') | Should -BeExactly 'check,4,4,0,0,0'
        @($result.findings).Count | Should -Be 0
        @($result.measurements).Count | Should -Be 1
        $result.measurements[0].name | Should -BeExactly 'ingest.lag'
        $result.measurements[0].value | Should -Be 198000
        $result.measurements[0].unit | Should -BeExactly 's'
        $result.measurements[0].source | Should -BeExactly 'platform'
        $result.measurements[0].observedAt | Should -BeExactly '2026-11-10T12:00:00.0000000Z'
        ($result.measurements[0].PSObject.Properties.Name -join ',') | Should -BeExactly 'name,value,unit,source,observedAt'
        foreach ($name in 'scores', 'score', 'dimensionScores', 'verdict') { $result.PSObject.Properties.Name | Should -Not -Contain $name }
    }

    It 'reads with GET only, through the api-version of the Storage Mover constant, and makes exactly the calls of the tree' {
        $answer = Read-Mover
        Assert-NoWriteCall -Mock $answer.Mock
        Assert-NoUnmatchedCall -Mock $answer.Mock
        $calls = @(Get-ConnectMockCall -Mock $answer.Mock)
        $calls.Count | Should -Be 6
        foreach ($call in $calls) { $call.Method | Should -BeExactly 'GET'; $call.Url | Should -BeLike '*?api-version=2024-07-01' }
        $expected = @('/storageMovers?', '/storageMovers/mover-a/agents?', '/storageMovers/mover-a/projects?', '/projects/proj-1/jobDefinitions?', '/jobDefinitions/jd-nightly/jobRuns?', '/jobDefinitions/jd-weekly/jobRuns?')
        for ($index = 0; $index -lt $expected.Count; $index++) { $calls[$index].Url | Should -BeLike "*$($expected[$index])*" }
    }

    It 'raises ingest-stale for a job definition whose last success is older than the RPO target, and not for one that is exactly as old' -ForEach @(
        @{ Target = '3300m'; Count = 0; Ref = 'none' }
        @{ Target = '3299m'; Count = 1; Ref = 'jd-weekly' }
        @{ Target = '1d'; Count = 1; Ref = 'jd-weekly' }
        @{ Target = '540m'; Count = 1; Ref = 'jd-weekly' }
        @{ Target = '539m'; Count = 2; Ref = 'none' }
        @{ Target = '99999d'; Count = 0; Ref = 'none' }
    ) {
        $result = (Read-Mover -Option @{ rpoTarget = $Target }).Result
        Assert-ValidStageResult -Result $result
        $stale = @($result.findings | Where-Object { $_.id -ceq 'ingest-stale' })
        $stale.Count | Should -Be $Count
        @($result.findings).Count | Should -Be $Count
        if ($Ref -cne 'none') { $stale[0].resourceRef | Should -BeLike "*/jobDefinitions/$Ref" }
        foreach ($finding in $stale) {
            $finding.severity | Should -BeExactly 'high'
            $finding.category | Should -BeExactly 'recovery'
            $finding.title | Should -Not -BeNullOrEmpty
            $finding.remediation | Should -Not -BeNullOrEmpty
        }
        $result.coverage.state | Should -BeExactly 'complete'
        $result.measurements[0].value | Should -Be 198000
    }

    It 'gives a partial(customer-config) result when there is no RPO target: the health checks are done, the RPO checks are skipped, no stale finding' -ForEach @(@{ Option = @{} }, @{ Option = @{ rpoTarget = '' } }) {
        $result = (Read-Mover -Option $Option).Result
        Assert-ValidStageResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        ($result.coverage.scope.PSObject.Properties.Value -join ',') | Should -BeExactly 'check,4,2,2,0,0'
        $result.coverage.fraction | Should -Be 0.5
        @($result.findings).Count | Should -Be 0
        $result.measurements[0].value | Should -Be 198000
    }

    It 'raises ingest-job-failed when the latest run failed, whatever the order of the list, and keeps the lag from the last success' -ForEach @(@{ Order = 'newest first' }, @{ Order = 'newest last' }) {
        $tree = Get-IngestTree 'storage-mover'
        $failed = @{ name = 'run-4'; status = 'Failed'; start = '2026-11-10T08:00:00Z'; end = '2026-11-10T08:05:00Z' }
        $definition = $tree.movers[0].projects[0].jobDefinitions[0]
        $definition.runs = if ($Order -ceq 'newest first') { @($failed) + @($definition.runs) } else { @($definition.runs) + @($failed) }
        $result = (Read-Mover -Tree $tree).Result
        Assert-ValidStageResult -Result $result
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'ingest-job-failed'
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].category | Should -BeExactly 'availability'
        $result.findings[0].resourceRef | Should -BeLike '*/jobDefinitions/jd-nightly'
        $result.measurements[0].value | Should -Be 198000
    }

    It 'takes the newest end time of the successful runs of a job definition as its last success, whatever the order of the list (<Order>)' -ForEach @(@{ Order = 'newest first' }, @{ Order = 'newest last' }) {
        $tree = Get-IngestTree 'storage-mover'
        $older = @{ name = 'run-0'; status = 'Succeeded'; start = '2026-11-01T02:00:00Z'; end = '2026-11-01T03:00:00Z' }
        $newer = @{ name = 'run-9'; status = 'Succeeded'; start = '2026-11-10T08:00:00Z'; end = '2026-11-10T09:00:00Z' }
        $tree.movers[0].projects[0].jobDefinitions = @(@{ name = 'jd-only'; runs = $(if ($Order -ceq 'newest first') { @($newer, $older) } else { @($older, $newer) }) })
        $result = (Read-Mover -Tree $tree -Option @{ rpoTarget = '4h' }).Result
        Assert-ValidStageResult -Result $result
        @($result.findings).Count | Should -Be 0
        $result.measurements[0].value | Should -Be 10800
    }

    It 'gives unavailable(no-ingest-run) and no ingest.lag when no job definition has a successful run with a usable end time (<Case>)' -ForEach @(
        @{ Case = 'no run at all'; Runs = @() }
        @{ Case = 'only a failed run'; Runs = @(@{ name = 'r'; status = 'Failed'; start = '2026-11-10T02:00:00Z'; end = '2026-11-10T02:10:00Z' }) }
        @{ Case = 'a success with no end time'; Runs = @(@{ name = 'r'; status = 'Succeeded'; start = '2026-11-10T02:00:00Z'; end = 'none' }) }
        @{ Case = 'a run that is still running'; Runs = @(@{ name = 'r'; status = 'Running'; start = '2026-11-10T02:00:00Z'; end = 'none' }) }
        @{ Case = 'a success in another letter case'; Runs = @(@{ name = 'r'; status = 'succeeded'; start = '2026-11-10T02:00:00Z'; end = '2026-11-10T03:00:00Z' }) }
    ) {
        $tree = Get-IngestTree 'storage-mover'
        foreach ($run in $Runs) { if ($run.end -is [string] -and $run.end -ceq 'none') { $run.end = $null } }
        $tree.movers[0].projects[0].jobDefinitions = @(@{ name = 'jd-only'; runs = $Runs })
        $result = (Read-Mover -Tree $tree).Result
        Assert-ValidStageResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'no-ingest-run'
        @($result.measurements).Count | Should -Be 0
        @($result.findings | Where-Object { $_.id -ceq 'ingest-stale' }).Count | Should -Be 0
    }

    It 'still raises ingest-job-failed when the only run failed (no success, so no lag)' {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].projects[0].jobDefinitions = @(@{ name = 'jd-only'; runs = @(@{ name = 'r'; status = 'Failed'; start = '2026-11-10T02:00:00Z'; end = '2026-11-10T02:10:00Z' }) })
        $result = (Read-Mover -Tree $tree).Result
        $result.coverage.reason | Should -BeExactly 'no-ingest-run'
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'ingest-job-failed'
    }

    It 'gives unavailable(no-ingest-run) for a Storage Mover that has no project, and for a subscription that has none' {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].projects = @()
        (Read-Mover -Tree $tree).Result.coverage.reason | Should -BeExactly 'no-ingest-run'
        $tree.movers = @()
        $answer = Read-Mover -Tree $tree
        $answer.Result.coverage.reason | Should -BeExactly 'no-ingest-run'
        @($answer.Result.measurements).Count | Should -Be 0
    }

    It 'reads the end time <Case> as <Seconds> seconds of lag (and an unusable one as no success)' -ForEach @(
        @{ Case = 'with a positive offset (05:00+02:00)'; End = '2026-11-10T05:00:00+02:00'; Seconds = 32400 }
        @{ Case = 'with a fraction of one digit (03:00:00.5Z)'; End = '2026-11-10T03:00:00.5Z'; Seconds = 32399 }
        @{ Case = 'with a fraction of eight digits'; End = '2026-11-10T03:00:00.12345678Z'; Seconds = 32399 }
        @{ Case = 'with a negative offset (19:00-08:00 of the day before... 03:00Z)'; End = '2026-11-09T19:00:00-08:00'; Seconds = 32400 }
        @{ Case = 'in the future (one hour after now)'; End = '2026-11-10T13:00:00Z'; Seconds = 0 }
        @{ Case = 'exactly now'; End = '2026-11-10T12:00:00Z'; Seconds = 0 }
        @{ Case = 'one second before now'; End = '2026-11-10T11:59:59Z'; Seconds = 1 }
    ) {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].projects[0].jobDefinitions = @(@{ name = 'jd-only'; runs = @(@{ name = 'r'; status = 'Succeeded'; start = '2026-11-10T01:00:00Z'; end = $End }) })
        $result = (Read-Mover -Tree $tree -Option @{ rpoTarget = '1h' }).Result
        $result.measurements[0].value | Should -Be $Seconds
        $result.measurements[0].value | Should -BeGreaterOrEqual 0
    }

    It 'treats the end time <Case> as unusable: no success, no lag, and never 0' -ForEach @(
        @{ Case = 'without a zone'; End = '2026-11-10T03:00:00' }
        @{ Case = 'of the year 1 (never)'; End = '0001-01-01T00:00:00Z' }
        @{ Case = 'before the year 2000'; End = '1999-12-31T23:59:59Z' }
        @{ Case = 'before the year 2000, with eight digits of fraction (a text that stays a text)'; End = '1999-12-31T23:59:59.12345678Z' }
        @{ Case = 'that is a word'; End = 'yesterday' }
        @{ Case = 'that is a number'; End = 20261110 }
        @{ Case = 'that is empty'; End = '' }
        @{ Case = 'with a space for the T'; End = '2026-11-10 03:00:00Z' }
        @{ Case = 'with a month of 13'; End = '2026-13-10T03:00:00Z' }
    ) {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].projects[0].jobDefinitions = @(@{ name = 'jd-only'; runs = @(@{ name = 'r'; status = 'Succeeded'; start = '2026-11-10T01:00:00Z'; end = $End }) })
        $result = (Read-Mover -Tree $tree).Result
        $result.coverage.reason | Should -BeExactly 'no-ingest-run'
        @($result.measurements).Count | Should -Be 0
    }

    It 'gives unavailable(agent-offline) and the finding ingest-agent-offline when agents exist and none is reporting, and reads no lag' {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].agents[0].agentStatus = 'Offline'
        $result = (Read-Mover -Tree $tree).Result
        Assert-ValidStageResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'agent-offline'
        @($result.measurements).Count | Should -Be 0
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'ingest-agent-offline'
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].resourceRef | Should -BeLike '*/agents/agent-1'
    }

    It 'counts the agent status <Status> as <Meaning>' -ForEach @(
        @{ Status = 'Online'; Meaning = 'reporting'; Reporting = $true }
        @{ Status = 'Executing'; Meaning = 'reporting'; Reporting = $true }
        @{ Status = 'Offline'; Meaning = 'not reporting'; Reporting = $false }
        @{ Status = 'Registering'; Meaning = 'not reporting'; Reporting = $false }
        @{ Status = 'online'; Meaning = 'not reporting (the word is compared exactly)'; Reporting = $false }
        @{ Status = ''; Meaning = 'not reporting'; Reporting = $false }
        @{ Status = 'SomethingNew'; Meaning = 'not reporting (an unknown word is never a guess of health)'; Reporting = $false }
    ) {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].agents[0].agentStatus = $Status
        $result = (Read-Mover -Tree $tree).Result
        if ($Reporting) { $result.coverage.state | Should -BeExactly 'complete' } else { $result.coverage.reason | Should -BeExactly 'agent-offline' }
    }

    It 'treats a Storage Mover with no agent as normal (cloud to cloud), and with one agent offline and one online keeps the result and raises the finding' {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].agents = @()
        $none = (Read-Mover -Tree $tree).Result
        $none.coverage.state | Should -BeExactly 'complete'
        @($none.findings).Count | Should -Be 0
        $tree.movers[0].agents = @(@{ name = 'agent-1'; agentStatus = 'Online' }, @{ name = 'agent-2'; agentStatus = 'Offline' })
        $two = (Read-Mover -Tree $tree).Result
        $two.coverage.state | Should -BeExactly 'complete'
        @($two.findings).Count | Should -Be 1
        $two.findings[0].id | Should -BeExactly 'ingest-agent-offline'
        $two.findings[0].resourceRef | Should -BeLike '*/agents/agent-2'
        @($two.measurements).Count | Should -Be 1
    }

    It 'gives unavailable(customer-config) and reads nothing when an option is not usable: <Case>' -ForEach @(
        @{ Case = 'an RPO target in words'; Option = @{ rpoTarget = '4 hours' } }
        @{ Case = 'an RPO target of zero'; Option = @{ rpoTarget = '0h' } }
        @{ Case = 'an id that is not an id'; Option = @{ storageMoverId = 'mover-a' } }
        @{ Case = 'the id of another service'; Option = @{ storageMoverId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.StorageSync/storageSyncServices/s1' } }
    ) {
        $answer = Read-Mover -Option $Option
        $answer.Result.coverage.state | Should -BeExactly 'unavailable'
        $answer.Result.coverage.reason | Should -BeExactly 'customer-config'
        $answer.Mock.Calls.Count | Should -Be 0
        Assert-ValidStageResult -Result $answer.Result
    }

    It 'reads one Storage Mover when storageMoverId is given: it asks for that resource first, lists no subscription, and the result is the same' {
        $moverId = "$($script:MoverBase)/storageMovers/mover-a"
        $answer = Read-Mover -Option @{ rpoTarget = '3d'; storageMoverId = $moverId }
        $answer.Result.coverage.state | Should -BeExactly 'complete'
        $answer.Result.measurements[0].value | Should -Be 198000
        $calls = @(Get-ConnectMockCall -Mock $answer.Mock)
        $calls.Count | Should -Be 6
        $calls[0].Url | Should -BeExactly "${moverId}?api-version=2024-07-01"
        @($calls | Where-Object { $_.Url -match '^/subscriptions/[^/]+/providers/Microsoft\.StorageMover/storageMovers\?' }).Count | Should -Be 0
        Assert-NoWriteCall -Mock $answer.Mock
    }

    It 'gives unavailable(customer-config) when the Storage Mover that storageMoverId names is not found' {
        $moverId = "$($script:MoverBase)/storageMovers/mover-z"
        $answer = Read-Mover -Option @{ rpoTarget = '3d'; storageMoverId = $moverId } -Extra {
            param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern ([regex]::Escape("/storageMovers/mover-z?api-version=2024-07-01") + '\z') -Status 404 -Code 'ResourceNotFound'
        }
        $answer.Result.coverage.reason | Should -BeExactly 'customer-config'
    }

    It 'gives unavailable(<Reason>) for the answer <Status> on the list of Storage Movers, with no finding and no measurement' -ForEach @(
        @{ Status = 401; Code = 'AuthenticationFailed'; Reason = 'role' }
        @{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }
        @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
        @{ Status = 429; Code = 'TooManyRequests'; Reason = 'engine-error' }
        @{ Status = 503; Code = 'ServiceUnavailable'; Reason = 'engine-error' }
        @{ Status = 409; Code = 'MissingSubscriptionRegistration'; Reason = 'engine-error' }
    ) {
        $answer = Read-Mover -Extra {
            param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern 'storageMovers\?api-version' -Status $Status -Code $Code
        }
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly 'unavailable'
        $answer.Result.coverage.reason | Should -BeExactly $Reason
        @($answer.Result.findings).Count | Should -Be 0
        @($answer.Result.measurements).Count | Should -Be 0
        Assert-NoWriteCall -Mock $answer.Mock
    }

    It 'gives unavailable(<Reason>) and discards what it read when a later call fails (<Status> on the job runs)' -ForEach @(
        @{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }
        @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
    ) {
        $answer = Read-Mover -Extra {
            param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern 'jd-weekly/jobRuns\?api-version' -Status $Status -Code $Code
        }
        $answer.Result.coverage.reason | Should -BeExactly $Reason
        @($answer.Result.findings).Count | Should -Be 0
        @($answer.Result.measurements).Count | Should -Be 0
    }

    It 'gives unavailable(engine-error) for an answer that is not JSON' {
        $answer = Read-Mover -Extra { param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern 'storageMovers\?api-version' -Json 'not json' }
        $answer.Result.coverage.reason | Should -BeExactly 'engine-error'
    }

    It 'gives unavailable(timeout) and makes no call when the deadline has passed' {
        $context = New-IngestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(1))
        $expired = $context.PSObject.Copy()
        $expired.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1)
        $answer = Read-Mover -Context $expired
        $answer.Result.coverage.reason | Should -BeExactly 'timeout'
        $answer.Mock.Calls.Count | Should -Be 0
    }

    It 'gives partial(timeout) with what was read when the deadline passes in the middle of the read' {
        $clock = @{ Reads = 0; Soon = [datetime]::UtcNow.AddMinutes(10); Late = [datetime]::UtcNow.AddSeconds(-1) }
        $context = New-IngestContext
        Add-Member -InputObject $context -MemberType ScriptProperty -Name DeadlineUtc -Force -Value ({ $clock.Reads++; if ($clock.Reads -le 5) { $clock.Soon } else { $clock.Late } }.GetNewClosure())
        $answer = Read-Mover -Context $context
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly 'partial'
        $answer.Result.coverage.reason | Should -BeExactly 'timeout'
        $answer.Result.coverage.scope.timedOut | Should -Be 1
        $answer.Result.measurements[0].value | Should -Be 32400
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 5
    }

    It 'measures the lag against a -Now of the kind <Kind> as the instant that it names' -ForEach @(@{ Kind = 'Utc' }, @{ Kind = 'Unspecified' }, @{ Kind = 'Local' }) {
        $now = switch ($Kind) {
            'Unspecified' { [datetime]::SpecifyKind($script:Now, [System.DateTimeKind]::Unspecified) }
            'Local' { $script:Now.ToLocalTime() }
            default { $script:Now }
        }
        $mock = New-ConnectMock
        Add-MoverTree -Mock $mock -Tree (Get-IngestTree 'storage-mover')
        $result = Get-StorageMoverIngestResult -Context (New-IngestContext) -Option @{ rpoTarget = '3d' } -Now $now
        $result.measurements[0].value | Should -Be 198000
        $result.measurements[0].observedAt | Should -BeExactly '2026-11-10T12:00:00.0000000Z'
    }

    It 'gives unavailable(<Reason>) when the Storage Mover that storageMoverId names answers <Status>, after one call' -ForEach @(
        @{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }
        @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
    ) {
        $moverId = "$($script:MoverBase)/storageMovers/mover-a"
        $answer = Read-Mover -Option @{ rpoTarget = '3d'; storageMoverId = $moverId } -Extra {
            param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern ([regex]::Escape('/storageMovers/mover-a?api-version=2024-07-01') + '\z') -Status $Status -Code $Code
        }
        $answer.Result.coverage.state | Should -BeExactly 'unavailable'
        $answer.Result.coverage.reason | Should -BeExactly $Reason
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 1
    }

    It 'gives unavailable(role) for the answer 403 on the list of <List>, with no finding and no measurement, and reads nothing after it' -ForEach @(
        @{ List = 'agents'; Pattern = '/agents\?api-version'; Calls = 2 }
        @{ List = 'projects'; Pattern = '/projects\?api-version'; Calls = 3 }
        @{ List = 'job definitions'; Pattern = '/jobDefinitions\?api-version'; Calls = 4 }
    ) {
        $answer = Read-Mover -Extra { param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern $Pattern -Status 403 -Code 'AuthorizationFailed' }
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly 'unavailable'
        $answer.Result.coverage.reason | Should -BeExactly 'role'
        @($answer.Result.findings).Count | Should -Be 0
        @($answer.Result.measurements).Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be $Calls
    }

    It 'reads the answer 404 on the list of <List> as an empty list and not as a failure: <Meaning>' -ForEach @(
        @{ List = 'Storage Movers'; Pattern = 'providers/Microsoft\.StorageMover/storageMovers\?api-version'; State = 'unavailable'; Stale = 0; Lag = 'none'; Meaning = 'nothing to read' }
        @{ List = 'agents'; Pattern = '/agents\?api-version'; State = 'complete'; Stale = 0; Lag = 198000; Meaning = 'a Storage Mover with no agent is normal' }
        @{ List = 'projects'; Pattern = '/projects\?api-version'; State = 'unavailable'; Stale = 0; Lag = 'none'; Meaning = 'nothing to read' }
        @{ List = 'job definitions'; Pattern = '/jobDefinitions\?api-version'; State = 'unavailable'; Stale = 0; Lag = 'none'; Meaning = 'nothing to read' }
        @{ List = 'job runs'; Pattern = 'jd-weekly/jobRuns\?api-version'; State = 'complete'; Stale = 1; Lag = 32400; Meaning = 'a job definition with no run has no success' }
    ) {
        $answer = Read-Mover -Extra { param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern $Pattern -Status 404 -Code 'ResourceNotFound' }
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly $State
        if ($State -ceq 'unavailable') { $answer.Result.coverage.reason | Should -BeExactly 'no-ingest-run' }
        @($answer.Result.findings | Where-Object { $_.id -ceq 'ingest-stale' }).Count | Should -Be $Stale
        if ($Lag -is [string]) { @($answer.Result.measurements).Count | Should -Be 0 } else { $answer.Result.measurements[0].value | Should -Be $Lag }
    }

    It 'follows nextLink with the continuation parameter in -UriParameter, the api-version of the call and the path of the list, and takes the success from the second page' {
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].projects[0].jobDefinitions = @(@{ name = 'jd-only'; runs = @() })
        $runsPath = "$($script:MoverBase)/storageMovers/mover-a/projects/proj-1/jobDefinitions/jd-only/jobRuns"
        $answer = Read-Mover -Tree $tree -Extra {
            param($Mock)
            Add-ConnectMockRoute -Mock $Mock -PathPattern ([regex]::Escape("${runsPath}?api-version=2024-07-01") + '\z') -Body @{
                value    = @(@{ id = "$runsPath/r1"; name = 'r1'; properties = @{ status = 'Failed'; executionStartTime = '2026-11-10T08:00:00Z'; executionEndTime = '2026-11-10T08:05:00Z' } })
                nextLink = "https://management.azure.com${runsPath}?api-version=2024-07-01&`$skiptoken=page%202&other=a%26b"
            }
            Add-ConnectMockRoute -Mock $Mock -PathPattern 'skiptoken=page 2' -Body @{
                value = @(@{ id = "$runsPath/r0"; name = 'r0'; properties = @{ status = 'Succeeded'; executionStartTime = '2026-11-10T01:00:00Z'; executionEndTime = '2026-11-10T02:00:00Z' } })
            }
        }
        $answer.Result.measurements[0].value | Should -Be 36000
        $second = @(Get-ConnectMockCall -Mock $answer.Mock | Where-Object { $_.Url -like "*jd-only/jobRuns*" })[1]
        $second.Url | Should -BeExactly "${runsPath}?api-version=2024-07-01"
        $second.UriParameter['$skiptoken'] | Should -BeExactly 'page 2'
        $second.UriParameter['other'] | Should -BeExactly 'a&b'
        $second.UriParameter.ContainsKey('api-version') | Should -BeFalse
        Assert-NoUnmatchedCall -Mock $answer.Mock
    }

    It 'gives unavailable(engine-error) for a nextLink that cannot be followed: <Case>' -ForEach @(
        @{ Case = 'no continuation parameter (it would read the first page again)'; Link = 'https://management.azure.com/x?api-version=2024-07-01' }
        @{ Case = 'not https'; Link = 'http://management.azure.com/x?api-version=2024-07-01&$skiptoken=a' }
        @{ Case = 'not a URL'; Link = 'garbage' }
        @{ Case = 'a parameter without a value'; Link = 'https://management.azure.com/x?api-version=2024-07-01&skiptoken' }
        @{ Case = 'a parameter name with a space'; Link = 'https://management.azure.com/x?api-version=2024-07-01&skip%20token=a' }
    ) {
        $answer = Read-Mover -Extra {
            param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern 'storageMovers\?api-version=2024-07-01\z' -Body @{ value = @(); nextLink = $Link }
        }
        $answer.Result.coverage.state | Should -BeExactly 'unavailable'
        $answer.Result.coverage.reason | Should -BeExactly 'engine-error'
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 1 -Because 'a link that cannot be followed is not followed'
    }

    It 'stops at 20 pages of one list: unavailable(timeout) when nothing was read, and partial(timeout) with what was read otherwise' {
        $loop = { param($Mock, $Pattern, $Path) Add-ConnectMockRoute -Mock $Mock -PathPattern $Pattern -Body @{ value = @(); nextLink = "https://management.azure.com${Path}?api-version=2024-07-01&`$skiptoken=again" } }
        $moversPath = "/subscriptions/$($script:Subscription)/providers/Microsoft.StorageMover/storageMovers"
        $none = Read-Mover -Extra { param($Mock) & $loop $Mock 'storageMovers\?api-version' $moversPath }
        $none.Result.coverage.state | Should -BeExactly 'unavailable'
        $none.Result.coverage.reason | Should -BeExactly 'timeout'
        @(Get-ConnectMockCall -Mock $none.Mock).Count | Should -BeLessOrEqual 20

        $runsPath = "$($script:MoverBase)/storageMovers/mover-a/projects/proj-1/jobDefinitions/jd-weekly/jobRuns"
        $partial = Read-Mover -Extra { param($Mock) & $loop $Mock 'jd-weekly/jobRuns\?api-version' $runsPath }
        Assert-ValidStageResult -Result $partial.Result
        $partial.Result.coverage.state | Should -BeExactly 'partial'
        $partial.Result.coverage.reason | Should -BeExactly 'timeout'
        $partial.Result.coverage.scope.timedOut | Should -Be 1
        @(Get-ConnectMockCall -Mock $partial.Mock | Where-Object { $_.Url -like '*jd-weekly/jobRuns*' }).Count | Should -Be 20
        @($partial.Result.findings).Count | Should -Be 0 -Because 'a job definition whose runs were not read to the end is not reported stale'
        $partial.Result.measurements[0].value | Should -Be 32400
    }

    It 'reads a list of 200 items to the end, and cuts a list of 201 items at 200 as partial(timeout): <Count> job definitions' -ForEach @(
        @{ Count = 200; State = 'complete' }
        @{ Count = 201; State = 'partial' }
    ) {
        $tree = Get-IngestTree 'storage-mover'
        $run = @{ name = 'r'; status = 'Succeeded'; start = '2026-11-10T01:00:00Z'; end = '2026-11-10T03:00:00Z' }
        $tree.movers[0].projects[0].jobDefinitions = @(1..$Count | ForEach-Object { @{ name = ('jd-{0:d3}' -f $_); runs = @($run) } })
        $answer = Read-Mover -Tree $tree
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly $State
        if ($State -ceq 'partial') {
            $answer.Result.coverage.reason | Should -BeExactly 'timeout'
            $answer.Result.coverage.scope.timedOut | Should -Be 1
        }
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 204 -Because 'the 201st job definition is not read'
        @($answer.Result.findings).Count | Should -Be 0
        $answer.Result.measurements[0].value | Should -Be 32400
    }

    It 'does not read a next page when the list already holds 200 items: partial(timeout)' {
        $tree = Get-IngestTree 'storage-mover'
        $run = @{ name = 'r'; status = 'Succeeded'; start = '2026-11-10T01:00:00Z'; end = '2026-11-10T03:00:00Z' }
        $tree.movers[0].projects[0].jobDefinitions = @(1..200 | ForEach-Object { @{ name = ('jd-{0:d3}' -f $_); runs = @($run) } })
        $definitionsPath = "$($script:MoverBase)/storageMovers/mover-a/projects/proj-1/jobDefinitions"
        $answer = Read-Mover -Tree $tree -Extra {
            param($Mock)
            $value = @(1..200 | ForEach-Object { @{ id = ('{0}/jd-{1:d3}' -f $definitionsPath, $_); name = ('jd-{0:d3}' -f $_) } })
            Add-ConnectMockRoute -Mock $Mock -PathPattern ([regex]::Escape("${definitionsPath}?api-version=2024-07-01") + '\z') -Body @{ value = $value; nextLink = "https://management.azure.com${definitionsPath}?api-version=2024-07-01&`$skiptoken=more" }
        }
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly 'partial'
        $answer.Result.coverage.reason | Should -BeExactly 'timeout'
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 204
        Assert-NoUnmatchedCall -Mock $answer.Mock
    }

    It 'stops at 400 calls for one read: partial(timeout), no call after the 400th and no finding for a job definition that was not read' {
        $tree = Get-IngestTree 'storage-mover'
        $run = @{ name = 'r'; status = 'Succeeded'; start = '2026-11-10T01:00:00Z'; end = '2026-11-10T03:00:00Z' }
        $project = { param($Name) @{ name = $Name; jobDefinitions = @(1..200 | ForEach-Object { @{ name = ('{0}-jd-{1:d3}' -f $Name, $_); runs = @($run) } }) } }
        $tree.movers[0].projects = @((& $project 'p1'), (& $project 'p2'))
        $answer = Read-Mover -Tree $tree
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly 'partial'
        $answer.Result.coverage.reason | Should -BeExactly 'timeout'
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 400
        @($answer.Result.findings).Count | Should -Be 0
        $answer.Result.measurements[0].value | Should -Be 32400
        Assert-NoWriteCall -Mock $answer.Mock
    }

    It 'keeps a resource id that holds a secret out of the result' {
        $canary = New-ConnectCanary -Kind jwt
        $tree = Get-IngestTree 'storage-mover'
        $tree.movers[0].agents = @(@{ name = $canary; agentStatus = 'Offline' }, @{ name = 'agent-2'; agentStatus = 'Online' })
        $result = (Read-Mover -Tree $tree).Result
        $text = $result | ConvertTo-Json -Depth 10
        $text | Should -Not -Match ([regex]::Match($canary, '[0-9a-f]{20,}').Value)
    }

    It 'skips an item whose id is not a resource id of the service, without reading anything with it' {
        $answer = Read-Mover -Extra {
            param($Mock)
            Add-ConnectMockRoute -Mock $Mock -PathPattern 'storageMovers/mover-a/agents\?api-version' -Body @{ value = @(@{ id = '/subscriptions/x/../etc?x=1'; name = 'bad'; properties = @{ agentStatus = 'Offline' } }, @{ id = 5; name = 'bad2' }, @{ name = 'bad3' }) }
        }
        $answer.Result.coverage.state | Should -BeExactly 'complete'
        @($answer.Result.findings).Count | Should -Be 0
        Assert-NoUnmatchedCall -Mock $answer.Mock
    }

    It 'gives the same answer for a custom object context as for the context of New-StageContext (it reads SubscriptionId and DeadlineUtc only)' {
        $context = [pscustomobject]@{ SubscriptionId = $script:Subscription; DeadlineUtc = [datetime]::UtcNow.AddMinutes(5) }
        (Read-Mover -Context $context).Result.measurements[0].value | Should -Be 198000
    }

    It 'raises ConnectConfigError for a context without a usable subscription' {
        $failure = Get-ErrorOf { Get-StorageMoverIngestResult -Context ([pscustomobject]@{ SubscriptionId = 'not-a-guid' }) -Option @{} -Now $script:Now }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }
}

Describe 'Get-FileSyncIngestResult' {

    It 'gives a complete result for the fixture: one finding for the endpoint in error, and ingest.lag of the stalest successful upload' {
        $answer = Read-Sync
        $result = $answer.Result
        Assert-ValidStageResult -Result $result
        $result.module.id | Should -BeExactly 'file-sync-ingest'
        $result.module.class | Should -BeExactly 'protection-posture'
        $result.coverage.state | Should -BeExactly 'complete'
        ($result.coverage.scope.PSObject.Properties.Value -join ',') | Should -BeExactly 'check,4,4,0,0,0'
        @($result.findings).Count | Should -Be 1
        $result.findings[0].id | Should -BeExactly 'sync-unhealthy'
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].category | Should -BeExactly 'availability'
        $result.findings[0].resourceRef | Should -BeLike '*/serverEndpoints/ep-2'
        @($result.measurements).Count | Should -Be 1
        $result.measurements[0].name | Should -BeExactly 'ingest.lag'
        $result.measurements[0].value | Should -Be 86400
        $result.measurements[0].unit | Should -BeExactly 's'
        $result.measurements[0].source | Should -BeExactly 'platform'
        foreach ($name in 'scores', 'score', 'dimensionScores', 'verdict') { $result.PSObject.Properties.Name | Should -Not -Contain $name }
    }

    It 'reads with GET only, through the api-version of the Storage Sync constant' {
        $answer = Read-Sync
        Assert-NoWriteCall -Mock $answer.Mock
        Assert-NoUnmatchedCall -Mock $answer.Mock
        $calls = @(Get-ConnectMockCall -Mock $answer.Mock)
        $calls.Count | Should -Be 4
        foreach ($call in $calls) { $call.Method | Should -BeExactly 'GET'; $call.Url | Should -BeLike '*?api-version=2022-09-01' }
        $expected = @('/storageSyncServices?', '/storageSyncServices/sync-a/registeredServers?', '/storageSyncServices/sync-a/syncGroups?', '/syncGroups/sg-1/serverEndpoints?')
        for ($index = 0; $index -lt $expected.Count; $index++) { $calls[$index].Url | Should -BeLike "*$($expected[$index])*" }
    }

    It 'raises server-endpoint-stale when the last successful upload is older than the RPO target, and not when it is exactly as old' -ForEach @(
        @{ Target = '1440m'; StaleCount = 0 }
        @{ Target = '1439m'; StaleCount = 1 }
        @{ Target = '60m'; StaleCount = 1 }
        @{ Target = '59m'; StaleCount = 2 }
        @{ Target = '99999d'; StaleCount = 0 }
    ) {
        $result = (Read-Sync -Option @{ rpoTarget = $Target }).Result
        Assert-ValidStageResult -Result $result
        $staleFindings = @($result.findings | Where-Object { $_.id -ceq 'server-endpoint-stale' })
        $staleFindings.Count | Should -Be $StaleCount
        foreach ($finding in $staleFindings) { $finding.severity | Should -BeExactly 'high'; $finding.category | Should -BeExactly 'recovery' }
        @($result.findings | Where-Object { $_.id -ceq 'sync-unhealthy' }).Count | Should -Be 1
        $result.measurements[0].value | Should -Be 86400
    }

    It 'gives a partial(customer-config) result when there is no RPO target' {
        $result = (Read-Sync -Option @{}).Result
        Assert-ValidStageResult -Result $result
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        ($result.coverage.scope.PSObject.Properties.Value -join ',') | Should -BeExactly 'check,4,2,2,0,0'
        @($result.findings | Where-Object { $_.id -ceq 'server-endpoint-stale' }).Count | Should -Be 0
    }

    It 'maps the health word <Health> to <Meaning>' -ForEach @(
        @{ Health = 'Healthy'; Count = 0; Severity = 'none'; Meaning = 'no finding' }
        @{ Health = 'Error'; Count = 1; Severity = 'high'; Meaning = 'a high finding' }
        @{ Health = 'Unavailable'; Count = 1; Severity = 'medium'; Meaning = 'a medium finding' }
        @{ Health = 'SomethingNew'; Count = 1; Severity = 'medium'; Meaning = 'a medium finding' }
        @{ Health = 'healthy'; Count = 1; Severity = 'medium'; Meaning = 'a medium finding (compared exactly)' }
        @{ Health = 'none'; Count = 0; Severity = 'none'; Meaning = 'no finding (no status word is no claim)' }
    ) {
        $tree = Get-IngestTree 'file-sync'
        $tree.services[0].syncGroups[0].serverEndpoints = @(@{ name = 'ep-1'; combinedHealth = $(if ($Health -ceq 'none') { $null } else { $Health }); uploadSuccess = '2026-11-10T11:00:00Z'; downloadSuccess = $null })
        $result = (Read-Sync -Tree $tree).Result
        $found = @($result.findings | Where-Object { $_.id -ceq 'sync-unhealthy' })
        $found.Count | Should -Be $Count
        if ($Count -gt 0) { $found[0].severity | Should -BeExactly $Severity }
    }

    It 'takes the lag from the upload success only, never from the download success' {
        $tree = Get-IngestTree 'file-sync'
        $tree.services[0].syncGroups[0].serverEndpoints = @(@{ name = 'ep-1'; combinedHealth = 'Healthy'; uploadSuccess = '2026-11-10T11:00:00Z'; downloadSuccess = '2026-11-10T11:59:00Z' })
        (Read-Sync -Tree $tree).Result.measurements[0].value | Should -Be 3600
        $tree.services[0].syncGroups[0].serverEndpoints = @(@{ name = 'ep-1'; combinedHealth = 'Healthy'; uploadSuccess = $null; downloadSuccess = '2026-11-10T11:59:00Z' })
        $result = (Read-Sync -Tree $tree).Result
        $result.coverage.reason | Should -BeExactly 'no-ingest-run'
        @($result.measurements).Count | Should -Be 0
    }

    It 'gives unavailable(no-ingest-run) and no ingest.lag for <Case>' -ForEach @(
        @{ Case = 'no sync group'; Change = 'nogroup' }
        @{ Case = 'a sync group with no server endpoint'; Change = 'noendpoint' }
        @{ Case = 'no storage sync service'; Change = 'noservice' }
        @{ Case = 'a server endpoint that never synced'; Change = 'never' }
        @{ Case = 'an upload success that is not a real time'; Change = 'zero' }
    ) {
        $tree = Get-IngestTree 'file-sync'
        switch ($Change) {
            'nogroup' { $tree.services[0].syncGroups = @() }
            'noendpoint' { $tree.services[0].syncGroups[0].serverEndpoints = @() }
            'noservice' { $tree.services = @() }
            'never' { foreach ($endpoint in $tree.services[0].syncGroups[0].serverEndpoints) { $endpoint.uploadSuccess = $null } }
            'zero' { foreach ($endpoint in $tree.services[0].syncGroups[0].serverEndpoints) { $endpoint.uploadSuccess = '0001-01-01T00:00:00Z' } }
        }
        $result = (Read-Sync -Tree $tree).Result
        Assert-ValidStageResult -Result $result
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'no-ingest-run'
        @($result.measurements).Count | Should -Be 0
        @($result.findings | Where-Object { $_.id -ceq 'server-endpoint-stale' }).Count | Should -Be 0
    }

    It 'gives unavailable(agent-offline) when registered servers exist and none has a heartbeat of the last hour: <Case>' -ForEach @(
        @{ Case = 'a heartbeat 3601 seconds old'; Heartbeat = '2026-11-10T10:59:59Z'; Offline = $true }
        @{ Case = 'a heartbeat 3600 seconds old'; Heartbeat = '2026-11-10T11:00:00Z'; Offline = $false }
        @{ Case = 'a heartbeat 3599 seconds old'; Heartbeat = '2026-11-10T11:00:01Z'; Offline = $false }
        @{ Case = 'no heartbeat'; Heartbeat = 'none'; Offline = $true }
        @{ Case = 'a heartbeat that is not a real time'; Heartbeat = '0001-01-01T00:00:00Z'; Offline = $true }
        @{ Case = 'a heartbeat without a zone'; Heartbeat = '2026-11-10T11:50:00'; Offline = $true }
    ) {
        $tree = Get-IngestTree 'file-sync'
        $tree.services[0].registeredServers[0].lastHeartBeat = $(if ($Heartbeat -ceq 'none') { $null } else { $Heartbeat })
        $result = (Read-Sync -Tree $tree).Result
        Assert-ValidStageResult -Result $result
        if ($Offline) {
            $result.coverage.reason | Should -BeExactly 'agent-offline'
            @($result.measurements).Count | Should -Be 0
        }
        else { $result.coverage.state | Should -BeExactly 'complete' }
    }

    It 'treats a service with no registered server as normal, and one fresh server among stale ones as reporting' {
        $tree = Get-IngestTree 'file-sync'
        $tree.services[0].registeredServers = @()
        (Read-Sync -Tree $tree).Result.coverage.state | Should -BeExactly 'complete'
        $tree.services[0].registeredServers = @(@{ name = 'server-1'; lastHeartBeat = '2026-11-09T00:00:00Z' }, @{ name = 'server-2'; lastHeartBeat = '2026-11-10T11:55:00Z' })
        (Read-Sync -Tree $tree).Result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reads one service when storageSyncServiceId is given, and gives unavailable(customer-config) for an id that is not found or is not usable' {
        $serviceId = "$($script:SyncBase)/storageSyncServices/sync-a"
        $answer = Read-Sync -Option @{ rpoTarget = '2d'; storageSyncServiceId = $serviceId }
        $answer.Result.coverage.state | Should -BeExactly 'complete'
        $calls = @(Get-ConnectMockCall -Mock $answer.Mock)
        $calls.Count | Should -Be 4
        $calls[0].Url | Should -BeExactly "${serviceId}?api-version=2022-09-01"
        $missing = Read-Sync -Option @{ storageSyncServiceId = "$($script:SyncBase)/storageSyncServices/sync-z" } -Extra {
            param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern 'storageSyncServices/sync-z\?api-version' -Status 404 -Code 'ResourceNotFound'
        }
        $missing.Result.coverage.reason | Should -BeExactly 'customer-config'
        $bad = Read-Sync -Option @{ storageSyncServiceId = 'sync-a' }
        $bad.Result.coverage.reason | Should -BeExactly 'customer-config'
        $bad.Mock.Calls.Count | Should -Be 0
    }

    It 'gives unavailable(<Reason>) for the answer <Status> on the list of services' -ForEach @(
        @{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }
        @{ Status = 401; Code = 'AuthenticationFailed'; Reason = 'role' }
        @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
    ) {
        $answer = Read-Sync -Extra { param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern 'storageSyncServices\?api-version' -Status $Status -Code $Code }
        $answer.Result.coverage.reason | Should -BeExactly $Reason
        @($answer.Result.findings).Count | Should -Be 0
        Assert-ValidStageResult -Result $answer.Result
    }

    It 'measures the lag against a -Now of the kind <Kind> as the instant that it names' -ForEach @(@{ Kind = 'Utc' }, @{ Kind = 'Unspecified' }, @{ Kind = 'Local' }) {
        $now = switch ($Kind) {
            'Unspecified' { [datetime]::SpecifyKind($script:Now, [System.DateTimeKind]::Unspecified) }
            'Local' { $script:Now.ToLocalTime() }
            default { $script:Now }
        }
        $mock = New-ConnectMock
        Add-SyncTree -Mock $mock -Tree (Get-IngestTree 'file-sync')
        $result = Get-FileSyncIngestResult -Context (New-IngestContext) -Option @{ rpoTarget = '2d' } -Now $now
        $result.measurements[0].value | Should -Be 86400
        $result.measurements[0].observedAt | Should -BeExactly '2026-11-10T12:00:00.0000000Z'
    }

    It 'gives unavailable(<Reason>) when the service that storageSyncServiceId names answers <Status>, after one call' -ForEach @(
        @{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }
        @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
    ) {
        $serviceId = "$($script:SyncBase)/storageSyncServices/sync-a"
        $answer = Read-Sync -Option @{ rpoTarget = '2d'; storageSyncServiceId = $serviceId } -Extra {
            param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern ([regex]::Escape('/storageSyncServices/sync-a?api-version=2022-09-01') + '\z') -Status $Status -Code $Code
        }
        $answer.Result.coverage.state | Should -BeExactly 'unavailable'
        $answer.Result.coverage.reason | Should -BeExactly $Reason
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 1
    }

    It 'gives unavailable(role) for the answer 403 on the list of <List>, with no finding and no measurement, and reads nothing after it' -ForEach @(
        @{ List = 'registered servers'; Pattern = '/registeredServers\?api-version'; Calls = 2 }
        @{ List = 'sync groups'; Pattern = '/syncGroups\?api-version'; Calls = 3 }
        @{ List = 'server endpoints'; Pattern = '/serverEndpoints\?api-version'; Calls = 4 }
    ) {
        $answer = Read-Sync -Extra { param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern $Pattern -Status 403 -Code 'AuthorizationFailed' }
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly 'unavailable'
        $answer.Result.coverage.reason | Should -BeExactly 'role'
        @($answer.Result.findings).Count | Should -Be 0
        @($answer.Result.measurements).Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be $Calls
    }

    It 'reads the answer 404 on the list of <List> as an empty list and not as a failure: <Meaning>' -ForEach @(
        @{ List = 'storage sync services'; Pattern = 'providers/Microsoft\.StorageSync/storageSyncServices\?api-version'; State = 'unavailable'; Lag = 'none'; Meaning = 'nothing to read' }
        @{ List = 'registered servers'; Pattern = '/registeredServers\?api-version'; State = 'complete'; Lag = 86400; Meaning = 'a service with no registered server is normal' }
        @{ List = 'sync groups'; Pattern = '/syncGroups\?api-version'; State = 'unavailable'; Lag = 'none'; Meaning = 'nothing to read' }
        @{ List = 'server endpoints'; Pattern = '/serverEndpoints\?api-version'; State = 'unavailable'; Lag = 'none'; Meaning = 'nothing to read' }
    ) {
        $answer = Read-Sync -Extra { param($Mock) Add-ConnectMockRoute -Mock $Mock -PathPattern $Pattern -Status 404 -Code 'ResourceNotFound' }
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly $State
        if ($State -ceq 'unavailable') { $answer.Result.coverage.reason | Should -BeExactly 'no-ingest-run' }
        if ($Lag -is [string]) { @($answer.Result.measurements).Count | Should -Be 0 } else { $answer.Result.measurements[0].value | Should -Be $Lag }
    }

    It 'reads a list of 200 server endpoints to the end, and cuts a list of 201 at 200 as partial(timeout): <Count> server endpoints' -ForEach @(
        @{ Count = 200; State = 'complete' }
        @{ Count = 201; State = 'partial' }
    ) {
        $tree = Get-IngestTree 'file-sync'
        $tree.services[0].syncGroups[0].serverEndpoints = @(1..$Count | ForEach-Object { @{ name = ('ep-{0:d3}' -f $_); combinedHealth = 'Healthy'; uploadSuccess = '2026-11-10T09:00:00Z'; downloadSuccess = $null } })
        $answer = Read-Sync -Tree $tree
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly $State
        if ($State -ceq 'partial') {
            $answer.Result.coverage.reason | Should -BeExactly 'timeout'
            $answer.Result.coverage.scope.timedOut | Should -Be 1
        }
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 4
        $answer.Result.measurements[0].value | Should -Be 10800
        @($answer.Result.findings).Count | Should -Be 0
    }

    It 'gives partial(timeout) with what was read when the deadline passes in the middle of the read' {
        $clock = @{ Reads = 0; Soon = [datetime]::UtcNow.AddMinutes(10); Late = [datetime]::UtcNow.AddSeconds(-1) }
        $tree = Get-IngestTree 'file-sync'
        $tree.services[0].syncGroups += @{ name = 'sg-2'; serverEndpoints = @(@{ name = 'ep-9'; combinedHealth = 'Healthy'; uploadSuccess = '2026-11-10T09:00:00Z'; downloadSuccess = $null }) }
        $context = New-IngestContext
        Add-Member -InputObject $context -MemberType ScriptProperty -Name DeadlineUtc -Force -Value ({ $clock.Reads++; if ($clock.Reads -le 4) { $clock.Soon } else { $clock.Late } }.GetNewClosure())
        $answer = Read-Sync -Tree $tree -Context $context
        Assert-ValidStageResult -Result $answer.Result
        $answer.Result.coverage.state | Should -BeExactly 'partial'
        $answer.Result.coverage.reason | Should -BeExactly 'timeout'
        $answer.Result.coverage.scope.timedOut | Should -Be 1
        $answer.Result.measurements[0].value | Should -Be 86400
        @(Get-ConnectMockCall -Mock $answer.Mock).Count | Should -Be 4
    }

    It 'gives unavailable(timeout) and makes no call when the deadline has passed' {
        $expired = (New-IngestContext).PSObject.Copy()
        $expired.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1)
        $answer = Read-Sync -Context $expired
        $answer.Result.coverage.reason | Should -BeExactly 'timeout'
        $answer.Mock.Calls.Count | Should -Be 0
    }
}

Describe 'ingest.lag in both results' {

    It 'is accepted by Test-StageModuleResult, warns for a near-duplicate name, and fails another unit, in the result of <Module>' -ForEach @(@{ Module = 'storage-mover' }, @{ Module = 'file-sync' }) {
        $result = if ($Module -ceq 'storage-mover') { (Read-Mover).Result } else { (Read-Sync).Result }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings).Count | Should -Be 0

        $measured = $result.measurements[0]
        $near = $result.PSObject.Copy()
        $near.measurements = @([pscustomobject][ordered]@{ name = 'ingest.latency'; value = $measured.value; unit = $measured.unit; source = $measured.source; observedAt = $measured.observedAt })
        $nearCheck = Test-StageModuleResult -Result $near
        $nearCheck.Valid | Should -BeTrue -Because 'a well-formed name that is not in the registry is a warning, never an error'
        @($nearCheck.Warnings).Count | Should -BeGreaterThan 0
        @($nearCheck.Errors).Count | Should -Be 0

        $wrong = $result.PSObject.Copy()
        $wrong.measurements = @([pscustomobject][ordered]@{ name = $measured.name; value = $measured.value; unit = 'ms'; source = $measured.source; observedAt = $measured.observedAt })
        $wrongCheck = Test-StageModuleResult -Result $wrong
        $wrongCheck.Valid | Should -BeFalse
        @($wrongCheck.Errors).Count | Should -BeGreaterThan 0
    }

    It 'has the name, the unit and the informational flag of the registry row, and the source platform, never forge-timer' -ForEach @(@{ Module = 'storage-mover' }, @{ Module = 'file-sync' }) {
        $result = if ($Module -ceq 'storage-mover') { (Read-Mover).Result } else { (Read-Sync).Result }
        $row = Get-CanonicalMeasurementName -Name 'ingest.lag'
        $row | Should -Not -BeNullOrEmpty
        $result.measurements[0].name | Should -BeExactly $row.Name
        $result.measurements[0].unit | Should -BeExactly $row.Unit
        $row.Informational | Should -BeTrue
        $result.measurements[0].source | Should -BeExactly 'platform'
        $result.measurements[0].source | Should -Not -BeExactly 'forge-timer'
    }

    It 'is never carried by a finding: no finding text or reference holds the lag figure, in <Module>' -ForEach @(@{ Module = 'storage-mover' }, @{ Module = 'file-sync' }) {
        $result = if ($Module -ceq 'storage-mover') { (Read-Mover -Option @{ rpoTarget = '1d' }).Result } else { (Read-Sync -Option @{ rpoTarget = '1h' }).Result }
        @($result.findings).Count | Should -BeGreaterThan 0
        $figure = [string]$result.measurements[0].value
        foreach ($finding in $result.findings) {
            foreach ($member in $finding.PSObject.Properties) { ([string]$member.Value) | Should -Not -Match "(?<![0-9])$figure(?![0-9])" }
        }
        @($result.measurements | Where-Object { $_.name -ceq 'ingest.lag' }).Count | Should -Be 1
    }
}

Describe 'the three descriptors' {

    BeforeAll {
        $script:CatalogDir = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect'
        $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
        $script:RegistryName = @(Get-CanonicalMeasurementName | ForEach-Object { $_.Name })

        function Get-StringValue {
            param([AllowNull()]$Node)
            if ($Node -is [string]) { $Node }
            elseif ($Node -is [System.Collections.IDictionary]) { foreach ($key in $Node.Keys) { Get-StringValue -Node $key; Get-StringValue -Node $Node[$key] } }
            elseif ($null -ne $Node -and $Node -isnot [ValueType]) { foreach ($item in @($Node)) { Get-StringValue -Node $item } }
        }
    }

    It 'validates <Id> against the descriptor schema, with its file name, folder and script' -ForEach @(
        @{ Id = 'storage-mover-ingest' }, @{ Id = 'file-sync-ingest' }, @{ Id = 'egress-cost-model' }
    ) {
        $path = Join-Path $script:CatalogDir "$Id.json"
        $text = [System.IO.File]::ReadAllText($path)
        (Test-Json -Json $text -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        $descriptor = $text | ConvertFrom-Json -AsHashtable
        $descriptor.id | Should -BeExactly $Id
        $descriptor.stage | Should -BeExactly 'protect'
        $descriptor.implementation.script | Should -BeExactly "$Id.ps1"
        Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' "$Id.ps1") -PathType Leaf | Should -BeTrue
    }

    It 'gives <Id> the fixed members of the plan: P2, group hybrid-connect, in-development, ga, native, weight 0, disabled and advisory in every CELL type' -ForEach @(
        @{ Id = 'storage-mover-ingest'; Class = 'protection-posture'; Verdict = 'source-side'; AppliesTo = 'files' }
        @{ Id = 'file-sync-ingest'; Class = 'protection-posture'; Verdict = 'source-side'; AppliesTo = 'files' }
        @{ Id = 'egress-cost-model'; Class = 'cost-reporter'; Verdict = 'control-plane'; AppliesTo = 'environment' }
    ) {
        $descriptor = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir "$Id.json")) | ConvertFrom-Json -AsHashtable
        $descriptor.tier | Should -BeExactly 'P2'
        $descriptor.group | Should -BeExactly 'hybrid-connect'
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.native | Should -BeTrue
        $descriptor.weight | Should -Be 0
        $descriptor.class | Should -BeExactly $Class
        $descriptor.verdictSource | Should -BeExactly $Verdict
        @($descriptor.appliesTo) | Should -Be @($AppliesTo)
        @($descriptor.docs) | Should -Be @('S05', 'S12')
        @($descriptor.retires).Count | Should -Be 0
        @($descriptor.egress).Count | Should -Be 0
        $descriptor.billing.model | Should -BeExactly 'none'
        @($descriptor.defaults.byCellType.Keys).Count | Should -Be 5
        foreach ($cell in $descriptor.defaults.byCellType.Keys) {
            $descriptor.defaults.byCellType[$cell].enabled | Should -BeFalse -Because "$Id is disabled in $cell"
            $descriptor.defaults.byCellType[$cell].mode | Should -BeExactly 'advisory'
            $descriptor.defaults.byCellType[$cell].required | Should -BeFalse
        }
    }

    It 'gives the two ingest modules the Reader role of the source scope, and the model no role at all' {
        foreach ($id in 'storage-mover-ingest', 'file-sync-ingest') {
            $descriptor = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir "$id.json")) | ConvertFrom-Json -AsHashtable
            @($descriptor.identityRoles).Count | Should -Be 1
            $descriptor.identityRoles[0].kind | Should -BeExactly 'builtin'
            $descriptor.identityRoles[0].name | Should -BeExactly 'Reader'
            $descriptor.identityRoles[0].scope | Should -BeExactly 'source'
        }
        ([System.IO.File]::ReadAllText((Join-Path $script:CatalogDir 'egress-cost-model.json')) | ConvertFrom-Json -AsHashtable).identityRoles.Count | Should -Be 0
    }

    It 'carries no measurement list in <Id>: no member measurements or emits, and no value equal to a name of the registry' -ForEach @(
        @{ Id = 'storage-mover-ingest' }, @{ Id = 'file-sync-ingest' }, @{ Id = 'egress-cost-model' }
    ) {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir "$Id.json"))
        $descriptor = $text | ConvertFrom-Json -AsHashtable
        $descriptor.Keys | Should -Not -Contain 'measurements'
        $descriptor.Keys | Should -Not -Contain 'emits'
        $script:RegistryName.Count | Should -BeGreaterThan 0
        $values = @(Get-StringValue -Node $descriptor)
        foreach ($name in $script:RegistryName) { $values | Should -Not -Contain $name -Because "the registry is the one source of the measurement $name" }
        $text | Should -Not -Match 'ingest\.lag'
    }

    It 'lists the prerequisites that the module can end with, as the plan names them, with kinds the schema takes' -ForEach @(
        @{ Id = 'storage-mover-ingest'; Expected = 'customer-config:customer-config,role:rbac,no-ingest-run:customer-config,agent-offline:customer-config,engine-error:tool' }
        @{ Id = 'file-sync-ingest'; Expected = 'customer-config:customer-config,role:rbac,no-ingest-run:customer-config,agent-offline:customer-config,engine-error:tool' }
        @{ Id = 'egress-cost-model'; Expected = 'customer-config:customer-config,rate-missing:customer-config' }
    ) {
        $descriptor = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir "$Id.json")) | ConvertFrom-Json -AsHashtable
        (@($descriptor.prerequisites | ForEach-Object { "$($_.id):$($_.kind)" }) -join ',') | Should -BeExactly $Expected
    }

    It 'validates the option defaults of <Id> against its option schema, names the options that the module reads, and no other' -ForEach @(
        @{ Id = 'storage-mover-ingest'; Names = 'rpoTarget,storageMoverId,timeoutMinutes'; Source = 'IngestPath.psm1' }
        @{ Id = 'file-sync-ingest'; Names = 'rpoTarget,storageSyncServiceId,timeoutMinutes'; Source = 'IngestPath.psm1' }
        @{ Id = 'egress-cost-model'; Names = 'customerRates,dataGb,direction,sourceCloud,tier,timeoutMinutes'; Source = 'egress-cost-model.ps1' }
    ) {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir "$Id.json"))
        $descriptor = $text | ConvertFrom-Json -AsHashtable
        $schemaText = $descriptor.options.schema | ConvertTo-Json -Depth 20
        $defaultsText = $descriptor.options.defaults | ConvertTo-Json -Depth 20
        (Test-Json -Json $defaultsText -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (@($descriptor.options.schema.properties.Keys | Sort-Object) -join ',') | Should -BeExactly $Names
        (@($descriptor.options.defaults.Keys | Sort-Object) -join ',') | Should -BeExactly $Names
        $descriptor.options.schema.additionalProperties | Should -BeFalse
        $moduleText = if ($Source -ceq 'IngestPath.psm1') { $script:ModuleText } else { [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' $Source)) }
        foreach ($name in $Names.Split(',')) { if ($name -cne 'timeoutMinutes') { $moduleText | Should -Match ([regex]::Escape($name)) -Because "$Id lists the option $name, so the module must read it" } }
        (Test-Json -Json '{"unknownOption": 1}' -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'refuses an RPO target and a resource id that the option schema of <Id> does not take' -ForEach @(
        @{ Id = 'storage-mover-ingest'; Name = 'storageMoverId' }, @{ Id = 'file-sync-ingest'; Name = 'storageSyncServiceId' }
    ) {
        $descriptor = [System.IO.File]::ReadAllText((Join-Path $script:CatalogDir "$Id.json")) | ConvertFrom-Json -AsHashtable
        $schemaText = $descriptor.options.schema | ConvertTo-Json -Depth 20
        foreach ($good in '{"rpoTarget":"4h"}', '{"rpoTarget":""}', '{"rpoTarget":"99999d"}') { (Test-Json -Json $good -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeTrue -Because $good }
        foreach ($bad in '{"rpoTarget":"0h"}', '{"rpoTarget":"4 hours"}', '{"rpoTarget":"100000d"}', '{"rpoTarget":5}', "{`"$Name`":`"not an id`"}") { (Test-Json -Json $bad -Schema $schemaText -ErrorAction SilentlyContinue) | Should -BeFalse -Because $bad }
    }
}

Describe 'the two ingest stage scripts as scripts (a child process with a fake az)' -ForEach @(
    @{ Id = 'storage-mover-ingest'; Tree = 'storage-mover'; Lag = 198000; Calls = 6; OptionName = 'storageMoverId' }
    @{ Id = 'file-sync-ingest'; Tree = 'file-sync'; Lag = 86400; Calls = 4; OptionName = 'storageSyncServiceId' }
) {

    BeforeAll {
        $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' "$Id.ps1"
        $script:DriverPath = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'ingest' 'Invoke-StageDriver.ps1'

        function Get-Answer {
            # The entry of the child run for one key: { Exit, Run (calls, nonGet, result, error), Text }.
            param([Parameter(Mandatory)][string]$Key)
            [pscustomobject]@{ Exit = $script:ChildExit; Run = $script:Report[$Key]; Text = ($script:Report[$Key] | ConvertTo-Json -Depth 20) }
        }

        function Write-RouteFile {
            $collector = [pscustomobject]@{ Routes = [System.Collections.Generic.List[hashtable]]::new() }
            if ($Id -ceq 'storage-mover-ingest') { Add-MoverTree -Mock $collector -Tree (Get-IngestTree $Tree) } else { Add-SyncTree -Mock $collector -Tree (Get-IngestTree $Tree) }
            $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.routes.json')
            [System.IO.File]::WriteAllText($path, ($collector.Routes | ConvertTo-Json -Depth 20), [System.Text.UTF8Encoding]::new($false))
            $path
        }

        # All the cases of this script run in ONE child pwsh (starting it and loading the orchestrator takes seconds): the script as the orchestrator calls it.
        $routes = Write-RouteFile
        $cases = @(
            @{ key = 'pre-good'; option = @{ rpoTarget = '4h' }; preflight = $true }
            @{ key = 'pre-bad'; option = @{ rpoTarget = '4 hours'; $OptionName = 'not an id' }; preflight = $true }
            @{ key = 'run'; option = @{ rpoTarget = '3d' }; routes = $routes; now = '2026-11-10T12:00:00Z' }
            @{ key = 'run-fails'; option = @{ rpoTarget = '3d' }; now = '2026-11-10T12:00:00Z' }
            @{ key = 'run-config'; option = @{ rpoTarget = '4 hours' }; routes = $routes; now = '2026-11-10T12:00:00Z' }
        )
        $casesPath = Join-Path $TestDrive 'cases.json'
        $withScript = foreach ($case in $cases) { $case['script'] = $script:ScriptPath; [pscustomobject]$case }
        [System.IO.File]::WriteAllText($casesPath, ($withScript | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:DriverPath, '-RepoRoot', $script:RepoRoot, '-WorkDir', $TestDrive, '-CasesPath', $casesPath)
        $text = @(& (Get-Process -Id $PID).Path @arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $script:ChildExit = $LASTEXITCODE
        $parsed = @($text | ConvertFrom-Json)
        $script:Report = @{}
        for ($index = 0; $index -lt $cases.Count; $index++) { $script:Report[$cases[$index].key] = $parsed[$index] }
    }

    It 'answers -Preflight with one row, customer-config, from the options alone: <Id>' {
        $good = Get-Answer -Key 'pre-good'
        $good.Exit | Should -Be 0
        $good.Run.calls | Should -Be 0
        $rows = @($good.Run.result)
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeTrue
        $rows[0].kind | Should -BeExactly 'customer-config'
        $bad = Get-Answer -Key 'pre-bad'
        $bad.Run.calls | Should -Be 0
        @($bad.Run.result)[0].ok | Should -BeFalse
        @($bad.Run.result)[0].remediation | Should -Not -BeNullOrEmpty
        @($bad.Run.result)[0].message | Should -Match 'rpoTarget'
        @($bad.Run.result)[0].message | Should -Not -Match 'not an id|4 hours'
    }

    It 'returns one native result with GET calls only and the lag as a measurement when it runs: <Id>' {
        $answer = Get-Answer -Key 'run'
        $answer.Exit | Should -Be 0
        $answer.Run.nonGet | Should -Be 0
        $answer.Run.calls | Should -Be $Calls
        @($answer.Run.result).Count | Should -Be 1
        $result = $answer.Run.result[0]
        $result.schemaVersion | Should -Be '2.0'
        $result.stage | Should -BeExactly 'protect'
        $result.module.id | Should -BeExactly $Id
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.measurements).Count | Should -Be 1
        $result.measurements[0].name | Should -BeExactly 'ingest.lag'
        $result.measurements[0].value | Should -Be $Lag
        $result.measurements[0].unit | Should -BeExactly 's'
        foreach ($name in 'scores', 'score', 'dimensionScores', 'verdict') { $result.PSObject.Properties.Name | Should -Not -Contain $name }
    }

    It 'returns unavailable(engine-error) and exit code 0, with GET calls only, when the read fails: <Id>' {
        $answer = Get-Answer -Key 'run-fails'
        $answer.Exit | Should -Be 0
        $answer.Run.nonGet | Should -Be 0
        $answer.Run.result[0].coverage.state | Should -BeExactly 'unavailable'
        $answer.Run.result[0].coverage.reason | Should -BeExactly 'engine-error'
        @($answer.Run.result[0].measurements).Count | Should -Be 0
    }

    It 'returns unavailable(customer-config) and makes no call when an option is not usable: <Id>' {
        $answer = Get-Answer -Key 'run-config'
        $answer.Exit | Should -Be 0
        $answer.Run.calls | Should -Be 0
        $answer.Run.result[0].coverage.reason | Should -BeExactly 'customer-config'
    }

    It 'has no call to az, to a REST command or to a process in its text, no write verb, and builds no context by hand: <Id>' {
        $text = [System.IO.File]::ReadAllText($script:ScriptPath)
        foreach ($forbidden in 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Write-Host', 'Set-Content', 'Out-File', '-Method') { $text.Contains($forbidden) | Should -BeFalse -Because "the script text must not hold $forbidden" }
        $text | Should -Not -Match '(?m)^\s*&?\s*az\s'
        $text | Should -Not -Match 'Twin\s*='
    }
}
