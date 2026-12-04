#Requires -Version 7.4

# The service model that the generic restore-provider suite (suite v2) adds to the fake of ARM. FakeArm.ps1 dot-sources this file; it holds only
# functions and is additive and opt-in: a fake that was never given an action, a state, a sequence, a time token or a clock behaves exactly as it did before.
#
# What it models, on top of GET, PUT and DELETE of FakeArm.ps1:
#   - PATCH of a resource (a merge: its tags and its properties) and of the tags API of a resource (a merge: no other operation is modelled);
#   - POST actions: what the service does on its side when a POST arrives (it makes resources, takes resources away, changes the state, runs a hook, answers);
#   - state variables, so that a canned read can depend on what the provider did (a pending test failover after the start, none after the cleanup);
#   - canned reads that answer a list of bodies in turn, and time tokens ({{now}}, {{now+30s}}, {{now-2h}}) that the fake clock expands at answer time;
#   - the listing of a resource type of a group (GET <group>/providers/<namespace>/<type>), with the properties.timeCreated that the service stamps;
#   - one fake clock for the provider's session and for the fake service (Install-FakeArmClock).
# A POST that no action and no canned answer matches is still a call that the fake does not model.

Set-StrictMode -Version Latest

function Resolve-FakeArmUrl {
    <#
    .SYNOPSIS
        The url of a call as the fake models it. A relative url (a path, as the wrapper builds it from a resource id) comes back as it is. An absolute url of the ARM host (https, management.azure.com,
        an optional :443, the scheme and the host in any letter case) comes back as its path and query, which is how the real client of Site Recovery builds every call. Any other absolute url
        (another host, a host that only starts with the ARM host, user information, another port, another scheme) is refused: the fake is an ARM-only fake. Only the start of the text is read, so a
        host that appears in the query of a relative url, or after the ARM host, is nothing.

    .OUTPUTS
        {Ok, Absolute, Url, Reason}: Url is the path and query when Ok, and Reason says which host was refused (never its user information).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$Url)

    $text = [string]$Url
    $match = [regex]::Match($text, '^(?<scheme>[A-Za-z][A-Za-z0-9+.-]*)://(?<authority>[^/?#]*)(?<rest>[\s\S]*)\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $match.Success) { return [pscustomobject]@{ Ok = $true; Absolute = $false; Url = $text; Reason = '' } }
    $authority = $match.Groups['authority'].Value
    $hostText = $authority
    if ($hostText.EndsWith(':443', [System.StringComparison]::Ordinal)) { $hostText = $hostText.Substring(0, $hostText.Length - 4) }
    $isHttps = [string]::Equals($match.Groups['scheme'].Value, 'https', [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $isHttps -or -not [string]::Equals($hostText, 'management.azure.com', [System.StringComparison]::OrdinalIgnoreCase)) {
        $shown = $authority.Substring($authority.LastIndexOf('@') + 1)
        return [pscustomobject]@{ Ok = $false; Absolute = $true; Url = $text; Reason = ('{0}://{1}' -f $match.Groups['scheme'].Value, $shown) }
    }
    $rest = $match.Groups['rest'].Value
    if ($rest.Length -eq 0 -or $rest[0] -ne '/') { $rest = '/' + $rest }
    [pscustomobject]@{ Ok = $true; Absolute = $true; Url = $rest; Reason = '' }
}

function Get-FakeArmNow {
    <#
    .SYNOPSIS
        The instant that the fake service reads: the fake clock of the arm when it has one, the real UTC clock otherwise.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][pscustomobject]$Arm)

    $clock = $Arm.Clock
    if ($null -eq $clock) { return [datetime]::UtcNow }
    ([datetime]$clock.Base).AddSeconds([double]$clock.OffsetSeconds)
}

function New-FakeArmClock {
    <#
    .SYNOPSIS
        A fake clock: it starts at the real UTC now and moves only when the provider sleeps (Install-FakeArmClock).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    [pscustomobject]@{ Base = [datetime]::UtcNow; OffsetSeconds = [double]0; Sleeps = [System.Collections.Generic.List[double]]::new() }
}

