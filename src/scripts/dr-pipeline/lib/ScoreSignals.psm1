#Requires -Version 7.4

<#
.SYNOPSIS
    The three optional corroboration signals of the score stage: the Azure Advisor reliability recommendations, the Defender for Cloud secure score and a Well-Architected review that
    the customer exported to a file.

.DESCRIPTION
    Exports exactly three functions, one for each module of the stage score:

        Invoke-AdvisorSignal      advisor-signal: the reliability recommendations of Azure Advisor, one finding for each
        Invoke-SecureScoreSignal  secure-score-signal: the secure score of the subscription, one info finding that states it
        Invoke-WaraBenchmark      wara-benchmark: a benchmark file that the customer exported, one finding for each item that is not compliant

    They corroborate and never score: Get-ScoreV2 lists a result of these three ids under corroboration[] and changes no number, no grade and no verdict because of it. All three are off by default in every
    CELL type, advisory, never required, and they read nothing that the customer has not been told about. Azure is reached only through Invoke-ScanAzRest, the one door, with its default method and nothing
    else: no -Method, no -Body, no -Headers, no -Resource, no az, no other web call. The benchmark file is read and never written; no network is used for it and WARA is never run or bundled.

    Every failure is a result and nothing is thrown out of a module: a 403 is unavailable(role) with one info finding that names the built-in role Reader at the scope of the subscription, the deadline is
    unavailable(timeout) (partial(timeout) when a page was read), and any other exception is unavailable(engine-error) with no text of the exception. No finding, reason, title, remediation or diagnostic holds
    the name or the id of a resource, a recommendation or a benchmark item: one rule decides which text of an answer or of a file may reach a result, and a fixed text with its position replaces the rest.

    The member paths of an Advisor answer and of a secure score answer, and the two api-versions, are constants of the block below. They were read once, read-only, in a live subscription (on 2026-11-11 and
    2026-11-12); no signal module was ever run against a live answer, that the built-in role Reader suffices for both reads is not verified, and the first enabled run checks all of it again. The shape of
    the benchmark file is the one that this module defines: no sample of any other Well-Architected file exists, so nothing else is read.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: the orchestrator and the profile module load the same modules, and a second load would replace the ones they hold.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

function ConvertTo-OrdinalMap {
    # A dictionary of text to text that compares its keys ordinally, so that a word in another letter case, or with an invisible character in it, is another word.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param([Parameter(Mandatory)][hashtable]$Pair)

    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($key in $Pair.Keys) { $map.Add([string]$key, [string]$Pair[$key]) }
    $map
}

# ---- constants block: the one place that holds the api-versions, the bounds, the words, the tables and the patterns of this library ----

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture

# The three modules: the id is the name of the script and of the descriptor, and corroborationModules of definition.json names the same three; the stage, the class, the maturity and the version
# of every result.
$script:WaraModuleId = 'wara-benchmark'
$script:AdvisorModuleId = 'advisor-signal'
$script:SecureScoreModuleId = 'secure-score-signal'
$script:ResultStage = 'score'
$script:ResultClass = 'metrics-collector'
$script:ResultMaturity = 'ga'
$script:ResultVersion = '1.0.0'

# The two reads: the api-versions, the paths below the subscription and the name of each source. No other API is read: not the Activity Log, not Resource Graph.
# Both api-versions were observed to work, read-only, in a live subscription: the secure score list with 2020-01-01 on 2026-11-11, and the Advisor list with 2025-01-01 on 2026-11-12, which answered with the
# same members as the older 2023-01-01 that was read first. Neither read was tried with the built-in role Reader alone, so that role is still not verified.
$script:AdvisorApiVersion = '2025-01-01'
$script:SecureScoreApiVersion = '2020-01-01'
$script:AdvisorPathSuffix = '/providers/Microsoft.Advisor/recommendations'
$script:SecureScorePathSuffix = '/providers/Microsoft.Security/secureScores'
$script:AdvisorSourceName = 'Microsoft.Advisor'
$script:SecureScoreSourceName = 'Microsoft.Security'

# The category word of the Advisor reliability recommendations and the one query parameter that carries it. The word and the member paths were observed once, read-only, in a live subscription; the filter
# text itself is not verified until the first enabled run, and every item is checked again on the client against the category word, compared ordinally and ignoring letter case.
$script:AdvisorCategory = 'HighAvailability'
$script:AdvisorFilter = "Category eq '$script:AdvisorCategory'"
$script:FilterParameter = '$filter'

# The bounds: items of one read, pages of one Advisor read and of one secure score read (a service that answers empty pages with a next link cannot loop), the file of the benchmark module, the path of the
# benchmark file, the length of a title and of a resource type, the range of timeoutMinutes (checked and not used: the deadline is the one of the context) and the default that the descriptors carry.
$script:MaxItems = 500
$script:AdvisorMaxPages = 50
$script:SecureScoreMaxPages = 5
$script:MaxFileBytes = 5242880
$script:MaxResultPathLength = 512
$script:TitleMaxLength = 200
$script:TypeMaxLength = 100
$script:TimeoutMinutesRange = [int[]]@(1, 240)
$script:DefaultTimeoutMinutes = 15
$script:PercentDecimals = 1

# The unit of the scope of each module, the states of a coverage, the reasons (the canonical ones as the registry has them and the three that the signals add, which the descriptors list) and the HTTP status of
# a missing role.
$script:UnitRecommendation = 'recommendation'
$script:UnitScore = 'score'
$script:UnitItem = 'item'
$script:CoverageComplete = 'complete'
$script:CoveragePartial = 'partial'
$script:CoverageUnavailable = 'unavailable'
$script:ReasonRole = 'role'
$script:ReasonTimeout = 'timeout'
$script:ReasonCustomerConfig = 'customer-config'
$script:ReasonEngineError = 'engine-error'
$script:ReasonInputFormat = 'input-format'
$script:ReasonItemLimit = 'item-limit'
$script:ReasonNotAssessed = 'not-assessed'
$script:AddedReason = @($script:ReasonInputFormat, $script:ReasonItemLimit, $script:ReasonNotAssessed)
$script:ForbiddenStatus = 403

# The ways that a read can end early: the item bound or the page bound, the deadline, and a next link that the rule refuses.
$script:CutItemLimit = 'item-limit'
$script:CutTimeout = 'timeout'
$script:CutLink = 'input-format'

