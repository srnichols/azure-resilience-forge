#Requires -Version 7.4

<#
.SYNOPSIS
    The query builder and the finding converter of the defender-ti scan module.

.DESCRIPTION
    Two pure functions. Neither one calls Azure, writes a file or prints: the engine script defender-ti.ps1 sends the query
    through Invoke-ScanLogQuery (ScanQuery.psm1) and turns the rows it gets back into findings with the second function.

        Get-ThreatIntelObservableQuery -Kind <file-hash | ipv4 | domain> -Value <string[]> [-LookbackDays <1 to 14, default 14>]
            Returns the KQL text that matches a list of observables against the active indicators of ThreatIntelIndicators. The
            filters are the ones of the Sentinel analytics rules:
            the newest version of each indicator first, then IsActive, IsDeleted and Revoked, then ValidUntil. The four statements
            are repeated word for word from src/sentinel/analytics-rules/defender-ti-ioc-matching.yaml, which is their source, and
            a test fails when the rule and this module part. The values travel in a datatable, in lower case, once each.

        ConvertTo-ThreatIntelFinding -Match <object> -Id <string> [-Kind <kind>] [-Severity <severity>]
            [-HighConfidence <0 to 100, default 80>] [-MediumConfidence <0 to 100, default 50>]
            Returns one scan-result finding of category threat-intel. It carries the id of the indicator as its evidence and nothing
            else of the answer: no file hash, no feed text, no description.

    A value never reaches a KQL string unless it has the exact shape of its kind: a hexadecimal hash of 32, 40 or 64 digits, an
    IPv4 address in dotted-quad form without leading zeros, or a plain domain name of ASCII letters, digits and hyphens. The
    shapes are checked with anchors that no line feed can slip past, and a value that fails is refused with an ArgumentException
    whose message names no value. There is no escaping to get wrong: a value that holds a quote, a backslash, a pipe or a
    comment marker is not valid for any kind.

    unverified: the ObservableKey of each kind (file:hashes, ipv4-addr:value, domain-name:value) and the column names are the ones that
    Microsoft Learn documents for ThreatIntelIndicators. Both threat-intelligence tables were missing in the workspace of the first reads, so no live answer was measured. The first filter has a known limit: it keeps one
    row for each indicator id, so an indicator that holds several observables may lose all but one of them.

    The module is ASCII, holds no GUID literal, keeps
    no state and exports two functions.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')

$script:IndicatorTable = 'ThreatIntelIndicators'
$script:MaxValues = 500
$script:EvidencePrefix = 'ThreatIntelIndicators:'
$script:UnreadableId = 'unreadable-id'
$script:ConfidenceMax = 100.0
$script:IndicatorIdPattern = '\A[A-Za-z0-9._:\-]{1,200}\z'

# One entry for each kind: the key clause (unverified, see the module help), the shape of a valid value, and the title of a finding.
# The shapes accept both cases of a letter, and the value is lowered after it passed: lowering first could turn a character that is not
# ASCII (the Kelvin sign) into one that is.
$script:KeyClause = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:KeyClause['file-hash'] = "ObservableKey has 'file:hashes'"
$script:KeyClause['ipv4'] = "ObservableKey == 'ipv4-addr:value'"
$script:KeyClause['domain'] = "ObservableKey == 'domain-name:value'"

$ipv4Octet = '(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
$script:ValueShape = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:ValueShape['file-hash'] = '\A(?:[0-9A-Fa-f]{32}|[0-9A-Fa-f]{40}|[0-9A-Fa-f]{64})\z'
$script:ValueShape['ipv4'] = '\A(?:' + $ipv4Octet + '\.){3}' + $ipv4Octet + '\z'
$script:ValueShape['domain'] = '\A(?=[\x21-\x7E]{1,253}\z)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+(?:[A-Za-z]{2,63}|[Xx][Nn]--[A-Za-z0-9-]{1,59})\z'

$script:FindingTitle = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:FindingTitle['file-hash'] = 'A file hash in the partner results matches an active threat-intelligence indicator'
$script:FindingTitle['ipv4'] = 'An IP address matches an active threat-intelligence indicator'
$script:FindingTitle['domain'] = 'A domain name matches an active threat-intelligence indicator'