function Expand-FakeArmTimeToken {
    <#
    .SYNOPSIS
        Replaces the time tokens of a canned body with the instant of the fake clock: {{now}}, {{now+30s}}, {{now-2h}} (units s, m, h and d, up to five digits)
        become an ISO 8601 UTC text with seven fraction digits. A body without a token comes back as it is.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [AllowNull()][AllowEmptyString()][string]$Text
    )

    if ([string]::IsNullOrEmpty($Text) -or $Text.IndexOf('{{now', [System.StringComparison]::Ordinal) -lt 0) { return $Text }
    $now = Get-FakeArmNow -Arm $Arm
    $block = {
        param($match)
        $instant = $now
        if ($match.Groups['unit'].Success) {
            $amount = [double][int]::Parse($match.Groups['n'].Value, [System.Globalization.CultureInfo]::InvariantCulture)
            if ([string]::Equals($match.Groups['sign'].Value, '-', [System.StringComparison]::Ordinal)) { $amount = -$amount }
            switch -CaseSensitive ($match.Groups['unit'].Value) {
                's' { $instant = $now.AddSeconds($amount) }
                'm' { $instant = $now.AddMinutes($amount) }
                'h' { $instant = $now.AddHours($amount) }
                'd' { $instant = $now.AddDays($amount) }
            }
        }
        $instant.ToString('yyyy-MM-dd\THH:mm:ss.fffffff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
    }.GetNewClosure()
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator]$block
    [regex]::Replace($Text, '\{\{now(?:(?<sign>[+-])(?<n>[0-9]{1,5})(?<unit>[smhd]))?\}\}', $evaluator, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Test-FakeArmWhen {
    <#
    .SYNOPSIS
        Whether every state variable that a condition names has the value that it names (compared ordinally); a variable that was never set reads as the empty
        text, and no condition at all holds.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [AllowNull()][object]$When
    )

    if ($null -eq $When) { return $true }
    foreach ($name in @($When.Keys)) {
        $actual = ''
        if ($Arm.State.ContainsKey([string]$name)) { $actual = $Arm.State[[string]$name] }
        if (-not [string]::Equals($actual, [string]$When[$name], [System.StringComparison]::Ordinal)) { return $false }
    }
    $true
}

function Add-FakeArmPost {
    <#
    .SYNOPSIS
        An action of the service: what happens when a POST whose url matches a pattern arrives. The action fires only while its condition holds (else the service
        refuses the POST); it makes the resources of Creates (no tags unless it gives some, systemData.createdAt and properties.timeCreated from the fake clock; a
        resource that is there is left as it is), takes away the resources of Removes and, with RemovesCreated, every resource that an action made, changes the state
        variables of Set, runs the POST hooks and answers with Answer (else a canned POST answer, else nothing, as az prints for a 202).

    .DESCRIPTION
        Creates holds ids or objects {Id, Properties, Tags, MustBeTagged}. CoveredBy {Kind, ResourceId} names the cleanup ref that stands for the resources of the
        action, SourceTrigger says that the POST legitimately addresses a source scope (the restore trigger addressed to the vault), MaxPerCall is the most that the
        provider may send the POST in one call (0: no limit) and Repeatable lets a second call send it again. The suite reads these; the fake only keeps them.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Pattern,
        [System.Collections.IDictionary]$When,
        [System.Collections.IDictionary]$Set,
        [AllowNull()][object]$Answer = $null,
        [AllowEmptyCollection()][object[]]$Creates = @(),
        [AllowEmptyCollection()][string[]]$Removes = @(),
        [switch]$RemovesCreated,
        [System.Collections.IDictionary]$CoveredBy,
        [switch]$SourceTrigger,
        [ValidateRange(0, 1000)][int]$MaxPerCall = 0,
        [switch]$Repeatable,
        [ValidateRange(400, 599)][int]$RefusalStatus = 409,
        [string]$RefusalCode = 'Conflict'
    )

    $made = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Creates)) {
        $id = $null
        $property = $null
        $tag = $null
        $mustBeTagged = $false
        if ($entry -is [string]) { $id = $entry }
        elseif ($entry -is [System.Collections.IDictionary]) {
            $id = [string]$entry['Id']
            if ($entry.Contains('Properties')) { $property = $entry['Properties'] }
            if ($entry.Contains('Tags')) { $tag = $entry['Tags'] }
            if ($entry.Contains('MustBeTagged')) { $mustBeTagged = ($entry['MustBeTagged'] -eq $true) }
        }
        else {
            $id = [string]$entry.Id
            $property = $entry.Properties
            $tag = $entry.Tags
            $mustBeTagged = ($entry.MustBeTagged -eq $true)
        }
        $made.Add([pscustomobject]@{ Id = $id; Properties = $property; Tags = $tag; MustBeTagged = $mustBeTagged })
    }
    $action = [pscustomobject]@{
        Name           = $Name
        Pattern        = $Pattern
        When           = $When
        Set            = $Set
        Answer         = $(if ($null -ne $Answer) { [string]$Answer } else { $null })
        Creates        = $made.ToArray()
        Removes        = @($Removes)
        RemovesCreated = [bool]$RemovesCreated
        CoveredBy      = $CoveredBy
        SourceTrigger  = [bool]$SourceTrigger
        MaxPerCall     = $MaxPerCall
        Repeatable     = [bool]$Repeatable
        RefusalStatus  = $RefusalStatus
        RefusalCode    = $RefusalCode
        Fired          = 0
    }
    $Arm.Posts.Add($action)
    $action
}

