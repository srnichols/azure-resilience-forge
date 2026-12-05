#Requires -Version 7.4

# The shared kit of the TtlSweeper tests: a fake Azure world and its mocks, the fixture readers and the child-script fakes. Dot-sourced by the test files in
# tests/unit/drill-lifecycle/; it is not a test and defines functions only. Every valid tag set comes from Get-ForgeRunTag: this file writes no run tag key by hand.

Set-StrictMode -Version Latest

$script:SweeperRoot = $PSScriptRoot
$script:SweeperSubscription = '00000000-0000-0000-0000-000000000000'
$script:SweeperRunA = 'dr-20261025-62a956fd'

function Get-SweeperFixturePath { param([Parameter(Mandatory)][string]$Name) Join-Path $script:SweeperRoot $Name }

function Read-SweeperFixture {
    # A fixture as the wrappers would hand it over: ConvertFrom-Json, so a text of a date is a DateTime.
    param([Parameter(Mandatory)][string]$Name)
    ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-SweeperFixturePath -Name $Name))) -Depth 30
}

function ConvertTo-SweeperObject {
    # The round trip through JSON text that a wrapper does: ConvertTo-Json, then ConvertFrom-Json (dates become DateTime).
    param([Parameter(Mandatory)][AllowNull()]$Value)
    ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 30 -Compress) -Depth 30
}

function ConvertTo-SweeperTagObject {
    # A tag object built from JSON text, so that a defect can be planted without writing a run tag key in a hashtable (the negative-resource rule of the run tag check).
    param([Parameter(Mandatory)][string]$Json)
    ConvertFrom-Json -InputObject $Json -Depth 30
}

function New-SweeperClock {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a value in memory.')]
    param()
    [datetime]::new(2026, 10, 25, 12, 0, 0, [System.DateTimeKind]::Utc)
}

function New-SweeperArmError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
    param([Parameter(Mandatory)][int]$Status)
    $exception = [ScanAzRestFailed]::new(1, $Status, $null, [string[]]@(), 'az rest failed.')
    [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function New-SweeperWorld {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a fake in memory.')]
    param()
    $world = [pscustomobject]@{
        Resource    = [System.Collections.Generic.List[object]]::new()
        Group       = [System.Collections.Generic.List[object]]::new()
        Assignment  = [System.Collections.Generic.List[object]]::new()
        Stack       = [System.Collections.Generic.List[object]]::new()
        Tags        = @{}
        Pages       = @{}
        Location    = @{}
        VaultItems  = @{}
        Description = @{}
        Lines       = @{}
        GraphError  = $false
        Calls       = [System.Collections.Generic.List[string]]::new()
        Methods     = [System.Collections.Generic.List[string]]::new()
    }
    # The list of deployment stacks of the subscription: empty unless a test adds one (a page of the documented shape: value[] and no nextLink).
    $world.Pages[('/subscriptions/{0}/providers/microsoft.resources/deploymentstacks' -f $script:SweeperSubscription)] = @((ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = @() })))
    $world
}

function Set-SweeperTag {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
    # What the Tags API answers for a scope: tags (an object), a number (an HTTP status that the read fails with) or nothing (404).
    param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][string]$Scope, [AllowNull()]$Tag)
    $World.Tags[$Scope.ToLowerInvariant()] = $Tag
}