# The severity of a finding: never above medium. The impact word of Advisor (High, Medium, Low) and the impact word of the benchmark file (the same in lower case) give medium, low and info, and any other word
# gives info. Both tables compare their words ordinally and in the letter case that the source writes them.
$script:SeverityMedium = 'medium'
$script:SeverityLow = 'low'
$script:SeverityInfo = 'info'
$script:AdvisorImpactSeverity = ConvertTo-OrdinalMap -Pair @{ High = 'medium'; Medium = 'low'; Low = 'info' }
$script:WaraImpactSeverity = ConvertTo-OrdinalMap -Pair @{ high = 'medium'; medium = 'low'; low = 'info' }
$script:SeverityRank = @{ medium = 0; low = 1; info = 2 }

# The categories of a finding and the fixed text of a title that cannot be written from the source. A missing role is a finding of the category configuration: the stage-module framework kit and the orchestrator
# refuse the category advisory for every class but ai-triage.
$script:FindingCategoryAvailability = 'availability'
$script:FindingCategoryCompliance = 'compliance'
$script:FindingCategoryConfiguration = 'configuration'
$script:AdvisorTitleFallback = 'Azure Advisor recommendation'
$script:WaraTitleFallback = 'Well-Architected benchmark item'
$script:AdvisorIdPrefix = 'advisor-'

# The secure score: the name of the one item that is read, the id of its one finding, the title that states it, the formats of its numbers (the invariant culture writes them), the scale of the percent that is
# computed from the two numbers (the field percentage of the answer is a fraction and is never read) and the ceiling above which a number is no score.
$script:SecureScoreItemName = 'ascScore'
$script:SecureScoreFindingId = 'secure-score'
$script:ScoreTitlePrefix = 'Defender for Cloud secure score: '
$script:ScoreNumberFormat = '0.####'
$script:PercentFormat = '0.0'
$script:PercentScale = 100
$script:ScoreCeiling = 1000000

# The benchmark file: its one format, the words of the status of an item, the pattern of an instant that is written as text, the prefix of a finding id and the words that say what became of a file.
$script:WaraSchema = 'forge-benchmark-summary/1'
$script:WaraStatusCompliant = 'compliant'
$script:WaraStatusNonCompliant = 'non-compliant'
$script:WaraStatusNotAssessed = 'not-assessed'
$script:WaraStatusSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:WaraStatusCompliant, $script:WaraStatusNonCompliant, $script:WaraStatusNotAssessed), [System.StringComparer]::Ordinal)
$script:WaraIdPrefix = 'wara-'
$script:InstantPattern = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(?::[0-9]{2}(?:\.[0-9]+)?)?(?:Z|[+-][0-9]{2}:[0-9]{2})\z'
$script:BenchmarkOk = 'ok'
$script:BenchmarkNetwork = 'network'
$script:BenchmarkUnreadable = 'unreadable'
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)

# The one built-in role of the two Azure reads (that it suffices is not verified until the first enabled run) and the finding that a 403 gives.
$script:RoleName = 'Reader'
$script:RoleScopeWord = 'subscription'
$script:RoleMissingId = 'role-missing'
$script:RoleMissingTitle = "The built-in role $script:RoleName is missing at the scope of the $script:RoleScopeWord."
$script:RoleMissingRemediation = "A $script:RoleScopeWord owner assigns the built-in role $script:RoleName at the scope of the $script:RoleScopeWord to the identity that runs the drill."

# The options of each module (a key that is not listed is refused, compared ordinally), the words that name a problem and the texts of the prerequisite row.
$script:ResultPathOption = 'resultPath'
$script:TimeoutOption = 'timeoutMinutes'
$script:UnknownOption = 'unknown-option'
$script:OptionKey = @{
    ($script:WaraModuleId)        = [string[]]@($script:ResultPathOption, $script:TimeoutOption)
    ($script:AdvisorModuleId)     = [string[]]@($script:TimeoutOption)
    ($script:SecureScoreModuleId) = [string[]]@($script:TimeoutOption)
}
$script:KindInvalid = 'invalid'
$script:KindMissing = 'missing'
$script:KindUnknown = 'unknown'
$script:PreflightOkMessage = 'The options can be used.'
$script:PreflightUnknownMessage = 'An option that the module does not have was given.'
$script:PreflightInvalidRemediation = 'Give the option a value inside the range that the descriptor declares, or remove it.'
$script:PreflightMissingRemediation = 'Give the option the path of a benchmark file that the machine of the drill can read.'
$script:PreflightUnknownRemediation = 'Remove the option that the descriptor does not declare.'