function Get-FakeArmPostAction {
    <#
    .SYNOPSIS
        The actions whose pattern matches a url (letter case ignored), in the order in which they were added, whether or not their condition holds.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][string]$Url)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    @($Arm.Posts.ToArray() | Where-Object { [regex]::IsMatch($Url, $_.Pattern, $options) })
}

function Test-FakeArmPostIsWrite {
    <#
    .SYNOPSIS
        Whether a POST is a write: only when the arm was given a list of read-only POST patterns (possibly empty), and then every POST whose url matches none of them.
        An arm with no such list (ReadOnlyPost is null) reads a POST as no write, as before.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][string]$Url)

    $property = $Arm.PSObject.Properties['ReadOnlyPost']
    if ($null -eq $property -or $null -eq $property.Value) { return $false }
    $list = $property.Value
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    foreach ($pattern in @($list)) { if ([regex]::IsMatch($Url, [string]$pattern, $options)) { return $false } }
    $true
}

function Find-FakeArmCannedEntry {
    <#
    .SYNOPSIS
        The first canned entry of the method whose pattern matches the url (letter case ignored) and whose condition on the state holds, or $null. Nothing is consumed: a list of bodies does not move.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Url
    )

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    foreach ($canned in $Arm.Responses) {
        if (-not [string]::Equals($canned.Method, $Method, [System.StringComparison]::Ordinal)) { continue }
        if (-not [regex]::IsMatch($Url, $canned.Pattern, $options)) { continue }
        $when = $canned.PSObject.Properties['When']
        if ($null -ne $when -and -not (Test-FakeArmWhen -Arm $Arm -When $when.Value)) { continue }
        return $canned
    }
    $null
}

function Select-FakeArmResponse {
    <#
    .SYNOPSIS
        The canned answer of a read or a POST: the first entry of the method whose pattern matches the url and whose condition on the state holds. An entry with a
        list of bodies answers them in turn, one per matching call, and the last repeats. The time tokens of the body are expanded.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Url
    )

    $canned = Find-FakeArmCannedEntry -Arm $Arm -Method $Method -Url $Url
    if ($null -ne $canned) {
        $body = $canned.Body
        $bodies = $canned.PSObject.Properties['Bodies']
        if ($null -ne $bodies -and $null -ne $bodies.Value) {
            $list = @($bodies.Value)
            $body = $list[[math]::Min([int]$canned.Used, $list.Count - 1)]
            $canned.Used = [int]$canned.Used + 1
        }
        return [pscustomobject]@{ Found = $true; Body = (Expand-FakeArmTimeToken -Arm $Arm -Text ([string]$body)) }
    }
    [pscustomobject]@{ Found = $false; Body = $null }
}

