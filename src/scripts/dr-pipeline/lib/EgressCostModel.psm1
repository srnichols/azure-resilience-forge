#Requires -Version 7.4

<#
.SYNOPSIS
    The egress estimate of Forge Connect: what the data that crosses a cloud boundary costs, from a dated and sourced rate file or from rates the customer supplies.

.DESCRIPTION
    Get-ConnectEgressEstimate answers { state, reason?, estimatedUsd, breakdown[], assumptions[], asOf, sourceUrl, confidence }. state is
    estimated or unavailable. A rate that is not known gives state unavailable, reason rate-missing and estimatedUsd $null: never a guessed
    number and never a throw. The only thing that throws is a volume that is not a usable number (ConnectConfigError, a typed error with a
    fixed message), because a caller that passes it has a defect.

    The rates of Azure come from src/manifests/catalog/connect/egress-rates.json: one documented row per region, direction and tier,
    with its date and source address. The rates of another cloud or of an internet provider are not Microsoft facts: they are the customer's
    to supply (-CustomerRates, with a source and a date), and without them the estimate is unavailable. A valid customer rate replaces the
    file's rate. A rate older than 180 days is still used, and the estimate then says so and has the confidence low.

    Format-ConnectEgressLine writes the one report line for an estimate: the amount with its source, date and confidence, or the line that
    says that no estimate exists. Callers in the drill pipeline can use these two functions without writing another estimator.

    The module reads one file and nothing else: it makes no call to Azure and writes nothing.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'ConnectCommon.psm1')

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:DefaultRatePath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' '..' 'manifests' 'catalog' 'connect' 'egress-rates.json'))
$script:SourceCloud = [System.Collections.Generic.HashSet[string]]::new([string[]]@('azure', 'aws', 'gcp', 'internet'), [System.StringComparer]::Ordinal)
$script:Direction = [System.Collections.Generic.HashSet[string]]::new([string[]]@('in', 'out', 'inter-region', 'inter-az', 'archive-retrieval'), [System.StringComparer]::Ordinal)
$script:Confidence = [System.Collections.Generic.HashSet[string]]::new([string[]]@('high', 'medium', 'low'), [System.StringComparer]::Ordinal)
$script:RateSource = [System.Collections.Generic.HashSet[string]]::new([string[]]@('observed', 'documented'), [System.StringComparer]::Ordinal)
$script:NumberType = [type[]]@([int], [long], [double], [decimal], [single], [int16], [uint16], [uint32], [uint64], [byte], [sbyte])
$script:RateFileMaxBytes = 262144
$script:MaxDataGb = [decimal]1000000000000
$script:MaxRateUsdPerGb = [decimal]1000
$script:MaxDecimalAsDouble = 7.9e28
$script:StaleAfterDays = 180
$script:MoneyDigits = 6
$script:SourceMaxChars = 200
$script:LineTextMaxChars = 300

# One text per fact: the assumptions of an estimate and of a missing one are written only here, and none of them repeats an argument.
$script:Text = @{
    Vocabulary    = 'The source cloud or the direction is not one that this estimate knows (azure, aws, gcp or internet; in, out, inter-region, inter-az or archive-retrieval), so no rate is known.'
    CustomerRate  = 'The customer rate is not usable: it needs a number rateUsdPerGb from 0 to 1000, an asOf date written yyyy-MM-dd that is not in the future, and a source text.'
    NoCloudRate   = "No rate is held for this source cloud: the rates of another cloud or of an internet provider are the customer's to supply, with a source and a date."
    NoArchiveRate = 'No archive retrieval rate is held: the Archive tier adds a retrieval fee that the rates file does not list.'
    NoRate        = 'No rate is held for this region and direction.'
    FileUnusable  = 'The rates file is missing or is not usable, so no rate is known.'
    CustomerOwn   = "The rate is the one that the customer supplied; it replaces any rate of the program's rates file."
    DataOnly      = 'The estimate covers data transfer only: storage, transactions and retrieval fees are not part of it.'
    Monthly       = 'The tiers are monthly: the volume is read as the volume of one month.'
    DataIn        = 'Data in is not charged by Azure; data in from China has its own meter and is not part of this estimate.'
    BothSides     = 'Data that moves between availability zones is metered on both sides; this estimate counts the sending side only.'
    Stale         = 'stale-rate: the oldest rate used is more than 180 days old; check it before you rely on the estimate.'
    Volume        = 'DataGb must be a number from 0 to 1000000000000 (a numeric text, a boolean, a list and a missing value are not numbers).'
    Estimate      = 'The estimate is not one that Get-ConnectEgressEstimate returns: it needs a state of estimated or unavailable, with the members of that state.'
}

