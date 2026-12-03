#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    Get-RecoveryTargets: what it refuses.

.DESCRIPTION
    Every InvalidTarget names the policy by its 1-based index and shows the name of the policy and the value only when each passes the safe-hint pattern (at most 32 characters
    of letters, digits and the signs dot, plus and minus): gold-tier and 1h appear, Production DB 1 and a GUID do not. A target that is not a text, is empty or that Get-MeasuredRecovery
    would refuse as a label is InvalidTarget. ManifestFormat is the one error of a manifest that cannot be read as a JSON document: a .yaml or .yml path (no runtime script parses YAML), a
    file that cannot be read, text that is no JSON and a JSON value that is no object. One case for each rule, each with a canary that must never reach a message.
#>

BeforeDiscovery {
    $script:Canary = 'CANARYWORD'
    $script:ValueCase = @(
        @{ Case = 'a month'; Policy = @{ name = 'gold-tier'; rto = 'P1M'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: P1M)'; Name = '(name: gold-tier)' }
        @{ Case = 'a year in rpo'; Policy = @{ name = 'gold-tier'; rpo = 'P1Y'; targets = @('web') }; Index = 1; Member = 'rpo'; Hint = '(value: P1Y)'; Name = '(name: gold-tier)' }
        @{ Case = 'zero minutes'; Policy = @{ name = 'a'; rpo = '0m'; targets = @('web') }; Index = 1; Member = 'rpo'; Hint = '(value: 0m)'; Name = '(name: a)' }
        @{ Case = 'minus five minutes'; Policy = @{ name = 'a'; rto = '-5m'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: -5m)'; Name = '(name: a)' }
        @{ Case = 'a value of 32 characters'; Policy = @{ name = 'a'; rto = ('P' + ('1' * 30) + 'D'); targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: P111111111111111111111111111111D)'; Name = '(name: a)' }
        @{ Case = 'words'; Policy = @{ name = 'a'; rto = 'CANARYWORD five minutes'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = ''; Name = '(name: a)' }
        @{ Case = 'a value of 33 characters'; Policy = @{ name = 'a'; rto = ('P' + ('1' * 31) + 'D'); targets = @('web') }; Index = 1; Member = 'rto'; Hint = ''; Name = '(name: a)' }
        @{ Case = 'a long canary value'; Policy = @{ name = 'a'; rpo = ('CANARYWORD' * 5); targets = @('web') }; Index = 1; Member = 'rpo'; Hint = ''; Name = '(name: a)' }
        @{ Case = 'an empty string'; Policy = @{ name = 'a'; rto = ''; targets = @('web') }; Index = 1; Member = 'rto'; Hint = ''; Name = '(name: a)' }
        @{ Case = 'a unit in capitals'; Policy = @{ name = 'a'; rto = '1H'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: 1H)'; Name = '(name: a)' }
        @{ Case = 'a name that is not a safe hint (spaces and capitals)'; Policy = @{ name = 'CANARYWORD Production DB 1'; rto = '1x'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: 1x)'; Name = '' }
        @{ Case = 'a name that is a GUID'; Policy = @{ name = '3f2504e0-4f89-11d3-9a0c-0305e82c3301'; rto = '1x'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: 1x)'; Name = '' }
        @{ Case = 'a name of 33 characters'; Policy = @{ name = ('n' * 33); rto = '1x'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: 1x)'; Name = '' }
        @{ Case = 'a policy with no name'; Policy = @{ rto = '1x'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: 1x)'; Name = '' }
        @{ Case = 'a name that is a number'; Policy = @{ name = 5; rto = '1x'; targets = @('web') }; Index = 1; Member = 'rto'; Hint = '(value: 1x)'; Name = '' }
    )
    $script:TypeCase = @(
        @{ Case = 'a rto that is a number'; Policy = @{ name = 'a'; rto = 15; targets = @('web') }; Member = 'rto' }
        @{ Case = 'a rpo that is a boolean'; Policy = @{ name = 'a'; rpo = $true; targets = @('web') }; Member = 'rpo' }
        @{ Case = 'a rto that is a list'; Policy = @{ name = 'a'; rto = @('15m'); targets = @('web') }; Member = 'rto' }
        @{ Case = 'a rpo that is an object'; Policy = @{ name = 'a'; rpo = @{ value = '15m' }; targets = @('web') }; Member = 'rpo' }
    )
    $script:TargetCase = @(
        @{ Case = 'a target that is a number'; Targets = @(5) }
        @{ Case = 'a target that is a boolean'; Targets = @($true) }
        @{ Case = 'a target that is null'; Targets = @($null) }
        @{ Case = 'a target that is a list'; Targets = @(, @('web')) }
        @{ Case = 'a target that is an object'; Targets = @(@{ name = 'web' }) }
        @{ Case = 'an empty target'; Targets = @('') }
        @{ Case = 'a target with a slash'; Targets = @('CANARYWORD/vm') }
        @{ Case = 'a target that is a resource id'; Targets = @('/subscriptions/CANARYWORD/resourceGroups/rg') }
        @{ Case = 'a target that is a GUID'; Targets = @('3f2504e0-4f89-11d3-9a0c-0305e82c3301') }
        @{ Case = 'a target that is a GUID in capitals'; Targets = @('3F2504E0-4F89-11D3-9A0C-0305E82C3301') }
        @{ Case = 'a target that is a GUID without dashes'; Targets = @('3f2504e04f8911d39a0c0305e82c3301') }
        @{ Case = 'a target that holds a GUID'; Targets = @('web-3f2504e0-4f89-11d3-9a0c-0305e82c3301') }
        @{ Case = 'a target of 129 characters'; Targets = @('w' * 129) }
        @{ Case = 'a good target and then a bad one'; Targets = @('web', 'CANARYWORD/two') }
    )
    $script:ListCase = @(
        @{ Case = 'targets that is a text'; Policy = @{ name = 'a'; rto = '1h'; targets = 'web' }; Member = 'targets' }
        @{ Case = 'targets that is a number'; Policy = @{ name = 'a'; rto = '1h'; targets = 7 }; Member = 'targets' }
        @{ Case = 'targets that is an object'; Policy = @{ name = 'a'; rto = '1h'; targets = @{ web = 1 } }; Member = 'targets' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-MeasuredModule

    function Get-TargetDocument {
        param([object]$Policies)
        $json = ConvertTo-Json -InputObject @{ spec = @{ backupPolicies = $Policies } } -Depth 12
        ConvertFrom-Json -InputObject $json -NoEnumerate
    }
    function Get-TargetThrown {
        param([Parameter(Mandatory)][scriptblock]$Call)
        try { & $Call } catch { return $_ }
        $null
    }
    function Get-TargetFailure {
        # The ErrorRecord that Get-RecoveryTargets throws for a list of policies (a hashtable or a value for each).
        param([Parameter(Mandatory)][AllowNull()][object]$Policies)
        $document = Get-TargetDocument -Policies $Policies
        Get-TargetThrown -Call { Get-RecoveryTargets -Manifest $document }
    }
}

AfterAll {
    Remove-MeasuredModule -State $script:Import
}

Describe 'Get-RecoveryTargets: InvalidTarget for a value' {
    It 'names the policy by its index and the member, and shows the name and the value only when each is a safe hint: <Case>' -ForEach $script:ValueCase {
        $thrown = Get-TargetFailure -Policies @($Policy)

        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $message = $thrown.Exception.Message
        $message | Should -Match "Backup policy $Index"
        $message | Should -Match "member '$Member'"
        if ($Hint) { $message | Should -BeLike "*$Hint*" } else { $message | Should -Not -BeLike '*(value:*' }
        if ($Name) { $message | Should -BeLike "*$Name*" } else { $message | Should -Not -BeLike '*(name:*' }
        $message | Should -Not -Match 'CANARYWORD'
        $message | Should -Not -Match 'Production'
        $message | Should -Not -Match '3f2504e0'
    }

    It 'counts the policy from 1 and reports the first invalid policy of the document, not a later one' {
        $thrown = Get-TargetFailure -Policies @(@{ name = 'ok'; rto = '1h'; targets = @('a') }, @{ name = 'bad-two'; rto = '1x'; targets = @('b') }, @{ name = 'bad-three'; rto = '2x'; targets = @('c') })
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $thrown.Exception.Message | Should -Match 'Backup policy 2'
        $thrown.Exception.Message | Should -Match 'bad-two'
        $thrown.Exception.Message | Should -Not -Match 'bad-three'
    }

    It 'refuses a value that is not a text and shows no value: <Case>' -ForEach $script:TypeCase {
        $thrown = Get-TargetFailure -Policies @($Policy)
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $thrown.Exception.Message | Should -Match "member '$Member'"
        $thrown.Exception.Message | Should -Not -BeLike '*(value:*'
        $thrown.Exception.Message | Should -Match 'text or null'
    }

    It 'accepts every duration that ConvertTo-RecoveryDuration accepts, in both forms, for rto and rpo' {
        foreach ($text in @('30s', '15m', '1h', '4h', '1d', 'PT15M', 'PT1H', 'P1D', 'PT1H30M', 'P1DT12H', 'PT90S')) {
            $document = Get-TargetDocument -Policies @(@{ name = 'a'; rto = $text; rpo = $text; targets = @('web') })
            $rows = Get-RecoveryTargets -Manifest $document
            $rows[0].rto | Should -BeExactly $text
            $rows[0].rpo | Should -BeExactly $text
        }
    }

    It 'refuses the same texts that ConvertTo-RecoveryDuration refuses' {
        foreach ($text in @('P1M', 'P1Y', 'P1W', '0m', '-5m', 'PT', 'PT1.5H', '05m', '15', 'm', ' 15m', "15m`n", '367d', 'P367D')) {
            { ConvertTo-RecoveryDuration -Value $text } | Should -Throw -ErrorId 'InvalidTarget'
            $thrown = Get-TargetFailure -Policies @(@{ name = 'a'; rto = $text; targets = @('web') })
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget' -Because "the text '$text'"
        }
    }
}

Describe 'Get-RecoveryTargets: InvalidTarget for a target and for a shape' {
    It 'refuses <Case> and never shows the target' -ForEach $script:TargetCase {
        $thrown = Get-TargetFailure -Policies @(@{ name = 'gold-tier'; rto = '1h'; targets = $Targets })

        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $thrown.Exception.Message | Should -Match 'Backup policy 1'
        $thrown.Exception.Message | Should -Match "member 'targets'"
        $thrown.Exception.Message | Should -Match 'item [0-9]+'
        $thrown.Exception.Message | Should -Not -Match 'CANARYWORD'
        $thrown.Exception.Message | Should -Not -Match '3f2504e0'
        $thrown.Exception.Message | Should -Not -Match 'subscriptions'
    }

    It 'names the 1-based position of the bad target in the list' {
        $thrown = Get-TargetFailure -Policies @(@{ name = 'p'; rto = '1h'; targets = @('web', 'db', 'a/b') })
        $thrown.Exception.Message | Should -Match 'item 3'
    }

    It 'accepts a target of exactly 128 characters, which Get-MeasuredRecovery accepts as a label' {
        $label = 'w' * 128
        $rows = Get-RecoveryTargets -Manifest (Get-TargetDocument -Policies @(@{ name = 'p'; rto = '1h'; targets = @($label) }))
        $rows[0].workload | Should -BeExactly $label
        [void](Get-MeasuredRecovery -Results @() -Targets $rows)
    }

    It 'refuses nothing that Get-MeasuredRecovery would then refuse as a workload label' {
        foreach ($label in @('web', 'sql-primary', 'a b', 'Web App', 'x.y', "$([char]0x00FC)n$([char]0x00EF)", 'drill', '0', 'a:b', 'a\b')) {
            $rows = Get-RecoveryTargets -Manifest (Get-TargetDocument -Policies @(@{ name = 'p'; rto = '1h'; targets = @($label) }))
            [void](Get-MeasuredRecovery -Results @() -Targets $rows)
        }
    }

    It 'refuses <Case> with the member named and no content' -ForEach $script:ListCase {
        $thrown = Get-TargetFailure -Policies @($Policy)
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $thrown.Exception.Message | Should -Match "member '$Member'"
        $thrown.Exception.Message | Should -Match 'Backup policy 1'
    }

    It 'refuses a policy that is not an object: <Kind>' -ForEach @(
        @{ Kind = 'a text'; Policies = @('CANARYWORD') }
        @{ Kind = 'a number'; Policies = @(5) }
        @{ Kind = 'a null'; Policies = @($null) }
        @{ Kind = 'a list'; Policies = @(, @(1, 2)) }
    ) {
        $thrown = Get-TargetFailure -Policies $Policies
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $thrown.Exception.Message | Should -Match 'Backup policy 1 is not an object'
        $thrown.Exception.Message | Should -Not -Match 'CANARYWORD'
    }

    It 'refuses a backupPolicies member that is <Kind>' -ForEach @(
        @{ Kind = 'a text'; Value = 'CANARYWORD' }
        @{ Kind = 'a number'; Value = 3 }
        @{ Kind = 'an object'; Value = @{ name = 'CANARYWORD' } }
    ) {
        $document = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject @{ spec = @{ backupPolicies = $Value } } -Depth 6) -NoEnumerate
        $thrown = Get-TargetThrown -Call { Get-RecoveryTargets -Manifest $document }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $thrown.Exception.Message | Should -Match "member 'backupPolicies'"
        $thrown.Exception.Message | Should -Not -Match 'CANARYWORD'
    }

    It 'throws a terminating ErrorRecord whose id is the name, with no target object' {
        $thrown = Get-TargetFailure -Policies @(@{ name = 'a'; rto = '1x'; targets = @('web') })
        $thrown | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
        $thrown.TargetObject | Should -BeNullOrEmpty
        $thrown.CategoryInfo.Category | Should -Be 'InvalidData'
    }
}

Describe 'Get-RecoveryTargets: ManifestFormat' {
    BeforeEach {
        $script:Folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $script:Folder)
    }

    It 'refuses a path that ends in <Extension>, whatever the letter case, even when the file holds JSON, and says that no script reads YAML' -ForEach @(
        @{ Extension = '.yaml' }
        @{ Extension = '.yml' }
        @{ Extension = '.YAML' }
        @{ Extension = '.Yml' }
    ) {
        $path = Join-Path $script:Folder "manifest$Extension"
        [System.IO.File]::WriteAllText($path, '{"spec":{"backupPolicies":[{"name":"a","rto":"1h","targets":["web"]}]}}', [System.Text.UTF8Encoding]::new($false))
        $thrown = Get-TargetThrown -Call { Get-RecoveryTargets -Path $path }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ManifestFormat'
        $thrown.Exception.Message | Should -Match 'YAML'
    }

    It 'refuses a YAML path without reading it: the file does not even have to exist' {
        $thrown = Get-TargetThrown -Call { Get-RecoveryTargets -Path (Join-Path $script:Folder 'missing.yaml') }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ManifestFormat'
        $thrown.Exception.Message | Should -Match 'YAML'
    }

    It 'refuses a file that cannot be read, text that is no JSON, an empty file and a JSON value that is no object: <Case>' -ForEach @(
        @{ Case = 'a file that is not there'; Text = $null; Reason = 'cannot be read' }
        @{ Case = 'text that is no JSON'; Text = 'CANARYWORD: not json {'; Reason = 'not valid JSON' }
        @{ Case = 'an empty file'; Text = ''; Reason = 'not valid JSON' }
        @{ Case = 'a JSON list'; Text = '[{"spec":{}}]'; Reason = 'not a JSON object' }
        @{ Case = 'a JSON text'; Text = '"CANARYWORD"'; Reason = 'not a JSON object' }
        @{ Case = 'a JSON number'; Text = '5'; Reason = 'not a JSON object' }
        @{ Case = 'JSON null'; Text = 'null'; Reason = 'not a JSON object' }
    ) {
        $path = Join-Path $script:Folder 'manifest.json'
        if ($null -ne $Text) { [System.IO.File]::WriteAllText($path, $Text, [System.Text.UTF8Encoding]::new($false)) }
        $thrown = Get-TargetThrown -Call { Get-RecoveryTargets -Path $path }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ManifestFormat'
        $thrown.Exception.Message | Should -Match $Reason
        $thrown.Exception.Message | Should -Not -Match 'CANARYWORD'
        $thrown.Exception.Message | Should -Not -Match ([regex]::Escape($script:Folder))
    }

    It 'refuses a document that is no object: <Case>' -ForEach @(
        @{ Case = 'a text'; Value = 'CANARYWORD' }
        @{ Case = 'a number'; Value = 5 }
        @{ Case = 'a list'; Value = @(, @(1)) }
    ) {
        $thrown = Get-TargetThrown -Call { Get-RecoveryTargets -Manifest $Value }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ManifestFormat'
        $thrown.Exception.Message | Should -Not -Match 'CANARYWORD'
    }

    It 'is a terminating ErrorRecord whose id is the name' {
        $thrown = Get-TargetThrown -Call { Get-RecoveryTargets -Path (Join-Path $script:Folder 'x.yml') }
        $thrown | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $thrown.TargetObject | Should -BeNullOrEmpty
    }

    It 'is one of the closed set of error ids of the module, next to the three of the clocks' {
        $ids = & (Get-Module -Name 'MeasuredRecovery') {
            $parameter = (Get-Command -Name 'Get-RecoveryErrorRecord').Parameters['ErrorId']
            @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } | ForEach-Object { $_.ValidValues })
        }
        @($ids | Sort-Object) | Should -Be @('InvalidEstimate', 'InvalidResult', 'InvalidTarget', 'ManifestFormat', 'TelemetryTooLarge')
    }
}