function ConvertFrom-FakeArmJsonElement {
    <#
    .SYNOPSIS
        A JSON element as ordered tables, arrays, strings, numbers and booleans, and no date: a text that looks like a date stays text, which ConvertFrom-Json would
        turn into a [datetime] and lose.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    switch ($Element.ValueKind) {
        'Object' {
            $table = [ordered]@{}
            foreach ($member in $Element.EnumerateObject()) { $table[$member.Name] = ConvertFrom-FakeArmJsonElement -Element $member.Value }
            $table
        }
        'Array' {
            $list = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Element.EnumerateArray()) { $list.Add((ConvertFrom-FakeArmJsonElement -Element $item)) }
            , $list.ToArray()
        }
        'String' { $Element.GetString() }
        'True' { $true }
        'False' { $false }
        'Null' { $null }
        'Number' {
            $whole = [long]0
            if ($Element.TryGetInt64([ref]$whole)) { $whole } else { $Element.GetDouble() }
        }
    }
}

function ConvertTo-FakeArmTagTable {
    <#
    .SYNOPSIS
        The members of a JSON object as tag names and values: a text is kept as the text that was sent (a date-like expiry stays text) and any other value as its
        raw JSON.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $tag = @{}
    foreach ($entry in $Element.EnumerateObject()) {
        $tag[$entry.Name] = $(if ($entry.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $entry.Value.GetString() } else { $entry.Value.GetRawText() })
    }
    $tag
}

function Get-FakeArmBodyTag {
    <#
    .SYNOPSIS
        The tags of a request body (its top-level tags object) as names and texts, or $null when the body has none.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$BodyText)

    $tag = $null
    $document = [System.Text.Json.JsonDocument]::Parse($BodyText)
    try {
        foreach ($member in $document.RootElement.EnumerateObject()) {
            if (-not [string]::Equals($member.Name, 'tags', [System.StringComparison]::Ordinal) -or $member.Value.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { continue }
            $tag = ConvertTo-FakeArmTagTable -Element $member.Value
        }
    }
    finally { $document.Dispose() }
    $tag
}

function Merge-FakeArmProperty {
    <#
    .SYNOPSIS
        A merge patch of one table into another: a member of the patch replaces the member of the target, two tables merge member by member, and a null removes the member.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Target,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Patch
    )

    foreach ($name in @($Patch.Keys)) {
        $value = $Patch[$name]
        if ($null -eq $value) {
            if ($Target.Contains($name)) { $Target.Remove($name) }
            continue
        }
        if ($value -is [System.Collections.IDictionary] -and $Target.Contains($name) -and $Target[$name] -is [System.Collections.IDictionary]) {
            Merge-FakeArmProperty -Target $Target[$name] -Patch $value
            continue
        }
        $Target[$name] = $value
    }
}

function ConvertTo-FakeArmTagsBody {
    <#
    .SYNOPSIS
        The answer of the tags API for a resource, as the fake gives it to a GET and to a PATCH.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [Parameter(Mandatory)][string]$Key
    )

    $tags = [ordered]@{}
    foreach ($name in $Resource.Tags.Keys) { $tags[[string]$name] = $Resource.Tags[$name] }
    ConvertTo-Json -InputObject ([ordered]@{ id = ($Key + '/providers/Microsoft.Resources/tags/default'); name = 'default'; type = 'Microsoft.Resources/tags'; properties = [ordered]@{ tags = $tags } }) -Depth 6 -Compress
}

function Set-FakeArmResourceTag {
    <#
    .SYNOPSIS
        Merges tags into the tags of a resource of the fake: the names given are added and overwritten, and none is removed (a tag-only change is a merge, never a replacement). The
        moment of the change is kept in TaggedAt.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Tag
    )

    foreach ($name in @($Tag.Keys | Sort-Object)) { $Resource.Tags[[string]$name] = [string]$Tag[$name] }
    $Resource.HasTags = $true
    $Resource.TaggedAt = [datetime]::UtcNow
}

