#Requires -Version 7.4

# RecoveryCollectors.psm1, the pure core: the constants block against its sources, Get-VaultKind, Get-ProviderTimingGap, the instant reader (one definition with
# Get-MeasuredRecovery), the parser of a platform duration, the consistency table, the status tables, the hash prefix and the next-link rule.
# Nothing here calls Azure: the functions are pure. Every shape in this file is documented, derived or observed-shape: no collector was validated live.

BeforeDiscovery {
    $script:VaultKindCase = @(
        @{ Title = 'a Recovery Services vault'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a'; Kind = 'recovery-services' }
        @{ Title = 'a Recovery Services vault in other letter case'; Id = '/SUBSCRIPTIONS/00000000-0000-0000-0000-000000000000/RESOURCEGROUPS/rg-a/PROVIDERS/MICROSOFT.RECOVERYSERVICES/VAULTS/rsv-a'; Kind = 'recovery-services' }
        @{ Title = 'a Backup vault'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a'; Kind = 'backup-vault' }
        @{ Title = 'a Backup vault in other letter case'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-a/providers/microsoft.dataprotection/BACKUPVAULTS/bv-a'; Kind = 'backup-vault' }
        @{ Title = 'a Recovery Services job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a/backupJobs/j-1'; Kind = 'recovery-services' }
        @{ Title = 'a Site Recovery job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a/replicationJobs/j-1'; Kind = 'recovery-services' }
        @{ Title = 'a Recovery Services recovery point (names with semicolons)'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;rg-a;vm-a/protectedItems/VM;iaasvmcontainerv2;rg-a;vm-a/recoveryPoints/1'; Kind = 'recovery-services' }
        @{ Title = 'a Data Protection job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs/j-1'; Kind = 'backup-vault' }
        @{ Title = 'a Data Protection recovery point'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupInstances/bi-a/recoveryPoints/r-1'; Kind = 'backup-vault' }
        @{ Title = 'a Backup vault whose names hold the words RecoveryServices and vaults (a substring is no kind)'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-RecoveryServices-vaults/providers/Microsoft.DataProtection/backupVaults/RecoveryServices.vaults'; Kind = 'backup-vault' }
        @{ Title = 'a Recovery Services vault whose names hold the words DataProtection and backupVaults'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-DataProtection-backupVaults/providers/Microsoft.RecoveryServices/vaults/DataProtection.backupVaults'; Kind = 'recovery-services' }
        @{ Title = 'a virtual machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.Compute/virtualMachines/vm-a'; Kind = 'other' }
        @{ Title = 'a namespace that only starts like the Recovery Services one'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServicesX/vaults/v'; Kind = 'other' }
        @{ Title = 'a type that only starts like vaults'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaultsX/v'; Kind = 'other' }
        @{ Title = 'a Recovery Services namespace with the Data Protection type'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/backupVaults/v'; Kind = 'other' }
        @{ Title = 'a Data Protection namespace with the Recovery Services type'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/vaults/v'; Kind = 'other' }
        @{ Title = 'another namespace with the type vaults'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.KeyVault/vaults/v'; Kind = 'other' }
        @{ Title = 'a namespace with a zero-width space in it'; Id = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices' + [char]0x200B + '/vaults/v'); Kind = 'other' }
        @{ Title = 'a type with a soft hyphen in it'; Id = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backup' + [char]0xAD + 'Vaults/v'); Kind = 'other' }
        @{ Title = 'a subscription path with no provider'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a'; Kind = 'none' }
        @{ Title = 'a bare word'; Id = 'rsv-a'; Kind = 'none' }
        @{ Title = 'text that is no resource id'; Id = 'not an id at all'; Kind = 'none' }
        @{ Title = 'the empty text'; Id = ''; Kind = 'none' }
        @{ Title = 'white space'; Id = '   '; Kind = 'none' }
        @{ Title = 'a provider with no type'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices'; Kind = 'none' }
        @{ Title = 'a vault with no name'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults'; Kind = 'none' }
    )
    $script:VaultKindOddInput = @(
        @{ Title = '$null'; Value = $null }
        @{ Title = 'a number'; Value = 5 }
        @{ Title = 'a Boolean'; Value = $true }
        @{ Title = 'a list of one id'; Value = @('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a') }
        @{ Title = 'an object'; Value = ([pscustomobject]@{ id = 'x' }) }
    )

    $script:InstantCase = @(
        @{ Title = 'text with the letter Z and no fraction'; Value = '2026-11-03T15:30:05Z'; Ticks = 639293166050000000L }
        @{ Title = 'text with one fractional digit'; Value = '2026-11-03T15:30:05.5Z'; Ticks = 639293166055000000L }
        @{ Title = 'text with seven fractional digits'; Value = '2026-11-03T15:30:05.1234567Z'; Ticks = 639293166051234567L }
        @{ Title = 'text with eight fractional digits'; Value = '2026-11-03T15:30:05.12345678Z'; Ticks = $null }
        @{ Title = 'text with an offset of zero'; Value = '2026-11-03T15:30:05+00:00'; Ticks = $null }
        @{ Title = 'text with another offset'; Value = '2026-11-03T16:30:05+01:00'; Ticks = $null }
        @{ Title = 'text with a lower-case z'; Value = '2026-11-03T15:30:05z'; Ticks = $null }
        @{ Title = 'text with no zone'; Value = '2026-11-03T15:30:05'; Ticks = $null }
        @{ Title = 'a date only'; Value = '2026-11-03'; Ticks = $null }
        @{ Title = 'text with a space for the T'; Value = '2026-11-03 15:30:05Z'; Ticks = $null }
        @{ Title = 'text with a trailing space'; Value = '2026-11-03T15:30:05Z '; Ticks = $null }
        @{ Title = 'text with a leading space'; Value = ' 2026-11-03T15:30:05Z'; Ticks = $null }
        @{ Title = 'text with a final line feed'; Value = "2026-11-03T15:30:05Z`n"; Ticks = $null }
        @{ Title = 'text with Arabic-Indic digits'; Value = ('2026-11-03T' + [string][char]0x0661 + [string][char]0x0665 + ':30:05Z'); Ticks = $null }
        @{ Title = 'a day that does not exist'; Value = '2026-02-30T00:00:00Z'; Ticks = $null }
        @{ Title = 'a month that does not exist'; Value = '2026-13-01T00:00:00Z'; Ticks = $null }
        @{ Title = 'a leap second'; Value = '2026-06-30T23:59:60Z'; Ticks = $null }
        @{ Title = 'the empty text'; Value = ''; Ticks = $null }
        @{ Title = 'a word'; Value = 'yesterday'; Ticks = $null }
        @{ Title = 'a number'; Value = 5; Ticks = $null }
        @{ Title = 'a Boolean'; Value = $true; Ticks = $null }
        @{ Title = '$null'; Value = $null; Ticks = $null }
        @{ Title = 'a [datetimeoffset] of offset zero'; Value = [datetimeoffset]::new(2026, 11, 3, 15, 30, 5, [timespan]::Zero); Ticks = 639293166050000000L }
        @{ Title = 'a [datetimeoffset] with an offset (read as the same instant in UTC)'; Value = [datetimeoffset]::new(2026, 11, 3, 17, 30, 5, [timespan]::FromHours(2)); Ticks = 639293166050000000L }
        @{ Title = 'a [datetime] of the kind Utc'; Value = [datetime]::new(2026, 11, 3, 15, 30, 5, [System.DateTimeKind]::Utc); Ticks = 639293166050000000L }
        @{ Title = 'a [datetime] of the kind Unspecified'; Value = [datetime]::new(2026, 11, 3, 15, 30, 5, [System.DateTimeKind]::Unspecified); Ticks = $null }
    )

    $script:DurationCase = @(
        @{ Title = 'the observed backup job duration'; Value = 'PT41M12.2284175S'; Seconds = 2472.2284175 }
        @{ Title = 'a duration with minutes and seven digits'; Value = 'PT7M35.4099693S'; Seconds = 455.4099693 }
        @{ Title = 'a duration with seconds only and seven digits'; Value = 'PT9.8782791S'; Seconds = 9.8782791 }
        @{ Title = 'zero seconds'; Value = 'PT0S'; Seconds = 0 }
        @{ Title = 'one hour'; Value = 'PT1H'; Seconds = 3600 }
        @{ Title = 'hours, minutes and seconds'; Value = 'PT1H2M3S'; Seconds = 3723 }
        @{ Title = 'a day and hours'; Value = 'P1DT2H'; Seconds = 93600 }
        @{ Title = 'a day'; Value = 'P1D'; Seconds = 86400 }
        @{ Title = 'half a second'; Value = 'PT0.5S'; Seconds = 0.5 }
        @{ Title = 'the form hh:mm:ss with a fraction'; Value = '00:25:03.5'; Seconds = 1503.5 }
        @{ Title = 'the form hh:mm:ss of the Data Protection sample'; Value = '00:00:00'; Seconds = 0 }
        @{ Title = 'the form hh:mm:ss with seven digits'; Value = '00:25:03.1234567'; Seconds = 1503.1234567 }
        @{ Title = 'the form d.hh:mm:ss'; Value = '1.02:03:04'; Seconds = 93784 }
    )
    $script:DurationRefused = @(
        @{ Title = 'a negative ISO duration'; Value = '-PT5M' }
        @{ Title = 'a negative number of hours'; Value = 'PT-5M' }
        @{ Title = 'a month'; Value = 'P1M' }
        @{ Title = 'a year'; Value = 'P1Y' }
        @{ Title = 'a week'; Value = 'P1W' }
        @{ Title = 'a bare P'; Value = 'P' }
        @{ Title = 'a bare PT'; Value = 'PT' }
        @{ Title = 'a fraction on the hours'; Value = 'PT1.5H' }
        @{ Title = 'an eighth fractional digit'; Value = 'PT1.12345678S' }
        @{ Title = 'lower case'; Value = 'pt5m' }
        @{ Title = 'a trailing space'; Value = 'PT5M ' }
        @{ Title = 'a final line feed'; Value = "PT5M`n" }
        @{ Title = 'units in the wrong order'; Value = 'PT5M3H' }
        @{ Title = 'the empty text'; Value = '' }
        @{ Title = 'white space'; Value = ' ' }
        @{ Title = 'a bare number as text'; Value = '5' }
        @{ Title = 'a negative hh:mm:ss'; Value = '-00:25:03' }
        @{ Title = 'a plus sign before hh:mm:ss'; Value = '+00:25:03' }
        @{ Title = 'minutes and seconds only'; Value = '00:25' }
        @{ Title = 'sixty minutes'; Value = '00:60:00' }
        @{ Title = 'twenty-four hours without days'; Value = '24:00:00' }
        @{ Title = 'a one-digit hour'; Value = '1:02:03' }
        @{ Title = 'Arabic-Indic digits'; Value = ('PT' + [string][char]0x0665 + 'M') }
        @{ Title = 'an integer'; Value = 5 }
        @{ Title = 'a double'; Value = 5.5 }
        @{ Title = 'a [timespan]'; Value = ([timespan]::FromSeconds(5)) }
        @{ Title = 'a Boolean'; Value = $true }
        @{ Title = '$null'; Value = $null }
    )

    $script:ConsistencyCase = @(
        @{ Word = 'AppConsistent'; Expected = 'application' }
        @{ Word = 'FileSystemConsistent'; Expected = 'file-system' }
        @{ Word = 'CrashConsistent'; Expected = 'crash' }
        @{ Word = 'Full'; Expected = 'unknown' }
        @{ Word = 'Incremental'; Expected = 'unknown' }
        @{ Word = 'appconsistent'; Expected = 'unknown' }
        @{ Word = 'APPCONSISTENT'; Expected = 'unknown' }
        @{ Word = 'ApplicationConsistent'; Expected = 'unknown' }
        @{ Word = 'AppConsistent '; Expected = 'unknown' }
        @{ Word = ('AppConsistent' + [char]0x200B); Expected = 'unknown' }
        @{ Word = ('App' + [char]0xAD + 'Consistent'); Expected = 'unknown' }
        @{ Word = ''; Expected = 'unknown' }
        @{ Word = $null; Expected = 'unknown' }
        @{ Word = 5; Expected = 'unknown' }
    )

    $script:StateCase = @(
        @{ Kind = 'backup'; Word = 'Completed'; State = 'finished' }
        @{ Kind = 'backup'; Word = 'CompletedWithWarnings'; State = 'finished' }
        @{ Kind = 'backup'; Word = 'InProgress'; State = 'in-progress' }
        @{ Kind = 'backup'; Word = 'Failed'; State = 'failed' }
        @{ Kind = 'backup'; Word = 'Cancelled'; State = 'cancelled' }
        @{ Kind = 'backup'; Word = 'Cancelling'; State = 'other' }
        @{ Kind = 'backup'; Word = 'Started'; State = 'other' }
        @{ Kind = 'backup'; Word = 'Paused'; State = 'other' }
        @{ Kind = 'backup'; Word = 'completed'; State = 'other' }
        @{ Kind = 'backup'; Word = 'COMPLETEDWITHWARNINGS'; State = 'other' }
        @{ Kind = 'backup'; Word = 'Completed '; State = 'other' }
        @{ Kind = 'backup'; Word = ('Completed' + [char]0x200B); State = 'other' }
        @{ Kind = 'backup'; Word = ('Compl' + [char]0xAD + 'eted'); State = 'other' }
        @{ Kind = 'backup'; Word = ''; State = 'other' }
        @{ Kind = 'backup'; Word = $null; State = 'other' }
        @{ Kind = 'backup'; Word = 5; State = 'other' }
        @{ Kind = 'dataprotection'; Word = 'Completed'; State = 'finished' }
        @{ Kind = 'dataprotection'; Word = 'CompletedWithWarnings'; State = 'finished' }
        @{ Kind = 'dataprotection'; Word = 'InProgress'; State = 'in-progress' }
        @{ Kind = 'dataprotection'; Word = 'Failed'; State = 'failed' }
        @{ Kind = 'dataprotection'; Word = 'Cancelled'; State = 'failed' }
        @{ Kind = 'dataprotection'; Word = 'Started'; State = 'other' }
        @{ Kind = 'dataprotection'; Word = 'Paused'; State = 'other' }
        @{ Kind = 'dataprotection'; Word = 'Cancelling'; State = 'other' }
        @{ Kind = 'dataprotection'; Word = 'cancelled'; State = 'other' }
        @{ Kind = 'siterecovery'; Word = 'Succeeded'; State = 'finished' }
        @{ Kind = 'siterecovery'; Word = 'Failed'; State = 'failed' }
        @{ Kind = 'siterecovery'; Word = 'InProgress'; State = 'in-progress' }
        @{ Kind = 'siterecovery'; Word = 'NotStarted'; State = 'other' }
        @{ Kind = 'siterecovery'; Word = 'Cancelled'; State = 'other' }
        @{ Kind = 'siterecovery'; Word = 'Suspended'; State = 'other' }
        @{ Kind = 'siterecovery'; Word = 'Other'; State = 'other' }
        @{ Kind = 'siterecovery'; Word = 'succeeded'; State = 'other' }
        @{ Kind = 'siterecovery'; Word = 'Completed'; State = 'other' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'RecoveryCollectorsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-CollectorModule
    $script:RepoRoot = Get-CollectorRepoRoot
    $script:ModulePath = Get-CollectorLibPath -Name 'RecoveryCollectors'
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'))) -Depth 20
    $outcomePath = Join-Path $script:RepoRoot 'tests' 'scoring' 'fixtures' 'api' 'outcome.json'
    $callLogPath = Join-Path $script:RepoRoot 'tests' 'scoring' 'fixtures' 'api' 'call-log.json'
    $script:Outcome = $null
    $script:CallLog = $null
    if ((Test-Path -LiteralPath $outcomePath -PathType Leaf) -and (Test-Path -LiteralPath $callLogPath -PathType Leaf)) {
        $script:Outcome = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($outcomePath)) -Depth 20
        $script:CallLog = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($callLogPath)) -Depth 20 -NoEnumerate
    }
    $script:ProviderSchema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json'))) -Depth 30
}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'the constants block of the module against its sources' {

    It 'holds the api-versions that the observed families answered, one named constant each' {
        InModuleScope RecoveryCollectors { $script:BackupApiVersion } | Should -BeExactly '2026-10-01'
        InModuleScope RecoveryCollectors { $script:DataProtectionApiVersion } | Should -BeExactly '2026-07-01'
        InModuleScope RecoveryCollectors { $script:SiteRecoveryApiVersion } | Should -BeExactly '2026-07-01'
        if ($null -eq $script:Outcome -or $null -eq $script:CallLog) {
            Set-ItResult -Skipped -Because 'the recorded outcome and call log of the live reads are not part of this repository; only the three constants above were checked'
            return
        }
        InModuleScope RecoveryCollectors { $script:BackupApiVersion } | Should -BeExactly $script:Outcome.backupJobsApiVersion
        $backup = @($script:CallLog | Where-Object { $_.pathTemplate -clike '*/Microsoft.RecoveryServices/vaults/{vaultName}/backupJobs' } | ForEach-Object { $_.apiVersion } | Sort-Object -Unique)
        $backup | Should -HaveCount 1
        $backup[0] | Should -BeExactly (InModuleScope RecoveryCollectors { $script:BackupApiVersion })
        $site = @($script:CallLog | Where-Object { $_.pathTemplate -clike '*/replicationProtectedItems' } | ForEach-Object { $_.apiVersion } | Sort-Object -Unique)
        $site | Should -HaveCount 1
        $site[0] | Should -BeExactly (InModuleScope RecoveryCollectors { $script:SiteRecoveryApiVersion })
        $dataProtection = @($script:CallLog | Where-Object { $_.pathTemplate -clike '*/Microsoft.DataProtection/backupVaults' } | ForEach-Object { $_.apiVersion } | Sort-Object -Unique)
        $dataProtection | Should -HaveCount 1
        $dataProtection[0] | Should -BeExactly (InModuleScope RecoveryCollectors { $script:DataProtectionApiVersion })
    }

    It 'holds the page bounds, the start skew and the ambiguity bound of the library' {
        (InModuleScope RecoveryCollectors { $script:MaxJobPages }) | Should -Be 5
        (InModuleScope RecoveryCollectors { $script:MaxRecoveryPointPages }) | Should -Be 5
        (InModuleScope RecoveryCollectors { $script:StartSkewSeconds }) | Should -Be 300
        (InModuleScope RecoveryCollectors { $script:AmbiguitySeconds }) | Should -Be 60
        (InModuleScope RecoveryCollectors { $script:DurationToleranceSeconds }) | Should -Be 1
        (InModuleScope RecoveryCollectors { $script:HashPrefixLength }) | Should -Be 12
    }

    It 'names only canonical measurements, each with the unit that the canonical registry gives it' {
        $table = InModuleScope RecoveryCollectors { $script:ClockUnit }
        @($table.Keys).Count | Should -Be 8
        foreach ($name in @($table.Keys)) {
            $row = @($script:Registry.measurements | Where-Object { $_.name -ceq $name })
            $row | Should -HaveCount 1 -Because "$name is a canonical name"
            $row[0].unit | Should -BeExactly $table[$name]
        }
        @($table.Keys | Sort-Object) | Should -Be @('replication.rpo', 'restore.data.ready', 'restore.job.completed', 'restore.job.duration', 'restore.job.started', 'restore.recoverypoint.age', 'restore.recoverypoint.created', 'restore.requested')
    }

    It 'gives each module its own names: the five of the RTO and the three of the RPO, never app.ready and never an estimate' {
        $owner = InModuleScope RecoveryCollectors { $script:ModuleMeasurement }
        @($owner['rto-collector'] | Sort-Object) | Should -Be @('restore.data.ready', 'restore.job.completed', 'restore.job.duration', 'restore.job.started', 'restore.requested')
        @($owner['rpo-collector'] | Sort-Object) | Should -Be @('replication.rpo', 'restore.recoverypoint.age', 'restore.recoverypoint.created')
        $both = @($owner['rto-collector']) + @($owner['rpo-collector'])
        @($both | Select-Object -Unique) | Should -HaveCount 8
        $both | Should -Not -Contain 'app.ready'
    }

    It 'adds the four reasons of the library, which the registry does not list, and uses the canonical ones as they are' {
        $added = InModuleScope RecoveryCollectors { $script:AddedReason }
        @($added | Sort-Object) | Should -Be @('input-format', 'job-not-found', 'no-platform-job', 'platform-field-absent')
        foreach ($reason in $added) { $script:Registry.unavailableReasons | Should -Not -Contain $reason }
        foreach ($reason in @('role', 'timeout', 'customer-config', 'engine-error')) { $script:Registry.unavailableReasons | Should -Contain $reason }
    }

    It 'names the built-in role of each path by its name: Backup Reader, Reader and Site Recovery Reader' {
        $role = InModuleScope RecoveryCollectors { $script:RoleName }
        $role['backup'] | Should -BeExactly 'Backup Reader'
        $role['dataprotection'] | Should -BeExactly 'Reader'
        $role['siterecovery'] | Should -BeExactly 'Site Recovery Reader'
    }

    It 'holds the source of the age for each case, one row each (the weaker source)' {
        $table = InModuleScope RecoveryCollectors { $script:AgeSourceTable }
        $table['request-instant'] | Should -BeExactly 'forge-timer'
        $table['job-start'] | Should -BeExactly 'platform'
        @($table.Keys).Count | Should -Be 2
    }

    It 'finds no api-version date and none of the numbers of the bounds outside the constants block' {
        $start = $script:ModuleText.IndexOf('# ---- constants block', [System.StringComparison]::Ordinal)
        $end = $script:ModuleText.IndexOf('# ---- end of the constants block', [System.StringComparison]::Ordinal)
        $start | Should -BeGreaterThan 0
        $end | Should -BeGreaterThan $start
        $outside = $script:ModuleText.Substring(0, $start) + $script:ModuleText.Substring($end)
        $outside = [regex]::Replace($outside, '(?s)<#.*?#>', '')
        $outside = [regex]::Replace($outside, '(?m)^\s*#.*$', '')
        [regex]::IsMatch($outside, '\b20[0-9]{2}-[0-9]{2}-[0-9]{2}\b') | Should -BeFalse -Because 'an api-version is one named constant'
        [regex]::IsMatch($outside, '(?<![0-9.])(300|60)(?![0-9.])') | Should -BeFalse -Because 'the skew and the ambiguity bound are named constants'
        [regex]::IsMatch($outside, '-(gt|ge|lt|le|eq|ne)\s+5\b') | Should -BeFalse -Because 'the page bounds are named constants'
    }

    It 'never reads the Activity Log and never sends a time-window filter' {
        $code = [regex]::Replace($script:ModuleText, '(?s)<#.*?#>', '')
        $code = [regex]::Replace($code, '(?m)^\s*#.*$', '')
        $code | Should -Not -Match '(?i)Microsoft\.Insights|eventtypes|2015-04-01'
        $code | Should -Not -Match '(?i)startTime\s+(eq|ge|gt|le|lt)\s'
        $code | Should -Not -Match '(?i)endTime\s+(eq|ge|gt|le|lt)\s'
    }
}

Describe 'Get-VaultKind: the kind of a vault, read from whole path segments' {

    It 'reads <Title> as <Kind>' -ForEach $script:VaultKindCase {
        Get-VaultKind -VaultId $Id | Should -BeExactly $Kind
    }

    It 'reads <Title> as none' -ForEach $script:VaultKindOddInput {
        Get-VaultKind -VaultId $Value | Should -BeExactly 'none'
    }

    It 'returns one of the four words' {
        $ids = @(
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a'
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a'
            '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.Compute/virtualMachines/vm-a'
            'not an id'
        )
        $words = @(foreach ($id in $ids) { Get-VaultKind -VaultId $id })
        @($words | Select-Object -Unique | Sort-Object) | Should -Be @('backup-vault', 'none', 'other', 'recovery-services')
    }
}

Describe 'Get-ProviderTimingGap: what the provider result lacks' {

    BeforeAll {
        # A Restore member of the shape that New-StageContext gives: Timings and RecoveryPoint as objects (or null), built here from plain hashtables.
        function Get-GapRestore {
            param([hashtable]$Timing = @{}, [AllowNull()][object]$Point = $null)
            [pscustomobject]@{
                Provider      = 'contract'
                RecoveryPoint = $Point
                Timings       = [pscustomobject]$Timing
                RestoredRefs  = @()
                CleanupRefs   = @()
            }
        }
        $script:Both = @{ jobStartedAt = '2026-11-03T15:30:05Z'; jobCompletedAt = '2026-11-03T15:42:35Z' }
        $script:Point = [pscustomobject]@{ id = 'x'; createdAt = '2026-11-03T14:09:19Z'; source = 'azure-backup' }
    }

    It 'says that nothing is lacking when both job timings and the creation time are there' {
        $gap = Get-ProviderTimingGap -Restore (Get-GapRestore -Timing $script:Both -Point $script:Point)
        $gap.JobClock | Should -BeFalse
        $gap.RecoveryPointTime | Should -BeFalse
        $gap.ReplicationRpo | Should -BeFalse
    }

    It 'says that the job clock is lacking when <Which>' -ForEach @(
        @{ Which = 'the start is missing'; Timing = @{ jobCompletedAt = '2026-11-03T15:42:35Z' } }
        @{ Which = 'the end is missing'; Timing = @{ jobStartedAt = '2026-11-03T15:30:05Z' } }
        @{ Which = 'both are missing'; Timing = @{} }
        @{ Which = 'the start is the empty text'; Timing = @{ jobStartedAt = ''; jobCompletedAt = '2026-11-03T15:42:35Z' } }
        @{ Which = 'the end is white space'; Timing = @{ jobStartedAt = '2026-11-03T15:30:05Z'; jobCompletedAt = '  ' } }
        @{ Which = 'the start is null'; Timing = @{ jobStartedAt = $null; jobCompletedAt = '2026-11-03T15:42:35Z' } }
        @{ Which = 'the start is a word'; Timing = @{ jobStartedAt = 'soon'; jobCompletedAt = '2026-11-03T15:42:35Z' } }
        @{ Which = 'the end is a number'; Timing = @{ jobStartedAt = '2026-11-03T15:30:05Z'; jobCompletedAt = 7 } }
        @{ Which = 'the start has an offset'; Timing = @{ jobStartedAt = '2026-11-03T15:30:05+01:00'; jobCompletedAt = '2026-11-03T15:42:35Z' } }
        @{ Which = 'the end is a date of the kind Unspecified'; Timing = @{ jobStartedAt = '2026-11-03T15:30:05Z'; jobCompletedAt = [datetime]::new(2026, 11, 3, 15, 42, 35, [System.DateTimeKind]::Unspecified) } }
    ) {
        (Get-ProviderTimingGap -Restore (Get-GapRestore -Timing $Timing -Point $script:Point)).JobClock | Should -BeTrue
    }

    It 'says that the job clock is there when the timings are <Which>' -ForEach @(
        @{ Which = '[datetime] values of the kind Utc'; Timing = @{ jobStartedAt = [datetime]::new(2026, 11, 3, 15, 30, 5, [System.DateTimeKind]::Utc); jobCompletedAt = [datetime]::new(2026, 11, 3, 15, 42, 35, [System.DateTimeKind]::Utc) } }
        @{ Which = '[datetimeoffset] values'; Timing = @{ jobStartedAt = [datetimeoffset]::new(2026, 11, 3, 15, 30, 5, [timespan]::Zero); jobCompletedAt = [datetimeoffset]::new(2026, 11, 3, 15, 42, 35, [timespan]::Zero) } }
        @{ Which = 'text with seven digits'; Timing = @{ jobStartedAt = '2026-11-03T15:30:05.1234567Z'; jobCompletedAt = '2026-11-03T15:42:35.7654321Z' } }
    ) {
        (Get-ProviderTimingGap -Restore (Get-GapRestore -Timing $Timing -Point $script:Point)).JobClock | Should -BeFalse
    }

    It 'says that the creation time is lacking when the recovery point is <Which>' -ForEach @(
        @{ Which = 'null'; Point = $null }
        @{ Which = 'without createdAt'; Point = ([pscustomobject]@{ id = 'x'; source = 'azure-backup' }) }
        @{ Which = 'with an empty createdAt'; Point = ([pscustomobject]@{ id = 'x'; createdAt = ''; source = 'azure-backup' }) }
        @{ Which = 'with a createdAt that is no instant'; Point = ([pscustomobject]@{ id = 'x'; createdAt = 'earlier'; source = 'azure-backup' }) }
        @{ Which = 'a string'; Point = 'just text' }
    ) {
        (Get-ProviderTimingGap -Restore (Get-GapRestore -Timing $script:Both -Point $Point)).RecoveryPointTime | Should -BeTrue
    }

    It 'asks for the replication RPO only when the recovery point says that Site Recovery holds it, compared as the exact word' -ForEach @(
        @{ Source = 'azure-site-recovery'; Lacking = $true }
        @{ Source = 'azure-backup'; Lacking = $false }
        @{ Source = 'Azure-Site-Recovery'; Lacking = $false }
        @{ Source = 'azure-site-recovery '; Lacking = $false }
        @{ Source = ('azure-site-recovery' + [char]0x200B); Lacking = $false }
        @{ Source = ''; Lacking = $false }
        @{ Source = $null; Lacking = $false }
    ) {
        $point = [pscustomobject]@{ id = 'x'; createdAt = '2026-11-03T14:09:19Z'; source = $Source }
        (Get-ProviderTimingGap -Restore (Get-GapRestore -Timing $script:Both -Point $point)).ReplicationRpo | Should -Be $Lacking
    }

    It 'reads a Restore member and a Timings member that are dictionaries, a Restore that is null and a Timings that is not an object' {
        $dictionary = @{ Provider = 'x'; RecoveryPoint = @{ id = 'x'; createdAt = '2026-11-03T14:09:19Z'; source = 'azure-backup' }; Timings = @{ jobStartedAt = '2026-11-03T15:30:05Z'; jobCompletedAt = '2026-11-03T15:42:35Z' } }
        $gap = Get-ProviderTimingGap -Restore $dictionary
        $gap.JobClock | Should -BeFalse
        $gap.RecoveryPointTime | Should -BeFalse
        $none = Get-ProviderTimingGap -Restore $null
        $none.JobClock | Should -BeTrue
        $none.RecoveryPointTime | Should -BeTrue
        $none.ReplicationRpo | Should -BeFalse
        (Get-ProviderTimingGap -Restore ([pscustomobject]@{ Timings = 'text'; RecoveryPoint = $null })).JobClock | Should -BeTrue
    }

    It 'returns the three flags and nothing else' {
        $gap = Get-ProviderTimingGap -Restore (Get-GapRestore -Timing $script:Both -Point $script:Point)
        @($gap.PSObject.Properties.Name) | Should -Be @('JobClock', 'RecoveryPointTime', 'ReplicationRpo')
        foreach ($property in $gap.PSObject.Properties) { $property.Value | Should -BeOfType [bool] }
    }
}

Describe 'the instant reader: one definition with Get-MeasuredRecovery' {

    It 'reads <Title>' -ForEach $script:InstantCase {
        $instant = InModuleScope RecoveryCollectors -Parameters @{ Value = $Value } { param($Value) ConvertTo-UtcInstant -Value $Value }
        if ($null -eq $Ticks) { $instant | Should -BeNullOrEmpty }
        else {
            $instant | Should -BeOfType [datetimeoffset]
            $instant.Ticks | Should -Be $Ticks
            $instant.Offset | Should -Be ([timespan]::Zero)
        }
    }

    It 'reads a [datetime] of the kind Local as the same instant (a local proof: it tells a wrong conversion only where the zone of the machine is not UTC)' {
        $local = [datetime]::new(2026, 11, 3, 15, 30, 5, [System.DateTimeKind]::Utc).ToLocalTime()
        $local.Kind | Should -Be ([System.DateTimeKind]::Local)
        $instant = InModuleScope RecoveryCollectors -Parameters @{ Value = $local } { param($Value) ConvertTo-UtcInstant -Value $Value }
        $instant.Ticks | Should -Be 639293166050000000L
    }

    Context 'against the function of MeasuredRecovery on the same values' {
        BeforeAll {
            $script:MeasuredModule = Import-Module -Name (Get-CollectorLibPath -Name 'MeasuredRecovery') -PassThru -ErrorAction Stop
            $script:MeasuredWasLoaded = @($script:Import.Before) -contains 'MeasuredRecovery'
        }

        AfterAll {
            if (-not $script:MeasuredWasLoaded) { Get-Module -Name 'MeasuredRecovery' | Remove-Module -Force -ErrorAction SilentlyContinue }
        }

        It 'reads <Title> exactly when Get-MeasuredRecovery accepts it as an instant' -ForEach $script:InstantCase {
            $mine = InModuleScope RecoveryCollectors -Parameters @{ Value = $Value } { param($Value) ConvertTo-UtcInstant -Value $Value }
            $result = [pscustomobject]@{
                schemaVersion = '2.0'; stage = 'score'
                module        = [pscustomobject]@{ id = 'rto-collector'; version = '1.0.0' }
                measurements  = @([pscustomobject]@{ name = 'restore.requested'; value = $Value; unit = 'utc'; source = 'platform'; observedAt = '2026-11-03T15:31:00Z' })
            }
            $accepted = $true
            try { [void](Get-MeasuredRecovery -Results @($result) -Targets @()) }
            catch { $accepted = $false; $_.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult' }
            ($null -ne $mine) | Should -Be $accepted
        }
    }
}

Describe 'ConvertTo-JobDuration: a platform duration is text, and only two forms are read' {

    It 'reads <Title> as <Seconds> seconds' -ForEach $script:DurationCase {
        $span = InModuleScope RecoveryCollectors -Parameters @{ Value = $Value } { param($Value) ConvertTo-JobDuration -Value $Value }
        $span | Should -BeOfType [timespan]
        [math]::Abs($span.TotalSeconds - $Seconds) | Should -BeLessThan 0.0000002
    }

    It 'gives no duration for <Title>' -ForEach $script:DurationRefused {
        $span = InModuleScope RecoveryCollectors -Parameters @{ Value = $Value } { param($Value) ConvertTo-JobDuration -Value $Value }
        $span | Should -BeNullOrEmpty
    }

    It 'is not ConvertTo-RecoveryDuration: that parser of MeasuredRecovery refuses the observed duration and this one reads it' {
        $measured = Import-Module -Name (Get-CollectorLibPath -Name 'MeasuredRecovery') -PassThru
        try {
            { ConvertTo-RecoveryDuration -Value 'PT41M12.2284175S' } | Should -Throw -ErrorId 'InvalidTarget'
        }
        finally { if (@($script:Import.Before) -notcontains 'MeasuredRecovery') { Remove-Module -Name 'MeasuredRecovery' -Force -ErrorAction SilentlyContinue } }
        $measured | Should -Not -BeNullOrEmpty
        $span = InModuleScope RecoveryCollectors { ConvertTo-JobDuration -Value 'PT41M12.2284175S' }
        $span.TotalSeconds | Should -BeGreaterThan 2472
    }
}

Describe 'the consistency table' {

    It 'maps <Word> to <Expected>' -ForEach $script:ConsistencyCase {
        InModuleScope RecoveryCollectors -Parameters @{ Word = $Word } { param($Word) Get-ConsistencyWord -Word $Word } | Should -BeExactly $Expected
    }

    It 'has exactly the output words of the enum of restore-provider-result.schema.json, and never any other' {
        $enum = @($script:ProviderSchema.'$defs'.recoveryPoint.properties.consistency.enum)
        $table = InModuleScope RecoveryCollectors { $script:ConsistencyWord }
        $produced = @($table.Values) + @('unknown')
        @($produced | Select-Object -Unique | Sort-Object) | Should -Be @($enum | Sort-Object)
        $words = @(foreach ($word in @('AppConsistent', 'FileSystemConsistent', 'CrashConsistent', 'Full', 'Discrete')) { InModuleScope RecoveryCollectors -Parameters @{ Word = $word } { param($Word) Get-ConsistencyWord -Word $Word } })
        @($words | Select-Object -Unique | Sort-Object) | Should -Be @($enum | Sort-Object)
    }

    It 'never reads an unrecorded word as application' {
        foreach ($word in @('Full', 'Incremental', 'Discrete', 'Snapshot', 'application', 'App', 'Consistent', 'Application-Consistent')) {
            (InModuleScope RecoveryCollectors -Parameters @{ Word = $word } { param($Word) Get-ConsistencyWord -Word $Word }) | Should -Not -BeExactly 'application'
        }
    }
}

Describe 'the status tables' {

    It 'reads the <Kind> word <Word> as <State>' -ForEach $script:StateCase {
        InModuleScope RecoveryCollectors -Parameters @{ Kind = $Kind; Word = $Word } { param($Kind, $Word) Get-JobStateWord -Kind $Kind -Status $Word } | Should -BeExactly $State
    }
}

Describe 'Get-Sha256Prefix: the first 12 lower-case hexadecimal characters of the SHA-256 of the UTF-8 bytes' {

    It 'gives the prefix of the known vector for abc and for the empty text' {
        InModuleScope RecoveryCollectors { Get-Sha256Prefix -Text 'abc' } | Should -BeExactly 'ba7816bf8f01'
        InModuleScope RecoveryCollectors { Get-Sha256Prefix -Text '' } | Should -BeExactly 'e3b0c44298fc'
    }

    It 'takes the UTF-8 bytes, 12 characters, in lower case, of the text that it is given' {
        foreach ($text in @('/subscriptions/x/resourceGroups/g/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/j', ('caf' + [char]0xE9), 'plain')) {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
            $expected = (-join ([System.Security.Cryptography.SHA256]::HashData($bytes) | ForEach-Object { $_.ToString('x2') })).Substring(0, 12)
            $actual = InModuleScope RecoveryCollectors -Parameters @{ Text = $text } { param($Text) Get-Sha256Prefix -Text $Text }
            $actual | Should -BeExactly $expected
            $actual.Length | Should -Be 12
            $actual | Should -MatchExactly '^[0-9a-f]{12}$'
        }
    }
}

Describe 'ConvertFrom-NextLink: a next link is read for its path and its query only' {

    BeforeAll {
        $script:Path = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs'
        function Get-Link {
            param([string]$Query, [string]$LinkPath = $script:Path, [string]$Scheme = 'https', [string]$Link = '')
            if ($Link.Length -gt 0) { return $Link }
            "${Scheme}://arm.example.invalid${LinkPath}?${Query}"
        }
        function Read-Link {
            param([Parameter(Mandatory)][AllowEmptyString()][string]$Link, [string]$Path = $script:Path, [string]$ApiVersion = '2026-07-01')
            InModuleScope RecoveryCollectors -Parameters @{ Link = $Link; Path = $Path; ApiVersion = $ApiVersion } { param($Link, $Path, $ApiVersion) ConvertFrom-NextLink -NextLink $Link -Path $Path -ApiVersion $ApiVersion }
        }
    }

    It 'gives the path and the api-version of the request as the uri, and the other parameters as UriParameter, never the host' {
        $next = Read-Link -Link (Get-Link -Query 'api-version=2026-07-01&$skipToken=p2')
        $next | Should -Not -BeNullOrEmpty
        $next.Uri | Should -BeExactly ($script:Path + '?api-version=2026-07-01')
        $next.UriParameter | Should -BeOfType [hashtable]
        $next.UriParameter.Keys | Should -HaveCount 1
        $next.UriParameter['$skipToken'] | Should -BeExactly 'p2'
        $next.Uri | Should -Not -Match 'example'
    }

    It 'reads a link whose host is another host as the same link: the host is never taken from an answer' {
        $link = 'https://elsewhere.example.invalid' + $script:Path + '?api-version=2026-07-01&$skipToken=p3'
        (Read-Link -Link $link).Uri | Should -BeExactly ($script:Path + '?api-version=2026-07-01')
    }

    It 'decodes a value once' {
        (Read-Link -Link (Get-Link -Query 'api-version=2026-07-01&$skipToken=a%2520b')).UriParameter['$skipToken'] | Should -BeExactly 'a%20b'
        (Read-Link -Link (Get-Link -Query 'api-version=2026-07-01&$skipToken=a%3Db')).UriParameter['$skipToken'] | Should -BeExactly 'a=b'
    }

    It 'reads the path in any letter case, because a resource id is case-insensitive' {
        $link = Get-Link -Query 'api-version=2026-07-01&$skipToken=p2' -LinkPath $script:Path.ToUpperInvariant()
        (Read-Link -Link $link) | Should -Not -BeNullOrEmpty
    }

    It 'refuses <Title>' -ForEach @(
        @{ Title = 'another path'; Link = '' ; Query = 'api-version=2026-07-01&$skipToken=p2'; LinkPath = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-b/backupJobs'; Scheme = 'https' }
        @{ Title = 'a path with a trailing slash'; Link = ''; Query = 'api-version=2026-07-01&$skipToken=p2'; LinkPath = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs/'; Scheme = 'https' }
        @{ Title = 'a longer path'; Link = ''; Query = 'api-version=2026-07-01&$skipToken=p2'; LinkPath = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs/x'; Scheme = 'https' }
        @{ Title = 'another api-version'; Link = ''; Query = 'api-version=2026-10-01&$skipToken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a preview api-version'; Link = ''; Query = 'api-version=2026-07-01-preview&$skipToken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a query with no api-version'; Link = ''; Query = '$skipToken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'an api-version given twice'; Link = ''; Query = 'api-version=2026-07-01&api-version=2026-07-01&$skipToken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a parameter given twice'; Link = ''; Query = 'api-version=2026-07-01&$skipToken=p2&$skipToken=p3'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a parameter given twice in other letter case'; Link = ''; Query = 'api-version=2026-07-01&$skipToken=p2&$SKIPTOKEN=p3'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a parameter with no value sign'; Link = ''; Query = 'api-version=2026-07-01&skip'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a scheme that is not https'; Link = ''; Query = 'api-version=2026-07-01&$skipToken=p2'; LinkPath = ''; Scheme = 'http' }
        @{ Title = 'a link with a fragment'; Link = ('https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs?api-version=2026-07-01&$skipToken=p2#frag'); Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with a space'; Link = ('https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs?api-version=2026-07-01&$skipToken=p 2'); Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with a line feed'; Link = ("https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs?api-version=2026-07-01&`$skipToken=p2`n"); Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with a backslash'; Link = ('https://arm.example.invalid\subscriptions?api-version=2026-07-01'); Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with no query'; Link = ('https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.DataProtection/backupVaults/bv-a/backupJobs'); Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link that is not a url'; Link = 'p2'; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'the empty text'; Link = ''; Query = ''; LinkPath = ''; Scheme = '' }
    ) {
        $link = if ($Title -ceq 'the empty text') { '' } elseif ($Link.Length -gt 0) { $Link } else { Get-Link -Query $Query -LinkPath $(if ($LinkPath.Length -gt 0) { $LinkPath } else { $script:Path }) -Scheme $Scheme }
        Read-Link -Link $link | Should -BeNullOrEmpty
    }
}
