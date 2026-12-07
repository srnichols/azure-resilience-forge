#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect egress estimate: src/scripts/dr-pipeline/lib/EgressCostModel.psm1 and the rates file
# src/manifests/catalog/connect/egress-rates.json. Downstream consumers call Get-ConnectEgressEstimate and Format-ConnectEgressLine and write no estimator of
# their own, so every rule they lean on is pinned here: the accepted words, the tiers (a limit one under and one over), the free allowance applied once,
# a customer rate (its limits, its date, its source), the staleness rule (180 days, one under and one over), a rates file that is not what the module reads,
# the answer that never guesses (rate-missing, no amount, no throw) and the one thing that throws (ConnectConfigError for a volume that is no number).
# Nothing here reaches Azure: az is a stand-in that must never be called. The day of the staleness rule is fixed with a Mock of the module's clock seam.
# Every secret-shaped sample is built at run time (New-ConnectCanary), never written as a literal.

BeforeDiscovery {
    $script:CaseFile = Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' 'fixtures' 'egress' 'cases.json'
    $script:EgressCase = @(([System.IO.File]::ReadAllText($script:CaseFile) | ConvertFrom-Json -AsHashtable).cases | ForEach-Object {
            @{ Id = $_.id; Title = $_.title; Request = $_.input; Today = $_.today; Expected = $_.expected }
        })
    $script:RatesText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' '..' '..' 'src' 'manifests' 'catalog' 'connect' 'egress-rates.json'))

    # The independent oracle of the tiers (thresholds 100, 10,335, 51,295, 153,695 and 512,095 GB; rates 0, 0.087, 0.083, 0.07, 0.05 and 0.05): one under, on and one over each.
    $script:TierRow = @(
        @{ Gb = 0; Usd = 0; Entries = 0 }
        @{ Gb = 1; Usd = 0; Entries = 1 }
        @{ Gb = 100; Usd = 0; Entries = 1 }
        @{ Gb = 101; Usd = 0.087; Entries = 2 }
        @{ Gb = 100.5; Usd = 0.0435; Entries = 2 }
        @{ Gb = 10335; Usd = 890.445; Entries = 2 }
        @{ Gb = 10336; Usd = 890.528; Entries = 3 }
        @{ Gb = 51295; Usd = 4290.125; Entries = 3 }
        @{ Gb = 51296; Usd = 4290.195; Entries = 4 }
        @{ Gb = 153695; Usd = 11458.125; Entries = 4 }
        @{ Gb = 153696; Usd = 11458.175; Entries = 5 }
        @{ Gb = 512095; Usd = 29378.125; Entries = 5 }
        @{ Gb = 512096; Usd = 29378.175; Entries = 6 }
        @{ Gb = 1000000000000; Usd = 50000003773.375; Entries = 6 }
    )
    $script:NumberKind = @(
        @{ Kind = 'int'; Value = [int]500; Usd = 34.8 }
        @{ Kind = 'long'; Value = [long]500; Usd = 34.8 }
        @{ Kind = 'double'; Value = [double]500; Usd = 34.8 }
        @{ Kind = 'decimal'; Value = [decimal]500; Usd = 34.8 }
        @{ Kind = 'single'; Value = [single]500; Usd = 34.8 }
        @{ Kind = 'int16'; Value = [int16]500; Usd = 34.8 }
        @{ Kind = 'uint16'; Value = [uint16]500; Usd = 34.8 }
        @{ Kind = 'uint32'; Value = [uint32]500; Usd = 34.8 }
        @{ Kind = 'uint64'; Value = [uint64]500; Usd = 34.8 }
        @{ Kind = 'byte'; Value = [byte]120; Usd = 1.74 }
        @{ Kind = 'sbyte'; Value = [sbyte]120; Usd = 1.74 }
    )
    $script:BadVolume = @(
        @{ Case = 'a numeric text'; Value = '500' }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'true'; Value = $true }
        @{ Case = 'false'; Value = $false }
        @{ Case = 'null'; Value = $null }
        @{ Case = 'a list of one number'; Value = @(500) }
        @{ Case = 'an empty list'; Value = @() }
        @{ Case = 'an empty dictionary'; Value = @{} }
        @{ Case = 'NaN'; Value = [double]::NaN }
        @{ Case = 'positive infinity'; Value = [double]::PositiveInfinity }
        @{ Case = 'negative infinity'; Value = [double]::NegativeInfinity }
        @{ Case = 'minus one'; Value = -1 }
        @{ Case = 'a little below zero'; Value = [double]-0.0001 }
        @{ Case = 'a decimal below zero'; Value = [decimal]-1 }
        @{ Case = 'one above the limit'; Value = [long]1000000000001 }
        @{ Case = 'a decimal a little above the limit'; Value = 1000000000000.001d }
        @{ Case = 'a double far above the decimal range'; Value = [double]1e300 }
        @{ Case = 'the largest unsigned number'; Value = [uint64]::MaxValue }
        @{ Case = 'a character'; Value = [char]'5' }
        @{ Case = 'a date'; Value = [datetime]::UtcNow }
        @{ Case = 'a time span'; Value = [timespan]::FromHours(1) }
    )
    $script:BadCloud = @(
        @{ Case = 'upper case'; Value = 'AZURE' }
        @{ Case = 'a capital'; Value = 'Azure' }
        @{ Case = 'a leading space'; Value = ' azure' }
        @{ Case = 'a trailing line feed'; Value = "azure`n" }
        @{ Case = 'a zero-width space'; Value = ('azure' + [char]0x200B) }
        @{ Case = 'a soft hyphen'; Value = ('azu' + [char]0x00AD + 're') }
        @{ Case = 'two clouds'; Value = 'azure,aws' }
        @{ Case = 'an empty word'; Value = '' }
        @{ Case = 'null'; Value = $null }
        @{ Case = 'a cloud that is not named'; Value = 'oracle' }
    )
    $script:BadDirection = @(
        @{ Case = 'a capital'; Value = 'Out' }
        @{ Case = 'upper case'; Value = 'OUT' }
        @{ Case = 'a trailing space'; Value = 'out ' }
        @{ Case = 'egress'; Value = 'egress' }
        @{ Case = 'an underscore for the hyphen'; Value = 'inter_region' }
        @{ Case = 'archive'; Value = 'archive' }
        @{ Case = 'an empty word'; Value = '' }
        @{ Case = 'null'; Value = $null }
        @{ Case = 'a zero-width space'; Value = ('out' + [char]0x200B) }
    )
    $script:BadRegion = @(
        @{ Case = 'a capital'; Value = 'WestUS' }
        @{ Case = 'a trailing space'; Value = 'westus ' }
        @{ Case = 'the display name'; Value = 'west us' }
        @{ Case = 'an empty word'; Value = '' }
        @{ Case = 'null'; Value = $null }
    )
    $script:BadFile = @(
        @{ Case = 'an empty file'; Text = '' }
        @{ Case = 'text that is not JSON'; Text = 'not json' }
        @{ Case = 'a list at the top'; Text = '[]' }
        @{ Case = 'no row'; Text = '{ "schemaVersion": "1.0", "currency": "USD", "rates": [] }' }
        @{ Case = 'rates that is an object and not a list'; Text = '{ "schemaVersion": "1.0", "currency": "USD", "rates": {} }' }
        @{ Case = 'a row that is a number and not an object'; Text = '{ "schemaVersion": "1.0", "currency": "USD", "rates": [5] }' }
        @{ Case = 'a member of the file that has another name (three members, one of them not the one that is read)'; Text = $script:RatesText.Replace('"currency": "USD"', '"coin": "USD"') }
        @{ Case = 'another schema version'; Text = $script:RatesText.Replace('"schemaVersion": "1.0"', '"schemaVersion": "1.1"') }
        @{ Case = 'another currency'; Text = $script:RatesText.Replace('"currency": "USD"', '"currency": "EUR"') }
        @{ Case = 'a member that the file does not have'; Text = $script:RatesText.Replace('"currency": "USD",', '"currency": "USD", "note": "x",') }
        @{ Case = 'a row with an extra member'; Text = $script:RatesText.Replace('"sourceUrl": "https://prices.azure.com/api/retail/prices" }', '"sourceUrl": "https://prices.azure.com/api/retail/prices", "extra": 1 }') }
        @{ Case = 'a member written twice'; Text = $script:RatesText.Replace('{ "region": "westus", "direction": "in"', '{ "region": "westus", "region": "westus", "direction": "in"') }
        @{ Case = 'a direction that is not known'; Text = $script:RatesText.Replace('"direction": "in"', '"direction": "sideways"') }
        @{ Case = 'a negative rate'; Text = $script:RatesText.Replace('"rateUsdPerGb": 0.087', '"rateUsdPerGb": -0.087') }
        @{ Case = 'a rate above 1000'; Text = $script:RatesText.Replace('"rateUsdPerGb": 0.087', '"rateUsdPerGb": 1000.01') }
        @{ Case = 'a rate written as text'; Text = $script:RatesText.Replace('"rateUsdPerGb": 0.087', '"rateUsdPerGb": "0.087"') }
        @{ Case = 'a date written another way'; Text = $script:RatesText.Replace('"asOf": "2026-11-10"', '"asOf": "10/11/2026"') }
        @{ Case = 'a date that does not exist'; Text = $script:RatesText.Replace('"asOf": "2026-11-10"', '"asOf": "2026-02-30"') }
        @{ Case = 'a source that is neither observed nor documented'; Text = $script:RatesText.Replace('"source": "documented"', '"source": "guessed"') }
        @{ Case = 'an address that is not https'; Text = $script:RatesText.Replace('"https://prices', '"http://prices') }
        @{ Case = 'an address with a query string'; Text = $script:RatesText.Replace('retail/prices"', 'retail/prices?x=1"') }
        @{ Case = 'a direction that does not start at 0 GB'; Text = $script:RatesText.Replace('"direction": "in", "tierMinimumGb": 0', '"direction": "in", "tierMinimumGb": 5') }
        @{ Case = 'a tier written twice'; Text = $script:RatesText.Replace('"tierMinimumGb": 100, "rateUsdPerGb": 0.087', '"tierMinimumGb": 0, "rateUsdPerGb": 0.087') }
        @{ Case = 'a region with a capital'; Text = $script:RatesText.Replace('"region": "westus"', '"region": "WestUS"') }
        @{ Case = 'a region that is a number'; Text = $script:RatesText.Replace('"region": "westus"', '"region": 5') }
        @{ Case = 'a trailing comma'; Text = [regex]::Replace($script:RatesText, '\}\s*\]\s*\}\s*$', '}, ] }') }
        @{ Case = 'a comment'; Text = ('// note' + [System.Environment]::NewLine + $script:RatesText) }
    )
    $script:BadCustomer = @(
        @{ Case = 'a rate that is missing'; Rate = @{ asOf = '2026-11-01'; source = 'Contoso' } }
        @{ Case = 'a negative rate'; Rate = @{ rateUsdPerGb = -0.01; asOf = '2026-11-01'; source = 'Contoso' } }
        @{ Case = 'a rate above 1000'; Rate = @{ rateUsdPerGb = 1000.01; asOf = '2026-11-01'; source = 'Contoso' } }
        @{ Case = 'a rate written as text'; Rate = @{ rateUsdPerGb = '0.09'; asOf = '2026-11-01'; source = 'Contoso' } }
        @{ Case = 'a rate that is a boolean'; Rate = @{ rateUsdPerGb = $true; asOf = '2026-11-01'; source = 'Contoso' } }
        @{ Case = 'a rate that is NaN'; Rate = @{ rateUsdPerGb = [double]::NaN; asOf = '2026-11-01'; source = 'Contoso' } }
        @{ Case = 'a rate that is infinite'; Rate = @{ rateUsdPerGb = [double]::PositiveInfinity; asOf = '2026-11-01'; source = 'Contoso' } }
        @{ Case = 'a date that is missing'; Rate = @{ rateUsdPerGb = 0.09; source = 'Contoso' } }
        @{ Case = 'a date with slashes'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026/11/01'; source = 'Contoso' } }
        @{ Case = 'a date with a time'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026-11-01T00:00:00'; source = 'Contoso' } }
        @{ Case = 'a date that does not exist'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026-02-30'; source = 'Contoso' } }
        @{ Case = 'a date two days ahead'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026-11-12'; source = 'Contoso' } }
        @{ Case = 'a date that is a number'; Rate = @{ rateUsdPerGb = 0.09; asOf = 20261101; source = 'Contoso' } }
        @{ Case = 'a source that is missing'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026-11-01' } }
        @{ Case = 'a source that is empty'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026-11-01'; source = '' } }
        @{ Case = 'a source of spaces'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026-11-01'; source = '   ' } }
        @{ Case = 'a source that is a number'; Rate = @{ rateUsdPerGb = 0.09; asOf = '2026-11-01'; source = 5 } }
        @{ Case = 'an empty dictionary'; Rate = @{} }
        @{ Case = 'a text'; Rate = 'Contoso rate card' }
        @{ Case = 'a number'; Rate = 0.09 }
        @{ Case = 'a list'; Rate = @(@{ rateUsdPerGb = 0.09; asOf = '2026-11-01'; source = 'Contoso' }) }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')

    # What the file loads, and the exit code and the culture it finds, are put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitCodeBefore = Get-ExitCodeState
    $script:CultureBefore = [System.Globalization.CultureInfo]::CurrentCulture
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive

    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'EgressCostModel.psm1'
    $script:RatesPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'connect' 'egress-rates.json'
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    $script:RatesFileText = [System.IO.File]::ReadAllText($script:RatesPath)
    $script:Rates = $script:RatesFileText | ConvertFrom-Json
    $script:RatesUrl = [string]$script:Rates.rates[0].sourceUrl
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop

    function Set-FixedDay {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Day)
        $fixed = [datetime]::ParseExact($Day, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        Mock -ModuleName EgressCostModel -CommandName Get-EgressUtcToday -MockWith ({ $fixed }.GetNewClosure())
    }

    function New-RatesFile {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($path, $Text, [System.Text.UTF8Encoding]::new($false))
        $path
    }

    function Get-Estimate {
        param([string]$Cloud = 'azure', [string]$Direction = 'out', [string]$Region = 'westus', [object]$DataGb = 500, [object]$CustomerRates = $null, [string]$RatesPath = $script:RatesPath)
        Get-ConnectEgressEstimate -SourceCloud $Cloud -Direction $Direction -Region $Region -DataGb $DataGb -CustomerRates $CustomerRates -RatesPath $RatesPath
    }

    function Get-ErrorOf {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script } catch { return $_ }
        $null
    }
}

AfterAll {
    [System.Globalization.CultureInfo]::CurrentCulture = $script:CultureBefore
    Restore-ExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -Root $script:RepoRoot
}

Describe 'EgressCostModel.psm1 as a module' {

    BeforeEach { Set-FixedDay -Day '2026-11-10' }

    It 'exports Get-ConnectEgressEstimate and Format-ConnectEgressLine and nothing else' {
        $module = Get-Module -Name EgressCostModel
        @($module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('Format-ConnectEgressLine', 'Get-ConnectEgressEstimate')
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'gives Get-ConnectEgressEstimate its public parameters in that order, and Format-ConnectEgressLine the one parameter Estimate' {
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        @((Get-Command Get-ConnectEgressEstimate).Parameters.Keys | Where-Object { $_ -notin $common }) | Should -Be @('SourceCloud', 'Direction', 'Region', 'DataGb', 'CustomerRates', 'RatesPath')
        @((Get-Command Format-ConnectEgressLine).Parameters.Keys | Where-Object { $_ -notin $common }) | Should -Be @('Estimate')
    }

    It 'reads one file and nothing else: no call to Azure, no REST call, no process and no write' {
        foreach ($forbidden in 'Invoke-ScanAz', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression', 'Set-Content', 'Out-File', 'Add-Content', 'WriteAllText', 'Remove-Item', 'Write-Host') {
            $script:ModuleText.Contains($forbidden) | Should -BeFalse -Because "the module text must not hold $forbidden"
        }
        $script:ModuleText | Should -Not -Match '(?m)^\s*&?\s*az\s'
    }

    It 'makes no call to az for any estimate, and writes nothing' {
        $mock = New-ConnectMock
        $before = (Get-FileHash -LiteralPath $script:RatesPath -Algorithm SHA256).Hash
        $null = Get-Estimate
        $null = Get-Estimate -Cloud aws
        $null = Get-Estimate -Direction archive-retrieval
        $mock.Calls.Count | Should -Be 0
        Assert-NoUnmatchedCall -Mock $mock
        (Get-FileHash -LiteralPath $script:RatesPath -Algorithm SHA256).Hash | Should -BeExactly $before
    }
}

Describe 'Get-ConnectEgressEstimate: the cases of the fixture' {

    BeforeEach { Set-FixedDay -Day '2026-11-10' }

    It '<Id>: <Title>' -ForEach $script:EgressCase {
        Set-FixedDay -Day $Today
        $arguments = @{ Cloud = $Request.sourceCloud; Direction = $Request.direction; Region = $Request.region; DataGb = $Request.dataGb }
        if ($Request.ContainsKey('customerRates')) { $arguments['CustomerRates'] = $Request.customerRates }
        $estimate = Get-Estimate @arguments

        $estimate.state | Should -BeExactly $Expected.state
        $estimate.confidence | Should -BeExactly $Expected.confidence
        foreach ($text in $Expected.assumptionContains) {
            @($estimate.assumptions | Where-Object { $_.Contains($text) }).Count | Should -BeGreaterThan 0 -Because "an assumption must say: $text"
        }
        if ($Expected.state -ceq 'unavailable') {
            $estimate.reason | Should -BeExactly $Expected.reason
            $estimate.estimatedUsd | Should -BeNullOrEmpty
            @($estimate.breakdown).Count | Should -Be 0
            $estimate.asOf | Should -BeNullOrEmpty
            $estimate.sourceUrl | Should -BeNullOrEmpty
            @($estimate.assumptions).Count | Should -Be 1
            return
        }
        $estimate.PSObject.Properties.Name | Should -Not -Contain 'reason'
        $estimate.estimatedUsd | Should -Be $Expected.estimatedUsd
        $estimate.asOf | Should -BeExactly $Expected.asOf
        $expectedUrl = if ($Expected.sourceUrl -ceq 'ratesFile') { $script:RatesUrl } else { $Expected.sourceUrl }
        $estimate.sourceUrl | Should -BeExactly $expectedUrl
        @($estimate.breakdown).Count | Should -Be @($Expected.breakdown).Count
        for ($index = 0; $index -lt @($Expected.breakdown).Count; $index++) {
            $estimate.breakdown[$index].tier | Should -BeExactly $Expected.breakdown[$index].tier
            $estimate.breakdown[$index].gb | Should -Be $Expected.breakdown[$index].gb
            $estimate.breakdown[$index].rateUsdPerGb | Should -Be $Expected.breakdown[$index].rateUsdPerGb
            $estimate.breakdown[$index].subtotalUsd | Should -Be $Expected.breakdown[$index].subtotalUsd
        }
    }

    It 'writes the estimate members in order, with reason for an unavailable estimate only' {
        $estimated = Get-Estimate
        ($estimated.PSObject.Properties.Name -join ',') | Should -BeExactly 'state,estimatedUsd,breakdown,assumptions,asOf,sourceUrl,confidence'
        ($estimated.breakdown[1].PSObject.Properties.Name -join ',') | Should -BeExactly 'tier,gb,rateUsdPerGb,subtotalUsd'
        $estimated.estimatedUsd | Should -BeOfType [double]
        $missing = Get-Estimate -Cloud aws
        ($missing.PSObject.Properties.Name -join ',') | Should -BeExactly 'state,reason,estimatedUsd,breakdown,assumptions,asOf,sourceUrl,confidence'
        $missing.estimatedUsd | Should -BeNullOrEmpty
        $missing.PSObject.Properties['estimatedUsd'] | Should -Not -BeNullOrEmpty
    }

    It 'uses the documented rates 0.087 and 0.083 and not the rounded 0.09 and 0.08' {
        $rates = @((Get-Estimate -DataGb 20000).breakdown | ForEach-Object { $_.rateUsdPerGb })
        $rates | Should -Be @(0, 0.087, 0.083)
    }

    It 'estimates <Gb> GB outbound as USD <Usd> in <Entries> tier(s)' -ForEach $script:TierRow {
        $estimate = Get-Estimate -DataGb $Gb
        $estimate.state | Should -BeExactly 'estimated'
        $estimate.estimatedUsd | Should -Be $Usd
        @($estimate.breakdown).Count | Should -Be $Entries
        $sum = [decimal]0
        foreach ($entry in $estimate.breakdown) { $sum += [decimal]$entry.subtotalUsd }
        [double]$sum | Should -Be $estimate.estimatedUsd
        $covered = [decimal]0
        foreach ($entry in $estimate.breakdown) { $covered += [decimal]$entry.gb }
        if ($Entries -gt 0) { [double]$covered | Should -Be ([double]$Gb) }
    }

    It 'applies the free allowance once per estimate: two estimates of half the volume cost less than one estimate of the whole volume' {
        $one = (Get-Estimate -DataGb 1000).estimatedUsd
        $two = (Get-Estimate -DataGb 500).estimatedUsd * 2
        $two | Should -BeLessThan $one
        $one | Should -Be 78.3
    }

    It 'accepts a volume of the type <Kind>' -ForEach $script:NumberKind {
        (Get-Estimate -DataGb $Value).estimatedUsd | Should -Be $Usd
    }

    It 'raises ConnectConfigError for a volume that is <Case>, with a fixed message' -ForEach $script:BadVolume {
        $failure = Get-ErrorOf { Get-ConnectEgressEstimate -SourceCloud azure -Direction out -Region westus -DataGb $Value -RatesPath $script:RatesPath }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $failure.Exception.Message | Should -BeExactly 'DataGb must be a number from 0 to 1000000000000 (a numeric text, a boolean, a list and a missing value are not numbers).'
    }

    It 'does not repeat a volume that is a secret in the error' {
        $canary = New-ConnectCanary -Kind jwt
        $failure = Get-ErrorOf { Get-ConnectEgressEstimate -SourceCloud azure -Direction out -Region westus -DataGb $canary }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        ($failure | Out-String) | Should -Not -Match ([regex]::Match($canary, '[0-9a-f]{20,}').Value)
    }

    It 'gives an unavailable estimate for a source cloud that is <Case>, and does not throw' -ForEach $script:BadCloud {
        $estimate = Get-Estimate -Cloud $Value
        $estimate.state | Should -BeExactly 'unavailable'
        $estimate.reason | Should -BeExactly 'rate-missing'
        $estimate.estimatedUsd | Should -BeNullOrEmpty
        $estimate.assumptions[0] | Should -BeLike 'The source cloud or the direction is not one that this estimate knows*'
    }

    It 'gives an unavailable estimate for a direction that is <Case>, and does not throw' -ForEach $script:BadDirection {
        $estimate = Get-Estimate -Direction $Value
        $estimate.state | Should -BeExactly 'unavailable'
        $estimate.reason | Should -BeExactly 'rate-missing'
        $estimate.assumptions[0] | Should -BeLike 'The source cloud or the direction is not one that this estimate knows*'
    }

    It 'gives an unavailable estimate for a region that is <Case>, and does not throw' -ForEach $script:BadRegion {
        $estimate = Get-Estimate -Region $Value
        $estimate.state | Should -BeExactly 'unavailable'
        $estimate.reason | Should -BeExactly 'rate-missing'
        $estimate.assumptions[0] | Should -BeExactly 'No rate is held for this region and direction.'
    }

    It 'gives an unavailable estimate for a cloud other than azure and every direction when no customer rate is given' {
        foreach ($cloud in 'aws', 'gcp', 'internet') {
            foreach ($direction in 'in', 'out', 'inter-region', 'inter-az', 'archive-retrieval') {
                $estimate = Get-Estimate -Cloud $cloud -Direction $direction
                $estimate.state | Should -BeExactly 'unavailable'
                $estimate.estimatedUsd | Should -BeNullOrEmpty
                $estimate.confidence | Should -BeExactly 'none'
            }
        }
    }

    It 'gives an unavailable estimate and not a throw when the rates file is <Case>' -ForEach $script:BadFile {
        $estimate = Get-Estimate -RatesPath (New-RatesFile -Text $Text)
        $estimate.state | Should -BeExactly 'unavailable'
        $estimate.reason | Should -BeExactly 'rate-missing'
        $estimate.assumptions[0] | Should -BeExactly 'The rates file is missing or is not usable, so no rate is known.'
    }

    It 'gives an unavailable estimate when the rates file is missing, is a folder, is too large, is not UTF-8 or has no path, and accepts a file of exactly 262144 bytes' {
        (Get-Estimate -RatesPath (Join-Path $TestDrive 'missing.json')).state | Should -BeExactly 'unavailable'
        (Get-Estimate -RatesPath $TestDrive).state | Should -BeExactly 'unavailable'
        (Get-Estimate -RatesPath '').state | Should -BeExactly 'unavailable'
        $limit = New-RatesFile -Text ($script:RatesFileText + (' ' * (262144 - $script:RatesFileText.Length)))
        (Get-Item -LiteralPath $limit).Length | Should -Be 262144
        (Get-Estimate -RatesPath $limit).state | Should -BeExactly 'estimated'
        $over = New-RatesFile -Text ($script:RatesFileText + (' ' * (262145 - $script:RatesFileText.Length)))
        (Get-Estimate -RatesPath $over).state | Should -BeExactly 'unavailable'
        $invalid = Join-Path $TestDrive 'invalid.json'
        [System.IO.File]::WriteAllBytes($invalid, [byte[]]([System.Text.UTF8Encoding]::new($false).GetBytes($script:RatesFileText) + [byte[]](0xC3, 0x28)))
        (Get-Estimate -RatesPath $invalid).state | Should -BeExactly 'unavailable'
    }

    It 'reads the rates file that ships with the repository when no path is given' {
        $shipped = Get-ConnectEgressEstimate -SourceCloud azure -Direction out -Region westus -DataGb 500
        $shipped.state | Should -BeExactly 'estimated'
        $shipped.estimatedUsd | Should -Be 34.8
    }

    It 'reads the rates file again on every call' {
        $path = New-RatesFile -Text $script:RatesFileText
        (Get-Estimate -RatesPath $path).state | Should -BeExactly 'estimated'
        [System.IO.File]::WriteAllText($path, 'not json')
        (Get-Estimate -RatesPath $path).state | Should -BeExactly 'unavailable'
    }

    It 'accepts a BOM in the rates file' {
        $path = Join-Path $TestDrive 'bom.json'
        [System.IO.File]::WriteAllText($path, $script:RatesFileText, [System.Text.UTF8Encoding]::new($true))
        (Get-Estimate -RatesPath $path).estimatedUsd | Should -Be 34.8
    }

    It 'gives an unavailable estimate for a direction that the file does not hold, and never a guess from another row' {
        $path = New-RatesFile -Text ([regex]::Replace($script:RatesFileText, '\s*\{ "region": "westus", "direction": "inter-region"[^\r\n]*\},?', ''))
        $missing = Get-Estimate -Direction inter-region -RatesPath $path
        $missing.state | Should -BeExactly 'unavailable'
        $missing.assumptions[0] | Should -BeExactly 'No rate is held for this region and direction.'
        (Get-Estimate -Direction out -RatesPath $path).estimatedUsd | Should -Be 34.8
    }
}

Describe 'Get-ConnectEgressEstimate: a rate that the customer supplies' {

    BeforeEach { Set-FixedDay -Day '2026-11-10' }

    It 'multiplies the volume by the rate for any cloud and any direction, with medium confidence' {
        foreach ($cloud in 'azure', 'aws', 'gcp', 'internet') {
            foreach ($direction in 'in', 'out', 'inter-region', 'inter-az', 'archive-retrieval') {
                $estimate = Get-Estimate -Cloud $cloud -Direction $direction -Region 'anyregion' -DataGb 200 -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = 'Contoso rate card' }
                $estimate.state | Should -BeExactly 'estimated'
                $estimate.estimatedUsd | Should -Be 10
                $estimate.confidence | Should -BeExactly 'medium'
                @($estimate.breakdown).Count | Should -Be 1
            }
        }
    }

    It 'replaces the rate of the file, and does not apply the free allowance to its own rate' {
        $estimate = Get-Estimate -DataGb 500 -CustomerRates @{ rateUsdPerGb = 0.1; asOf = '2026-11-01'; source = 'Contoso rate card' }
        $estimate.estimatedUsd | Should -Be 50
        $estimate.assumptions | Should -Not -Contain 'The first 100 GB per month are free, and the allowance is applied once per estimate.'
    }

    It 'reads the rate from a custom object as well as from a dictionary' {
        $estimate = Get-Estimate -Cloud aws -DataGb 200 -CustomerRates ([pscustomobject]@{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = 'Contoso' })
        $estimate.estimatedUsd | Should -Be 10
    }

    It 'reads a date that PowerShell made of a JSON timestamp, by its UTC date' {
        $utc = [datetime]::new(2026, 11, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        foreach ($stamp in $utc, $utc.ToLocalTime(), [datetime]::new(2026, 11, 1)) {
            $estimate = Get-Estimate -Cloud aws -DataGb 200 -CustomerRates @{ rateUsdPerGb = 0.05; asOf = $stamp; source = 'Contoso' }
            $estimate.asOf | Should -BeExactly '2026-11-01'
        }
    }

    It 'accepts a rate of 0 and a rate of 1000, and a volume of 0' {
        (Get-Estimate -Cloud aws -DataGb 200 -CustomerRates @{ rateUsdPerGb = 0; asOf = '2026-11-01'; source = 'Contoso' }).estimatedUsd | Should -Be 0
        (Get-Estimate -Cloud aws -DataGb 2 -CustomerRates @{ rateUsdPerGb = 1000; asOf = '2026-11-01'; source = 'Contoso' }).estimatedUsd | Should -Be 2000
        $empty = Get-Estimate -Cloud aws -DataGb 0 -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = 'Contoso' }
        $empty.estimatedUsd | Should -Be 0
        @($empty.breakdown).Count | Should -Be 0
    }

    It 'accepts a date of today and of tomorrow, and refuses the day after' {
        foreach ($day in '2026-11-10', '2026-11-11') {
            (Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = $day; source = 'Contoso' }).state | Should -BeExactly 'estimated'
        }
        (Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-12'; source = 'Contoso' }).state | Should -BeExactly 'unavailable'
    }

    It 'gives an unavailable estimate, and not the rate of the file, for a customer rate that is <Case>' -ForEach $script:BadCustomer {
        foreach ($cloud in 'azure', 'aws') {
            $estimate = Get-Estimate -Cloud $cloud -CustomerRates $Rate
            $estimate.state | Should -BeExactly 'unavailable'
            $estimate.reason | Should -BeExactly 'rate-missing'
            $estimate.estimatedUsd | Should -BeNullOrEmpty
            $estimate.assumptions[0] | Should -BeLike 'The customer rate is not usable*'
        }
    }

    It 'calls a rate stale after 180 days and not before: day 180 is not stale, day 181 is' {
        $today = [datetime]::new(2026, 11, 10)
        $edge = Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = $today.AddDays(-180).ToString('yyyy-MM-dd'); source = 'Contoso' }
        $edge.confidence | Should -BeExactly 'medium'
        @($edge.assumptions | Where-Object { $_.StartsWith('stale-rate:') }).Count | Should -Be 0
        $over = Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = $today.AddDays(-181).ToString('yyyy-MM-dd'); source = 'Contoso' }
        $over.confidence | Should -BeExactly 'low'
        @($over.assumptions | Where-Object { $_.StartsWith('stale-rate:') }).Count | Should -Be 1
        $over.estimatedUsd | Should -Be 25 -Because 'a stale rate is still used (500 GB at 0.05)'
    }

    It 'calls the rates of the file stale on the same rule, and a stale rate wins over a file or a customer rate' {
        Set-FixedDay -Day '2027-05-09'
        (Get-Estimate).confidence | Should -BeExactly 'high'
        Set-FixedDay -Day '2027-05-10'
        (Get-Estimate).confidence | Should -BeExactly 'low'
    }

    It 'takes the oldest date of the rows that it used, and the address of each row once' {
        $estimate = Get-Estimate -DataGb 60000
        $estimate.asOf | Should -BeExactly '2026-11-10'
        $estimate.sourceUrl | Should -BeExactly $script:RatesUrl
        $older = $script:RatesFileText.Replace('"rateUsdPerGb": 0.083, "source": "documented", "asOf": "2026-11-10", "sourceUrl": "https://prices.azure.com/api/retail/prices"', '"rateUsdPerGb": 0.083, "source": "documented", "asOf": "2026-08-01", "sourceUrl": "https://prices.example.invalid/other"')
        $path = New-RatesFile -Text $older
        (Get-Estimate -DataGb 500 -RatesPath $path).asOf | Should -BeExactly '2026-11-10' -Because 'the tier of 0.083 is not reached by 500 GB'
        $reached = Get-Estimate -DataGb 20000 -RatesPath $path
        $reached.asOf | Should -BeExactly '2026-08-01'
        $reached.sourceUrl | Should -BeExactly ('https://prices.azure.com/api/retail/prices, https://prices.example.invalid/other')
    }

    It 'keeps the source text of the customer short and clean: no control character, no secret, at most 200 characters' {
        $canary = New-ConnectCanary -Kind sas
        $source = ('Contoso' + "`r`n" + [char]0x200B + 'rate card ' + $canary + ' ' + ('ab ' * 150))
        $estimate = Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = $source }
        $estimate.sourceUrl.Length | Should -Be 200
        $estimate.sourceUrl | Should -Not -Match '[\p{C}]'
        $estimate.sourceUrl | Should -Not -Match ([regex]::Match($canary, '[0-9a-f]{20,}').Value)
        $estimate.sourceUrl | Should -BeLike 'Contosorate card *'
        $atLimit = Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = (('ab ' * 67).Substring(0, 200)) }
        $atLimit.sourceUrl.Length | Should -Be 200
        $under = Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = (('ab ' * 67).Substring(0, 199)) }
        $under.sourceUrl.Length | Should -Be 199
    }
}

Describe 'Get-ConnectEgressEstimate: the answer is the same in any culture' {

    BeforeEach { Set-FixedDay -Day '2026-11-10' }

    It 'gives the same estimate and the same line under <Culture>' -ForEach @(@{ Culture = 'de-DE' }, @{ Culture = 'tr-TR' }, @{ Culture = 'ar-SA' }, @{ Culture = 'fr-FR' }) {
        $reference = Get-Estimate -DataGb 60000
        $referenceLine = Format-ConnectEgressLine -Estimate $reference
        [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
        try {
            $estimate = Get-Estimate -DataGb 60000
            $line = Format-ConnectEgressLine -Estimate $estimate
            (Get-Estimate -Cloud aws -DataGb 100.5 -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = 'Contoso' }).estimatedUsd | Should -Be 5.025
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $script:CultureBefore }
        ($estimate | ConvertTo-Json -Depth 5) | Should -BeExactly ($reference | ConvertTo-Json -Depth 5)
        $line | Should -BeExactly $referenceLine
        $line | Should -BeExactly 'Estimated egress: USD 4899.475 for 60000 GB (source: https://prices.azure.com/api/retail/prices, as of 2026-11-10, confidence high).'
    }
}

Describe 'Format-ConnectEgressLine' {

    BeforeEach { Set-FixedDay -Day '2026-11-10' }

    It 'writes one line with the amount, the volume, the source, the date and the confidence' {
        Format-ConnectEgressLine -Estimate (Get-Estimate) | Should -BeExactly "Estimated egress: USD 34.80 for 500 GB (source: $script:RatesUrl, as of 2026-11-10, confidence high)."
        Format-ConnectEgressLine -Estimate (Get-Estimate -DataGb 0) | Should -BeExactly "Estimated egress: USD 0.00 for 0 GB (source: $script:RatesUrl, as of 2026-11-10, confidence high)."
        Format-ConnectEgressLine -Estimate (Get-Estimate -DataGb 100.5) | Should -BeExactly "Estimated egress: USD 0.0435 for 100.5 GB (source: $script:RatesUrl, as of 2026-11-10, confidence high)."
        Format-ConnectEgressLine -Estimate (Get-Estimate -Cloud aws -DataGb 1000 -CustomerRates @{ rateUsdPerGb = 0.09; asOf = '2026-11-01'; source = 'Contoso rate card Q4' }) | Should -BeExactly 'Estimated egress: USD 90.00 for 1000 GB (source: Contoso rate card Q4, as of 2026-11-01, confidence medium).'
    }

    It 'says that no estimate exists for an unavailable estimate, names the reason, and gives no amount' {
        $line = Format-ConnectEgressLine -Estimate (Get-Estimate -Cloud aws)
        $line | Should -BeExactly 'No egress estimate exists (reason rate-missing): the rate that the estimate needs is missing, so no amount is given.'
        $line | Should -Not -Match 'USD'
        $line | Should -Not -Match '\d'
    }

    It 'gives the same line for the estimate after a round trip through JSON, where a timestamp becomes a date' {
        $estimate = Get-Estimate
        $round = $estimate | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        Format-ConnectEgressLine -Estimate $round | Should -BeExactly (Format-ConnectEgressLine -Estimate $estimate)
        $round.asOf = [datetime]::new(2026, 11, 10, 0, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime()
        Format-ConnectEgressLine -Estimate $round | Should -BeExactly (Format-ConnectEgressLine -Estimate $estimate)
        $dictionary = $estimate | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable
        Format-ConnectEgressLine -Estimate $dictionary | Should -BeExactly (Format-ConnectEgressLine -Estimate $estimate)
    }

    It 'keeps the line to one line, without a control character or a secret, and at most 300 characters of source' {
        $canary = New-ConnectCanary -Kind jwt
        $estimate = Get-Estimate -Cloud aws -CustomerRates @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = 'x' }
        $estimate.sourceUrl = "Contoso`r`n$([char]0x200B)line two $canary " + ('z' * 400)
        $line = Format-ConnectEgressLine -Estimate $estimate
        $line | Should -Not -Match '[\p{C}]'
        $line | Should -Not -Match ([regex]::Match($canary, '[0-9a-f]{20,}').Value)
        $line.Length | Should -BeLessThan 450
    }

    It 'raises ConnectConfigError, with a fixed message, for an estimate that is <Case>' -ForEach @(
        @{ Case = 'null'; Base = 'direct'; Value = '{null}' }
        @{ Case = 'a text'; Base = 'direct'; Value = 'estimated' }
        @{ Case = 'a number'; Base = 'direct'; Value = 42 }
        @{ Case = 'an empty dictionary'; Base = 'direct'; Value = @{} }
        @{ Case = 'without a state'; Base = 'estimated'; Name = 'state'; Remove = $true }
        @{ Case = 'of the state Estimated with a capital'; Base = 'estimated'; Name = 'state'; Value = 'Estimated' }
        @{ Case = 'of another state'; Base = 'estimated'; Name = 'state'; Value = 'partial' }
        @{ Case = 'unavailable for a reason that is not rate-missing'; Base = 'unavailable'; Name = 'reason'; Value = 'timeout' }
        @{ Case = 'unavailable without a reason'; Base = 'unavailable'; Name = 'reason'; Remove = $true }
        @{ Case = 'estimated with a negative amount'; Base = 'estimated'; Name = 'estimatedUsd'; Value = -1 }
        @{ Case = 'estimated with an amount that is a text'; Base = 'estimated'; Name = 'estimatedUsd'; Value = '34.8' }
        @{ Case = 'estimated with an amount of null'; Base = 'estimated'; Name = 'estimatedUsd'; Value = '{null}' }
        @{ Case = 'estimated without a breakdown'; Base = 'estimated'; Name = 'breakdown'; Remove = $true }
        @{ Case = 'estimated with a breakdown that is a text'; Base = 'estimated'; Name = 'breakdown'; Value = 'none' }
        @{ Case = 'estimated with a tier without a volume'; Base = 'estimated'; Name = 'breakdown'; Value = @([pscustomobject]@{ tier = 'x' }) }
        @{ Case = 'estimated with a tier of a negative volume'; Base = 'estimated'; Name = 'breakdown'; Value = @([pscustomobject]@{ tier = 'x'; gb = -5 }) }
        @{ Case = 'estimated with a date that is not a date'; Base = 'estimated'; Name = 'asOf'; Value = '10/11/2026' }
        @{ Case = 'estimated without a date'; Base = 'estimated'; Name = 'asOf'; Value = '{null}' }
        @{ Case = 'estimated with an empty source'; Base = 'estimated'; Name = 'sourceUrl'; Value = '' }
        @{ Case = 'estimated with a source of spaces'; Base = 'estimated'; Name = 'sourceUrl'; Value = '   ' }
        @{ Case = 'estimated with a source that is a number'; Base = 'estimated'; Name = 'sourceUrl'; Value = 5 }
        @{ Case = 'estimated with the confidence none'; Base = 'estimated'; Name = 'confidence'; Value = 'none' }
        @{ Case = 'estimated with the confidence High with a capital'; Base = 'estimated'; Name = 'confidence'; Value = 'High' }
        @{ Case = 'estimated without a confidence'; Base = 'estimated'; Name = 'confidence'; Remove = $true }
    ) {
        $given = $null
        if (Test-Path -Path 'variable:Value') { $given = if ($Value -is [string] -and $Value -ceq '{null}') { $null } else { $Value } }
        $estimate = switch ($Base) {
            'direct' { $given }
            'unavailable' { Get-Estimate -Cloud aws }
            default { Get-Estimate }
        }
        if ($Base -cne 'direct') {
            if ((Test-Path -Path 'variable:Remove') -and $Remove) { $estimate.PSObject.Properties.Remove($Name) } else { $estimate.$Name = $given }
        }
        $failure = Get-ErrorOf { Format-ConnectEgressLine -Estimate $estimate }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $failure.Exception.Message | Should -BeExactly 'The estimate is not one that Get-ConnectEgressEstimate returns: it needs a state of estimated or unavailable, with the members of that state.'
    }
}

Describe 'egress-rates.json' {

    BeforeAll {
        $script:ExpectedRateRow = @(
            @{ Direction = 'in'; Min = 0; Rate = 0 }
            @{ Direction = 'out'; Min = 0; Rate = 0 }
            @{ Direction = 'out'; Min = 100; Rate = 0.087 }
            @{ Direction = 'out'; Min = 10335; Rate = 0.083 }
            @{ Direction = 'out'; Min = 51295; Rate = 0.07 }
            @{ Direction = 'out'; Min = 153695; Rate = 0.05 }
            @{ Direction = 'out'; Min = 512095; Rate = 0.05 }
            @{ Direction = 'inter-region'; Min = 0; Rate = 0.02 }
            @{ Direction = 'inter-az'; Min = 0; Rate = 0.01 }
        )
    }

    It 'holds exactly the members of the schema: schemaVersion 1.0, USD and nine rows' {
        ($script:Rates.PSObject.Properties.Name -join ',') | Should -BeExactly 'schemaVersion,currency,rates'
        $script:Rates.schemaVersion | Should -BeExactly '1.0'
        $script:Rates.currency | Should -BeExactly 'USD'
        @($script:Rates.rates).Count | Should -Be 9
        foreach ($row in $script:Rates.rates) { ($row.PSObject.Properties.Name -join ',') | Should -BeExactly 'region,direction,tierMinimumGb,rateUsdPerGb,source,asOf,sourceUrl' }
    }

    It 'holds only the nine documented westus rows, in the documented order and with exact values' {
        @($script:Rates.rates | ForEach-Object { $_.region } | Sort-Object -Unique) | Should -Be @('westus')
        @($script:Rates.rates | ForEach-Object { $_.source } | Sort-Object -Unique) | Should -Be @('documented')
        @($script:Rates.rates | ForEach-Object { $_.asOf } | Sort-Object -Unique) | Should -Be @('2026-11-10')
        @($script:Rates.rates | ForEach-Object { $_.sourceUrl } | Sort-Object -Unique) | Should -Be @('https://prices.azure.com/api/retail/prices')
        for ($index = 0; $index -lt $script:ExpectedRateRow.Count; $index++) {
            $actual = $script:Rates.rates[$index]
            $expected = $script:ExpectedRateRow[$index]
            $actual.direction | Should -BeExactly $expected.Direction
            $actual.tierMinimumGb | Should -Be $expected.Min
            $actual.rateUsdPerGb | Should -Be $expected.Rate
        }
        $script:RatesFileText | Should -Not -Match '(?i)observed|aws|amazon|gcp|google|archive'
    }
    It 'keeps the tiers of each direction in order, one tier once, starting at 0 GB' {
        foreach ($group in @($script:Rates.rates | Group-Object -Property direction)) {
            $minimum = @($group.Group | ForEach-Object { [decimal]$_.tierMinimumGb })
            $minimum[0] | Should -Be 0
            @($minimum | Sort-Object -Unique).Count | Should -Be $minimum.Count
            ($minimum -join ',') | Should -BeExactly ((@($minimum | Sort-Object)) -join ',')
        }
    }

    It 'holds no rate that is a rounded form (0.09 or 0.08) of a documented one' {
        @($script:Rates.rates | Where-Object { $_.rateUsdPerGb -eq 0.09 -or $_.rateUsdPerGb -eq 0.08 }).Count | Should -Be 0
    }
}

Describe 'egress-cost-model.ps1 as a script (the descriptor, the mapping and a child process)' {

    BeforeAll {
        Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1') -ErrorAction Stop
        $script:StageDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect'
        $script:ScriptPath = Join-Path $script:StageDir 'egress-cost-model.ps1'
        $script:DriverPath = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'ingest' 'Invoke-StageDriver.ps1'

        function Get-Answer {
            # The entry of the child run for one key: { Exit, Run (calls, nonGet, result, error), Text }.
            param([Parameter(Mandatory)][string]$Key)
            [pscustomobject]@{ Exit = $script:ChildExit; Run = $script:Report[$Key]; Text = ($script:Report[$Key] | ConvertTo-Json -Depth 20) }
        }

        # All the cases run in ONE child pwsh (starting it and loading the orchestrator takes seconds): the script as the orchestrator calls it.
        $script:ScriptCase = @(
            @{ key = 'pre-default'; option = @{ dataGb = 500 }; preflight = $true }
            @{ key = 'pre-novolume'; option = @{}; preflight = $true }
            @{ key = 'pre-aws'; option = @{ dataGb = 500; sourceCloud = 'aws' }; preflight = $true }
            @{ key = 'pre-aws-customer'; option = @{ dataGb = 500; sourceCloud = 'aws'; customerRates = @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = 'Contoso' } }; preflight = $true }
            @{ key = 'pre-badtier'; option = @{ dataGb = 500; tier = 'cold' }; preflight = $true }
            @{ key = 'run-azure'; option = @{ dataGb = 500 } }
            @{ key = 'run-customer'; option = @{ dataGb = 1000; sourceCloud = 'aws'; customerRates = @{ rateUsdPerGb = 0.09; asOf = '2026-11-01'; source = 'Contoso rate card' } } }
            @{ key = 'un-aws'; option = @{ dataGb = 500; sourceCloud = 'aws' } }
            @{ key = 'un-archive'; option = @{ dataGb = 500; tier = 'archive' } }
            @{ key = 'un-region'; option = @{ dataGb = 500 }; region = 'westeurope' }
            @{ key = 'un-badcustomer'; option = @{ dataGb = 500; customerRates = @{ rateUsdPerGb = -1; asOf = '2026-11-01'; source = 'x' } } }
            @{ key = 'cfg-missing'; option = @{} }
            @{ key = 'cfg-null'; option = @{ dataGb = $null } }
            @{ key = 'cfg-negative'; option = @{ dataGb = -5 } }
            @{ key = 'cfg-text'; option = @{ dataGb = '500' } }
            @{ key = 'cfg-above'; option = @{ dataGb = 1000000000001 } }
        )
        $casesPath = Join-Path $TestDrive 'cases.json'
        $routesCase = foreach ($case in $script:ScriptCase) { $case['script'] = $script:ScriptPath; [pscustomobject]$case }
        [System.IO.File]::WriteAllText($casesPath, ($routesCase | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
        $arguments = @('-NoProfile', '-NonInteractive', '-File', $script:DriverPath, '-RepoRoot', $script:RepoRoot, '-WorkDir', $TestDrive, '-CasesPath', $casesPath)
        $text = @(& (Get-Process -Id $PID).Path @arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $script:ChildExit = $LASTEXITCODE
        $parsed = @($text | ConvertFrom-Json)
        $script:Report = @{}
        for ($index = 0; $index -lt $script:ScriptCase.Count; $index++) { $script:Report[$script:ScriptCase[$index].key] = $parsed[$index] }
    }

    It 'answers -Preflight with the rows customer-config and rate-missing, from the options and the rates file alone, and makes no call' -ForEach @(
        @{ Case = 'a volume and the defaults'; Key = 'pre-default'; Config = $true; Rate = $true }
        @{ Case = 'no volume'; Key = 'pre-novolume'; Config = $false; Rate = $true }
        @{ Case = 'another cloud with no customer rate'; Key = 'pre-aws'; Config = $true; Rate = $false }
        @{ Case = 'another cloud with a customer rate'; Key = 'pre-aws-customer'; Config = $true; Rate = $true }
        @{ Case = 'a tier that is not known'; Key = 'pre-badtier'; Config = $false; Rate = $true }
    ) {
        $answer = Get-Answer -Key $Key
        $answer.Exit | Should -Be 0
        $answer.Run.calls | Should -Be 0
        $rows = @($answer.Run.result)
        ($rows.id -join ',') | Should -BeExactly 'customer-config,rate-missing'
        $rows[0].ok | Should -Be $Config
        $rows[1].ok | Should -Be $Rate
        foreach ($row in $rows) { $row.kind | Should -Be 'customer-config'; $row.message | Should -Not -BeNullOrEmpty }
        if (-not $Config) { $rows[0].remediation | Should -Not -BeNullOrEmpty }
    }

    It 'returns one native result for an estimated case: complete, cost.estimatedUsd, the volume in GB and one info finding that carries the report line, and no score' {
        $answer = Get-Answer -Key 'run-azure'
        $answer.Exit | Should -Be 0
        $answer.Run.calls | Should -Be 0
        @($answer.Run.result).Count | Should -Be 1
        $result = $answer.Run.result[0]
        $result.schemaVersion | Should -Be '2.0'
        $result.stage | Should -BeExactly 'protect'
        $result.module.id | Should -BeExactly 'egress-cost-model'
        $result.module.class | Should -BeExactly 'cost-reporter'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.cost.estimatedUsd | Should -Be 34.8
        $result.cost.meteredUnits | Should -Be 500
        $result.cost.unit | Should -BeExactly 'GB'
        @($result.findings).Count | Should -Be 1
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].category | Should -BeExactly 'recovery'
        $result.findings[0].title | Should -BeExactly (Format-ConnectEgressLine -Estimate (Get-ConnectEgressEstimate -SourceCloud azure -Direction out -Region westus -DataGb 500))
        foreach ($name in 'scores', 'score', 'dimensionScores', 'verdict') { $result.PSObject.Properties.Name | Should -Not -Contain $name }
    }

    It 'maps a customer rate: complete, with the amount of that rate and its source in the report line' {
        $answer = Get-Answer -Key 'run-customer'
        $answer.Run.result[0].coverage.state | Should -BeExactly 'complete'
        $answer.Run.result[0].cost.estimatedUsd | Should -Be 90
        $answer.Run.result[0].findings[0].title | Should -BeLike '*source: Contoso rate card, as of 2026-11-01*'
    }

    It 'maps an unavailable estimate to unavailable(rate-missing) with a cost that has no estimatedUsd key, one info finding that says no estimate exists, and no amount: <Case>' -ForEach @(
        @{ Case = 'another cloud without rates'; Key = 'un-aws' }
        @{ Case = 'the archive tier, whose retrieval rate is not in the file'; Key = 'un-archive' }
        @{ Case = 'a region that the file does not hold'; Key = 'un-region' }
        @{ Case = 'a customer rate that is not usable'; Key = 'un-badcustomer' }
    ) {
        $answer = Get-Answer -Key $Key
        $answer.Exit | Should -Be 0
        $result = $answer.Run.result[0]
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'rate-missing'
        $result.cost.PSObject.Properties.Name | Should -Not -Contain 'estimatedUsd'
        $result.cost.meteredUnits | Should -Be 500
        @($result.findings).Count | Should -Be 1
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].title | Should -BeExactly 'No egress estimate exists (reason rate-missing): the rate that the estimate needs is missing, so no amount is given.'
        $answer.Text | Should -Not -Match '"estimatedUsd"'
    }

    It 'gives unavailable(customer-config) and no cost for a volume that is <Case>' -ForEach @(
        @{ Case = 'missing'; Key = 'cfg-missing' }
        @{ Case = 'null'; Key = 'cfg-null' }
        @{ Case = 'negative'; Key = 'cfg-negative' }
        @{ Case = 'a text'; Key = 'cfg-text' }
        @{ Case = 'above the limit'; Key = 'cfg-above' }
    ) {
        $answer = Get-Answer -Key $Key
        $answer.Exit | Should -Be 0
        $result = $answer.Run.result[0]
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $result.PSObject.Properties.Name | Should -Not -Contain 'cost'
    }

    It 'maps by the pure function: both estimates estimated give complete, the sum and two findings; one unavailable gives unavailable with no amount' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
        foreach ($node in $tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { . ([scriptblock]::Create($node.Extent.Text)) }
        $standard = Get-ConnectEgressEstimate -SourceCloud azure -Direction out -Region westus -DataGb 500
        $archive = [pscustomobject][ordered]@{ state = 'estimated'; estimatedUsd = 10.5; breakdown = @([pscustomobject]@{ tier = 'archive'; gb = 500; rateUsdPerGb = 0.021; subtotalUsd = 10.5 }); assumptions = @(); asOf = '2026-11-10'; sourceUrl = $script:RatesUrl; confidence = 'high' }
        $started = [datetime]::UtcNow.AddSeconds(-1)
        $both = ConvertTo-EgressModelResult -Stage protect -Started $started -Estimate $standard -Archive $archive -DataGb 500
        $both.coverage.state | Should -BeExactly 'complete'
        $both.cost.estimatedUsd | Should -Be 45.3
        @($both.findings | ForEach-Object { $_.id }) | Should -Be @('egress-estimate', 'egress-archive-estimate')
        $none = Get-ConnectEgressEstimate -SourceCloud azure -Direction archive-retrieval -Region westus -DataGb 500
        $mixed = ConvertTo-EgressModelResult -Stage protect -Started $started -Estimate $standard -Archive $none -DataGb 500
        $mixed.coverage.state | Should -BeExactly 'unavailable'
        $mixed.cost.PSObject.Properties.Name | Should -Not -Contain 'estimatedUsd'
        @($mixed.findings).Count | Should -Be 1
        $single = ConvertTo-EgressModelResult -Stage protect -Started $started -Estimate $standard -Archive $null -DataGb 500
        @($single.findings).Count | Should -Be 1
        $single.cost.estimatedUsd | Should -Be 34.8
        foreach ($built in $both, $mixed, $single) { (Test-StageModuleResult -Result $built).Valid | Should -BeTrue }
    }

    It 'has no call to az, to a REST command or to a process in its text, and builds no context by hand' {
        $text = [System.IO.File]::ReadAllText($script:ScriptPath)
        foreach ($forbidden in 'Invoke-ScanAz', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Write-Host', 'Set-Content', 'Out-File') { $text.Contains($forbidden) | Should -BeFalse -Because "the script text must not hold $forbidden" }
        $text | Should -Not -Match '(?m)^\s*&?\s*az\s'
        $text | Should -Not -Match 'Twin\s*='
    }
}