function Set-FakeArmPatch {
    <#
    .SYNOPSIS
        A PATCH of a resource that is there: a merge. The body of a resource PATCH may carry tags (their names are added or overwritten, none is removed) and
        properties (merged member by member, a null removes a member); the body of a tags API PATCH carries operation (Merge, by default: the only operation that is modelled) and
        properties.tags. Nothing is replaced or created, and any other member of the body is ignored, as it is for a PUT. Returns {Ok, NotModelled, Reason}: a body that is not an object
        gives Ok false, and a tags API operation other than Merge gives NotModelled, because a tag-only change is a merge and the fake models no other (the caller refuses it as a call
        that is not modelled).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [Parameter(Mandatory)][string]$BodyText,
        [switch]$TagsApi
    )

    $document = [System.Text.Json.JsonDocument]::Parse($BodyText)
    try {
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return [pscustomobject]@{ Ok = $false; NotModelled = $false; Reason = 'the body is not an object' } }
        if ($TagsApi) {
            $operation = 'Merge'
            $tag = @{}
            foreach ($member in $root.EnumerateObject()) {
                if ([string]::Equals($member.Name, 'operation', [System.StringComparison]::Ordinal) -and $member.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $operation = $member.Value.GetString() }
                if ([string]::Equals($member.Name, 'properties', [System.StringComparison]::Ordinal) -and $member.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                    foreach ($inner in $member.Value.EnumerateObject()) {
                        if ([string]::Equals($inner.Name, 'tags', [System.StringComparison]::Ordinal) -and $inner.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) { $tag = ConvertTo-FakeArmTagTable -Element $inner.Value }
                    }
                }
            }
            if ($operation -cne 'Merge') { return [pscustomobject]@{ Ok = $false; NotModelled = $true; Reason = 'the operation of the tags API is not Merge, and a merge is the only change of tags that is modelled' } }
            Set-FakeArmResourceTag -Resource $Resource -Tag $tag
            return [pscustomobject]@{ Ok = $true; NotModelled = $false; Reason = '' }
        }
        foreach ($member in $root.EnumerateObject()) {
            if ([string]::Equals($member.Name, 'tags', [System.StringComparison]::Ordinal) -and $member.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                Set-FakeArmResourceTag -Resource $Resource -Tag (ConvertTo-FakeArmTagTable -Element $member.Value)
            }
            if ([string]::Equals($member.Name, 'properties', [System.StringComparison]::Ordinal) -and $member.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                $patch = ConvertFrom-FakeArmJsonElement -Element $member.Value
                Merge-FakeArmProperty -Target $Resource.Properties -Patch $patch
            }
        }
        [pscustomobject]@{ Ok = $true; NotModelled = $false; Reason = '' }
    }
    finally { $document.Dispose() }
}

function Set-FakeArmProvisioningState {
    <#
    .SYNOPSIS
        The state that the service stamps on a resource it makes while the scenario runs (the provisioningState of the model): properties.<member> = <value>, for services whose resources
        are not ready when they are made and are read until they say so. A fake that was given no stamp changes nothing. A value that the body of a PUT brought is replaced, because the
        service owns that member; KeepExisting leaves the value that the fixture gave the resource of an action. The suite v2.4 adds the stamps of one kind of resource (model.provisioningStates), applied after the single
        stamp in the order of the list.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][pscustomobject]$Resource,
        [switch]$KeepExisting
    )

    $stamp = $Arm.PSObject.Properties['PutStamp']
    $stamps = $Arm.PSObject.Properties['PutStamps']
    $hasEntries = $null -ne $stamps -and $null -ne $stamps.Value -and $stamps.Value.Count -gt 0
    if (($null -eq $stamp -or $null -eq $stamp.Value) -and -not $hasEntries) { return }
    # What the resource held before any stamp: KeepExisting leaves the members that the fixture gave to the resource of an action, whichever stamp would have set them.
    $before = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Resource.Properties.Keys | ForEach-Object { [string]$_ }), [System.StringComparer]::Ordinal)
    if ($null -ne $stamp -and $null -ne $stamp.Value) {
        $member = [string]$stamp.Value.Member
        if (-not ($KeepExisting -and $before.Contains($member))) { $Resource.Properties[$member] = [string]$stamp.Value.Value }
    }
    # The suite v2.4: the stamps of one kind of resource (the id matches the pattern, letter case ignored), after the single stamp, in the order of the list: every entry that matches applies.
    if (-not $hasEntries) { return }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $id = $Resource.Id.TrimEnd('/')
    foreach ($entry in $stamps.Value) {
        if (-not [regex]::IsMatch($id, [string]$entry.Pattern, $options)) { continue }
        $member = [string]$entry.Member
        if ($KeepExisting -and $before.Contains($member)) { continue }
        $Resource.Properties[$member] = [string]$entry.Value
    }
}