function Get-EgressErrorRecord {
    # A terminating ErrorRecord whose FullyQualifiedErrorId is ConnectConfigError; the message is fixed text, never an argument.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'ConnectConfigError', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function Get-EgressUtcToday {
    # The clock of the staleness rule, a seam so that a test can fix the day.
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow.Date
}

function Get-EgressMember {
    # One member of a dictionary or of a custom object by its name, or $null when there is none (a list is returned as it is held).
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    if ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        $property = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $property) { return , $property.Value }
    }
    $null
}

function ConvertTo-EgressDecimal {
    # A finite number of a numeric type as a [decimal]; $null for everything else, including a numeric text, a boolean, NaN and infinity.
    [CmdletBinding()]
    [OutputType([System.Nullable[decimal]])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    foreach ($type in $script:NumberType) {
        if ($Value -isnot $type) { continue }
        if ($Value -is [double] -or $Value -is [single]) {
            $double = [double]$Value
            if ([double]::IsNaN($double) -or [double]::IsInfinity($double) -or [System.Math]::Abs($double) -gt $script:MaxDecimalAsDouble) { return $null }
        }
        return [decimal]$Value
    }
    $null
}

function ConvertTo-EgressDate {
    # A date written yyyy-MM-dd (or a [datetime], read by its date) as a date at midnight; $null for anything else.
    [CmdletBinding()]
    [OutputType([System.Nullable[datetime]])]
    param([AllowNull()][object]$Value)

    # A date that PowerShell read from JSON text with a Z is of the kind Local: its UTC date is the one that was written.
    if ($Value -is [datetime]) { return $(if ($Value.Kind -eq [System.DateTimeKind]::Local) { $Value.ToUniversalTime().Date } else { $Value.Date }) }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParseExact($Value, 'yyyy-MM-dd', $script:Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertTo-EgressNumberText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][decimal]$Value)

    $Value.ToString('0.######', $script:Invariant)
}

function Get-EgressJsonMember {
    # The members of a JSON object as an ordinal dictionary; $null when a member is written twice.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $member = [System.Collections.Generic.Dictionary[string, System.Text.Json.JsonElement]]::new([System.StringComparer]::Ordinal)
    foreach ($property in $Element.EnumerateObject()) {
        if ($member.ContainsKey($property.Name)) { return $null }
        $member.Add($property.Name, $property.Value)
    }
    , $member
}

function ConvertFrom-EgressRateRow {
    # One element of rates[] as { Region, Direction, MinGb, Rate, Source, AsOf, SourceUrl }, or $null when it is not exactly a row of the file.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
    $member = Get-EgressJsonMember -Element $Element
    if ($null -eq $member -or $member.Count -ne 7) { return $null }
    $text = @{}
    foreach ($name in 'region', 'direction', 'source', 'asOf', 'sourceUrl') {
        if (-not $member.ContainsKey($name) -or $member[$name].ValueKind -ne [System.Text.Json.JsonValueKind]::String) { return $null }
        $text[$name] = $member[$name].GetString()
    }
    $number = @{}
    foreach ($name in 'tierMinimumGb', 'rateUsdPerGb') {
        $value = [decimal]0
        if (-not $member.ContainsKey($name) -or $member[$name].ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or -not $member[$name].TryGetDecimal([ref]$value)) { return $null }
        $number[$name] = $value
    }
    $isValid = $text['region'] -cmatch '^[a-z0-9]{1,40}\z' -and
        $script:Direction.Contains($text['direction']) -and
        $script:RateSource.Contains($text['source']) -and
        $null -ne (ConvertTo-EgressDate -Value $text['asOf']) -and
        $text['sourceUrl'] -cmatch '^https://[A-Za-z0-9.-]{1,100}(/[A-Za-z0-9._~/-]{0,200})?\z' -and
        $number['tierMinimumGb'] -ge 0 -and $number['tierMinimumGb'] -le $script:MaxDataGb -and
        $number['rateUsdPerGb'] -ge 0 -and $number['rateUsdPerGb'] -le $script:MaxRateUsdPerGb
    if (-not $isValid) { return $null }
    [pscustomobject]@{
        Region    = $text['region']
        Direction = $text['direction']
        MinGb     = $number['tierMinimumGb']
        Rate      = $number['rateUsdPerGb']
        Source    = $text['source']
        AsOf      = $text['asOf']
        SourceUrl = $text['sourceUrl']
    }
}

