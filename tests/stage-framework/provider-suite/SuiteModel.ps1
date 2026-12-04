#Requires -Version 7.4

# The suite side of the service model of the generic restore-provider suite v2. SuiteSupport.ps1 dot-sources this file; it holds only
# functions. It reads the optional members of a scenario that describe a provider whose restore is a POST or a state machine (model, clock, the context
# options, expected.sourceVault, service.creatingMethod), tells the checks what a POST, a service-made resource and a bystander mean, expands a fixture that
# keeps placeholders, and owns the folders of artifacts that a scenario asks for. A scenario that has none of those members is read exactly as before.

Set-StrictMode -Version Latest

# Reading a model needs the conversion of a JSON object that the fake uses for what an action makes: the discovery of the container loads this file and not the fake, so it loads that file itself.
. (Join-Path $PSScriptRoot 'FakeArmModel.ps1')
# The reader of the service members of the suite v2.4 (provisioningStates, serviceDefaults and the members of the next versions of it): functions only, called by Read-SuiteModel.
. (Join-Path $PSScriptRoot 'SuiteModelService.ps1')

function Test-SuiteRequestedAt {
    <#
    .SYNOPSIS
        Whether a value is the requestedAt that a scope-level ref carries before the creating call: a text that is an ISO 8601 instant in UTC (the letter Z) with whole seconds or with a fraction of a
        second of one or more digits, as the timestamp definition of the restore-provider-result contract allows ((\.[0-9]+)?) and as the round-trip format writes it. A zone other than Z, a fraction with no digit and anything that is
        not a text are refused.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string]) { return $false }
    [regex]::IsMatch($Text, '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Get-SuiteRepoRoot {
    <#
    .SYNOPSIS
        The root of the repository that holds this suite: three folders above it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' '..'))
}

function Get-SuiteJsonMember {
    <#
    .SYNOPSIS
        The value of a member of a JSON object element, or $null when the element is no object or has no such member (compared ordinally).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string]$Name
    )

    if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
    foreach ($member in $Element.EnumerateObject()) {
        if ([string]::Equals($member.Name, $Name, [System.StringComparison]::Ordinal)) { return $member.Value }
    }
    $null
}

function Test-SuiteRegexText {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string] -or $Text.Length -eq 0) { return $false }
    try { $null = [regex]::new($Text); $true }
    catch { $false }
}

function Read-SuiteTextTable {
    <#
    .SYNOPSIS
        A JSON object whose values are all texts, as an ordered table; a problem is added for a member that is not a text. An element that is no object gives a problem and $null.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { $Problem.Add("$Path is not an object of texts"); return $null }
    $table = [ordered]@{}
    foreach ($member in $Element.EnumerateObject()) {
        if ($member.Value.ValueKind -ne [System.Text.Json.JsonValueKind]::String) { $Problem.Add("$Path.$($member.Name) is not a text"); continue }
        $table[$member.Name] = $member.Value.GetString()
    }
    $table
}

function Read-SuiteModelAction {
    <#
    .SYNOPSIS
        One action of model.posts as the object that Add-FakeArmPost is built from, and the problems of the element (an unknown member, a wrong type, a pattern that is
        no regular expression). Nothing is thrown: a fixture that is wrong is a problem and not an exception.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { $Problem.Add("$Path is not an object"); return $null }
    $known = @('name', 'pattern', 'when', 'set', 'answer', 'creates', 'removes', 'removesCreated', 'coveredBy', 'sourceTrigger', 'maxPerCall', 'repeatable', 'refusal')
    foreach ($member in $Element.EnumerateObject()) {
        if ($known -cnotcontains $member.Name) { $Problem.Add("$Path has the member $($member.Name), which is none of: $($known -join ', ')") }
    }
    $name = Get-SuiteJsonMember -Element $Element -Name 'name'
    $pattern = Get-SuiteJsonMember -Element $Element -Name 'pattern'
    $nameText = $(if ($null -ne $name -and $name.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $name.GetString() } else { '' })
    $patternText = $(if ($null -ne $pattern -and $pattern.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $pattern.GetString() } else { '' })
    if ($nameText.Length -eq 0) { $Problem.Add("$Path.name is missing or is not a text") }
    if (-not (Test-SuiteRegexText -Text $patternText)) { $Problem.Add("$Path.pattern is missing or is not a regular expression") }

    $when = $null
    $set = $null
    $member = Get-SuiteJsonMember -Element $Element -Name 'when'
    if ($null -ne $member) { $when = Read-SuiteTextTable -Element $member -Path "$Path.when" -Problem $Problem }
    $member = Get-SuiteJsonMember -Element $Element -Name 'set'
    if ($null -ne $member) { $set = Read-SuiteTextTable -Element $member -Path "$Path.set" -Problem $Problem }

    $answer = $null
    $member = Get-SuiteJsonMember -Element $Element -Name 'answer'
    if ($null -ne $member) { $answer = $member.GetRawText() }

    $creates = [System.Collections.Generic.List[object]]::new()
    $member = Get-SuiteJsonMember -Element $Element -Name 'creates'
    if ($null -ne $member) {
        if ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { $Problem.Add("$Path.creates is not an array") }
        else {
            $position = 0
            foreach ($entry in $member.EnumerateArray()) {
                $entryPath = "$Path.creates[$position]"
                $position++
                $id = $null
                $property = $null
                $tag = $null
                $mustBeTagged = $false
                if ($entry.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $id = $entry.GetString() }
                elseif ($entry.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                    foreach ($inner in $entry.EnumerateObject()) {
                        if (@('id', 'properties', 'tags', 'mustBeTagged') -cnotcontains $inner.Name) { $Problem.Add("$entryPath has the member $($inner.Name), which is none of: id, properties, tags, mustBeTagged") }
                    }
                    $idElement = Get-SuiteJsonMember -Element $entry -Name 'id'
                    if ($null -ne $idElement -and $idElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $id = $idElement.GetString() }
                    $propertyElement = Get-SuiteJsonMember -Element $entry -Name 'properties'
                    if ($null -ne $propertyElement) {
                        if ($propertyElement.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) { $property = ConvertFrom-FakeArmJsonElement -Element $propertyElement }
                        else { $Problem.Add("$entryPath.properties is not an object") }
                    }
                    $tagElement = Get-SuiteJsonMember -Element $entry -Name 'tags'
                    if ($null -ne $tagElement) { $tag = Read-SuiteTextTable -Element $tagElement -Path "$entryPath.tags" -Problem $Problem }
                    $flag = Get-SuiteJsonMember -Element $entry -Name 'mustBeTagged'
                    if ($null -ne $flag) {
                        if ($flag.ValueKind -eq [System.Text.Json.JsonValueKind]::True) { $mustBeTagged = $true }
                        elseif ($flag.ValueKind -ne [System.Text.Json.JsonValueKind]::False) { $Problem.Add("$entryPath.mustBeTagged is not true or false") }
                    }
                }
                else { $Problem.Add("$entryPath is neither a resource id nor an object"); continue }
                if ($id -isnot [string] -or -not $id.StartsWith('/subscriptions/', [System.StringComparison]::OrdinalIgnoreCase)) { $Problem.Add("$entryPath has no id that starts with /subscriptions/"); continue }
                $creates.Add(@{ Id = $id; Properties = $property; Tags = $tag; MustBeTagged = $mustBeTagged })
            }
        }
    }

    $removes = [System.Collections.Generic.List[string]]::new()
    $member = Get-SuiteJsonMember -Element $Element -Name 'removes'
    if ($null -ne $member) {
        if ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { $Problem.Add("$Path.removes is not an array") }
        else {
            foreach ($entry in $member.EnumerateArray()) {
                if ($entry.ValueKind -eq [System.Text.Json.JsonValueKind]::String -and $entry.GetString().StartsWith('/subscriptions/', [System.StringComparison]::OrdinalIgnoreCase)) { $removes.Add($entry.GetString()) }
                else { $Problem.Add("$Path.removes holds something that is not a resource id") }
            }
        }
    }

    $flags = @{}
    foreach ($flagName in @('removesCreated', 'sourceTrigger', 'repeatable')) {
        $flags[$flagName] = $false
        $member = Get-SuiteJsonMember -Element $Element -Name $flagName
        if ($null -eq $member) { continue }
        if ($member.ValueKind -eq [System.Text.Json.JsonValueKind]::True) { $flags[$flagName] = $true }
        elseif ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::False) { $Problem.Add("$Path.$flagName is not true or false") }
    }

    $coveredBy = $null
    $member = Get-SuiteJsonMember -Element $Element -Name 'coveredBy'
    if ($null -ne $member) {
        $kind = Get-SuiteJsonMember -Element $member -Name 'kind'
        $resourceId = Get-SuiteJsonMember -Element $member -Name 'resourceId'
        $kindText = $(if ($null -ne $kind -and $kind.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $kind.GetString() } else { '' })
        $idText = $(if ($null -ne $resourceId -and $resourceId.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $resourceId.GetString() } else { '' })
        foreach ($inner in $(if ($member.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) { @($member.EnumerateObject()) } else { @() })) {
            if (@('kind', 'resourceId') -cnotcontains $inner.Name) { $Problem.Add("$Path.coveredBy has the member $($inner.Name), which is none of: kind, resourceId") }
        }
        if (-not [regex]::IsMatch($kindText, '^[a-z][a-z0-9]*(-[a-z0-9]+)*\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) -or -not $idText.StartsWith('/subscriptions/', [System.StringComparison]::OrdinalIgnoreCase)) {
            $Problem.Add("$Path.coveredBy needs a kind of a cleanup handler and the resource id of the ref")
        }
        else { $coveredBy = @{ Kind = $kindText; ResourceId = $idText } }
    }

    $maxPerCall = 0
    $member = Get-SuiteJsonMember -Element $Element -Name 'maxPerCall'
    if ($null -ne $member) {
        $number = [long]0
        if ($member.ValueKind -eq [System.Text.Json.JsonValueKind]::Number -and $member.TryGetInt64([ref]$number) -and $number -ge 1 -and $number -le 1000) { $maxPerCall = [int]$number }
        else { $Problem.Add("$Path.maxPerCall is not a whole number from 1 to 1000") }
    }

    $refusalStatus = 409
    $refusalCode = 'Conflict'
    $member = Get-SuiteJsonMember -Element $Element -Name 'refusal'
    if ($null -ne $member) {
        $status = Get-SuiteJsonMember -Element $member -Name 'status'
        $code = Get-SuiteJsonMember -Element $member -Name 'code'
        $number = [long]0
        if ($null -ne $status -and $status.ValueKind -eq [System.Text.Json.JsonValueKind]::Number -and $status.TryGetInt64([ref]$number) -and $number -ge 400 -and $number -le 599) { $refusalStatus = [int]$number }
        else { $Problem.Add("$Path.refusal.status is not a status from 400 to 599") }
        if ($null -ne $code -and $code.ValueKind -eq [System.Text.Json.JsonValueKind]::String -and $code.GetString().Length -gt 0) { $refusalCode = $code.GetString() }
        elseif ($null -ne $code) { $Problem.Add("$Path.refusal.code is not a text") }
    }

    [pscustomobject]@{
        Name           = $nameText
        Pattern        = $patternText
        When           = $when
        Set            = $set
        Answer         = $answer
        Creates        = $creates.ToArray()
        Removes        = $removes.ToArray()
        RemovesCreated = $flags['removesCreated']
        CoveredBy      = $coveredBy
        SourceTrigger  = $flags['sourceTrigger']
        MaxPerCall     = $maxPerCall
        Repeatable     = $flags['repeatable']
        RefusalStatus  = $refusalStatus
        RefusalCode    = $refusalCode
    }
}