function Remove-FakeArmDescendant {
    <#
    .SYNOPSIS
        With the cascadeDelete of the model, the resources below the one that a DELETE removes (an id that starts with its id and a slash) go with it, in the order of their ids, each
        recorded as removed with the stack of that DELETE: the cleanup of the parent is what removes them, and the suite sees that it was the cleanup path. A fake with no cascade does nothing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][pscustomobject]$CallInfo
    )

    $cascade = $Arm.PSObject.Properties['CascadeDelete']
    if ($null -eq $cascade -or $cascade.Value -ne $true) { return }
    $prefix = $Key + '/'
    $below = @($Arm.Resources.Keys | Where-Object { $_.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) } | Sort-Object)
    foreach ($childKey in $below) {
        $null = $Arm.Resources.Remove($childKey)
        $Arm.Removed.Add([pscustomobject]@{ Index = ($Arm.Log.Count - 1); Id = $childKey; Via = $CallInfo.Via; Phase = $CallInfo.Phase })
    }
}

function Invoke-FakeArmPostAction {
    <#
    .SYNOPSIS
        Applies an action of the service for the POST that is being answered, in this order: the resources it creates, the resources it removes, the state it sets and
        the POST hooks. Returns the answer: the text of the action, else a canned POST answer, else nothing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][pscustomobject]$Action,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][pscustomobject]$CallInfo,
        [switch]$NoAnswer
    )

    $callIndex = $Arm.Log.Count - 1
    $now = Get-FakeArmNow -Arm $Arm
    $Action.Fired = $Action.Fired + 1
    foreach ($entry in $Action.Creates) {
        $key = $entry.Id.TrimEnd('/')
        if ($Arm.Resources.ContainsKey($key)) { continue }
        $tag = $null
        if ($null -ne $entry.Tags) { $tag = @{}; foreach ($name in @($entry.Tags.Keys)) { $tag[[string]$name] = [string]$entry.Tags[$name] } }
        $property = [ordered]@{}
        if ($null -ne $entry.Properties) { foreach ($name in @($entry.Properties.Keys)) { $property[$name] = $entry.Properties[$name] } }
        $created = Add-FakeArmResource -Arm $Arm -Id $entry.Id -Tag $tag -Property $property -CreatedAt $now -StampTimeCreated
        Set-FakeArmProvisioningState -Arm $Arm -Resource $created -KeepExisting
        $tagCopy = [ordered]@{}
        foreach ($name in $created.Tags.Keys) { $tagCopy[[string]$name] = [string]$created.Tags[$name] }
        $Arm.Created.Add([pscustomobject]@{ Index = $callIndex; Id = $key; Tags = $tagCopy; HasTags = $created.HasTags; Origin = 'service'; Phase = $CallInfo.Phase; At = [datetime]::UtcNow; Action = $Action.Name; MustBeTagged = $entry.MustBeTagged })
    }
    $gone = [System.Collections.Generic.List[string]]::new()
    foreach ($id in @($Action.Removes)) { $gone.Add($id.TrimEnd('/')) }
    if ($Action.RemovesCreated) {
        foreach ($made in @($Arm.Created.ToArray() | Where-Object { [string]::Equals($_.Origin, 'service', [System.StringComparison]::Ordinal) })) { $gone.Add([string]$made.Id) }
    }
    foreach ($key in $gone) {
        if (-not $Arm.Resources.ContainsKey($key)) { continue }
        $null = $Arm.Resources.Remove($key)
        $Arm.Removed.Add([pscustomobject]@{ Index = $callIndex; Id = $key; Via = $CallInfo.Via; Phase = $CallInfo.Phase })
    }
    if ($null -ne $Action.Set) { foreach ($name in @($Action.Set.Keys)) { $Arm.State[[string]$name] = [string]$Action.Set[$name] } }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    foreach ($hook in $Arm.Hooks) {
        $method = $hook.PSObject.Properties['Method']
        if ($null -ne $method -and [string]::Equals([string]$method.Value, 'POST', [System.StringComparison]::Ordinal) -and [regex]::IsMatch($Url, $hook.Pattern, $options)) {
            $hook.Fired = $hook.Fired + 1
            $null = & $hook.Action
        }
    }
    if ($NoAnswer) { return }
    if ($null -ne $Action.Answer) { return (Expand-FakeArmTimeToken -Arm $Arm -Text $Action.Answer) }
    $selected = Select-FakeArmResponse -Arm $Arm -Method 'POST' -Url $Url
    if ($selected.Found) { return $selected.Body }
}

