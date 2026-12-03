#Requires -Version 7.4
#Requires -Modules Pester

# The backup-threat-verdict scan engine.
# What it guards: the engine only reads (one GET each of the vault, the protected item and the recovery point, through
# Invoke-ScanAzRest, and nothing toward Azure Backup that writes); every documented value of the verdict property
# maps to a verdict and an unrecognized value is read as Unknown, never as clean; a restore point younger than the verdict
# window is partial; the four applicability answers (no-vm-shape, no-restored-refs, region-unsupported, customer-config);
# the coverage arithmetic (total = inspected + skipped + timedOut + failed); the severity mapping; a failing read gives
# unavailable(engine-error) and never throws; the descriptor. The base replies under tests/core-security/fixtures/replies show
# NotAvailable on the recovery point and NotConfigured on the protected item, in a vault whose source scan is Disabled. Every
# other documented value is covered by a fixture that is marked synthetic in its file name
# (tests/core-security/fixtures/backup-threat-verdict/*.synthetic.json). Azure is mocked: a shim az that exits 9 is first on the PATH,
# the fake az sits in front of it, and the last test proves that nothing but the three GET shapes of callset.json was made.
# The clock is frozen with a mock of Get-Date, so every age in the fixtures is exact. The tests that run the engine through
# Invoke-ScanEngines (the orchestrator) do not rely on the frozen clock: their points are old enough on any day after 2026-11-03.