function Read-SuiteModel {
    <#
    .SYNOPSIS
        The service model that a scenario.json asks for (its model member), read from the text of the file with System.Text.Json so that a date stays text, and the problems of
        the member. Returns {Model, Problem}: Model is $null when the scenario has no model member. An unknown member, a wrong type, a pattern that is no regular expression,
        two actions of one name and a model that has POSTs and does not list its read-only POSTs are problems.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ScenarioText)

    $problem = [System.Collections.Generic.List[string]]::new()
    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse($ScenarioText) }
    catch { return [pscustomobject]@{ Model = $null; Problem = @() } }
    try {
        $element = Get-SuiteJsonMember -Element $document.RootElement -Name 'model'
        if ($null -eq $element) { return [pscustomobject]@{ Model = $null; Problem = @() } }
        if ($element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
            return [pscustomobject]@{ Model = $null; Problem = @('model is not an object') }
        }
        $knownMember = @('listTypes', 'readOnlyPost', 'posts', 'state', 'provisioningState', 'provisioningStateMember', 'cascadeDelete', 'provisioningStates', 'serviceDefaults', 'echo', 'parentEntries', 'listCollections')
        foreach ($member in $element.EnumerateObject()) {
            if ($knownMember -cnotcontains $member.Name) { $problem.Add("model has the member $($member.Name), which is none of: $($knownMember -join ', ')") }
        }
        $cascade = $false
        $member = Get-SuiteJsonMember -Element $element -Name 'cascadeDelete'
        if ($null -ne $member) {
            if ($member.ValueKind -eq [System.Text.Json.JsonValueKind]::True) { $cascade = $true }
            elseif ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::False) { $problem.Add('model.cascadeDelete is not true or false') }
        }
        $stamp = $null
        $stateElement = Get-SuiteJsonMember -Element $element -Name 'provisioningState'
        $memberElement = Get-SuiteJsonMember -Element $element -Name 'provisioningStateMember'
        $namePattern = '^[A-Za-z][A-Za-z0-9_-]{0,63}\z'
        $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
        if ($null -ne $stateElement) {
            $stateText = $(if ($stateElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $stateElement.GetString() } else { $null })
            $memberName = 'provisioningState'
            $valid = $true
            if ($null -eq $stateText -or -not [regex]::IsMatch($stateText, $namePattern, $invariant)) { $problem.Add('model.provisioningState is not a state name (letters, digits, dash and underscore, starting with a letter): it is the value that the service stamps'); $valid = $false }
            if ($null -ne $memberElement) {
                $memberText = $(if ($memberElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $memberElement.GetString() } else { $null })
                if ($null -eq $memberText -or -not [regex]::IsMatch($memberText, '^[A-Za-z][A-Za-z0-9]{0,63}\z', $invariant)) { $problem.Add('model.provisioningStateMember is not the name of a member of properties'); $valid = $false }
                else { $memberName = $memberText }
            }
            if ($valid) { $stamp = [pscustomobject]@{ Member = $memberName; Value = $stateText } }
        }
        elseif ($null -ne $memberElement) { $problem.Add('model.provisioningStateMember needs model.provisioningState, which is the value that the service stamps in that member') }
        $listTypes = $false
        $member = Get-SuiteJsonMember -Element $element -Name 'listTypes'
        if ($null -ne $member) {
            if ($member.ValueKind -eq [System.Text.Json.JsonValueKind]::True) { $listTypes = $true }
            elseif ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::False) { $problem.Add('model.listTypes is not true or false') }
        }
        $readOnly = $null
        $member = Get-SuiteJsonMember -Element $element -Name 'readOnlyPost'
        if ($null -ne $member) {
            if ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { $problem.Add('model.readOnlyPost is not an array of patterns') }
            else {
                $patterns = [System.Collections.Generic.List[string]]::new()
                foreach ($entry in $member.EnumerateArray()) {
                    $text = $(if ($entry.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $entry.GetString() } else { $null })
                    if (-not (Test-SuiteRegexText -Text $text)) { $problem.Add('model.readOnlyPost holds something that is not a regular expression'); continue }
                    $patterns.Add($text)
                }
                $readOnly = $patterns.ToArray()
            }
        }
        $state = [ordered]@{}
        $member = Get-SuiteJsonMember -Element $element -Name 'state'
        if ($null -ne $member) {
            $table = Read-SuiteTextTable -Element $member -Path 'model.state' -Problem $problem
            if ($null -ne $table) { $state = $table }
        }
        $posts = [System.Collections.Generic.List[object]]::new()
        $member = Get-SuiteJsonMember -Element $element -Name 'posts'
        if ($null -ne $member) {
            if ($member.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { $problem.Add('model.posts is not an array') }
            else {
                $position = 0
                foreach ($entry in $member.EnumerateArray()) {
                    $action = Read-SuiteModelAction -Element $entry -Path "model.posts[$position]" -Problem $problem
                    $position++
                    if ($null -eq $action) { continue }
                    if (@($posts | Where-Object { [string]::Equals($_.Name, $action.Name, [System.StringComparison]::Ordinal) }).Count -gt 0) { $problem.Add("model.posts has two actions named $($action.Name)") }
                    $posts.Add($action)
                    if ($null -ne $readOnly) {
                        foreach ($pattern in $readOnly) {
                            if ($action.Pattern.Length -gt 0 -and $action.Pattern -ceq $pattern) { $problem.Add("the action $($action.Name) is listed in model.readOnlyPost, but an action is a write") }
                        }
                    }
                }
            }
        }
        if ($posts.Count -gt 0 -and $null -eq $readOnly) { $problem.Add('model.posts needs model.readOnlyPost, which says what the POSTs that are reads are; write [] when none is') }
        # The suite v2.4: what the service adds to what a provider made (a stamp for each kind of resource, the defaults of a stored resource, the members of a PUT that a read shows).
        $service = Read-SuiteServiceModel -Model $element -Problem $problem
        [pscustomobject]@{ Model = [pscustomobject]@{ ListTypes = $listTypes; ReadOnlyPost = $readOnly; State = $state; Posts = $posts.ToArray(); ProvisioningState = $stamp; CascadeDelete = $cascade; ProvisioningStates = $service.ProvisioningStates; ServiceDefaults = $service.ServiceDefaults; Echo = $service.Echo; ParentEntries = $service.ParentEntries; ListCollections = $service.ListCollections; Raw = $element.GetRawText() }; Problem = $problem.ToArray() }
    }
    finally { $document.Dispose() }
}