function Invoke-FakeArmMethodHook {
    <#
    .SYNOPSIS
        Runs the hooks of a method whose pattern matches the url of a call that has just been applied (the hooks of PATCH: a deadline that passes after the tags were written).
        The hooks of PUT and of POST follow their own calls, where the action of the service has been applied.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Url
    )

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    foreach ($hook in $Arm.Hooks) {
        $hookMethod = $hook.PSObject.Properties['Method']
        if ($null -eq $hookMethod -or -not [string]::Equals([string]$hookMethod.Value, $Method, [System.StringComparison]::Ordinal)) { continue }
        if (-not [regex]::IsMatch($Url, $hook.Pattern, $options)) { continue }
        $hook.Fired = $hook.Fired + 1
        $null = & $hook.Action
    }
}

function Install-FakeArmClock {
    <#
    .SYNOPSIS
        One fake clock for the provider's session and for the fake service. The module is imported plainly (no -Force, so a copy that is loaded keeps its mocks), then
        two of its commands are mocked: the one that reads the time answers the instant of the fake clock, the one that sleeps moves the clock by the seconds it was
        asked for (by one second when it was asked for none, so that a wait that has a deadline always ends) and returns at once. The clock starts at the real now.
        Call it from a Pester block, because it installs mocks. Returns the clock and the name of the module.

    .PARAMETER Module
        The path of the module that holds the two commands.

    .PARAMETER SleepParameter
        The name of the parameter of the sleeping command that holds the time to wait.

    .PARAMETER SleepUnit
        seconds or milliseconds: what that parameter counts.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Module,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9]*-[A-Za-z][A-Za-z0-9]*\z', Options = 'None')][string]$Now,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9]*-[A-Za-z][A-Za-z0-9]*\z', Options = 'None')][string]$Sleep,
        [ValidatePattern('^[A-Za-z][A-Za-z0-9]*\z', Options = 'None')][string]$SleepParameter = 'Seconds',
        [ValidateSet('seconds', 'milliseconds')][string]$SleepUnit = 'seconds'
    )

    Import-Module -Name $Module -ErrorAction Stop
    $full = [System.IO.Path]::GetFullPath($Module)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and [string]::Equals([System.IO.Path]::GetFullPath($_.Path), $full, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    if ($loaded.Count -eq 0) { throw "The module $Module was imported but is not loaded." }
    $moduleName = $loaded[0].Name
    $clock = New-FakeArmClock
    $Arm.Clock = $clock
    [System.AppContext]::SetData('ForgeProviderSuiteClock', $clock)
    $divide = $(if ($SleepUnit -ceq 'milliseconds') { '1000.0' } else { '1.0' })
    $sleepBody = [scriptblock]::Create(@"
`$clock = [System.AppContext]::GetData('ForgeProviderSuiteClock')
`$asked = `$PesterBoundParameters['$SleepParameter']
`$seconds = 1.0
`$parsed = 0.0
if (`$null -ne `$asked -and [double]::TryParse([string]`$asked, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]`$parsed) -and `$parsed -gt 0) { `$seconds = `$parsed / $divide }
`$clock.OffsetSeconds = [double]`$clock.OffsetSeconds + `$seconds
`$clock.Sleeps.Add(`$seconds)
"@)
    Mock $Now -ModuleName $moduleName -MockWith { $current = [System.AppContext]::GetData('ForgeProviderSuiteClock'); ([datetime]$current.Base).AddSeconds([double]$current.OffsetSeconds) }
    Mock $Sleep -ModuleName $moduleName -MockWith $sleepBody
    [pscustomobject]@{ Clock = $clock; ModuleName = $moduleName }
}