function Test-EgressRateTable {
    # True when no tier is written twice and every region and direction that the table holds starts at 0 GB, so that no volume has no rate.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Collections.Generic.List[object]]$Table)

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $group = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $hasZero = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $Table) {
        $key = $entry.Region + '|' + $entry.Direction
        if (-not $seen.Add($key + '|' + (ConvertTo-EgressNumberText -Value $entry.MinGb))) { return $false }
        $null = $group.Add($key)
        if ($entry.MinGb -eq 0) { $null = $hasZero.Add($key) }
    }
    foreach ($key in $group) { if (-not $hasZero.Contains($key)) { return $false } }
    $true
}

function ConvertFrom-EgressRateDocument {
    # The rows of the parsed file, sorted by region, direction and tier, or $null when the file is not what this module reads.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Root)

    if ($Root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
    $member = Get-EgressJsonMember -Element $Root
    if ($null -eq $member -or $member.Count -ne 3) { return $null }
    foreach ($name in 'schemaVersion', 'currency', 'rates') { if (-not $member.ContainsKey($name)) { return $null } }
    foreach ($pair in @(@('schemaVersion', '1.0'), @('currency', 'USD'))) {
        if ($member[$pair[0]].ValueKind -ne [System.Text.Json.JsonValueKind]::String -or -not [string]::Equals($member[$pair[0]].GetString(), $pair[1], [System.StringComparison]::Ordinal)) { return $null }
    }
    if ($member['rates'].ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { return $null }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($element in $member['rates'].EnumerateArray()) {
        $row = ConvertFrom-EgressRateRow -Element $element
        if ($null -eq $row) { return $null }
        $rows.Add($row)
    }
    if ($rows.Count -eq 0 -or -not (Test-EgressRateTable -Table $rows)) { return $null }
    $rows.Sort([System.Comparison[object]] {
            param($left, $right)
            $order = [string]::CompareOrdinal($left.Region, $right.Region)
            if ($order -eq 0) { $order = [string]::CompareOrdinal($left.Direction, $right.Direction) }
            if ($order -eq 0) { $order = $left.MinGb.CompareTo($right.MinGb) }
            $order
        })
    , $rows
}

function Read-EgressRateFile {
    # The rows of the rates file, or $null when the file is missing, too large, not UTF-8 JSON or not the table that this module reads.
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Path)

    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    if (([System.IO.FileInfo]::new($Path)).Length -gt $script:RateFileMaxBytes) { return $null }
    $options = [System.Text.Json.JsonDocumentOptions]::new()
    $options.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
    $options.MaxDepth = 8
    try {
        $text = [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false, $true))
        $document = [System.Text.Json.JsonDocument]::Parse($text, $options)
    }
    catch {
        Write-Verbose 'The rates file cannot be read as JSON text.'
        return $null
    }
    try {
        $rows = ConvertFrom-EgressRateDocument -Root $document.RootElement
        if ($null -eq $rows) { return $null }
        return , $rows
    }
    finally { $document.Dispose() }
}