function Get-SuiteFutureStampProblem {
    <#
    .SYNOPSIS
        A canned text that holds a timestamp more than 20 years after the real clock (the year 2099 that a fixture uses so that a provider keeps a record that is newer than its own
        clock): the problem names the token that does the job, because a stamp that only the far future satisfies lets a provider pass for the wrong reason. 9999, the date of
        no expiry, is let through.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Where)

    if ([string]::IsNullOrEmpty($Text)) { return }
    $limit = [datetime]::UtcNow.Year + 20
    foreach ($match in [regex]::Matches($Text, '(?<![0-9])([0-9]{4})-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
        $year = [int]::Parse($match.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture)
        if ($year -gt $limit -and $year -ne 9999) { return "$Where holds a timestamp in the year $year, more than 20 years ahead of the clock: write {{now+30s}} for a record that is newer than the provider's own clock reading and {{now-3h}} for an older one" }
    }
}

function Get-SuiteCreationMode {
    <#
    .SYNOPSIS
        What the scenario expects of the creation of resources that ARM can see: required (the default: a restore makes resources, and the checks that need one say so) or optional (expected.creation:
        the restore may make none, as one whose result is a database inside a virtual machine that existed before the run; expected.creationReason says why). A value that is neither is read as
        required; Import-SuiteFixture reports it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $mode = Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'expected') -Name 'creation'
    if ($mode -is [string] -and [string]::Equals($mode, 'optional', [System.StringComparison]::Ordinal)) { return 'optional' }
    'required'
}

function Get-SuiteTagExemption {
    <#
    .SYNOPSIS
        The kinds of resource that the scenario declares as unable to carry a tag (expected.untaggable): {Pattern, Reason} for each entry that is well formed (a regular expression over the id of the
        resource, letter case ignored, and the reason). Get-SuiteScenarioOptionProblem reports the entries that are not. A scenario that declares none has none.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $expected = Get-SuiteMember -InputObject $Fixture.Scenario -Name 'expected'
    # The array is read from the property itself: a function that returns an array hands a one-element array on as its element.
    $list = $null
    if ($null -ne $expected -and $null -ne $expected.PSObject.Properties['untaggable']) { $list = $expected.PSObject.Properties['untaggable'].Value }
    $entries = [System.Collections.Generic.List[object]]::new()
    if ($list -is [array]) {
        foreach ($entry in $list) {
            $pattern = Get-SuiteMember -InputObject $entry -Name 'pattern'
            $reason = Get-SuiteMember -InputObject $entry -Name 'reason'
            if ((Test-SuiteRegexText -Text $pattern) -and $reason -is [string] -and $reason.Trim().Length -gt 0) { $entries.Add([pscustomobject]@{ Pattern = [string]$pattern; Reason = $reason }) }
        }
    }
    $entries.ToArray()
}

function Find-SuiteTagExemption {
    <#
    .SYNOPSIS
        The first declared exemption from the run tags whose pattern matches the id of a resource (letter case ignored), or $null.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Exemption,
        [Parameter(Mandatory)][string]$Id
    )

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    foreach ($entry in $Exemption) { if ([regex]::IsMatch($Id, [string]$entry.Pattern, $options)) { return $entry } }
    $null
}

function Get-SuiteIdempotenceMode {
    <#
    .SYNOPSIS
        What "is idempotent for one run id" compares: puts (the default: the paths of the PUTs of the second call are among those of the first, and what the second call leaves behind is what the first
        left) or left-behind (expected.idempotence: only what the second call leaves behind, the resources and the refs, because a helper names a resource with a new GUID for each call, as the role
        helper of the stage-module framework does for a role assignment, and revokes it before it returns). A value that is neither is read as puts; Import-SuiteFixture reports it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $mode = Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'expected') -Name 'idempotence'
    if ($mode -is [string] -and [string]::Equals($mode, 'left-behind', [System.StringComparison]::Ordinal)) { return 'left-behind' }
    'puts'
}

function Get-SuiteRestoreMode {
    <#
    .SYNOPSIS
        Whether the provider restores (the default) or declines (expected.restore, with expected.restoreReason): a provider that never restores in this phase, by design, as the MABS restore does
        (no scriptable restore is documented, so its run ends with a declared failure and it creates nothing). For a provider that declines the scenarios are unavailable ones and declined ones, and
        what only a restore can show is skipped. A value that is neither is read as restores; Import-SuiteFixture reports it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $mode = Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'expected') -Name 'restore'
    if ($mode -is [string] -and [string]::Equals($mode, 'declines', [System.StringComparison]::Ordinal)) { return 'declines' }
    'restores'
}

function Get-SuiteUnconfirmedStart {
    <#
    .SYNOPSIS
        The reason that a scenario gives in unconfirmedStart, or $null: the scenario is one of the kinds deadline-passes-after-creating and creation-call-times-out, and its start cannot be confirmed (the
        answer is lost, or the deadline passes right after the creating call), so the provider has to leave what the service may have made to the cleanup instead of removing it blindly (the replication-restore group and the VM restore of the
        azure-backup-restore group). A declaration that is wrong gives $null; Import-SuiteFixture reports it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Scenario)

    $reason = Get-SuiteMember -InputObject $Scenario -Name 'unconfirmedStart'
    $kind = Get-SuiteMember -InputObject $Scenario -Name 'kind'
    if ($reason -is [string] -and $reason.Trim().Length -gt 0 -and $reason.Length -le 300 -and $kind -is [string] -and @('deadline-passes-after-creating', 'creation-call-times-out') -ccontains $kind) { return $reason }
    $null
}

