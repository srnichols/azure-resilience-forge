#Requires -Version 7.4

# The in-memory fake of ARM that the cleanup tests of the stage-module framework and the generic provider suite put behind the real
# Invoke-ScanAzRest. It is dot-sourced by a test file and holds only functions. It never replaces Invoke-ScanAzRest or Invoke-CleanupDelete:
# Install-FakeArm shadows the native az command in the scope of ScanEngine.Common with Pester's Mock (the module is imported first and without
# -Force, then the mock, then the first call), so the real wrapper, the real cleanup path and the real handlers run over it.
#
# What it models, and nothing else: GET, PUT and DELETE of a resource by id, the tags API (GET <id>/providers/Microsoft.Resources/tags/default),
# faults by method and url, a delete that stays visible for a number of reads (the 202 case), a delete that answers 204 for a missing resource
# (az prints nothing and exits 0) or 404, and a parent that refuses its delete while a child exists. Every call is logged. A call that it does not
# model is recorded in Violations and THROWS, so nothing falls through to a real command. Every id, tag and message is ASCII, because az prints
# in the ANSI code page and a test must never assert on non-ASCII text of an answer.

Set-StrictMode -Version Latest

# The service model of the suite v2 (POST actions, state, canned sequences, time tokens, PATCH, the fake clock): functions only, used when a fixture asks for it.
. (Join-Path $PSScriptRoot 'FakeArmModel.ps1')
# The service members of the suite v2.4 (what the service adds to what a provider made): functions only, used when a fixture asks for it.
. (Join-Path $PSScriptRoot 'FakeArmService.ps1')

function New-FakeArm {
    <#
    .SYNOPSIS
        An empty fake: resources by lower-cased id, the log of calls, the faults, the violations and the request handler.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [ValidateSet('empty', 'not-found')][string]$MissingDelete = 'empty'
    )

    [pscustomobject]@{
        Resources         = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        Log               = [System.Collections.Generic.List[object]]::new()
        Faults            = [System.Collections.Generic.List[object]]::new()
        Violations        = [System.Collections.Generic.List[string]]::new()
        ParentConflict    = [System.Collections.Generic.List[string]]::new()
        MissingDelete     = $MissingDelete
        Handle            = (Get-Command -Name Invoke-FakeArmRequest -CommandType Function).ScriptBlock
        # The generic provider suite adds these: canned answers for the reads of things a provider does not create, the effects that a call has on the
        # service side (resources with service-chosen names), actions that run after a PUT (the deadline of the context passes), the provider-made
        # resources and removals in order, a probe that reads the cleanup refs of the call that is being made, and the call stack of every call (which
        # function and which script sent it, and in which phase).
        Responses         = [System.Collections.Generic.List[object]]::new()
        Effects           = [System.Collections.Generic.List[object]]::new()
        Hooks             = [System.Collections.Generic.List[object]]::new()
        Created           = [System.Collections.Generic.List[object]]::new()
        Removed           = [System.Collections.Generic.List[object]]::new()
        Probe             = $null
        CaptureStack      = $false
        ProviderScript    = ''
        # The service model of the suite v2 (FakeArmModel.ps1): the state variables, the actions of POST, the POSTs that were sent by action, the patterns of the POSTs that
        # are reads (null: a POST is no write, as before), whether a type of a group is listed, whether the service stamps properties.timeCreated and the fake clock (null: the real one).
        State             = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        Posts             = [System.Collections.Generic.List[object]]::new()
        PostLog           = [System.Collections.Generic.List[object]]::new()
        ReadOnlyPost      = $null
        ListTypes         = $false
        StampTimeCreated  = $false
        Clock             = $null
        # The suite v2.1 (the data-service providers of the data-service-restore group): the state that the service stamps on what it makes ({Member, Value}; null: none) and whether removing a resource removes the
        # resources below it too.
        PutStamp          = $null
        CascadeDelete     = $false
        # The suite v2.4 (what the service adds to what a provider made; FakeArmService.ps1): a stamp for each kind of resource, beside the single one, the defaults that the service adds where a PUT did not send a member,
        # the top-level members of a PUT that a read shows (with the principals that the service assigns), the entry that a child adds to the parent that its body names and the patterns of the collections of an
        # extension resource that the fake lists from the stored children.
        PutStamps         = [System.Collections.Generic.List[object]]::new()
        ServiceDefaults   = [System.Collections.Generic.List[object]]::new()
        Echo              = [System.Collections.Generic.List[object]]::new()
        ParentEntries     = [System.Collections.Generic.List[object]]::new()
        ListCollections   = [System.Collections.Generic.List[string]]::new()
    }
}