function ConvertTo-EgressCustomerRate {
    # The customer's rate as { Rate, AsOf, Source } or $null when it is not usable.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][datetime]$Today
    )

    $rate = ConvertTo-EgressDecimal -Value (Get-EgressMember -InputObject $Value -Name 'rateUsdPerGb')
    $asOf = ConvertTo-EgressDate -Value (Get-EgressMember -InputObject $Value -Name 'asOf')
    $source = Get-EgressMember -InputObject $Value -Name 'source'
    if ($null -eq $rate -or $rate -lt 0 -or $rate -gt $script:MaxRateUsdPerGb) { return $null }
    if ($null -eq $asOf -or $asOf -gt $Today.AddDays(1)) { return $null }
    if ($source -isnot [string]) { return $null }
    $bounded = ConvertTo-ConnectBoundedText -Text $source -MaxChars $script:SourceMaxChars
    if ([string]::IsNullOrWhiteSpace($bounded)) { return $null }
    [pscustomobject]@{ Rate = $rate; AsOf = $asOf.ToString('yyyy-MM-dd', $script:Invariant); Source = $bounded }
}

function Get-EgressUnavailableEstimate {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Assumption)

    [pscustomobject][ordered]@{
        state        = 'unavailable'
        reason       = 'rate-missing'
        estimatedUsd = $null
        breakdown    = [object[]]@()
        assumptions  = [string[]]@($Assumption)
        asOf         = $null
        sourceUrl    = $null
        confidence   = 'none'
    }
}

function Get-EgressEstimatedResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][decimal]$Total,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Breakdown,
        [Parameter(Mandatory)][string[]]$Assumption,
        [Parameter(Mandatory)][string]$AsOf,
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][ValidateSet('high', 'medium', 'low', IgnoreCase = $false)][string]$Confidence
    )

    [pscustomobject][ordered]@{
        state        = 'estimated'
        estimatedUsd = [double]$Total
        breakdown    = [object[]]@($Breakdown)
        assumptions  = [string[]]@($Assumption)
        asOf         = $AsOf
        sourceUrl    = $SourceUrl
        confidence   = $Confidence
    }
}

function Get-EgressBreakdownEntry {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Tier,
        [Parameter(Mandatory)][decimal]$Gb,
        [Parameter(Mandatory)][decimal]$Rate
    )

    $subtotal = [System.Math]::Round($Gb * $Rate, $script:MoneyDigits, [System.MidpointRounding]::AwayFromZero)
    [pscustomobject][ordered]@{ tier = $Tier; gb = [double]$Gb; rateUsdPerGb = [double]$Rate; subtotalUsd = [double]$subtotal }
}

function Get-EgressRateTier {
    # The rows of one region and direction, in the order of their tiers; an empty list when the table has none.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.Generic.List[object]]$Table,
        [AllowNull()][AllowEmptyString()][string]$Region,
        [Parameter(Mandatory)][string]$Direction
    )

    $tier = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Table) {
        if ([string]::Equals($entry.Region, $Region, [System.StringComparison]::Ordinal) -and [string]::Equals($entry.Direction, $Direction, [System.StringComparison]::Ordinal)) { $tier.Add($entry) }
    }
    , $tier.ToArray()
}

function Get-EgressTierBreakdown {
    # What each tier that the volume reaches holds: the part of the volume above the tier's minimum and below the next tier's.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Tier,
        [Parameter(Mandatory)][decimal]$DataGb
    )

    $part = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $Tier.Count; $index++) {
        $from = $Tier[$index].MinGb
        if ($DataGb -le $from) { break }
        $isLast = ($index + 1) -ge $Tier.Count
        $top = $DataGb
        $label = (ConvertTo-EgressNumberText -Value $from) + '+ GB'
        if (-not $isLast) {
            $next = $Tier[$index + 1].MinGb
            $label = (ConvertTo-EgressNumberText -Value $from) + '-' + (ConvertTo-EgressNumberText -Value $next) + ' GB'
            if ($next -lt $DataGb) { $top = $next }
        }
        $entry = Get-EgressBreakdownEntry -Tier $label -Gb ($top - $from) -Rate $Tier[$index].Rate
        $part.Add([pscustomobject]@{ Entry = $entry; Row = $Tier[$index] })
    }
    , $part.ToArray()
}