function Get-SuiteVaultMode {
    <#
    .SYNOPSIS
        What the scenario expects of the source vault in the restored refs: named (the default: today's check), absent (no ref may carry sourceVaultId, as in the replication-restore group) or exempt
        (nothing is checked). A value that is none of the three is read as named; Import-SuiteFixture reports it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $mode = Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'expected') -Name 'sourceVault'
    if ($mode -is [string] -and @('named', 'absent', 'exempt') -ccontains $mode) { return $mode }
    'named'
}

function Get-SuiteCreatingMethod {
    <#
    .SYNOPSIS
        The method of the creating call of a service-named restore: PUT (the default, a job resource) or POST (service.creatingMethod).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $method = Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'service') -Name 'creatingMethod'
    if ($method -is [string] -and [string]::Equals($method, 'POST', [System.StringComparison]::Ordinal)) { return 'POST' }
    'PUT'
}

function Get-SuiteClockSpec {
    <#
    .SYNOPSIS
        The clock of a scenario (the clock member): the module, the command that reads the time, the command that sleeps, the parameter of the sleep and its unit, and the problems
        of the member. Returns {Spec, Problem}; Spec is $null when the scenario has no clock. The module path is relative to the repository root and must stay inside it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Scenario, [AllowEmptyString()][string]$RepoRoot = '')

    $clock = Get-SuiteMember -InputObject $Scenario -Name 'clock'
    if ($null -eq $clock) { return [pscustomobject]@{ Spec = $null; Problem = @() } }
    $problem = [System.Collections.Generic.List[string]]::new()
    if ($clock -isnot [pscustomobject]) { return [pscustomobject]@{ Spec = $null; Problem = @('clock is not an object') } }
    foreach ($property in $clock.PSObject.Properties) {
        if (@('module', 'now', 'sleep', 'sleepParameter', 'sleepUnit') -cnotcontains $property.Name) { $problem.Add("clock has the member $($property.Name), which is none of: module, now, sleep, sleepParameter, sleepUnit") }
    }
    $module = Get-SuiteMember -InputObject $clock -Name 'module'
    $now = Get-SuiteMember -InputObject $clock -Name 'now'
    $sleep = Get-SuiteMember -InputObject $clock -Name 'sleep'
    $parameter = Get-SuiteMember -InputObject $clock -Name 'sleepParameter' -Default 'Seconds'
    $unit = Get-SuiteMember -InputObject $clock -Name 'sleepUnit' -Default 'seconds'
    $commandPattern = '^[A-Za-z][A-Za-z0-9]*-[A-Za-z][A-Za-z0-9]*\z'
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ($module -isnot [string] -or $module.Length -eq 0) { $problem.Add('clock.module is missing or is not a path') }
    if ($now -isnot [string] -or -not [regex]::IsMatch($now, $commandPattern, $invariant)) { $problem.Add('clock.now is missing or is not a command name (Verb-Noun)') }
    if ($sleep -isnot [string] -or -not [regex]::IsMatch($sleep, $commandPattern, $invariant)) { $problem.Add('clock.sleep is missing or is not a command name (Verb-Noun)') }
    if ($parameter -isnot [string] -or -not [regex]::IsMatch($parameter, '^[A-Za-z][A-Za-z0-9]*\z', $invariant)) { $problem.Add('clock.sleepParameter is not a parameter name') }
    if ($unit -isnot [string] -or @('seconds', 'milliseconds') -cnotcontains $unit) { $problem.Add('clock.sleepUnit is neither seconds nor milliseconds') }
    $full = ''
    if ($module -is [string] -and $module.Length -gt 0 -and $RepoRoot.Length -gt 0) {
        $root = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd([char]92, [char]47) + [System.IO.Path]::DirectorySeparatorChar
        $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $module))
        if (-not $full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { $problem.Add('clock.module is outside the repository'); $full = '' }
        elseif (-not [System.IO.File]::Exists($full)) { $problem.Add('clock.module does not exist'); $full = '' }
    }
    if ($problem.Count -gt 0) { return [pscustomobject]@{ Spec = $null; Problem = $problem.ToArray() } }
    [pscustomobject]@{ Spec = [pscustomobject]@{ Module = $full; Now = $now; Sleep = $sleep; SleepParameter = $parameter; SleepUnit = $unit }; Problem = @() }
}