# The rule for every text that reaches a result: a title is kept only when it is text of 1 to the bound of characters with no control or format character and none of these shapes: a GUID, a
# subscription path, a scheme separator (a URL), an at sign between two letters or digits (an email address), an IPv4 address, a host name of three labels or more that ends in letters, and a run of 20 letters
# and digits with no other character (a token or a key). A resource type has its own shape, because the real names of types are long.
$script:GuidPattern = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
$script:GuidTextLength = 36
$script:TitleRefusal = [regex[]]@(
    [regex]::new('\p{C}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new($script:GuidPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('/subscriptions/', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    [regex]::new('://', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('[A-Za-z0-9]@[A-Za-z0-9]', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('(?<![0-9])[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?![0-9])', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\.[A-Za-z]{2,}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('[A-Za-z0-9]{20,}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
)
$script:TypePattern = [regex]::new('\A[A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z][A-Za-z0-9-]*)+/[A-Za-z][A-Za-z0-9-]*(?:/[A-Za-z][A-Za-z0-9-]*){0,2}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)

# ---- end of the constants block ----

function Get-SignalMember {
    # The member of a dictionary or an object, or $null when it is absent or the holder is no record (a null and an absent member read alike). A list value stays a list.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $dictionary = [System.Collections.IDictionary]$InputObject
        if ($dictionary.Contains($Name)) { return , $dictionary[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Test-SignalRecord {
    # True for a record of an answer or of a file: an object or a dictionary, never a text, a number or a list.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]
}

function Get-SignalNow {
    # The one reading of the clock of this library, for the start and the completion of a run: a test replaces it, so that no other number of a result comes from a clock.
    [CmdletBinding()]
    [OutputType([datetimeoffset])]
    param()

    [datetimeoffset]::UtcNow
}

function ConvertFrom-SignalNextLink {
    # A next link taken apart into what Invoke-ScanAzRest takes: the path and the api-version of the REQUEST as the uri, and every other query parameter as UriParameter. The host of the answer is never used.
    # A link is refused ($null: a gap, never a follow) when it is no https URL, holds a control character, a space, a backslash or a fragment, has a path other than the requested one (compared ignoring letter
    # case, as an id is), an api-version other than the constant, no api-version or two, or repeats a parameter.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$NextLink,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion
    )

    if ($NextLink -isnot [string] -or $NextLink.Length -eq 0) { return $null }
    if ([regex]::IsMatch($NextLink, '[\x00-\x20\x7f\\]')) { return $null }
    $parts = [regex]::Match($NextLink, '\Ahttps://(?<authority>[^/?#]+)(?<path>/[^?#]*)\?(?<query>[^#]*)\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $parts.Success) { return $null }
    if (-not [string]::Equals($parts.Groups['path'].Value, $Path, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $version = $null
    $parameter = @{}
    foreach ($pair in $parts.Groups['query'].Value.Split('&')) {
        $index = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
        if ($index -lt 1) { return $null }
        $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $index))
        $value = [System.Uri]::UnescapeDataString($pair.Substring($index + 1))
        if ([string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($null -ne $version) { return $null }
            $version = $value
            continue
        }
        if ($parameter.ContainsKey($name)) { return $null }
        $parameter[$name] = $value
    }
    if ($null -eq $version -or -not [string]::Equals($version, $ApiVersion, [System.StringComparison]::Ordinal)) { return $null }
    [pscustomobject]@{ Uri = ($Path + '?api-version=' + $ApiVersion); UriParameter = $parameter }
}

function ConvertTo-SignalTitle {
    # The title of a finding from a text of the source, or the fixed text of the module with the 1-based position of the finding when the text is none: it has to be text of 1 to the bound of characters
    # after the spaces around it are cut off, and none of the shapes of the rule (TitleRefusal). The length is checked before any pattern runs.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Text,
        [Parameter(Mandatory)][string]$Fallback,
        [Parameter(Mandatory)][int]$Position
    )

    $fixed = $Fallback + ' ' + $Position.ToString($script:Invariant)
    if ($Text -isnot [string]) { return $fixed }
    $trimmed = $Text.Trim()
    if ($trimmed.Length -lt 1 -or $trimmed.Length -gt $script:TitleMaxLength) { return $fixed }
    foreach ($pattern in $script:TitleRefusal) { if ($pattern.IsMatch($trimmed)) { return $fixed } }
    $trimmed
}

function ConvertTo-SignalResourceType {
    # The type of a resource (Namespace/type), as the source wrote it, or $null when the text has not that shape: a name has no slash, an id starts with one, and a GUID is never a segment.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string] -or $Text.Length -gt $script:TypeMaxLength) { return $null }
    if (-not $script:TypePattern.IsMatch($Text)) { return $null }
    if ([regex]::IsMatch($Text, $script:GuidPattern)) { return $null }
    $Text
}

function Get-SignalSeverity {
    # The severity of a finding from the impact word of the source, by one of the two ordinal tables; any word that is not in the table, and a value that is not text, gives info.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Impact,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Table
    )

    $found = $null
    if ($Impact -is [string] -and $Table.TryGetValue($Impact, [ref]$found)) { return $found }
    $script:SeverityInfo
}

function Get-SignalSubscriptionId {
    # The subscription of the context as a lower-case GUID, or $null when the context has none that is a GUID written with hyphens and no other character.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Context)

    $value = Get-SignalMember -InputObject $Context -Name 'SubscriptionId'
    # The parser drops white space at both ends, so the length is checked first.
    if ($value -isnot [string] -or $value.Length -ne $script:GuidTextLength) { return $null }
    $parsed = [guid]::Empty
    if (-not [guid]::TryParseExact($value, 'D', [ref]$parsed)) { return $null }
    $parsed.ToString('D', $script:Invariant)
}

function Test-SignalNetworkPath {
    # True when a path is a network read: it starts with two backslashes or two slashes (a UNC path, also the extended form) or holds a scheme separator. The benchmark module never reads the network.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return $false }
    $Text.StartsWith('\\', [System.StringComparison]::Ordinal) -or $Text.StartsWith('//', [System.StringComparison]::Ordinal) -or $Text.Contains('://', [System.StringComparison]::Ordinal)
}

function Test-SignalWholeInRange {
    # True when a number is a whole number inside the range, both ends included.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][int[]]$Range)

    $null -ne $Value -and $Value -ge $Range[0] -and $Value -le $Range[1] -and $Value -eq [math]::Floor($Value)
}

function Get-SignalOption {
    # The options of a module, each read with a literal key (never a computed key, never passed on whole). A key that the module does not have is refused first; the benchmark module then needs resultPath (a
    # text of at most the bound that is no network path: no path is Kind missing, one that cannot be used is Kind invalid) and every module checks timeoutMinutes (a whole number of the range; it is checked and not
    # used). Problem names the first option that cannot be used and Kind says how; a path comes back only when nothing is wrong.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][string]$ModuleId)

    $allowed = $script:OptionKey[$ModuleId]
    foreach ($key in @($Option.Keys)) {
        if ($key -isnot [string] -or $allowed -cnotcontains $key) { return [pscustomobject]@{ Problem = $script:UnknownOption; Kind = $script:KindUnknown; ResultPath = $null } }
    }
    $resultPath = $null
    if ($ModuleId -ceq $script:WaraModuleId) {
        $value = $null
        if ($Option.ContainsKey($script:ResultPathOption)) { $value = $Option[$script:ResultPathOption] }
        if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) {
            return [pscustomobject]@{ Problem = $script:ResultPathOption; Kind = $script:KindMissing; ResultPath = $null }
        }
        if ($value -isnot [string] -or $value.Length -gt $script:MaxResultPathLength -or (Test-SignalNetworkPath -Text $value)) {
            return [pscustomobject]@{ Problem = $script:ResultPathOption; Kind = $script:KindInvalid; ResultPath = $null }
        }
        $resultPath = $value
    }
    if ($Option.ContainsKey($script:TimeoutOption) -and -not (Test-SignalWholeInRange -Value (ConvertTo-ScanDouble -Value $Option[$script:TimeoutOption]) -Range $script:TimeoutMinutesRange)) {
        return [pscustomobject]@{ Problem = $script:TimeoutOption; Kind = $script:KindInvalid; ResultPath = $null }
    }
    [pscustomobject]@{ Problem = $null; Kind = $null; ResultPath = $resultPath }
}

function Get-SignalPreflight {
    # The one prerequisite row of a module: its options can be used. It names an option, never a value, and a run that only asks for the row makes no call and writes nothing.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Parsed)

    $ok = $null -eq $Parsed.Problem
    $message = $script:PreflightOkMessage
    $remediation = $null
    if (-not $ok) {
        switch -CaseSensitive ($Parsed.Kind) {
            $script:KindMissing { $message = "The option $($Parsed.Problem) is not given."; $remediation = $script:PreflightMissingRemediation }
            $script:KindUnknown { $message = $script:PreflightUnknownMessage; $remediation = $script:PreflightUnknownRemediation }
            default { $message = "The option $($Parsed.Problem) cannot be used."; $remediation = $script:PreflightInvalidRemediation }
        }
    }
    $row = [ordered]@{ id = $script:ReasonCustomerConfig; ok = $ok; kind = $script:ReasonCustomerConfig; message = $message }
    if (-not $ok) { $row['remediation'] = $remediation }
    [pscustomobject]$row
}

function Initialize-SignalPlan {
    # The record that one run fills while it reads: the module, the state of the coverage and its reason, the scope, the findings and the sources (the APIs that the run reached for).
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$ModuleId)

    @{
        ModuleId = $ModuleId
        State    = $script:CoverageComplete
        Reason   = $null
        Scope    = $null
        Finding  = [System.Collections.Generic.List[object]]::new()
        Source   = [System.Collections.Generic.List[string]]::new()
    }
}

function Resolve-SignalFailure {
    # The failure policy: whatever a read threw is a result and never an exception. A 403 of the two Azure modules is unavailable(role) with one info finding of the category
    # configuration that names the built-in role and who grants it; the deadline is unavailable(timeout); anything else, a failed call of another status and a plain error included, is
    # unavailable(engine-error). Nothing that was read before counts, and no text of the failure is kept.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$Plan, [AllowNull()][object]$Failure)

    $Plan.Finding.Clear()
    $Plan.Scope = $null
    $Plan.State = $script:CoverageUnavailable
    $isAzure = $Plan.ModuleId -cne $script:WaraModuleId
    if ($isAzure -and $Failure -is [ScanAzRestFailed] -and $Failure.StatusCode -is [int] -and $Failure.StatusCode -eq $script:ForbiddenStatus) {
        $Plan.Reason = $script:ReasonRole
        $Plan.Finding.Add(@{
                id          = $Plan.ModuleId + '-' + $script:RoleMissingId
                severity    = $script:SeverityInfo
                category    = $script:FindingCategoryConfiguration
                title       = $script:RoleMissingTitle
                remediation = $script:RoleMissingRemediation
            })
    }
    elseif ($Failure -is [ScanDeadlineExceeded]) { $Plan.Reason = $script:ReasonTimeout }
    else { $Plan.Reason = $script:ReasonEngineError }
}

function Complete-SignalRun {
    # The result of a run, the one thing that New-StageModuleResult checks. A module knows neither its mode nor whether it is required: the profile decides, so both keep their defaults. The scope goes in only
    # for a complete or a partial result. When the result cannot be built (which no rule above lets happen) the run answers unavailable(engine-error) with no finding: nothing is thrown out of a module.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Plan, [Parameter(Mandatory)][datetimeoffset]$Started)

    $completed = Get-SignalNow
    if ($completed -lt $Started) { $completed = $Started }
    $argument = @{
        Stage         = $script:ResultStage
        ModuleId      = $Plan.ModuleId
        ModuleVersion = $script:ResultVersion
        ModuleClass   = $script:ResultClass
        Maturity      = $script:ResultMaturity
        StartedAt     = $Started.UtcDateTime
        CompletedAt   = $completed.UtcDateTime
        CoverageState = $Plan.State
        Finding       = $Plan.Finding.ToArray()
    }
    if ($null -ne $Plan.Reason) { $argument['Reason'] = $Plan.Reason }
    if ($null -ne $Plan.Scope -and ($Plan.State -ceq $script:CoverageComplete -or $Plan.State -ceq $script:CoveragePartial)) { $argument['Scope'] = $Plan.Scope }
    if ($Plan.Source.Count -gt 0) { $argument['Source'] = [string[]]$Plan.Source.ToArray() }
    try { New-StageModuleResult @argument }
    catch {
        New-StageModuleResult -Stage $script:ResultStage -ModuleId $Plan.ModuleId -ModuleVersion $script:ResultVersion -ModuleClass $script:ResultClass -Maturity $script:ResultMaturity `
            -StartedAt $Started.UtcDateTime -CompletedAt $completed.UtcDateTime -CoverageState $script:CoverageUnavailable -Reason $script:ReasonEngineError
    }
}

function Get-SignalOrderedRow {
    # The rows of one module in the one order of its findings: the rank (the severity) first, then the two texts compared ordinally, then the order of reading, so that no culture and no order of the answer
    # changes a finding id. A row is an object with Rank, SortFirst, SortSecond and Order.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

    $list = [System.Collections.Generic.List[object]]::new($Row)
    $list.Sort([System.Comparison[object]] {
            param($left, $right)
            $order = $left.Rank.CompareTo($right.Rank)
            if ($order -eq 0) { $order = [string]::CompareOrdinal($left.SortFirst, $right.SortFirst) }
            if ($order -eq 0) { $order = [string]::CompareOrdinal($left.SortSecond, $right.SortSecond) }
            if ($order -eq 0) { $order = $left.Order.CompareTo($right.Order) }
            $order
        })
    , $list.ToArray()
}

function Get-SignalNamedItem {
    # The first record of a list whose name is exactly the text (compared ordinally, so another letter case or a trailing space is another name), or $null. An entry that is no record is never the item.
    [CmdletBinding()]
    param([AllowNull()][object]$List, [Parameter(Mandatory)][string]$Name)

    if ($List -isnot [System.Collections.IList]) { return $null }
    foreach ($item in $List) {
        $found = Get-SignalMember -InputObject $item -Name 'name'
        if ($found -is [string] -and [string]::Equals($found, $Name, [System.StringComparison]::Ordinal)) { return $item }
    }
    $null
}

function Get-SignalRequestPath {
    # The path of a list below the subscription of the context. A context that holds no subscription that is a GUID cannot be read for: that is a fault of the caller, the run layer answers engine-error, and the
    # message holds no value.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Suffix)

    $subscription = Get-SignalSubscriptionId -Context $Context
    if ($null -eq $subscription) { throw [System.InvalidOperationException]::new('The context holds no subscription that is a GUID.') }
    '/subscriptions/' + $subscription + $Suffix
}

function Add-SignalCut {
    # What a cut leaves unread, recorded in the scope: one unit that timed out, was skipped or failed (with -NewUnit it is a new unit, one above the items read, and the total grows by one). Returns the reason of
    # the cut, or $null when there was none. The scope is changed where it is.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$Scope, [AllowNull()][string]$Cut, [switch]$NewUnit)

    $member = $null
    $reason = $null
    switch -CaseSensitive ($Cut) {
        $script:CutTimeout {
            $member = 'timedOut'
            $reason = $script:ReasonTimeout
        }
        $script:CutItemLimit {
            $member = 'skipped'
            $reason = $script:ReasonItemLimit
        }
        $script:CutLink {
            $member = 'failed'
            $reason = $script:ReasonInputFormat
        }
    }
    if ($null -eq $member) { return $null }
    $Scope[$member]++
    if ($NewUnit) { $Scope['total']++ }
    $reason
}

function Read-SignalList {
    # The items of a list, page by page: the first page is the request and each next page is the next link of the one before, under the rule of ConvertFrom-SignalNextLink. What ends a read early is a Cut and
    # is never ignored: the item bound or the page bound with a link still open (item-limit), a link that the rule refuses or a page after the first that holds no list (input-format) and the deadline after at
    # least one page (timeout). A first page that holds no list has no page and the cut input-format. Every failure of a page goes up to the caller, which names the role or the failure, except the deadline after a
    # page. With a stop name the read ends, with no cut, after the page that holds an item of that name. The call has the keys Context, Uri and UriParameter and no other: the one door, with its default method.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][int]$MaxPage,
        [Parameter(Mandatory)][int]$MaxItem,
        [hashtable]$UriParameter = @{},
        [string]$StopName = ''
    )

    $entry = [System.Collections.Generic.List[object]]::new()
    $uri = $Path + '?api-version=' + $ApiVersion
    $parameter = $UriParameter
    $pages = 0
    $cut = $null
    while ($null -eq $cut) {
        $argument = @{ Context = $Context; Uri = $uri }
        if ($parameter.Count -gt 0) { $argument['UriParameter'] = $parameter }
        $answer = $null
        try { $answer = Invoke-ScanAzRest @argument }
        catch {
            if ($pages -eq 0 -or $_.Exception -isnot [ScanDeadlineExceeded]) { throw }
            $cut = $script:CutTimeout
        }
        if ($null -ne $cut) { break }
        $value = Get-SignalMember -InputObject $answer -Name 'value'
        if ($value -isnot [System.Collections.IList]) {
            $cut = $script:CutLink
            break
        }
        $pages++
        $room = $MaxItem - $entry.Count
        $taken = [System.Math]::Min($room, $value.Count)
        for ($index = 0; $index -lt $taken; $index++) { $entry.Add($value[$index]) }
        if ($value.Count -gt $room) {
            $cut = $script:CutItemLimit
            break
        }
        if ($StopName.Length -gt 0 -and $null -ne (Get-SignalNamedItem -List $value -Name $StopName)) { break }
        $link = Get-SignalMember -InputObject $answer -Name 'nextLink'
        if ($null -eq $link -or ($link -is [string] -and $link.Length -eq 0)) { break }
        if ($entry.Count -ge $MaxItem -or $pages -ge $MaxPage) {
            $cut = $script:CutItemLimit
            break
        }
        $next = ConvertFrom-SignalNextLink -NextLink $link -Path $Path -ApiVersion $ApiVersion
        if ($null -eq $next) {
            $cut = $script:CutLink
            break
        }
        $uri = $next.Uri
        $parameter = $next.UriParameter
    }
    [pscustomobject]@{ Item = $entry.ToArray(); Pages = $pages; Cut = $cut }
}

function Read-AdvisorSignal {
    # The read of advisor-signal: the reliability recommendations of the subscription of the context, filtered on the category on the server and checked again on the client (a category in another letter case
    # is the category, another category is no recommendation of this module and is not counted, an item that has no properties or no text category cannot be read and is counted as failed). One finding for
    # each recommendation, in the order of Get-SignalOrderedRow, with the id advisor-<n>, the category availability, a severity that is never above medium, and a title that is the problem text under the title rule
    # (or the fixed text with the position) followed by the resource type in brackets when the impacted field has the shape of a type. Nothing else of a recommendation is read, and in particular no id, no name
    # and no impacted value. The scope counts the recommendations of the category and the items that cannot be read; a cut adds one unit that was not read (timed out, skipped or failed).
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$Plan, [Parameter(Mandatory)][pscustomobject]$Context)

    $path = Get-SignalRequestPath -Context $Context -Suffix $script:AdvisorPathSuffix
    $Plan.Source.Add($script:AdvisorSourceName + '@' + $script:AdvisorApiVersion)
    $filter = @{ ($script:FilterParameter) = $script:AdvisorFilter }
    $read = Read-SignalList -Context $Context -Path $path -ApiVersion $script:AdvisorApiVersion -MaxPage $script:AdvisorMaxPages -MaxItem $script:MaxItems -UriParameter $filter
    if ($read.Pages -eq 0) {
        $Plan.State = $script:CoverageUnavailable
        $Plan.Reason = $script:ReasonInputFormat
        return
    }

    $row = [System.Collections.Generic.List[object]]::new()
    $unreadable = 0
    foreach ($item in $read.Item) {
        $properties = Get-SignalMember -InputObject $item -Name 'properties'
        $category = Get-SignalMember -InputObject $properties -Name 'category'
        if (-not (Test-SignalRecord -Value $properties) -or $category -isnot [string]) {
            $unreadable++
            continue
        }
        if (-not [string]::Equals($category, $script:AdvisorCategory, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $problem = Get-SignalMember -InputObject (Get-SignalMember -InputObject $properties -Name 'shortDescription') -Name 'problem'
        $type = ConvertTo-SignalResourceType -Text (Get-SignalMember -InputObject $properties -Name 'impactedField')
        $severity = Get-SignalSeverity -Impact (Get-SignalMember -InputObject $properties -Name 'impact') -Table $script:AdvisorImpactSeverity
        $row.Add([pscustomobject]@{
                Rank       = [int]$script:SeverityRank[$severity]
                SortFirst  = $(if ($problem -is [string]) { $problem } else { '' })
                SortSecond = $(if ($null -ne $type) { $type } else { '' })
                Order      = $row.Count
                Severity   = $severity
                Problem    = $problem
                Type       = $type
            })
    }

    $sorted = Get-SignalOrderedRow -Row $row.ToArray()
    $position = 0
    foreach ($entry in $sorted) {
        $position++
        $title = ConvertTo-SignalTitle -Text $entry.Problem -Fallback $script:AdvisorTitleFallback -Position $position
        if ($null -ne $entry.Type) { $title = $title + ' (' + $entry.Type + ')' }
        $Plan.Finding.Add(@{
                id       = $script:AdvisorIdPrefix + $position.ToString($script:Invariant)
                severity = $entry.Severity
                category = $script:FindingCategoryAvailability
                title    = $title
            })
    }

    $scope = @{ unit = $script:UnitRecommendation; total = ($row.Count + $unreadable); inspected = $row.Count; skipped = 0; timedOut = 0; failed = $unreadable }
    $reason = Add-SignalCut -Scope $scope -Cut $read.Cut -NewUnit
    if ($null -eq $reason -and $unreadable -gt 0) { $reason = $script:ReasonInputFormat }
    $Plan.Scope = $scope
    if ($null -ne $reason) {
        $Plan.State = $script:CoveragePartial
        $Plan.Reason = $reason
    }
}

function Read-SecureScoreSignal {
    # The read of secure-score-signal: the list of the secure scores of the subscription up to the item named ascScore (at most 5 pages), and one info finding of the category compliance that states the score, the
    # maximum and the percent, which is computed from the two numbers and rounded to one decimal with ties to the even digit; the field percentage of the answer is never read (it is a fraction, not a percent). The
    # numbers have to be numbers, the maximum above zero and not above the ceiling, the score from zero to the maximum: anything else, a list with no such item and an answer that is no list is
    # unavailable(input-format). When the item was not seen because a cut ended the read, the result is partial with the reason of the cut and nothing inspected; when it was seen, a later cut never matters.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$Plan, [Parameter(Mandatory)][pscustomobject]$Context)

    $path = Get-SignalRequestPath -Context $Context -Suffix $script:SecureScorePathSuffix
    $Plan.Source.Add($script:SecureScoreSourceName + '@' + $script:SecureScoreApiVersion)
    $read = Read-SignalList -Context $Context -Path $path -ApiVersion $script:SecureScoreApiVersion -MaxPage $script:SecureScoreMaxPages -MaxItem $script:MaxItems -StopName $script:SecureScoreItemName
    $Plan.State = $script:CoverageUnavailable
    $Plan.Reason = $script:ReasonInputFormat
    if ($read.Pages -eq 0) { return }
    $item = Get-SignalNamedItem -List $read.Item -Name $script:SecureScoreItemName
    if ($null -eq $item) {
        if ($null -eq $read.Cut) { return }
        $scope = @{ unit = $script:UnitScore; total = 1; inspected = 0; skipped = 0; timedOut = 0; failed = 0 }
        $Plan.Reason = Add-SignalCut -Scope $scope -Cut $read.Cut
        $Plan.Scope = $scope
        $Plan.State = $script:CoveragePartial
        return
    }

    $score = Get-SignalMember -InputObject (Get-SignalMember -InputObject $item -Name 'properties') -Name 'score'
    $current = ConvertTo-ScanDouble -Value (Get-SignalMember -InputObject $score -Name 'current')
    $max = ConvertTo-ScanDouble -Value (Get-SignalMember -InputObject $score -Name 'max')
    if ($null -eq $current -or $null -eq $max -or $max -le 0 -or $max -gt $script:ScoreCeiling -or $current -lt 0 -or $current -gt $max) { return }
    $currentNumber = [decimal]$current
    $maxNumber = [decimal]$max
    $percent = [System.Math]::Round($currentNumber * $script:PercentScale / $maxNumber, $script:PercentDecimals, [System.MidpointRounding]::ToEven)
    $title = $script:ScoreTitlePrefix + $currentNumber.ToString($script:ScoreNumberFormat, $script:Invariant) + ' of ' + $maxNumber.ToString($script:ScoreNumberFormat, $script:Invariant) + ' (' + $percent.ToString($script:PercentFormat, $script:Invariant) + ' percent)'
    $Plan.Finding.Add(@{ id = $script:SecureScoreFindingId; severity = $script:SeverityInfo; category = $script:FindingCategoryCompliance; title = $title })
    $Plan.Scope = @{ unit = $script:UnitScore; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
    $Plan.State = $script:CoverageComplete
    $Plan.Reason = $null
}

function Test-SignalInstant {
    # True for an instant: a [datetime] or a [datetimeoffset] (what ConvertFrom-Json makes of an ISO 8601 text), or a text that is ISO 8601 with a time and a zone and names a real date and time. The value is never copied.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime] -or $Value -is [datetimeoffset]) { return $true }
    if ($Value -isnot [string] -or -not [regex]::IsMatch($Value, $script:InstantPattern)) { return $false }
    $parsed = [datetimeoffset]::MinValue
    [datetimeoffset]::TryParse($Value, $script:Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)
}

function ConvertFrom-SignalBenchmark {
    # The rows of a parsed benchmark file, or $null when the file is not of the one format: the exact schema text, an instant in assessedAt, a source that is text when it is there, and an items list whose every
    # item is a record with a text id and title (not empty and not white space only), an impact of high, medium or low and a status of compliant, non-compliant or not-assessed, all compared ordinally. A member that
    # the format does not define is ignored and never copied. A recognised file with no item gives an empty list, which is not $null.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Tree)

    if (-not (Test-SignalRecord -Value $Tree)) { return $null }
    $schema = Get-SignalMember -InputObject $Tree -Name 'schema'
    if ($schema -isnot [string] -or -not [string]::Equals($schema, $script:WaraSchema, [System.StringComparison]::Ordinal)) { return $null }
    if (-not (Test-SignalInstant -Value (Get-SignalMember -InputObject $Tree -Name 'assessedAt'))) { return $null }
    $source = Get-SignalMember -InputObject $Tree -Name 'source'
    if ($null -ne $source -and $source -isnot [string]) { return $null }
    $items = Get-SignalMember -InputObject $Tree -Name 'items'
    if ($items -isnot [System.Collections.IList]) { return $null }
    $row = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $items) {
        if (-not (Test-SignalRecord -Value $item)) { return $null }
        $id = Get-SignalMember -InputObject $item -Name 'id'
        $title = Get-SignalMember -InputObject $item -Name 'title'
        $impact = Get-SignalMember -InputObject $item -Name 'impact'
        $status = Get-SignalMember -InputObject $item -Name 'status'
        if ($id -isnot [string] -or [string]::IsNullOrWhiteSpace($id) -or $title -isnot [string] -or [string]::IsNullOrWhiteSpace($title)) { return $null }
        if ($impact -isnot [string] -or -not $script:WaraImpactSeverity.ContainsKey($impact)) { return $null }
        if ($status -isnot [string] -or -not $script:WaraStatusSet.Contains($status)) { return $null }
        $row.Add([pscustomobject]@{ Id = $id; Title = $title; Impact = $impact; Status = $status })
    }
    , $row.ToArray()
}

function Get-SignalFileLength {
    # The length in bytes of a file, asked from the file system before the file is opened, or $null when the path names no file (a path that is missing and a folder).
    [CmdletBinding()]
    [OutputType([System.Nullable[long]])]
    param([Parameter(Mandatory)][string]$Path)

    $info = [System.IO.FileInfo]::new($Path)
    if (-not $info.Exists) { return $null }
    $info.Length
}

function Read-SignalFileText {
    # The text of a file, read as strict UTF-8 (bytes that are no UTF-8 throw) with one leading byte order mark dropped, or $null when the file holds more bytes than the bound: at most the bound and one byte more
    # are read, so a file that grew since its length was asked for is never read whole. The file is opened for reading and never written.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][int]$MaxByte)

    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $buffer = [byte[]]::new($MaxByte + 1)
        $count = 0
        while ($count -lt $buffer.Length) {
            $got = $stream.Read($buffer, $count, $buffer.Length - $count)
            if ($got -le 0) { break }
            $count += $got
        }
        if ($count -gt $MaxByte) { return $null }
        $text = $script:Utf8Strict.GetString($buffer, 0, $count)
    }
    finally { $stream.Dispose() }
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { return $text.Substring(1) }
    $text
}

function Resolve-SignalResultPath {
    # The path as the file system names it: a relative path is taken from the current location of the session (the .NET file calls use the directory of the process, which is not the same), a drive of the session is
    # turned into the path that it stands for, and a provider path such as FileSystem::\\server\share is turned into the UNC path that it names, so that the rule for the network sees it.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Test-SignalNetworkDrive {
    # True when the system says that the drive of a path is a network drive (a mapped share): the benchmark module never reads the network. A path with no root, and a drive that cannot be looked at, are not one.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)

    try {
        $root = [System.IO.Path]::GetPathRoot($Path)
        if ([string]::IsNullOrEmpty($root)) { return $false }
        [System.IO.DriveInfo]::new($root).DriveType -eq [System.IO.DriveType]::Network
    }
    catch { $false }
}

function Get-SignalBenchmarkRow {
    # Reads the benchmark file at the path that the options gave. The path is resolved and a path on the network is refused before anything is opened (Kind network); the length is asked before the file is opened and
    # has to be inside the bound; the text is read as strict UTF-8 and parsed, and the tree has to be of the one format. Whatever else goes wrong with the file (a missing file, a folder, a file that cannot be
    # opened, one that is too large, that is no UTF-8 or no JSON or is not of the format) is Kind unreadable, with no text of the failure.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ResultPath)

    $unreadable = [pscustomobject]@{ Kind = $script:BenchmarkUnreadable; Row = $null }
    try {
        $resolved = Resolve-SignalResultPath -Path $ResultPath
        if ((Test-SignalNetworkPath -Text $resolved) -or (Test-SignalNetworkDrive -Path $resolved)) { return [pscustomobject]@{ Kind = $script:BenchmarkNetwork; Row = $null } }
        $length = Get-SignalFileLength -Path $resolved
        if ($null -eq $length -or $length -gt $script:MaxFileBytes) { return $unreadable }
        $text = Read-SignalFileText -Path $resolved -MaxByte $script:MaxFileBytes
        if ($null -eq $text) { return $unreadable }
        $row = ConvertFrom-SignalBenchmark -Tree (ConvertFrom-Json -InputObject $text)
        if ($null -eq $row) { return $unreadable }
        [pscustomobject]@{ Kind = $script:BenchmarkOk; Row = $row }
    }
    catch { $unreadable }
}

function Read-WaraSignal {
    # The read of wara-benchmark: the file at the path of the options, never written and never fetched from the network. A path on the network is unavailable(customer-config); a file that is missing, too large,
    # unreadable or not of the one format is unavailable(input-format) for the whole file. Each non-compliant item is one finding (the id wara-<n> in the order of Get-SignalOrderedRow, the category availability, a
    # severity that is never above medium, a title under the title rule); the id, the source and the instant of the file are never copied. A compliant and a non-compliant item are inspected and a not-assessed item
    # is skipped, so that each lowers the fraction: partial with the reason not-assessed.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$Plan, [Parameter(Mandatory)][string]$ResultPath)

    $Plan.State = $script:CoverageUnavailable
    $Plan.Reason = $script:ReasonInputFormat
    $file = Get-SignalBenchmarkRow -ResultPath $ResultPath
    if ($file.Kind -ceq $script:BenchmarkNetwork) {
        $Plan.Reason = $script:ReasonCustomerConfig
        return
    }
    if ($file.Kind -cne $script:BenchmarkOk) { return }

    $found = [System.Collections.Generic.List[object]]::new()
    $inspected = 0
    $notAssessed = 0
    foreach ($entry in $file.Row) {
        if ($entry.Status -ceq $script:WaraStatusNotAssessed) {
            $notAssessed++
            continue
        }
        $inspected++
        if ($entry.Status -cne $script:WaraStatusNonCompliant) { continue }
        $severity = Get-SignalSeverity -Impact $entry.Impact -Table $script:WaraImpactSeverity
        $found.Add([pscustomobject]@{ Rank = [int]$script:SeverityRank[$severity]; SortFirst = $entry.Title; SortSecond = $entry.Id; Order = $found.Count; Severity = $severity; Title = $entry.Title })
    }
    $sorted = Get-SignalOrderedRow -Row $found.ToArray()
    $position = 0
    foreach ($entry in $sorted) {
        $position++
        $title = ConvertTo-SignalTitle -Text $entry.Title -Fallback $script:WaraTitleFallback -Position $position
        $Plan.Finding.Add(@{
                id       = $script:WaraIdPrefix + $position.ToString($script:Invariant)
                severity = $entry.Severity
                category = $script:FindingCategoryAvailability
                title    = $title
            })
    }
    $Plan.Scope = @{ unit = $script:UnitItem; total = ($inspected + $notAssessed); inspected = $inspected; skipped = $notAssessed; timedOut = 0; failed = 0 }
    $Plan.State = $script:CoverageComplete
    $Plan.Reason = $null
    if ($notAssessed -gt 0) {
        $Plan.State = $script:CoveragePartial
        $Plan.Reason = $script:ReasonNotAssessed
    }
}

function Invoke-SignalRun {
    # The whole run of one module. In order: the options (unavailable(customer-config) when one cannot be used), -Preflight (the one row, no call, nothing written) and the read, where the failure policy turns
    # whatever it throws into a result. Nothing is thrown out of a module, a null for the options is no option, and the output is exactly one object.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ModuleId,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][hashtable]$Option,
        [switch]$Preflight
    )

    $given = $Option
    if ($null -eq $given) { $given = @{} }
    $parsed = Get-SignalOption -Option $given -ModuleId $ModuleId
    if ($Preflight) { return Get-SignalPreflight -Parsed $parsed }
    $started = Get-SignalNow
    $plan = Initialize-SignalPlan -ModuleId $ModuleId
    if ($null -ne $parsed.Problem) {
        $plan.State = $script:CoverageUnavailable
        $plan.Reason = $script:ReasonCustomerConfig
        return Complete-SignalRun -Plan $plan -Started $started
    }
    try {
        switch -CaseSensitive ($ModuleId) {
            $script:AdvisorModuleId { Read-AdvisorSignal -Plan $plan -Context $Context }
            $script:SecureScoreModuleId { Read-SecureScoreSignal -Plan $plan -Context $Context }
            $script:WaraModuleId { Read-WaraSignal -Plan $plan -ResultPath $parsed.ResultPath }
        }
    }
    catch { Resolve-SignalFailure -Plan $plan -Failure $_.Exception }
    Complete-SignalRun -Plan $plan -Started $started
}

function Invoke-AdvisorSignal {
    <#
    .SYNOPSIS
        The whole run of the module advisor-signal: the reliability recommendations of Azure Advisor.

    .DESCRIPTION
        Returns one stage-module result for the stage score. It reads the recommendations of the category HighAvailability of the subscription of the context with GET calls through Invoke-ScanAzRest, page by page (at
        most 500 items and 50 pages), and writes one finding for each: the id advisor-<n>, the category availability, a severity of medium, low or info (never above medium) and a title that is the problem text,
        when it is plain text, with the resource type in brackets. No name and no id of a resource or of a recommendation is copied. A 403 is unavailable(role) with one info finding that names the built-in
        role Reader at the scope of the subscription, the deadline is unavailable(timeout) (partial(timeout) when a page was read), a link still open at a bound is partial(item-limit), an item that cannot be
        read makes the result partial(input-format), and every other failure is unavailable(engine-error) with no text of the failure. -WhatIf is not looked at: the module only reads. -Preflight returns the one
        prerequisite row and makes no call.

    .PARAMETER Context
        The stage context of the score stage (SubscriptionId and DeadlineUtc are read).

    .PARAMETER Options
        timeoutMinutes (a whole number from 1 to 240; it is checked and not used: the deadline is the one of the context).

    .PARAMETER Preflight
        Returns the prerequisite row and does nothing else.

    .EXAMPLE
        Invoke-AdvisorSignal -Context $context -Options @{}
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-SignalRun -ModuleId $script:AdvisorModuleId -Context $Context -Option $Options -Preflight:$Preflight
}

function Invoke-SecureScoreSignal {
    <#
    .SYNOPSIS
        The whole run of the module secure-score-signal: the Defender for Cloud secure score of the subscription.

    .DESCRIPTION
        Returns one stage-module result for the stage score. It reads the list of the secure scores of the subscription of the context with GET calls through Invoke-ScanAzRest (at most 5 pages), takes the item named
        ascScore and writes one info finding of the category compliance with the id secure-score that states the score, the maximum and the percent (computed from the two numbers: the field percentage is never
        read). It sets no threshold and adds no measurement. A 403 is unavailable(role) with one info finding that names the built-in role Reader at the scope of the subscription, a list with no item named ascScore,
        numbers that are no score and an answer that is no list are unavailable(input-format), the deadline is unavailable(timeout) (partial(timeout) when pages were read and the item was not among them), and every
        other failure is unavailable(engine-error) with no text of the failure. -WhatIf is not looked at: the module only reads. -Preflight returns the one prerequisite row and makes no call.

    .PARAMETER Context
        The stage context of the score stage (SubscriptionId and DeadlineUtc are read).

    .PARAMETER Options
        timeoutMinutes (a whole number from 1 to 240; it is checked and not used: the deadline is the one of the context).

    .PARAMETER Preflight
        Returns the prerequisite row and does nothing else.

    .EXAMPLE
        Invoke-SecureScoreSignal -Context $context -Options @{}
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-SignalRun -ModuleId $script:SecureScoreModuleId -Context $Context -Option $Options -Preflight:$Preflight
}

function Invoke-WaraBenchmark {
    <#
    .SYNOPSIS
        The whole run of the module wara-benchmark: a Well-Architected review that the customer exported to a file.

    .DESCRIPTION
        Returns one stage-module result for the stage score. It reads the file at Options.resultPath, at most 5 MiB, as strict UTF-8, and recognises one format only: forge-benchmark-summary/1 (schema, assessedAt, source and
        items with id, title, impact and status). The file is only read: never written, never fetched from the network (a UNC path, a path with a scheme separator and a file of a network drive are
        unavailable(customer-config)), and Well-Architected Review is never run or bundled. Each non-compliant item is one finding (the id wara-<n>, the category availability, a severity of medium, low or info:
        never above medium, a title under the title rule); the id of an item, the source and the instant are never copied. A not-assessed item lowers the fraction of the coverage: partial with the reason
        not-assessed. A file that is missing, too large, unreadable or not of the format is unavailable(input-format) for the whole file; no path is unavailable(customer-config). The module calls no API. -WhatIf is
        not looked at: the module only reads. -Preflight returns the one prerequisite row and opens no file.

    .PARAMETER Context
        The stage context of the score stage (it is not read: the module reads one file).

    .PARAMETER Options
        resultPath (the path of the file; no default) and timeoutMinutes (a whole number from 1 to 240; it is checked and not used).

    .PARAMETER Preflight
        Returns the prerequisite row and does nothing else.

    .EXAMPLE
        Invoke-WaraBenchmark -Context $context -Options @{ resultPath = 'C:\exports\benchmark.json' }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    Invoke-SignalRun -ModuleId $script:WaraModuleId -Context $Context -Option $Options -Preflight:$Preflight
}

Export-ModuleMember -Function Invoke-WaraBenchmark, Invoke-AdvisorSignal, Invoke-SecureScoreSignal
