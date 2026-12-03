#Requires -Version 7.4

# Get-MeasuredRecovery, its inputs and its surface: what the typed errors InvalidResult, InvalidEstimate and InvalidTarget cover,
# the forms of an instant, the two exported functions and their parameters, the constants block against its sources, and the culture and purity of the module.

BeforeDiscovery {
    $script:NotAList = @(
        @{ Case = 'a string'; Kind = 'string' }
        @{ Case = 'a number'; Kind = 'number' }
        @{ Case = 'a hashtable'; Kind = 'hashtable' }
        @{ Case = 'a custom object'; Kind = 'object' }
        @{ Case = 'a boolean'; Kind = 'boolean' }
    )
    $script:NotAnObject = @(
        @{ Case = 'null'; Kind = 'null' }
        @{ Case = 'a string'; Kind = 'string' }
        @{ Case = 'a number'; Kind = 'number' }
        @{ Case = 'a list'; Kind = 'list' }
        @{ Case = 'a boolean'; Kind = 'boolean' }
    )

    # One bad measurement of a clock name, and the member that the message has to name. A key that a row omits is omitted from the measurement.
    $script:BadMeasurement = @(
        @{ Case = 'requested with the unit s'; Member = 'unit'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 's'; source = 'platform' } }
        @{ Case = 'the age with the unit utc'; Member = 'unit'; Spec = @{ name = 'restore.recoverypoint.age'; value = 12; unit = 'utc'; source = 'platform' } }
        @{ Case = 'a unit in capitals'; Member = 'unit'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'UTC'; source = 'platform' } }
        @{ Case = 'a unit with a trailing space'; Member = 'unit'; Spec = @{ name = 'app.ready'; value = '2026-10-22T10:00:00Z'; unit = 'utc '; source = 'platform' } }
        @{ Case = 'no unit'; Member = 'unit'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; source = 'platform' } }
        @{ Case = 'a unit that is a number'; Member = 'unit'; Spec = @{ name = 'replication.rpo'; value = 5; unit = 5; source = 'platform' } }
        @{ Case = 'a number for an instant'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = 5; unit = 'utc'; source = 'platform' } }
        @{ Case = 'a string for a duration'; Member = 'value'; Spec = @{ name = 'restore.recoverypoint.age'; value = '12'; unit = 's'; source = 'platform' } }
        @{ Case = 'a boolean for a duration'; Member = 'value'; Spec = @{ name = 'replication.rpo'; value = $true; unit = 's'; source = 'platform' } }
        @{ Case = 'NaN'; Member = 'value'; Spec = @{ name = 'restore.recoverypoint.age'; value = [double]::NaN; unit = 's'; source = 'platform' } }
        @{ Case = 'positive infinity'; Member = 'value'; Spec = @{ name = 'replication.rpo'; value = [double]::PositiveInfinity; unit = 's'; source = 'platform' } }
        @{ Case = 'negative infinity'; Member = 'value'; Spec = @{ name = 'replication.rpo'; value = [double]::NegativeInfinity; unit = 's'; source = 'platform' } }
        @{ Case = 'no value'; Member = 'value'; Spec = @{ name = 'restore.requested'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'a null value for an instant'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = $null; unit = 'utc'; source = 'platform' } }
        @{ Case = 'a null value for a duration'; Member = 'value'; Spec = @{ name = 'restore.recoverypoint.age'; value = $null; unit = 's'; source = 'platform' } }
        @{ Case = 'the source estimate'; Member = 'source'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'utc'; source = 'estimate' } }
        @{ Case = 'a source in capitals'; Member = 'source'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'utc'; source = 'Platform' } }
        @{ Case = 'an empty source'; Member = 'source'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'utc'; source = '' } }
        @{ Case = 'a source that is no source'; Member = 'source'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'utc'; source = 'robot' } }
        @{ Case = 'no source'; Member = 'source'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'utc' } }
        @{ Case = 'a source that is a number'; Member = 'source'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'utc'; source = 5 } }
        @{ Case = 'an instant with an offset of zero'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00+00:00'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant with another offset'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T12:00:00+02:00'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant with no zone'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant with a space for the T'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22 10:00:00Z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant with a lower case z'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant with eight fractional digits'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00.12345678Z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant with a dot and no digit'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00.Z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'a date that does not exist'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-02-30T10:00:00Z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'the hour 24'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T24:00:00Z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'a leap second'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:60Z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant that ends in a line feed'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = "2026-10-22T10:00:00Z`n"; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant with a space before it'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = ' 2026-10-22T10:00:00Z'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an instant in full width digits'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = ([string][char]0xFF12 + '026-10-22T10:00:00Z'); unit = 'utc'; source = 'platform' } }
        @{ Case = 'text that is no instant'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = 'yesterday'; unit = 'utc'; source = 'platform' } }
        @{ Case = 'an empty instant'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = ''; unit = 'utc'; source = 'platform' } }
        @{ Case = 'a [datetime] of the kind Unspecified'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = [datetime]::new(2026, 10, 22, 10, 0, 0, [System.DateTimeKind]::Unspecified); unit = 'utc'; source = 'platform' } }
        @{ Case = 'a [timespan] for an instant'; Member = 'value'; Spec = @{ name = 'restore.requested'; value = [timespan]::FromMinutes(5); unit = 'utc'; source = 'platform' } }
    )

    # The forms of one instant (10:00:00 UTC) that are read, and the text that T0 then has.
    $script:AcceptedInstant = @(
        @{ Form = 'the text'; Kind = 'text'; Expected = '2026-10-22T10:00:00Z' }
        @{ Form = 'the text with a fraction of seven zeros'; Kind = 'zeros'; Expected = '2026-10-22T10:00:00Z' }
        @{ Form = 'the text with one fractional digit'; Kind = 'tenth'; Expected = '2026-10-22T10:00:00.1Z' }
        @{ Form = 'the text with seven fractional digits'; Kind = 'seven'; Expected = '2026-10-22T10:00:00.1234567Z' }
        @{ Form = 'a [datetimeoffset] in UTC'; Kind = 'offset-utc'; Expected = '2026-10-22T10:00:00Z' }
        @{ Form = 'a [datetimeoffset] two hours east of UTC'; Kind = 'offset-east'; Expected = '2026-10-22T10:00:00Z' }
        @{ Form = 'a [datetime] of the kind Utc'; Kind = 'datetime-utc'; Expected = '2026-10-22T10:00:00Z' }
        @{ Form = 'a [datetime] of the kind Local'; Kind = 'datetime-local'; Expected = '2026-10-22T10:00:00Z' }
    )

    $script:BadEstimateRow = @(
        @{ Case = 'another clock name'; Member = 'clock'; Row = @{ clock = 'rto'; valueSeconds = 5 } }
        @{ Case = 'a clock name in another letter case'; Member = 'clock'; Row = @{ clock = 'rtoapp'; valueSeconds = 5 } }
        @{ Case = 'a clock name with a trailing space'; Member = 'clock'; Row = @{ clock = 'rtoApp '; valueSeconds = 5 } }
        @{ Case = 'an empty clock name'; Member = 'clock'; Row = @{ clock = ''; valueSeconds = 5 } }
        @{ Case = 'a null clock'; Member = 'clock'; Row = @{ clock = $null; valueSeconds = 5 } }
        @{ Case = 'no clock'; Member = 'clock'; Row = @{ valueSeconds = 5 } }
        @{ Case = 'a clock that is a number'; Member = 'clock'; Row = @{ clock = 5; valueSeconds = 5 } }
        @{ Case = 'no value'; Member = 'valueSeconds'; Row = @{ clock = 'rpo' } }
        @{ Case = 'a null value'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = $null } }
        @{ Case = 'a value as text'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = '5' } }
        @{ Case = 'a negative value'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = -1 } }
        @{ Case = 'a value just below zero'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = -0.001 } }
        @{ Case = 'NaN'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = [double]::NaN } }
        @{ Case = 'positive infinity'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = [double]::PositiveInfinity } }
        @{ Case = 'negative infinity'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = [double]::NegativeInfinity } }
        @{ Case = 'a boolean value'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = $true } }
        @{ Case = 'a value that is a list'; Member = 'valueSeconds'; Row = @{ clock = 'rpo'; valueSeconds = @(5) } }
        @{ Case = 'a workload that is a number'; Member = 'workload'; Row = @{ clock = 'rpo'; valueSeconds = 5; workload = 5 } }
        @{ Case = 'a workload label with a slash'; Member = 'workload'; Row = @{ clock = 'rpo'; valueSeconds = 5; workload = 'rg/vm' } }
        @{ Case = 'a workload label of 129 characters'; Member = 'workload'; Row = @{ clock = 'rpo'; valueSeconds = 5; workload = ('w' * 129) } }
    )

    $script:BadTargetRow = @(
        @{ Case = 'a month'; Member = 'rto'; Row = @{ workload = 'web'; rto = 'P1M' }; Shown = 'P1M' }
        @{ Case = 'a year in rpo'; Member = 'rpo'; Row = @{ workload = 'web'; rpo = 'P1Y' }; Shown = 'P1Y' }
        @{ Case = 'minus five minutes'; Member = 'rto'; Row = @{ workload = 'web'; rto = '-5m' }; Shown = '-5m' }
        @{ Case = 'zero minutes'; Member = 'rpo'; Row = @{ workload = 'web'; rpo = '0m' }; Shown = '0m' }
        @{ Case = 'words'; Member = 'rto'; Row = @{ workload = 'web'; rto = 'five minutes' }; Shown = '' }
        @{ Case = 'a value of 33 characters'; Member = 'rto'; Row = @{ workload = 'web'; rto = ('P' + ('1' * 31) + 'D') }; Shown = '' }
        @{ Case = 'a value of 32 characters'; Member = 'rto'; Row = @{ workload = 'web'; rto = ('P' + ('1' * 30) + 'D') }; Shown = ('P' + ('1' * 30) + 'D') }
        @{ Case = 'an empty string'; Member = 'rto'; Row = @{ workload = 'web'; rto = '' }; Shown = '' }
        @{ Case = 'a rto that is a number'; Member = 'rto'; Row = @{ workload = 'web'; rto = 15 }; Shown = '' }
        @{ Case = 'a rpo that is a boolean'; Member = 'rpo'; Row = @{ workload = 'web'; rpo = $true }; Shown = '' }
        @{ Case = 'a rto that is a list'; Member = 'rto'; Row = @{ workload = 'web'; rto = @('15m') }; Shown = '' }
        @{ Case = 'a rpo that is a dictionary'; Member = 'rpo'; Row = @{ workload = 'web'; rpo = @{ value = '15m' } }; Shown = '' }
        @{ Case = 'a workload that is a number'; Member = 'workload'; Row = @{ workload = 5; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload that is a boolean'; Member = 'workload'; Row = @{ workload = $true; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label with a slash'; Member = 'workload'; Row = @{ workload = 'CANARY/vm'; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label that is a resource id'; Member = 'workload'; Row = @{ workload = '/subscriptions/CANARY/resourceGroups/rg'; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label that is a GUID'; Member = 'workload'; Row = @{ workload = '3f2504e0-4f89-11d3-9a0c-0305e82c3301'; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label that is a GUID in capitals'; Member = 'workload'; Row = @{ workload = '3F2504E0-4F89-11D3-9A0C-0305E82C3301'; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label that is a GUID without dashes'; Member = 'workload'; Row = @{ workload = '3f2504e04f8911d39a0c0305e82c3301'; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label that is a GUID in braces'; Member = 'workload'; Row = @{ workload = '{3f2504e0-4f89-11d3-9a0c-0305e82c3301}'; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label that holds a GUID'; Member = 'workload'; Row = @{ workload = 'web-3f2504e0-4f89-11d3-9a0c-0305e82c3301'; rto = '1h' }; Shown = '' }
        @{ Case = 'a workload label of 129 characters'; Member = 'workload'; Row = @{ workload = ('w' * 129); rto = '1h' }; Shown = '' }
    )

    $script:Culture = @('th-TH', 'ar-SA', 'tr-TR', 'fi-FI')
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-MeasuredModule
    $script:Registry = Read-MeasuredJsonText -Text ([System.IO.File]::ReadAllText((Join-Path (Get-MeasuredRepoRoot) 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json')))
    $script:ModuleText = [System.IO.File]::ReadAllText((Get-MeasuredModulePath))

    function Get-ThrownError {
        param([Parameter(Mandatory)][scriptblock]$Call)
        try { & $Call } catch { return $_ }
        $null
    }
    # The value of a Kind of "not a list" or "not an object" as the call needs it (a list is built here, because a list cannot ride in the row data of a test).
    function Get-OddValue {
        param([string]$Kind)
        switch ($Kind) {
            'string' { 'text' }
            'number' { 5 }
            'hashtable' { @{ a = 1 } }
            'object' { [pscustomobject]@{ a = 1 } }
            'list' { , @(1, 2) }
            'boolean' { $true }
            default { $null }
        }
    }
    function Get-ValidResult { New-MeasuredResult -Measurement @((Get-FixedMeasurement -Name 'restore.requested'), (Get-FixedMeasurement -Name 'restore.data.ready')) }
    function Get-BadResultsError {
        param($Result, $Target = @(), $Estimate = $null, $Workload = $null)
        $arguments = @{ Results = $Result; Targets = $Target }
        if ($null -ne $Estimate) { $arguments['Estimates'] = $Estimate }
        if ($null -ne $Workload) { $arguments['Workloads'] = $Workload }
        Get-ThrownError -Call { Get-MeasuredRecovery @arguments }
    }
}

AfterAll {
    Remove-MeasuredModule -State $script:Import
}

Describe 'the surface: two functions and their parameters' {
    It 'exports exactly Get-MeasuredRecovery, Get-RecoveryTargets, ConvertTo-MeasuredTelemetry and ConvertTo-RecoveryDuration, and nothing else' {
        $module = Get-Module -Name 'MeasuredRecovery'
        (@($module.ExportedCommands.Keys | Sort-Object) -join ',') | Should -BeExactly 'ConvertTo-MeasuredTelemetry,ConvertTo-RecoveryDuration,Get-MeasuredRecovery,Get-RecoveryTargets'
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'gives Get-MeasuredRecovery exactly its parameters: Results and Targets mandatory, Estimates and Workloads optional' {
        $command = Get-Command -Name 'Get-MeasuredRecovery' -Module 'MeasuredRecovery'
        $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin [System.Management.Automation.Cmdlet]::CommonParameters })
        (@($own | Sort-Object) -join ',') | Should -BeExactly 'Estimates,Results,Targets,Workloads'
        $command.Parameters['Results'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue
        $command.Parameters['Targets'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue
        $command.Parameters['Estimates'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeFalse
        $command.Parameters['Workloads'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeFalse
        $command.CmdletBinding | Should -BeTrue
    }

    It 'gives ConvertTo-RecoveryDuration the one mandatory parameter Value' {
        $command = Get-Command -Name 'ConvertTo-RecoveryDuration' -Module 'MeasuredRecovery'
        (@($command.Parameters.Keys | Where-Object { $_ -cnotin [System.Management.Automation.Cmdlet]::CommonParameters }) -join ',') | Should -BeExactly 'Value'
        $command.Parameters['Value'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue
    }

    It 'accepts an empty Results and an empty Targets, and treats a null or empty Estimates and Workloads as absent' {
        { Get-MeasuredRecovery -Results @() -Targets @() } | Should -Not -Throw
        { Get-MeasuredRecovery -Results @() -Targets @() -Estimates $null -Workloads $null } | Should -Not -Throw
        { Get-MeasuredRecovery -Results @() -Targets @() -Estimates @() -Workloads @() } | Should -Not -Throw
    }

    It 'refuses a null Results and a null Targets at the binding, with an error that is none of the typed ones' {
        foreach ($call in @({ Get-MeasuredRecovery -Results $null -Targets @() }, { Get-MeasuredRecovery -Results @() -Targets $null })) {
            $record = Get-ThrownError -Call $call
            $record | Should -Not -BeNullOrEmpty
            $record.FullyQualifiedErrorId | Should -Not -BeIn @('InvalidResult', 'InvalidTarget', 'InvalidEstimate')
        }
    }
}

Describe 'InvalidResult: what is not a list of results' {
    It 'refuses <Case> as Results' -ForEach $script:NotAList {
        $record = Get-BadResultsError -Result (Get-OddValue -Kind $Kind)
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $record.Exception.Message | Should -BeLike "*'Results'*"
    }

    It 'refuses <Case> as an element of Results, and names its 1-based position' -ForEach $script:NotAnObject {
        $record = Get-BadResultsError -Result @((Get-ValidResult), (Get-OddValue -Kind $Kind))
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $record.Exception.Message | Should -BeLike '*result 2*'
    }

    It 'refuses a measurements member that is not a list, and a measurement that is not an object' {
        $result = Get-ValidResult
        $result['measurements'] = 'text'
        (Get-BadResultsError -Result @($result)).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $result['measurements'] = @{ name = 'restore.requested' }
        (Get-BadResultsError -Result @($result)).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $result['measurements'] = [object[]]@($null)
        (Get-BadResultsError -Result @($result)).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $result['measurements'] = [object[]]@('restore.requested')
        (Get-BadResultsError -Result @($result)).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
    }

    It 'refuses a result that reports a clock name and has no module id (an absent module, a module with no id, an empty id and an id that is no text)' {
        $spec = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'utc'; source = 'platform' }
        foreach ($module in @('absent', 'text', 'no-id', 'null-id', 'empty-id', 'number-id')) {
            $result = [ordered]@{ measurements = [object[]]@($spec) }
            switch ($module) {
                'text' { $result['module'] = 'restore-provider' }
                'no-id' { $result['module'] = [ordered]@{ version = '1.0.0' } }
                'null-id' { $result['module'] = [ordered]@{ id = $null } }
                'empty-id' { $result['module'] = [ordered]@{ id = '' } }
                'number-id' { $result['module'] = [ordered]@{ id = 5 } }
                default { }
            }
            $record = Get-BadResultsError -Result @($result)
            $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult' -Because $module
            $record.Exception.Message | Should -BeLike "*'module.id'*" -Because $module
        }
    }

    It 'accepts a result with no module id when it reports no clock name, and a result with no measurements, a null measurements or a legacy shape' {
        $other = [ordered]@{ measurements = [object[]]@((New-MeasuredMeasurement -Name 'blueprint.rto' -Value 5)) }
        $none = [ordered]@{ module = [ordered]@{ id = 'x' } }
        $null_ = [ordered]@{ module = [ordered]@{ id = 'x' }; measurements = $null }
        $legacy = [ordered]@{ schemaVersion = '1.0'; engine = 'defender'; findings = [object[]]@() }
        { Get-MeasuredRecovery -Results @($other, $none, $null_, $legacy) -Targets @() } | Should -Not -Throw
    }

    It 'refuses <Case> and names the result, the measurement, the clock name and the member, and never the value' -ForEach $script:BadMeasurement {
        $measurement = [ordered]@{}
        foreach ($key in $Spec.Keys) { $measurement[$key] = $Spec[$key] }
        $record = Get-BadResultsError -Result @((New-MeasuredResult -Measurement @($measurement)))
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $record.Exception.Message | Should -BeLike '*result 1*'
        $record.Exception.Message | Should -BeLike '*measurement 1*'
        $record.Exception.Message | Should -BeLike "*'$Member'*"
        $record.Exception.Message | Should -BeLike "*$($Spec['name'])*"
    }

    It 'never puts the value that it refuses into the message' {
        $spec = @{ name = 'restore.requested'; value = 'CANARY-VALUE-2026'; unit = 'utc'; source = 'platform' }
        $record = Get-BadResultsError -Result @((New-MeasuredResult -ModuleId 'CANARY-MODULE' -Measurement @($spec)))
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $record.Exception.Message | Should -Not -BeLike '*CANARY*'
        $unit = @{ name = 'restore.requested'; value = '2026-10-22T10:00:00Z'; unit = 'CANARY-UNIT'; source = 'CANARY-SOURCE' }
        (Get-BadResultsError -Result @((New-MeasuredResult -Measurement @($unit)))).Exception.Message | Should -Not -BeLike '*CANARY*'
    }

    It 'names the first bad result when several are bad, by its 1-based position' {
        $bad = New-MeasuredResult -Measurement @(@{ name = 'restore.requested'; value = 5; unit = 'utc'; source = 'platform' })
        $record = Get-BadResultsError -Result @((Get-ValidResult), (Get-ValidResult), $bad, $bad)
        $record.Exception.Message | Should -BeLike '*result 3*'
    }
}

Describe 'the forms of an instant' {
    It 'reads <Form> as T0 <Expected>' -ForEach $script:AcceptedInstant {
        $instant = [datetimeoffset]::new(2026, 10, 22, 10, 0, 0, [timespan]::Zero)
        $value = switch ($Kind) {
            'text' { '2026-10-22T10:00:00Z' }
            'zeros' { '2026-10-22T10:00:00.0000000Z' }
            'tenth' { '2026-10-22T10:00:00.1Z' }
            'seven' { '2026-10-22T10:00:00.1234567Z' }
            'offset-utc' { $instant }
            'offset-east' { [datetimeoffset]::new(2026, 10, 22, 12, 0, 0, [timespan]::FromHours(2)) }
            'datetime-utc' { $instant.UtcDateTime }
            default { $instant.UtcDateTime.ToLocalTime() }
        }
        if ($Kind -ceq 'datetime-local') { $value.Kind | Should -Be ([System.DateTimeKind]::Local) }
        $measurement = [ordered]@{ name = 'restore.requested'; value = $value; unit = 'utc'; source = 'platform'; observedAt = '2026-10-22T12:00:00Z' }
        $output = Invoke-Recovery -Result @((New-MeasuredResult -Measurement @($measurement)))
        $output['t0'] | Should -BeExactly $Expected
    }

    It 'reads the instants of a result in the three kinds of [datetime] that ConvertFrom-Json makes: Utc is kept, Local is converted, Unspecified is refused' {
        $texts = @{ utc = '2026-10-22T10:00:00Z'; local = '2026-10-22T12:00:00+02:00'; unspecified = '2026-10-22T10:00:00' }
        $kinds = @{}
        foreach ($key in $texts.Keys) {
            $parsed = ('{"value":"' + $texts[$key] + '"}' | ConvertFrom-Json).value
            $kinds[$key] = $parsed
        }
        $kinds['utc'].Kind | Should -Be ([System.DateTimeKind]::Utc)
        $kinds['local'].Kind | Should -Be ([System.DateTimeKind]::Local)
        $kinds['unspecified'].Kind | Should -Be ([System.DateTimeKind]::Unspecified)
        foreach ($key in @('utc', 'local')) {
            $measurement = [ordered]@{ name = 'restore.requested'; value = $kinds[$key]; unit = 'utc'; source = 'platform' }
            (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @($measurement))))['t0'] | Should -BeExactly '2026-10-22T10:00:00Z'
        }
        $measurement = [ordered]@{ name = 'restore.requested'; value = $kinds['unspecified']; unit = 'utc'; source = 'platform' }
        (Get-BadResultsError -Result @((New-MeasuredResult -Measurement @($measurement)))).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
    }

    It 'reads an instant of any [datetime] kind the same way under another time zone of the process (the Local kind follows the zone)' {
        $local = [datetime]::new(2026, 10, 22, 10, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime()
        $measurement = [ordered]@{ name = 'restore.requested'; value = $local; unit = 'utc'; source = 'platform' }
        (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @($measurement))))['t0'] | Should -BeExactly '2026-10-22T10:00:00Z'
    }

    It 'accepts every numeric type for a duration and keeps its value' {
        foreach ($value in @([int]12, [long]12, [double]12, [decimal]12, [single]12, [uint32]12, [System.Numerics.BigInteger]12)) {
            $measurement = [ordered]@{ name = 'restore.recoverypoint.age'; value = $value; unit = 's'; source = 'platform' }
            (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @($measurement))))['clocks']['rpo']['valueSeconds'] | Should -Be 12
        }
    }

    It 'accepts a negative duration as a measurement (clock-order) and not as an error' {
        $measurement = [ordered]@{ name = 'replication.rpo'; value = -4; unit = 's'; source = 'platform' }
        (Invoke-Recovery -Result @((New-MeasuredResult -Measurement @($measurement))))['clocks']['rpo']['reason'] | Should -BeExactly 'clock-order'
    }
}

Describe 'InvalidEstimate' {
    It 'refuses <Case> and names the 1-based row and the member, never the value' -ForEach $script:BadEstimateRow {
        $copy = [ordered]@{}
        foreach ($key in $Row.Keys) { $copy[$key] = $Row[$key] }
        $record = Get-BadResultsError -Result @() -Estimate @(@{ clock = 'rtoData'; valueSeconds = 1 }, $copy)
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidEstimate'
        $record.Exception.Message | Should -BeLike '*row 2*'
        $record.Exception.Message | Should -BeLike "*'$Member'*"
    }

    It 'refuses a second row for the same clock and workload, and an empty, an absent and the drill workload are the same workload' {
        $same = @(@{ clock = 'rpo'; valueSeconds = 1 }, @{ clock = 'rpo'; valueSeconds = 2 })
        (Get-BadResultsError -Result @() -Estimate $same).FullyQualifiedErrorId | Should -BeExactly 'InvalidEstimate'
        (Get-BadResultsError -Result @() -Estimate $same).Exception.Message | Should -BeLike '*row 2*'
        foreach ($pair in @(@('', 'drill'), @('drill', ''), @('web', 'web'))) {
            $rows = @(@{ clock = 'rpo'; valueSeconds = 1; workload = $pair[0] }, @{ clock = 'rpo'; valueSeconds = 2; workload = $pair[1] })
            (Get-BadResultsError -Result @() -Estimate $rows).FullyQualifiedErrorId | Should -BeExactly 'InvalidEstimate'
        }
        (Get-BadResultsError -Result @() -Estimate @(@{ clock = 'rpo'; valueSeconds = 1 }, @{ clock = 'rpo'; valueSeconds = 2; workload = 'drill' })).FullyQualifiedErrorId | Should -BeExactly 'InvalidEstimate'
    }

    It 'accepts the same clock for different workloads, labels that differ in letter case, a value of zero and every numeric type' {
        $rows = @(
            @{ clock = 'rpo'; valueSeconds = 0 }
            @{ clock = 'rpo'; valueSeconds = [long]5; workload = 'web' }
            @{ clock = 'rpo'; valueSeconds = [decimal]6; workload = 'Web' }
            @{ clock = 'rtoApp'; valueSeconds = [System.Numerics.BigInteger]7 }
        )
        { Get-MeasuredRecovery -Results @() -Targets @() -Estimates $rows } | Should -Not -Throw
    }

    It 'refuses Estimates that is not a list' -ForEach $script:NotAList {
        $record = Get-BadResultsError -Result @() -Estimate (Get-OddValue -Kind $Kind)
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidEstimate'
        $record.Exception.Message | Should -BeLike "*'Estimates'*"
    }

    It 'refuses a row that is not an object, and names it' -ForEach $script:NotAnObject {
        $record = Get-BadResultsError -Result @() -Estimate @(@{ clock = 'rpo'; valueSeconds = 1 }, (Get-OddValue -Kind $Kind))
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidEstimate'
        $record.Exception.Message | Should -BeLike '*row 2*'
    }

    It 'never puts a value, a label or a clock text of the row into the message' {
        $record = Get-BadResultsError -Result @() -Estimate @(@{ clock = 'CANARY-CLOCK'; valueSeconds = 'CANARY-VALUE'; workload = 'CANARY-WORKLOAD' })
        $record.Exception.Message | Should -Not -BeLike '*CANARY*'
        $record = Get-BadResultsError -Result @() -Estimate @(@{ clock = 'rpo'; valueSeconds = 'CANARY-VALUE'; workload = 'CANARY/WORKLOAD' })
        $record.Exception.Message | Should -Not -BeLike '*CANARY*'
    }
}

Describe 'InvalidTarget' {
    It 'refuses <Case> in a row, names the 1-based row and the member, and shows the value only when it is safe' -ForEach $script:BadTargetRow {
        $copy = [ordered]@{}
        foreach ($key in $Row.Keys) { $copy[$key] = $Row[$key] }
        $record = Get-BadResultsError -Result @() -Target @(@{ workload = 'ok'; rto = '1h' }, @{ workload = 'ok2'; rto = '1h' }, $copy)
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $record.Exception.Message | Should -BeLike '*row 3*'
        $record.Exception.Message | Should -BeLike "*'$Member'*"
        $record.Exception.Message | Should -Not -BeLike '*CANARY*'
        if ($Shown.Length -gt 0) { $record.Exception.Message | Should -BeLike "*$Shown*" }
        elseif ($Member -ceq 'rto' -or $Member -ceq 'rpo') { $record.Exception.Message | Should -Not -BeLike '*(value:*' }
    }

    It 'refuses Targets that is not a list' -ForEach $script:NotAList {
        $record = Get-BadResultsError -Result @() -Target (Get-OddValue -Kind $Kind)
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $record.Exception.Message | Should -BeLike "*'Targets'*"
    }

    It 'refuses a row that is not an object, and names it' -ForEach $script:NotAnObject {
        $record = Get-BadResultsError -Result @() -Target @(@{ workload = 'a'; rto = '1h' }, (Get-OddValue -Kind $Kind))
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $record.Exception.Message | Should -BeLike '*row 2*'
    }

    It 'names the first bad row when several are bad' {
        $record = Get-BadResultsError -Result @() -Target @(@{ workload = 'a'; rto = '1h' }, @{ workload = 'b'; rto = 'P1M' }, @{ workload = 'c'; rto = 'P1Y' })
        $record.Exception.Message | Should -BeLike '*row 2*'
    }

    It 'refuses a bad target even when its workload has no results and the clock is unmeasured (the target is judged first)' {
        (Get-BadResultsError -Result @() -Target @(@{ rto = 'P1M' })).FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
    }
}

Describe 'InvalidResult: the workloads input' {
    It 'refuses Workloads that is not a list' -ForEach $script:NotAList {
        $record = Get-BadResultsError -Result @() -Workload (Get-OddValue -Kind $Kind)
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $record.Exception.Message | Should -BeLike "*'Workloads'*"
    }

    It 'refuses a workload row that is not an object, and a results member that is not a list' -ForEach $script:NotAnObject {
        $record = Get-BadResultsError -Result @() -Workload @(@{ workload = 'a'; results = @() }, (Get-OddValue -Kind $Kind))
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $record.Exception.Message | Should -BeLike '*row 2*'
    }

    It 'refuses a results member that is not a list, and a bad result inside a workload, naming the row and the result' {
        (Get-BadResultsError -Result @() -Workload @(@{ workload = 'a'; results = 'text' })).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $bad = New-MeasuredResult -Measurement @(@{ name = 'restore.requested'; value = 5; unit = 'utc'; source = 'platform' })
        $record = Get-BadResultsError -Result @() -Workload @(@{ workload = 'a'; results = @() }, @{ workload = 'b'; results = @((Get-ValidResult), $bad) })
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        $record.Exception.Message | Should -BeLike '*row 2*'
        $record.Exception.Message | Should -BeLike '*result 2*'
    }

    It 'refuses a repeated workload name, and an empty, an absent and the drill name are the same name' {
        foreach ($pair in @(@('web', 'web'), @('', 'drill'), @('drill', ''))) {
            $rows = @(@{ workload = $pair[0]; results = @() }, @{ workload = $pair[1]; results = @() })
            (Get-BadResultsError -Result @() -Workload $rows).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        }
        (Get-BadResultsError -Result @() -Workload @(@{ results = @() }, @{ workload = 'drill'; results = @() })).FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
        { Get-MeasuredRecovery -Results @() -Targets @() -Workloads @(@{ workload = 'web'; results = @() }, @{ workload = 'Web'; results = @() }) } | Should -Not -Throw
    }

    It 'refuses a workload label with a slash, a GUID, or more than 128 characters, without naming it' {
        foreach ($label in @('CANARY/vm', '3f2504e0-4f89-11d3-9a0c-0305e82c3301', ('w' * 129))) {
            $record = Get-BadResultsError -Result @() -Workload @(@{ workload = $label; results = @() })
            $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidResult'
            $record.Exception.Message | Should -Not -BeLike '*CANARY*'
            $record.Exception.Message | Should -Not -BeLike '*3f2504e0*'
        }
    }

    It 'accepts a workload with a results member that is absent or null' {
        { Get-MeasuredRecovery -Results @() -Targets @() -Workloads @(@{ workload = 'a' }, @{ workload = 'b'; results = $null }) } | Should -Not -Throw
    }
}

Describe 'the constants block of the module against its sources' {
    It 'holds the eight clock names and units of the canonical registry, and no other' {
        $names = & (Get-Module -Name 'MeasuredRecovery') { $script:ClockUnit }
        @($names.Keys).Count | Should -Be 8
        foreach ($name in $names.Keys) {
            $rows = @($script:Registry['measurements'] | Where-Object { [string]::Equals($_['name'], $name, [System.StringComparison]::Ordinal) })
            $rows.Count | Should -Be 1 -Because "the registry has the row $name"
            $rows[0]['unit'] | Should -BeExactly $names[$name]
        }
        (@($names.Keys | Sort-Object) -join ',') | Should -BeExactly ((@($script:MeasuredClockUnit.Keys) | Sort-Object) -join ',')
        foreach ($name in $script:MeasuredClockUnit.Keys) { $names[$name] | Should -BeExactly $script:MeasuredClockUnit[$name] }
    }

    It 'holds the ranks of the clock rules: platform 1, in-guest and forge-timer 2, estimate 3, and the confidence of each source' {
        $rank = & (Get-Module -Name 'MeasuredRecovery') { $script:SourceRank }
        $confidence = & (Get-Module -Name 'MeasuredRecovery') { $script:SourceConfidence }
        @($rank.Keys).Count | Should -Be 4
        $rank['platform'] | Should -Be 1
        $rank['in-guest'] | Should -Be 2
        $rank['forge-timer'] | Should -Be 2
        $rank['estimate'] | Should -Be 3
        $confidence['platform'] | Should -BeExactly 'high'
        $confidence['in-guest'] | Should -BeExactly 'medium'
        $confidence['forge-timer'] | Should -BeExactly 'medium'
        $confidence['estimate'] | Should -BeExactly 'low'
    }

    It 'allows a measurement the three sources that the stage-result schema allows, and not the source estimate' {
        $allowed = @(& (Get-Module -Name 'MeasuredRecovery') { $script:MeasurementSource })
        $c201 = Read-MeasuredJsonText -Text (Get-StageResultSchemaText)
        ((@($allowed) | Sort-Object) -join ',') | Should -BeExactly ((@($c201['$defs']['measurement']['properties']['source']['enum']) | Sort-Object) -join ',')
        $allowed | Should -Not -Contain 'estimate'
    }

    It 'holds the verdict table of the clock rules, row by row' {
        $table = @(& (Get-Module -Name 'MeasuredRecovery') { $script:VerdictTable })
        $expected = @(
            @{ Against = 'no-value'; Bound = '*'; Confidence = '*'; Verdict = 'unknown'; Reason = 'clock' }
            @{ Against = 'no-target'; Bound = '*'; Confidence = '*'; Verdict = 'unknown'; Reason = 'no-target' }
            @{ Against = 'above'; Bound = '*'; Confidence = '*'; Verdict = 'missed'; Reason = '' }
            @{ Against = 'within'; Bound = 'lower-bound'; Confidence = '*'; Verdict = 'unknown'; Reason = 'lower-bound' }
            @{ Against = 'within'; Bound = 'exact'; Confidence = 'low'; Verdict = 'unknown'; Reason = 'estimate' }
            @{ Against = 'within'; Bound = 'exact'; Confidence = 'high'; Verdict = 'met'; Reason = '' }
            @{ Against = 'within'; Bound = 'exact'; Confidence = 'medium'; Verdict = 'met'; Reason = '' }
        )
        $table.Count | Should -Be $expected.Count
        for ($index = 0; $index -lt $expected.Count; $index++) {
            foreach ($key in $expected[$index].Keys) { [string]$table[$index][$key] | Should -BeExactly $expected[$index][$key] -Because "row $($index + 1) member $key" }
        }
    }
}

Describe 'the module is pure, deterministic and culture independent' {
    It 'writes nothing but the object: no host, information, verbose, warning or error output' {
        $result = Get-ValidResult
        $everything = @(Get-MeasuredRecovery -Results @($result) -Targets @(@{ workload = 'web'; rto = '1h' }) -Verbose 4>&1 5>&1 6>&1 3>&1 2>&1)
        $everything.Count | Should -Be 1
        $everything[0] | Should -BeOfType ([pscustomobject])
    }

    It 'gives the same output twice' {
        $arguments = @{ Results = @((Get-ValidResult)); Targets = @(@{ workload = 'web'; rto = '1h'; rpo = '1h' }) }
        (ConvertTo-Json -InputObject (Get-MeasuredRecovery @arguments) -Depth 30 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject (Get-MeasuredRecovery @arguments) -Depth 30 -Compress)
    }

    It 'has no call that reaches Azure, the network, a process, the host or the clock' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $names = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        foreach ($forbidden in @('az', 'Invoke-ScanAzRest', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Write-Host', 'Get-Date', 'Get-AzAccessToken', 'Connect-AzAccount', 'Invoke-Expression', 'Out-File', 'Set-Content', 'Add-Content')) {
            @($names | Where-Object { [string]::Equals($_, $forbidden, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0 -Because "no call to $forbidden"
        }
        $script:ModuleText | Should -Not -Match '\[datetime(offset)?\]::(UtcNow|Now|Today)'
    }

    It 'sets strict mode and gives every function CmdletBinding' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        $script:ModuleText | Should -Match 'Set-StrictMode -Version Latest'
        $functions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions.Count | Should -BeGreaterThan 5
        foreach ($function in $functions) {
            $attributes = @($function.Body.ParamBlock.Attributes | ForEach-Object { $_.TypeName.Name })
            $attributes | Should -Contain 'CmdletBinding' -Because "$($function.Name) has CmdletBinding"
        }
    }

    It 'gives the output of the all-measured case under the culture <_>, whose calendar and time separator differ from the invariant ones' -ForEach $script:Culture {
        $culture = [cultureinfo]::GetCultureInfo($_)
        $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $caseInput = Read-MeasuredFixture -Name 'all-measured' -Kind input
        $expected = Read-MeasuredFixture -Name 'all-measured' -Kind expected
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture
            # The premise: this machine really has the culture (a runner without ICU would throw above and fail loudly instead of passing for nothing).
            if ($_ -ceq 'th-TH') { [datetime]::new(2026, 10, 22).ToString('yyyy') | Should -BeExactly '2569' }
            if ($_ -ceq 'ar-SA' -and [datetime]::new(2026, 10, 22).ToString('yyyy') -ceq '2026') { Set-ItResult -Skipped -Because 'this machine counts ar-SA by the Gregorian calendar (the newer CLDR of ubuntu-26.04), not by Um Al Qura; the th-TH row proves the same rule here'; return }
            if ($_ -ceq 'fi-FI') { [datetime]::new(2026, 10, 22, 10, 0, 0).ToString('yyyy-MM-dd HH:mm:ss') | Should -BeExactly '2026-10-22 10.00.00' }
            $actual = ConvertTo-MeasuredTree -InputObject (Get-MeasuredRecovery -Results $caseInput['results'] -Targets $caseInput['targets'])
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
        @(Compare-MeasuredTree -Expected $expected -Actual $actual) | Should -BeNullOrEmpty
    }
}