function Get-SuiteScenarioOptionProblem {
    <#
    .SYNOPSIS
        The problems of the optional members of a scenario that are not the model: the options of the context, expected.sourceVault, service.creatingMethod and its job id, the
        clock and a deadline hook that is no text. A scenario that has none of them has no problem.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Scenario, [AllowEmptyString()][string]$RepoRoot = '')

    $problem = [System.Collections.Generic.List[string]]::new()
    $context = Get-SuiteMember -InputObject $Scenario -Name 'context'
    $flag = Get-SuiteMember -InputObject $context -Name 'artifactsFolder'
    if ($null -ne $flag -and $flag -isnot [bool]) { $problem.Add('context.artifactsFolder is not true or false') }
    $vnet = Get-SuiteMember -InputObject $context -Name 'twinVnetId'
    if ($null -ne $vnet -and ($vnet -isnot [string] -or -not $vnet.StartsWith('/subscriptions/', [System.StringComparison]::OrdinalIgnoreCase))) { $problem.Add('context.twinVnetId is not a resource id') }
    $deadline = Get-SuiteMember -InputObject $context -Name 'deadlineSeconds'
    if ($null -ne $deadline -and (($deadline -isnot [long] -and $deadline -isnot [int] -and $deadline -isnot [double]) -or $deadline -le 0 -or $deadline -gt 31536000)) { $problem.Add('context.deadlineSeconds is not a number of seconds from 1 to 31536000') }
    $expected = Get-SuiteMember -InputObject $Scenario -Name 'expected'
    $mode = Get-SuiteMember -InputObject $expected -Name 'sourceVault'
    if ($null -ne $mode -and ($mode -isnot [string] -or @('named', 'absent', 'exempt') -cnotcontains $mode)) { $problem.Add('expected.sourceVault is none of named, absent and exempt') }
    $creation = Get-SuiteMember -InputObject $expected -Name 'creation'
    if ($null -ne $creation -and ($creation -isnot [string] -or @('required', 'optional') -cnotcontains $creation)) { $problem.Add('expected.creation is neither required nor optional') }
    elseif ($creation -ceq 'optional') {
        $reason = Get-SuiteMember -InputObject $expected -Name 'creationReason'
        if ($reason -isnot [string] -or $reason.Trim().Length -eq 0 -or $reason.Length -gt 300) { $problem.Add('expected.creationReason is needed when expected.creation is optional: it says in a text of at most 300 characters why ARM cannot see what the restore makes') }
    }
    # The suite v2.2: the kinds of resource that cannot carry a tag, each with the reason, and what "idempotent" compares. The array is read from the property itself: a function that returns an
    # array hands a one-element array on as its element.
    $untaggable = $null
    if ($null -ne $expected -and $null -ne $expected.PSObject.Properties['untaggable']) { $untaggable = $expected.PSObject.Properties['untaggable'].Value }
    if ($null -ne $untaggable) {
        if ($untaggable -isnot [array]) { $problem.Add('expected.untaggable is not an array of { pattern, reason }') }
        else {
            $position = 0
            foreach ($entry in $untaggable) {
                if ($entry -isnot [pscustomobject]) { $problem.Add("expected.untaggable[$position] is not an object { pattern, reason }"); $position++; continue }
                foreach ($property in $entry.PSObject.Properties) {
                    if (@('pattern', 'reason') -cnotcontains $property.Name) { $problem.Add("expected.untaggable[$position] has the member $($property.Name), which is none of: pattern, reason") }
                }
                if (-not (Test-SuiteRegexText -Text (Get-SuiteMember -InputObject $entry -Name 'pattern'))) { $problem.Add("expected.untaggable[$position].pattern is missing or is not a regular expression") }
                $why = Get-SuiteMember -InputObject $entry -Name 'reason'
                if ($why -isnot [string] -or $why.Trim().Length -eq 0 -or $why.Length -gt 300) { $problem.Add("expected.untaggable[$position].reason is needed: it says in a text of at most 300 characters why this kind of resource cannot carry a tag") }
                $position++
            }
        }
    }
    $idempotence = Get-SuiteMember -InputObject $expected -Name 'idempotence'
    if ($null -ne $idempotence -and ($idempotence -isnot [string] -or @('puts', 'left-behind') -cnotcontains $idempotence)) { $problem.Add('expected.idempotence is neither puts nor left-behind') }
    elseif ($idempotence -ceq 'left-behind') {
        $why = Get-SuiteMember -InputObject $expected -Name 'idempotenceReason'
        if ($why -isnot [string] -or $why.Trim().Length -eq 0 -or $why.Length -gt 300) { $problem.Add('expected.idempotenceReason is needed when expected.idempotence is left-behind: it says in a text of at most 300 characters why the paths of the PUTs of a second call differ from those of the first') }
    }
    # The suite v2.3: a provider that never restores in this phase says so, with its reason (the hybrid-connect group mabs-restore: no scriptable MABS restore is documented).
    $restore = Get-SuiteMember -InputObject $expected -Name 'restore'
    if ($null -ne $restore -and ($restore -isnot [string] -or @('restores', 'declines') -cnotcontains $restore)) { $problem.Add('expected.restore is neither restores nor declines') }
    elseif ($restore -ceq 'declines') {
        $why = Get-SuiteMember -InputObject $expected -Name 'restoreReason'
        if ($why -isnot [string] -or $why.Trim().Length -eq 0 -or $why.Length -gt 300) { $problem.Add('expected.restoreReason is needed when expected.restore is declines: it says in a text of at most 300 characters why the provider restores nothing') }
    }
    elseif ($null -ne (Get-SuiteMember -InputObject $expected -Name 'restoreReason')) { $problem.Add('expected.restoreReason needs expected.restore: declines') }
    $service = Get-SuiteMember -InputObject $Scenario -Name 'service'
    $method = Get-SuiteMember -InputObject $service -Name 'creatingMethod'
    if ($null -ne $method) {
        if ($method -isnot [string] -or @('PUT', 'POST') -cnotcontains $method) { $problem.Add('service.creatingMethod is neither PUT nor POST') }
        elseif ($method -ceq 'POST') {
            $jobId = Get-SuiteMember -InputObject $service -Name 'jobId'
            if ($jobId -isnot [string] -or $jobId.Length -eq 0) { $problem.Add('service.jobId is needed when the creating call is a POST: it is the job id that the provider puts into the ref') }
        }
    }
    foreach ($entry in @(Get-SuiteMember -InputObject $Scenario -Name 'scenarios' -Default @())) {
        foreach ($hook in @('deadlineAfterPut', 'deadlineAfterPost', 'deadlineAfterPatch')) {
            $pattern = Get-SuiteMember -InputObject $entry -Name $hook
            if ($null -ne $pattern -and -not (Test-SuiteRegexText -Text $pattern)) { $problem.Add("a scenario has $hook that is no regular expression") }
        }
        # The suite v2.3: a scenario that cannot confirm its start says so with its reason, and says how the provider tells what it left to the cleanup (the failure and the finding that it reports); a scenario
        # that a provider that declines shows says which failure it ends with.
        $kindText = [string](Get-SuiteMember -InputObject $entry -Name 'kind' -Default '')
        $label = $(if ((Get-SuiteMember -InputObject $entry -Name 'name') -is [string]) { "the scenario '$(Get-SuiteMember -InputObject $entry -Name 'name')'" } else { 'a scenario' })
        $unconfirmed = Get-SuiteMember -InputObject $entry -Name 'unconfirmedStart'
        if ($null -ne $unconfirmed) {
            if ($unconfirmed -isnot [string] -or $unconfirmed.Trim().Length -eq 0 -or $unconfirmed.Length -gt 300) { $problem.Add("$label has unconfirmedStart, which has to be a text of at most 300 characters that says why the start cannot be confirmed") }
            if (@('deadline-passes-after-creating', 'creation-call-times-out') -cnotcontains $kindText) { $problem.Add("$label declares unconfirmedStart, which only a scenario of the kind deadline-passes-after-creating or creation-call-times-out can: after any other failure the provider knows what it started, so it can prove what it removes") }
            elseif ($kindText -ceq 'deadline-passes-after-creating' -and $null -eq (Get-SuiteMember -InputObject $entry -Name 'deadlineAfterPut') -and $null -eq (Get-SuiteMember -InputObject $entry -Name 'deadlineAfterPost')) {
                $problem.Add("$label declares unconfirmedStart but its deadline does not pass right after the creating call (deadlineAfterPut or deadlineAfterPost): a deadline that passes after a PATCH comes after the start was confirmed")
            }
        }
        $reportsFailure = Get-SuiteMember -InputObject $entry -Name 'reportsFailure'
        if ($null -ne $reportsFailure) {
            if ($reportsFailure -isnot [string] -or $reportsFailure.Length -eq 0 -or $reportsFailure.Length -gt 64 -or $reportsFailure -cnotmatch '^[a-z0-9][a-z0-9-]*\z') { $problem.Add("$label has a reportsFailure that is no token of at most 64 characters (lower-case letters, digits and dashes), such as customer-config") }
            if ($kindText -cne 'declined' -and $null -eq $unconfirmed) { $problem.Add("$label has a reportsFailure, which only a scenario of the kind declined, or one that declares unconfirmedStart, can have: it is the reason of the failure that the provider ends with") }
        }
        $reportsFinding = Get-SuiteMember -InputObject $entry -Name 'reportsFinding'
        if ($null -ne $reportsFinding) {
            if ($reportsFinding -isnot [string] -or $reportsFinding -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z') { $problem.Add("$label has a reportsFinding that is no finding id of at most 64 characters (letters, digits, dot, dash and underscore), such as trigger-response-lost") }
            if ($null -eq $unconfirmed) { $problem.Add("$label has a reportsFinding, which only a scenario that declares unconfirmedStart can have: it is the id of the finding that tells what the provider left to the cleanup") }
        }
    }
    foreach ($text in @((Get-SuiteClockSpec -Scenario $Scenario -RepoRoot $RepoRoot).Problem)) { $problem.Add($text) }
    $problem.ToArray()
}