function Test-EgressStale {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$AsOf,
        [Parameter(Mandatory)][datetime]$Today
    )

    $date = ConvertTo-EgressDate -Value $AsOf
    ($Today - $date).TotalDays -gt $script:StaleAfterDays
}

function Get-EgressDirectionAssumption {
    # The statements that go with one direction of Azure's own rates.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Direction,
        [Parameter(Mandatory)][object[]]$Tier
    )

    $text = [System.Collections.Generic.List[string]]::new()
    if ([string]::Equals($Direction, 'out', [System.StringComparison]::Ordinal)) {
        if ($Tier.Count -gt 1 -and $Tier[0].Rate -eq 0) {
            $text.Add("The first $(ConvertTo-EgressNumberText -Value $Tier[1].MinGb) GB per month are free, and the allowance is applied once per estimate.")
        }
        $text.Add($script:Text.Monthly)
    }
    elseif ([string]::Equals($Direction, 'in', [System.StringComparison]::Ordinal)) { $text.Add($script:Text.DataIn) }
    elseif ([string]::Equals($Direction, 'inter-az', [System.StringComparison]::Ordinal)) { $text.Add($script:Text.BothSides) }
    $text.Add($script:Text.DataOnly)
    , $text.ToArray()
}

function Get-EgressFileEstimate {
    # The estimate of the rates file: the tiers that the volume reaches, summed, with the oldest date and the addresses of the rows used.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object[]]$Tier,
        [Parameter(Mandatory)][string]$Direction,
        [Parameter(Mandatory)][decimal]$DataGb,
        [Parameter(Mandatory)][datetime]$Today
    )

    $part = Get-EgressTierBreakdown -Tier $Tier -DataGb $DataGb
    $used = if ($part.Count -gt 0) { @($part | ForEach-Object { $_.Row }) } else { @($Tier[0]) }
    $total = [decimal]0
    foreach ($item in $part) { $total += [decimal]$item.Entry.subtotalUsd }
    $oldest = $used[0].AsOf
    $address = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($row in $used) {
        if ([string]::CompareOrdinal($row.AsOf, $oldest) -lt 0) { $oldest = $row.AsOf }
        $null = $address.Add($row.SourceUrl)
    }
    $assumption = [System.Collections.Generic.List[string]]::new()
    $assumption.AddRange([string[]](Get-EgressDirectionAssumption -Direction $Direction -Tier $Tier))
    $isStale = Test-EgressStale -AsOf $oldest -Today $Today
    if ($isStale) { $assumption.Add($script:Text.Stale) }
    $confidence = if ($isStale) { 'low' } else { 'high' }
    Get-EgressEstimatedResult -Total $total -Breakdown @($part | ForEach-Object { $_.Entry }) -Assumption $assumption.ToArray() -AsOf $oldest -SourceUrl ($address -join ', ') -Confidence $confidence
}

function Get-EgressCustomerEstimate {
    # The estimate of a rate that the customer supplied: one flat rate for the whole volume.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Customer,
        [Parameter(Mandatory)][decimal]$DataGb,
        [Parameter(Mandatory)][datetime]$Today
    )

    $entry = @()
    $total = [decimal]0
    if ($DataGb -gt 0) {
        $entry = @(Get-EgressBreakdownEntry -Tier 'customer rate' -Gb $DataGb -Rate $Customer.Rate)
        $total = [decimal]$entry[0].subtotalUsd
    }
    $assumption = [System.Collections.Generic.List[string]]::new()
    $assumption.Add($script:Text.CustomerOwn)
    $isStale = Test-EgressStale -AsOf $Customer.AsOf -Today $Today
    if ($isStale) { $assumption.Add($script:Text.Stale) }
    $confidence = if ($isStale) { 'low' } else { 'medium' }
    Get-EgressEstimatedResult -Total $total -Breakdown $entry -Assumption $assumption.ToArray() -AsOf $Customer.AsOf -SourceUrl $Customer.Source -Confidence $confidence
}