function Add-FakeArmResource {
    <#
    .SYNOPSIS
        Puts a resource in the fake: its tags (names and values are strings), its properties, the reads that still see it after a delete, its location (the suite v2.3: a resource that exists before the
        run and that a provider reads for its region; a GET shows it as the member location) and its creation time (systemData.createdAt, as ARM shows it).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Id,
        [hashtable]$Tag,
        [hashtable]$Property,
        [int]$DeleteLagReads = 0,
        [datetime]$CreatedAt = ([datetime]::UtcNow.AddHours(-1)),
        [switch]$StampTimeCreated,
        [string]$Location = ''
    )

    $tags = [System.Collections.Specialized.OrderedDictionary]::new()
    if ($null -ne $Tag) { foreach ($name in @($Tag.Keys | Sort-Object)) { $tags[[string]$name] = [string]$Tag[$name] } }
    $properties = if ($null -ne $Property) { $Property } else { @{} }
    # The suite v2: a service that stamps properties.timeCreated (the disks of a restore) gives the resource the instant of its creation, as a text, unless the properties say one.
    if ($StampTimeCreated -and -not $properties.Contains('timeCreated')) { $properties['timeCreated'] = $CreatedAt.ToUniversalTime().ToString('yyyy-MM-dd\THH:mm:ss.fffffff\Z', [System.Globalization.CultureInfo]::InvariantCulture) }
    $resource = [pscustomobject]@{
        Id             = $Id
        Tags           = $tags
        HasTags        = ($null -ne $Tag)
        Properties     = $properties
        CreatedAt      = $CreatedAt.ToUniversalTime()
        DeleteLagReads = $DeleteLagReads
        Deleting       = $false
        ReadsLeft      = 0
        TaggedAt       = $null
        Location       = $Location
        # The suite v2.4: the top-level members that a read shows besides the properties (identity, sku, kind, zones), kept in the order in which they were given.
        Top            = [ordered]@{}
    }
    $Arm.Resources[$Id.TrimEnd('/')] = $resource
    $resource
}

function Add-FakeArmFault {
    <#
    .SYNOPSIS
        Makes the calls of one method whose url matches a pattern fail with an HTTP status (0 gives an answer with no status the wrapper can
        read). The answer carries the service code and a message that tests use as a sentinel: it must never reach a typed error.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][ValidateSet('GET', 'PUT', 'PATCH', 'POST', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][int]$Status,
        [string]$Code = '',
        [string]$Message = 'fake-arm-message-sentinel-5b2c',
        [int]$Times = [int]::MaxValue,
        [switch]$AfterEffect
    )

    $Arm.Faults.Add([pscustomobject]@{ Method = $Method; Pattern = $Pattern; Status = $Status; Code = $Code; Message = $Message; Times = $Times; Remaining = $Times; Reply = $null; AfterEffect = [bool]$AfterEffect })
}

function Add-FakeArmReply {
    <#
    .SYNOPSIS
        Makes the calls of one method whose url matches a pattern answer with a fixed body (exit code 0), for a test that needs the service to
        answer something that the model of the fake would never produce.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][ValidateSet('GET', 'PUT', 'PATCH', 'POST', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string]$Body,
        [int]$Times = [int]::MaxValue
    )

    $Arm.Faults.Add([pscustomobject]@{ Method = $Method; Pattern = $Pattern; Status = 200; Code = ''; Message = ''; Times = $Times; Remaining = $Times; Reply = $Body; AfterEffect = $false })
}

function Add-FakeArmResponse {
    <#
    .SYNOPSIS
        A canned answer for the reads of things that the provider does not create (a protected item, a recovery point, the twin network): the
        calls of one method whose url matches a pattern get the body, as long as no resource of the fake and no fault answers first. A POST that
        matches one is answered too (a restore trigger); a POST that matches none is a call that the fake does not model.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding(DefaultParameterSetName = 'Body')]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][ValidateSet('GET', 'POST')][string]$Method,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory, ParameterSetName = 'Body')][string]$Body,
        # The suite v2: a list of bodies that is answered in turn, one for each matching call, the last one for ever; and a condition on the state variables.
        [Parameter(Mandatory, ParameterSetName = 'Bodies')][ValidateCount(1, 1000)][string[]]$Bodies,
        [System.Collections.IDictionary]$When
    )

    $answer = $(if ($PSCmdlet.ParameterSetName -ceq 'Bodies') { $Bodies[0] } else { $Body })
    $Arm.Responses.Add([pscustomobject]@{ Method = $Method; Pattern = $Pattern; Body = $answer; Bodies = $(if ($PSCmdlet.ParameterSetName -ceq 'Bodies') { @($Bodies) } else { $null }); Used = 0; When = $When })
}