function Read-SuiteContextRecoveryPoint {
    <#
    .SYNOPSIS
        The context.recoveryPoint of a scenario (the suite v2.3): the object that becomes Context.Restore.RecoveryPoint, for a provider that reads the point that it restores from the context (the data-service-restore group reads
        its member at). The text is read with System.Text.Json so that an instant stays the text that was written (ConvertFrom-Json would turn it into a date). Its members are flat: a text, a number or
        a boolean. at is an ISO 8601 instant (Z or an offset), selection is latest or at, tierPreference is snapshot, vault or any (the words of spec.restore.recoveryPoint of the manifest).
        Returns {Value, Problem}; Value is $null when the scenario has none.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ScenarioText)

    $none = [pscustomobject]@{ Value = $null; Problem = @() }
    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse($ScenarioText) }
    catch { return $none }
    try {
        $context = Get-SuiteJsonMember -Element $document.RootElement -Name 'context'
        if ($null -eq $context) { return $none }
        $element = Get-SuiteJsonMember -Element $context -Name 'recoveryPoint'
        if ($null -eq $element) { return $none }
        if ($element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return [pscustomobject]@{ Value = $null; Problem = @('context.recoveryPoint is not an object') } }
        $problem = [System.Collections.Generic.List[string]]::new()
        $table = [ordered]@{}
        $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
        foreach ($member in $element.EnumerateObject()) {
            $name = $member.Name
            if (-not [regex]::IsMatch($name, '^[A-Za-z][A-Za-z0-9]{0,63}\z', $invariant)) { $problem.Add('context.recoveryPoint has a member whose name is not a word of letters and digits'); continue }
            switch ($member.Value.ValueKind) {
                'String' { $table[$name] = $member.Value.GetString() }
                'Number' {
                    $whole = [long]0
                    $table[$name] = $(if ($member.Value.TryGetInt64([ref]$whole)) { $whole } else { $member.Value.GetDouble() })
                }
                'True' { $table[$name] = $true }
                'False' { $table[$name] = $false }
                default { $problem.Add("context.recoveryPoint.$name is not a text, a number or a boolean") }
            }
        }
        if ($table.Count -eq 0 -and $problem.Count -eq 0) { $problem.Add('context.recoveryPoint has no member: leave it out for a context that holds none') }
        if ($table.Contains('at')) {
            $parsed = [datetimeoffset]::MinValue
            $at = $table['at']
            $isInstant = $at -is [string] -and [regex]::IsMatch($at, '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})\z', $invariant) -and
            [datetimeoffset]::TryParse($at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)
            if (-not $isInstant) { $problem.Add('context.recoveryPoint.at is not an ISO 8601 instant with the letter Z or an offset, such as 2026-10-21T02:00:00Z') }
        }
        if ($table.Contains('selection') -and (($table['selection'] -isnot [string]) -or @('latest', 'at') -cnotcontains $table['selection'])) { $problem.Add('context.recoveryPoint.selection is neither latest nor at') }
        if ($table.Contains('tierPreference') -and (($table['tierPreference'] -isnot [string]) -or @('snapshot', 'vault', 'any') -cnotcontains $table['tierPreference'])) { $problem.Add('context.recoveryPoint.tierPreference is none of snapshot, vault and any') }
        [pscustomobject]@{ Value = $(if ($problem.Count -eq 0) { [pscustomobject]$table } else { $null }); Problem = $problem.ToArray() }
    }
    finally { $document.Dispose() }
}