function Get-ConnectEgressEstimate {
    <#
    .SYNOPSIS
        The estimate of what DataGb of data costs to move in a direction between clouds: { state, reason?, estimatedUsd, breakdown[], assumptions[], asOf, sourceUrl, confidence }.

    .DESCRIPTION
        state estimated has estimatedUsd (USD, a number), a breakdown of the tiers that the volume reaches ({ tier, gb, rateUsdPerGb, subtotalUsd }),
        the assumptions that the amount rests on, asOf (the oldest date of the rates used, yyyy-MM-dd), sourceUrl and a confidence of high (the
        program's own rates file), medium (a rate that the customer supplied) or low (a rate older than 180 days; it wins over the other two).
        state unavailable has reason rate-missing, estimatedUsd $null, an empty breakdown, one assumption that says which rate is missing,
        asOf and sourceUrl $null and confidence none. A source cloud or a direction that this function does not know, a region that the file does not hold,
        a rates file that is missing or unusable and a customer rate that is not usable all give state unavailable: nothing is guessed.
        Azure's tiers are monthly and are applied to the one volume; the free allowance is applied once.

    .PARAMETER SourceCloud
        azure, aws, gcp or internet, compared ordinally. Only azure has rates in the file; the others need -CustomerRates.

    .PARAMETER Direction
        in, out, inter-region, inter-az or archive-retrieval, compared ordinally. The file holds no archive-retrieval rate.

    .PARAMETER Region
        The ARM name of the region in lower case (westus). The file holds westus only.

    .PARAMETER DataGb
        The volume in GB: a number of a numeric type from 0 to 1000000000000. A numeric text, a boolean, a list, $null, NaN and infinity raise
        ConnectConfigError.

    .PARAMETER CustomerRates
        { rateUsdPerGb (0 to 1000), asOf (yyyy-MM-dd, not after tomorrow in UTC), source (a text) }: one flat rate for the volume, whatever the
        cloud. A value that is given and is not usable gives state unavailable, never the file's rate.

    .PARAMETER RatesPath
        The rates file; the default is src/manifests/catalog/connect/egress-rates.json.

    .EXAMPLE
        Get-ConnectEgressEstimate -SourceCloud azure -Direction out -Region westus -DataGb 500
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$SourceCloud,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Direction,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Region,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object]$DataGb,
        [AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object]$CustomerRates = $null,
        [AllowNull()][AllowEmptyString()][string]$RatesPath = $script:DefaultRatePath
    )

    $gb = ConvertTo-EgressDecimal -Value $DataGb
    if ($null -eq $gb -or $gb -lt 0 -or $gb -gt $script:MaxDataGb) { throw (Get-EgressErrorRecord -Message $script:Text.Volume) }
    if (-not $script:SourceCloud.Contains([string]$SourceCloud) -or -not $script:Direction.Contains([string]$Direction)) { return Get-EgressUnavailableEstimate -Assumption $script:Text.Vocabulary }
    $today = Get-EgressUtcToday

    if ($null -ne $CustomerRates) {
        $customer = ConvertTo-EgressCustomerRate -Value $CustomerRates -Today $today
        if ($null -eq $customer) { return Get-EgressUnavailableEstimate -Assumption $script:Text.CustomerRate }
        return Get-EgressCustomerEstimate -Customer $customer -DataGb $gb -Today $today
    }
    if (-not [string]::Equals($SourceCloud, 'azure', [System.StringComparison]::Ordinal)) { return Get-EgressUnavailableEstimate -Assumption $script:Text.NoCloudRate }
    $table = Read-EgressRateFile -Path $RatesPath
    if ($null -eq $table) { return Get-EgressUnavailableEstimate -Assumption $script:Text.FileUnusable }
    $tier = Get-EgressRateTier -Table $table -Region $Region -Direction $Direction
    if ($tier.Count -eq 0) {
        $missing = if ([string]::Equals($Direction, 'archive-retrieval', [System.StringComparison]::Ordinal)) { $script:Text.NoArchiveRate } else { $script:Text.NoRate }
        return Get-EgressUnavailableEstimate -Assumption $missing
    }
    Get-EgressFileEstimate -Tier $tier -Direction $Direction -DataGb $gb -Today $today
}

function Test-EgressMember {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject.Contains($Name) }
    if ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) { return $null -ne $InputObject.PSObject.Properties[$Name] }
    $false
}