function Add-FakeArmEffect {
    <#
    .SYNOPSIS
        What the service does on its side when a PUT that matches a pattern arrives (the creating call of a restore whose resources get service-chosen
        names): it creates the listed resources, with no tags, and lists their ids in properties.resources of the resource that the PUT created (the
        job). The resources are the ones of the service, not of the provider, so the tag check of the suite never judges them.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string[]]$ResourceId
    )

    $Arm.Effects.Add([pscustomobject]@{ Pattern = $Pattern; ResourceId = @($ResourceId) })
}

function Add-FakeArmHook {
    <#
    .SYNOPSIS
        An action that runs right after a PUT whose url matches a pattern has been applied, for a test that needs something to happen at that moment
        (the deadline of the context passes after the creating call). The action takes no argument. The suite v2 adds the hooks of POST (after the action of
        the service) and of PATCH (after the change).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][scriptblock]$Action,
        # The suite v2: the method whose call the hook follows (PUT as before, POST once the action of the service has been applied, PATCH once the change has been applied).
        [ValidateSet('PUT', 'POST', 'PATCH')][string]$Method = 'PUT'
    )

    $Arm.Hooks.Add([pscustomobject]@{ Pattern = $Pattern; Action = $Action; Fired = 0; Method = $Method })
}

function Get-FakeArmCall {
    <#
    .SYNOPSIS
        The calls that the fake saw, optionally of one method and of ids that contain a text (compared without regard to letter case).
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [string]$Method,
        [string]$Like
    )

    $calls = @($Arm.Log.ToArray())
    if (-not [string]::IsNullOrEmpty($Method)) { $calls = @($calls | Where-Object { [string]::Equals($_.Method, $Method, [System.StringComparison]::Ordinal) }) }
    if (-not [string]::IsNullOrEmpty($Like)) { $calls = @($calls | Where-Object { $_.Path.IndexOf($Like, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
    , $calls
}

function Test-FakeArmResource {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][string]$Id)

    $Arm.Resources.ContainsKey($Id.TrimEnd('/'))
}

function Install-FakeArm {
    <#
    .SYNOPSIS
        Shadows az in the scope of ScanEngine.Common with the request handler of the fake. ScanEngine.Common must already be imported, without -Force.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Arm)

    $handle = $Arm.Handle
    Mock az -ModuleName ScanEngine.Common -MockWith ({ & $handle $Arm @($args | ForEach-Object { "$_" }) }.GetNewClosure())
}

function Get-FakeArmExitCode {
    <#
    .SYNOPSIS
        The exit code of the last native command in the global scope, for Restore-FakeArmExitCode. Every answer of the fake sets it there, as az does,
        so a test file that uses the fake takes it in its BeforeAll and gives it back in its AfterAll.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $variable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    [pscustomobject]@{ IsSet = ($null -ne $variable); Value = $(if ($null -ne $variable) { $variable.Value } else { $null }) }
}

function Restore-FakeArmExitCode {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if ($State.IsSet) { $global:LASTEXITCODE = $State.Value }
    else { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
}

function Get-FakeArmLibState {
    <#
    .SYNOPSIS
        The lib modules that other files of the same Pester process may hold and that are loaded now (name and path), for Remove-FakeArmOwnModule. A test
        file takes it before it loads anything and gives it back in its AfterAll.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $state = @{}
    foreach ($loaded in @(Get-Module -All -Name ScanEngine.Common, DrPipeline.Common, ScanJson -ErrorAction SilentlyContinue)) { $state[$loaded.Name] = $loaded.Path }
    $state
}

function Remove-FakeArmOwnModule {
    <#
    .SYNOPSIS
        Removes the modules that a test file loaded itself: RestoreProvider and ForgeRunTag, and a lib module only when it was not loaded before the file
        (the state of Get-FakeArmLibState). CI runs every file of tests/unit in one Pester process: a lib module that is removed while another module still
        holds it orphans that module, a later Mock -ModuleName reaches the new copy and the module that is in use keeps calling the old one. Removing
        RestoreProvider after the executor ran takes the nested ScanJson out of the table with it (the executor imports ScanEngine.Common into its own
        scope), so a lib that was loaded before the file and is gone now is imported again, plainly, from its path.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$State)

    Remove-Module -Name RestoreProvider, ForgeRunTag -Force -ErrorAction SilentlyContinue
    foreach ($name in 'ScanEngine.Common', 'DrPipeline.Common', 'ScanJson') {
        if (-not $State.ContainsKey($name)) { Get-Module -All -Name $name -ErrorAction SilentlyContinue | Remove-Module -Force -ErrorAction SilentlyContinue }
        elseif ($null -eq (Get-Module -All -Name $name -ErrorAction SilentlyContinue)) { Import-Module -Name $State[$name] -ErrorAction Stop }
    }
}