function Test-ObservableValue {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [AllowNull()][object]$Value
    )

    $Value -is [string] -and [regex]::IsMatch($Value, $script:ValueShape[$Kind], [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Get-MatchMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-ThreatIntelObservableQuery {
    <#
    .SYNOPSIS
        Builds the KQL that matches observables against the active indicators of ThreatIntelIndicators.

    .DESCRIPTION
        The query reads ThreatIntelIndicators over the indicator window, keeps the newest version of each indicator, drops an
        indicator that is not active, is deleted, is revoked or has expired, keeps the rows of the key of the kind, lowers the
        observable value and joins it to a datatable of the values given. Each row of the answer is one match, with the columns
        IndicatorId, TIObservable and ConfidenceScore_TI. Lines end with a line feed.

        Every value is checked against the shape of its kind before it is written into the text; the whole list is refused when one
        value fails. The message of the refusal names no value. Values are lowered and a value that differs from another one in
        letter case only is written once. At most 500 distinct values go into one query.

    .PARAMETER Kind
        file-hash (a hexadecimal hash of 32, 40 or 64 digits), ipv4 (a dotted-quad address) or domain (a name of two or more
        ASCII labels). The match is exact, so the case of the word matters.

    .PARAMETER Value
        The observables to look for. One or more, at most 500 distinct values.

    .PARAMETER LookbackDays
        The indicator window in days, 1 to 14, written into the query as ioc_lookBack. Default 14, the window of the analytics
        rule, which is the most that Sentinel allows.

    .OUTPUTS
        The query text, a string.

    .EXAMPLE
        Get-ThreatIntelObservableQuery -Kind file-hash -Value @('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateSet('file-hash', 'ipv4', 'domain', IgnoreCase = $false)][string]$Kind,
        [Parameter(Mandatory)][string[]]$Value,
        [ValidateRange(1, 14)][int]$LookbackDays = 14
    )

    # ValidateSet compares with the culture, so a kind with an ignorable character can pass it: check again, ordinally.
    if (-not $script:KeyClause.ContainsKey($Kind)) {
        throw [System.ArgumentException]::new('The kind is not file-hash, ipv4 or domain.', 'Kind')
    }

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $values = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $Value) {
        if (-not (Test-ObservableValue -Kind $Kind -Value $item)) {
            throw [System.ArgumentException]::new("A value is not a valid $Kind observable.", 'Value')
        }
        $lowered = $item.ToLowerInvariant()
        if ($seen.Add($lowered)) { $values.Add($lowered) }
    }
    if ($values.Count -eq 0) {
        throw [System.ArgumentException]::new('The list of values is empty.', 'Value')
    }
    if ($values.Count -gt $script:MaxValues) {
        throw [System.ArgumentException]::new("A query carries at most $($script:MaxValues) values.", 'Value')
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("let ioc_lookBack = ${LookbackDays}d;")
    $lines.Add('let Observables = datatable(Observable: string) [')
    for ($index = 0; $index -lt $values.Count; $index++) {
        $separator = if ($index -lt ($values.Count - 1)) { ',' } else { '' }
        $lines.Add('    "' + $values[$index] + '"' + $separator)
    }
    $lines.Add('];')
    $lines.Add($script:IndicatorTable)
    $lines.Add('| where TimeGenerated >= ago(ioc_lookBack)')
    $lines.Add('| project Id, TimeGenerated, ObservableKey, ObservableValue, Confidence, IsActive, IsDeleted, Revoked, ValidUntil')
    $lines.Add('| summarize arg_max(TimeGenerated, *) by Id')
    $lines.Add('| where IsActive == true and IsDeleted == false and coalesce(Revoked, false) == false')
    $lines.Add('| where ' + $script:KeyClause[$Kind] + ' and isnotempty(ObservableValue)')
    $lines.Add('| where ValidUntil > now()')
    $lines.Add('| extend ObservableValue = tolower(ObservableValue)')
    $lines.Add('| join kind=inner Observables on $left.ObservableValue == $right.Observable')
    $lines.Add('| project IndicatorId = Id, TIObservable = ObservableValue, ConfidenceScore_TI = Confidence')
    $lines -join "`n"
}

function ConvertTo-ThreatIntelFinding {
    <#
    .SYNOPSIS
        Turns one row of a match query into a scan-result finding of category threat-intel.

    .DESCRIPTION
        The finding names the indicator, ThreatIntelIndicators:<IndicatorId>, as its evidence, and carries the confidence of the
        indicator as a fraction of 1 when the row holds a number from 0 to 100. It holds no file hash, no feed text and no
        description of the answer, and its title is fixed for each kind. An indicator id that holds a character other than a
        letter, a digit or one of . _ : - (an id is data of the feed) is not copied: the evidence is then
        ThreatIntelIndicators:unreadable-id.

        The severity follows the confidence: at or above -HighConfidence it is high, at or above -MediumConfidence it is medium, and
        below that it is low. A row with no confidence, or one outside 0 to 100, is medium: the indicator matched, and nothing says
        it is weak. -Severity names the severity instead, and the confidence then does not decide it.

    .PARAMETER Match
        One row of the answer, an object or a dictionary, with IndicatorId and ConfidenceScore_TI.

    .PARAMETER Id
        The id of the finding.

    .PARAMETER Kind
        The kind of observable that matched: file-hash (the default), ipv4 or domain. It picks the fixed title.

    .PARAMETER Severity
        critical, high, medium, low or info. Without it the confidence decides.

    .PARAMETER HighConfidence
        The confidence from which a match is high, 0 to 100. Default 80.

    .PARAMETER MediumConfidence
        The confidence from which a match is medium, 0 to 100, at most -HighConfidence. Default 50.

    .OUTPUTS
        One finding, built with New-ScanFinding.

    .EXAMPLE
        ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = 'indicator--0001'; ConfidenceScore_TI = 90 }) -Id 'defender-ti-001'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateNotNull()][object]$Match,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Id,
        [ValidateSet('file-hash', 'ipv4', 'domain', IgnoreCase = $false)][string]$Kind = 'file-hash',
        [ValidateSet('critical', 'high', 'medium', 'low', 'info', IgnoreCase = $false)][string]$Severity,
        [ValidateRange(0, 100)][double]$HighConfidence = 80,
        [ValidateRange(0, 100)][double]$MediumConfidence = 50
    )

    if (-not $script:FindingTitle.ContainsKey($Kind)) {
        throw [System.ArgumentException]::new('The kind is not file-hash, ipv4 or domain.', 'Kind')
    }
    if ($MediumConfidence -gt $HighConfidence) {
        throw [System.ArgumentException]::new('MediumConfidence must not be above HighConfidence.', 'MediumConfidence')
    }

    $confidence = ConvertTo-ScanDouble -Value (Get-MatchMember -InputObject $Match -Name 'ConfidenceScore_TI')
    if ($null -ne $confidence -and ($confidence -lt 0.0 -or $confidence -gt $script:ConfidenceMax)) { $confidence = $null }

    $level = $Severity
    if (-not $PSBoundParameters.ContainsKey('Severity')) {
        $level = if ($null -eq $confidence) { 'medium' }
        elseif ($confidence -ge $HighConfidence) { 'high' }
        elseif ($confidence -ge $MediumConfidence) { 'medium' }
        else { 'low' }
    }

    $indicator = Get-MatchMember -InputObject $Match -Name 'IndicatorId'
    $reference = $script:EvidencePrefix + $script:UnreadableId
    if ($indicator -is [string] -and [regex]::IsMatch($indicator, $script:IndicatorIdPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
        $reference = $script:EvidencePrefix + $indicator
    }

    $parameters = @{ Id = $Id; Severity = $level; Category = 'threat-intel'; Title = $script:FindingTitle[$Kind]; EvidenceRef = $reference }
    if ($null -ne $confidence) { $parameters['Confidence'] = $confidence / $script:ConfidenceMax }
    New-ScanFinding @parameters
}

Export-ModuleMember -Function Get-ThreatIntelObservableQuery, ConvertTo-ThreatIntelFinding