function Get-EgressLineVolume {
    # The volume that an estimate covers: the sum of the gb of its breakdown, or $null when the breakdown is not a list of tiers with a number each.
    [CmdletBinding()]
    [OutputType([System.Nullable[decimal]])]
    param([AllowNull()][object]$Breakdown)

    if ($Breakdown -is [string] -or $Breakdown -is [System.Collections.IDictionary]) { return $null }
    $sum = [decimal]0
    foreach ($entry in @($Breakdown)) {
        $gb = ConvertTo-EgressDecimal -Value (Get-EgressMember -InputObject $entry -Name 'gb')
        if ($null -eq $gb -or $gb -lt 0) { return $null }
        $sum += $gb
    }
    $sum
}

function Format-ConnectEgressLine {
    <#
    .SYNOPSIS
        The one report line for an estimate of Get-ConnectEgressEstimate.

    .DESCRIPTION
        An estimated estimate gives "Estimated egress: USD 34.80 for 500 GB (source: <sourceUrl>, as of <asOf>, confidence <confidence>)." with the
        amount in the invariant culture (at least two decimals, no grouping) and the volume as the sum of the breakdown. An unavailable estimate gives
        the line that says that no estimate exists and why, and never an amount. The line is one line of text, bounded and clean of secrets. An
        object that is not an estimate of this module raises ConnectConfigError.

    .PARAMETER Estimate
        The object that Get-ConnectEgressEstimate returned (a custom object or a dictionary with the same members).

    .EXAMPLE
        Format-ConnectEgressLine -Estimate (Get-ConnectEgressEstimate -SourceCloud azure -Direction out -Region westus -DataGb 500)
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][object]$Estimate)

    $state = Get-EgressMember -InputObject $Estimate -Name 'state'
    if ([string]::Equals([string]$state, 'unavailable', [System.StringComparison]::Ordinal) -and $state -is [string]) {
        if (-not [string]::Equals([string](Get-EgressMember -InputObject $Estimate -Name 'reason'), 'rate-missing', [System.StringComparison]::Ordinal)) { throw (Get-EgressErrorRecord -Message $script:Text.Estimate) }
        return 'No egress estimate exists (reason rate-missing): the rate that the estimate needs is missing, so no amount is given.'
    }
    $isComplete = $state -is [string] -and [string]::Equals($state, 'estimated', [System.StringComparison]::Ordinal) -and (Test-EgressMember -InputObject $Estimate -Name 'breakdown')
    $amount = ConvertTo-EgressDecimal -Value (Get-EgressMember -InputObject $Estimate -Name 'estimatedUsd')
    $volume = Get-EgressLineVolume -Breakdown (Get-EgressMember -InputObject $Estimate -Name 'breakdown')
    $asOf = ConvertTo-EgressDate -Value (Get-EgressMember -InputObject $Estimate -Name 'asOf')
    $source = Get-EgressMember -InputObject $Estimate -Name 'sourceUrl'
    $confidence = Get-EgressMember -InputObject $Estimate -Name 'confidence'
    if (-not $isComplete -or $null -eq $amount -or $amount -lt 0 -or $null -eq $volume -or $null -eq $asOf -or $source -isnot [string] -or $confidence -isnot [string] -or -not $script:Confidence.Contains($confidence)) {
        throw (Get-EgressErrorRecord -Message $script:Text.Estimate)
    }
    $sourceText = ConvertTo-ConnectBoundedText -Text $source -MaxChars $script:LineTextMaxChars
    if ([string]::IsNullOrWhiteSpace($sourceText)) { throw (Get-EgressErrorRecord -Message $script:Text.Estimate) }
    [string]::Format($script:Invariant, 'Estimated egress: USD {0} for {1} GB (source: {2}, as of {3}, confidence {4}).',
        $amount.ToString('0.00####', $script:Invariant), (ConvertTo-EgressNumberText -Value $volume), $sourceText, $asOf.ToString('yyyy-MM-dd', $script:Invariant), $confidence)
}

Export-ModuleMember -Function Get-ConnectEgressEstimate, Format-ConnectEgressLine