function Get-FakeArmPhrase {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$Status)

    switch ($Status) {
        400 { 'Bad Request' }
        401 { 'Unauthorized' }
        403 { 'Forbidden' }
        404 { 'Not Found' }
        409 { 'Conflict' }
        429 { 'Too Many Requests' }
        500 { 'Internal Server Error' }
        503 { 'Service Unavailable' }
        default { '' }
    }
}

function Get-FakeArmError {
    <#
    .SYNOPSIS
        What az prints for a failed request (exit code 1): ERROR: <reason phrase>(<json with the service code and message>).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([int]$Status, [string]$Code, [string]$Message)

    $global:LASTEXITCODE = 1
    $phrase = Get-FakeArmPhrase -Status $Status
    if ($phrase.Length -eq 0) { return 'ERROR: the request failed in a way that carries no status' }
    $body = if ($Code.Length -gt 0) { '{"error":{"code":"' + $Code + '","message":"' + $Message + '"}}' } else { '{"error":{"message":"' + $Message + '"}}' }
    'ERROR: {0}({1})' -f $phrase, $body
}

function ConvertTo-FakeArmObject {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][pscustomobject]$Resource)

    $tags = [ordered]@{}
    foreach ($name in $Resource.Tags.Keys) { $tags[[string]$name] = $Resource.Tags[$name] }
    $body = [ordered]@{
        id   = $Resource.Id
        name = ($Resource.Id.TrimEnd('/') -split '/')[-1]
    }
    # The suite v2.3: the region of a resource that exists before the run, when the fixture gives one (a resource that the provider made carries none, as before).
    $location = $Resource.PSObject.Properties['Location']
    if ($null -ne $location -and $location.Value -is [string] -and $location.Value.Length -gt 0) { $body['location'] = $location.Value }
    # The suite v2.4: the top-level members that the service adds or echoes (identity, sku, kind, zones) stand between the location and the properties.
    $top = $Resource.PSObject.Properties['Top']
    if ($null -ne $top -and $top.Value -is [System.Collections.IDictionary]) { foreach ($name in @($top.Value.Keys)) { $body[[string]$name] = $top.Value[$name] } }
    $body['properties'] = $Resource.Properties
    $body['systemData'] = [ordered]@{ createdAt = $Resource.CreatedAt.ToString('yyyy-MM-dd\THH:mm:ss.fffffff\Z', [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Resource.HasTags) { $body['tags'] = $tags }
    $body
}

function ConvertTo-FakeArmBody {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Resource)

    ConvertTo-Json -InputObject (ConvertTo-FakeArmObject -Resource $Resource) -Depth 10 -Compress
}

function Get-FakeArmCallInfo {
    <#
    .SYNOPSIS
        What the stack of the call that is being answered says: which of the cleanup functions are on it (Via), whether the script of the provider is
        on it and in which phase (preflight when it was run with -Preflight, run otherwise, none when the provider is not on the stack), and the cleanup
        refs that the probe reads at this moment. Nothing is read unless CaptureStack is set.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Arm)

    $via = [System.Collections.Generic.List[string]]::new()
    $phase = 'none'
    $refs = @()
    if ($Arm.CaptureStack) {
        $watched = @('Invoke-CleanupDelete', 'Invoke-RestoreCleanup', 'Invoke-RestoreProviderCleanup', 'Invoke-RestoreProvider')
        foreach ($frame in @(Get-PSCallStack)) {
            $command = [string]$frame.Command
            if ($watched -ccontains $command) { $via.Add($command) }
            $isProvider = $Arm.ProviderScript.Length -gt 0 -and [string]::Equals([string]$frame.ScriptName, $Arm.ProviderScript, [System.StringComparison]::OrdinalIgnoreCase)
            if ($isProvider -and $null -ne $frame.InvocationInfo) {
                $phase = $(if ($frame.InvocationInfo.BoundParameters.ContainsKey('Preflight')) { 'preflight' } else { 'run' })
            }
        }
        if ($null -ne $Arm.Probe) { $refs = @(& $Arm.Probe) }
    }
    [pscustomobject]@{ Via = $via.ToArray(); Phase = $phase; Refs = $refs }
}