function Read-SuiteSourceResource {
    <#
    .SYNOPSIS
        The sourceResources of a scenario: the resources that exist in the fake before the run. An entry is an id (a text, as before) or, since the suite v2.3, an object { id, location?, properties?, tags? }
        for a resource that the provider reads and that must carry what it reads (the twin virtual machine of a database inside a machine: its pre-flight reads its operating system and its
        region). The text is read with System.Text.Json so that a date stays text. Returns {Resource, Problem}; Resource holds {Id, Location, PropertiesJson, Tags} for each entry that is well formed, in order,
        and is $null when the scenario has no sourceResources (the container then reads the ids of the parsed scenario, as it always did).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ScenarioText)

    $none = [pscustomobject]@{ Resource = $null; Problem = @() }
    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse($ScenarioText) }
    catch { return $none }
    try {
        $element = Get-SuiteJsonMember -Element $document.RootElement -Name 'sourceResources'
        if ($null -eq $element) { return $none }
        if ($element.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { return [pscustomobject]@{ Resource = $null; Problem = @('sourceResources is not an array') } }
        $problem = [System.Collections.Generic.List[string]]::new()
        $resources = [System.Collections.Generic.List[object]]::new()
        $position = 0
        foreach ($entry in $element.EnumerateArray()) {
            $path = "sourceResources[$position]"
            $position++
            if ($entry.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $resources.Add([pscustomobject]@{ Id = $entry.GetString(); Location = $null; PropertiesJson = $null; Tags = $null }); continue }
            if ($entry.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { $problem.Add("$path is neither a resource id nor an object { id, location?, properties?, tags? }"); continue }
            foreach ($member in $entry.EnumerateObject()) {
                if (@('id', 'location', 'properties', 'tags') -cnotcontains $member.Name) { $problem.Add("$path has the member $($member.Name), which is none of: id, location, properties, tags") }
            }
            $idElement = Get-SuiteJsonMember -Element $entry -Name 'id'
            $id = $(if ($null -ne $idElement -and $idElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $idElement.GetString() } else { $null })
            if ($null -eq $id -or -not $id.StartsWith('/subscriptions/', [System.StringComparison]::OrdinalIgnoreCase)) { $problem.Add("$path has no id that starts with /subscriptions/"); continue }
            $location = $null
            $locationElement = Get-SuiteJsonMember -Element $entry -Name 'location'
            if ($null -ne $locationElement) {
                $locationText = $(if ($locationElement.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $locationElement.GetString() } else { $null })
                if ($null -ne $locationText -and [regex]::IsMatch($locationText, '^[A-Za-z0-9][A-Za-z0-9 _-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $location = $locationText }
                else { $problem.Add("$path.location is not a region name of at most 64 characters (letters, digits, space, dash and underscore), such as westus") }
            }
            $propertiesJson = $null
            $propertyElement = Get-SuiteJsonMember -Element $entry -Name 'properties'
            if ($null -ne $propertyElement) {
                if ($propertyElement.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) { $propertiesJson = $propertyElement.GetRawText() }
                else { $problem.Add("$path.properties is not an object") }
            }
            $tags = $null
            $tagElement = Get-SuiteJsonMember -Element $entry -Name 'tags'
            if ($null -ne $tagElement) { $tags = Read-SuiteTextTable -Element $tagElement -Path "$path.tags" -Problem $problem }
            $resources.Add([pscustomobject]@{ Id = $id; Location = $location; PropertiesJson = $propertiesJson; Tags = $tags })
        }
        [pscustomobject]@{ Resource = $resources.ToArray(); Problem = $problem.ToArray() }
    }
    finally { $document.Dispose() }
}

function Get-SuiteSourceResource {
    <#
    .SYNOPSIS
        The resources that exist before the run, as {Id, Location, PropertiesJson, Tags} in order: those that the reader found (an id, or an object with location, properties and tags), else the ids of the
        parsed scenario (a fixture that was built by hand has no reader result).
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $read = Get-SuiteMember -InputObject $Fixture -Name 'SourceResource'
    if ($null -ne $read) { return @($read) }
    @(@(Get-SuiteMember -InputObject $Fixture.Scenario -Name 'sourceResources' -Default @()) | ForEach-Object { [pscustomobject]@{ Id = [string]$_; Location = $null; PropertiesJson = $null; Tags = $null } })
}

function ConvertFrom-SuiteJsonObject {
    <#
    .SYNOPSIS
        A JSON object text as a new ordered table (a date stays text), for each use: the table of a resource that exists before the run is changed by a PATCH, so a scenario must never share it with another.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try { ConvertFrom-FakeArmJsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
}

function Get-SuitePostCreation {
    <#
    .SYNOPSIS
        The resources that an action of the service made on a POST (the ones of the fake with an Origin of service and the name of an action), in order.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Arm)

    @($Arm.Created.ToArray() | Where-Object {
            [string]::Equals($_.Origin, 'service', [System.StringComparison]::Ordinal) -and ([string](Get-SuiteMember -InputObject $_ -Name 'Action' -Default '')).Length -gt 0
        })
}

function Get-SuiteAction {
    <#
    .SYNOPSIS
        The action of the service with a name, or $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [AllowNull()][AllowEmptyString()][string]$Name)

    if ([string]::IsNullOrEmpty($Name)) { return $null }
    foreach ($action in $Arm.Posts) { if ([string]::Equals($action.Name, $Name, [System.StringComparison]::Ordinal)) { return $action } }
    $null
}

function Test-SuiteRefStandsFor {
    <#
    .SYNOPSIS
        Whether a cleanup ref stands for a resource that an action of the service made: the ref names it or is the scope-level ref of its group (Test-SuiteRefCover; with the cascadeDelete of the
        model, the ref of a resource above it too), or it is the ref that the action names in coveredBy (the kind compared ordinally, the resource id without regard to letter case and a trailing slash).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][object]$Ref,
        [Parameter(Mandatory)][object]$Creation
    )

    $cascade = (Get-SuiteMember -InputObject $Arm -Name 'CascadeDelete' -Default $false) -eq $true
    if (Test-SuiteRefCover -Ref $Ref -Id ([string]$Creation.Id) -Cascade:$cascade) { return $true }
    $action = Get-SuiteAction -Arm $Arm -Name ([string](Get-SuiteMember -InputObject $Creation -Name 'Action' -Default ''))
    if ($null -eq $action -or $null -eq $action.CoveredBy) { return $false }
    [string]::Equals([string]$Ref.kind, [string]$action.CoveredBy['Kind'], [System.StringComparison]::Ordinal) -and
    [string]::Equals(([string]$Ref.resourceId).TrimEnd('/'), ([string]$action.CoveredBy['ResourceId']).TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-SuiteRefNamedByAction {
    <#
    .SYNOPSIS
        Whether a cleanup ref is the one that some action of the service names in coveredBy (the kind compared ordinally, the resource id without regard to letter case and a trailing
        slash): the ref of an item that exists before the run and that stands for what the action makes, so what is checked of it is what the action made.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][object]$Ref
    )

    foreach ($action in $Arm.Posts) {
        if ($null -eq $action.CoveredBy) { continue }
        if ([string]::Equals([string]$Ref.kind, [string]$action.CoveredBy['Kind'], [System.StringComparison]::Ordinal) -and
            [string]::Equals(([string]$Ref.resourceId).TrimEnd('/'), ([string]$action.CoveredBy['ResourceId']).TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Get-SuiteCoverProblem {
    <#
    .SYNOPSIS
        What is wrong with the order of the refs of one POST that made a resource: the refs that existed at the moment of the POST (the copies that the fake took) must hold a ref of the
        run, with a kind, that stands for the resource.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][object]$Creation,
        [Parameter(Mandatory)][string]$RunId
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $entry = $Arm.Log[[int]$Creation.Index]
    $own = @(@($entry.Refs) | Where-Object {
            [string]::Equals([string]$_.createdByRunId, $RunId, [System.StringComparison]::Ordinal) -and -not [string]::IsNullOrEmpty([string]$_.kind) -and (Test-SuiteRefStandsFor -Arm $Arm -Ref $_ -Creation $Creation)
        })
    if ($own.Count -eq 0) { $problems.Add(('no cleanup ref of the run that stands for {0} existed when the POST {1} made it' -f $Creation.Id, (Get-SuiteMember -InputObject $Creation -Name 'Action' -Default ''))) }
    $problems.ToArray()
}

function Get-SuiteServiceTagProblem {
    <#
    .SYNOPSIS
        What is wrong with the final tags of a resource that the service made and that the fixture marks as one that the provider has to tag: the run tags of Get-ForgeRunTag, the expiry
        counted from the moment of the last tag write (the provider reads its clock then, not when the service made the resource).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][object]$Creation,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][int]$TtlMinutes
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $resource = $null
    if (-not $Arm.Resources.TryGetValue(([string]$Creation.Id).TrimEnd('/'), [ref]$resource)) { $problems.Add(('{0} is gone, so its tags cannot be read' -f $Creation.Id)); return $problems.ToArray() }
    if ($null -eq $resource.TaggedAt) { $problems.Add(('{0} was never tagged: the service made it and the provider has to tag it' -f $Creation.Id)); return $problems.ToArray() }
    foreach ($text in @(Get-SuiteTagProblem -Tag $resource.Tags -RunId $RunId -TtlMinutes $TtlMinutes -CreatedAt $resource.TaggedAt)) { $problems.Add($text) }
    $problems.ToArray()
}

function Get-SuitePostCountProblem {
    <#
    .SYNOPSIS
        The actions that the provider sent more often in one call than their maxPerCall says. The calls of one provider call are the log entries from From up to (not including) Until
        that were sent while the provider ran (not its pre-flight).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [int]$From = 0,
        [int]$Until = [int]::MaxValue
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($action in @($Arm.Posts | Where-Object { $_.MaxPerCall -gt 0 })) {
        $sent = @($Arm.PostLog.ToArray() | Where-Object {
                [string]::Equals($_.Action, $action.Name, [System.StringComparison]::Ordinal) -and $_.Index -ge $From -and $_.Index -lt $Until -and [string]::Equals($_.Phase, 'run', [System.StringComparison]::Ordinal)
            }).Count
        if ($sent -gt $action.MaxPerCall) { $problems.Add(('the POST {0} was sent {1} times in one call, and its action allows {2}' -f $action.Name, $sent, $action.MaxPerCall)) }
    }
    $problems.ToArray()
}

function Get-SuiteTriggerProblem {
    <#
    .SYNOPSIS
        The actions marked sourceTrigger that the provider never sent while it ran in the first call (the log entries from From up to, not including, Until, not its pre-flight). The action
        is allowed to address a source scope, and maxPerCall bounds it from above; this is the bound from below, so that together the trigger is sent exactly once: a provider that never
        sends it cannot have restored what it hands over.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [int]$From = 0,
        [int]$Until = [int]::MaxValue
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($action in @($Arm.Posts | Where-Object { $_.SourceTrigger })) {
        $sent = @($Arm.PostLog.ToArray() | Where-Object {
                [string]::Equals($_.Action, $action.Name, [System.StringComparison]::Ordinal) -and $_.Index -ge $From -and $_.Index -lt $Until -and [string]::Equals($_.Phase, 'run', [System.StringComparison]::Ordinal)
            }).Count
        if ($sent -eq 0) { $problems.Add(('the POST {0} is the restore trigger of the model and the first call never sent it' -f $action.Name)) }
    }
    $problems.ToArray()
}

function Test-SuiteCascadeChild {
    <#
    .SYNOPSIS
        Whether a resource that the provider made lies below another resource that the provider made, in a fake whose service removes the resources below the one it removes (the cascadeDelete of the
        model): the run tags, which prove who owns the resources, live on the one above, and the ref of that one stands for this one. A fake with no cascade answers no.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][object]$Creation)

    if ((Get-SuiteMember -InputObject $Arm -Name 'CascadeDelete' -Default $false) -ne $true) { return $false }
    $id = ([string]$Creation.Id).TrimEnd('/')
    foreach ($other in @($Arm.Created.ToArray() | Where-Object { [string]::Equals($_.Origin, 'provider', [System.StringComparison]::Ordinal) })) {
        if ($id.StartsWith(([string]$other.Id).TrimEnd('/') + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Get-SuiteSecondCallPostProblem {
    <#
    .SYNOPSIS
        The POSTs of the second call of a run that are writes (a POST that no read-only pattern matches) and that no action marks as repeatable.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][int]$From)

    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($post in @($Arm.PostLog.ToArray() | Where-Object { $_.Index -ge $From })) {
        if (-not (Test-FakeArmPostIsWrite -Arm $Arm -Url $post.Url)) { continue }
        $action = Get-SuiteAction -Arm $Arm -Name $post.Action
        if ($null -ne $action -and $action.Repeatable) { continue }
        $problems.Add(('the second call sent the POST {0}' -f $(if ($post.Action.Length -gt 0) { $post.Action } else { $post.Url })))
    }
    $problems.ToArray()
}

function Get-SuiteRemovingPostProblem {
    <#
    .SYNOPSIS
        The POSTs of an action that takes resources away (removes or removesCreated) that were not sent by the cleanup path: the call stack must hold Invoke-RestoreCleanup, the way a
        DELETE must come through Invoke-CleanupDelete.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Arm)

    $problems = [System.Collections.Generic.List[string]]::new()
    $names = @($Arm.Posts | Where-Object { $_.RemovesCreated -or @($_.Removes).Count -gt 0 } | ForEach-Object { $_.Name })
    foreach ($post in @($Arm.PostLog.ToArray() | Where-Object { $names -ccontains $_.Action })) {
        if (@($post.Via) -cnotcontains 'Invoke-RestoreCleanup') { $problems.Add(('the POST {0} that removes was sent by code other than the cleanup path' -f $post.Action)) }
    }
    $problems.ToArray()
}

