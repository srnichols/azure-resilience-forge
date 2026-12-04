#Requires -Version 7.4
#Requires -Modules Pester

# The generic restore-provider suite v2, part 1: the fake of ARM. What it guards: what FakeArmModel.ps1 and the additions to FakeArm.ps1 give the suite for a
# provider whose restore is a POST or a state machine: PATCH of a resource and of its tags API (a merge, faultable), the actions of the service on a POST (they make and remove
# resources, change the state, answer, run hooks), the state variables, the canned reads that answer a list of bodies in turn and the time tokens, the listing of a type of a group
# with the properties.timeCreated that the service stamps, the state that it stamps on what it makes (the provisioningState of a data service), the removal of a resource that takes the resources below it
# with it, the POST that is a write only when the fixture lists its read-only POSTs, and the one fake clock. Every call goes through
# the real Invoke-ScanAzRest, so the wrapper builds the call as it does for a provider. Nothing is written outside $TestDrive and az is never reached.

Describe 'the fake of ARM of the suite v2' {

    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:SuiteDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite'
        $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        . (Join-Path $script:SuiteDir 'FakeArm.ps1')
        # CI runs every file of tests/unit in one Pester process: what this file changes in the process is given back in AfterAll (the lib modules that other files loaded stay).
        $script:ExitCodeBefore = Get-FakeArmExitCode
        $script:LibStateBefore = Get-FakeArmLibState
        $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
        function global:az { throw 'az was called by a test that must never call it' }
        Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
        $script:Sub = '/subscriptions/00000000-0000-0000-0000-000000000003'
        $script:Group = "$script:Sub/resourceGroups/rg-twin"
        $script:Api = 'api-version=2026-01-01'

        function Invoke-Rest {
            param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path, [object]$Body)
            if ($PSBoundParameters.ContainsKey('Body')) { Invoke-ScanAzRest -Context $script:Ctx -Uri "${Path}?$script:Api" -Method $Method -Body $Body }
            else { Invoke-ScanAzRest -Context $script:Ctx -Uri "${Path}?$script:Api" -Method $Method }
        }
        function Get-Failure {
            param([Parameter(Mandatory)][scriptblock]$Script)
            try { & $Script; $null } catch { $_ }
        }
        function Add-Disk {
            param([Parameter(Mandatory)][string]$Name, [hashtable]$Tag, [hashtable]$Property)
            $arguments = @{ Arm = $script:Arm; Id = "$script:Group/providers/Microsoft.Compute/disks/$Name" }
            if ($PSBoundParameters.ContainsKey('Tag')) { $arguments['Tag'] = $Tag }
            if ($PSBoundParameters.ContainsKey('Property')) { $arguments['Property'] = $Property }
            Add-FakeArmResource @arguments
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
        if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
        [System.AppContext]::SetData('ForgeProviderSuiteClock', $null)
        Restore-FakeArmExitCode -State $script:ExitCodeBefore
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        $script:Ctx = [pscustomobject]@{ DeadlineUtc = $null }
    }

    Context 'a new fake' {

        It 'has no state, no action, no POST in its log, no list of read-only POSTs, no listing of types, no stamp and no clock: the defaults of the suite v2 change nothing' {
            $script:Arm.State.Count | Should -Be 0
            $script:Arm.Posts.Count | Should -Be 0
            $script:Arm.PostLog.Count | Should -Be 0
            $script:Arm.ReadOnlyPost | Should -BeNullOrEmpty
            $script:Arm.ListTypes | Should -BeFalse
            $script:Arm.StampTimeCreated | Should -BeFalse
            $script:Arm.Clock | Should -BeNullOrEmpty
            $script:Arm.PutStamp | Should -BeNullOrEmpty
            $script:Arm.CascadeDelete | Should -BeFalse
        }

        It 'still refuses a POST that no canned answer and no action matches, and records it as a call it does not model' {
            $thrown = Get-Failure { Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/c/restore" }
            $thrown | Should -Not -BeNullOrEmpty
            $script:Arm.Violations.Count | Should -Be 1
            $script:Arm.PostLog.Count | Should -Be 0 -Because 'a POST that is refused is not an answered POST'
        }

        It 'does not list a type of a group unless the arm says so: a read of the collection is a canned read or a 404' {
            $null = Add-Disk -Name 'd1'
            (Get-Failure { Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks" }).Exception.StatusCode | Should -Be 404
            $script:Arm.ListTypes = $true
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks").value).Count | Should -Be 1
        }
    }

    Context 'PATCH of a resource' {

        It 'merges the tags: the names that it gives are added or overwritten and the others stay, and the moment of the change is kept' {
            $disk = Add-Disk -Name 'd1' -Tag @{ keep = 'k'; drillId = 'old' }
            $answer = Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ drillId = 'dr-1'; added = 'a' } }
            $answer.tags.keep | Should -BeExactly 'k'
            $answer.tags.drillId | Should -BeExactly 'dr-1'
            $answer.tags.added | Should -BeExactly 'a'
            $script:Arm.Resources[$disk.Id].TaggedAt | Should -Not -BeNullOrEmpty
            ([datetime]::UtcNow - $script:Arm.Resources[$disk.Id].TaggedAt).TotalSeconds | Should -BeLessThan 30
            @($script:Arm.Log | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 1
        }

        It 'gives a resource that had no tags the tags of the patch' {
            $disk = Add-Disk -Name 'd1'
            $script:Arm.Resources[$disk.Id].HasTags | Should -BeFalse
            $null = Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ drillId = 'dr-1' } }
            $script:Arm.Resources[$disk.Id].HasTags | Should -BeTrue
            (Invoke-Rest -Method GET -Path $disk.Id).tags.drillId | Should -BeExactly 'dr-1'
        }

        It 'keeps a tag value that looks like a date as the text that was sent' {
            $disk = Add-Disk -Name 'd1'
            $null = Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ 'forge-expires-utc' = '2026-10-22T16:00:00Z' } }
            [string]$script:Arm.Resources[$disk.Id].Tags['forge-expires-utc'] | Should -BeExactly '2026-10-22T16:00:00Z'
        }

        It 'merges the properties member by member, replaces what is not a table and removes a member that is null' {
            $disk = Add-Disk -Name 'd1' -Property @{ diskSizeGB = 128; encryption = @{ type = 'platform'; keep = 'x' }; zones = @('1') }
            $null = Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ properties = @{ encryption = @{ type = 'customer' }; zones = @('2', '3'); diskSizeGB = $null; added = 'a' } }
            $properties = $script:Arm.Resources[$disk.Id].Properties
            $properties.encryption.type | Should -BeExactly 'customer'
            $properties.encryption.keep | Should -BeExactly 'x' -Because 'a merge keeps the members that the patch does not name'
            @($properties.zones) | Should -Be @('2', '3')
            $properties.Contains('diskSizeGB') | Should -BeFalse
            $properties.added | Should -BeExactly 'a'
        }

        It 'never creates and never replaces: a resource that is not there is a 404 and nothing is made' {
            $thrown = Get-Failure { Invoke-Rest -Method PATCH -Path "$script:Group/providers/Microsoft.Compute/disks/nothing" -Body @{ tags = @{ a = 'b' } } }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $thrown.Exception.StatusCode | Should -Be 404
            $script:Arm.Resources.Count | Should -Be 0
            $script:Arm.Created.Count | Should -Be 0
        }

        It 'keeps the creation time, the id and the properties that the patch does not name' {
            $created = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc)
            $disk = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/disks/d9" -Property @{ diskSizeGB = 64 } -CreatedAt $created
            $null = Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ a = 'b' } }
            $script:Arm.Resources[$disk.Id].CreatedAt | Should -Be $created
            $script:Arm.Resources[$disk.Id].Properties.diskSizeGB | Should -Be 64
            $script:Arm.Created.Count | Should -Be 0 -Because 'a PATCH is no creation'
        }

        It 'refuses a PATCH that has no body, as a call that it does not model' {
            $disk = Add-Disk -Name 'd1'
            $null = Get-Failure { Invoke-Rest -Method PATCH -Path $disk.Id }
            $script:Arm.Violations.Count | Should -Be 1
        }

        It 'fails a PATCH for a fault, and only for the times that the fault says' {
            $disk = Add-Disk -Name 'd1'
            Add-FakeArmFault -Arm $script:Arm -Method PATCH -Pattern '/disks/d1\?' -Status 503 -Times 1
            (Get-Failure { Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ a = 'b' } } }).Exception.StatusCode | Should -Be 503
            $script:Arm.Resources[$disk.Id].HasTags | Should -BeFalse -Because 'a fault that is not after the effect leaves the resource as it was'
            $null = Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ a = 'b' } }
            $script:Arm.Resources[$disk.Id].Tags['a'] | Should -BeExactly 'b'
        }

        It 'applies the patch and then fails the call for a fault after the effect: the answer was lost' {
            $disk = Add-Disk -Name 'd1'
            Add-FakeArmFault -Arm $script:Arm -Method PATCH -Pattern '/disks/d1\?' -Status 0 -AfterEffect -Times 1
            $null = Get-Failure { Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ drillId = 'dr-1' } } }
            $script:Arm.Resources[$disk.Id].Tags['drillId'] | Should -BeExactly 'dr-1'
            $script:Arm.Faults[0].Remaining | Should -BeLessThan $script:Arm.Faults[0].Times
        }

        It 'does not apply a PUT fault to a PATCH, or a PATCH fault to a PUT' {
            $disk = Add-Disk -Name 'd1'
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern '/disks/d1\?' -Status 500
            $null = Invoke-Rest -Method PATCH -Path $disk.Id -Body @{ tags = @{ a = 'b' } }
            $script:Arm.Faults[0].Remaining | Should -Be $script:Arm.Faults[0].Times
        }

        It 'runs a hook of PATCH after the change was applied, for no other method, and not for a patch that did not happen' {
            $marks = [System.Collections.Generic.List[string]]::new()
            $arm = $script:Arm
            $disk = Add-Disk -Name 'd1'
            $diskId = $disk.Id
            $afterPatch = { $marks.Add(('patch:{0}' -f [string]$arm.Resources[$diskId].Tags['a'])) }.GetNewClosure()
            $afterPut = { $marks.Add('put') }.GetNewClosure()
            Add-FakeArmHook -Arm $script:Arm -Pattern '/disks/' -Action $afterPatch -Method PATCH
            Add-FakeArmHook -Arm $script:Arm -Pattern '/disks/' -Action $afterPut
            $null = Invoke-Rest -Method PATCH -Path $diskId -Body @{ tags = @{ a = 'b' } }
            @($marks) | Should -Be @('patch:b') -Because 'the hook of PATCH ran after the tags were merged, and the hook of PUT did not run'
            $null = Get-Failure { Invoke-Rest -Method PATCH -Path "$script:Group/providers/Microsoft.Compute/disks/d1x" -Body @{ tags = @{ a = 'c' } } }
            $script:Arm.Hooks[0].Fired | Should -Be 1 -Because 'a patch of a resource that is not there is a 404'
            $null = Invoke-Rest -Method PUT -Path $diskId -Body @{ tags = @{ a = 'd' } }
            $script:Arm.Hooks[0].Fired | Should -Be 1 -Because 'a PUT never fires a hook of PATCH'
            $script:Arm.Hooks[1].Fired | Should -Be 1 -Because 'and a PUT fires the hook of PUT'
        }
    }

    Context 'PATCH of the tags API of a resource' {

        BeforeEach {
            $script:Disk = Add-Disk -Name 'd1' -Tag @{ one = '1'; two = '2' }
            $script:TagsPath = $script:Disk.Id + '/providers/Microsoft.Resources/tags/default'
        }

        It 'merges by default and when it says Merge, and answers the tags API body' {
            $answer = Invoke-Rest -Method PATCH -Path $script:TagsPath -Body @{ properties = @{ tags = @{ two = 'II'; three = '3' } } }
            $answer.name | Should -BeExactly 'default'
            $answer.id | Should -BeExactly $script:TagsPath
            $answer.properties.tags.one | Should -BeExactly '1'
            $answer.properties.tags.two | Should -BeExactly 'II'
            $answer.properties.tags.three | Should -BeExactly '3'
            $null = Invoke-Rest -Method PATCH -Path $script:TagsPath -Body @{ operation = 'Merge'; properties = @{ tags = @{ four = '4' } } }
            $script:Arm.Resources[$script:Disk.Id].Tags['four'] | Should -BeExactly '4'
            $script:Arm.Resources[$script:Disk.Id].Tags['one'] | Should -BeExactly '1'
            $script:Arm.Resources[$script:Disk.Id].TaggedAt | Should -Not -BeNullOrEmpty
        }

        It 'does not model an operation other than Merge: <Operation> is a call that the fake does not model, a Violation, and it changes nothing' -ForEach @(
            @{ Operation = 'Replace' }
            @{ Operation = 'Delete' }
            @{ Operation = 'merge' }
            @{ Operation = 'Anything' }
        ) {
            $thrown = Get-Failure { Invoke-Rest -Method PATCH -Path $script:TagsPath -Body @{ operation = $Operation; properties = @{ tags = @{ x = 'y' } } } }
            $thrown | Should -Not -BeNullOrEmpty
            $script:Arm.Violations.Count | Should -Be 1
            $script:Arm.Violations[0] | Should -BeLike '*not a merge*'
            @($script:Arm.Resources[$script:Disk.Id].Tags.Keys | Sort-Object) | Should -Be @('one', 'two')
        }

        It 'is a 404 for a resource that is not there, and sees the tags that the resource carries through a GET' {
            (Get-Failure { Invoke-Rest -Method PATCH -Path "$script:Group/providers/Microsoft.Compute/disks/zz/providers/Microsoft.Resources/tags/default" -Body @{ properties = @{ tags = @{ a = 'b' } } } }).Exception.StatusCode | Should -Be 404
            $null = Invoke-Rest -Method PATCH -Path $script:TagsPath -Body @{ properties = @{ tags = @{ nine = '9' } } }
            (Invoke-Rest -Method GET -Path $script:TagsPath).properties.tags.nine | Should -BeExactly '9'
        }
    }

    Context 'the actions of the service on a POST' {

        BeforeEach {
            $script:RestoreUrl = "$script:Sub/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/rsv/backupFabrics/Azure/recoveryPoints/rp1/restore"
            $script:DiskA = "$script:Group/providers/Microsoft.Compute/disks/restored-a"
            $script:DiskB = "$script:Group/providers/Microsoft.Compute/disks/restored-b"
        }

        It 'makes the resources of the action with no tags, the creation time of the clock and properties.timeCreated, and records them as made by the service' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($script:DiskA, @{ Id = $script:DiskB; Properties = [ordered]@{ diskSizeGB = 128 }; MustBeTagged = $true })
            $before = [datetime]::UtcNow
            $null = Invoke-Rest -Method POST -Path $script:RestoreUrl
            $script:Arm.Resources.Count | Should -Be 2
            $made = $script:Arm.Resources[$script:DiskB]
            $made.HasTags | Should -BeFalse
            $made.Properties.diskSizeGB | Should -Be 128
            [string]$made.Properties.timeCreated | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z\z'
            [datetime]::Parse([string]$made.Properties.timeCreated, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal) | Should -BeGreaterOrEqual $before.AddSeconds(-1)
            $script:Arm.Created.Count | Should -Be 2
            @($script:Arm.Created | ForEach-Object { $_.Origin } | Sort-Object -Unique) | Should -Be @('service')
            @($script:Arm.Created | ForEach-Object { $_.Action } | Sort-Object -Unique) | Should -Be @('restore')
            @($script:Arm.Created | Where-Object { $_.MustBeTagged }).Count | Should -Be 1
            $script:Arm.Created[0].Index | Should -Be 0 -Because 'the index is the position of the creating call in the log'
        }

        It 'lists the made resources with their timeCreated when the arm lists types, and a resource that was there before stays as it is' {
            $script:Arm.ListTypes = $true
            $old = Add-Disk -Name 'restored-a' -Tag @{ bystander = 'yes' }
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($script:DiskA, $script:DiskB)
            $null = Invoke-Rest -Method POST -Path $script:RestoreUrl
            $script:Arm.Resources[$old.Id].Tags['bystander'] | Should -BeExactly 'yes'
            @($script:Arm.Created | ForEach-Object { $_.Id }) | Should -Be @($script:DiskB) -Because 'only a resource that was not there is made and recorded'
            $listed = @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks").value)
            $listed.Count | Should -Be 2
            @($listed | Where-Object { $_.name -ceq 'restored-b' })[0].properties.timeCreated | Should -Not -BeNullOrEmpty
        }

        It 'answers the text of the action, expands its time tokens, and answers nothing when it has none and no canned answer matches' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Answer '{ "jobId": "J-1", "at": "{{now}}" }'
            $answer = Invoke-Rest -Method POST -Path $script:RestoreUrl
            $answer.jobId | Should -BeExactly 'J-1'
            ([string]$answer.at) | Should -Not -Match '\{\{'
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'quiet' -Pattern '/quiet\?'
            Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/quiet" | Should -BeNullOrEmpty
        }

        It 'answers a canned POST answer when the action has no answer of its own' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?'
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern '/restore\?' -Body '{ "jobId": "J-9" }'
            (Invoke-Rest -Method POST -Path $script:RestoreUrl).jobId | Should -BeExactly 'J-9'
        }

        It 'fires only while its condition on the state holds, refuses with 409 Conflict otherwise, and changes the state when it fires' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'start' -Pattern '/start\?' -When @{ item = '' } -Set @{ item = 'pending' }
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/start"
            $script:Arm.State['item'] | Should -BeExactly 'pending'
            $thrown = Get-Failure { Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/start" }
            $thrown.Exception.StatusCode | Should -Be 409
            $script:Arm.Posts[0].Fired | Should -Be 1
            $script:Arm.PostLog.Count | Should -Be 2
        }

        It 'refuses with the status and the code that the action names' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'clean' -Pattern '/clean\?' -When @{ item = 'pending' } -RefusalStatus 400 -RefusalCode 'NothingPending'
            $thrown = Get-Failure { Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/clean" }
            $thrown.Exception.StatusCode | Should -Be 400
            $thrown.Exception.ServiceErrorCode | Should -BeExactly 'NothingPending'
        }

        It 'takes the first action whose pattern matches and whose condition holds, in the order in which they were added' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'first' -Pattern '/go\?' -When @{ mode = 'a' } -Set @{ chose = 'first' }
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'second' -Pattern '/go\?' -Set @{ chose = 'second' }
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/go"
            $script:Arm.State['chose'] | Should -BeExactly 'second' -Because 'the condition of the first does not hold'
            $script:Arm.State['mode'] = 'a'
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/go"
            $script:Arm.State['chose'] | Should -BeExactly 'first'
            @($script:Arm.PostLog | ForEach-Object { $_.Action }) | Should -Be @('second', 'first')
        }

        It 'removes the resources that it names and records the removal with the call stack, and one that is not there is not an error' {
            $keep = Add-Disk -Name 'keep'
            $gone = Add-Disk -Name 'gone'
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'cleanup' -Pattern '/cleanup\?' -Removes @($gone.Id, "$script:Group/providers/Microsoft.Compute/disks/never-there")
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/cleanup"
            Test-FakeArmResource -Arm $script:Arm -Id $gone.Id | Should -BeFalse
            Test-FakeArmResource -Arm $script:Arm -Id $keep.Id | Should -BeTrue
            $script:Arm.Removed.Count | Should -Be 1
            $script:Arm.Removed[0].Id | Should -BeExactly $gone.Id
            $script:Arm.Removed[0].Phase | Should -BeExactly 'none'
        }

        It 'removes everything that an action made, and nothing that the provider or the source made' {
            $source = Add-Disk -Name 'source'
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($script:DiskA, $script:DiskB)
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'cleanup' -Pattern '/cleanup\?' -RemovesCreated
            $own = "$script:Group/providers/Microsoft.Compute/disks/made-by-the-provider"
            $null = Invoke-Rest -Method PUT -Path $own -Body @{ location = 'westus'; properties = @{} }
            $null = Invoke-Rest -Method POST -Path $script:RestoreUrl
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/cleanup"
            @($script:Arm.Resources.Keys | Sort-Object) | Should -Be @($source.Id, $own | Sort-Object) -Because 'the source and the resource that the provider made are not what the action made'
            @($script:Arm.Removed | ForEach-Object { $_.Id } | Sort-Object) | Should -Be @($script:DiskA, $script:DiskB)
        }

        It 'records every POST in the log of POSTs, with the name of the action that answered it, or an empty name for a canned answer' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?'
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern '/validate\?' -Body '{ "ok": true }'
            $null = Invoke-Rest -Method POST -Path $script:RestoreUrl
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/validate"
            @($script:Arm.PostLog | ForEach-Object { $_.Action }) | Should -Be @('restore', '')
            $script:Arm.PostLog[0].Index | Should -Be 0
            $script:Arm.PostLog[1].Index | Should -Be 1
            $script:Arm.PostLog[0].Url | Should -Match '/restore\?api-version='
            $script:Arm.PostLog[0].Phase | Should -BeExactly 'none'
        }

        It 'records a POST that the service refused under the name of the action that it matched, so a POST that was sent twice was sent twice whether or not the service took the second' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'start' -Pattern '/start\?' -When @{ machine = 'idle' } -Set @{ machine = 'running' }
            $script:Arm.State['machine'] = 'idle'
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/start"
            $script:Arm.State['machine'] | Should -BeExactly 'running'
            $thrown = Get-Failure { Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/start" }
            $thrown.Exception.StatusCode | Should -Be 409
            @($script:Arm.PostLog | ForEach-Object { $_.Action }) | Should -Be @('start', 'start')
            $script:Arm.Posts[0].Fired | Should -Be 1 -Because 'the service took the first and refused the second'
        }

        It 'fails a POST for a fault, and a fault after the effect applies the action first and answers nothing' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($script:DiskA) -Set @{ restore = 'running' } -Answer '{ "jobId": "J-1" }'
            Add-FakeArmFault -Arm $script:Arm -Method POST -Pattern '/restore\?' -Status 0 -AfterEffect -Times 1
            $thrown = Get-Failure { Invoke-Rest -Method POST -Path $script:RestoreUrl }
            $thrown | Should -Not -BeNullOrEmpty
            Test-FakeArmResource -Arm $script:Arm -Id $script:DiskA | Should -BeTrue
            $script:Arm.State['restore'] | Should -BeExactly 'running'
            $script:Arm.Created.Count | Should -Be 1
            $script:Arm.PostLog.Count | Should -Be 1
        }

        It 'fails a POST for a fault that is not after the effect with no effect at all' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($script:DiskA) -Set @{ restore = 'running' }
            Add-FakeArmFault -Arm $script:Arm -Method POST -Pattern '/restore\?' -Status 403 -Code 'AuthorizationFailed'
            $thrown = Get-Failure { Invoke-Rest -Method POST -Path $script:RestoreUrl }
            $thrown.Exception.StatusCode | Should -Be 403
            $script:Arm.Resources.Count | Should -Be 0
            $script:Arm.State.Count | Should -Be 0
        }

        It 'does not apply a fault after the effect when the condition of the action does not hold' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -When @{ restore = 'idle' } -Creates @($script:DiskA)
            Add-FakeArmFault -Arm $script:Arm -Method POST -Pattern '/restore\?' -Status 0 -AfterEffect
            $null = Get-Failure { Invoke-Rest -Method POST -Path $script:RestoreUrl }
            $script:Arm.Resources.Count | Should -Be 0
        }

        It 'runs the hooks of POST after the action, and a hook of PUT never follows a POST nor a hook of POST a PUT' {
            $script:Marks = [System.Collections.Generic.List[string]]::new()
            $marks = $script:Marks
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($script:DiskA)
            $arm = $script:Arm
            $afterPost = { $marks.Add("post:$($arm.Resources.Count)") }.GetNewClosure()
            $afterPut = { $marks.Add('put') }.GetNewClosure()
            Add-FakeArmHook -Arm $script:Arm -Pattern '/restore\?' -Action $afterPost -Method POST
            Add-FakeArmHook -Arm $script:Arm -Pattern '/restore\?' -Action $afterPut
            $null = Invoke-Rest -Method POST -Path $script:RestoreUrl
            @($marks) | Should -Be @('post:1') -Because 'the hook of POST ran after the resource was made, and the hook of PUT did not run'
            $script:Arm.Hooks[0].Fired | Should -Be 1
            $script:Arm.Hooks[1].Fired | Should -Be 0
            $stg = "$script:Group/providers/Microsoft.Storage/storageAccounts/restore"
            $null = Invoke-Rest -Method PUT -Path "$stg" -Body @{ tags = @{ a = 'b' } }
            $script:Arm.Hooks[0].Fired | Should -Be 1 -Because 'a PUT never fires a hook of POST'
        }

        It 'keeps the facts that the suite reads from an action: the cover, the trigger, the limits, and the id of every made resource as a text' {
            $action = Add-FakeArmPost -Arm $script:Arm -Name 'start' -Pattern '/start\?' -CoveredBy @{ Kind = 'suite-machine'; ResourceId = '/x/item' } -SourceTrigger -MaxPerCall 1 -Repeatable -Creates @('/x/y/')
            $action.CoveredBy.Kind | Should -BeExactly 'suite-machine'
            $action.SourceTrigger | Should -BeTrue
            $action.MaxPerCall | Should -Be 1
            $action.Repeatable | Should -BeTrue
            $action.Creates[0].Id | Should -BeExactly '/x/y/'
            $defaults = Add-FakeArmPost -Arm $script:Arm -Name 'plain' -Pattern '/plain\?'
            $defaults.SourceTrigger | Should -BeFalse
            $defaults.Repeatable | Should -BeFalse
            $defaults.MaxPerCall | Should -Be 0
            $defaults.RemovesCreated | Should -BeFalse
            $defaults.RefusalStatus | Should -Be 409
            $defaults.RefusalCode | Should -BeExactly 'Conflict'
        }

        It 'matches the url of an action without regard to letter case' {
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/RESTORE\?' -Set @{ hit = 'yes' }
            $null = Invoke-Rest -Method POST -Path $script:RestoreUrl
            $script:Arm.State['hit'] | Should -BeExactly 'yes'
        }
    }

    Context 'the POSTs that are writes' {

        It 'reads no POST as a write while the arm has no list of read-only POSTs' {
            Test-FakeArmPostIsWrite -Arm $script:Arm -Url "$script:Sub/providers/A/b/restore?$script:Api" | Should -BeFalse
        }

        It 'reads every POST as a write when the list is empty, and every POST that matches none of the patterns when it is not: <Name>' -ForEach @(
            @{ Name = 'an empty list'; List = @(); Url = '/x/validateRestore?api-version=2026-01-01'; Expected = $true }
            @{ Name = 'a url that matches a pattern'; List = @('/validateRestore\?'); Url = '/x/validateRestore?api-version=2026-01-01'; Expected = $false }
            @{ Name = 'a url that matches a pattern in another letter case'; List = @('/VALIDATERESTORE\?'); Url = '/x/validateRestore?api-version=2026-01-01'; Expected = $false }
            @{ Name = 'a url that matches none'; List = @('/validateRestore\?'); Url = '/x/restore?api-version=2026-01-01'; Expected = $true }
            @{ Name = 'a url that matches the second of two'; List = @('/a\?', '/restore\?'); Url = '/x/restore?api-version=2026-01-01'; Expected = $false }
            @{ Name = 'a list of one pattern that is a text and not a list'; List = '/restore\?'; Url = '/x/restore?api-version=2026-01-01'; Expected = $false }
        ) {
            $script:Arm.ReadOnlyPost = $List
            Test-FakeArmPostIsWrite -Arm $script:Arm -Url $Url | Should -Be $Expected
        }
    }

    Context 'the canned reads that answer in turn, depend on the state, and carry time tokens' {

        It 'answers the first body of a list at the first matching call and the next at the next, and the last one for ever' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/jobs/j1\?' -Bodies @('{ "status": "InProgress" }', '{ "status": "InProgress" }', '{ "status": "Completed" }')
            $seen = 1..5 | ForEach-Object { (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/jobs/j1").status }
            @($seen) | Should -Be @('InProgress', 'InProgress', 'Completed', 'Completed', 'Completed')
        }

        It 'counts each entry on its own, and a call that another entry answers does not move it' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/jobs/a\?' -Bodies @('{ "n": 1 }', '{ "n": 2 }')
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/jobs/b\?' -Bodies @('{ "n": 10 }', '{ "n": 20 }')
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/jobs/a").n | Should -Be 1
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/jobs/b").n | Should -Be 10
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/jobs/b").n | Should -Be 20
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/jobs/a").n | Should -Be 2
        }

        It 'does not move a list for a call that a fault, a resource or an earlier entry answered' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/jobs/a\?' -Bodies @('{ "n": 1 }', '{ "n": 2 }')
            Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern '/jobs/a\?' -Status 503 -Times 1
            $null = Get-Failure { Invoke-Rest -Method GET -Path "$script:Sub/providers/A/jobs/a" }
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/jobs/a").n | Should -Be 1 -Because 'the failed call was not an answer of the list'
        }

        It 'keeps the behaviour of a single body: it is answered every time and an entry with a list of one answers it every time too' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/one\?' -Body '{ "n": 1 }'
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/list\?' -Bodies @('{ "n": 7 }')
            @(1..3 | ForEach-Object { (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/one").n }) | Should -Be @(1, 1, 1)
            @(1..3 | ForEach-Object { (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/list").n }) | Should -Be @(7, 7, 7)
        }

        It 'refuses an empty list of bodies' {
            { Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/x\?' -Bodies @() } | Should -Throw
        }

        It 'answers an entry only while the state holds what it says, and the first entry that fits wins' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/item\?' -When @{ item = 'pending' } -Body '{ "scenario": "TestFailover" }'
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/item\?' -Body '{ "scenario": "none" }'
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/item").scenario | Should -BeExactly 'none'
            $script:Arm.State['item'] = 'pending'
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/item").scenario | Should -BeExactly 'TestFailover'
            $script:Arm.State['item'] = 'Pending'
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/item").scenario | Should -BeExactly 'none' -Because 'the value of a state variable is compared ordinally'
        }

        It 'reads a variable that was never set as the empty text, and a condition on several variables needs all of them' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/item\?' -When @{ a = '1'; b = '2' } -Body '{ "both": true }'
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/item\?' -When @{ never = '' } -Body '{ "unset": true }'
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/item").unset | Should -BeTrue
            $script:Arm.State['a'] = '1'
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/item").unset | Should -BeTrue -Because 'one of two variables is not enough'
            $script:Arm.State['b'] = '2'
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/item").both | Should -BeTrue
        }

        It 'answers a canned POST by the same rules' {
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern '/list\?' -Bodies @('{ "n": 1 }', '{ "n": 2 }')
            @(1..3 | ForEach-Object { (Invoke-Rest -Method POST -Path "$script:Sub/providers/A/list").n }) | Should -Be @(1, 2, 2)
        }

        It 'expands a time token at the moment of the answer, from the clock of the arm, in ISO 8601 UTC: <Token>' -ForEach @(
            @{ Token = '{{now}}'; Seconds = 0 }
            @{ Token = '{{now+30s}}'; Seconds = 30 }
            @{ Token = '{{now-30s}}'; Seconds = -30 }
            @{ Token = '{{now+5m}}'; Seconds = 300 }
            @{ Token = '{{now-2h}}'; Seconds = -7200 }
            @{ Token = '{{now+3d}}'; Seconds = 259200 }
            @{ Token = '{{now+99999s}}'; Seconds = 99999 }
        ) {
            $script:Arm.Clock = [pscustomobject]@{ Base = [datetime]::new(2030, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc); OffsetSeconds = [double]0; Sleeps = [System.Collections.Generic.List[double]]::new() }
            $expected = $script:Arm.Clock.Base.AddSeconds($Seconds).ToString('yyyy-MM-dd\THH:mm:ss.fffffff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
            Expand-FakeArmTimeToken -Arm $script:Arm -Text "{ `"at`": `"$Token`" }" | Should -BeExactly "{ `"at`": `"$expected`" }"
        }

        It 'leaves what is not a time token alone: <Text>' -ForEach @(
            @{ Text = '{{now+3x}}' }
            @{ Text = '{{NOW}}' }
            @{ Text = '{{now+}}' }
            @{ Text = '{{now+123456s}}' }
            @{ Text = '{{ now }}' }
            @{ Text = '{{nowish}}' }
            @{ Text = '{now}' }
            @{ Text = 'now' }
        ) {
            Expand-FakeArmTimeToken -Arm $script:Arm -Text $Text | Should -BeExactly $Text
        }

        It 'expands every token of a body, and a body without one comes back unchanged' {
            $script:Arm.Clock = [pscustomobject]@{ Base = [datetime]::new(2030, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc); OffsetSeconds = [double]90; Sleeps = [System.Collections.Generic.List[double]]::new() }
            Expand-FakeArmTimeToken -Arm $script:Arm -Text '["{{now}}","{{now-1h}}"]' | Should -BeExactly '["2030-01-01T00:01:30.0000000Z","2029-12-31T23:01:30.0000000Z"]'
            Expand-FakeArmTimeToken -Arm $script:Arm -Text '{ "a": 1 }' | Should -BeExactly '{ "a": 1 }'
            Expand-FakeArmTimeToken -Arm $script:Arm -Text '' | Should -BeExactly ''
            Get-FakeArmNow -Arm $script:Arm | Should -Be ([datetime]::new(2030, 1, 1, 0, 1, 30, [System.DateTimeKind]::Utc))
        }

        It 'reads the real clock when the arm has none' {
            ([datetime]::UtcNow - (Get-FakeArmNow -Arm $script:Arm)).TotalSeconds | Should -BeLessThan 30
            (Get-FakeArmNow -Arm $script:Arm).Kind | Should -Be ([System.DateTimeKind]::Utc)
        }

        It 'expands the tokens of a canned GET answer and of a canned list of bodies, one answer after the other, each at its own moment' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/j\?' -Bodies @('{ "start": "{{now-3h}}" }', '{ "start": "{{now}}" }')
            $older = (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/j").start
            $newer = (Invoke-Rest -Method GET -Path "$script:Sub/providers/A/j").start
            $older | Should -BeOfType [datetime] -Because 'the wrapper reads an ISO 8601 text as a date, which is what the expanded token is'
            ($newer - $older).TotalHours | Should -BeGreaterThan 2.99
            ($newer - $older).TotalHours | Should -BeLessThan 3.01
            ([datetime]::UtcNow - $newer.ToUniversalTime()).TotalSeconds | Should -BeLessThan 60
        }
    }

    Context 'the listing of a type of a group' {

        BeforeEach { $script:Arm.ListTypes = $true }

        It 'lists the direct members of the collection with their tags, properties and creation time, and not a resource of another type, another group or a child' {
            $one = Add-Disk -Name 'd1' -Tag @{ drillId = 'dr-1' } -Property @{ diskSizeGB = 8 }
            $null = Add-Disk -Name 'd2'
            $null = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/disks/d1/providers/Microsoft.X/children/c1"
            $null = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/snapshots/s1"
            $null = Add-FakeArmResource -Arm $script:Arm -Id "$script:Sub/resourceGroups/rg-other/providers/Microsoft.Compute/disks/d3"
            $listed = @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks").value)
            @($listed | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('d1', 'd2')
            $d1 = @($listed | Where-Object { $_.name -ceq 'd1' })[0]
            $d1.id | Should -BeExactly $one.Id
            $d1.tags.drillId | Should -BeExactly 'dr-1'
            $d1.properties.diskSizeGB | Should -Be 8
            $d1.systemData.createdAt | Should -Not -BeNullOrEmpty
        }

        It 'lists the collection without regard to letter case, and an empty collection as an empty list' {
            $null = Add-Disk -Name 'd1'
            @((Invoke-Rest -Method GET -Path "$script:Sub/resourceGroups/RG-TWIN/providers/microsoft.compute/DISKS").value).Count | Should -Be 1
            $answer = Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/snapshots"
            @($answer.value).Count | Should -Be 0
            $null -ne $answer.PSObject.Properties['value'] | Should -BeTrue
        }

        It 'still answers a resource that is there as the resource, and the listing of a group and of the children of a resource as before' {
            $disk = Add-Disk -Name 'd1'
            (Invoke-Rest -Method GET -Path $disk.Id).name | Should -BeExactly 'd1'
            @((Invoke-Rest -Method GET -Path "$script:Group/resources").value).Count | Should -Be 1
        }

        It 'answers a canned read of the collection when nothing is listed because the path is no collection of a group' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/providers/Microsoft.Compute/disks\?' -Body '{ "canned": true }'
            (Invoke-Rest -Method GET -Path "$script:Sub/providers/Microsoft.Compute/disks").canned | Should -BeTrue
        }

        It 'answers a canned read of a path that the listing would take for a type of the group: the permissions and the role definitions of a group are the fixture''s, not an empty list' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/providers/Microsoft\.Authorization/permissions\?' -Body '{ "value": [ { "actions": [ "*" ], "notActions": [] } ] }'
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/providers/Microsoft\.Authorization/roleDefinitions\?' -Body '{ "value": [ { "name": "role-1" } ] }'
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Authorization/permissions").value[0].actions) | Should -Be @('*')
            (Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Authorization/roleDefinitions").value[0].name | Should -BeExactly 'role-1'
        }

        It 'still lists a type that no canned read answers, next to a canned read of another path' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/providers/Microsoft\.Authorization/permissions\?' -Body '{ "value": [ { "actions": [ "*" ] } ] }'
            $null = Add-Disk -Name 'd1'
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks").value).Count | Should -Be 1
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Authorization/roleAssignments").value).Count | Should -Be 0 -Because 'a type with no canned read and no resource is an empty list'
        }

        It 'lists the type while the condition on the state of a canned read does not hold, and answers the canned read once it does' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/providers/Microsoft\.Compute/disks\?' -When @{ phase = 'canned' } -Body '{ "canned": true }'
            $null = Add-Disk -Name 'd1'
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks").value).Count | Should -Be 1
            $script:Arm.State['phase'] = 'canned'
            (Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks").canned | Should -BeTrue
        }

        It 'is not shadowed by a canned POST of the same path: only a canned read of the same method answers' {
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern '/providers/Microsoft\.Compute/disks\?' -Body '{ "canned": true }'
            $null = Add-Disk -Name 'd1'
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/disks").value).Count | Should -Be 1
        }

        It 'does not consume the list of bodies of a canned read when it looks whether one answers: the first read gets the first body' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/providers/Microsoft\.Authorization/permissions\?' -Bodies @('{ "n": 1 }', '{ "n": 2 }')
            (Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Authorization/permissions").n | Should -Be 1
            (Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Authorization/permissions").n | Should -Be 2
        }

        It 'answers a stored resource, the listing of a group and the children of a stored parent before any canned read, as it always did' {
            $disk = Add-Disk -Name 'd1'
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '.*' -Body '{ "canned": true }'
            (Invoke-Rest -Method GET -Path $disk.Id).name | Should -BeExactly 'd1'
            @((Invoke-Rest -Method GET -Path "$script:Group/resources").value).Count | Should -Be 1
        }
    }

    Context 'the time stamp of the service' {

        It 'stamps properties.timeCreated with the creation time of the resource as a text, unless the properties say another' {
            $created = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc)
            $stamped = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/disks/a" -CreatedAt $created -StampTimeCreated
            $stamped.Properties['timeCreated'] | Should -BeExactly '2026-10-22T08:00:00.0000000Z'
            $own = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/disks/b" -CreatedAt $created -Property @{ timeCreated = 'mine' } -StampTimeCreated
            $own.Properties['timeCreated'] | Should -BeExactly 'mine'
            $plain = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/disks/c" -CreatedAt $created
            $plain.Properties.Contains('timeCreated') | Should -BeFalse -Because 'without the switch the properties are what they were'
        }
    }

    Context 'the location of a resource that exists before the run' {

        It 'shows the location of such a resource in a read, in the second place after the id and the name, and no location for a resource that has none' {
            $withLocation = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/virtualMachines/vm1" -Property @{ provisioningState = 'Succeeded' } -Location 'westus'
            $withLocation.Location | Should -BeExactly 'westus'
            $answer = Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/virtualMachines/vm1"
            $answer.location | Should -BeExactly 'westus'
            @($answer.PSObject.Properties.Name) | Should -Be @('id', 'name', 'location', 'properties', 'systemData')
            $null = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/virtualMachines/vm2"
            @((Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/virtualMachines/vm2").PSObject.Properties.Name) | Should -Be @('id', 'name', 'properties', 'systemData')
        }

        It 'keeps no location for what a PUT makes, as before' {
            $null = Invoke-Rest -Method PUT -Path "$script:Group/providers/Microsoft.Compute/virtualMachines/vm3" -Body @{ location = 'eastus'; properties = @{ a = 1 } }
            (Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/virtualMachines/vm3").PSObject.Properties.Name | Should -Not -Contain 'location'
        }

        It 'shows the location in the listing of a type, as it shows the other members of a resource' {
            $script:Arm.ListTypes = $true
            $null = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Compute/virtualMachines/vm4" -Location 'westus'
            $listed = Invoke-Rest -Method GET -Path "$script:Group/providers/Microsoft.Compute/virtualMachines"
            @($listed.value)[0].location | Should -BeExactly 'westus'
        }
    }

    Context 'the state that the service stamps on what it makes' {

        BeforeEach {
            $script:Account = "$script:Group/providers/Microsoft.Storage/storageAccounts/rst1"
        }

        It 'stamps nothing while the arm has no stamp: the properties are what the body of the PUT said' {
            $null = Invoke-Rest -Method PUT -Path $script:Account -Body @{ location = 'westus'; properties = @{ purpose = 'restored' } }
            @((Invoke-Rest -Method GET -Path $script:Account).properties.PSObject.Properties.Name) | Should -Be @('purpose')
        }

        It 'stamps the member on a resource that a PUT makes and on one that it updates, over what the body said' {
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'provisioningState'; Value = 'Succeeded' }
            $null = Invoke-Rest -Method PUT -Path $script:Account -Body @{ location = 'westus'; properties = @{ purpose = 'restored'; provisioningState = 'Creating' } }
            $made = (Invoke-Rest -Method GET -Path $script:Account).properties
            $made.provisioningState | Should -BeExactly 'Succeeded' -Because 'the service owns that member, so a value in the body is replaced'
            $made.purpose | Should -BeExactly 'restored'
            $null = Invoke-Rest -Method PUT -Path $script:Account -Body @{ location = 'westus'; properties = @{ purpose = 'again' } }
            $updated = (Invoke-Rest -Method GET -Path $script:Account).properties
            $updated.provisioningState | Should -BeExactly 'Succeeded'
            $updated.purpose | Should -BeExactly 'again'
        }

        It 'stamps the member that it is told to, with the value that it is given' {
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'state'; Value = 'Ready' }
            $null = Invoke-Rest -Method PUT -Path $script:Account -Body @{ location = 'westus' }
            $properties = (Invoke-Rest -Method GET -Path $script:Account).properties
            $properties.state | Should -BeExactly 'Ready'
            $properties.PSObject.Properties.Name | Should -Not -Contain 'provisioningState'
        }

        It 'does not stamp what was there before the run, and a PATCH of the properties of what a PUT made changes them and leaves the state alone' {
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'provisioningState'; Value = 'Succeeded' }
            $source = Add-Disk -Name 'source'
            $source.Properties.Contains('provisioningState') | Should -BeFalse
            $null = Invoke-Rest -Method PUT -Path $script:Account -Body @{ location = 'westus'; properties = @{ allowSharedKeyAccess = $true } }
            $null = Invoke-Rest -Method PATCH -Path $script:Account -Body @{ properties = @{ allowSharedKeyAccess = $false } }
            $read = (Invoke-Rest -Method GET -Path $script:Account).properties
            $read.allowSharedKeyAccess | Should -BeFalse
            $read.provisioningState | Should -BeExactly 'Succeeded'
        }

        It 'fails a PATCH of what a PUT made for a fault and keeps the properties as they were' {
            $null = Invoke-Rest -Method PUT -Path $script:Account -Body @{ location = 'westus'; properties = @{ allowSharedKeyAccess = $true } }
            Add-FakeArmFault -Arm $script:Arm -Method PATCH -Pattern 'storageAccounts/rst1\?' -Status 500 -Code InternalServerError -Times 1
            (Get-Failure { Invoke-Rest -Method PATCH -Path $script:Account -Body @{ properties = @{ allowSharedKeyAccess = $false } } }).Exception.StatusCode | Should -Be 500
            (Invoke-Rest -Method GET -Path $script:Account).properties.allowSharedKeyAccess | Should -BeTrue
            $null = Invoke-Rest -Method PATCH -Path $script:Account -Body @{ properties = @{ allowSharedKeyAccess = $false } }
            (Invoke-Rest -Method GET -Path $script:Account).properties.allowSharedKeyAccess | Should -BeFalse
        }

        It 'stamps the resources that a PUT effect makes, those that an action creates (unless it gives the member itself) and one that a PUT made although its answer was lost' {
            $script:Arm.PutStamp = [pscustomobject]@{ Member = 'provisioningState'; Value = 'Succeeded' }
            $effectId = "$script:Group/providers/Microsoft.Compute/disks/e1"
            $null = Add-FakeArmEffect -Arm $script:Arm -Pattern '/jobs/' -ResourceId @($effectId)
            $null = Invoke-Rest -Method PUT -Path "$script:Group/providers/Microsoft.Foo/jobs/j1" -Body @{ location = 'westus' }
            $script:Arm.Resources[$effectId].Properties['provisioningState'] | Should -BeExactly 'Succeeded'
            $plain = "$script:Group/providers/Microsoft.Compute/disks/a1"
            $own = "$script:Group/providers/Microsoft.Compute/disks/a2"
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'restore' -Pattern '/restore\?' -Creates @($plain, @{ Id = $own; Properties = @{ provisioningState = 'Updating' } })
            $null = Invoke-Rest -Method POST -Path "$script:Sub/providers/A/b/restore"
            $script:Arm.Resources[$plain].Properties['provisioningState'] | Should -BeExactly 'Succeeded'
            $script:Arm.Resources[$own].Properties['provisioningState'] | Should -BeExactly 'Updating' -Because 'a state that the fixture gave to the resource of an action stays'
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern 'storageAccounts/rst1\?' -Status 0 -AfterEffect -Times 1
            $null = Get-Failure { Invoke-Rest -Method PUT -Path $script:Account -Body @{ location = 'westus' } }
            $script:Arm.Resources[$script:Account].Properties['provisioningState'] | Should -BeExactly 'Succeeded'
        }
    }

    Context 'the removal of a resource that has resources below it' {

        BeforeAll {
            Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
            Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
            Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
        }

        BeforeEach {
            $script:Account = "$script:Group/providers/Microsoft.Storage/storageAccounts/rst1"
            $script:Container = "$script:Account/blobServices/default/containers/restored"
            $script:Sibling = "$script:Group/providers/Microsoft.Storage/storageAccounts/rst10"
            foreach ($id in @($script:Account, $script:Container, $script:Sibling)) { $null = Invoke-Rest -Method PUT -Path $id -Body @{ location = 'westus'; properties = @{} } }
        }

        It 'removes only the resource while the arm has no cascade, as the fake always did' {
            (Invoke-CleanupDelete -ResourceId $script:Account -ApiVersion '2026-01-01' -Context $script:Ctx).state | Should -BeExactly 'removed'
            Test-FakeArmResource -Arm $script:Arm -Id $script:Account | Should -BeFalse
            Test-FakeArmResource -Arm $script:Arm -Id $script:Container | Should -BeTrue
            @($script:Arm.Removed | ForEach-Object { $_.Id }) | Should -Be @($script:Account)
        }

        It 'removes the resources below it too with the cascade, each recorded as removed by the same call, and nothing whose id only starts with the same text' {
            $script:Arm.CascadeDelete = $true
            $null = Invoke-CleanupDelete -ResourceId $script:Account -ApiVersion '2026-01-01' -Context $script:Ctx
            Test-FakeArmResource -Arm $script:Arm -Id $script:Container | Should -BeFalse
            Test-FakeArmResource -Arm $script:Arm -Id $script:Sibling | Should -BeTrue
            @($script:Arm.Removed | ForEach-Object { $_.Id } | Sort-Object) | Should -Be @($script:Account, $script:Container)
            @($script:Arm.Removed | ForEach-Object { $_.Index } | Select-Object -Unique).Count | Should -Be 1 -Because 'one call removed both'
            @($script:Arm.Removed | ForEach-Object { $_.Phase } | Select-Object -Unique).Count | Should -Be 1
        }

        It 'removes what lies below a resource that lags before it goes, at the call, and keeps the lag of the resource' {
            $script:Arm.CascadeDelete = $true
            $laggard = Add-FakeArmResource -Arm $script:Arm -Id "$script:Group/providers/Microsoft.Storage/storageAccounts/lag" -DeleteLagReads 1
            $child = "$($laggard.Id)/blobServices/default/containers/c"
            $null = Invoke-Rest -Method PUT -Path $child -Body @{ properties = @{} }
            $null = Invoke-CleanupDelete -ResourceId $laggard.Id -ApiVersion '2026-01-01' -Context $script:Ctx
            Test-FakeArmResource -Arm $script:Arm -Id $child | Should -BeFalse
            @($script:Arm.Removed | ForEach-Object { $_.Id } | Where-Object { $_ -like '*/lag*' } | Sort-Object).Count | Should -Be 2
        }

        It 'removes nothing below a resource when the service refuses the removal' {
            $script:Arm.CascadeDelete = $true
            Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'storageAccounts/rst1\?' -Status 403 -Code AuthorizationFailed
            (Get-Failure { Invoke-CleanupDelete -ResourceId $script:Account -ApiVersion '2026-01-01' -Context $script:Ctx }) | Should -Not -BeNullOrEmpty
            Test-FakeArmResource -Arm $script:Arm -Id $script:Account | Should -BeTrue
            Test-FakeArmResource -Arm $script:Arm -Id $script:Container | Should -BeTrue
            $script:Arm.Removed.Count | Should -Be 0
        }

        It 'answers the conflict of a parent that has children before it takes anything below it away' {
            $script:Arm.CascadeDelete = $true
            $script:Arm.ParentConflict.Add('/storageAccounts/rst1$')
            (Get-Failure { Invoke-CleanupDelete -ResourceId $script:Account -ApiVersion '2026-01-01' -Context $script:Ctx }).Exception.StatusCode | Should -Be 409
            Test-FakeArmResource -Arm $script:Arm -Id $script:Container | Should -BeTrue
            $script:Arm.Removed.Count | Should -Be 0
        }
    }

    Context 'an absolute url of the ARM host' {

        It 'answers it as its path: a resource that was stored by id is found, read and changed through the url that the real client of Site Recovery builds' {
            $disk = Add-Disk -Name 'd1' -Tag @{ keep = 'k' }
            (Invoke-ScanAzRest -Context $script:Ctx -Uri "https://management.azure.com$($disk.Id)?$script:Api").name | Should -BeExactly 'd1'
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "https://management.azure.com$($disk.Id)?$script:Api" -Method PATCH -Body @{ tags = @{ added = 'a' } }
            $script:Arm.Resources[$disk.Id].Tags['added'] | Should -BeExactly 'a'
            $script:Arm.Resources[$disk.Id].Tags['keep'] | Should -BeExactly 'k'
            $script:Arm.Violations.Count | Should -Be 0
        }

        It 'logs the path as the path and the url, and the text that was sent as RawUrl, so that a check of the path of a source scope sees the call of the real client' {
            $id = "$script:Group/providers/Microsoft.Compute/disks/d9"
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "https://management.azure.com${id}?$script:Api" -Method PUT -Body @{ location = 'westus' }
            $entry = $script:Arm.Log[0]
            $entry.Path | Should -BeExactly $id
            $entry.Url | Should -BeExactly "${id}?$script:Api"
            $entry.RawUrl | Should -BeExactly "https://management.azure.com${id}?$script:Api"
            $entry.ApiVersion | Should -BeExactly $script:Api
            $script:Arm.Created[0].Id | Should -BeExactly $id -Because 'the resource is made at its path, not at the url that was sent'
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
        }

        It 'logs a relative url as it is: RawUrl is the Url' {
            $disk = Add-Disk -Name 'd1'
            $null = Invoke-Rest -Method GET -Path $disk.Id
            $script:Arm.Log[0].RawUrl | Should -BeExactly $script:Arm.Log[0].Url
            $script:Arm.Log[0].Url | Should -BeExactly "$($disk.Id)?$script:Api"
        }

        It 'matches a canned read, a fault, an action and a read-only POST on the path: a pattern that is anchored at the start of the path meets an absolute url too' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '^/subscriptions/[^/]+/providers/A/one\?' -Body '{ "canned": true }'
            (Invoke-ScanAzRest -Context $script:Ctx -Uri "https://management.azure.com$script:Sub/providers/A/one?$script:Api").canned | Should -BeTrue
            Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern '^/subscriptions/[^/]+/providers/A/two\?' -Status 503 -Times 1
            (Get-Failure { Invoke-ScanAzRest -Context $script:Ctx -Uri "https://management.azure.com$script:Sub/providers/A/two?$script:Api" }).Exception.StatusCode | Should -Be 503
            $null = Add-FakeArmPost -Arm $script:Arm -Name 'go' -Pattern '^/subscriptions/[^/]+/providers/A/go\?' -Set @{ state = 'gone' }
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "https://management.azure.com$script:Sub/providers/A/go?$script:Api" -Method POST -Body @{ a = 1 }
            $script:Arm.State['state'] | Should -BeExactly 'gone'
            $script:Arm.PostLog[0].Url | Should -BeExactly "$script:Sub/providers/A/go?$script:Api"
            $script:Arm.ReadOnlyPost = @('^/subscriptions/[^/]+/providers/A/go\?')
            Test-FakeArmPostIsWrite -Arm $script:Arm -Url $script:Arm.PostLog[0].Url | Should -BeFalse
        }

        It 'reads the scheme and the host in any letter case, and the port 443: <Url>' -ForEach @(
            @{ Url = 'HTTPS://MANAGEMENT.AZURE.COM' }
            @{ Url = 'https://Management.Azure.Com' }
            @{ Url = 'https://management.azure.com:443' }
            @{ Url = 'Https://MANAGEMENT.azure.COM:443' }
        ) {
            $disk = Add-Disk -Name 'd1'
            (Invoke-ScanAzRest -Context $script:Ctx -Uri "$Url$($disk.Id)?$script:Api").name | Should -BeExactly 'd1'
            $script:Arm.Violations.Count | Should -Be 0
        }

        It 'refuses another host as a call that the fake does not model, and says which host without its user information: <Url>' -ForEach @(
            @{ Url = 'https://example.invalid'; Shown = 'https://example.invalid' }
            @{ Url = 'https://management.azure.com.example.invalid'; Shown = 'https://management.azure.com.example.invalid' }
            @{ Url = 'https://example.invalid.management.azure.com'; Shown = 'https://example.invalid.management.azure.com' }
            @{ Url = 'https://management.azure.com@example.invalid'; Shown = 'https://example.invalid' }
            @{ Url = 'https://user:secret@example.invalid'; Shown = 'https://example.invalid' }
            @{ Url = 'https://management.azure.com:8443'; Shown = 'https://management.azure.com:8443' }
            @{ Url = 'http://management.azure.com'; Shown = 'http://management.azure.com' }
            @{ Url = 'ftp://management.azure.com'; Shown = 'ftp://management.azure.com' }
        ) {
            $disk = Add-Disk -Name 'd1'
            $thrown = Get-Failure { Invoke-ScanAzRest -Context $script:Ctx -Uri "$Url$($disk.Id)?$script:Api" }
            $thrown | Should -Not -BeNullOrEmpty
            $script:Arm.Violations.Count | Should -Be 1
            $script:Arm.Violations[0] | Should -BeExactly "a call to a host that is not the ARM host: GET $Shown"
            $script:Arm.Violations[0] | Should -Not -Match 'secret'
            $script:Arm.Log.Count | Should -Be 1 -Because 'the call is logged, as every refused call is'
            $script:Arm.Log[0].RawUrl | Should -BeExactly "$Url$($disk.Id)?$script:Api"
        }

        It 'answers nothing of the stored resources to a refused host: a write is not applied either' {
            $disk = Add-Disk -Name 'd1' -Tag @{ keep = 'k' }
            $null = Get-Failure { Invoke-ScanAzRest -Context $script:Ctx -Uri "https://example.invalid$($disk.Id)?$script:Api" -Method PATCH -Body @{ tags = @{ added = 'a' } } }
            @($script:Arm.Resources[$disk.Id].Tags.Keys) | Should -Be @('keep')
        }

        It 'answers nothing to a refused host, a canned read whose pattern matches the path included: the pattern is not anchored, but the host is not the ARM host' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/providers/A/one\?' -Body '{ "canned": true }'
            $answer = $null
            $thrown = $null
            try { $answer = Invoke-ScanAzRest -Context $script:Ctx -Uri "https://example.invalid$script:Sub/providers/A/one?$script:Api" } catch { $thrown = $_ }
            $answer | Should -BeNullOrEmpty -Because 'a canned read that matches the path of an absolute url of another host answered it'
            $thrown | Should -Not -BeNullOrEmpty
            $script:Arm.Violations.Count | Should -Be 1
            (Invoke-ScanAzRest -Context $script:Ctx -Uri "https://management.azure.com$script:Sub/providers/A/one?$script:Api").canned | Should -BeTrue -Because 'the same read through the ARM host is answered'
        }

        It 'resolves the text of a url: <Name>' -ForEach @(
            @{ Name = 'a relative url'; Url = '/subscriptions/s/resourceGroups/g?api-version=2026-01-01'; Ok = $true; Absolute = $false; Expected = '/subscriptions/s/resourceGroups/g?api-version=2026-01-01' }
            @{ Name = 'an empty text'; Url = ''; Ok = $true; Absolute = $false; Expected = '' }
            @{ Name = 'a host in the query of a relative url'; Url = '/subscriptions/s?next=https://example.invalid/x'; Ok = $true; Absolute = $false; Expected = '/subscriptions/s?next=https://example.invalid/x' }
            @{ Name = 'the ARM host in the query of a relative url'; Url = '/subscriptions/s?next=https://management.azure.com/x'; Ok = $true; Absolute = $false; Expected = '/subscriptions/s?next=https://management.azure.com/x' }
            @{ Name = 'the ARM host'; Url = 'https://management.azure.com/subscriptions/s?api-version=2026-01-01'; Ok = $true; Absolute = $true; Expected = '/subscriptions/s?api-version=2026-01-01' }
            @{ Name = 'the ARM host in capitals with the port'; Url = 'HTTPS://MANAGEMENT.AZURE.COM:443/subscriptions/s'; Ok = $true; Absolute = $true; Expected = '/subscriptions/s' }
            @{ Name = 'the ARM host and a query that holds another host'; Url = 'https://management.azure.com/subscriptions/s?x=https://example.invalid/'; Ok = $true; Absolute = $true; Expected = '/subscriptions/s?x=https://example.invalid/' }
            @{ Name = 'the ARM host and a query with no path'; Url = 'https://management.azure.com?api-version=2026-01-01'; Ok = $true; Absolute = $true; Expected = '/?api-version=2026-01-01' }
            @{ Name = 'the ARM host and nothing else'; Url = 'https://management.azure.com'; Ok = $true; Absolute = $true; Expected = '/' }
            @{ Name = 'another host that holds the ARM host in its query'; Url = 'https://example.invalid/x?host=management.azure.com'; Ok = $false; Absolute = $true; Expected = 'https://example.invalid/x?host=management.azure.com' }
            @{ Name = 'another host that holds the ARM host in its path'; Url = 'https://example.invalid/management.azure.com/x'; Ok = $false; Absolute = $true; Expected = 'https://example.invalid/management.azure.com/x' }
            @{ Name = 'another host that holds the ARM host in its user information'; Url = 'https://management.azure.com:x@example.invalid/x'; Ok = $false; Absolute = $true; Expected = 'https://management.azure.com:x@example.invalid/x' }
        ) {
            $resolved = Resolve-FakeArmUrl -Url $Url
            $resolved.Ok | Should -Be $Ok
            $resolved.Absolute | Should -Be $Absolute
            $resolved.Url | Should -BeExactly $Expected
        }
    }

    Context 'the fake clock' {

        BeforeAll {
            # A module of its own in $TestDrive, with a command that reads the time and a command that sleeps, as the client of a group has them.
            $script:ClockModule = Join-Path $TestDrive 'RefClockForTests.psm1'
            $text = @'
function Get-RefNow { [CmdletBinding()] param() [datetime]::UtcNow }
function Start-RefSleep { [CmdletBinding()] param([Parameter(Mandatory)][double]$Seconds) Start-Sleep -Seconds $Seconds }
function Start-RefPause { [CmdletBinding()] param([Parameter(Mandatory)][int]$Milliseconds) Start-Sleep -Milliseconds $Milliseconds }
function Start-RefNap { [CmdletBinding()] param([object]$For) Start-Sleep -Seconds 1 }
function Invoke-RefInside { [CmdletBinding()] param([Parameter(Mandatory)][string]$Command, [hashtable]$Argument = @{}) & $Command @Argument }
Export-ModuleMember -Function Invoke-RefInside
'@
            [System.IO.File]::WriteAllText($script:ClockModule, $text, [System.Text.UTF8Encoding]::new($false))
            $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
        }

        AfterAll {
            Remove-Module -Name RefClockForTests -Force -ErrorAction SilentlyContinue
            [System.AppContext]::SetData('ForgeProviderSuiteClock', $null)
        }

        It 'answers the instant of the fake clock for the command that reads the time, and moves it by the seconds that the other command is asked for, without waiting' {
            $installed = Install-FakeArmClock -Arm $script:Arm -Module $script:ClockModule -Now 'Get-RefNow' -Sleep 'Start-RefSleep'
            $installed.ModuleName | Should -BeExactly 'RefClockForTests'
            $script:Arm.Clock | Should -Not -BeNullOrEmpty
            [object]::ReferenceEquals([System.AppContext]::GetData('ForgeProviderSuiteClock'), $script:Arm.Clock) | Should -BeTrue
            $start = Invoke-RefInside -Command 'Get-RefNow'
            ([datetime]::UtcNow - $start).TotalSeconds | Should -BeLessThan 30
            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            Invoke-RefInside -Command 'Start-RefSleep' -Argument @{ Seconds = 300 }
            $timer.Elapsed.TotalSeconds | Should -BeLessThan 20 -Because 'the fake sleep returns at once'
            ((Invoke-RefInside -Command 'Get-RefNow') - $start).TotalSeconds | Should -BeGreaterOrEqual 299.9
            ((Invoke-RefInside -Command 'Get-RefNow') - $start).TotalSeconds | Should -BeLessThan 320
            @($script:Arm.Clock.Sleeps) | Should -Be @(300)
            ((Get-FakeArmNow -Arm $script:Arm) - $start).TotalSeconds | Should -BeGreaterOrEqual 299.9 -Because 'the fake service reads the same clock'
        }

        It 'moves the clock by a second when the sleep is asked for nothing that can be read, so that a wait with a deadline always ends' {
            $null = Install-FakeArmClock -Arm $script:Arm -Module $script:ClockModule -Now 'Get-RefNow' -Sleep 'Start-RefNap'
            Invoke-RefInside -Command 'Start-RefNap'
            Invoke-RefInside -Command 'Start-RefNap' -Argument @{ For = 'x' }
            Invoke-RefInside -Command 'Start-RefNap' -Argument @{ For = 0 }
            Invoke-RefInside -Command 'Start-RefNap' -Argument @{ For = -5 }
            @($script:Arm.Clock.Sleeps) | Should -Be @(1, 1, 1, 1) -Because 'the parameter is not the one that the clock was told to read'
        }

        It 'reads the parameter that it is told to read, and counts it in milliseconds when it is told so' {
            $null = Install-FakeArmClock -Arm $script:Arm -Module $script:ClockModule -Now 'Get-RefNow' -Sleep 'Start-RefPause' -SleepParameter 'Milliseconds' -SleepUnit 'milliseconds'
            Invoke-RefInside -Command 'Start-RefPause' -Argument @{ Milliseconds = 2500 }
            @($script:Arm.Clock.Sleeps) | Should -Be @(2.5)
        }

        It 'moves by one second for a zero or a negative wait of the parameter that it reads' {
            $null = Install-FakeArmClock -Arm $script:Arm -Module $script:ClockModule -Now 'Get-RefNow' -Sleep 'Start-RefSleep'
            Invoke-RefInside -Command 'Start-RefSleep' -Argument @{ Seconds = 0 }
            Invoke-RefInside -Command 'Start-RefSleep' -Argument @{ Seconds = -3 }
            Invoke-RefInside -Command 'Start-RefSleep' -Argument @{ Seconds = 0.5 }
            @($script:Arm.Clock.Sleeps) | Should -Be @(1, 1, 0.5)
        }

        It 'starts a fresh clock for each arm, and the fake service and the provider read that one' {
            $null = Install-FakeArmClock -Arm $script:Arm -Module $script:ClockModule -Now 'Get-RefNow' -Sleep 'Start-RefSleep'
            Invoke-RefInside -Command 'Start-RefSleep' -Argument @{ Seconds = 100 }
            $second = New-FakeArm
            $null = Install-FakeArmClock -Arm $second -Module $script:ClockModule -Now 'Get-RefNow' -Sleep 'Start-RefSleep'
            [object]::ReferenceEquals($second.Clock, $script:Arm.Clock) | Should -BeFalse
            [object]::ReferenceEquals([System.AppContext]::GetData('ForgeProviderSuiteClock'), $second.Clock) | Should -BeTrue -Because 'the provider reads the clock of the arm that was installed last'
            ((Invoke-RefInside -Command 'Get-RefNow') - [datetime]::UtcNow).TotalSeconds | Should -BeLessThan 30 -Because 'the second clock has not been moved'
            $second.Clock.Sleeps.Count | Should -Be 0
            $script:Arm.Clock.Sleeps.Count | Should -Be 1
        }

        It 'refuses a module that does not exist and a command name that is not a verb-noun name' {
            { Install-FakeArmClock -Arm $script:Arm -Module (Join-Path $TestDrive 'there-is-no-such-module.psm1') -Now 'Get-RefNow' -Sleep 'Start-RefSleep' } | Should -Throw
            { Install-FakeArmClock -Arm $script:Arm -Module $script:ClockModule -Now 'GetNow' -Sleep 'Start-RefSleep' } | Should -Throw
            { Install-FakeArmClock -Arm $script:Arm -Module $script:ClockModule -Now 'Get-RefNow' -Sleep 'Start-RefSleep' -SleepParameter 'Sec onds' } | Should -Throw
        }
    }
}