function Set-FakeArmPut {
    <#
    .SYNOPSIS
        A PUT: the resource of the body (its tags and its properties) is made or replaced, the creation is recorded as the provider's, and the effects of
        the service whose pattern matches the url are applied (their resources are made with no tags and listed in properties.resources).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$BodyText,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][pscustomobject]$CallInfo
    )

    $body = ConvertFrom-Json -InputObject $BodyText -AsHashtable
    # The tags are read as the text that was sent: ConvertFrom-Json turns an ISO 8601 value (the expiry tag) into a date.
    $tag = Get-FakeArmBodyTag -BodyText $BodyText
    $property = if ($body.ContainsKey('properties') -and $null -ne $body['properties']) { $body['properties'] } else { @{} }
    # A PUT of an id that is already there is an update, not a creation: only a new resource is recorded as created.
    $existed = $Arm.Resources.ContainsKey($Key)
    $created = Add-FakeArmResource -Arm $Arm -Id $Key -Tag $tag -Property $property -CreatedAt ([datetime]::UtcNow)
    Set-FakeArmProvisioningState -Arm $Arm -Resource $created
    # The suite v2.4: what the service adds to what the PUT sent (the echo and the defaults of the arm), after the stamps.
    Invoke-FakeArmPutService -Arm $Arm -Resource $created -Body $body
    if (-not $existed) {
        $tagCopy = [ordered]@{}
        foreach ($name in $created.Tags.Keys) { $tagCopy[[string]$name] = [string]$created.Tags[$name] }
        $Arm.Created.Add([pscustomobject]@{ Index = ($Arm.Log.Count - 1); Id = $Key; Tags = $tagCopy; HasTags = $created.HasTags; Origin = 'provider'; Phase = $CallInfo.Phase; At = [datetime]::UtcNow })
    }
    $ignoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    foreach ($effect in $Arm.Effects) {
        if (-not [regex]::IsMatch($Url, $effect.Pattern, $ignoreCase)) { continue }
        foreach ($id in $effect.ResourceId) {
            $serviceExisted = $Arm.Resources.ContainsKey($id.TrimEnd('/'))
            $effectResource = Add-FakeArmResource -Arm $Arm -Id $id -CreatedAt ([datetime]::UtcNow)
            Set-FakeArmProvisioningState -Arm $Arm -Resource $effectResource
            if (-not $serviceExisted) {
                $Arm.Created.Add([pscustomobject]@{ Index = ($Arm.Log.Count - 1); Id = $id.TrimEnd('/'); Tags = [ordered]@{}; HasTags = $false; Origin = 'service'; Phase = $CallInfo.Phase; At = [datetime]::UtcNow })
            }
        }
        $created.Properties['resources'] = @($effect.ResourceId)
    }
    foreach ($hook in $Arm.Hooks) {
        # A hook of another method (the suite v2 has POST hooks) follows its own call.
        $hookMethod = $hook.PSObject.Properties['Method']
        if ($null -ne $hookMethod -and -not [string]::Equals([string]$hookMethod.Value, 'PUT', [System.StringComparison]::Ordinal)) { continue }
        if ([regex]::IsMatch($Url, $hook.Pattern, $ignoreCase)) {
            $hook.Fired = $hook.Fired + 1
            $null = & $hook.Action
        }
    }
    $created
}

