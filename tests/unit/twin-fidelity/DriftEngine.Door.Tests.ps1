#Requires -Version 7.4
#Requires -Modules Pester

# The drift engine. The third of the four files of its tests (DriftEngine.Tests.ps1 says what the four hold; DriftEngine.Controls.Tests.ps1 is not in this repository yet): the first half of the Describe of the Resource Graph door, over the fake of the one
# door that DriftEngineTestSupport.ps1 holds: the queries and Read-DriftSide, the retry, the options, the groups, the subscription, the deadline, the plan and the topology, and a run against the faked door, end to
# end, with the committed golden results. DriftEngine.Stage.Tests.ps1 holds the other half of the Describe, under the same name.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The fakes and the handlers take the arguments of the command that they stand for, and use some of them')]
param()

BeforeAll {
    . (Join-Path $PSScriptRoot 'DriftEngineTestSupport.ps1')
}

AfterAll {
    Restore-DriftEngineTestEnvironment
}

Describe 'Resource Graph through the one door (faked): the queries, the retry, the options, the groups and the run' {
    BeforeDiscovery {
        $weightsFull = '{"networking":20,"sku-size":15,"encryption":20,"tags":10,"rbac":25,"policies":10}'
        $seven = @('id', 'etag', 'createdTime', 'changedTime', 'location', 'provisioningState', 'resourceGuid')
        # An option that the engine refuses: its name, the option document as JSON text, the token of Detail, and whether the schema of the descriptor refuses it too (refuse, accept) or cannot say (skip:
        # a number that is not a number, and the order of two members). The data holds no $null: a null is the text null.
        $script:BadOption = @(
            @{ Name = 'a profile of neither name'; Json = '{"profile":"partial"}'; Detail = 'profile-option'; Schema = 'refuse' }
            @{ Name = 'a profile in another case'; Json = '{"profile":"Full"}'; Detail = 'profile-option'; Schema = 'refuse' }
            @{ Name = 'a profile that is a number'; Json = '{"profile":1}'; Detail = 'profile-option'; Schema = 'refuse' }
            @{ Name = 'a profile that is null'; Json = '{"profile":null}'; Detail = 'profile-option'; Schema = 'refuse' }
            @{ Name = 'a warnPercent below 0'; Json = '{"warnPercent":-1}'; Detail = 'thresholds-option'; Schema = 'refuse' }
            @{ Name = 'a warnPercent as text'; Json = '{"warnPercent":"20"}'; Detail = 'thresholds-option'; Schema = 'refuse' }
            @{ Name = 'a warnPercent as a boolean'; Json = '{"warnPercent":true}'; Detail = 'thresholds-option'; Schema = 'refuse' }
            @{ Name = 'a criticalPercent above 100'; Json = '{"criticalPercent":101}'; Detail = 'thresholds-option'; Schema = 'refuse' }
            @{ Name = 'a criticalPercent as text'; Json = '{"criticalPercent":"50"}'; Detail = 'thresholds-option'; Schema = 'refuse' }
            @{ Name = 'a warnPercent equal to the criticalPercent'; Json = '{"warnPercent":30,"criticalPercent":30}'; Detail = 'thresholds-option'; Schema = 'skip' }
            @{ Name = 'a warnPercent above the criticalPercent'; Json = '{"warnPercent":60,"criticalPercent":50}'; Detail = 'thresholds-option'; Schema = 'skip' }
            @{ Name = 'a warnPercent of 50 against the default criticalPercent 50'; Json = '{"warnPercent":50}'; Detail = 'thresholds-option'; Schema = 'skip' }
            @{ Name = 'a criticalPercent of 20 against the default warnPercent 20'; Json = '{"criticalPercent":20}'; Detail = 'thresholds-option'; Schema = 'skip' }
            @{ Name = 'a criticalPercent of 0'; Json = '{"criticalPercent":0}'; Detail = 'thresholds-option'; Schema = 'skip' }
            @{ Name = 'a thresholdBasis of neither name'; Json = '{"thresholdBasis":"mean"}'; Detail = 'basis-option'; Schema = 'refuse' }
            @{ Name = 'a thresholdBasis in another case'; Json = '{"thresholdBasis":"Ratio"}'; Detail = 'basis-option'; Schema = 'refuse' }
            @{ Name = 'a thresholdBasis that is a number'; Json = '{"thresholdBasis":1}'; Detail = 'basis-option'; Schema = 'refuse' }
            @{ Name = 'weights that are text'; Json = '{"weights":"x"}'; Detail = 'weights-option'; Schema = 'refuse' }
            @{ Name = 'weights that are a list'; Json = '{"weights":[20,15,20,10,25,10]}'; Detail = 'weights-option'; Schema = 'refuse' }
            @{ Name = 'weights without a category'; Json = '{"weights":{"networking":20,"sku-size":15,"encryption":20,"tags":10,"rbac":25}}'; Detail = 'weights-option'; Schema = 'refuse' }
            @{ Name = 'weights with a category of another name'; Json = '{"weights":{"networking":20,"sku-size":15,"encryption":20,"tags":10,"rbac":25,"policies":10,"cost":1}}'; Detail = 'weights-option'; Schema = 'refuse' }
            @{ Name = 'a negative weight'; Json = '{"weights":{"networking":-1,"sku-size":15,"encryption":20,"tags":10,"rbac":25,"policies":10}}'; Detail = 'weights-option'; Schema = 'refuse' }
            @{ Name = 'a weight as text'; Json = '{"weights":{"networking":"20","sku-size":15,"encryption":20,"tags":10,"rbac":25,"policies":10}}'; Detail = 'weights-option'; Schema = 'refuse' }
            @{ Name = 'weights that all are 0'; Json = '{"weights":{"networking":0,"sku-size":0,"encryption":0,"tags":0,"rbac":0,"policies":0}}'; Detail = 'weights-option'; Schema = 'refuse' }
            @{ Name = 'categories that are empty'; Json = '{"categories":[]}'; Detail = 'categories-option'; Schema = 'refuse' }
            @{ Name = 'a category twice'; Json = '{"categories":["networking","networking"]}'; Detail = 'categories-option'; Schema = 'refuse' }
            @{ Name = 'a category of another name'; Json = '{"categories":["networking","cost"]}'; Detail = 'categories-option'; Schema = 'refuse' }
            @{ Name = 'a category in another case'; Json = '{"categories":["Networking"]}'; Detail = 'categories-option'; Schema = 'refuse' }
            @{ Name = 'categories that are text'; Json = '{"categories":"networking"}'; Detail = 'categories-option'; Schema = 'refuse' }
            @{ Name = 'a category that is a number'; Json = '{"categories":[1]}'; Detail = 'categories-option'; Schema = 'refuse' }
            @{ Name = 'ignoredFields that are text'; Json = '{"ignoredFields":"id"}'; Detail = 'ignored-fields-option'; Schema = 'refuse' }
            @{ Name = 'ignoredFields with an empty item'; Json = ('{"ignoredFields":["' + ($seven -join '","') + '",""]}'); Detail = 'ignored-fields-option'; Schema = 'refuse' }
            @{ Name = 'ignoredFields with an item of 513 characters'; Json = ('{"ignoredFields":["' + ($seven -join '","') + '","' + ('a' * 513) + '"]}'); Detail = 'ignored-fields-option'; Schema = 'refuse' }
            @{ Name = 'ignoredFields with an item that is a number'; Json = ('{"ignoredFields":["' + ($seven -join '","') + '",7]}'); Detail = 'ignored-fields-option'; Schema = 'refuse' }
            @{ Name = 'ignoredFields that spell id in upper case'; Json = '{"ignoredFields":["ID","etag","createdTime","changedTime","location","provisioningState","resourceGuid"]}'; Detail = 'ignored-fields-option'; Schema = 'refuse' }
            @{ Name = 'ignoredFields that are empty'; Json = '{"ignoredFields":[]}'; Detail = 'ignored-fields-option'; Schema = 'refuse' }
            @{ Name = 'ignoredTagValues that are text'; Json = '{"ignoredTagValues":"forge-owner"}'; Detail = 'ignored-tag-values-option'; Schema = 'refuse' }
            @{ Name = 'ignoredTagValues with an empty item'; Json = '{"ignoredTagValues":["forge-owner",""]}'; Detail = 'ignored-tag-values-option'; Schema = 'refuse' }
            @{ Name = 'ignoredTagValues with an item of 513 characters'; Json = ('{"ignoredTagValues":["' + ('a' * 513) + '"]}'); Detail = 'ignored-tag-values-option'; Schema = 'refuse' }
            @{ Name = 'ignoredTagValues with an item that is a number'; Json = '{"ignoredTagValues":[7]}'; Detail = 'ignored-tag-values-option'; Schema = 'refuse' }
            @{ Name = 'a sourceFrom of neither name'; Json = '{"sourceFrom":"file"}'; Detail = 'source-from-option'; Schema = 'refuse' }
            @{ Name = 'a sourceFrom in another case'; Json = '{"sourceFrom":"Live"}'; Detail = 'source-from-option'; Schema = 'refuse' }
            @{ Name = 'a sourceFrom that is a number'; Json = '{"sourceFrom":3}'; Detail = 'source-from-option'; Schema = 'refuse' }
            @{ Name = 'a convergeSeconds below 0'; Json = '{"convergeSeconds":-1}'; Detail = 'converge-option'; Schema = 'refuse' }
            @{ Name = 'a convergeSeconds above 600'; Json = '{"convergeSeconds":601}'; Detail = 'converge-option'; Schema = 'refuse' }
            @{ Name = 'a convergeSeconds that is not whole'; Json = '{"convergeSeconds":1.5}'; Detail = 'converge-option'; Schema = 'refuse' }
            @{ Name = 'a convergeSeconds as text'; Json = '{"convergeSeconds":"5"}'; Detail = 'converge-option'; Schema = 'refuse' }
            @{ Name = 'a convergeSeconds as a boolean'; Json = '{"convergeSeconds":true}'; Detail = 'converge-option'; Schema = 'refuse' }
            @{ Name = 'a maxItems of 0'; Json = '{"maxItems":0}'; Detail = 'max-items-option'; Schema = 'refuse' }
            @{ Name = 'a maxItems above 2000'; Json = '{"maxItems":2001}'; Detail = 'max-items-option'; Schema = 'refuse' }
            @{ Name = 'a maxItems that is not whole'; Json = '{"maxItems":1.5}'; Detail = 'max-items-option'; Schema = 'refuse' }
            @{ Name = 'a maxItems as text'; Json = '{"maxItems":"500"}'; Detail = 'max-items-option'; Schema = 'refuse' }
            @{ Name = 'a maxItems as a boolean'; Json = '{"maxItems":false}'; Detail = 'max-items-option'; Schema = 'refuse' }
            @{ Name = 'an option in another case'; Json = '{"Profile":"full"}'; Detail = 'unknown-option'; Schema = 'refuse' }
            @{ Name = 'the option of the topology reader'; Json = '{"sourceResourceGroups":["rg-1"]}'; Detail = 'unknown-option'; Schema = 'refuse' }
            @{ Name = 'an option that does not exist'; Json = '{"extra":1}'; Detail = 'unknown-option'; Schema = 'refuse' }
            @{ Name = 'an option with an empty name'; Json = '{"":1}'; Detail = 'unknown-option'; Schema = 'refuse' }
        )
        # An option that the engine takes: with a stage context that has no plan, the run goes on to the plan and ends at plan-missing, which says that the options were accepted.
        $script:GoodOption = @(
            @{ Name = 'no option'; Json = '{}'; Schema = 'accept' }
            @{ Name = 'the profile full'; Json = '{"profile":"full"}'; Schema = 'accept' }
            @{ Name = 'the profile isolated-twin'; Json = '{"profile":"isolated-twin"}'; Schema = 'accept' }
            @{ Name = 'thresholds 0 and 100'; Json = '{"warnPercent":0,"criticalPercent":100}'; Schema = 'accept' }
            @{ Name = 'thresholds 99.99 and 100'; Json = '{"warnPercent":99.99,"criticalPercent":100}'; Schema = 'accept' }
            @{ Name = 'a warnPercent of 0 against the default criticalPercent'; Json = '{"warnPercent":0}'; Schema = 'accept' }
            @{ Name = 'a criticalPercent of 100'; Json = '{"criticalPercent":100}'; Schema = 'accept' }
            @{ Name = 'a criticalPercent just above the default warnPercent'; Json = '{"criticalPercent":20.0001}'; Schema = 'accept' }
            @{ Name = 'the basis weighted'; Json = '{"thresholdBasis":"weighted"}'; Schema = 'accept' }
            @{ Name = 'one weight of 0'; Json = '{"weights":{"networking":20,"sku-size":0,"encryption":20,"tags":10,"rbac":25,"policies":10}}'; Schema = 'accept' }
            @{ Name = 'fractional weights'; Json = '{"weights":{"networking":0.5,"sku-size":0,"encryption":0,"tags":0,"rbac":0,"policies":0}}'; Schema = 'accept' }
            @{ Name = 'one category'; Json = '{"categories":["networking"]}'; Schema = 'accept' }
            @{ Name = 'the six categories in another order'; Json = '{"categories":["policies","rbac","tags","encryption","sku-size","networking"]}'; Schema = 'accept' }
            @{ Name = 'an ignored field added to the seven'; Json = ('{"ignoredFields":["' + ($seven -join '","') + '","custom"]}'); Schema = 'accept' }
            @{ Name = 'the seven ignored fields in another order'; Json = '{"ignoredFields":["resourceGuid","provisioningState","location","changedTime","createdTime","etag","id"]}'; Schema = 'accept' }
            @{ Name = 'no ignored tag value'; Json = '{"ignoredTagValues":[]}'; Schema = 'accept' }
            @{ Name = 'one ignored tag value of 512 characters'; Json = ('{"ignoredTagValues":["' + ('a' * 512) + '"]}'); Schema = 'accept' }
            @{ Name = 'the source from the topology'; Json = '{"sourceFrom":"topology"}'; Schema = 'accept' }
            @{ Name = 'a convergeSeconds of 0'; Json = '{"convergeSeconds":0}'; Schema = 'accept' }
            @{ Name = 'a convergeSeconds of 600'; Json = '{"convergeSeconds":600}'; Schema = 'accept' }
            @{ Name = 'a maxItems of 1'; Json = '{"maxItems":1}'; Schema = 'accept' }
            @{ Name = 'a maxItems of 2000'; Json = '{"maxItems":2000}'; Schema = 'accept' }
            @{ Name = 'every option at once'; Json = ('{"profile":"full","warnPercent":10,"criticalPercent":40,"thresholdBasis":"weighted","weights":' + $weightsFull + ',"categories":["networking","rbac"],"ignoredFields":["' + ($seven -join '","') + '"],"ignoredTagValues":["forge-owner"],"sourceFrom":"live","convergeSeconds":30,"maxItems":100}'); Schema = 'accept' }
        )
        $null = $script:BadOption.Count
        $script:SchemaBad = @($script:BadOption | Where-Object { $_.Schema -ceq 'refuse' })
    }

    Context 'the queries and Read-DriftSide' {
        It 'sends the query of <Table> as fixed text: =~ on every filter, no take, no limit, the group and the subscription in the literal' -ForEach @(
            @{ Table = 'resourcecontainers'; Query = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name =~ 'rg-1' | project id, name, type, location" }
            @{ Table = 'resources'; Query = "resources | where resourceGroup =~ 'rg-1' | project id, name, type, location, resourceGroup, kind, sku, tags, zones, properties" }
            @{ Table = 'authorizationresources'; Query = "authorizationresources | where type =~ 'microsoft.authorization/roleassignments' | where tostring(properties.scope) =~ '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-1' or tostring(properties.scope) startswith '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-1/' | project id, name, type, properties" }
            @{ Table = 'policyresources'; Query = "policyresources | where type =~ 'microsoft.policyinsights/policystates' | where tostring(properties.resourceGroup) =~ 'rg-1' | where tostring(properties.complianceState) =~ 'NonCompliant' | project id, name, type, properties" }
        ) {
            $fake = Install-GraphFake
            $null = Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table $Table
            @($fake.Call) | Should -HaveCount 1
            $fake.Call[0].Query | Should -BeExactly $Query
            $fake.Call[0].Query | Should -Not -Match '==|\btake\b|\blimit\b'
        }

        It 'asks for the page size and the page count that follow from maxItems: <Table> with <MaxItems> is <PageSize> a page and <MaxPages> pages' -ForEach @(
            @{ Table = 'resources'; MaxItems = 500; PageSize = 500; MaxPages = 1 }
            @{ Table = 'resources'; MaxItems = 1; PageSize = 1; MaxPages = 1 }
            @{ Table = 'resources'; MaxItems = 1000; PageSize = 1000; MaxPages = 1 }
            @{ Table = 'resources'; MaxItems = 1001; PageSize = 1000; MaxPages = 2 }
            @{ Table = 'resources'; MaxItems = 2000; PageSize = 1000; MaxPages = 2 }
            @{ Table = 'authorizationresources'; MaxItems = 1500; PageSize = 1000; MaxPages = 2 }
            @{ Table = 'policyresources'; MaxItems = 3; PageSize = 3; MaxPages = 1 }
            @{ Table = 'resourcecontainers'; MaxItems = 500; PageSize = 5; MaxPages = 1 }
        ) {
            $fake = Install-GraphFake
            $null = Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table $Table -MaxItems $MaxItems
            $fake.Call[0].PageSize | Should -Be $PageSize
            $fake.Call[0].MaxPages | Should -Be $MaxPages
        }

        It 'refuses a maxItems of 0 and of 2001 before any call' -ForEach @(@{ Items = 0 }, @{ Items = 2001 }) {
            $fake = Install-GraphFake
            { Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table 'resources' -MaxItems $Items } | Should -Throw
            @($fake.Call) | Should -HaveCount 0
        }

        It 'keeps the rule of the topology reader for the name of a group: <Name> is <Verdict>' -ForEach @(
            @{ Name = 'rg-1'; Group = 'rg-1'; Verdict = 'taken' }
            @{ Name = 'an upper case name with an underscore'; Group = 'RG_1'; Verdict = 'taken' }
            @{ Name = 'one letter'; Group = 'a'; Verdict = 'taken' }
            @{ Name = 'parentheses'; Group = '(x)'; Verdict = 'taken' }
            @{ Name = 'a period inside'; Group = 'a.b'; Verdict = 'taken' }
            @{ Name = '90 characters'; Group = ('a' * 90); Verdict = 'taken' }
            @{ Name = '91 characters'; Group = ('a' * 91); Verdict = 'refused' }
            @{ Name = 'a period at the end'; Group = 'rg-1.'; Verdict = 'refused' }
            @{ Name = 'a space'; Group = 'rg 1'; Verdict = 'refused' }
            @{ Name = 'a quote'; Group = "rg-1'"; Verdict = 'refused' }
            @{ Name = 'an injection'; Group = "rg-1' or 1 == '1"; Verdict = 'refused' }
            @{ Name = 'a slash'; Group = 'rg/1'; Verdict = 'refused' }
            @{ Name = 'a character beyond ASCII'; Group = ('rg' + [char]0x00E9); Verdict = 'refused' }
            @{ Name = 'a line feed at the end'; Group = "rg-1`n"; Verdict = 'refused' }
            @{ Name = 'a soft hyphen inside the name'; Group = ('rg' + [char]0x00AD + '-1'); Verdict = 'refused' }
            @{ Name = 'a zero width space at the end'; Group = ('rg-1' + [char]0x200B); Verdict = 'refused' }
            @{ Name = 'a placeholder of the query'; Group = '{group}'; Verdict = 'refused' }
            @{ Name = 'a semicolon'; Group = 'rg-1;'; Verdict = 'refused' }
        ) {
            $fake = Install-GraphFake
            if ($Verdict -ceq 'taken') {
                $null = Read-DriftSide -Context (New-DriftContext) -Group $Group -Table 'resources'
                @($fake.Call) | Should -HaveCount 1
            }
            else {
                { Read-DriftSide -Context (New-DriftContext) -Group $Group -Table 'resources' } | Should -Throw -ExceptionType ([System.ArgumentException])
                @($fake.Call) | Should -HaveCount 0
            }
        }

        It 'has the pattern of the topology reader for the name of a group' {
            $reader = & (Get-Module -Name TopologyReader) { $script:GroupNamePattern }
            $engine = InModuleScope DriftEngine { $script:GroupNamePattern }
            $engine | Should -BeExactly $reader
        }

        It 'puts a subscription id in the role query in lower case, and refuses one that is no GUID before any call' {
            $fake = Install-GraphFake
            $upper = [pscustomobject]@{ SubscriptionId = '00000000-0000-0000-0000-00000000000A'; DeadlineUtc = $null }
            $null = Read-DriftSide -Context $upper -Group 'rg-1' -Table 'authorizationresources'
            $fake.Call[0].Query | Should -Match '/subscriptions/00000000-0000-0000-0000-00000000000a/resourceGroups/rg-1'
            $fake.Call[0].Query | Should -Not -MatchExactly '00000000000A'
            foreach ($bad in @("11111111-2222-3333-4444-5555555555'", 'not-a-guid', '', '00000000-0000-0000-0000-0000000000005')) {
                $broken = [pscustomobject]@{ SubscriptionId = $bad; DeadlineUtc = $null }
                { Read-DriftSide -Context $broken -Group 'rg-1' -Table 'authorizationresources' } | Should -Throw -ExceptionType ([System.ArgumentException])
            }
            @($fake.Call) | Should -HaveCount 1
        }

        It 'answers the rows and not cut: the shape of a good read' {
            $null = Install-GraphFake
            $read = Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table 'resources'
            $read.Failed | Should -BeFalse
            $read.Reason | Should -BeNullOrEmpty
            $read.Detail | Should -BeNullOrEmpty
            $read.Role | Should -BeFalse
            $read.Cut | Should -BeFalse
            @($read.Row) | Should -HaveCount 13
        }

        It 'cuts a read at the cap and says so, and does not cut a read of exactly the cap: <Name>' -ForEach @(
            @{ Name = 'six rows for a cap of five'; Rows = 6; Truncated = $false; Cap = 5; Expected = 5; Cut = $true }
            @{ Name = 'five rows for a cap of five'; Rows = 5; Truncated = $false; Cap = 5; Expected = 5; Cut = $false }
            @{ Name = 'two rows that the door says are truncated'; Rows = 2; Truncated = $true; Cap = 5; Expected = 2; Cut = $true }
            @{ Name = 'no row, not truncated'; Rows = 0; Truncated = $false; Cap = 5; Expected = 0; Cut = $false }
        ) {
            $count = $Rows
            $flag = $Truncated
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                [pscustomobject]@{ Rows = @(for ($row = 1; $row -le $count; $row++) { [pscustomobject]@{ name = "res-$row"; type = 'microsoft.network/virtualnetworks' } }); Truncated = $flag }
            }
            $read = Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table 'resources' -MaxItems $Cap
            @($read.Row) | Should -HaveCount $Expected
            $read.Cut | Should -Be $Cut
        }

        It 'reads an answer whose rows are not a list as no rows' {
            $null = Install-GraphFake -Handler { param($Table, $Group, $Index, $State, $Query) [pscustomobject]@{ Rows = 'text'; Truncated = $false } }
            $read = Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table 'resources'
            $read.Failed | Should -BeFalse
            @($read.Row) | Should -HaveCount 0
        }

        It 'turns a failure of the door into a result and never throws: <Name> is <Detail>, role <Role>' -ForEach @(
            @{ Name = 'a 401'; Kind = 'status'; Status = 401; Reason = 'unreadable'; Detail = 'http-401'; Role = $true }
            @{ Name = 'a 403'; Kind = 'status'; Status = 403; Reason = 'unreadable'; Detail = 'http-403'; Role = $true }
            @{ Name = 'a 400'; Kind = 'status'; Status = 400; Reason = 'unreadable'; Detail = 'http-400'; Role = $false }
            @{ Name = 'a 404'; Kind = 'status'; Status = 404; Reason = 'unreadable'; Detail = 'http-404'; Role = $false }
            @{ Name = 'a 500'; Kind = 'status'; Status = 500; Reason = 'unreadable'; Detail = 'http-500'; Role = $false }
            @{ Name = 'a 503'; Kind = 'status'; Status = 503; Reason = 'unreadable'; Detail = 'http-503'; Role = $false }
            @{ Name = 'a 429 that came back three times'; Kind = 'status'; Status = 429; Reason = 'unreadable'; Detail = 'http-429'; Role = $false }
            @{ Name = 'a refusal of the wrapper'; Kind = 'refused'; Status = 0; Reason = 'unreadable'; Detail = 'refused'; Role = $false }
            @{ Name = 'the deadline of the wrapper'; Kind = 'deadline'; Status = 0; Reason = 'timeout'; Detail = 'deadline'; Role = $false }
            @{ Name = 'an exception of no kind that the engine knows'; Kind = 'other'; Status = 0; Reason = 'unreadable'; Detail = 'unexpected'; Role = $false }
        ) {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                switch ($Kind) {
                    'status' { throw (New-ScanFailure -Status $Status) }
                    'refused' { throw [ScanAzRestRefused]::new('refused') }
                    'deadline' { throw [ScanDeadlineExceeded]::new('deadline') }
                    default { throw [System.InvalidOperationException]::new('boom') }
                }
            }
            $clock = New-FakeClock
            $read = Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table 'resources' -Sleeper $clock.Sleeper -UtcNow $clock.UtcNow
            $read.Failed | Should -BeTrue
            $read.Reason | Should -BeExactly $Reason
            $read.Detail | Should -BeExactly $Detail
            $read.Role | Should -Be $Role
            @($read.Row) | Should -HaveCount 0
            $read.Cut | Should -BeFalse
            $read.PSObject.Properties.Name | Should -Be @('Failed', 'Reason', 'Detail', 'Role', 'Row', 'Cut')
        }

        It 'makes no call when the deadline has passed, and says timeout' {
            $fake = Install-GraphFake
            $clock = New-FakeClock
            $context = New-DriftContext -DeadlineUtc $clock.Now.AddSeconds(-1)
            $read = Read-DriftSide -Context $context -Group 'rg-1' -Table 'resources' -UtcNow $clock.UtcNow
            $read.Failed | Should -BeTrue
            $read.Reason | Should -BeExactly 'timeout'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'reads a cut that the wrapper made because the deadline passed as a timeout, never as a cut' {
            $clock = New-FakeClock
            $deadline = $clock.Now.AddSeconds(30)
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                $clock.Now = $clock.Now.AddSeconds(31)
                [pscustomobject]@{ Rows = @([pscustomobject]@{ name = 'res-1'; type = 'microsoft.network/virtualnetworks' }); Truncated = $true }
            }
            $read = Read-DriftSide -Context (New-DriftContext -DeadlineUtc $deadline) -Group 'rg-1' -Table 'resources' -UtcNow $clock.UtcNow
            $read.Failed | Should -BeTrue
            $read.Reason | Should -BeExactly 'timeout'
            $read.Cut | Should -BeFalse
        }

        It 'counts every attempt in State.Queries' {
            $null = Install-GraphFake
            $state = [pscustomobject]@{ Queries = 7 }
            $null = Read-DriftSide -Context (New-DriftContext) -Group 'rg-1' -Table 'resources' -State $state
            $state.Queries | Should -Be 8
        }
    }

    Context 'the retry of Invoke-DriftReadWithBackoff: HTTP 429 only, three attempts, one and then two seconds' {
        It 'has the attempts and the delays of the topology reader' {
            $reader = & (Get-Module -Name TopologyReader) { @($script:RetryAttempts) + @($script:RetryDelaySeconds) }
            $engine = InModuleScope DriftEngine { @($script:RetryAttempts) + @($script:RetryDelaySeconds) }
            @($engine) | Should -Be @(3, 1, 2)
            @($engine) | Should -Be @($reader)
        }

        It 'answers at the first attempt with no wait' {
            $fake = Install-GraphFake
            $clock = New-FakeClock
            $state = [pscustomobject]@{ Queries = 0 }
            $answer = Invoke-DriftReadWithBackoff -Context (New-DriftContext) -Query 'resources | take 1' -PageSize 5 -MaxPages 1 -State $state -Sleeper $clock.Sleeper -UtcNow $clock.UtcNow
            @($answer.Rows) | Should -HaveCount 0
            $state.Queries | Should -Be 1
            @($clock.Sleep) | Should -HaveCount 0
            @($fake.Call) | Should -HaveCount 1
        }

        It 'tries again after a 429: <Failures> failures wait <Waits> and then answer, in <Attempts> attempts' -ForEach @(
            @{ Failures = 1; Waits = '1'; Attempts = 2 }
            @{ Failures = 2; Waits = '1,2'; Attempts = 3 }
        ) {
            $count = $Failures
            $fake = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Index -lt $count) { throw (New-ScanFailure -Status 429) }
            }
            $clock = New-FakeClock
            $state = [pscustomobject]@{ Queries = 0 }
            $answer = Invoke-DriftReadWithBackoff -Context (New-DriftContext) -Query 'resources | take 1' -PageSize 5 -MaxPages 1 -State $state -Sleeper $clock.Sleeper -UtcNow $clock.UtcNow
            $answer | Should -Not -BeNullOrEmpty
            $state.Queries | Should -Be $Attempts
            (@($clock.Sleep) -join ',') | Should -BeExactly $Waits
            @($fake.Call) | Should -HaveCount $Attempts
        }

        It 'gives up after three attempts: the error of the last attempt is thrown, and there is no wait after it' {
            $fake = Install-GraphFake -Handler { param($Table, $Group, $Index, $State, $Query) throw (New-ScanFailure -Status 429) }
            $clock = New-FakeClock
            $state = [pscustomobject]@{ Queries = 0 }
            $failure = try { Invoke-DriftReadWithBackoff -Context (New-DriftContext) -Query 'resources | take 1' -PageSize 5 -MaxPages 1 -State $state -Sleeper $clock.Sleeper -UtcNow $clock.UtcNow; $null } catch { $_ }
            $failure.Exception | Should -BeOfType ([ScanAzRestFailed])
            $state.Queries | Should -Be 3
            (@($clock.Sleep) -join ',') | Should -BeExactly '1,2'
            @($fake.Call) | Should -HaveCount 3
        }

        It 'does not try again after <Name>: one attempt and no wait' -ForEach @(
            @{ Name = 'a 401'; Kind = 'status'; Status = 401 }
            @{ Name = 'a 403'; Kind = 'status'; Status = 403 }
            @{ Name = 'a 404'; Kind = 'status'; Status = 404 }
            @{ Name = 'a 500'; Kind = 'status'; Status = 500 }
            @{ Name = 'a 503'; Kind = 'status'; Status = 503 }
            @{ Name = 'a 408'; Kind = 'status'; Status = 408 }
            @{ Name = 'a refusal of the wrapper'; Kind = 'refused'; Status = 0 }
            @{ Name = 'an exception that has no status'; Kind = 'other'; Status = 0 }
        ) {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                switch ($Kind) {
                    'status' { throw (New-ScanFailure -Status $Status) }
                    'refused' { throw [ScanAzRestRefused]::new('refused') }
                    default { throw [System.InvalidOperationException]::new('boom') }
                }
            }
            $clock = New-FakeClock
            $state = [pscustomobject]@{ Queries = 0 }
            { Invoke-DriftReadWithBackoff -Context (New-DriftContext) -Query 'resources | take 1' -PageSize 5 -MaxPages 1 -State $state -Sleeper $clock.Sleeper -UtcNow $clock.UtcNow } | Should -Throw
            $state.Queries | Should -Be 1
            @($clock.Sleep) | Should -HaveCount 0
        }

        It 'raises ScanDeadlineExceeded and does not send again when the deadline passed during the wait' {
            $fake = Install-GraphFake -Handler { param($Table, $Group, $Index, $State, $Query) throw (New-ScanFailure -Status 429) }
            $clock = New-FakeClock
            $context = New-DriftContext -DeadlineUtc $clock.Now.AddMilliseconds(500)
            $state = [pscustomobject]@{ Queries = 0 }
            $failure = try { Invoke-DriftReadWithBackoff -Context $context -Query 'resources | take 1' -PageSize 5 -MaxPages 1 -State $state -Sleeper $clock.Sleeper -UtcNow $clock.UtcNow; $null } catch { $_ }
            $failure.Exception | Should -BeOfType ([ScanDeadlineExceeded])
            $state.Queries | Should -Be 1
            @($fake.Call) | Should -HaveCount 1
        }

        It 'passes the page size and the page count to the door' {
            $fake = Install-GraphFake
            $null = Invoke-DriftReadWithBackoff -Context (New-DriftContext) -Query 'resources | take 1' -PageSize 321 -MaxPages 7
            $fake.Call[0].PageSize | Should -Be 321
            $fake.Call[0].MaxPages | Should -Be 7
        }
    }

    Context 'the options: the engine and the schema of the descriptor say the same, and a bad option stops the run before any read' {
        It 'refuses <Name> as customer-config <Detail>, sends no query, and gives no document' -ForEach $script:BadOption {
            $fake = Install-GraphFake
            $context = New-DriftContext
            Install-Plan -Context $context
            $run = Invoke-Engine -Context $context -Options (ConvertTo-OptionTable -Json $Json)
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly $Detail
            $run.Drift | Should -BeNullOrEmpty
            $run.Queries | Should -Be 0
            @($fake.Call) | Should -HaveCount 0
        }

        It 'refuses a threshold that is not a number: <Name>' -ForEach @(
            @{ Name = 'NaN'; Value = [double]::NaN }
            @{ Name = 'infinity'; Value = [double]::PositiveInfinity }
        ) {
            $run = Invoke-Engine -Context (New-DriftContext) -Options @{ warnPercent = $Value }
            $run.Detail | Should -BeExactly 'thresholds-option'
            (Invoke-Engine -Context (New-DriftContext) -Options @{ criticalPercent = $Value }).Detail | Should -BeExactly 'thresholds-option'
        }

        It 'takes <Name>: the run goes on to the plan and stops there, so the options were accepted' -ForEach $script:GoodOption {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-DriftContext) -Options (ConvertTo-OptionTable -Json $Json)
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly 'plan-missing'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'takes no options at all, and takes null as no options' {
            (Invoke-Engine -Context (New-DriftContext)).Detail | Should -BeExactly 'plan-missing'
            (Invoke-DriftEngine -Context (New-DriftContext) -Options $null).Detail | Should -BeExactly 'plan-missing'
        }

        It 'has the schema of the descriptor refuse <Name>' -ForEach $script:SchemaBad {
            Get-Verdict -Json $Json -SchemaText $script:OptionsSchemaText | Should -BeFalse
        }

        It 'has the schema of the descriptor accept <Name>' -ForEach $script:GoodOption {
            Get-Verdict -Json $Json -SchemaText $script:OptionsSchemaText | Should -BeTrue
        }

        It 'declares in the descriptor the defaults that the engine has, and the same option names' {
            $default = $script:Descriptor.options.defaults
            $default.profile | Should -BeExactly 'isolated-twin'
            $default.warnPercent | Should -Be 20
            $default.criticalPercent | Should -Be 50
            $default.thresholdBasis | Should -BeExactly 'ratio'
            ($default.weights.PSObject.Properties | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) | Should -Be @('networking=20', 'sku-size=15', 'encryption=20', 'tags=10', 'rbac=25', 'policies=10')
            @($default.categories) | Should -Be @('networking', 'sku-size', 'encryption', 'tags', 'rbac', 'policies')
            @($default.ignoredFields) | Should -Be @('id', 'etag', 'createdTime', 'changedTime', 'location', 'provisioningState', 'resourceGuid')
            @($default.ignoredTagValues) | Should -Be @('forge-cell-id', 'forge-cell-type', 'forge-created-date')
            $default.sourceFrom | Should -BeExactly 'live'
            $default.convergeSeconds | Should -Be 120
            $default.maxItems | Should -Be 500
            $module = InModuleScope DriftEngine { [pscustomobject]@{ Option = $script:OptionName; Weight = (($script:DefaultWeight.Keys | ForEach-Object { '{0}={1}' -f $_, $script:DefaultWeight[$_] })); Field = $script:DefaultIgnoredField; Tag = $script:DefaultIgnoredTagValue; Category = $script:CategoryId; Converge = $script:DefaultConvergeSeconds; Items = $script:DefaultMaxItems } }
            @($module.Option | Sort-Object) | Should -Be @($default.PSObject.Properties.Name | Sort-Object)
            @($module.Option | Sort-Object) | Should -Be @($script:Descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object)
            @($module.Weight) | Should -Be @('networking=20', 'sku-size=15', 'encryption=20', 'tags=10', 'rbac=25', 'policies=10')
            @($module.Field) | Should -Be @($default.ignoredFields)
            @($module.Tag) | Should -Be @($default.ignoredTagValues)
            @($module.Category) | Should -Be @($default.categories)
            $module.Converge | Should -Be $default.convergeSeconds
            $module.Items | Should -Be $default.maxItems
            Get-Verdict -Json (ConvertTo-Json -InputObject $default -Depth 10) -SchemaText $script:OptionsSchemaText | Should -BeTrue
        }
    }

    Context 'the groups, the subscription, the deadline, the plan and the topology: customer-config before any read' {
        It 'says group-name for a twin group that is no group name: <Name>' -ForEach @(
            @{ Name = 'a space'; Group = 'bad name' }
            @{ Name = 'an empty name'; Group = '' }
            @{ Name = '91 characters'; Group = ('a' * 91) }
            @{ Name = 'a period at the end'; Group = 'rg-2.' }
            @{ Name = 'a quote'; Group = "rg-2'" }
        ) {
            $fake = Install-GraphFake
            $context = New-DriftContext
            Install-Plan -Context $context
            $context.TwinRg = $Group
            $run = Invoke-Engine -Context $context
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly 'group-name'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'says group-name for a source group of the cell that is no group name, no-source-group for none, and does not need one when the source is the topology document' {
            $fake = Install-GraphFake
            $context = New-DriftContext
            Install-Plan -Context $context
            $context.SourceCellRg = 'bad name'
            (Invoke-Engine -Context $context).Detail | Should -BeExactly 'group-name'
            $context.SourceCellRg = $null
            (Invoke-Engine -Context $context).Detail | Should -BeExactly 'no-source-group'
            (Invoke-Engine -Context $context -Options @{ sourceFrom = 'topology' }).Detail | Should -BeExactly 'topology-missing'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'says manifest-group for a spec.source.production that is no group name, with no fall back to the group of the cell' -ForEach @(
            @{ Name = 'a space'; Production = 'bad name' }
            @{ Name = 'a number'; Production = 7 }
            @{ Name = 'an injection'; Production = "rg-1' or 1 == '1" }
        ) {
            $fake = Install-GraphFake
            $manifest = @{ spec = @{ source = @{ production = $Production } } }
            $context = New-DriftContext -Manifest $manifest
            Install-Plan -Context $context
            $run = Invoke-Engine -Context $context
            $run.Detail | Should -BeExactly 'manifest-group'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'reads the source group from spec.source.production before the source group of the cell' {
            $fake = Install-GraphFake
            $context = New-DriftContext -SourceCellRg 'rg-7' -Manifest @{ spec = @{ source = @{ production = 'rg-1' } } }
            Install-Plan -Context $context
            $run = Invoke-Engine -Context $context
            $run.State | Should -BeExactly 'complete'
            $fake.Call[0].Group | Should -BeExactly 'rg-1'
            @($fake.Call | Where-Object { $_.Group -ceq 'rg-7' }) | Should -HaveCount 0
        }

        It 'reads the source group of the cell when the manifest names none' {
            $fake = Install-GraphFake
            $context = New-DriftContext -Manifest @{ spec = @{ target = @{ x = 1 } } }
            Install-Plan -Context $context
            $null = Invoke-Engine -Context $context
            $fake.Call[0].Group | Should -BeExactly 'rg-1'
        }

        It 'says subscription-id when the subscription of the context is no GUID, and reads nothing' -ForEach @(
            @{ Name = 'text'; Value = 'not-a-guid' }
            @{ Name = 'a quote'; Value = "11111111-2222-3333-4444-5555555555'" }
            @{ Name = 'a number'; Value = 7 }
        ) {
            $fake = Install-GraphFake
            $context = New-DriftContext
            Install-Plan -Context $context
            $context.SubscriptionId = $Value
            $run = Invoke-Engine -Context $context
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly 'subscription-id'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'says timeout, and reads nothing, when the deadline has passed at the start' {
            $fake = Install-GraphFake
            $clock = New-FakeClock
            $context = New-DriftContext -DeadlineUtc $clock.Now.AddSeconds(-1)
            Install-Plan -Context $context
            $run = Invoke-Engine -Context $context -Clock $clock
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'timeout'
            $run.Drift | Should -BeNullOrEmpty
            $run.Queries | Should -Be 0
            @($fake.Call) | Should -HaveCount 0
        }

        It 'says plan-missing for no plan, plan-invalid for a plan that is no plan, and twin-group-mismatch for a plan of another group; the group of the plan is compared ignoring case' {
            $fake = Install-GraphFake
            $context = New-DriftContext
            (Invoke-Engine -Context $context).Detail | Should -BeExactly 'plan-missing'
            Install-Plan -Context $context -Text 'this is not json'
            (Invoke-Engine -Context $context).Detail | Should -BeExactly 'plan-invalid'
            Install-Plan -Context $context -Text (Edit-Document -Text (Get-Fixture -Relative 'plan/twin-builder.plan.json') -Path @('omitted') -Remove)
            (Invoke-Engine -Context $context).Detail | Should -BeExactly 'plan-invalid'
            Install-Plan -Context $context -Text (Edit-Document -Text (Get-Fixture -Relative 'plan/twin-builder.plan.json') -Path @('group', 'name') -Json '"rg-9"')
            $run = Invoke-Engine -Context $context
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly 'twin-group-mismatch'
            $run.Drift | Should -BeNullOrEmpty
            @($fake.Call) | Should -HaveCount 0
            Install-Plan -Context $context -Text (Edit-Document -Text (Get-Fixture -Relative 'plan/twin-builder.plan.json') -Path @('group', 'name') -Json '"RG-2"')
            (Invoke-Engine -Context $context).State | Should -BeExactly 'complete'
        }

        It 'says twin-group-mismatch for a plan whose group differs from the twin group by a character that does not show: <Name>' -ForEach @(
            @{ Name = 'a zero width space'; Json = '"rg-2\u200b"' }
            @{ Name = 'a soft hyphen'; Json = '"rg\u00ad-2"' }
            @{ Name = 'a line feed at the end'; Json = '"rg-2\n"' }
        ) {
            $fake = Install-GraphFake
            $context = New-DriftContext
            Install-Plan -Context $context -Text (Edit-Document -Text (Get-Fixture -Relative 'plan/twin-builder.plan.json') -Path @('group', 'name') -Json $Json)
            $run = Invoke-Engine -Context $context
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly 'twin-group-mismatch'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'says topology-missing for no topology document and topology-invalid for one that breaks its schema or is no JSON, when the source is the topology' -ForEach @(
            @{ Name = 'none'; Text = '' }
            @{ Name = 'text'; Text = 'this is not json' }
            @{ Name = 'a document with an unknown member'; Text = 'file:invalid/unknown-property.json' }
            @{ Name = 'a document with a secret-shaped member'; Text = 'file:invalid/secret-shaped-property.json' }
            @{ Name = 'a document with no schemaVersion'; Text = 'file:invalid/missing-schema-version.json' }
        ) {
            $fake = Install-GraphFake
            $context = New-DriftContext
            Install-Plan -Context $context
            if ($Text.StartsWith('file:')) { Install-Topology -Context $context -Text ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'topology' $Text.Substring(5)))) }
            elseif ($Text.Length -gt 0) { Install-Topology -Context $context -Text $Text }
            $run = Invoke-Engine -Context $context -Options @{ sourceFrom = 'topology' }
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly $(if ($Name -ceq 'none') { 'topology-missing' } else { 'topology-invalid' })
            @($fake.Call) | Should -HaveCount 0
        }

        It 'checks in the order options, groups, subscription, deadline, plan: the first problem is the one that is named' {
            $context = New-DriftContext
            $context.TwinRg = 'bad name'
            $context.SubscriptionId = 'not-a-guid'
            (Invoke-Engine -Context $context -Options @{ profile = 'x' }).Detail | Should -BeExactly 'profile-option'
            (Invoke-Engine -Context $context).Detail | Should -BeExactly 'group-name'
            $context.TwinRg = 'rg-2'
            (Invoke-Engine -Context $context).Detail | Should -BeExactly 'subscription-id'
            $context.SubscriptionId = $script:Subscription
            $clock = New-FakeClock
            $context | Add-Member -NotePropertyName 'DeadlineUtc' -NotePropertyValue $clock.Now.AddSeconds(-5) -Force
            (Invoke-Engine -Context $context -Clock $clock).Reason | Should -BeExactly 'timeout'
        }

        It 'has the result shape State, Reason, Detail, Drift and Queries' {
            $run = Invoke-Engine -Context (New-DriftContext)
            $run.PSObject.Properties.Name | Should -Be @('State', 'Reason', 'Detail', 'Drift', 'Queries')
        }
    }

    Context 'a run against the faked door, end to end: the committed golden results' {
        It 'scores the fixtures at no drift and gives the committed golden document: complete, four queries, in the order source group, twin group, twin resources, source resources' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'complete'
            $run.Reason | Should -BeNullOrEmpty
            $run.Detail | Should -BeNullOrEmpty
            $run.Queries | Should -Be 4
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-1', 'resourcecontainers:rg-2', 'resources:rg-2', 'resources:rg-1')
            Get-DocText -Document $run.Drift | Should -BeExactly (Get-GoldenDocText -Name 'isolated-twin-ok.json')
            (Test-TwinDriftResult -Result $run.Drift).Valid | Should -BeTrue
        }

        It 'writes readAt in the Gregorian calendar with the digits and the separators of the invariant culture, whatever the culture of the machine: <Culture>' -ForEach @(
            @{ Culture = 'th-TH' }, @{ Culture = 'ar-SA' }, @{ Culture = 'fa-IR' }
        ) {
            $null = Install-GraphFake
            $saved = [System.Globalization.CultureInfo]::CurrentCulture
            try {
                [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
                $run = Invoke-Engine -Context (New-ReadyContext)
            }
            finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
            $run.Drift.readAt | Should -BeExactly '2026-11-11T10:00:00Z'
        }

        It 'compares the role assignments and the policy states in the full profile and gives the committed golden document: eight queries' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ profile = 'full'; thresholdBasis = 'weighted' }
            $run.State | Should -BeExactly 'complete'
            $run.Queries | Should -Be 8
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-1', 'resourcecontainers:rg-2', 'resources:rg-2', 'resources:rg-1', 'authorizationresources:rg-1', 'authorizationresources:rg-2', 'policyresources:rg-1', 'policyresources:rg-2')
            Get-DocText -Document $run.Drift | Should -BeExactly (Get-GoldenDocText -Name 'full-weighted-warn.json')
            $run.Drift.severity | Should -BeExactly 'warn'
        }

        It 'reads only the tables of the categories that are selected: networking and rbac need the resources and the roles, and no policy' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ profile = 'full'; categories = @('networking', 'rbac') }
            $run.State | Should -BeExactly 'complete'
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-1', 'resourcecontainers:rg-2', 'resources:rg-2', 'resources:rg-1', 'authorizationresources:rg-1', 'authorizationresources:rg-2')
            @($run.Drift.categories | ForEach-Object { '{0}={1}' -f $_.id, $_.state }) | Should -Be @('networking=compared', 'sku-size=not-applicable', 'encryption=not-applicable', 'tags=not-applicable', 'rbac=compared', 'policies=not-applicable')
        }

        It 'echoes the profile and the thresholds of the options in the document, and judges the severity on them' {
            $null = Install-GraphFake
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ profile = 'full'; warnPercent = 5; criticalPercent = 10 }
            $run.Drift.profile | Should -BeExactly 'full'
            $run.Drift.thresholds.warnPercent | Should -Be 5
            $run.Drift.thresholds.criticalPercent | Should -Be 10
            $run.Drift.thresholds.basis | Should -BeExactly 'ratio'
            $run.Drift.score.ratioPercent | Should -Be 14.2857
            $run.Drift.severity | Should -BeExactly 'critical'
            $run.State | Should -BeExactly 'complete'
        }

        It 'echoes the weights of the options and weighs the compared categories by them: 0, 1 and 1 give (0 x 0 + 50 + 50) / 2 = 50' {
            $null = Install-GraphFake
            $weight = @{ networking = 0; 'sku-size' = 1; encryption = 1; tags = 1; rbac = 1; policies = 1 }
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ profile = 'full'; weights = $weight }
            @($run.Drift.categories | ForEach-Object { $_.weight }) | Should -Be @(0, 1, 1, 1, 1, 1)
            $run.Drift.score.weightedPercent | Should -Be 50
            $run.Drift.score.ratioPercent | Should -Be 14.2857
        }

        It 'does not compare a field that ignoredFields names: a changed next hop type is drift, and no drift once nextHopType is ignored' {
            $fake = Install-GraphFake
            Set-RowValue -Row $fake.Rows['resources:rg-2'] -Name 'rt-1' -Path 'properties.routes[name=route-2].properties.nextHopType' -Json '"VirtualAppliance"'
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.Drift.score.ratioPercent | Should -Be 10
            (Get-CategoryRun -Run $run -Id 'networking').changes[0].controlId | Should -BeExactly 'networking/route/route-2'
            $ignored = @('id', 'etag', 'createdTime', 'changedTime', 'location', 'provisioningState', 'resourceGuid', 'nextHopType')
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ ignoredFields = $ignored }
            $run.Drift.score.ratioPercent | Should -Be 0
        }

        It 'writes nothing: the artifacts folder holds the plan and no other file after a run' {
            $null = Install-GraphFake
            $context = New-ReadyContext
            $null = Invoke-Engine -Context $context
            @(Get-ChildItem -LiteralPath $context.ArtifactsDir -Recurse -File | ForEach-Object { $_.Name }) | Should -Be @('twin-builder.plan.json')
        }

        It 'stamps readAt with the clock of the start of the run, in whole seconds, cut and not rounded' {
            $null = Install-GraphFake
            $clock = New-FakeClock -Start ([datetime]::new(2026, 11, 11, 10, 0, 0, [System.DateTimeKind]::Utc).AddTicks(9876543))
            $run = Invoke-Engine -Context (New-ReadyContext) -Clock $clock
            $run.Drift.readAt | Should -BeExactly '2026-11-11T10:00:00Z'
        }

        It 'takes the group row whatever its case, and not a group whose name only starts like the group: <Name>' -ForEach @(
            @{ Name = 'a source group row in upper case'; Group = 'rg-1'; Row = 'RG-1'; State = 'complete'; Sides = 'read/read' }
            @{ Name = 'a twin group row in upper case'; Group = 'rg-2'; Row = 'RG-2'; State = 'complete'; Sides = 'read/read' }
            @{ Name = 'a source group row of a longer name'; Group = 'rg-1'; Row = 'rg-10'; State = 'complete'; Sides = 'absent/read' }
            @{ Name = 'a twin group row of a longer name'; Group = 'rg-2'; Row = 'rg-20'; State = 'unavailable'; Sides = 'read/absent' }
        ) {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resourcecontainers' -and $Group -ceq $script:RowGroup) { return [pscustomobject]@{ Rows = @([pscustomobject]@{ id = 'x'; name = $script:RowName; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' }); Truncated = $false } }
            }
            $script:RowGroup = $Group
            $script:RowName = $Row
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 0 }
            $run.State | Should -BeExactly $State
            ('{0}/{1}' -f $run.Drift.sides.source, $run.Drift.sides.twin) | Should -BeExactly $Sides
        }

        It 'case E1 of the drift specification: with no source group the result is complete with a critical score of 100, after two queries, and matches the committed golden document' {
            $fake = Install-GraphFake -MissingGroup @('rg-1')
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'complete'
            $run.Queries | Should -Be 2
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-1', 'resourcecontainers:rg-2')
            Get-DocText -Document $run.Drift | Should -BeExactly (Get-GoldenDocText -Name 'source-absent-e1.json')
        }

        It 'case E1 of the drift specification comes before E2: with no group at all the source side is absent, the twin side is absent, and the result is the critical 100' {
            $null = Install-GraphFake -MissingGroup @('rg-1', 'rg-2')
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'complete'
            $run.Drift.state | Should -BeExactly 'scored'
            $run.Drift.severity | Should -BeExactly 'critical'
            $run.Drift.sides.source | Should -BeExactly 'absent'
            $run.Drift.sides.twin | Should -BeExactly 'absent'
            $run.Queries | Should -Be 2
        }

        It 'keeps E1 when the twin group cannot be read: the source side is absent and the twin side unreadable' {
            $null = Install-GraphFake -MissingGroup @('rg-1') -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resourcecontainers' -and $Group -ceq 'rg-2') { throw (New-ScanFailure -Status 500) }
            }
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'complete'
            $run.Drift.severity | Should -BeExactly 'critical'
            ('{0}/{1}' -f $run.Drift.sides.source, $run.Drift.sides.twin) | Should -BeExactly 'absent/unreadable'
        }

        It 'case E2 of the drift specification: with no twin group the result is skipped, unavailable twin-not-provisioned, after two queries, and matches the committed golden document' {
            $fake = Install-GraphFake -MissingGroup @('rg-2')
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 0 }
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'twin-not-provisioned'
            $run.Detail | Should -BeExactly 'twin-absent'
            $run.Queries | Should -Be 2
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-1', 'resourcecontainers:rg-2')
            $run.Drift.state | Should -BeExactly 'skipped'
            Get-DocText -Document $run.Drift | Should -BeExactly (Get-GoldenDocText -Name 'twin-absent-e2.json')
        }

        It 'reports a read that fails as unknown, never as 0: <Name> is unavailable <Reason> (<Detail>) after <Queries> queries' -ForEach @(
            @{ Name = 'a 403 on the source group'; Target = 'resourcecontainers:rg-1'; Status = 403; Reason = 'role'; Detail = 'unreadable'; Queries = 2; Sides = 'unreadable/read' }
            @{ Name = 'a 500 on the source group'; Target = 'resourcecontainers:rg-1'; Status = 500; Reason = 'drift-side-unreadable'; Detail = 'unreadable'; Queries = 2; Sides = 'unreadable/read' }
            @{ Name = 'a 403 on the twin group'; Target = 'resourcecontainers:rg-2'; Status = 403; Reason = 'role'; Detail = 'unreadable'; Queries = 2; Sides = 'read/unreadable' }
            @{ Name = 'a 500 on the twin group'; Target = 'resourcecontainers:rg-2'; Status = 500; Reason = 'drift-side-unreadable'; Detail = 'unreadable'; Queries = 2; Sides = 'read/unreadable' }
            @{ Name = 'a 403 on the twin resources'; Target = 'resources:rg-2'; Status = 403; Reason = 'role'; Detail = 'unreadable'; Queries = 3; Sides = 'read/unreadable' }
            @{ Name = 'a 500 on the twin resources'; Target = 'resources:rg-2'; Status = 500; Reason = 'drift-side-unreadable'; Detail = 'unreadable'; Queries = 3; Sides = 'read/unreadable' }
            @{ Name = 'a 401 on the source resources'; Target = 'resources:rg-1'; Status = 401; Reason = 'role'; Detail = 'unreadable'; Queries = 4; Sides = 'unreadable/read' }
            @{ Name = 'a 404 on the source resources'; Target = 'resources:rg-1'; Status = 404; Reason = 'drift-side-unreadable'; Detail = 'unreadable'; Queries = 4; Sides = 'unreadable/read' }
        ) {
            $script:FaultTarget = $Target
            $script:FaultStatus = $Status
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if (('{0}:{1}' -f $Table, $Group) -ceq $script:FaultTarget) { throw (New-ScanFailure -Status $script:FaultStatus) }
            }
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly $Reason
            $run.Detail | Should -BeExactly $Detail
            $run.Queries | Should -Be $Queries
            $run.Drift.state | Should -BeExactly 'unknown'
            $run.Drift.severity | Should -BeExactly 'unknown'
            $run.Drift.score | Should -BeNullOrEmpty
            ('{0}/{1}' -f $run.Drift.sides.source, $run.Drift.sides.twin) | Should -BeExactly $Sides
            @($run.Drift.categories[0..3] | ForEach-Object { '{0}/{1}' -f $_.state, $_.reason } | Select-Object -Unique) | Should -Be @('unknown/unreadable')
            (Test-TwinDriftResult -Result $run.Drift).Valid | Should -BeTrue
        }

        It 'matches the committed golden document when the twin resources are refused (403): unavailable role' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { throw (New-ScanFailure -Status 403 -Code 'AuthorizationFailed') }
            }
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 0 }
            $run.Reason | Should -BeExactly 'role'
            Get-DocText -Document $run.Drift | Should -BeExactly (Get-GoldenDocText -Name 'unknown-unreadable.json')
        }

        It 'sends again after a 429 and counts every attempt: <Name> is <Queries> queries and the waits <Waits>' -ForEach @(
            @{ Name = 'one 429 on the twin resources'; Target = 'resources:rg-2'; Times = 1; Queries = 5; Waits = '1'; State = 'complete' }
            @{ Name = 'two 429 on the source group'; Target = 'resourcecontainers:rg-1'; Times = 2; Queries = 6; Waits = '1,2'; State = 'complete' }
            @{ Name = 'three 429 on the source resources'; Target = 'resources:rg-1'; Times = 3; Queries = 6; Waits = '1,2'; State = 'unavailable' }
        ) {
            $script:FaultTarget = $Target
            $script:FaultTimes = $Times
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                $same = @($State.Call | Where-Object { ('{0}:{1}' -f $_.Table, $_.Group) -ceq $script:FaultTarget }).Count
                if (('{0}:{1}' -f $Table, $Group) -ceq $script:FaultTarget -and $same -le $script:FaultTimes) { throw (New-ScanFailure -Status 429) }
            }
            $clock = New-FakeClock
            $run = Invoke-Engine -Context (New-ReadyContext) -Clock $clock
            $run.State | Should -BeExactly $State
            $run.Queries | Should -Be $Queries
            (@($clock.Sleep) -join ',') | Should -BeExactly $Waits
        }

        It 'leaves the categories of a cut read unknown with the reason max-items, and answers unavailable max-items: <Name>' -ForEach @(
            @{ Name = 'a cut twin read'; Target = 'resources:rg-2'; Queries = 3 }
            @{ Name = 'a cut source read'; Target = 'resources:rg-1'; Queries = 4 }
        ) {
            $script:CutTarget = $Target
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if (('{0}:{1}' -f $Table, $Group) -ceq $script:CutTarget) { return [pscustomobject]@{ Rows = @($State.Rows[$script:CutTarget]); Truncated = $true } }
            }
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'max-items'
            $run.Queries | Should -Be $Queries
            $run.Drift.state | Should -BeExactly 'unknown'
            @($run.Drift.categories[0..3] | ForEach-Object { '{0}/{1}' -f $_.state, $_.reason } | Select-Object -Unique) | Should -Be @('unknown/max-items')
        }

        It 'cuts at maxItems: 12 cuts the 13 source rows and asks the door for 12 a page, 13 does not cut them' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ maxItems = 12 }
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'max-items'
            @($fake.Call | Where-Object { $_.Table -ceq 'resources' } | ForEach-Object { $_.PageSize }) | Should -Be @(12, 12)
            $null = Install-GraphFake
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ maxItems = 13 }
            $run.State | Should -BeExactly 'complete'
        }

        It 'matches the committed golden document when only the policy read is cut: partial max-items, with a lower bound' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'policyresources') { return [pscustomobject]@{ Rows = @($State.Rows[('{0}:{1}' -f $Table, $Group)]); Truncated = $true } }
            }
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ profile = 'full' }
            $run.State | Should -BeExactly 'partial'
            $run.Reason | Should -BeExactly 'max-items'
            $run.Queries | Should -Be 8
            Get-DocText -Document $run.Drift | Should -BeExactly (Get-GoldenDocText -Name 'full-partial-policies-cut.json')
        }

        It 'is partial drift-side-unreadable when only a role read or a policy read of the full profile fails: <Name>' -ForEach @(
            @{ Name = 'a 500 on the source roles'; Target = 'authorizationresources:rg-1'; Status = 500; Unread = 'rbac' }
            @{ Name = 'a 403 on the twin roles'; Target = 'authorizationresources:rg-2'; Status = 403; Unread = 'rbac' }
            @{ Name = 'a 500 on the source policies'; Target = 'policyresources:rg-1'; Status = 500; Unread = 'policies' }
            @{ Name = 'a 403 on the twin policies'; Target = 'policyresources:rg-2'; Status = 403; Unread = 'policies' }
        ) {
            $script:FaultTarget = $Target
            $script:FaultStatus = $Status
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if (('{0}:{1}' -f $Table, $Group) -ceq $script:FaultTarget) { throw (New-ScanFailure -Status $script:FaultStatus) }
            }
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ profile = 'full' }
            $run.State | Should -BeExactly 'partial'
            $run.Reason | Should -BeExactly 'drift-side-unreadable'
            $run.Drift.score.lowerBound | Should -BeTrue
            $category = Get-CategoryRun -Run $run -Id $Unread
            $category.state | Should -BeExactly 'unknown'
            $category.reason | Should -BeExactly 'unreadable'
            (Get-CategoryRun -Run $run -Id 'networking').state | Should -BeExactly 'compared'
        }

        It 'answers unavailable drift-side-unreadable, and no value, for a row that is no row' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-1') { return [pscustomobject]@{ Rows = @([pscustomobject]@{ name = 'secret-looking-name' }); Truncated = $false } }
            }
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'drift-side-unreadable'
            $run.Detail | Should -BeExactly 'unreadable'
            $run.Drift.state | Should -BeExactly 'unknown'
            (ConvertTo-Json -InputObject $run -Depth 10) | Should -Not -Match 'secret-looking-name'
        }

        It 'answers unavailable drift-side-unreadable for an exception that has no meaning for the engine' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { throw [System.InvalidOperationException]::new('boom') }
            }
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'drift-side-unreadable'
            $run.Drift.sides.twin | Should -BeExactly 'unreadable'
        }

        It 'says timeout, with no document and so no score, when the deadline of the door passes at call <Call>' -ForEach @(
            @{ Call = 0 }
            @{ Call = 1 }
            @{ Call = 2 }
            @{ Call = 3 }
        ) {
            $script:TimeoutCall = $Call
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Index -eq $script:TimeoutCall) { throw [ScanDeadlineExceeded]::new('deadline') }
            }
            $run = Invoke-Engine -Context (New-ReadyContext)
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'timeout'
            $run.Detail | Should -BeExactly 'deadline'
            $run.Drift | Should -BeNullOrEmpty
            $run.Queries | Should -Be ($Call + 1)
        }

        It 'says timeout in the full profile too, when the deadline passes while a role table is read' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'authorizationresources' -and $Group -ceq 'rg-2') { throw [ScanDeadlineExceeded]::new('deadline') }
            }
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ profile = 'full' }
            $run.Reason | Should -BeExactly 'timeout'
            $run.Drift | Should -BeNullOrEmpty
        }

        It 'answers engine-error, with the token schema and no document, when the result breaks its own schema' {
            $null = Install-GraphFake
            $run = InModuleScope DriftEngine -Parameters @{ Context = (New-ReadyContext); Sleeper = (New-FakeClock).Sleeper } {
                $saved = $script:SchemaText
                $script:SchemaText = '{"type":"string"}'
                try { Invoke-DriftEngine -Context $Context -Sleeper $Sleeper } finally { $script:SchemaText = $saved }
            }
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'engine-error'
            $run.Detail | Should -BeExactly 'schema'
            $run.Drift | Should -BeNullOrEmpty
        }
    }
}