BeforeDiscovery {
    $script:DiscoveryFixtureRoot = Join-Path $PSScriptRoot '..' '..' 'core-security' 'fixtures' 'backup-threat-verdict'

    # What the fixtures hold, read as names only: every synthetic case must have a row in the tables below.
    $script:SyntheticPointNames = @((Get-Content -LiteralPath (Join-Path $script:DiscoveryFixtureRoot 'recovery-points.synthetic.json') -Raw | ConvertFrom-Json).points | ForEach-Object { [string]$_.name })
    $script:SyntheticItemNames = @((Get-Content -LiteralPath (Join-Path $script:DiscoveryFixtureRoot 'protected-items.synthetic.json') -Raw | ConvertFrom-Json).items | ForEach-Object { [string]$_.name })
    $script:SyntheticVaultFile = Get-Content -LiteralPath (Join-Path $script:DiscoveryFixtureRoot 'vaults.synthetic.json') -Raw | ConvertFrom-Json
    $script:UnsupportedRegionCases = @($script:SyntheticVaultFile.unsupportedRegions | ForEach-Object { @{ Location = [string]$_.location } })
    $script:SupportedRegionCases = @($script:SyntheticVaultFile.supportedRegions | ForEach-Object { @{ Location = [string]$_.location } })

    # One recovery point, one protected item (Configured, Healthy), a supported vault whose source scan is not Disabled.
    # Findings are listed in the order the engine returns them: the verdict first, then what it could not recognize.
    $script:PointCases = @(
        @{ Name = 'status-healthy'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @() }
        @{ Name = 'status-unhealthy'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatStatus' }) }
        @{ Name = 'status-warning'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'medium'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatStatus' }) }
        @{ Name = 'status-unknown'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'status-notavailable'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'status-absent'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'status-unrecognized'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = "threatStatus value 'Compromised'"; Pointer = '' }) }
        @{ Name = 'status-wrong-case'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = "threatStatus value 'healthy'"; Pointer = '' }) }
        @{ Name = 'status-invisible-character'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = 'threatStatus value (unreadable value)'; Pointer = '' }) }
        @{ Name = 'status-not-text'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = 'threatStatus value (unreadable value)'; Pointer = '' }) }
        @{ Name = 'status-list-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Skipped = 1; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = 'threatStatus value (unreadable value)'; Pointer = '' }) }
        @{ Name = 'threatinfo-empty'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @() }
        @{ Name = 'threatinfo-active-critical'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'critical'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-active-high'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-active-warning'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'medium'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-active-informational'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'low'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-inprogress-high'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-ignored-critical'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'critical'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-resolved-high'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-resolved-and-active'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-unrecognized-state'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }, @{ Severity = 'info'; Category = 'malware'; Title = "threatState value 'Escalated'"; Pointer = '' }) }
        @{ Name = 'threatinfo-unrecognized-severity'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }, @{ Severity = 'info'; Category = 'malware'; Title = "threatSeverity value 'Catastrophic'"; Pointer = '' }) }
        @{ Name = 'threatinfo-closed-unrecognized-severity'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }, @{ Severity = 'info'; Category = 'malware'; Title = "threatSeverity value 'Catastrophic'"; Pointer = '' }) }
        @{ Name = 'threatinfo-entry-empty'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'threatinfo-entry-not-object'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatInfo' }) }
        @{ Name = 'time-absent'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-unparseable'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-number'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-no-zone'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-text-exactly-48-hours'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @() }
        @{ Name = 'time-text-no-zone'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-offset-exactly-48-hours'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @() }
        @{ Name = 'time-offset-one-second-short-of-48-hours'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-exactly-48-hours'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @() }
        @{ Name = 'time-one-second-short-of-48-hours'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-24-hours'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'time-72-hours'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @() }
        @{ Name = 'time-in-the-future'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'young-healthy'; State = 'partial'; Reason = 'verdict-pending-window'; Inspected = 0; Skipped = 1; Findings = @() }
        @{ Name = 'young-unhealthy'; State = 'complete'; Reason = ''; Inspected = 1; Skipped = 0; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.threatStatus' }) }
    )

    # A protected item and a recovery point together, in a supported and enabled vault.
    $script:ItemCases = @(
        @{ Item = 'configured-nothreatsreported'; Point = 'status-healthy'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @() }
        @{ Item = 'configured-unknown'; Point = 'status-healthy'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @() }
        @{ Item = 'alias-no-threats-reported'; Point = 'status-healthy'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @() }
        @{ Item = 'configured-suspicious'; Point = 'status-healthy'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @() }
        @{ Item = 'alias-suspicious-rps-found'; Point = 'status-healthy'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @() }
        @{ Item = 'configured-suspicious'; Point = 'status-notavailable'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.sourceSideScanInfo.sourceSideScanSummary' }) }
        @{ Item = 'configured-suspicious'; Point = 'status-unknown'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.sourceSideScanInfo.sourceSideScanSummary' }) }
        @{ Item = 'alias-suspicious-rps-found'; Point = 'status-notavailable'; State = 'complete'; Reason = ''; Inspected = 1; Findings = @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious'; Pointer = '#properties.sourceSideScanInfo.sourceSideScanSummary' }) }
        @{ Item = 'configured-healthy'; Point = 'status-notavailable'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @() }
        @{ Item = 'configured-notapplicable'; Point = 'status-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @() }
        @{ Item = 'notapplicable-notapplicable'; Point = 'status-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @() }
        @{ Item = 'alias-not-applicable'; Point = 'status-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @() }
        @{ Item = 'info-absent'; Point = 'status-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @() }
        @{ Item = 'status-unrecognized'; Point = 'status-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = "sourceSideScanStatus value 'Pending'"; Pointer = '' }) }
        @{ Item = 'summary-unrecognized'; Point = 'status-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = "sourceSideScanSummary value 'Maybe'"; Pointer = '' }) }
        @{ Item = 'status-list-configured'; Point = 'status-healthy'; State = 'partial'; Reason = 'verdict-unknown'; Inspected = 0; Findings = @(@{ Severity = 'info'; Category = 'malware'; Title = 'sourceSideScanStatus value (unreadable value)'; Pointer = '' }) }
    )

    # The protected item says the threat detection is not configured (or failed to configure): customer-config, and the read of the point is never made.
    $script:ItemGapCases = @(
        @{ Item = 'notconfigured-unknown'; Title = 'not configured on the protected item'; Remediation = 'enable threat detection in the vault; Forge never does' }
        @{ Item = 'alias-not-configured'; Title = 'not configured on the protected item'; Remediation = 'enable threat detection in the vault; Forge never does' }
        @{ Item = 'configurationfailed-unknown'; Title = 'configuration failed on the protected item'; Remediation = 'repair the threat detection configuration of the protected item in the vault; Forge never does' }
        @{ Item = 'alias-configuration-failed'; Title = 'configuration failed on the protected item'; Remediation = 'repair the threat detection configuration of the protected item in the vault; Forge never does' }
    )

    # Every documented value and the portal names, with the meaning and severity the engine table must hold.
    $script:DocumentedRows = @(
        'threatStatus|Healthy|clean|'
        'threatStatus|UnHealthy|suspicious|high'
        'threatStatus|Warning|suspicious|medium'
        'threatStatus|Unknown|unknown|'
        'threatStatus|NotAvailable|unknown|'
        'threatState|Active|open|'
        'threatState|InProgress|open|'
        'threatState|Ignored|closed|'
        'threatState|Resolved|closed|'
        'threatSeverity|Critical|severity|critical'
        'threatSeverity|High|severity|high'
        'threatSeverity|Warning|severity|medium'
        'threatSeverity|Informational|severity|low'
        'sourceSideScanStatus|Configured|configured|'
        'sourceSideScanStatus|NotConfigured|not-configured|'
        'sourceSideScanStatus|Not Configured|not-configured|'
        'sourceSideScanStatus|ConfigurationFailed|configuration-failed|'
        'sourceSideScanStatus|Configuration Failed|configuration-failed|'
        'sourceSideScanStatus|NotApplicable|not-applicable|'
        'sourceSideScanStatus|Not Applicable|not-applicable|'
        'sourceSideScanSummary|Unknown|unknown|'
        'sourceSideScanSummary|NotApplicable|not-applicable|'
        'sourceSideScanSummary|Not Applicable|not-applicable|'
        'sourceSideScanSummary|Suspicious|suspicious|high'
        'sourceSideScanSummary|Suspicious RPs found|suspicious|high'
        'sourceSideScanSummary|Healthy|clean|'
        'sourceSideScanSummary|NoThreatsReported|clean|'
        'sourceSideScanSummary|No Threats Reported|clean|'
    )
    $script:DocumentedRowGuard = @(@{ Expected = $script:DocumentedRows })

    # The number of findings is a key of its own, because the name of a test cannot count them.
    foreach ($row in @($script:PointCases) + @($script:ItemCases)) { $row['FindingCount'] = @($row.Findings).Count }

    # A restored VM reference with no usable restore point id, and a read that fails: data only, the replies are made at run time.
    $script:MissingPointCases = @(
        @{ Label = 'no member'; Kind = 'no-member' }
        @{ Label = 'an empty text'; Kind = 'empty' }
    )
    $script:FailedReadCases = @(
        @{ Label = '403 on the vault'; Where = 'vault'; Kind = 'forbidden' }
        @{ Label = '404 on the vault'; Where = 'vault'; Kind = 'not-found' }
        @{ Label = '500 on the protected item'; Where = 'item'; Kind = 'server-error' }
        @{ Label = '403 on the recovery point'; Where = 'point'; Kind = 'forbidden' }
        @{ Label = 'the exit code 9 of the guard shim'; Where = 'vault'; Kind = 'shim' }
        @{ Label = 'output that is not JSON'; Where = 'vault'; Kind = 'not-json' }
        @{ Label = 'an empty body on the recovery point'; Where = 'point'; Kind = 'empty-body' }
        @{ Label = 'an empty body on the vault'; Where = 'vault'; Kind = 'empty-body' }
        @{ Label = 'an empty body on the protected item'; Where = 'item'; Kind = 'empty-body' }
        @{ Label = 'a list and not an object on the vault'; Where = 'vault'; Kind = 'json-array' }
        @{ Label = 'a list and not an object on the protected item'; Where = 'item'; Kind = 'json-array' }
        @{ Label = 'a list and not an object on the recovery point'; Where = 'point'; Kind = 'json-array' }
    )

    $script:CoverageGuard = @(@{
            MissingPoints = @($script:SyntheticPointNames | Where-Object { $_ -cnotin @($script:PointCases | ForEach-Object { $_.Name }) })
            ExtraPoints   = @($script:PointCases | ForEach-Object { $_.Name } | Where-Object { $_ -cnotin $script:SyntheticPointNames })
            MissingItems  = @($script:SyntheticItemNames | Where-Object { $_ -cnotin @(@($script:ItemCases | ForEach-Object { $_.Item }) + @($script:ItemGapCases | ForEach-Object { $_.Item }) + @('configured-healthy')) })
            ExtraItems    = @((@($script:ItemCases | ForEach-Object { $_.Item }) + @($script:ItemGapCases | ForEach-Object { $_.Item })) | Where-Object { $_ -cnotin $script:SyntheticItemNames })
        })

    # Ids that are not a restore point the engine can read.
    $script:UnreadableIdCases = @(
        @{ Label = 'a bare token'; Id = 'rp-example-001' }
        @{ Label = 'the id of a vault'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example' }
        @{ Label = 'the id of a protected item'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/iaasvmcontainerv2;rg-source-example;vm-example/protectedItems/vm;iaasvmcontainerv2;rg-source-example;vm-example' }
        @{ Label = 'a recovery point of another provider'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.Storage/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1' }
        @{ Label = 'a recovery point with a trailing line feed'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1`n" }
        @{ Label = 'a recovery point with a query string'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1?api-version=2026-07-01' }
        @{ Label = 'a resource group with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source(example)/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1' }
        @{ Label = 'an ampersand in the item name'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i&1/recoveryPoints/1' }
        @{ Label = 'a Kelvin sign in the vault name'; Id = ('/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-' + [string][char]0x212A + 'x/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1') }
        @{ Label = 'a subscription that is not a GUID'; Id = '/subscriptions/not-a-guid/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1' }
        @{ Label = 'a path that climbs out with dot dot'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/../x/y' }
        @{ Label = 'a recovery point id with a space'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1 2' }
        @{ Label = 'a recovery point named with dots only'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/..' }
        @{ Label = 'a resource group named with dots only'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/../providers/Microsoft.RecoveryServices/vaults/rsv-example/backupFabrics/Azure/protectionContainers/c1/protectedItems/i1/recoveryPoints/1' }
    )

    # What the planted-defect scan must refuse, and what it must let through.
    $script:PlantedWriteCases = @(
        @{ Label = 'a POST to the vault'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u -Method POST' }
        @{ Label = 'a quoted POST'; Text = "Invoke-ScanAzRest -Context `$c -Uri `$u -Method 'POST'" }
        @{ Label = 'a PUT'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u -Method PUT' }
        @{ Label = 'a PATCH'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u -Method PATCH' }
        @{ Label = 'a DELETE'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u -Method DELETE' }
        @{ Label = 'a method held in a variable'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u -Method $verb' }
        @{ Label = 'a method parameter with a colon'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u -Method:POST' }
        @{ Label = 'a body sent with the call'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u -Body @{ a = 1 }' }
        @{ Label = 'the write action configureSourceScan in a string'; Text = '$u = "$item/configureSourceScan"' }
        @{ Label = 'the write action configureSourceScan in a command'; Text = 'configureSourceScan $item' }
        @{ Label = 'a direct az call'; Text = 'az rest --method post --url $u' }
        @{ Label = 'Invoke-RestMethod'; Text = 'Invoke-RestMethod -Method Post -Uri $u' }
        @{ Label = 'the word DELETE in a string'; Text = '$verb = "DELETE"' }
        @{ Label = 'a log query that could post'; Text = 'Invoke-ScanLogQuery -Context $c -Query $q' }
    )
    $script:PlantedCleanCases = @(
        @{ Label = 'a plain read'; Text = 'Invoke-ScanAzRest -Context $c -Uri $u' }
        @{ Label = 'a read that names GET'; Text = "Invoke-ScanAzRest -Context `$c -Uri `$u -Method 'GET'" }
        @{ Label = 'a comment that mentions POST and configureSourceScan'; Text = "# never POST, never configureSourceScan`nInvoke-ScanAzRest -Context `$c -Uri `$u" }
    )

    $script:WindowOptionCases = @(
        @{ Label = '0'; Value = 0 }
        @{ Label = 'a negative number'; Value = -5 }
        @{ Label = 'text'; Value = 'abc' }
        @{ Label = 'a numeric text'; Value = '1' }
        @{ Label = 'a boolean'; Value = $true }
        @{ Label = 'null'; Value = $null }
        @{ Label = 'not a number'; Value = [double]::NaN }
        @{ Label = 'infinity'; Value = [double]::PositiveInfinity }
        @{ Label = 'an array'; Value = @(1, 2) }
    )

    # A restore point that carries two or three signals. Status is its threatStatus ('' for none), Entries the threatSeverity values of its
    # threatInfo entries in list order, Summary says that its item reports Suspicious. The engine looks at the signals in this order: the
    # threatStatus, each threatInfo entry in list order, the item summary. Severity is what the one finding must carry, and Evidence names the
    # signal whose pointer the finding must give: the signal that carried the severity, the first of them when several are equal.
    # Every pair of two severities is here, with the higher one in front and with the higher one behind.
    $script:SignalCases = @(
        @{ Label = 'critical over high, the higher in front (two entries)'; Status = ''; Entries = @('Critical', 'High'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'critical over high, the higher behind (two entries)'; Status = ''; Entries = @('High', 'Critical'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'critical over medium, the higher in front (two entries)'; Status = ''; Entries = @('Critical', 'Warning'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'critical over medium, the higher behind (two entries)'; Status = ''; Entries = @('Warning', 'Critical'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'critical over low, the higher in front (two entries)'; Status = ''; Entries = @('Critical', 'Informational'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'critical over low, the higher behind (two entries)'; Status = ''; Entries = @('Informational', 'Critical'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'high over medium, the higher in front (two entries)'; Status = ''; Entries = @('High', 'Warning'); Summary = $false; Severity = 'high'; Evidence = 'threatInfo' }
        @{ Label = 'high over medium, the higher behind (two entries)'; Status = ''; Entries = @('Warning', 'High'); Summary = $false; Severity = 'high'; Evidence = 'threatInfo' }
        @{ Label = 'high over low, the higher in front (two entries)'; Status = ''; Entries = @('High', 'Informational'); Summary = $false; Severity = 'high'; Evidence = 'threatInfo' }
        @{ Label = 'high over low, the higher behind (two entries)'; Status = ''; Entries = @('Informational', 'High'); Summary = $false; Severity = 'high'; Evidence = 'threatInfo' }
        @{ Label = 'medium over low, the higher in front (two entries)'; Status = ''; Entries = @('Warning', 'Informational'); Summary = $false; Severity = 'medium'; Evidence = 'threatInfo' }
        @{ Label = 'medium over low, the higher behind (two entries)'; Status = ''; Entries = @('Informational', 'Warning'); Summary = $false; Severity = 'medium'; Evidence = 'threatInfo' }
        @{ Label = 'high over medium, the higher in front (UnHealthy status, Warning entry)'; Status = 'UnHealthy'; Entries = @('Warning'); Summary = $false; Severity = 'high'; Evidence = 'threatStatus' }
        @{ Label = 'high over medium, the higher behind (Warning status, High entry)'; Status = 'Warning'; Entries = @('High'); Summary = $false; Severity = 'high'; Evidence = 'threatInfo' }
        @{ Label = 'critical over high, the higher behind (UnHealthy status, Critical entry)'; Status = 'UnHealthy'; Entries = @('Critical'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'critical over medium, the higher behind (Warning status, Critical entry)'; Status = 'Warning'; Entries = @('Critical'); Summary = $false; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'high over low, the higher in front (UnHealthy status, Informational entry)'; Status = 'UnHealthy'; Entries = @('Informational'); Summary = $false; Severity = 'high'; Evidence = 'threatStatus' }
        @{ Label = 'medium over low, the higher in front (Warning status, Informational entry)'; Status = 'Warning'; Entries = @('Informational'); Summary = $false; Severity = 'medium'; Evidence = 'threatStatus' }
        @{ Label = 'critical over high, the higher in front (Critical entry, Suspicious item summary)'; Status = ''; Entries = @('Critical'); Summary = $true; Severity = 'critical'; Evidence = 'threatInfo' }
        @{ Label = 'high over medium, the higher behind (Warning entry, Suspicious item summary)'; Status = ''; Entries = @('Warning'); Summary = $true; Severity = 'high'; Evidence = 'summary' }
        @{ Label = 'high over low, the higher behind (Informational entry, Suspicious item summary)'; Status = ''; Entries = @('Informational'); Summary = $true; Severity = 'high'; Evidence = 'summary' }
        @{ Label = 'high over medium, the higher behind (Warning status, Suspicious item summary)'; Status = 'Warning'; Entries = @(); Summary = $true; Severity = 'high'; Evidence = 'summary' }
        @{ Label = 'high over medium and low, the higher behind (Warning status, Informational entry, Suspicious item summary)'; Status = 'Warning'; Entries = @('Informational'); Summary = $true; Severity = 'high'; Evidence = 'summary' }
        @{ Label = 'critical over high, the higher in the middle (UnHealthy status, Critical entry, Suspicious item summary)'; Status = 'UnHealthy'; Entries = @('Critical'); Summary = $true; Severity = 'critical'; Evidence = 'threatInfo' }
    )

    # Two or three signals of one severity: the first in the order of the engine gives the pointer.
    $script:TieCases = @(
        @{ Label = 'high and high, the threatStatus is in front of a threatInfo entry'; Status = 'UnHealthy'; Entries = @('High'); Summary = $false; Severity = 'high'; Evidence = 'threatStatus' }
        @{ Label = 'high and high, a threatInfo entry is in front of the Suspicious item summary'; Status = ''; Entries = @('High'); Summary = $true; Severity = 'high'; Evidence = 'threatInfo' }
        @{ Label = 'high and high, the threatStatus is in front of the Suspicious item summary'; Status = 'UnHealthy'; Entries = @(); Summary = $true; Severity = 'high'; Evidence = 'threatStatus' }
        @{ Label = 'medium and medium, the threatStatus is in front of a threatInfo entry'; Status = 'Warning'; Entries = @('Warning'); Summary = $false; Severity = 'medium'; Evidence = 'threatStatus' }
        @{ Label = 'high, high and high, the threatStatus is first of the three'; Status = 'UnHealthy'; Entries = @('High'); Summary = $true; Severity = 'high'; Evidence = 'threatStatus' }
    )

    # The reasons of a result that is not complete, highest first, and every pair of them: in a run where both apply, the higher is the reason.
    $script:ReasonsHighestFirst = @('timeout', 'engine-error', 'no-restored-refs', 'region-unsupported', 'customer-config', 'verdict-unknown', 'verdict-pending-window')
    $script:ReasonPairCases = @()
    for ($higher = 0; $higher -lt $script:ReasonsHighestFirst.Count - 1; $higher++) {
        for ($lower = $higher + 1; $lower -lt $script:ReasonsHighestFirst.Count; $lower++) {
            $script:ReasonPairCases += @{ Higher = $script:ReasonsHighestFirst[$higher]; Lower = $script:ReasonsHighestFirst[$lower] }
        }
    }
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:EnginePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'scan-engines' 'backup-threat-verdict.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines' 'backup-threat-verdict.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'scan-engine-descriptor.schema.json'
    $script:ResultSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json'
    $script:CommonPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures'
    $script:ReplyRoot = Join-Path $script:FixtureRoot 'replies' 'backup-threat-verdict'
    $script:SyntheticRoot = Join-Path $script:FixtureRoot 'backup-threat-verdict'
    $script:ResultSchema = Get-Content -LiteralPath $script:ResultSchemaPath -Raw
    $script:DescriptorSchema = Get-Content -LiteralPath $script:DescriptorSchemaPath -Raw

    $script:RemediationNotConfigured = 'enable threat detection in the vault; Forge never does'
    $script:DocumentedReasons = @('no-vm-shape', 'no-restored-refs', 'region-unsupported', 'customer-config', 'verdict-pending-window', 'verdict-unknown', 'timeout', 'engine-error')
    $script:ReasonsSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $script:FrozenNow = [datetime]::new(2026, 11, 3, 12, 0, 0, [System.DateTimeKind]::Utc)

    # The ids of the test context: obviously fake, one subscription of zeros, two vaults, three protected items, four recovery points.
    $script:Subscription = '00000000-0000-0000-0000-000000000000'
    $script:VaultA = "/subscriptions/$script:Subscription/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-example"
    $script:VaultB = "/subscriptions/$script:Subscription/resourceGroups/rg-source-example/providers/Microsoft.RecoveryServices/vaults/rsv-other"
    $script:ItemA = "$script:VaultA/backupFabrics/Azure/protectionContainers/iaasvmcontainerv2;rg-source-example;vm-example/protectedItems/vm;iaasvmcontainerv2;rg-source-example;vm-example"
    $script:ItemB = "$script:VaultA/backupFabrics/Azure/protectionContainers/iaasvmcontainerv2;rg-source-example;vm-second/protectedItems/vm;iaasvmcontainerv2;rg-source-example;vm-second"
    $script:ItemC = "$script:VaultB/backupFabrics/Azure/protectionContainers/iaasvmcontainerv2;rg-source-example;vm-third/protectedItems/vm;iaasvmcontainerv2;rg-source-example;vm-third"
    $script:Point1 = "$script:ItemA/recoveryPoints/1100000000000001"
    $script:Point2 = "$script:ItemA/recoveryPoints/1100000000000002"
    $script:Point3 = "$script:ItemB/recoveryPoints/1100000000000003"
    $script:Point4 = "$script:ItemC/recoveryPoints/1100000000000004"
    $script:ArmHost = 'https://management.azure.com'

    # The pointer that the finding of a suspicious point gives for the signal that carried its severity.
    $script:EvidencePointer = @{
        threatStatus = $script:Point1 + '#properties.threatStatus'
        threatInfo   = $script:Point1 + '#properties.threatInfo'
        summary      = $script:ItemA + '#properties.sourceSideScanInfo.sourceSideScanSummary'
    }
    # No real az: a shim first on the PATH that exits 9, and an empty Azure configuration folder. The fake az below sits in
    # front of it; a call that the fake does not answer is a violation, so no test can reach the shim unseen.
    $script:Guard = Enter-NoAzureGuard -Root $TestDrive
    $script:SavedTemp = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $script:TempFolder = Join-Path $TestDrive 'tmp'
    $null = New-Item -ItemType Directory -Path $script:TempFolder -Force
    $env:TMP = $script:TempFolder
    $env:TEMP = $script:TempFolder
    $env:TMPDIR = $script:TempFolder

    # No -Force after a Mock exists: a forced import would discard the mock.
    Import-Module $script:CommonPath
    Import-Module (Join-Path (Split-Path -Parent $script:CommonPath) 'ScanOrchestrator.psm1')

    # The base replies, as text, and the synthetic cases as the raw text of their properties
    # (System.Text.Json keeps a date as the text it was written in).
    $script:BaseVaultText = [System.IO.File]::ReadAllText((Join-Path $script:ReplyRoot 'vault.json'))
    $script:BaseItemText = [System.IO.File]::ReadAllText((Join-Path $script:ReplyRoot 'protected-item.json'))
    $script:BasePointText = [System.IO.File]::ReadAllText((Join-Path $script:ReplyRoot 'recovery-point.json'))

    function Read-CaseProperty {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$ArrayName)
        $table = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($Path))
        try {
            foreach ($element in $document.RootElement.GetProperty($ArrayName).EnumerateArray()) {
                $table[$element.GetProperty('name').GetString()] = $element.GetProperty('properties').GetRawText()
            }
        }
        finally { $document.Dispose() }
        return , $table
    }
    $script:PointProperty = Read-CaseProperty -Path (Join-Path $script:SyntheticRoot 'recovery-points.synthetic.json') -ArrayName 'points'
    $script:ItemProperty = Read-CaseProperty -Path (Join-Path $script:SyntheticRoot 'protected-items.synthetic.json') -ArrayName 'items'
    $script:VaultFile = Get-Content -LiteralPath (Join-Path $script:SyntheticRoot 'vaults.synthetic.json') -Raw | ConvertFrom-Json

    # What the fake az answers, as the text that az rest prints.
    function Get-OkReply {
        param([Parameter(Mandatory)][string]$Text)
        @{ ExitCode = 0; Output = @($Text) }
    }

    function Get-FailReply {
        param([string]$Phrase = 'Forbidden', [string]$Code = 'AuthorizationFailed', [int]$ExitCode = 1)
        @{ ExitCode = $ExitCode; Output = @(('ERROR: {0}({{"error":{{"code":"{1}"}}}})' -f $Phrase, $Code)) }
    }

    function Get-FailedReadReply {
        param([Parameter(Mandatory)][string]$Kind)
        switch ($Kind) {
            'forbidden' { Get-FailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed' }
            'not-found' { Get-FailReply -Phrase 'Not Found' -Code 'ResourceNotFound' }
            'server-error' { Get-FailReply -Phrase 'Internal Server Error' -Code 'InternalServerError' }
            'shim' { @{ ExitCode = 9; Output = @('unmocked az call: rest') } }
            'not-json' { @{ ExitCode = 0; Output = @('this is not json') } }
            'empty-body' { @{ ExitCode = 0; Output = @() } }
            'json-array' { @{ ExitCode = 0; Output = @('[1,2]') } }
            default { throw "no such kind of failed read: $Kind" }
        }
    }

    function Get-VaultReply {
        param([string]$Location = 'westus', [AllowNull()][string]$State = 'Enabled')
        $node = [System.Text.Json.Nodes.JsonNode]::Parse($script:BaseVaultText)
        $node['location'] = [System.Text.Json.Nodes.JsonValue]::Create($Location)
        $settings = $node['properties']['securitySettings']
        if ($null -eq $State) { [void]$settings.AsObject().Remove('sourceScanConfiguration') }
        else { $settings['sourceScanConfiguration']['state'] = [System.Text.Json.Nodes.JsonValue]::Create($State) }
        Get-OkReply -Text $node.ToJsonString()
    }

    function Get-ItemReply {
        param([Parameter(Mandatory)][string]$Name)
        if ($Name -ceq 'live') { return (Get-OkReply -Text $script:BaseItemText) }
        $node = [System.Text.Json.Nodes.JsonNode]::Parse($script:BaseItemText)
        $node['properties'] = [System.Text.Json.Nodes.JsonNode]::Parse($script:ItemProperty[$Name])
        Get-OkReply -Text $node.ToJsonString()
    }

    function Get-PointReply {
        param([Parameter(Mandatory)][string]$Name)
        if ($Name -ceq 'live') { return (Get-OkReply -Text $script:BasePointText) }
        $node = [System.Text.Json.Nodes.JsonNode]::Parse($script:BasePointText)
        $node['properties'] = [System.Text.Json.Nodes.JsonNode]::Parse($script:PointProperty[$Name])
        Get-OkReply -Text $node.ToJsonString()
    }

    # A recovery point that carries the given signals: a threatStatus (when it is not empty) and one threatInfo entry for each severity of
    # Entry, in that order. Its time is old enough for the window never to matter.
    function Get-PointReplyFromSignal {
        param([string]$Status = '', [string[]]$Entry = @())
        $properties = '{"objectType":"IaasVMRecoveryPoint","recoveryPointTime":"2026-10-30T04:11:39.7910675Z"'
        if ($Status) { $properties += ',"threatStatus":"' + $Status + '"' }
        if (@($Entry).Count -gt 0) { $properties += ',"threatInfo":[' + ((@($Entry) | ForEach-Object { '{"threatState":"Active","threatSeverity":"' + $_ + '"}' }) -join ',') + ']' }
        $properties += '}'
        $node = [System.Text.Json.Nodes.JsonNode]::Parse($script:BasePointText)
        $node['properties'] = [System.Text.Json.Nodes.JsonNode]::Parse($properties)
        Get-OkReply -Text $node.ToJsonString()
    }

    # The fake az. It is as strict as the real one behind the Windows shim (an argument that cmd.exe reads as syntax is a
    # violation) and it allows exactly one kind of request: a GET of a vault, a protected item or a recovery point of
    # Microsoft.RecoveryServices on the api-version of the engine. It answers from $state.Replies (the url without its query
    # string, any letter case); a call with no answer is a violation. Every distinct call is kept for callset.json.
    $script:State = @{
        Calls      = [System.Collections.Generic.List[object]]::new()
        AllCalls   = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        Violations = [System.Collections.Generic.List[string]]::new()
        Replies    = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        OnCall     = $null
        Now        = $script:FrozenNow
    }
    $state = $script:State
    Mock az -ModuleName ScanEngine.Common -MockWith ({
            $arguments = @($args | ForEach-Object { "$_" })
            $call = [pscustomobject]@{ Method = ''; Url = ''; Path = ''; Arguments = $arguments }
            for ($index = 0; $index -lt $arguments.Count; $index++) {
                $argument = $arguments[$index]
                if ($argument.StartsWith('@')) { continue }
                if ($argument -match '[&%^|<>()"\r\n]') { $state.Violations.Add('an argument holds a character that cmd.exe reads as syntax') }
                switch -CaseSensitive ($argument) {
                    '--method' { $call.Method = $arguments[$index + 1].ToUpperInvariant() }
                    '--url' { $call.Url = $arguments[$index + 1] }
                }
            }
            $call.Path = $call.Url -replace '\?.*$', ''
            $state.Calls.Add($call)
            $isRead = $call.Method -ceq 'GET' -and $call.Url -cmatch '^https://management\.azure\.com/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.RecoveryServices/vaults/[^/?]+(/backupFabrics/[^/]+/protectionContainers/[^/]+/protectedItems/[^/]+(/recoveryPoints/[^/?]+)?)?\?api-version=2026-07-01$'
            if (-not $isRead) { $state.Violations.Add("a call that the engine must never make: $($call.Method) $($call.Url)") }
            else { $state.AllCalls[($call.Path + "`t" + $call.Method)] = [pscustomobject]@{ method = $call.Method; url = $call.Path } }
            if ($null -ne $state.OnCall) { & $state.OnCall $call }
            $reply = $null
            if ($state.Replies.TryGetValue($call.Path, [ref]$reply)) {
                $global:LASTEXITCODE = $reply.ExitCode
                return $reply.Output
            }
            $state.Violations.Add("no answer is registered for $($call.Method) $($call.Path)")
            $global:LASTEXITCODE = 1
            'ERROR: Not Found'
        }.GetNewClosure())
    Mock Get-Date -MockWith ({ $state.Now }.GetNewClosure())

    function Register-Reply {
        param([Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][hashtable]$Reply)
        $script:State.Replies[$script:ArmHost + $ResourceId] = $Reply
    }

    # One vault, one protected item and some recovery points, answered by name.
    function Register-Scenario {
        param(
            [string]$Vault = 'enabled-westus',
            [string]$Item = 'configured-healthy',
            [hashtable]$Point = @{ '1100000000000001' = 'status-healthy' },
            [string]$VaultId = $script:VaultA,
            [string]$ItemId = $script:ItemA
        )
        $row = @($script:VaultFile.vaults | Where-Object { $_.name -ceq $Vault })
        if ($row.Count -eq 1) { Register-Reply -ResourceId $VaultId -Reply (Get-VaultReply -Location ([string]$row[0].location) -State $row[0].sourceScanState) }
        elseif ($Vault -ceq 'live') { Register-Reply -ResourceId $VaultId -Reply (Get-OkReply -Text $script:BaseVaultText) }
        else { Register-Reply -ResourceId $VaultId -Reply (Get-VaultReply -Location $Vault -State 'Enabled') }
        Register-Reply -ResourceId $ItemId -Reply (Get-ItemReply -Name $Item)
        foreach ($name in $Point.Keys) { Register-Reply -ResourceId "$ItemId/recoveryPoints/$name" -Reply (Get-PointReply -Name $Point[$name]) }
    }

    function Get-TestRef {
        param([Parameter(Mandatory)][AllowEmptyString()][AllowNull()][object]$Point, [string]$Shape = 'vm-disk', [string]$Kind = 'vm', [string]$SourceVaultId = $script:VaultA)
        $ref = [ordered]@{ kind = $Kind; shape = $Shape; resourceId = "/subscriptions/$script:Subscription/resourceGroups/rg-twin-example/providers/Microsoft.Compute/virtualMachines/vm-twin-example" }
        if ($null -ne $Point) { $ref['restorePointId'] = $Point }
        if ($SourceVaultId) { $ref['sourceVaultId'] = $SourceVaultId }
        [pscustomobject]$ref
    }

    function Get-TestContext {
        param(
            [object[]]$Ref = @((Get-TestRef -Point $script:Point1)),
            [AllowNull()][object]$Shape = @('vm-disk'),
            [AllowNull()][object]$Deadline = $script:FrozenNow.AddMinutes(5)
        )
        $context = [pscustomobject]@{
            RunId               = 'run-test-001'
            SubscriptionId      = $script:Subscription
            Region              = 'westus3'
            SourceCellRg        = 'rg-source-example'
            TwinRg              = 'rg-twin-example'
            CellType            = 'recovery-twin-ephemeral'
            WorkspaceResourceId = ''
            DrillWindow         = [pscustomobject]@{ Start = $null; End = $null }
            RestoredRefs        = @($Ref)
            WorkloadShapes      = @($Shape)
            PriorResults        = @()
            ArtifactsDir        = (Join-Path $TestDrive 'artifacts')
        }
        # The wrapper reads the deadline from the context in real time, so a fixed 2026 date would be past: use the clock of the machine.
        Add-Member -InputObject $context -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddMinutes(5)) -Force
        if ($null -eq $Deadline) { $context.PSObject.Properties.Remove('DeadlineUtc') }
        elseif ($Deadline -is [datetime] -and $Deadline -ne $script:FrozenNow.AddMinutes(5)) { $context.DeadlineUtc = $Deadline }
        $context
    }

    function Get-DefaultOption {
        $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
        $options = @{}
        foreach ($property in $descriptor.options.defaults.PSObject.Properties) { $options[$property.Name] = $property.Value }
        $options
    }

    function Invoke-Engine {
        param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = (Get-DefaultOption), [switch]$Preflight, [switch]$WhatIfSwitch)
        if ($Preflight) { return , @(& $script:EnginePath -Context $Context -Options $Options -Preflight) }
        if ($WhatIfSwitch) { return (& $script:EnginePath -Context $Context -Options $Options -WhatIf) }
        & $script:EnginePath -Context $Context -Options $Options
    }

    # The engine as the stage runs it: the real descriptor and Invoke-ScanEngines, which calls the preflight and then the run.
    function Invoke-Orchestrated {
        param([Parameter(Mandatory)][pscustomobject]$Context, [string]$Mode = 'advisory', [bool]$Required = $false)
        $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
        $entry = [pscustomobject]@{ id = 'backup-threat-verdict'; descriptor = $descriptor; mode = $Mode; enabled = $true; required = $Required; options = (Get-DefaultOption) }
        Invoke-ScanEngines -Entry @($entry) -Context $Context -EngineRoot (Split-Path -Parent $script:EnginePath)
    }

    # One result that is valid under the scan-result contract, under the descriptor id, with the arithmetic of the scope kept.
    function Assert-Result {
        param(
            [Parameter(Mandatory)][AllowNull()]$Result,
            [Parameter(Mandatory)][string]$State,
            [string]$Reason = '',
            [AllowNull()][hashtable]$Scope = $null
        )
        $Result | Should -Not -BeNullOrEmpty
        @($Result).Count | Should -Be 1 -Because 'the engine returns one result and nothing else'
        $json = ConvertTo-Json -InputObject $Result -Depth 20 -Compress
        $valid = Test-Json -Json $json -Schema $script:ResultSchema -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
        $valid | Should -BeTrue -Because ((@($schemaErrors) | ForEach-Object { $_.Exception.Message }) -join '; ')
        $Result.engine.id | Should -BeExactly 'backup-threat-verdict'
        $Result.coverage.state | Should -BeExactly $State
        if ($Reason) {
            $Result.coverage.reason | Should -BeExactly $Reason
            $script:DocumentedReasons | Should -Contain $Reason -Because 'the reason is one of the documented tokens of the module'
            [void]$script:ReasonsSeen.Add($Reason)
        }
        elseif ($State -ceq 'complete') { $Result.coverage.PSObject.Properties.Name | Should -Not -Contain 'reason' }
        if ($Result.coverage.PSObject.Properties.Name -contains 'scope') {
            $actualScope = $Result.coverage.scope
            $actualScope.unit | Should -BeExactly 'restore-points'
            ($actualScope.inspected + $actualScope.skipped + $actualScope.timedOut + $actualScope.failed) | Should -Be $actualScope.total -Because 'every restore point is counted once: total = inspected + skipped + timedOut + failed'
        }
        if ($null -ne $Scope) {
            foreach ($key in $Scope.Keys) { $Result.coverage.scope.$key | Should -Be $Scope[$key] -Because "scope.$key" }
        }
    }

    function Assert-Finding {
        param([Parameter(Mandatory)][AllowNull()]$Result, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Expected)
        $found = @($Result.findings)
        $found.Count | Should -Be @($Expected).Count -Because ('the findings were: ' + (($found | ForEach-Object { '{0}/{1}/{2}' -f $_.severity, $_.category, $_.title }) -join ' | '))
        for ($index = 0; $index -lt @($Expected).Count; $index++) {
            $found[$index].severity | Should -BeExactly $Expected[$index].Severity
            $found[$index].category | Should -BeExactly $Expected[$index].Category
            $found[$index].title | Should -BeLike ('*' + $Expected[$index].Title + '*')
        }
    }

    # One restore point that carries the given signals gives ONE finding: the severity of its highest signal, and the pointer of the first signal
    # that has that severity (the engine looks at the threatStatus, then each threatInfo entry, then the item summary).
    function Assert-SignalCase {
        param([string]$Status, [string[]]$Entry, [bool]$Summary, [string]$Severity, [string]$Evidence)
        Register-Scenario -Item $(if ($Summary) { 'configured-suspicious' } else { 'configured-healthy' }) -Point @{}
        Register-Reply -ResourceId $script:Point1 -Reply (Get-PointReplyFromSignal -Status $Status -Entry $Entry)
        $result = Invoke-Engine -Context (Get-TestContext)
        Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].category | Should -BeExactly 'malware'
        $result.findings[0].severity | Should -BeExactly $Severity
        $result.findings[0].resourceRef | Should -BeExactly $script:Point1
        $result.findings[0].evidenceRef | Should -BeExactly $script:EvidencePointer[$Evidence]
    }

    # Two restore points that touch nothing of each other: the first is on the vault rsv-example and the second on rsv-other, and the engine
    # reads them in that order. They are the points of the other tests, so no url is added to callset.json.
    function Get-UnitId {
        param([Parameter(Mandatory)][ValidateSet('first', 'second')][string]$Which)
        if ($Which -ceq 'first') { return [pscustomobject]@{ Vault = $script:VaultA; Item = $script:ItemA; Point = $script:Point1 } }
        [pscustomobject]@{ Vault = $script:VaultB; Item = $script:ItemC; Point = $script:Point4 }
    }

    # What the answers about a restore point say: one condition for each reason that a point can end in, and ok for a point that is inspected.
    function Register-Condition {
        param([Parameter(Mandatory)][string]$Condition, [Parameter(Mandatory)][pscustomobject]$Unit)
        if ($Condition -ceq 'engine-error') { Register-Reply -ResourceId $Unit.Vault -Reply (Get-FailReply); return }
        if ($Condition -ceq 'region-unsupported') { Register-Reply -ResourceId $Unit.Vault -Reply (Get-VaultReply -Location 'uaecentral' -State 'Enabled'); return }
        if ($Condition -ceq 'customer-config') { Register-Reply -ResourceId $Unit.Vault -Reply (Get-VaultReply -Location 'westus' -State 'Disabled'); return }
        $point = switch ($Condition) { 'verdict-unknown' { 'status-unknown' } 'verdict-pending-window' { 'young-healthy' } 'ok' { 'status-healthy' } default { throw "no such condition: $Condition" } }
        Register-Reply -ResourceId $Unit.Vault -Reply (Get-VaultReply)
        Register-Reply -ResourceId $Unit.Item -Reply (Get-ItemReply -Name 'configured-healthy')
        Register-Reply -ResourceId $Unit.Point -Reply (Get-PointReply -Name $point)
    }

    # A run in which two reasons apply: the higher one must be the reason of the result. no-restored-refs is a VM reference with no readable
    # restore point; timeout is a point that is never read because the deadline passes right after the first point, so the other reason must
    # belong to that first point. The result is partial when a point was reached (verdict-unknown, verdict-pending-window or ok), else unavailable.
    function Assert-ReasonPair {
        param([Parameter(Mandatory)][string]$Higher, [Parameter(Mandatory)][string]$Lower)
        $reachedConditions = @('verdict-unknown', 'verdict-pending-window', 'ok')
        $first = Get-UnitId -Which 'first'
        $second = Get-UnitId -Which 'second'
        $refs = [System.Collections.Generic.List[object]]::new()
        $conditions = [System.Collections.Generic.List[string]]::new()
        if ($Higher -ceq 'timeout') {
            $firstCondition = if ($Lower -ceq 'no-restored-refs') { 'ok' } else { $Lower }
            Register-Condition -Condition $firstCondition -Unit $first
            $conditions.Add($firstCondition)
            $refs.Add((Get-TestRef -Point $first.Point))
            $refs.Add((Get-TestRef -Point $second.Point))
        }
        else {
            foreach ($entry in @(@($Higher, $first), @($Lower, $second))) {
                if ($entry[0] -ceq 'no-restored-refs') { continue }
                Register-Condition -Condition $entry[0] -Unit $entry[1]
                $conditions.Add($entry[0])
                $refs.Add((Get-TestRef -Point $entry[1].Point))
            }
        }
        if (($Higher -ceq 'no-restored-refs') -or ($Lower -ceq 'no-restored-refs')) { $refs.Add((Get-TestRef -Point 'rp-example-001')) }
        $context = Get-TestContext -Ref $refs.ToArray()
        if ($Higher -ceq 'timeout') {
            $lastCondition = $conditions[0]
            $trigger = $script:ArmHost + $(if ($lastCondition -cin @('engine-error', 'region-unsupported', 'customer-config')) { $first.Vault } else { $first.Point })
            $script:State.OnCall = { param($call) if ($call.Path -ceq $trigger) { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) } }.GetNewClosure()
        }
        $result = Invoke-Engine -Context $context
        $state = if (@($conditions | Where-Object { $_ -cin $reachedConditions }).Count -gt 0) { 'partial' } else { 'unavailable' }
        Assert-Result -Result $result -State $state -Reason $Higher
    }

    # What an AST scan of an engine text says about writes toward Azure Backup. The scan reads code, not comments.
    function Get-WriteProblem {
        param([Parameter(Mandatory)][string]$Text)
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
        $problems = [System.Collections.Generic.List[string]]::new()
        if (@($errors).Count -gt 0) { $problems.Add('the text does not parse'); return $problems.ToArray() }
        $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        foreach ($command in $commands) {
            $name = $command.GetCommandName()
            if ($name -and [regex]::IsMatch($name, '^(az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-ScanLogQuery|Invoke-ScanAzGraph)$', 'IgnoreCase')) { $problems.Add("calls $name") }
            if ($name -and [regex]::IsMatch($name, 'configureSourceScan', 'IgnoreCase')) { $problems.Add('names the write action configureSourceScan') }
            if ($name -ceq 'Invoke-ScanAzRest') {
                foreach ($element in $command.CommandElements) {
                    if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                        $parameter = $element.ParameterName
                        if ([regex]::IsMatch($parameter, '^(Body|Headers|UriParameter)$', 'IgnoreCase')) { $problems.Add("passes -$parameter") }
                        if ([regex]::IsMatch($parameter, '^Method$', 'IgnoreCase')) {
                            $index = $command.CommandElements.IndexOf($element)
                            $argument = if ($null -ne $element.Argument) { $element.Argument } elseif ($index + 1 -lt $command.CommandElements.Count) { $command.CommandElements[$index + 1] } else { $null }
                            $value = if ($argument -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $argument.Value } else { '<not a literal>' }
                            if (-not [string]::Equals($value, 'GET', [System.StringComparison]::Ordinal)) { $problems.Add("passes -Method $value") }
                        }
                    }
                }
            }
        }
        foreach ($string in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
            $value = if ($string -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $string.Value } else { $string.Value }
            if ([regex]::IsMatch($value, 'configureSourceScan', 'IgnoreCase')) { $problems.Add('has a string that names configureSourceScan') }
            if ([regex]::IsMatch($value, '\b(POST|PUT|PATCH|DELETE)\b')) { $problems.Add('has a string that names a write verb') }
        }
        $problems.ToArray()
    }

    function Get-ScriptConstantString {
        param([Parameter(Mandatory)][string]$VariableName)
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:EnginePath, [ref]$null, [ref]$null)
        $wanted = $VariableName
        $assignments = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.UserPath -ceq $wanted }, $true))
        $values = foreach ($assignment in $assignments) {
            foreach ($string in @($assignment.Right.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))) { $string.Value }
        }
        @($values)
    }

    function ConvertTo-RegionKey {
        param([string]$Text)
        [regex]::Replace($Text, '[\s_\-]', '').ToLowerInvariant()
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:Guard
    Remove-Module -Name ScanOrchestrator -ErrorAction SilentlyContinue
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
}

Describe 'backup-threat-verdict.ps1' {

    BeforeEach {
        $script:State.Calls.Clear()
        $script:State.Violations.Clear()
        $script:State.Replies.Clear()
        $script:State.OnCall = $null
        $script:State.Now = $script:FrozenNow
    }

    AfterEach {
        $script:State.Violations | Should -HaveCount 0 -Because 'the fake az rejects what the real one would damage, any call but a GET of the vault, the protected item or the recovery point, and any call that no test answered'
        @(Get-ChildItem -LiteralPath $script:TempFolder -Force) | Should -HaveCount 0 -Because 'a read sends no body, no header and no query file, so nothing is left in the temp folder'
    }

    Describe 'the script file' {

        It 'exists under scan-engines and follows the scan-module-context entrypoint (-Context, -Options, -Preflight, SupportsShouldProcess)' {
            $script:EnginePath | Should -Exist
            $command = Get-Command -Name $script:EnginePath -ErrorAction Stop
            $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
            $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
            $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
            $command.Parameters.ContainsKey('WhatIf') | Should -BeTrue
            @($command.Parameters['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }) | Should -HaveCount 1
        }

        It 'has help with a synopsis, a description, every parameter described and an example' {
            $help = Get-Help -Name $script:EnginePath -Full
            $help.Synopsis | Should -Not -BeNullOrEmpty
            @($help.description).Count | Should -BeGreaterThan 0
            @($help.examples.example).Count | Should -BeGreaterThan 0
            foreach ($name in @('Context', 'Options', 'Preflight')) {
                $entry = @($help.parameters.parameter | Where-Object { $_.name -ceq $name })
                $entry | Should -HaveCount 1
                (@($entry[0].description | ForEach-Object { $_.Text }) -join '').Trim() | Should -Not -BeNullOrEmpty -Because "-$name is described"
            }
        }

        It 'calls Azure only through Invoke-ScanAzRest, and only for a GET: the pattern scan finds no write verb toward Azure Backup' {
            Get-WriteProblem -Text ([System.IO.File]::ReadAllText($script:EnginePath)) | Should -HaveCount 0
        }

        It 'reads through Invoke-ScanAzRest at least once (the scan is not vacuous)' {
            [System.IO.File]::ReadAllText($script:EnginePath) | Should -Match 'Invoke-ScanAzRest'
        }

        It 'runs on its own in a fresh pwsh: it loads the common module itself when the wrapper and the builders are not loaded yet' {
            $childTemp = Join-Path $TestDrive 'child-tmp'
            $null = New-Item -ItemType Directory -Path $childTemp -Force
            $saved = @{ TEMP = $env:TEMP; TMP = $env:TMP }
            $command = '$c = [pscustomobject]@{ WorkloadShapes = @(''files''); RestoredRefs = @() }; & ''' + $script:EnginePath + ''' -Context $c | ConvertTo-Json -Depth 10 -Compress'
            try {
                $env:TEMP = $childTemp
                $env:TMP = $childTemp
                $json = (& (Get-Process -Id $PID).Path -NoProfile -Command $command) -join "`n"
                $exit = $LASTEXITCODE
            }
            finally {
                $env:TEMP = $saved.TEMP
                $env:TMP = $saved.TMP
            }
            $exit | Should -Be 0
            $result = $json | ConvertFrom-Json
            $result.engine.id | Should -BeExactly 'backup-threat-verdict'
            $result.coverage.state | Should -BeExactly 'not-applicable'
            $result.coverage.reason | Should -BeExactly 'no-vm-shape'
        }

        It 'holds no Write-Host, no empty catch, no file write, no delete verb, no non-ASCII character and no GUID literal (pattern scan)' {
            $text = [System.IO.File]::ReadAllText($script:EnginePath)
            $tokens = $null
            $null = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$null)
            $code = @($tokens | Where-Object { $_.Kind -ne [System.Management.Automation.Language.TokenKind]::Comment } | ForEach-Object { $_.Text }) -join "`n"
            [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse
            [regex]::IsMatch($code, 'catch\s*(\[[^\]]+\]\s*)?\{\s*\}') | Should -BeFalse
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
            $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
            @($commands | Where-Object { [regex]::IsMatch($_, '^(Write-Host|Write-Debug|Out-File|Set-Content|Add-Content|New-Item|Copy-Item|Move-Item|Remove-.*|Rename-Item|Invoke-Expression|iex)$', 'IgnoreCase') }) | Should -HaveCount 0
            [regex]::IsMatch($code, '\b[Dd]elete\b') | Should -BeFalse
            $guids = @([regex]::Matches($text, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | Where-Object { $_.Value -cne '00000000-0000-0000-0000-000000000000' })
            $guids | Should -HaveCount 0 -Because 'no script under src/scripts/dr-pipeline may hold a GUID literal'
        }

        It 'names each api-version and the Azure Resource Manager host once, as constants' {
            $text = [System.IO.File]::ReadAllText($script:EnginePath)
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
            foreach ($name in @('script:ArmHost', 'script:VaultApiVersion', 'script:BackupApiVersion')) {
                @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.UserPath -ceq $name }, $true)) | Should -HaveCount 1 -Because "$name is assigned once"
            }
            @([regex]::Matches($text, 'https://management\.azure\.com')).Count | Should -Be 1
            @([regex]::Matches($text, '2026-07-01')).Count | Should -Be 2 -Because 'one literal for the vault surface and one for the backup surface'
            (Get-ScriptConstantString -VariableName 'script:VaultApiVersion') | Should -Contain '2026-07-01'
            (Get-ScriptConstantString -VariableName 'script:BackupApiVersion') | Should -Contain '2026-07-01'
        }
    }

    Describe 'the planted-defect scan (it can fail)' {

        It 'refuses <Label>' -ForEach $script:PlantedWriteCases {
            @(Get-WriteProblem -Text $Text).Count | Should -BeGreaterThan 0
        }

        It 'lets <Label> through' -ForEach $script:PlantedCleanCases {
            @(Get-WriteProblem -Text $Text) | Should -HaveCount 0
        }
    }

    Describe 'the table of documented values' {

        It 'holds every documented value and portal name, and nothing else (two-way check of the table in the script)' -ForEach $script:DocumentedRowGuard {
            $rows = @(Get-ScriptConstantString -VariableName 'script:ValueRow')
            $rows.Count | Should -BeGreaterThan 0 -Because 'the script keeps its table in $script:ValueRow as one string per row'
            @($Expected | Where-Object { $_ -cnotin $rows }) | Should -HaveCount 0 -Because 'a documented value without a row would be read as unrecognized'
            @($rows | Where-Object { $_ -cnotin $Expected }) | Should -HaveCount 0 -Because 'a row for a value that the documentation does not list would be invented design'
        }

        It 'covers every synthetic fixture case with a test (no fixture without a row, no row without a fixture)' -ForEach $script:CoverageGuard {
            $MissingPoints | Should -HaveCount 0
            $ExtraPoints | Should -HaveCount 0
            $MissingItems | Should -HaveCount 0
            $ExtraItems | Should -HaveCount 0
        }

        It 'marks every synthetic fixture synthetic in its file name and in its body' {
            $files = @(Get-ChildItem -LiteralPath $script:SyntheticRoot -File | Where-Object { $_.Name -cne 'callset.json' })
            $files | Should -Not -BeNullOrEmpty
            foreach ($file in $files) {
                $file.Name | Should -BeLike '*.synthetic.json'
                (Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json).synthetic | Should -BeTrue
            }
        }
    }

    Describe 'applicability' {

        It 'no VM shape in WorkloadShapes (<Label>) is not-applicable(no-vm-shape), and Azure is not called' -ForEach @(
            @{ Label = 'an empty list'; Shape = @() }
            @{ Label = 'the files shape only'; Shape = @('files') }
            @{ Label = 'a shape with another letter case'; Shape = @('VM-DISK') }
            @{ Label = 'a shape with a zero-width space'; Shape = @("vm-disk$([char]0x200B)") }
        ) {
            Register-Scenario
            $result = Invoke-Engine -Context (Get-TestContext -Shape $Shape)
            Assert-Result -Result $result -State 'not-applicable' -Reason 'no-vm-shape'
            $script:State.Calls | Should -HaveCount 0
            $result.findings | Should -HaveCount 0
        }

        It 'a context with no WorkloadShapes member is not-applicable(no-vm-shape)' {
            $context = Get-TestContext
            $context.PSObject.Properties.Remove('WorkloadShapes')
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'not-applicable' -Reason 'no-vm-shape'
        }

        It 'the not-applicable reason is a token and none of the reasons of the orchestrator (the contract suite rejects those)' {
            $result = Invoke-Engine -Context (Get-TestContext -Shape @('files'))
            $result.coverage.reason | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}\z'
            @('engine-error', 'timeout', 'not-implemented', 'no-restored-refs') | Should -Not -Contain $result.coverage.reason
        }

        It 'a VM shape in scope with no restored reference at all is unavailable(no-restored-refs), and Azure is not called' {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @())
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            $script:State.Calls | Should -HaveCount 0
            $result.findings | Should -HaveCount 0
        }

        It 'references of another shape carry no restore point for this module (a files reference with a restore point id is ignored)' {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1 -Shape 'files' -Kind 'blob-container')))
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            $script:State.Calls | Should -HaveCount 0
        }

        It 'VM references without a restore point id (<Label>) are unavailable(no-restored-refs) with one info finding that counts them' -ForEach $script:MissingPointCases {
            $point = if ($Kind -ceq 'empty') { '' } else { $null }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $point), (Get-TestRef -Point $point)))
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            $script:State.Calls | Should -HaveCount 0
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = '2 VM reference(s) name no readable restore point' })
        }

        It 'a restore point id that is <Label> is not a reference the engine can read: unavailable(no-restored-refs), no call, one info finding' -ForEach $script:UnreadableIdCases {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $Id)))
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            $script:State.Calls | Should -HaveCount 0
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
            $result.findings[0].PSObject.Properties.Name | Should -Contain 'remediation'
        }

        It 'the vault is taken from the restore point id, not from sourceVaultId (a wrong sourceVaultId changes nothing)' {
            Register-Scenario
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1 -SourceVaultId $script:VaultB)))
            Assert-Result -Result $result -State 'complete'
            @($script:State.Calls | ForEach-Object { $_.Path }) | Should -Not -Contain ($script:ArmHost + $script:VaultB)
        }

        It 'a reference of the disk kind with the vm-disk shape is read (the shape selects, not the kind)' {
            Register-Scenario
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1 -Kind 'disk')))
            Assert-Result -Result $result -State 'complete'
        }

        It 'two references to one restore point (another letter case) are one restore point, read once' {
            Register-Scenario
            $upper = $script:Point1.Replace('rsv-example', 'RSV-EXAMPLE')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $upper)))
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
            $script:State.Calls | Should -HaveCount 3
        }
    }

    Describe 'VM references with no readable restore point beside readable ones: each is one skipped unit, so the run is never complete' {

        It 'a readable restore point beside an unreadable reference: partial(no-restored-refs), total 2, inspected 1, skipped 1, fraction 0.5, one info finding' {
            Register-Scenario
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001')))
            Assert-Result -Result $result -State 'partial' -Reason 'no-restored-refs' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
            $result.coverage.fraction | Should -Be 0.5
            Get-CoverageFactor -Result $result | Should -Be 0.5 -Because 'a complete result has the factor 1.0, although a reference was never examined'
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
            $script:State.Calls | Should -HaveCount 3 -Because 'the readable restore point is still read: the vault, the protected item and the point'
        }

        It 'every unreadable reference is one unit, also when they repeat one id or name none: three of them beside one readable point are total 4, skipped 3' {
            Register-Scenario
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001'), (Get-TestRef -Point 'rp-example-001'), (Get-TestRef -Point $null))
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'partial' -Reason 'no-restored-refs' -Scope @{ total = 4; inspected = 1; skipped = 3; timedOut = 0; failed = 0 }
            $result.coverage.fraction | Should -Be 0.25
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = '3 VM reference(s) name no readable restore point' })
        }

        It 'two readable restore points that are both clean, beside one unreadable reference: partial and never complete, fraction 2 of 3' {
            Register-Scenario -Point @{ '1100000000000001' = 'status-healthy'; '1100000000000002' = 'status-healthy' }
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2), (Get-TestRef -Point 'rp-example-001'))
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'partial' -Reason 'no-restored-refs' -Scope @{ total = 3; inspected = 2; skipped = 1; timedOut = 0; failed = 0 }
            $result.coverage.fraction | Should -Be (2.0 / 3.0)
        }

        It 'beside a restore point that is younger than the window the reason is no-restored-refs, which outranks verdict-pending-window' {
            Register-Scenario -Point @{ '1100000000000001' = 'young-healthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001')))
            Assert-Result -Result $result -State 'partial' -Reason 'no-restored-refs' -Scope @{ total = 2; inspected = 0; skipped = 2; timedOut = 0; failed = 0 }
            Get-CoverageFactor -Result $result | Should -Be 0
        }

        It 'beside a suspicious restore point the finding of the point is still given, in front of the info finding, and the run is partial' {
            Register-Scenario -Point @{ '1100000000000001' = 'status-unhealthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001')))
            Assert-Result -Result $result -State 'partial' -Reason 'no-restored-refs' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
            Assert-Finding -Result $result -Expected @(
                @{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious' }
                @{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
            $result.findings[0].evidenceRef | Should -BeExactly ($script:Point1 + '#properties.threatStatus')
        }

        It 'a readable restore point in an unsupported region beside an unreadable reference: unavailable, and the first reason of the order decides, no-restored-refs, with both findings' {
            Register-Scenario -Vault 'uaecentral'
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001')))
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            Assert-Finding -Result $result -Expected @(
                @{ Severity = 'info'; Category = 'posture'; Title = 'not available in the region' }
                @{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
        }

        It 'a readable restore point whose read fails beside an unreadable reference: unavailable(engine-error), because engine-error outranks no-restored-refs, with the info finding' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-FailReply)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001')))
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
        }

        It 'unreadable references only (an absent id, an empty id and a bare token) are unchanged: unavailable(no-restored-refs) before any read, one info finding that counts them' {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $null), (Get-TestRef -Point ''), (Get-TestRef -Point 'rp-example-001')))
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            $script:State.Calls | Should -HaveCount 0
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = '3 VM reference(s) name no readable restore point' })
        }
    }

    Describe 'the base replies: a vault, an item and a point as the service answers them' {

        It 'the base vault (source scan Disabled) is unavailable(customer-config) with the remediation text, after one read' {
            Register-Scenario -Vault 'live'
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            $script:State.Calls | Should -HaveCount 1
            $script:State.Calls[0].Method | Should -BeExactly 'GET'
            $script:State.Calls[0].Path | Should -BeExactly ($script:ArmHost + $script:VaultA)
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = 'not enabled on the source vault' })
            $result.findings[0].remediation | Should -BeExactly $script:RemediationNotConfigured
            $result.findings[0].resourceRef | Should -BeExactly $script:VaultA
        }

        It 'the base protected item (NotConfigured, Unknown) in an enabled vault is unavailable(customer-config) after two reads, and the point is not read' {
            Register-Scenario -Item 'live'
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            $script:State.Calls | Should -HaveCount 2
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = 'not configured on the protected item' })
            $result.findings[0].resourceRef | Should -BeExactly $script:ItemA
        }

        It 'the base recovery point (NotAvailable, no threatInfo) under a configured item is never clean: partial(verdict-unknown)' {
            Register-Scenario -Point @{ '1100000000000001' = 'live' }
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-unknown' -Scope @{ total = 1; inspected = 0; skipped = 1; timedOut = 0; failed = 0 }
            $result.coverage.fraction | Should -Be 0
            $result.findings | Should -HaveCount 0
        }

        It 'the base replies together (vault, item and point) end unavailable(customer-config)' {
            Register-Scenario -Vault 'live' -Item 'live' -Point @{ '1100000000000001' = 'live' }
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
        }
    }

    Describe 'the vault: region and source scan' {

        It 'a vault in <Location> is unavailable(region-unsupported) after one read, whatever its source scan says' -ForEach $script:UnsupportedRegionCases {
            Register-Scenario -Vault $Location
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'region-unsupported'
            $script:State.Calls | Should -HaveCount 1
        }

        It 'a vault in <Location> is read on to the verdict' -ForEach $script:SupportedRegionCases {
            Register-Scenario -Vault $Location
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'complete'
            $script:State.Calls | Should -HaveCount 3
        }

        It 'a vault in an unsupported region with the source scan Disabled is region-unsupported first (the region is listed before the setting)' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-VaultReply -Location 'uaecentral' -State 'Disabled')
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'region-unsupported'
        }

        It 'a vault in an unsupported region gives one info finding that names the vault, and no remediation (nothing the customer can change)' {
            Register-Scenario -Vault 'uaecentral'
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = 'is not available in the region of the source vault' })
            $result.findings[0].resourceRef | Should -BeExactly $script:VaultA
            $result.findings[0].PSObject.Properties.Name | Should -Not -Contain 'remediation'
        }

        It 'a vault whose location cannot be named (<Label>) is read on to the verdict: it is not one of the excluded regions' -ForEach @(
            @{ Label = 'no location member'; Location = '' }
            @{ Label = 'a Cyrillic letter in an excluded name'; Location = "uaecentr$([char]0x0430)l" }
            @{ Label = 'a number and not text'; Location = '42' }
        ) {
            Register-Scenario
            $node = [System.Text.Json.Nodes.JsonNode]::Parse($script:BaseVaultText)
            $node['properties']['securitySettings']['sourceScanConfiguration']['state'] = [System.Text.Json.Nodes.JsonValue]::Create('Enabled')
            if ($Label -ceq 'no location member') { [void]$node.AsObject().Remove('location') }
            elseif ($Label -ceq 'a number and not text') { $node['location'] = [System.Text.Json.Nodes.JsonValue]::Create(42) }
            else { $node['location'] = [System.Text.Json.Nodes.JsonValue]::Create($Location) }
            Register-Reply -ResourceId $script:VaultA -Reply (Get-OkReply -Text $node.ToJsonString())
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'complete'
            $script:State.Calls | Should -HaveCount 3
        }

        It 'a vault with the source scan <Name> is unavailable(customer-config) after one read, with the remediation text' -ForEach @(
            @{ Name = 'Disabled'; Vault = 'disabled-westus' }
            @{ Name = 'DISABLED (letter case does not matter)'; Vault = 'disabled-upper-case' }
        ) {
            Register-Scenario -Vault $Vault
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            $script:State.Calls | Should -HaveCount 1
            $result.findings[0].remediation | Should -BeExactly $script:RemediationNotConfigured
        }

        It 'a vault with the source scan <Name> is read on to the verdict (only Disabled, the measured value, stops the module)' -ForEach @(
            @{ Name = 'Enabled'; Vault = 'enabled-westus' }
            @{ Name = 'absent'; Vault = 'state-absent' }
        ) {
            Register-Scenario -Vault $Vault
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'complete'
            $script:State.Calls | Should -HaveCount 3
        }

        It 'the unsupported regions are exactly the ones the descriptor lists, in the script and in the descriptor (no drift)' {
            $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
            $listed = @(@($descriptor.prerequisites | Where-Object { $_.kind -ceq 'region' })[0].values | ForEach-Object { ConvertTo-RegionKey -Text $_ } | Sort-Object)
            $inScript = @((Get-ScriptConstantString -VariableName 'script:UnsupportedRegion') | ForEach-Object { ConvertTo-RegionKey -Text $_ } | Sort-Object)
            ($inScript -join ',') | Should -BeExactly ($listed -join ',')
            ($listed -join ',') | Should -BeExactly 'israelcentral,israelnorthwest,qatarcentral,uaecentral'
        }
    }

    Describe 'one restore point: the verdict, the coverage and the findings' {

        It '<Name>: <State> <Reason>, inspected <Inspected>, <FindingCount> finding(s)' -ForEach $script:PointCases {
            Register-Scenario -Point @{ '1100000000000001' = $Name }
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State $State -Reason $Reason -Scope @{ total = 1; inspected = $Inspected; skipped = $Skipped; timedOut = 0; failed = 0 }
            Assert-Finding -Result $result -Expected $Findings
            foreach ($index in 0..([Math]::Max(0, @($Findings).Count - 1))) {
                if (@($Findings).Count -eq 0) { break }
                $finding = $result.findings[$index]
                if ($Findings[$index].Severity -cne 'info') {
                    $finding.resourceRef | Should -BeExactly $script:Point1 -Because 'a suspicious restore point is named by its resource id and by nothing from its data'
                    $finding.evidenceRef | Should -BeExactly ($script:Point1 + $Findings[$index].Pointer)
                }
            }
            $script:State.Calls | Should -HaveCount 3
        }

        It 'a point is clean only with Healthy, a configured item and no unresolved signal: the table above never reads an unknown value as clean (summary)' {
            $clean = 0
            foreach ($case in @($script:PointProperty.Keys)) {
                Register-Scenario -Point @{ '1100000000000001' = $case }
                $result = Invoke-Engine -Context (Get-TestContext)
                if ($result.coverage.state -ceq 'complete' -and @($result.findings).Count -eq 0) { $clean++ }
            }
            # status-healthy, threatinfo-empty, time-exactly-48-hours, time-offset-exactly-48-hours, time-text-exactly-48-hours and time-72-hours: the only synthetic points that may be clean.
            $clean | Should -Be 6
        }

        It 'item <Item> with point <Point>: <State> <Reason>, inspected <Inspected>, <FindingCount> finding(s)' -ForEach $script:ItemCases {
            Register-Scenario -Item $Item -Point @{ '1100000000000001' = $Point }
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State $State -Reason $Reason -Scope @{ total = 1; inspected = $Inspected; timedOut = 0; failed = 0 }
            Assert-Finding -Result $result -Expected $Findings
            if (@($Findings).Count -gt 0 -and $Findings[0].Severity -cne 'info') {
                $result.findings[0].evidenceRef | Should -BeExactly ($script:ItemA + $Findings[0].Pointer)
            }
        }

        It 'item <Item>: unavailable(customer-config), the finding says "<Title>" with the remediation, and the point is never read' -ForEach $script:ItemGapCases {
            Register-Scenario -Item $Item
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            $script:State.Calls | Should -HaveCount 2
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = $Title })
            $result.findings[0].remediation | Should -BeExactly $Remediation
            $result.findings[0].resourceRef | Should -BeExactly $script:ItemA
        }

        It 'the finding of a suspicious point names the restore point and carries no data of the answer' {
            Register-Scenario -Point @{ '1100000000000001' = 'threatinfo-active-critical' }
            $result = Invoke-Engine -Context (Get-TestContext)
            $json = ConvertTo-Json -InputObject $result -Depth 20 -Compress
            $json | Should -Not -Match 'api-version'
            $json | Should -Not -Match '(?i)bearer|token|password|sig='
            $json | Should -Not -Match 'IaasVMRecoveryPoint|FileSystemConsistent'
        }

        It 'an unrecognized value is shown only when it is short plain text: a long or URL-shaped value is shown as (unreadable value)' -ForEach @(
            @{ Value = ('x' * 41); Expect = '(unreadable value)' }
            @{ Value = ('https://example.invalid/path?' + 'sig' + '=abc'); Expect = '(unreadable value)' }
            @{ Value = 'Bearer abc'; Expect = "'Bearer abc'" }
            @{ Value = 'Odd_value-1.2'; Expect = "'Odd_value-1.2'" }
        ) {
            $node = [System.Text.Json.Nodes.JsonNode]::Parse($script:BasePointText)
            $node['properties']['threatStatus'] = [System.Text.Json.Nodes.JsonValue]::Create($Value)
            $node['properties']['recoveryPointTime'] = [System.Text.Json.Nodes.JsonValue]::Create('2026-10-30T04:11:39.7910675Z')
            Register-Scenario
            Register-Reply -ResourceId $script:Point1 -Reply (Get-OkReply -Text $node.ToJsonString())
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-unknown'
            $result.findings | Should -HaveCount 1
            $result.findings[0].title | Should -BeLike "*threatStatus value $($Expect)*"
        }
    }

    Describe 'two signals on one restore point: the higher severity wins, and the first of equals gives the evidence' {

        It '<Label>: one finding of severity <Severity>, with the pointer of the <Evidence> signal' -ForEach $script:SignalCases {
            Assert-SignalCase -Status $Status -Entry $Entries -Summary $Summary -Severity $Severity -Evidence $Evidence
        }

        It 'a tie, <Label>: severity <Severity>, and the pointer of the first signal, the <Evidence> one' -ForEach $script:TieCases {
            Assert-SignalCase -Status $Status -Entry $Entries -Summary $Summary -Severity $Severity -Evidence $Evidence
        }
    }

    Describe 'the verdict window' {

        It 'a point <Age> old is <State> with the default window of 48 hours' -ForEach @(
            @{ Age = '24 hours'; Point = 'time-24-hours'; State = 'partial' }
            @{ Age = '47 hours 59 minutes 59 seconds'; Point = 'time-one-second-short-of-48-hours'; State = 'partial' }
            @{ Age = 'exactly 48 hours'; Point = 'time-exactly-48-hours'; State = 'complete' }
            @{ Age = '72 hours'; Point = 'time-72-hours'; State = 'complete' }
        ) {
            Register-Scenario -Point @{ '1100000000000001' = $Point }
            $result = Invoke-Engine -Context (Get-TestContext)
            $result.coverage.state | Should -BeExactly $State
            if ($State -ceq 'partial') { $result.coverage.reason | Should -BeExactly 'verdict-pending-window' }
        }

        It 'verdictWindowHours <Hours> moves the boundary: the point of <Point> is <State>' -ForEach @(
            @{ Hours = 24; Point = 'time-24-hours'; State = 'complete' }
            @{ Hours = 25; Point = 'time-24-hours'; State = 'partial' }
            @{ Hours = 72; Point = 'time-72-hours'; State = 'complete' }
            @{ Hours = 73; Point = 'time-72-hours'; State = 'partial' }
            @{ Hours = 1; Point = 'young-healthy'; State = 'complete' }
            @{ Hours = 2; Point = 'young-healthy'; State = 'partial' }
        ) {
            Register-Scenario -Point @{ '1100000000000001' = $Point }
            $options = Get-DefaultOption
            $options['verdictWindowHours'] = $Hours
            $result = Invoke-Engine -Context (Get-TestContext) -Options $options
            $result.coverage.state | Should -BeExactly $State
        }

        It 'a verdictWindowHours of <Label> falls back to the documented 48 hours (the 24-hour point stays pending, the 72-hour point is final)' -ForEach $script:WindowOptionCases {
            $options = Get-DefaultOption
            $options['verdictWindowHours'] = $Value
            Register-Scenario -Point @{ '1100000000000001' = 'time-24-hours'; '1100000000000002' = 'time-72-hours' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2))) -Options $options
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-pending-window' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
        }

        It 'options without verdictWindowHours use the documented 48 hours (the 24-hour point stays pending, the 72-hour point is final)' {
            Register-Scenario -Point @{ '1100000000000001' = 'time-24-hours'; '1100000000000002' = 'time-72-hours' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2))) -Options @{}
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-pending-window' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
        }

        It 'a huge verdictWindowHours does not throw and leaves every healthy point pending' {
            $options = Get-DefaultOption
            $options['verdictWindowHours'] = 1e300
            Register-Scenario -Point @{ '1100000000000001' = 'time-72-hours' }
            $result = Invoke-Engine -Context (Get-TestContext) -Options $options
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-pending-window'
        }

        It 'a suspicious point inside the window is inspected, not pending (a detection is final, a clean answer is not)' {
            Register-Scenario -Point @{ '1100000000000001' = 'young-unhealthy' }
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
        }

        It 'the age is measured against the clock of the run: the same point is final a day later' {
            Register-Scenario -Point @{ '1100000000000001' = 'time-24-hours' }
            (Invoke-Engine -Context (Get-TestContext)).coverage.state | Should -BeExactly 'partial'
            $script:State.Now = $script:FrozenNow.AddDays(1)
            (Invoke-Engine -Context (Get-TestContext)).coverage.state | Should -BeExactly 'complete'
        }

        It 'a clock that goes back during the run does not make the result invalid: completedAt is never before startedAt' {
            Register-Scenario
            $clock = $script:State
            $earlier = $script:FrozenNow.AddHours(-1)
            $script:State.OnCall = { $clock.Now = $earlier }.GetNewClosure()
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'complete'
            $result.completedAt | Should -BeExactly $result.startedAt
        }

        It 'a clock that is not UTC does not shift the age (the engine converts the local clock to UTC)' {
            $script:State.Now = [datetime]::SpecifyKind($script:FrozenNow, [System.DateTimeKind]::Utc).ToLocalTime()
            Register-Scenario -Point @{ '1100000000000001' = 'time-exactly-48-hours' }
            (Invoke-Engine -Context (Get-TestContext)).coverage.state | Should -BeExactly 'complete'
        }
    }

    Describe 'several restore points: coverage arithmetic and reason precedence' {

        It 'three points, one final, one pending, one without a verdict: partial(verdict-unknown), inspected 1 of 3, fraction one third' {
            Register-Scenario -Point @{ '1100000000000001' = 'status-healthy'; '1100000000000002' = 'young-healthy' }
            Register-Reply -ResourceId $script:ItemB -Reply (Get-ItemReply -Name 'configured-healthy')
            Register-Reply -ResourceId "$script:ItemB/recoveryPoints/1100000000000003" -Reply (Get-PointReply -Name 'status-notavailable')
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2), (Get-TestRef -Point $script:Point3))
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-unknown' -Scope @{ total = 3; inspected = 1; skipped = 2; timedOut = 0; failed = 0 }
            $result.coverage.fraction | Should -BeGreaterThan 0.333
            $result.coverage.fraction | Should -BeLessThan 0.334
        }

        It 'two final points, one clean and one suspicious: complete, inspected 2 of 2, one finding for the suspicious one' {
            Register-Scenario -Point @{ '1100000000000001' = 'status-healthy'; '1100000000000002' = 'status-unhealthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point2), (Get-TestRef -Point $script:Point1)))
            Assert-Result -Result $result -State 'complete' -Scope @{ total = 2; inspected = 2; skipped = 0; timedOut = 0; failed = 0 }
            Assert-Finding -Result $result -Expected @(@{ Severity = 'high'; Category = 'malware'; Title = 'reports this restore point as suspicious' })
            $result.findings[0].resourceRef | Should -BeExactly $script:Point2
            $script:State.Calls | Should -HaveCount 4 -Because 'one vault, one item and two points: the vault and the item are read once'
        }

        It 'the order of the references does not change the result, and the points are read in a fixed order' {
            Register-Scenario -Point @{ '1100000000000001' = 'status-healthy'; '1100000000000002' = 'status-unhealthy' }
            $forward = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2)))
            $firstOrder = @($script:State.Calls | ForEach-Object { $_.Path })
            $script:State.Calls.Clear()
            $backward = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point2), (Get-TestRef -Point $script:Point1)))
            @($script:State.Calls | ForEach-Object { $_.Path }) | Should -Be $firstOrder
            (ConvertTo-Json -InputObject $forward.coverage -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $backward.coverage -Depth 10 -Compress)
            (ConvertTo-Json -InputObject $forward.findings -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $backward.findings -Depth 10 -Compress)
        }

        It 'two vaults, one with the source scan Disabled: partial(customer-config), inspected 1, skipped 1, and one finding for the vault' {
            Register-Scenario
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply -Location 'westus' -State 'Disabled')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4)))
            Assert-Result -Result $result -State 'partial' -Reason 'customer-config' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = 'not enabled on the source vault' })
            $result.findings[0].resourceRef | Should -BeExactly $script:VaultB
        }

        It 'two vaults, one in an unsupported region and one Disabled: unavailable(region-unsupported), the region outranks the setting' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-VaultReply -Location 'uaecentral' -State 'Enabled')
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply -Location 'westus' -State 'Disabled')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4)))
            Assert-Result -Result $result -State 'unavailable' -Reason 'region-unsupported'
        }

        It 'two vaults, one in an unsupported region and one readable: partial(region-unsupported)' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-VaultReply -Location 'qatarcentral' -State 'Enabled')
            Register-Scenario -VaultId $script:VaultB -ItemId $script:ItemC -Point @{ '1100000000000004' = 'status-healthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4)))
            Assert-Result -Result $result -State 'partial' -Reason 'region-unsupported' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
        }

        It 'two protected items of one vault, one not configured: partial(customer-config), the vault is read once' {
            Register-Scenario -Point @{ '1100000000000001' = 'status-healthy' }
            Register-Reply -ResourceId $script:ItemB -Reply (Get-ItemReply -Name 'notconfigured-unknown')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point3)))
            Assert-Result -Result $result -State 'partial' -Reason 'customer-config' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
            @($script:State.Calls | Where-Object { $_.Path -ceq ($script:ArmHost + $script:VaultA) }) | Should -HaveCount 1
        }

        It 'two restore points of one vault with the source scan Disabled: one finding for the vault, not one for each point, and the vault is read once' {
            Register-Scenario -Vault 'live' -Point @{ '1100000000000001' = 'status-healthy'; '1100000000000002' = 'status-healthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2)))
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = 'not enabled on the source vault' })
            $script:State.Calls | Should -HaveCount 1
        }

        It 'two restore points of one protected item that is not configured: one finding for the item, not one for each point' {
            Register-Scenario -Item 'notconfigured-unknown' -Point @{ '1100000000000001' = 'status-healthy'; '1100000000000002' = 'status-healthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2)))
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = 'not configured on the protected item' })
        }

        It 'two restore points of one protected item with an unrecognized status: the value is named in one finding, not in one for each point' {
            Register-Scenario -Item 'status-unrecognized' -Point @{ '1100000000000001' = 'status-healthy'; '1100000000000002' = 'status-healthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2)))
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-unknown' -Scope @{ total = 2; inspected = 0; skipped = 2; timedOut = 0; failed = 0 }
            Assert-Finding -Result $result -Expected @(@{ Severity = 'info'; Category = 'malware'; Title = "sourceSideScanStatus value 'Pending'" })
        }

        It 'the reason of a partial result is the first of timeout, engine-error, no-restored-refs, region-unsupported, customer-config, verdict-unknown, verdict-pending-window that applies' {
            Register-Scenario -Point @{ '1100000000000001' = 'young-healthy'; '1100000000000002' = 'status-unknown' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2)))
            Assert-Result -Result $result -State 'partial' -Reason 'verdict-unknown' -Scope @{ total = 2; inspected = 0; skipped = 2; timedOut = 0; failed = 0 }
        }

        It 'the reason of a run that is not complete is the first of the order, and every pair is pinned: <Higher> outranks <Lower>' -ForEach $script:ReasonPairCases {
            Assert-ReasonPair -Higher $Higher -Lower $Lower
        }

        It 'the findings of a result carry the ids backup-threat-verdict-001 and backup-threat-verdict-002, in the order they are listed' {
            Register-Scenario -Point @{ '1100000000000001' = 'threatinfo-unrecognized-state' }
            $result = Invoke-Engine -Context (Get-TestContext)
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @('backup-threat-verdict-001', 'backup-threat-verdict-002')
        }

        It 'the identity total = inspected + skipped + timedOut + failed holds for every result of the point and item tables' {
            $checked = 0
            foreach ($case in @($script:PointProperty.Keys)) {
                Register-Scenario -Point @{ '1100000000000001' = $case }
                $result = Invoke-Engine -Context (Get-TestContext)
                if ($result.coverage.PSObject.Properties.Name -contains 'scope') {
                    $scope = $result.coverage.scope
                    ($scope.inspected + $scope.skipped + $scope.timedOut + $scope.failed) | Should -Be $scope.total
                    $checked++
                }
            }
            $checked | Should -Be @($script:PointProperty.Keys).Count
        }
    }

    Describe 'deadlines and failed reads' {

        It 'a deadline that has passed is unavailable(timeout), and no az call is made' {
            Register-Scenario
            $result = Invoke-Engine -Context (Get-TestContext -Deadline ([datetime]::UtcNow.AddSeconds(-5)))
            Assert-Result -Result $result -State 'unavailable' -Reason 'timeout'
            $script:State.Calls | Should -HaveCount 0
        }

        It 'a deadline that passes during the run keeps the points read so far and counts the rest as timed out, with no further call' {
            Register-Scenario
            Register-Scenario -VaultId $script:VaultB -ItemId $script:ItemC -Point @{ '1100000000000004' = 'status-healthy' }
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4))
            $script:State.OnCall = { param($call) if ($call.Path -clike '*/recoveryPoints/1100000000000001') { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) } }.GetNewClosure()
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'partial' -Reason 'timeout' -Scope @{ total = 2; inspected = 1; skipped = 0; timedOut = 1; failed = 0 }
            $script:State.Calls | Should -HaveCount 3 -Because 'the second restore point is not read once the deadline has passed'
        }

        It 'a deadline that passes during the run counts every point that is left as timed out: four points, one read, three timed out, and no further call' {
            Register-Scenario
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2), (Get-TestRef -Point $script:Point3), (Get-TestRef -Point $script:Point4))
            $script:State.OnCall = { param($call) if ($call.Path -clike '*/recoveryPoints/1100000000000001') { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) } }.GetNewClosure()
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'partial' -Reason 'timeout' -Scope @{ total = 4; inspected = 1; skipped = 0; timedOut = 3; failed = 0 }
            $script:State.Calls | Should -HaveCount 3 -Because 'only the vault, the protected item and the first restore point were read'
        }

        It 'a read that fails (<Label>) is unavailable(engine-error): the engine does not throw, nothing is inspected, and the point is counted as failed' -ForEach $script:FailedReadCases {
            Register-Scenario
            $target = switch ($Where) { 'vault' { $script:VaultA } 'item' { $script:ItemA } default { $script:Point1 } }
            Register-Reply -ResourceId $target -Reply (Get-FailedReadReply -Kind $Kind)
            $result = Invoke-Engine -Context (Get-TestContext)
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
            $result.findings | Should -HaveCount 0
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        }

        It 'one vault that cannot be read and one that can: partial(engine-error), inspected 1, failed 1' {
            Register-Scenario
            Register-Reply -ResourceId $script:VaultB -Reply (Get-FailReply)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4)))
            Assert-Result -Result $result -State 'partial' -Reason 'engine-error' -Scope @{ total = 2; inspected = 1; skipped = 0; timedOut = 0; failed = 1 }
        }

        It 'a failed read of a vault is not repeated for the other points of that vault' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-FailReply)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2), (Get-TestRef -Point $script:Point3)))
            Assert-Result -Result $result -State 'unavailable' -Reason 'engine-error'
            $script:State.Calls | Should -HaveCount 1
        }

        It 'the message of a failure never reaches the result (no text of the service answer, no identity)' {
            Register-Scenario
            $secretText = 'token' + '=abc123'
            Register-Reply -ResourceId $script:VaultA -Reply @{ ExitCode = 1; Output = @('ERROR: Forbidden({"error":{"code":"AuthorizationFailed","message":"The client 00000000-0000-0000-0000-000000000002 has no access, ' + $secretText + '"}})') }
            $result = Invoke-Engine -Context (Get-TestContext)
            $json = ConvertTo-Json -InputObject $result -Depth 20 -Compress
            $json | Should -Not -Match 'abc123|00000000-0000-0000-0000-000000000002|has no access|AuthorizationFailed'
        }
    }

    Describe 'the engine never changes anything' {

        It 'every call of a full run with every kind of answer is a GET of the vault, the protected item or the recovery point (the fake az reports anything else as a violation)' {
            Register-Scenario -Item 'configured-suspicious' -Point @{ '1100000000000001' = 'threatinfo-resolved-and-active'; '1100000000000002' = 'status-healthy' }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2)))
            $result | Should -Not -BeNullOrEmpty
            @($script:State.Calls | Where-Object { $_.Method -cne 'GET' }) | Should -HaveCount 0
            $script:State.Calls.Count | Should -BeGreaterThan 0
        }

        It 'no call carries a body, a header file or a query file: the az arguments hold only the method, the url and the output options' {
            Register-Scenario
            $null = Invoke-Engine -Context (Get-TestContext)
            foreach ($call in $script:State.Calls) {
                @($call.Arguments | Where-Object { $_ -in @('--body', '--headers', '--uri-parameters', '--resource') }) | Should -HaveCount 0
            }
        }

        It 'never calls the write action configureSourceScan, in a run or in a preflight' {
            Register-Scenario
            $null = Invoke-Engine -Context (Get-TestContext)
            $null = Invoke-Engine -Context (Get-TestContext) -Preflight
            @($script:State.Calls | Where-Object { $_.Url -match 'configureSourceScan' }) | Should -HaveCount 0
        }

        It '-WhatIf changes nothing and gives the same answer (the engine has no side effect to guard)' {
            Register-Scenario
            $plain = Invoke-Engine -Context (Get-TestContext)
            $whatIf = Invoke-Engine -Context (Get-TestContext) -WhatIfSwitch
            $whatIf.coverage.state | Should -BeExactly $plain.coverage.state
        }

        It 'writes no file: the artifacts folder is not created and the scratch folder stays as it was' {
            Register-Scenario
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
            $null = Invoke-Engine -Context (Get-TestContext)
            $null = Invoke-Engine -Context (Get-TestContext) -Preflight
            $after = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
            ($after -join '|') | Should -BeExactly ($before -join '|')
        }
    }

    Describe 'preflight' {

        It 'answers rows of the documented shape (id token, boolean ok, kind, message) and no other member' {
            Register-Scenario
            $rows = @(Invoke-Engine -Context (Get-TestContext) -Preflight)[0]
            @($rows).Count | Should -BeGreaterThan 0
            foreach ($row in @($rows)) {
                ($row.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,ok,kind,message'
                $row.id | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}\z'
                $row.ok | Should -BeOfType [bool]
                $row.kind | Should -Not -BeNullOrEmpty
                $row.message | Should -BeOfType [string]
            }
        }

        It 'with no restored reference names no vault and answers no row (nothing to check before the restore stage), without calling Azure' {
            $rows = @(Invoke-Engine -Context (Get-TestContext -Ref @()) -Preflight)[0]
            @($rows) | Should -HaveCount 0
            $script:State.Calls | Should -HaveCount 0
        }

        It 'a supported vault with the source scan not Disabled passes the region row, after one read of the vault, and no other row is asked' {
            Register-Scenario
            $rows = @(@(Invoke-Engine -Context (Get-TestContext) -Preflight)[0])
            ($rows | ForEach-Object { '{0}:{1}:{2}' -f $_.id, $_.kind, $_.ok }) -join ',' | Should -BeExactly 'region-unsupported:region:True'
            $script:State.Calls | Should -HaveCount 1
        }

        It 'a vault in <Location> fails the region row (ok false), with a message and no write' -ForEach $script:UnsupportedRegionCases {
            Register-Scenario -Vault $Location
            $rows = @(@(Invoke-Engine -Context (Get-TestContext) -Preflight)[0])
            $row = @($rows | Where-Object { $_.id -ceq 'region-unsupported' })
            $row | Should -HaveCount 1
            $row[0].ok | Should -BeFalse
            $row[0].kind | Should -BeExactly 'region'
            $row[0].message | Should -Not -BeNullOrEmpty
        }

        It 'a vault with the source scan Disabled passes the preflight: the run reports it with the remediation text, and a failing row would stop the run before any finding could carry the text' {
            Register-Scenario -Vault 'live'
            $rows = @(@(Invoke-Engine -Context (Get-TestContext) -Preflight)[0])
            @($rows | Where-Object { -not $_.ok }) | Should -HaveCount 0
            $script:State.Calls | Should -HaveCount 1
            Assert-Result -Result (Invoke-Engine -Context (Get-TestContext)) -State 'unavailable' -Reason 'customer-config'
        }

        It 'reads each vault once, however many restore points name it' {
            Register-Scenario
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply)
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point2), (Get-TestRef -Point $script:Point4))) -Preflight
            $script:State.Calls | Should -HaveCount 2
        }

        It 'two vaults, one Disabled and one fine: the region row passes and no other row is asked (a Disabled vault does not stop the run)' {
            Register-Scenario
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply -Location 'westus' -State 'Disabled')
            $rows = @(@(Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4))) -Preflight)[0])
            ($rows | ForEach-Object { '{0}:{1}' -f $_.id, $_.ok }) -join ',' | Should -BeExactly 'region-unsupported:True'
        }

        It 'two vaults that are both Disabled: the preflight passes, and the run reports both with the remediation text' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-VaultReply -Location 'westus' -State 'Disabled')
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply -Location 'westus' -State 'Disabled')
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4))
            $rows = @(@(Invoke-Engine -Context $context -Preflight)[0])
            @($rows | Where-Object { -not $_.ok }) | Should -HaveCount 0
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'unavailable' -Reason 'customer-config'
            @($result.findings | Where-Object { $_.remediation -ceq $script:RemediationNotConfigured }) | Should -HaveCount 2
        }

        It 'two vaults, one in an unsupported region and one Disabled: the region row passes, because not every vault is excluded; the run gives unavailable(region-unsupported)' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-VaultReply -Location 'uaecentral' -State 'Enabled')
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply -Location 'westus' -State 'Disabled')
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4))
            $rows = @(@(Invoke-Engine -Context $context -Preflight)[0])
            ($rows | ForEach-Object { '{0}:{1}' -f $_.id, $_.ok }) -join ',' | Should -BeExactly 'region-unsupported:True'
            Assert-Result -Result (Invoke-Engine -Context $context) -State 'unavailable' -Reason 'region-unsupported'
        }

        It 'two vaults, both in an unsupported region: the region row fails (every vault is excluded)' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-VaultReply -Location 'uaecentral' -State 'Enabled')
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply -Location 'qatarcentral' -State 'Enabled')
            $rows = @(@(Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4))) -Preflight)[0])
            ($rows | ForEach-Object { '{0}:{1}' -f $_.id, $_.ok }) -join ',' | Should -BeExactly 'region-unsupported:False'
        }

        It 'every vault in an unsupported region beside a VM reference that names no readable restore point: the region row passes, because that reference outranks the region, and the run gives unavailable(no-restored-refs) with both findings' {
            Register-Scenario -Vault 'uaecentral'
            $context = Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001'))
            $rows = @(@(Invoke-Engine -Context $context -Preflight)[0])
            ($rows | ForEach-Object { '{0}:{1}' -f $_.id, $_.ok }) -join ',' | Should -BeExactly 'region-unsupported:True'
            $result = Invoke-Engine -Context $context
            Assert-Result -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            Assert-Finding -Result $result -Expected @(
                @{ Severity = 'info'; Category = 'posture'; Title = 'not available in the region' }
                @{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
        }

        It 'two vaults, one that cannot be read and one in an unsupported region: the region row passes (a vault that cannot be read is not an excluded one)' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-FailReply)
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply -Location 'israelcentral' -State 'Enabled')
            $rows = @(@(Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4))) -Preflight)[0])
            ($rows | ForEach-Object { '{0}:{1}' -f $_.id, $_.ok }) -join ',' | Should -BeExactly 'region-unsupported:True'
        }

        It 'two vaults, one that cannot be read and one fine: the region row passes (an unreadable vault does not stop the run)' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-FailReply)
            Register-Reply -ResourceId $script:VaultB -Reply (Get-VaultReply)
            $rows = @(@(Invoke-Engine -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point $script:Point4))) -Preflight)[0])
            @($rows | Where-Object { -not $_.ok }) | Should -HaveCount 0
        }

        It 'a vault that cannot be read passes the preflight, and the preflight does not throw (the run reports engine-error)' {
            Register-Reply -ResourceId $script:VaultA -Reply (Get-FailReply)
            $rows = @(@(Invoke-Engine -Context (Get-TestContext) -Preflight)[0])
            @($rows | Where-Object { -not $_.ok }) | Should -HaveCount 0
            Assert-Result -Result (Invoke-Engine -Context (Get-TestContext)) -State 'unavailable' -Reason 'engine-error'
        }

        It 'under the guard shim (exit 9) neither the preflight nor the run throws: no failing row, and the run answers unavailable(engine-error)' {
            Register-Reply -ResourceId $script:VaultA -Reply @{ ExitCode = 9; Output = @('unmocked az call: rest') }
            $rows = @(@(Invoke-Engine -Context (Get-TestContext) -Preflight)[0])
            @($rows | Where-Object { -not $_.ok }) | Should -HaveCount 0
            Assert-Result -Result (Invoke-Engine -Context (Get-TestContext)) -State 'unavailable' -Reason 'engine-error'
        }

        It 'a deadline that has passed during the preflight raises ScanDeadlineExceeded, as the orchestrator reads it (timeout)' {
            Register-Scenario
            $failure = $null
            try { $null = Invoke-Engine -Context (Get-TestContext -Deadline ([datetime]::UtcNow.AddSeconds(-5))) -Preflight } catch { $failure = $_ }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
            $script:State.Calls | Should -HaveCount 0
        }

        It 'has no side effect: it makes only the vault read, writes nothing and creates no temp file' {
            Register-Scenario
            $null = Invoke-Engine -Context (Get-TestContext) -Preflight
            @($script:State.Calls | Where-Object { $_.Method -cne 'GET' }) | Should -HaveCount 0
            $script:State.Calls | Should -HaveCount 1
        }
    }

    Describe 'run by the orchestrator' {

        It 'a restore point that is Healthy and old enough is complete 1 of 1 with no finding; the vault is read twice (preflight and run), the item and the point once, and the result file is written' {
            Register-Scenario
            $run = Invoke-Orchestrated -Context (Get-TestContext)
            @($run.results) | Should -HaveCount 1
            Assert-Result -Result $run.results[0] -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
            @($run.results[0].findings) | Should -HaveCount 0
            @($run.diagnostics) | Should -HaveCount 0
            $run.gate.outcome | Should -BeExactly 'passed'
            @($script:State.Calls | Where-Object { $_.Path -ceq ($script:ArmHost + $script:VaultA) }) | Should -HaveCount 2
            @($script:State.Calls | Where-Object { $_.Path -ceq ($script:ArmHost + $script:ItemA) }) | Should -HaveCount 1
            @($script:State.Calls | Where-Object { $_.Path -ceq ($script:ArmHost + $script:Point1) }) | Should -HaveCount 1
            $script:State.Calls | Should -HaveCount 4
            (Join-Path $TestDrive 'artifacts' 'scan-engines' 'backup-threat-verdict.json') | Should -Exist
        }

        It 'a suspicious restore point in a gate module is a high malware finding and fails the stage with gate-finding' {
            Register-Scenario -Point @{ '1100000000000001' = 'status-unhealthy' }
            $run = Invoke-Orchestrated -Context (Get-TestContext) -Mode 'gate'
            Assert-Result -Result $run.results[0] -State 'complete' -Scope @{ total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
            @($run.results[0].findings) | Should -HaveCount 1
            $run.results[0].findings[0].category | Should -BeExactly 'malware'
            $run.results[0].findings[0].severity | Should -BeExactly 'high'
            $run.gate.outcome | Should -BeExactly 'failed'
            @($run.gate.reasons) | Should -Be @('gate-finding:backup-threat-verdict')
        }

        It 'a vault with the source scan Disabled (the base reply) comes back as unavailable(customer-config) from the module itself, with the remediation finding: the preflight does not stop it' {
            Register-Scenario -Vault 'live'
            $run = Invoke-Orchestrated -Context (Get-TestContext)
            Assert-Result -Result $run.results[0] -State 'unavailable' -Reason 'customer-config'
            Assert-Finding -Result $run.results[0] -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = 'not enabled on the source vault' })
            $run.results[0].findings[0].remediation | Should -BeExactly $script:RemediationNotConfigured
            @($run.diagnostics) | Should -HaveCount 0
            $run.gate.outcome | Should -BeExactly 'passed'
        }

        It 'the same vault under a required gate module fails the stage as required-incomplete: an answer that was not given is never a pass' {
            Register-Scenario -Vault 'live'
            $run = Invoke-Orchestrated -Context (Get-TestContext) -Mode 'gate' -Required $true
            $run.gate.outcome | Should -BeExactly 'failed'
            @($run.gate.reasons) | Should -Be @('required-incomplete:backup-threat-verdict')
            @($run.coverage.requiredIncomplete) | Should -Be @('backup-threat-verdict')
        }

        It 'every vault in an unsupported region: the failing preflight row makes the orchestrator answer unavailable(region-unsupported) with no finding, and only the vault is read' {
            Register-Scenario -Vault 'uaecentral'
            $run = Invoke-Orchestrated -Context (Get-TestContext)
            Assert-Result -Result $run.results[0] -State 'unavailable' -Reason 'region-unsupported'
            @($run.results[0].findings) | Should -HaveCount 0
            $script:State.Calls | Should -HaveCount 1
        }

        It 'a readable restore point beside an unreadable reference in a required gate module: the run is partial(no-restored-refs), listed as incomplete, and the stage fails as required-incomplete' {
            Register-Scenario
            $run = Invoke-Orchestrated -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001'))) -Mode 'gate' -Required $true
            Assert-Result -Result $run.results[0] -State 'partial' -Reason 'no-restored-refs' -Scope @{ total = 2; inspected = 1; skipped = 1; timedOut = 0; failed = 0 }
            Assert-Finding -Result $run.results[0] -Expected @(@{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
            @($run.coverage.incomplete) | Should -Be @('backup-threat-verdict') -Because 'a run that skipped a reference is incomplete'
            $run.gate.outcome | Should -BeExactly 'failed'
            @($run.gate.reasons) | Should -Be @('required-incomplete:backup-threat-verdict')
            @($run.diagnostics) | Should -HaveCount 0
        }

        It 'every vault in an unsupported region beside a VM reference that names no readable restore point: the preflight does not stop the run, so the stage gets unavailable(no-restored-refs) with both findings, as a direct run gives' {
            Register-Scenario -Vault 'uaecentral'
            $run = Invoke-Orchestrated -Context (Get-TestContext -Ref @((Get-TestRef -Point $script:Point1), (Get-TestRef -Point 'rp-example-001')))
            Assert-Result -Result $run.results[0] -State 'unavailable' -Reason 'no-restored-refs'
            Assert-Finding -Result $run.results[0] -Expected @(
                @{ Severity = 'info'; Category = 'posture'; Title = 'not available in the region' }
                @{ Severity = 'info'; Category = 'posture'; Title = '1 VM reference(s) name no readable restore point' })
            @($run.diagnostics) | Should -HaveCount 0
            $script:State.Calls | Should -HaveCount 2 -Because 'the vault is read by the preflight and by the run, and nothing else is read'
        }

        It 'no restored reference: the orchestrator answers unavailable(no-restored-refs) itself and the module is not called' {
            $run = Invoke-Orchestrated -Context (Get-TestContext -Ref @())
            Assert-Result -Result $run.results[0] -State 'unavailable' -Reason 'no-restored-refs'
            $script:State.Calls | Should -HaveCount 0
        }
    }

    Describe 'the descriptor' {

        BeforeAll {
            $script:Descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json -Depth 50
            $outcomePath = Join-Path $script:FixtureRoot 'replies' 'outcome.json'
            $script:Outcome = if (Test-Path -LiteralPath $outcomePath -PathType Leaf) { Get-Content -LiteralPath $outcomePath -Raw | ConvertFrom-Json } else { $null }
        }

        It 'validates against the scan-descriptor schema' {
            $valid = Get-Content -LiteralPath $script:DescriptorPath -Raw | Test-Json -Schema $script:DescriptorSchema -ErrorAction SilentlyContinue -ErrorVariable problems
            $valid | Should -BeTrue -Because ((@($problems) | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'has the identity of the module: id, priority, group, class, applies-to, verdict source, weight 1 and no egress' {
            $script:Descriptor.id | Should -BeExactly 'backup-threat-verdict'
            $script:Descriptor.priority | Should -BeExactly 'P1'
            $script:Descriptor.group | Should -BeExactly 'core-security'
            $script:Descriptor.class | Should -BeExactly 'malware'
            (@($script:Descriptor.appliesTo) -join ',') | Should -BeExactly 'vm-disk'
            $script:Descriptor.verdictSource | Should -BeExactly 'source-side'
            $script:Descriptor.weight | Should -Be 1 -Because 'the weight of this module is 1 although the class is malware'
            @($script:Descriptor.egress) | Should -HaveCount 0
            @($script:Descriptor.retires) | Should -HaveCount 0
        }

        It 'is in-development, and that is consistent with the channel recorded in outcome.json' {
            if ($null -eq $script:Outcome) {
                Set-ItResult -Skipped -Because 'the recorded outcome of the live read is not part of this repository'
                return
            }
            $channel = [string]$script:Outcome.backupVerdictReadChannel
            $expected = switch ($channel) { 'none' { 'spiked' } 'not-measured' { 'spiked' } default { 'in-development' } }
            $channel | Should -BeIn @('recovery-point-property', 'security-alert', 'none', 'not-measured')
            $script:Descriptor.status | Should -BeExactly $expected
            $script:Descriptor.status | Should -BeExactly 'in-development'
        }

        It 'names its script as a plain file name under the engine root, and that file exists' {
            $script:Descriptor.implementation.script | Should -BeExactly 'backup-threat-verdict.ps1'
            Join-Path (Split-Path -Parent $script:EnginePath) $script:Descriptor.implementation.script | Should -Exist
        }

        It 'is off, advisory and not required in every CELL type (a preview feature the customer must opt in to)' {
            $names = @($script:Descriptor.defaults.byCellType.PSObject.Properties.Name | Sort-Object)
            ($names -join ',') | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
            foreach ($name in $names) {
                $entry = $script:Descriptor.defaults.byCellType.$name
                $entry.enabled | Should -BeFalse -Because "$name"
                $entry.mode | Should -BeExactly 'advisory' -Because "$name"
                $entry.required | Should -BeFalse -Because "$name"
            }
        }

        It 'has the options verdictWindowHours (default 48), timeoutMinutes and remediation none, and its defaults satisfy its own schema' {
            $defaults = $script:Descriptor.options.defaults
            $defaults.remediation | Should -BeExactly 'none'
            $defaults.verdictWindowHours | Should -Be 48
            $defaults.timeoutMinutes | Should -Be 15
            (@($script:Descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'remediation,timeoutMinutes,verdictWindowHours'
            $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
            $valid = ConvertTo-Json -InputObject $defaults -Compress | Test-Json -Schema (ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 20 -Compress) -ErrorAction SilentlyContinue
            $valid | Should -BeTrue
        }

        It 'refuses a verdictWindowHours of <Label> in its option schema' -ForEach @(
            @{ Label = '0'; Json = '{"verdictWindowHours":0}' }
            @{ Label = '721'; Json = '{"verdictWindowHours":721}' }
            @{ Label = 'a fraction'; Json = '{"verdictWindowHours":1.5}' }
            @{ Label = 'text'; Json = '{"verdictWindowHours":"48"}' }
            @{ Label = 'an unknown option'; Json = '{"lookbackHours":24}' }
            @{ Label = 'a remediation other than none'; Json = '{"remediation":"delete"}' }
        ) {
            ($Json | Test-Json -Schema (ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 20 -Compress) -ErrorAction SilentlyContinue) | Should -BeFalse
        }

        It 'has the three prerequisites with the reason tokens the engine uses, and the region list as data' {
            $byId = @{}
            foreach ($prerequisite in @($script:Descriptor.prerequisites)) { $byId[$prerequisite.id] = $prerequisite }
            (@($byId.Keys | Sort-Object) -join ',') | Should -BeExactly 'customer-config,defender-plan,region-unsupported'
            $byId['customer-config'].kind | Should -BeExactly 'customer-config'
            $byId['defender-plan'].kind | Should -BeExactly 'defender-plan'
            $byId['region-unsupported'].kind | Should -BeExactly 'region'
            (@($byId['region-unsupported'].values | Sort-Object) -join ',') | Should -BeExactly 'Israel Central,Israel North West,Qatar Central,UAE Central'
            @('engine-error', 'timeout', 'not-implemented', 'no-restored-refs') | Should -Not -Contain 'customer-config'
        }

        It 'holds the Backup Reader role at the source vault and no other role (the channel is the recovery point property: no alert is read)' {
            $roles = @($script:Descriptor.identityRoles)
            $roles | Should -HaveCount 1
            $roles[0].kind | Should -BeExactly 'builtin'
            $roles[0].name | Should -BeExactly 'Backup Reader'
            $roles[0].scope | Should -BeExactly 'source-vault'
        }

        It 'bills nothing, and its notes record the preview status, the default off and the plan of the customer' {
            $script:Descriptor.billing.model | Should -BeExactly 'none'
            $notes = [string]$script:Descriptor.billing.notes
            $notes | Should -Match 'preview'
            $notes | Should -Match 'off and advisory'
            $notes | Should -Match 'Defender for Servers'
        }

        It 'lists the documentation surfaces S01, S05, S06, S07 and S12' {
            (@($script:Descriptor.docs) -join ',') | Should -BeExactly 'S01,S05,S06,S07,S12'
        }
    }

    Describe 'every reason the engine returned is a documented token' {

        It 'covers every documented reason at least once in this file, and no other token' {
            $script:ReasonsSeen.Count | Should -BeGreaterThan 0
            foreach ($reason in $script:ReasonsSeen) { $script:DocumentedReasons | Should -Contain $reason }
            foreach ($reason in @('no-vm-shape', 'no-restored-refs', 'region-unsupported', 'customer-config', 'verdict-pending-window', 'verdict-unknown', 'timeout', 'engine-error')) {
                $script:ReasonsSeen | Should -Contain $reason -Because "no test reached $reason"
            }
        }
    }

    Describe 'the call-set (keep this last)' {

        It 'made exactly the calls of callset.json: only GETs of the vault, the protected item and the recovery point, sorted by url then method' {
            $path = Join-Path $script:SyntheticRoot 'callset.json'
            $file = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $file.schemaVersion | Should -BeExactly '1.0'
            $file.module | Should -BeExactly 'backup-threat-verdict'
            $comparison = [System.Comparison[object]] {
                param($left, $right)
                $order = [string]::CompareOrdinal($left.url, $right.url)
                if ($order -ne 0) { $order } else { [string]::CompareOrdinal($left.method, $right.method) }
            }
            $actual = [System.Collections.Generic.List[object]]::new($script:State.AllCalls.Values)
            $actual.Sort($comparison)
            $expected = @($file.calls | ForEach-Object { '{0} {1}' -f $_.method, $_.url })
            @($actual | ForEach-Object { '{0} {1}' -f $_.method, $_.url }) | Should -Be $expected
            @($file.calls | Where-Object { $_.method -cne 'GET' }) | Should -HaveCount 0
            $file.PSObject.Properties.Name | Should -Not -Contain 'body'
        }

        It 'zz: nothing reached the guard shim: every az call of this file was answered by the fake az' {
            $script:State.AllCalls.Count | Should -BeGreaterThan 0
            $script:State.Violations | Should -HaveCount 0
        }
    }
}
