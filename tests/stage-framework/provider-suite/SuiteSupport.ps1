#Requires -Version 7.4

# The helpers of the generic restore-provider suite. Invoke-RestoreProviderSuite.ps1 dot-sources this file after
# FakeArm.ps1. It holds only functions: they read a fixture directory, build the context of a call (the ONE function of the suite that does),
# put the fake ARM behind the real Invoke-ScanAzRest, run the provider through the real Invoke-RestoreProvider and answer questions about what the
# fake saw. Nothing here replaces Invoke-ScanAzRest, Invoke-CleanupDelete or Invoke-RestoreCleanup, and nothing calls Azure.

Set-StrictMode -Version Latest

# The suite side of the service model of the suite v2 (the model, the clock and the context options of a scenario, the checks of a POST, Expand-SuiteFixture): functions only.
. (Join-Path $PSScriptRoot 'SuiteModel.ps1')

function Import-SuiteFixture {
    <#
    .SYNOPSIS
        Reads a fixture directory: scenario.json, faults.json and every responses/*.json. It never throws: what is wrong is listed in Problems.

    .DESCRIPTION
        responses/*.json holds arrays of {method, pattern, body}; the body is kept as the raw JSON text, so a date stays text until the provider
        parses it, as it does when az prints it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$FixtureDir)

    $problems = [System.Collections.Generic.List[string]]::new()
    $scenario = $null
    $faults = @{}
    $responses = [System.Collections.Generic.List[object]]::new()
    $dir = ''
    $model = $null
    $recoveryPoint = $null
    $sourceResource = $null
    if ([string]::IsNullOrWhiteSpace($FixtureDir) -or -not [System.IO.Directory]::Exists($FixtureDir)) { $problems.Add('the fixture directory is empty or does not exist') }
    else {
        $dir = [System.IO.Path]::GetFullPath($FixtureDir)
        $scenarioPath = Join-Path $dir 'scenario.json'
        if (-not [System.IO.File]::Exists($scenarioPath)) { $problems.Add('scenario.json is missing') }
        else {
            $scenarioText = [System.IO.File]::ReadAllText($scenarioPath)
            try { $scenario = ConvertFrom-Json -InputObject $scenarioText -ErrorAction Stop }
            catch { $problems.Add('scenario.json is not valid JSON') }
            if ($null -ne $scenario) {
                # The optional members of the suite v2 (the model, the clock, the options of the context, expected.sourceVault, service.creatingMethod): what is wrong with them is a problem.
                $read = Read-SuiteModel -ScenarioText $scenarioText
                $model = $read.Model
                foreach ($text in @($read.Problem)) { $problems.Add($text) }
                # The suite v2.3: the point that the context holds, and the resources that exist before the run with the properties that the provider reads.
                $recovery = Read-SuiteContextRecoveryPoint -ScenarioText $scenarioText
                $recoveryPoint = $recovery.Value
                foreach ($text in @($recovery.Problem)) { $problems.Add($text) }
                $sources = Read-SuiteSourceResource -ScenarioText $scenarioText
                $sourceResource = $sources.Resource
                foreach ($text in @($sources.Problem)) { $problems.Add($text) }
                $repoRoot = Get-SuiteRepoRoot
                foreach ($text in @(Get-SuiteScenarioOptionProblem -Scenario $scenario -RepoRoot $repoRoot)) { $problems.Add($text) }
                $stamp = Get-SuiteFutureStampProblem -Text $(if ($null -ne $model) { $model.Raw } else { '' }) -Where 'model'
                if ($stamp) { $problems.Add($stamp) }
            }
        }
        $faultPath = Join-Path $dir 'faults.json'
        if (-not [System.IO.File]::Exists($faultPath)) { $problems.Add('faults.json is missing') }
        else {
            try {
                $parsed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($faultPath)) -ErrorAction Stop
                foreach ($property in $parsed.PSObject.Properties) {
                    # A provenance member is the note of a committed template and no fault.
                    if ([string]::Equals($property.Name, 'provenance', [System.StringComparison]::Ordinal)) { continue }
                    $faults[$property.Name] = $property.Value
                }
            }
            catch { $problems.Add('faults.json is not a JSON object') }
        }
        $responseDir = Join-Path $dir 'responses'
        if (-not [System.IO.Directory]::Exists($responseDir)) { $problems.Add('the responses folder is missing') }
        else {
            foreach ($file in @(Get-ChildItem -LiteralPath $responseDir -Filter '*.json' -File | Sort-Object -Property Name)) {
                try {
                    $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($file.FullName))
                    try {
                        # A file is an array of entries, or an object that carries them in responses beside a provenance member (a template that a group keeps under its own leak check).
                        $list = $document.RootElement
                        if ($list.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) { $list = Get-SuiteJsonMember -Element $list -Name 'responses' }
                        $added = [System.Collections.Generic.List[object]]::new()
                        foreach ($element in $list.EnumerateArray()) {
                            $bodyElement = Get-SuiteJsonMember -Element $element -Name 'body'
                            $bodiesElement = Get-SuiteJsonMember -Element $element -Name 'bodies'
                            if ($null -eq $bodyElement -and $null -eq $bodiesElement) { throw [System.InvalidOperationException]::new('an entry has neither body nor bodies') }
                            if ($null -ne $bodyElement -and $null -ne $bodiesElement) { $problems.Add(('responses/{0} has an entry with both body and bodies' -f $file.Name)); continue }
                            $bodies = $null
                            $body = $null
                            if ($null -ne $bodiesElement) {
                                $texts = [System.Collections.Generic.List[string]]::new()
                                foreach ($item in $bodiesElement.EnumerateArray()) { $texts.Add($item.GetRawText()) }
                                if ($texts.Count -eq 0) { throw [System.InvalidOperationException]::new('an entry has an empty list of bodies') }
                                $bodies = $texts.ToArray()
                                $body = $bodies[0]
                            }
                            else { $body = $bodyElement.GetRawText() }
                            $when = $null
                            $whenElement = Get-SuiteJsonMember -Element $element -Name 'when'
                            if ($null -ne $whenElement) { $when = Read-SuiteTextTable -Element $whenElement -Path ('responses/{0} when' -f $file.Name) -Problem $problems }
                            $stamp = Get-SuiteFutureStampProblem -Text (@($bodies) + @($body) -join ' ') -Where ('responses/{0}' -f $file.Name)
                            if ($stamp) { $problems.Add($stamp) }
                            $added.Add([pscustomobject]@{ Method = $element.GetProperty('method').GetString(); Pattern = $element.GetProperty('pattern').GetString(); Body = $body; Bodies = $bodies; When = $when })
                        }
                        foreach ($entry in $added) { $responses.Add($entry) }
                    }
                    finally { $document.Dispose() }
                }
                catch { $problems.Add(('responses/{0} is not an array of {{method, pattern, body}}' -f $file.Name)) }
            }
        }
    }
    if ($null -ne $model -and $null -eq $model.ReadOnlyPost -and @($responses.ToArray() | Where-Object { $_.Method -ceq 'POST' }).Count -gt 0) {
        $problems.Add('model needs model.readOnlyPost when a response answers a POST: it says which POSTs are reads; write [] when none is')
    }
    [pscustomobject]@{ Dir = $dir; Scenario = $scenario; Faults = $faults; Responses = $responses.ToArray(); Problems = $problems.ToArray(); Model = $model; RecoveryPoint = $recoveryPoint; SourceResource = $sourceResource }
}

function Get-SuiteMember {
    <#
    .SYNOPSIS
        A member of a parsed JSON object, or the default when the object has none.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Default = $null)

    if ($null -eq $InputObject) { return $Default }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    $property.Value
}

function New-SuiteContext {
    <#
    .SYNOPSIS
        The context of one call, built by hand with the members of the stage context: the one place in the suite that builds one. The Extension object of
        the scenario is laid over the defaults of its keys after a check that it is an object; the stage orchestrator is never imported. The members stand in the order
        and have the types that New-StageContext gives them (tests/unit/stage-framework/ProviderSuiteContext.Tests.ps1 compares the two for every scenario),
        except Twin.VnetId, which only Resolve-TwinContext can fill.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Fixture,
        [string]$ArtifactsDir = '',
        # The suite v2: a virtual network for Twin.VnetId and a deadline for the call; absent, the fixture's context.twinVnetId and context.deadlineSeconds, else none, as before.
        [AllowNull()][AllowEmptyString()][string]$TwinVnetId,
        [AllowNull()][Nullable[datetime]]$DeadlineUtc
    )

    $source = $Fixture.Scenario.context
    $extension = [ordered]@{ TtlMinutes = 480; OssSubstrate = 'aks'; OssFixtureDir = ''; OssTestRepositoryGroup = '' }
    $given = Get-SuiteMember -InputObject $source -Name 'extension'
    if ($given -is [pscustomobject]) {
        foreach ($property in $given.PSObject.Properties) {
            # ConvertFrom-Json reads every integer as a [long] and New-StageContext stores an [int]: an integer that fits an [int] is carried as one. A [long] that does not fit stays as it is, and the constructor refuses it.
            $value = $property.Value
            if ($value -is [long] -and $value -ge [int]::MinValue -and $value -le [int]::MaxValue) { $value = [int]$value }
            $extension[$property.Name] = $value
        }
    }
    $vnetId = $null
    if ($PSBoundParameters.ContainsKey('TwinVnetId')) { if (-not [string]::IsNullOrEmpty($TwinVnetId)) { $vnetId = $TwinVnetId } }
    else {
        $fromFixture = Get-SuiteMember -InputObject $source -Name 'twinVnetId'
        if ($fromFixture -is [string] -and $fromFixture.Length -gt 0) { $vnetId = $fromFixture }
    }
    $deadline = $null
    if ($PSBoundParameters.ContainsKey('DeadlineUtc')) { if ($null -ne $DeadlineUtc) { $deadline = $DeadlineUtc.ToUniversalTime() } }
    else {
        $seconds = Get-SuiteMember -InputObject $source -Name 'deadlineSeconds'
        if ($seconds -is [long] -or $seconds -is [int] -or $seconds -is [double]) { $deadline = [datetime]::UtcNow.AddSeconds([double]$seconds) }
    }
    $subscription = [string]$source.subscriptionId
    # The suite v2.3: the point of context.recoveryPoint, a copy for each context so that a provider that changes it changes nothing of the fixture or of another call.
    $recoveryPoint = Get-SuiteMember -InputObject $Fixture -Name 'RecoveryPoint'
    if ($null -ne $recoveryPoint) {
        $copy = [ordered]@{}
        foreach ($property in $recoveryPoint.PSObject.Properties) { $copy[$property.Name] = $property.Value }
        $recoveryPoint = [pscustomobject]$copy
    }
    [pscustomobject]@{
        RunId               = [string]$source.runId
        SubscriptionId      = $subscription
        Region              = [string]$source.region
        SourceCellRg        = [string]$source.sourceCellRg
        TwinRg              = [string]$source.twinRg
        CellType            = 'validation-twin'
        WorkspaceResourceId = ''
        DrillWindow         = [pscustomobject]@{ Start = $null; End = $null }
        RestoredRefs        = @()
        WorkloadShapes      = [string[]]@()
        PriorResults        = @()
        ArtifactsDir        = $ArtifactsDir
        DeadlineUtc         = $deadline
        Stage               = 'restore'
        Manifest            = Get-SuiteMember -InputObject $Fixture.Scenario -Name 'manifest'
        Twin                = [pscustomobject]@{ SubscriptionId = $subscription; ResourceGroup = [string]$source.twinRg; Region = [string]$source.region; VnetId = $vnetId }
        Restore             = [pscustomobject]@{ Provider = $null; RecoveryPoint = $recoveryPoint; Timings = [pscustomobject]@{}; RestoredRefs = @(); CleanupRefs = @() }
        Extension           = [pscustomobject]$extension
    }
}

function Add-SuiteProbe {
    <#
    .SYNOPSIS
        Makes the fake read the cleanup refs of this context, as copies, at the moment of every call, so the suite can say which refs existed before a
        creating call was made (the later proof of a ref changes the ref itself, never its copy).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Context', Justification = 'The closure that the function builds reads it.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][pscustomobject]$Context)

    $Arm.Probe = {
        foreach ($ref in @($Context.Restore.CleanupRefs)) {
            $copy = [ordered]@{}
            foreach ($property in $ref.PSObject.Properties) { $copy[$property.Name] = $property.Value }
            [pscustomobject]$copy
        }
    }.GetNewClosure()
}

function New-SuiteArm {
    <#
    .SYNOPSIS
        The fake ARM of one scenario: the canned reads, the source resources, the service side of a service-named restore, the faults of the scenario
        and the hook that makes the deadline pass.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Fixture,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ProviderScript,
        [Parameter(Mandatory)][pscustomobject]$Scenario
    )

    $arm = New-FakeArm
    $model = Get-SuiteMember -InputObject $Fixture -Name 'Model'
    foreach ($response in $Fixture.Responses) {
        # A canned answer that is a list of bodies, and one that holds only while the state says so, are the suite v2's; the others are answered as before.
        $bodies = Get-SuiteMember -InputObject $response -Name 'Bodies'
        $when = Get-SuiteMember -InputObject $response -Name 'When'
        $responseArguments = @{ Arm = $arm; Method = $response.Method; Pattern = $response.Pattern }
        if ($null -ne $bodies) { $responseArguments['Bodies'] = [string[]]@($bodies) } else { $responseArguments['Body'] = $response.Body }
        if ($null -ne $when) { $responseArguments['When'] = $when }
        Add-FakeArmResponse @responseArguments
    }
    foreach ($resource in @(Get-SuiteSourceResource -Fixture $Fixture)) {
        $resourceArguments = @{ Arm = $arm; Id = [string]$resource.Id }
        if ($null -ne (Get-SuiteMember -InputObject $resource -Name 'Location')) { $resourceArguments['Location'] = [string]$resource.Location }
        if ($null -ne $resource.PropertiesJson) { $resourceArguments['Property'] = ConvertFrom-SuiteJsonObject -Text $resource.PropertiesJson }
        if ($null -ne $resource.Tags) { $resourceArguments['Tag'] = $resource.Tags }
        $null = Add-FakeArmResource @resourceArguments
    }
    $service = Get-SuiteMember -InputObject $Fixture.Scenario -Name 'service'
    if ((Get-SuiteMember -InputObject $Fixture.Scenario -Name 'serviceNamed' -Default $false) -eq $true -and $null -ne $service) {
        # The service makes the listed resources when its creating call is a PUT; when it is a POST, an action of model.posts makes them.
        if ((Get-SuiteCreatingMethod -Fixture $Fixture) -ceq 'PUT') { Add-FakeArmEffect -Arm $arm -Pattern ([string]$service.jobPattern) -ResourceId @($service.created | ForEach-Object { [string]$_ }) }
        foreach ($bystander in @(Get-SuiteMember -InputObject $service -Name 'bystanders' -Default @())) {
            $createdAt = $(if ((Get-SuiteMember -InputObject $bystander -Name 'createdAfterRequest' -Default $false) -eq $true) { [datetime]::UtcNow.AddMinutes(5) } else { [datetime]::UtcNow.AddHours(-1) })
            $arguments = @{ Arm = $arm; Id = [string]$bystander.id; CreatedAt = $createdAt }
            if ((Get-SuiteMember -InputObject $bystander -Name 'tagged' -Default $false) -eq $true) { $arguments['Tag'] = @{ drillId = $Context.RunId } }
            if ($null -ne $model) { $arguments['StampTimeCreated'] = $true }
            $null = Add-FakeArmResource @arguments
        }
    }
    if ($null -ne $model) {
        # The service model of the suite v2: the listing of types, the stamp of properties.timeCreated, the POSTs that are reads, the state and what the service does on a POST.
        $arm.ListTypes = $model.ListTypes
        $arm.StampTimeCreated = $true
        $arm.ReadOnlyPost = $model.ReadOnlyPost
        $arm.PutStamp = $model.ProvisioningState
        $arm.CascadeDelete = $model.CascadeDelete
        # The suite v2.4: a stamp for each kind of resource and the defaults that the service adds, in the order of the lists; a model that declares none has empty lists.
        foreach ($stamp in @(Get-SuiteMember -InputObject $model -Name 'ProvisioningStates' -Default @())) { Add-FakeArmStamp -Arm $arm -Pattern $stamp.Pattern -Member $stamp.Member -Value $stamp.Value }
        foreach ($default in @(Get-SuiteMember -InputObject $model -Name 'ServiceDefaults' -Default @())) { Add-FakeArmDefault -Arm $arm -Pattern $default.Pattern -Set @($default.Set) }
        foreach ($echo in @(Get-SuiteMember -InputObject $model -Name 'Echo' -Default @())) { Add-FakeArmEcho -Arm $arm -Pattern $echo.Pattern -Member @($echo.Member) -PrincipalId ([string]$echo.PrincipalId) }
        foreach ($parent in @(Get-SuiteMember -InputObject $model -Name 'ParentEntries' -Default @())) { Add-FakeArmParentEntry -Arm $arm -Pattern $parent.Pattern -Parent $parent.Parent -List $parent.List -Entry $parent.Entry }
        foreach ($pattern in @(Get-SuiteMember -InputObject $model -Name 'ListCollections' -Default @())) { Add-FakeArmListCollection -Arm $arm -Pattern $pattern }
        foreach ($name in @($model.State.Keys)) { $arm.State[[string]$name] = [string]$model.State[$name] }
        foreach ($post in $model.Posts) {
            $postArguments = @{ Arm = $arm; Name = $post.Name; Pattern = $post.Pattern; Creates = @($post.Creates); Removes = @($post.Removes); RefusalStatus = $post.RefusalStatus; RefusalCode = $post.RefusalCode; MaxPerCall = $post.MaxPerCall }
            if ($null -ne $post.When) { $postArguments['When'] = $post.When }
            if ($null -ne $post.Set) { $postArguments['Set'] = $post.Set }
            if ($null -ne $post.Answer) { $postArguments['Answer'] = $post.Answer }
            if ($null -ne $post.CoveredBy) { $postArguments['CoveredBy'] = $post.CoveredBy }
            if ($post.RemovesCreated) { $postArguments['RemovesCreated'] = $true }
            if ($post.SourceTrigger) { $postArguments['SourceTrigger'] = $true }
            if ($post.Repeatable) { $postArguments['Repeatable'] = $true }
            $null = Add-FakeArmPost @postArguments
        }
    }
    foreach ($name in @(Get-SuiteMember -InputObject $Scenario -Name 'faults' -Default @())) {
        $definition = $Fixture.Faults[[string]$name]
        $arguments = @{ Arm = $arm; Method = [string]$definition.method; Pattern = [string]$definition.pattern; Status = [int]$definition.status }
        $code = Get-SuiteMember -InputObject $definition -Name 'code'
        if ($null -ne $code) { $arguments['Code'] = [string]$code }
        $times = Get-SuiteMember -InputObject $definition -Name 'times'
        if ($null -ne $times) { $arguments['Times'] = [int]$times }
        if ((Get-SuiteMember -InputObject $definition -Name 'afterEffect' -Default $false) -eq $true) { $arguments['AfterEffect'] = $true }
        Add-FakeArmFault @arguments
    }
    $deadlinePattern = Get-SuiteMember -InputObject $Scenario -Name 'deadlineAfterPut'
    if ($null -ne $deadlinePattern) {
        Add-FakeArmHook -Arm $arm -Pattern ([string]$deadlinePattern) -Action ({ $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure())
    }
    $deadlinePost = Get-SuiteMember -InputObject $Scenario -Name 'deadlineAfterPost'
    if ($null -ne $deadlinePost) {
        Add-FakeArmHook -Arm $arm -Pattern ([string]$deadlinePost) -Method POST -Action ({ $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure())
    }
    $deadlinePatch = Get-SuiteMember -InputObject $Scenario -Name 'deadlineAfterPatch'
    if ($null -ne $deadlinePatch) {
        Add-FakeArmHook -Arm $arm -Pattern ([string]$deadlinePatch) -Method PATCH -Action ({ $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure())
    }
    $arm.CaptureStack = $true
    $arm.ProviderScript = $ProviderScript
    Add-SuiteProbe -Arm $arm -Context $Context
    $arm
}

function Invoke-SuiteProvider {
    <#
    .SYNOPSIS
        One call of the provider through the real Invoke-RestoreProvider: its result, or the error it raised.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Suite,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $plan = [pscustomobject]@{ chosen = $Suite.ProviderId; chosenKind = $Suite.Kind; skipped = @(); warnings = @() }
    $result = $null
    $failure = $null
    try { $result = Invoke-RestoreProvider -Plan $plan -Context $Context -ProviderRoot $Suite.ProviderRoot }
    catch { $failure = $_ }
    [pscustomobject]@{ Result = $result; Error = $failure }
}

function Invoke-SuiteScenario {
    <#
    .SYNOPSIS
        Runs one scenario on a fresh fake: the context, the fake, the provider. Call it from a Pester block, because it installs the mock of az.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Suite,
        [Parameter(Mandatory)][pscustomobject]$Fixture,
        [Parameter(Mandatory)][pscustomobject]$Scenario
    )

    $folder = ''
    if ((Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'context') -Name 'artifactsFolder' -Default $false) -eq $true) { $folder = New-SuiteArtifactFolder -Suite $Suite }
    $context = New-SuiteContext -Fixture $Fixture -ArtifactsDir $folder
    $arm = New-SuiteArm -Fixture $Fixture -Context $context -ProviderScript $Suite.ProviderScript -Scenario $Scenario
    Install-FakeArm -Arm $arm
    # The clock that a scenario names: the module is imported plainly and two of its commands are mocked with one fake clock, before the provider runs.
    $clock = Get-SuiteClockSpec -Scenario $Fixture.Scenario -RepoRoot (Get-SuiteRepoRoot)
    if ($null -ne $clock.Spec) { $null = Install-FakeArmClock -Arm $arm -Module $clock.Spec.Module -Now $clock.Spec.Now -Sleep $clock.Spec.Sleep -SleepParameter $clock.Spec.SleepParameter -SleepUnit $clock.Spec.SleepUnit }
    $call = Invoke-SuiteProvider -Suite $Suite -Context $context
    [pscustomobject]@{ Scenario = $Scenario; Context = $context; Arm = $arm; Result = $call.Result; Error = $call.Error; Calls = $arm.Log.Count; ArtifactsDir = $folder }
}

function Invoke-SuiteSecondCall {
    <#
    .SYNOPSIS
        A second call for the same run id on the same fake, with a new context: what idempotence is judged on.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Suite,
        [Parameter(Mandatory)][pscustomobject]$Fixture,
        [Parameter(Mandatory)][pscustomobject]$Run
    )

    # The second call finds the artifacts folder of its run, where the first call may have left a lease.
    $context = New-SuiteContext -Fixture $Fixture -ArtifactsDir ([string](Get-SuiteMember -InputObject $Run -Name 'ArtifactsDir' -Default ''))
    Add-SuiteProbe -Arm $Run.Arm -Context $context
    $from = $Run.Arm.Log.Count
    $call = Invoke-SuiteProvider -Suite $Suite -Context $context
    [pscustomobject]@{ Context = $context; Result = $call.Result; Error = $call.Error; From = $from }
}

function Get-SuiteHandlerRoot {
    <#
    .SYNOPSIS
        The folder of the cleanup handlers that the end-of-drill cleanup of the fixture uses, or an empty string for the default (core) handlers.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $relative = Get-SuiteMember -InputObject (Get-SuiteMember -InputObject $Fixture.Scenario -Name 'cleanup') -Name 'handlerRoot'
    if ($relative -isnot [string] -or $relative.Length -eq 0) { return '' }
    [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Fixture.Dir, $relative))
}

function Invoke-SuiteEndOfDrill {
    <#
    .SYNOPSIS
        What the driver does at the end of a drill: the real executor over the cleanup refs that the provider handed over, in a context that holds
        its restored refs.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Fixture,
        [Parameter(Mandatory)][pscustomobject]$Run
    )

    $Run.Context.Restore.RestoredRefs = @($Run.Result.restoredRefs)
    # The real driver passes -Confirm:$false (RestoreProvider.psm1 and the drill driver). A handler of impact High (the data services of the data-service-restore group) reads the preference of its caller and prompts below it: in a process that nobody can answer it fails inside ShouldProcess.
    $arguments = @{ CleanupRefs = @($Run.Result.cleanupRefs); Context = $Run.Context; Confirm = $false }
    $root = Get-SuiteHandlerRoot -Fixture $Fixture
    if ($root.Length -gt 0) { $arguments['HandlerRoot'] = $root }
    Invoke-RestoreCleanup @arguments
}

function Get-SuiteSourcePrefix {
    <#
    .SYNOPSIS
        The id prefixes of the source scopes of the fixture: a name is a resource group of the subscription of the context, an id is taken as it is.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Fixture)

    $subscription = [string]$Fixture.Scenario.context.subscriptionId
    $prefixes = [System.Collections.Generic.List[string]]::new()
    foreach ($scope in @(Get-SuiteMember -InputObject $Fixture.Scenario -Name 'sourceScopes' -Default @())) {
        $text = ([string]$scope).TrimEnd('/')
        if ($text.StartsWith('/subscriptions/', [System.StringComparison]::OrdinalIgnoreCase)) { $prefixes.Add($text + '/') }
        else { $prefixes.Add(('/subscriptions/{0}/resourceGroups/{1}/' -f $subscription, $text)) }
    }
    $prefixes.ToArray()
}

function Get-SuiteWriteCall {
    <#
    .SYNOPSIS
        The calls of the log that PUT, PATCH or DELETE (not read, not a POST), optionally those of a phase and those toward a set of id prefixes.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Arm,
        [string]$Phase,
        [string[]]$PathPrefix,
        # The suite v2: the POST that is the restore trigger of a source scope is not one of the writes that are looked for there.
        [switch]$ExceptSourceTrigger
    )

    $writes = @($Arm.Log.ToArray() | Where-Object { $_.Method -ceq 'PUT' -or $_.Method -ceq 'PATCH' -or $_.Method -ceq 'DELETE' -or ($_.Method -ceq 'POST' -and (Test-FakeArmPostIsWrite -Arm $Arm -Url $_.Url)) })
    if ($ExceptSourceTrigger) {
        $triggers = @($Arm.Posts | Where-Object { $_.SourceTrigger } | ForEach-Object { $_.Name })
        $skip = @($Arm.PostLog.ToArray() | Where-Object { $triggers -ccontains $_.Action } | ForEach-Object { $_.Index })
        $writes = @($writes | Where-Object { $skip -notcontains $_.Index })
    }
    if (-not [string]::IsNullOrEmpty($Phase)) { $writes = @($writes | Where-Object { [string]::Equals($_.Phase, $Phase, [System.StringComparison]::Ordinal) }) }
    if ($PSBoundParameters.ContainsKey('PathPrefix')) {
        $writes = @($writes | Where-Object {
                $path = $_.Path
                @($PathPrefix | Where-Object { $path.StartsWith($_, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
            })
    }
    $writes
}

function Get-SuiteProviderCreation {
    <#
    .SYNOPSIS
        The resources that the provider itself created (a PUT of an id that was not there), without those whose id matches the exempt pattern (the
        job of a service-named restore, which is no resource of the provider's own).
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [AllowNull()][AllowEmptyString()][string]$ExemptPattern = '')

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $creations = @($Arm.Created.ToArray() | Where-Object {
            [string]::Equals($_.Origin, 'provider', [System.StringComparison]::Ordinal) -and ([string]::IsNullOrEmpty($ExemptPattern) -or -not [regex]::IsMatch($_.Id, $ExemptPattern, $options))
        })
    $creations
}

function Get-SuiteExpectedGone {
    <#
    .SYNOPSIS
        What a call that did not complete must have removed again: every resource that the provider made (without the exempt ones) and every resource
        that the service made for it.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [AllowNull()][AllowEmptyString()][string]$ExemptPattern = '')

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $gone = @($Arm.Created.ToArray() | Where-Object {
            [string]::Equals($_.Origin, 'service', [System.StringComparison]::Ordinal) -or ([string]::IsNullOrEmpty($ExemptPattern) -or -not [regex]::IsMatch($_.Id, $ExemptPattern, $options))
        })
    $gone
}

function Get-SuiteRemoval {
    <#
    .SYNOPSIS
        The removals of the fake that took one resource away, in order.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][string]$Id)

    $removals = @($Arm.Removed.ToArray() | Where-Object { [string]::Equals($_.Id.TrimEnd('/'), $Id.TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase) })
    $removals
}

function Test-SuiteRefCover {
    <#
    .SYNOPSIS
        Whether a cleanup ref stands for a resource: the ref names it, or it is a scope-level ref (a group id) of the group that holds it. With Cascade (the cascadeDelete of the model, where
        the service removes the resources below the one it removes) the ref of a resource also stands for the resources below it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Ref, [Parameter(Mandatory)][string]$Id, [switch]$Cascade)

    $refId = ([string]$Ref.resourceId).TrimEnd('/')
    if ([string]::Equals($refId, $Id.TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($refId.IndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { return $Id.StartsWith($refId + '/providers/', [System.StringComparison]::OrdinalIgnoreCase) }
    $Cascade -and $Id.StartsWith($refId + '/', [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-SuiteIdSet {
    <#
    .SYNOPSIS
        Resource ids as a sorted set of lower-case texts (Azure compares ids without regard to letter case), the trailing slash cut.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Id = @())

    $set = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in @($Id)) {
        if ($null -eq $item) { continue }
        $null = $set.Add(([string]$item).TrimEnd('/').ToLowerInvariant())
    }
    @($set)
}

function Get-SuiteTagProblem {
    <#
    .SYNOPSIS
        What is wrong with the tags of a resource that a provider created: they must be the run tags of Get-ForgeRunTag for the run id and the TTL of
        the context (drillId, forge-drill-id, forge-ttl-minutes, forge-expires-utc), named exactly so, with the expiry the creation time plus the TTL.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Tag,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][int]$TtlMinutes,
        [Parameter(Mandatory)][datetime]$CreatedAt
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Tag -or @($Tag.Keys).Count -eq 0) {
        $problems.Add('the resource has no tags')
        return $problems.ToArray()
    }
    $names = @($Tag.Keys | ForEach-Object { [string]$_ })
    $expected = Get-ForgeRunTag -RunId $RunId -TtlMinutes $TtlMinutes
    foreach ($name in @('drillId', 'forge-drill-id', 'forge-ttl-minutes')) {
        if ($names -cnotcontains $name) { $problems.Add("the tag $name is missing"); continue }
        if (-not [string]::Equals([string]$Tag[$name], [string]$expected[$name], [System.StringComparison]::Ordinal)) { $problems.Add("the tag $name has the wrong value") }
    }
    if ($names -cnotcontains 'forge-expires-utc') { $problems.Add('the tag forge-expires-utc is missing') }
    else {
        $parsed = [datetime]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if (-not [datetime]::TryParseExact([string]$Tag['forge-expires-utc'], "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
            $problems.Add('the tag forge-expires-utc is not yyyy-MM-ddTHH:mm:ssZ')
        }
        elseif ([math]::Abs(($parsed - $CreatedAt.ToUniversalTime().AddMinutes($TtlMinutes)).TotalSeconds) -gt 120) {
            $problems.Add('the tag forge-expires-utc is not the creation time plus the TTL')
        }
    }
    if ($problems.Count -eq 0 -and -not (Test-ForgeRunTag -RunTag $Tag -RunId $RunId)) { $problems.Add('Test-ForgeRunTag refuses the tags') }
    $problems.ToArray()
}

function Get-SuiteRefProblem {
    <#
    .SYNOPSIS
        What is wrong with the order of the refs of one creating call: the refs that existed at the moment of the call must hold a ref of the run for
        the resource that the call made.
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
    # With the cascadeDelete of the model the ref of a resource above the one that was created is the ref that has to exist: the service removes what lies below with it.
    $cascade = (Get-SuiteMember -InputObject $Arm -Name 'CascadeDelete' -Default $false) -eq $true
    $own = @(@($entry.Refs) | Where-Object {
            $refId = ([string]$_.resourceId).TrimEnd('/')
            [string]::Equals($refId, $Creation.Id, [System.StringComparison]::OrdinalIgnoreCase) -or ($cascade -and $refId.IndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and ([string]$Creation.Id).StartsWith($refId + '/', [System.StringComparison]::OrdinalIgnoreCase))
        })
    if ($own.Count -eq 0) { $problems.Add(('no cleanup ref existed when {0} was created' -f $Creation.Id)) }
    elseif (@($own | Where-Object { [string]::Equals([string]$_.createdByRunId, $RunId, [System.StringComparison]::Ordinal) -and -not [string]::IsNullOrEmpty([string]$_.kind) }).Count -eq 0) {
        $problems.Add(('the ref of {0} that existed at its creation names no kind or another run' -f $Creation.Id))
    }
    $problems.ToArray()
}

function Get-SuiteScriptFact {
    <#
    .SYNOPSIS
        What the text of a provider script says: its parameters, whether a try block has a finally block that calls Invoke-RestoreCleanup, and how
        many times it writes the verb DELETE as a bareword or a string.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $parameters = @()
    $preflightIsSwitch = $false
    if ($null -ne $ast.ParamBlock) {
        $parameters = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $preflight = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Preflight' })
        $preflightIsSwitch = $preflight.Count -eq 1 -and $preflight[0].StaticType -eq [switch]
    }
    $cleanupInFinally = $false
    foreach ($try in @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] }, $true))) {
        if ($null -eq $try.Finally) { continue }
        $calls = @($try.Finally.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Invoke-RestoreCleanup', [System.StringComparison]::Ordinal) }, $true))
        if ($calls.Count -gt 0) { $cleanupInFinally = $true }
    }
    $verbKinds = @('Generic', 'Identifier', 'StringLiteral', 'StringExpandable')
    $deleteVerbs = @($tokens | Where-Object { $verbKinds -contains [string]$_.Kind -and [string]::Equals($_.Text.Trim([char]39, [char]34), 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) })
    [pscustomobject]@{ ParseErrorCount = @($errors).Count; Parameter = $parameters; PreflightIsSwitch = $preflightIsSwitch; CleanupInFinally = $cleanupInFinally; DeleteVerbCount = $deleteVerbs.Count }
}