function Resolve-SweeperArm {
    # The router of the fake ARM: one answer or one thrown error for a URI and its query parameters.
    param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][string]$Uri, $UriParameter)
    $World.Calls.Add('arm ' + $Uri)
    $path = ($Uri -split '\?')[0].ToLowerInvariant()
    $skip = $null
    if ($null -ne $UriParameter) { foreach ($key in $UriParameter.Keys) { if ($key -ieq '$skiptoken') { $skip = [string]$UriParameter[$key] } } }
    if ($path.EndsWith('/providers/microsoft.resources/tags/default')) {
        $scope = $path.Substring(0, $path.Length - '/providers/microsoft.resources/tags/default'.Length)
        if (-not $World.Tags.ContainsKey($scope)) { throw (New-SweeperArmError -Status 404) }
        $tag = $World.Tags[$scope]
        if ($tag -is [int]) { throw (New-SweeperArmError -Status $tag) }
        return (ConvertTo-SweeperObject -Value ([pscustomobject]@{ id = $scope + '/providers/Microsoft.Resources/tags/default'; name = 'default'; properties = [pscustomobject]@{ tags = $tag }; type = 'Microsoft.Resources/tags' }))
    }
    if ($path.EndsWith('/resources') -or $path.EndsWith('/backupprotecteditems') -or $path.EndsWith('/backupinstances') -or $path.EndsWith('/deploymentstacks')) {
        $key = $path
        if (-not $World.Pages.ContainsKey($key)) { throw (New-SweeperArmError -Status 404) }
        $pages = $World.Pages[$key]
        if ($pages -is [int]) { throw (New-SweeperArmError -Status $pages) }
        $index = 0
        if ($null -ne $skip) { $index = [int]($skip -replace '[^0-9]', '') }
        $page = @($pages)[$index]
        if ($page -is [int]) { throw (New-SweeperArmError -Status $page) }
        return $page
    }
    if ($path -match '/providers/microsoft\.authorization/roleassignments/[^/]+\z') {
        if (-not $World.Description.ContainsKey($path)) { throw (New-SweeperArmError -Status 404) }
        return (ConvertTo-SweeperObject -Value ([pscustomobject]@{ properties = [pscustomobject]@{ description = $World.Description[$path] } }))
    }
    if ($path -match '/resourcegroups/[^/]+\z') {
        if (-not $World.Location.ContainsKey($path)) { throw (New-SweeperArmError -Status 404) }
        return (ConvertTo-SweeperObject -Value ([pscustomobject]@{ id = $path; name = 'group'; location = $World.Location[$path]; properties = [pscustomobject]@{ provisioningState = 'Succeeded' } }))
    }
    throw (New-SweeperArmError -Status 404)
}

function Resolve-SweeperArmCall {
    # The body of every Invoke-ScanAzRest mock. An unbound -UriParameter is an undefined variable under StrictMode, and $PSBoundParameters is not that of the mocked command inside a Pester 5 mock:
    # the values are read from the scope of the mock (the lookup is dynamic), and are $null when the module did not pass them. The method is recorded: every call of the sweeper reads (GET).
    param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][string]$Uri)
    $parameter = Get-Variable -Name UriParameter -ValueOnly -ErrorAction SilentlyContinue
    $method = Get-Variable -Name Method -ValueOnly -ErrorAction SilentlyContinue
    $World.Methods.Add($(if ($null -eq $method) { 'GET' } else { [string]$method }))
    Resolve-SweeperArm -World $World -Uri $Uri -UriParameter $parameter
}

function Resolve-SweeperGraph {
    param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][string]$Query)
    $World.Calls.Add('graph')
    if ($World.GraphError) { throw (New-SweeperArmError -Status 500) }
    $rows = $World.Resource
    if ($Query.StartsWith('resourcecontainers', [System.StringComparison]::Ordinal)) { $rows = $World.Group }
    elseif ($Query.StartsWith('authorizationresources', [System.StringComparison]::Ordinal)) { $rows = $World.Assignment }
    [pscustomobject]@{ Rows = $rows.ToArray(); Truncated = $false }
}