function Invoke-FakeArmRequest {
    <#
    .SYNOPSIS
        Answers one az call. It reads --method, --url, --body @file and --uri-parameters @file as az does (the log keeps the text of both files), answers what it models and throws for the rest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Argument
    )

    $method = ''
    $url = ''
    $bodyText = $null
    $uriParameterText = $null
    for ($index = 0; $index -lt $Argument.Count; $index++) {
        switch -CaseSensitive ($Argument[$index]) {
            '--method' { $method = $Argument[$index + 1].ToUpperInvariant() }
            '--url' { $url = $Argument[$index + 1] }
            '--body' {
                $file = $Argument[$index + 1].Substring(1)
                if (Test-Path -LiteralPath $file -PathType Leaf) { $bodyText = [System.IO.File]::ReadAllText($file) }
            }
            '--uri-parameters' {
                $file = $Argument[$index + 1].Substring(1)
                if (Test-Path -LiteralPath $file -PathType Leaf) { $uriParameterText = [System.IO.File]::ReadAllText($file) }
            }
        }
    }
    $isRest = $Argument.Count -gt 0 -and [string]::Equals($Argument[0], 'rest', [System.StringComparison]::Ordinal)
    # The suite v2.3: an absolute url of the ARM host is answered as its path (the real client of Site Recovery builds every call so); any other absolute url is refused below, as a call that the fake does not model.
    $rawUrl = $url
    $resolved = $null
    if ($isRest -and $url.Length -gt 0) {
        $resolved = Resolve-FakeArmUrl -Url $url
        if ($resolved.Ok) { $url = $resolved.Url }
    }
    $path = $url
    $apiVersion = ''
    $queryAt = $url.IndexOf('?', [System.StringComparison]::Ordinal)
    if ($queryAt -ge 0) {
        $path = $url.Substring(0, $queryAt)
        $apiVersion = $url.Substring($queryAt + 1)
    }
    $callInfo = Get-FakeArmCallInfo -Arm $Arm
    $Arm.Log.Add([pscustomobject]@{ Method = $method; Path = $path; ApiVersion = $apiVersion; Url = $url; RawUrl = $rawUrl; Body = $bodyText; UriParameters = $uriParameterText; Index = $Arm.Log.Count; Via = $callInfo.Via; Phase = $callInfo.Phase; Refs = $callInfo.Refs })

    $ignoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ($null -ne $resolved -and -not $resolved.Ok) {
        $Arm.Violations.Add(('a call to a host that is not the ARM host: {0} {1}' -f $method, $resolved.Reason))
        throw 'FakeArm: a call to a host that is not the ARM host reached az'
    }
    $cannedPost = $method -ceq 'POST' -and @($Arm.Responses | Where-Object { $_.Method -ceq 'POST' -and [regex]::IsMatch($url, $_.Pattern, $ignoreCase) }).Count -gt 0
    # The suite v2: a PATCH is modelled, and so is a POST that an action of the service matches (a POST that neither an action nor a canned answer matches is still refused).
    $postMatched = @()
    $postAction = $null
    if ($method -ceq 'POST') {
        $postMatched = @(Get-FakeArmPostAction -Arm $Arm -Url $url)
        foreach ($candidate in $postMatched) {
            if (Test-FakeArmWhen -Arm $Arm -When $candidate.When) { $postAction = $candidate; break }
        }
    }
    if (-not $isRest -or $url.Length -eq 0 -or ($method -notin @('GET', 'PUT', 'PATCH', 'DELETE') -and -not $cannedPost -and $postMatched.Count -eq 0)) {
        $Arm.Violations.Add(('a call that the fake does not model: {0} {1}' -f $method, $url))
        throw 'FakeArm: a call that is not modeled reached az'
    }
    if ($path -match '[&%^|<>()"\s]' -or $apiVersion -notmatch '^api-version=[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$') {
        $Arm.Violations.Add(('a call with a url the real wrapper would not build: {0} {1}' -f $method, $url))
        throw 'FakeArm: a url that the wrapper never builds reached az'
    }

    if ($method -ceq 'POST') {
        $Arm.PostLog.Add([pscustomobject]@{ Index = ($Arm.Log.Count - 1); Url = $url; Action = $(if ($null -ne $postAction) { $postAction.Name } elseif ($postMatched.Count -gt 0) { $postMatched[0].Name } else { '' }); Phase = $callInfo.Phase; Via = $callInfo.Via })
    }

    $tagsSuffix = '/providers/Microsoft.Resources/tags/default'
    $isTags = $path.EndsWith($tagsSuffix, [System.StringComparison]::OrdinalIgnoreCase)
    $key = if ($isTags) { $path.Substring(0, $path.Length - $tagsSuffix.Length) } else { $path }
    $key = $key.TrimEnd('/')

    foreach ($fault in $Arm.Faults) {
        if ($fault.Remaining -le 0) { continue }
        if (-not [string]::Equals($fault.Method, $method, [System.StringComparison]::Ordinal)) { continue }
        if (-not [regex]::IsMatch($url, $fault.Pattern, ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))) { continue }
        $fault.Remaining = $fault.Remaining - 1
        if ($null -ne $fault.Reply) {
            $global:LASTEXITCODE = 0
            return $fault.Reply
        }
        if ($fault.AfterEffect -and $method -ceq 'PUT' -and $null -ne $bodyText) {
            # The call reached the service and made its resource, and the answer was lost: the creation call that times out after it created.
            $null = Set-FakeArmPut -Arm $Arm -Key $path.TrimEnd('/') -BodyText $bodyText -Url $url -CallInfo $callInfo
        }
        # The suite v2: a PATCH or a POST that reached the service (its effect happened) and whose answer was lost.
        if ($fault.AfterEffect -and $method -ceq 'PATCH' -and $null -ne $bodyText) {
            $faultTarget = $null
            if ($Arm.Resources.TryGetValue($key, [ref]$faultTarget)) { $null = Set-FakeArmPatch -Resource $faultTarget -BodyText $bodyText -TagsApi:$isTags }
        }
        if ($fault.AfterEffect -and $method -ceq 'POST' -and $null -ne $postAction) {
            $null = Invoke-FakeArmPostAction -Arm $Arm -Action $postAction -Url $url -CallInfo $callInfo -NoAnswer
        }
        return (Get-FakeArmError -Status $fault.Status -Code $fault.Code -Message $fault.Message)
    }

    $global:LASTEXITCODE = 0
    $resource = $null
    $null = $Arm.Resources.TryGetValue($key, [ref]$resource)

    if ($null -ne $resource -and $resource.Deleting -and $method -eq 'GET') {
        if ($resource.ReadsLeft -le 0) {
            $null = $Arm.Resources.Remove($key)
            $resource = $null
        }
        else { $resource.ReadsLeft = $resource.ReadsLeft - 1 }
    }

    switch ($method) {
        'GET' {
            if (-not $isTags -and $null -eq $resource) {
                $regexOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
                $groupMatch = [regex]::Match($key, '^(/subscriptions/[^/]+/resourceGroups/[^/]+)/resources$', $regexOptions)
                $parentKey = $key.Substring(0, [math]::Max($key.LastIndexOf('/'), 0))
                $members = $null
                if ($groupMatch.Success) {
                    $groupPrefix = $groupMatch.Groups[1].Value + '/providers/'
                    $members = @($Arm.Resources.Values | Where-Object { $_.Id.StartsWith($groupPrefix, [System.StringComparison]::OrdinalIgnoreCase) })
                }
                elseif ($Arm.Resources.ContainsKey($parentKey)) {
                    $childPrefix = $key + '/'
                    $members = @($Arm.Resources.Values | Where-Object { $_.Id.StartsWith($childPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and $_.Id.IndexOf('/', $childPrefix.Length, [System.StringComparison]::Ordinal) -lt 0 })
                }
                if ($null -eq $members -and $Arm.ListTypes) {
                    # The suite v2: a type of a group is listed (the disks of the twin group), with the properties that the service stamped.
                    # The suite v2.3: a canned read that answers this url wins over the listing of the type, so a path that only looks like a type of a group (the permissions or the role definitions of a group) is not shadowed by an empty list.
                    $typeMatch = [regex]::Match($key, '^(/subscriptions/[^/]+/resourceGroups/[^/]+/providers/[^/]+/[^/]+)$', $regexOptions)
                    if ($typeMatch.Success -and $null -eq (Find-FakeArmCannedEntry -Arm $Arm -Method 'GET' -Url $url)) {
                        $typePrefix = $typeMatch.Groups[1].Value + '/'
                        $members = @($Arm.Resources.Values | Where-Object { $_.Id.StartsWith($typePrefix, [System.StringComparison]::OrdinalIgnoreCase) -and $_.Id.IndexOf('/', $typePrefix.Length, [System.StringComparison]::Ordinal) -lt 0 })
                    }
                }
                if ($null -eq $members -and (Test-FakeArmListCollection -Arm $Arm -Path $key) -and $null -eq (Find-FakeArmCannedEntry -Arm $Arm -Method 'GET' -Url $url)) {
                    # The suite v2.4: a collection that the fixture lists (the role assignments below a resource or a scope) is the stored resources whose id is the path and one segment, an empty list when there are none.
                    # A canned read that answers this url wins, as it does over the listing of a type.
                    $collectionPrefix = $key + '/'
                    $members = @($Arm.Resources.Values | Where-Object { $_.Id.StartsWith($collectionPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and $_.Id.IndexOf('/', $collectionPrefix.Length, [System.StringComparison]::Ordinal) -lt 0 })
                }
                if ($null -ne $members) {
                    $listed = @($members | ForEach-Object { ConvertTo-FakeArmObject -Resource $_ })
                    return (ConvertTo-Json -InputObject ([ordered]@{ value = $listed }) -Depth 10 -Compress)
                }
            }
            if ($null -eq $resource) {
                $selected = Select-FakeArmResponse -Arm $Arm -Method 'GET' -Url $url
                if ($selected.Found) { return $selected.Body }
                return (Get-FakeArmError -Status 404 -Code 'ResourceNotFound' -Message 'The resource was not found.')
            }
            if ($isTags) {
                $tags = [ordered]@{}
                foreach ($name in $resource.Tags.Keys) { $tags[[string]$name] = $resource.Tags[$name] }
                return (ConvertTo-Json -InputObject ([ordered]@{ id = ($key + $tagsSuffix); name = 'default'; type = 'Microsoft.Resources/tags'; properties = [ordered]@{ tags = $tags } }) -Depth 6 -Compress)
            }
            return (ConvertTo-FakeArmBody -Resource $resource)
        }
        'PUT' {
            if ($isTags -or $null -eq $bodyText) {
                $Arm.Violations.Add(('a PUT that the fake does not model: {0}' -f $url))
                throw 'FakeArm: a PUT that is not modeled reached az'
            }
            $created = Set-FakeArmPut -Arm $Arm -Key $key -BodyText $bodyText -Url $url -CallInfo $callInfo
            return (ConvertTo-FakeArmBody -Resource $created)
        }
        'PATCH' {
            if ($null -eq $bodyText) {
                $Arm.Violations.Add(('a PATCH with no body, which the fake does not model: {0}' -f $url))
                throw 'FakeArm: a PATCH that is not modeled reached az'
            }
            if ($null -eq $resource) { return (Get-FakeArmError -Status 404 -Code 'ResourceNotFound' -Message 'The resource was not found.') }
            $patched = Set-FakeArmPatch -Resource $resource -BodyText $bodyText -TagsApi:$isTags
            if ($patched.NotModelled) {
                $Arm.Violations.Add(('a change of tags that is not a merge, which the fake does not model: {0}' -f $url))
                throw 'FakeArm: a change of tags that is not a merge reached az'
            }
            if (-not $patched.Ok) { return (Get-FakeArmError -Status 400 -Code 'InvalidRequestContent' -Message 'The request content is not valid.') }
            Invoke-FakeArmMethodHook -Arm $Arm -Method 'PATCH' -Url $url
            if ($isTags) { return (ConvertTo-FakeArmTagsBody -Resource $resource -Key $key) }
            return (ConvertTo-FakeArmBody -Resource $resource)
        }
        'POST' {
            if ($postMatched.Count -gt 0 -and $null -eq $postAction) {
                # An action matches the url and its condition on the state does not hold: the service refuses the POST.
                return (Get-FakeArmError -Status $postMatched[0].RefusalStatus -Code $postMatched[0].RefusalCode -Message 'The operation is not allowed in the current state.')
            }
            if ($null -ne $postAction) { return (Invoke-FakeArmPostAction -Arm $Arm -Action $postAction -Url $url -CallInfo $callInfo) }
            $selected = Select-FakeArmResponse -Arm $Arm -Method 'POST' -Url $url
            if ($selected.Found) { return $selected.Body }
        }
        'DELETE' {
            if ($isTags) {
                $Arm.Violations.Add(('a DELETE of the tags API that the fake does not model: {0}' -f $url))
                throw 'FakeArm: a DELETE of the tags API reached az'
            }
            if ($null -eq $resource) {
                if ($Arm.MissingDelete -eq 'not-found') { return (Get-FakeArmError -Status 404 -Code 'ResourceNotFound' -Message 'The resource was not found.') }
                return
            }
            foreach ($pattern in $Arm.ParentConflict) {
                if (-not [regex]::IsMatch($key, $pattern, ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))) { continue }
                $children = @($Arm.Resources.Keys | Where-Object { $_.StartsWith($key + '/', [System.StringComparison]::OrdinalIgnoreCase) })
                if ($children.Count -gt 0) { return (Get-FakeArmError -Status 409 -Code 'ParentHasChildren' -Message 'The resource still has children.') }
            }
            Remove-FakeArmDescendant -Arm $Arm -Key $key -CallInfo $callInfo
            if ($resource.DeleteLagReads -gt 0) {
                $Arm.Removed.Add([pscustomobject]@{ Index = ($Arm.Log.Count - 1); Id = $key; Via = $callInfo.Via; Phase = $callInfo.Phase })
                $resource.Deleting = $true
                $resource.ReadsLeft = $resource.DeleteLagReads
                return
            }
            $Arm.Removed.Add([pscustomobject]@{ Index = ($Arm.Log.Count - 1); Id = $key; Via = $callInfo.Via; Phase = $callInfo.Phase })
            $null = $Arm.Resources.Remove($key)
            return
        }
    }
}