function Get-SuiteBystanderWrite {
    <#
    .SYNOPSIS
        The writes of the log toward a bystander of the fixture (a resource of the target group that is not the restore's) or toward anything below it, such as its tags API.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture, [Parameter(Mandatory)][pscustomobject]$Arm)

    $ids = @(@(Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'service') -Name 'bystanders' -Default @()) | ForEach-Object { ([string]$_.id).TrimEnd('/') })
    $writes = @(Get-SuiteWriteCall -Arm $Arm)
    @($writes | Where-Object {
            $path = $_.Path.TrimEnd('/')
            @($ids | Where-Object { [string]::Equals($path, $_, [System.StringComparison]::OrdinalIgnoreCase) -or $path.StartsWith($_ + '/', [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
        })
}

function New-SuiteArtifactFolder {
    <#
    .SYNOPSIS
        A new empty folder that the suite owns, for the artifacts folder of a context: under a root of its own in the temporary folder, one folder for each call of New-SuiteArtifactFolder.
        The root is kept on the suite object, and Remove-SuiteArtifactFolder removes it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Suite)

    if ($null -eq $Suite.PSObject.Properties['ArtifactRoot']) { Add-Member -InputObject $Suite -NotePropertyName 'ArtifactRoot' -NotePropertyValue ([System.Collections.Generic.List[string]]::new()) }
    $roots = $Suite.ArtifactRoot
    if ($roots.Count -eq 0) {
        $root = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), ('forge-provider-suite-' + [guid]::NewGuid().ToString('N')))
        $null = New-Item -ItemType Directory -Path $root -Force
        $roots.Add($root)
    }
    $folder = [System.IO.Path]::Combine($roots[0], ([guid]::NewGuid().ToString('N')))
    $null = New-Item -ItemType Directory -Path $folder -Force
    $folder
}

function Remove-SuiteArtifactFolder {
    <#
    .SYNOPSIS
        Removes the root of the artifacts folders that the suite made, and forgets it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Suite)

    if ($null -eq $Suite.PSObject.Properties['ArtifactRoot']) { return }
    foreach ($root in @($Suite.ArtifactRoot.ToArray())) {
        if ([System.IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Continue }
    }
    $Suite.ArtifactRoot.Clear()
}

function Expand-SuiteFixture {
    <#
    .SYNOPSIS
        Expands a fixture directory that keeps placeholders into the directory that the suite reads: every file of the source is copied to the target, a JSON file with each token
        replaced by its value (escaped for a JSON string), any other file as it is. A group keeps the template in the repository, where its leak check refuses a GUID, a URL and a host, and
        calls this function from its test or harness with the values of the run.

    .DESCRIPTION
        A token is the exact text of a key of -Placeholder, or any text that matches -TokenPattern (default <name>, with letters, digits, dot, underscore and dash), whose value -Resolver
        gives when it is called with the token. A token that is neither is an error, and so is a JSON file that does not parse once it is expanded: the function never leaves a directory
        that the suite would read wrong. The time tokens {{now}} and the like are not placeholders: the fake expands them when it answers. The target must not exist or must be empty.
        A pattern of a regular expression group (?<name>...) in a template looks like a token of the default pattern: pass a -TokenPattern that does not, or write the group another way.

    .PARAMETER Placeholder
        Exact token text to value, for example @{ '<subscription>' = '00000000-0000-0000-0000-000000000003' }; longer tokens are replaced first.

    .PARAMETER Resolver
        A script block that takes a token and returns its value, or $null when it does not know it.

    .OUTPUTS
        The full path of the target directory.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Resolver', Justification = 'The closure that the function builds reads it.')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$TargetDir,
        [hashtable]$Placeholder = @{},
        [scriptblock]$Resolver,
        [string]$TokenPattern = '<[A-Za-z][A-Za-z0-9._-]*>'
    )

    if (-not [System.IO.Directory]::Exists($SourceDir)) { throw [System.IO.DirectoryNotFoundException]::new("The fixture template $SourceDir does not exist.") }
    $source = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd([char]92, [char]47)
    $target = [System.IO.Path]::GetFullPath($TargetDir).TrimEnd([char]92, [char]47)
    if ([string]::Equals($source, $target, [System.StringComparison]::OrdinalIgnoreCase) -or $target.StartsWith($source + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw [System.ArgumentException]::new('The target of the expansion must be outside the template.', 'TargetDir')
    }
    if ([System.IO.Directory]::Exists($target) -and @(Get-ChildItem -LiteralPath $target -Force).Count -gt 0) { throw [System.ArgumentException]::new('The target of the expansion is not empty.', 'TargetDir') }
    $null = [regex]::new($TokenPattern)
    $escape = {
        param([string]$Value)
        $quoted = ConvertTo-Json -InputObject $Value -Compress
        $quoted.Substring(1, $quoted.Length - 2)
    }
    $keys = @($Placeholder.Keys | ForEach-Object { [string]$_ } | Sort-Object -Property Length -Descending)
    $left = [System.Collections.Generic.List[string]]::new()
    $null = New-Item -ItemType Directory -Path $target -Force
    foreach ($file in @(Get-ChildItem -LiteralPath $source -Recurse -File | Sort-Object -Property FullName)) {
        $relative = $file.FullName.Substring($source.Length + 1)
        $destination = [System.IO.Path]::Combine($target, $relative)
        $null = New-Item -ItemType Directory -Path ([System.IO.Path]::GetDirectoryName($destination)) -Force
        if (-not [string]::Equals($file.Extension, '.json', [System.StringComparison]::OrdinalIgnoreCase)) {
            Copy-Item -LiteralPath $file.FullName -Destination $destination -Force
            continue
        }
        $text = [System.IO.File]::ReadAllText($file.FullName)
        foreach ($key in $keys) { $text = $text.Replace($key, (& $escape ([string]$Placeholder[$key]))) }
        $text = [regex]::Replace($text, $TokenPattern, [System.Text.RegularExpressions.MatchEvaluator]{
                param($match)
                $value = $null
                if ($null -ne $Resolver) { $value = & $Resolver $match.Value }
                if ($null -eq $value) { $left.Add(('{0} in {1}' -f $match.Value, $relative)); return $match.Value }
                & $escape ([string]$value)
            }.GetNewClosure(), [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
        try { [System.Text.Json.JsonDocument]::Parse($text).Dispose() }
        catch { $left.Add(('{0} is not JSON once it is expanded' -f $relative)) }
        [System.IO.File]::WriteAllText($destination, $text, [System.Text.UTF8Encoding]::new($false))
    }
    if ($left.Count -gt 0) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Continue
        throw [System.InvalidOperationException]::new(('The fixture template was not expanded: {0}' -f ((@($left | Select-Object -First 10)) -join '; ')))
    }
    $target
}