function Resolve-SweeperLog {
    param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][string]$Query)
    $World.Calls.Add('log')
    $match = [regex]::Match($Query, '"runId":"(?<run>dr-[0-9]{8}-[0-9a-f]{8})"')
    $rows = @()
    if ($match.Success -and $World.Lines.ContainsKey($match.Groups['run'].Value)) {
        $lines = $World.Lines[$match.Groups['run'].Value]
        if ($lines -is [string] -and $lines -ceq 'throw') { throw (New-SweeperArmError -Status 500) }
        $rows = @($lines | ForEach-Object { [pscustomobject]@{ TimeGenerated = [datetime]::UtcNow; Log_s = $_ } })
    }
    [pscustomobject]@{ Rows = $rows; Partial = $false }
}

function Add-SweeperRow {
    # A Resource Graph row (a resource, a group or a role assignment) from an object with the members of the projection.
    param([Parameter(Mandatory)]$World, [Parameter(Mandatory)][ValidateSet('resource', 'group', 'assignment')][string]$Kind, [Parameter(Mandatory)]$Row)
    $copy = ConvertTo-SweeperObject -Value $Row
    switch ($Kind) { 'resource' { $World.Resource.Add($copy) } 'group' { $World.Group.Add($copy) } 'assignment' { $World.Assignment.Add($copy) } }
}

function New-SweeperRowObject {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
    param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][AllowNull()]$Tag)
    $provider = $Type
    $id = '/subscriptions/{0}/resourceGroups/{1}/providers/{2}/{3}' -f $script:SweeperSubscription, $Group, $provider, $Name
    [pscustomobject]@{ id = $id; name = $Name; type = $Type.ToLowerInvariant(); resourceGroup = $Group; subscriptionId = $script:SweeperSubscription; location = 'westus'; tags = $Tag }
}

function New-SweeperGroupRow {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowNull()]$Tag)
    [pscustomobject]@{ id = '/subscriptions/{0}/resourceGroups/{1}' -f $script:SweeperSubscription, $Name; name = $Name; type = 'microsoft.resources/subscriptions/resourcegroups'; resourceGroup = $Name; subscriptionId = $script:SweeperSubscription; location = 'westus'; tags = $Tag }
}

function New-SweeperAssignmentRow {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string]$Description)
    [pscustomobject]@{ id = $Scope + '/providers/Microsoft.Authorization/roleAssignments/' + $Name; name = $Name; type = 'microsoft.authorization/roleassignments'; subscriptionId = $script:SweeperSubscription; scope = $Scope; description = $Description; roleDefinitionId = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/00000000-0000-0000-0000-000000000001'; principalType = 'ServicePrincipal' }
}

function Get-SweeperCallContext {
    New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddHours(1)) -SubscriptionId $script:SweeperSubscription
}

function New-SweeperChildScript {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it writes a fake script into a folder of the test.')]
    # A fake child script (the cleanup script or the orphan check) that appends its arguments to a log file and exits with the code in a file; used by the tests that run the real
    # process path. Returns the paths.
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Name, [int]$ExitCode = 0, [string]$Text = '')
    $log = Join-Path $Folder ($Name + '.log')
    $path = Join-Path $Folder ($Name + '.ps1')
    $body = @(
        '[CmdletBinding(SupportsShouldProcess, ConfirmImpact = ''High'')]'
        'param([string]$TwinRg = '''', [string]$SubscriptionId = '''', [string]$ArtifactDir = '''', [string]$RunId = '''', [switch]$DryRun)'
        '$ErrorActionPreference = ''Stop'''
        'if (-not $PSCmdlet.ShouldProcess(''x'', ''y'')) { Write-Output ''refused by the confirmation''; exit 9 }'
        ('Add-Content -LiteralPath ''{0}'' -Value ($MyInvocation.Line + '' | '' + ($PSBoundParameters.Keys -join '','') + '' | dry='' + $DryRun.IsPresent)' -f $log)
        ('if (''{0}'' -ne '''') {{ Write-Output ''{0}'' }}' -f $Text)
        ('exit {0}' -f $ExitCode)
    )
    [System.IO.File]::WriteAllLines($path, $body)
    [pscustomobject]@{ Path = $path; Log = $log }
}
