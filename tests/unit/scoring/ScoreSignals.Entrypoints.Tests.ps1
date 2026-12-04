#Requires -Version 7.4

# The three entrypoints of the optional signals: src/scripts/dr-pipeline/stage-modules/score/wara-benchmark.ps1, advisor-signal.ps1 and secure-score-signal.ps1. The surface that the orchestrator
# and the stage-module framework kit read (-Context, -Options, -Preflight), the rule for -WhatIf (SupportsShouldProcess, the one suppression of defender-ti.ps1, no ShouldProcess call, the words in the help), the
# plain import of the module, and a run through each script: one result, one row for -Preflight, the same answer with -WhatIf, and the default context of the stage-module framework kit (a plain error from az, which the two Azure
# modules answer with unavailable(engine-error); no path, which the benchmark module answers with unavailable(customer-config)).

BeforeDiscovery {
    $script:Case = @(
        @{ Id = 'wara-benchmark'; Name = 'Invoke-WaraBenchmark'; Azure = $false }
        @{ Id = 'advisor-signal'; Name = 'Invoke-AdvisorSignal'; Azure = $true }
        @{ Id = 'secure-score-signal'; Name = 'Invoke-SecureScoreSignal'; Azure = $true }
    )
    $script:AzureCase = @($script:Case | Where-Object { $_.Azure })
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:RepoRoot = Get-SignalRepoRoot
    $script:ScriptRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score'

    function Invoke-SignalScript {
        # Runs the entrypoint of a module with the context and the options, and any other argument in -Extra (Preflight, WhatIf).
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][pscustomobject]$Context,
            [hashtable]$Option = @{},
            [hashtable]$Extra = @{}
        )

        $argument = @{ Context = $Context; Options = $Option }
        foreach ($key in $Extra.Keys) { $argument[$key] = $Extra[$key] }
        & (Join-Path $script:ScriptRoot "$Id.ps1") @argument
    }

    function Get-SignalScriptOption {
        # The options that make a run of a module give a result: the benchmark module needs the path of a file, the two Azure modules need nothing.
        [CmdletBinding()]
        [OutputType([hashtable])]
        param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Folder)

        if ($Id -ceq 'wara-benchmark') { return @{ resultPath = (New-SignalBenchmarkFile -Folder $Folder -Name 'benchmark.json') } }
        @{}
    }

    function Add-SignalScriptRoute {
        [CmdletBinding()]
        param([Parameter(Mandatory)][hashtable]$Fake, [Parameter(Mandatory)][string]$Id)

        if ($Id -ceq 'advisor-signal') {
            Add-SignalRoute -Fake $Fake -Path '/providers/Microsoft\.Advisor/recommendations$' -Parameter @{ '$filter' = 'HighAvailability' } -Json (Get-SignalFixtureText -Name 'advisor-page1.json')
            Add-SignalRoute -Fake $Fake -Path '/providers/Microsoft\.Advisor/recommendations$' -Parameter @{ '$skiptoken' = '^res-90$' } -Json (Get-SignalFixtureText -Name 'advisor-page2.json')
        }
        elseif ($Id -ceq 'secure-score-signal') {
            Add-SignalRoute -Fake $Fake -Path '/providers/Microsoft\.Security/secureScores$' -Json (Get-SignalFixtureText -Name 'securescore-list.json')
        }
    }

    function Get-SignalScriptTree {
        [CmdletBinding()]
        [OutputType([System.Management.Automation.Language.ScriptBlockAst])]
        param([Parameter(Mandatory)][string]$Id)

        $problem = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:ScriptRoot "$Id.ps1"), [ref]$null, [ref]$problem)
        @($problem) | Should -HaveCount 0
        $tree
    }
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'the entrypoints of the optional signals: the surface that the orchestrator and the stage-module framework kit read' {

    It '<Id> has -Context (mandatory, a custom object), -Options (a hash table, optional) and -Preflight (a switch), and no other parameter of its own' -ForEach $script:Case {
        $command = Get-Command -Name (Join-Path $script:ScriptRoot "$Id.ps1") -ErrorAction Stop
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        $own = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common })
        ($own | Sort-Object) | Should -Be @('Context', 'Options', 'Preflight')
        $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
        $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
        $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
        $mandatory = @($command.Parameters.Keys | Where-Object { $_ -cnotin $common -and @($command.Parameters[$_].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 })
        $mandatory | Should -Be @('Context')
        $optionParameter = @((Get-SignalScriptTree -Id $Id).ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Options' })
        $optionParameter | Should -HaveCount 1
        $optionParameter[0].DefaultValue.Extent.Text | Should -BeExactly '@{}' -Because 'a caller that gives no options hands the library an empty hash table and never a null'
    }

    It '<Id> declares SupportsShouldProcess, carries the one PSShouldProcess suppression of defender-ti.ps1 and makes no ShouldProcess call' -ForEach $script:Case {
        $tree = Get-SignalScriptTree -Id $Id
        $attribute = @($tree.ParamBlock.Attributes)
        $binding = @($attribute | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
        $binding | Should -HaveCount 1
        @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -ceq 'SupportsShouldProcess' }) | Should -HaveCount 1
        $suppress = @($attribute | Where-Object { $_.TypeName.Name -ceq 'Diagnostics.CodeAnalysis.SuppressMessageAttribute' })
        $suppress | Should -HaveCount 1
        $suppress[0].PositionalArguments[0].Value | Should -BeExactly 'PSShouldProcess'
        @($attribute) | Should -HaveCount 2
        $call = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -match '^Should(Process|Continue)$' }, $true))
        $call | Should -HaveCount 0
        $variable = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -cmatch '^(WhatIf|Confirm)(Preference)?$' }, $true))
        $variable | Should -HaveCount 0 -Because 'the script does not look at -WhatIf or -Confirm'
    }

    It '<Id> says in its help that -WhatIf is not looked at, and that it makes no ShouldProcess call' -ForEach $script:Case {
        $help = (Get-SignalScriptTree -Id $Id).GetHelpContent()
        $description = ($help.Description -replace '\s+', ' ')
        $description | Should -BeLikeExactly '*-WhatIf*the common parameter is accepted and this script does not look at it*'
        $description | Should -BeLikeExactly '*makes no ShouldProcess call*'
        $help.Synopsis | Should -BeLikeExactly "*$Id*"
        @($help.Parameters.Keys | Sort-Object) | Should -Be @('CONTEXT', 'OPTIONS', 'PREFLIGHT')
    }

    It '<Id> holds no logic: it sets strict mode, finds the library folder from its own folder, imports the module plainly and calls its function' -ForEach $script:Case {
        $tree = Get-SignalScriptTree -Id $Id
        $command = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $called = @($command | ForEach-Object { $_.GetCommandName() })
        ($called | Sort-Object -Unique) | Should -Be (@('Import-Module', $Name, 'Join-Path', 'Set-StrictMode', 'Split-Path') | Sort-Object)
        $parameter = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandParameterAst] }, $true) | ForEach-Object { $_.ParameterName })
        $parameter | Should -Not -Contain 'Force' -Because 'a plain import keeps the mock of a test and the module that the orchestrator holds'
        @($command | Where-Object { $_.GetCommandName() -ceq 'Import-Module' }) | Should -HaveCount 1
        @($command | Where-Object { $_.GetCommandName() -ceq $Name }) | Should -HaveCount 1
        $import = @($command | Where-Object { $_.GetCommandName() -ceq 'Import-Module' })[0]
        $import.Extent.Text | Should -BeLike "*'ScoreSignals.psm1'*"
    }

    It 'has a module that exports exactly the three functions, one for each script' {
        $exported = @((Get-Module -Name 'ScoreSignals').ExportedFunctions.Keys | Sort-Object)
        $exported | Should -Be @('Invoke-AdvisorSignal', 'Invoke-SecureScoreSignal', 'Invoke-WaraBenchmark')
        @((Get-Module -Name 'ScoreSignals').ExportedCmdlets.Keys) | Should -HaveCount 0
        @((Get-Module -Name 'ScoreSignals').ExportedVariables.Keys) | Should -HaveCount 0
    }
}

Describe 'the entrypoints of the optional signals: a run through the script' {

    BeforeEach {
        $script:Fake = New-SignalFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        $script:Folder = Join-Path $TestDrive ('files-' + [guid]::NewGuid().ToString('N'))
        # The mock reads $Fake and not $script:Fake: with an entrypoint script on the call stack, $script: in the body of a mock is the script scope of that script, and the plain name is found in the test file.
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { Set-StrictMode -Off; Invoke-SignalFakeRest -Fake $Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { [datetimeoffset]::new(2026, 11, 12, 5, 0, 0, [timespan]::Zero) }
    }

    It '<Id> returns exactly one result of its module in the stage score, valid under the stage-result contract, and reads through the module that is loaded' -ForEach $script:Case {
        Add-SignalScriptRoute -Fake $script:Fake -Id $Id
        $option = Get-SignalScriptOption -Id $Id -Folder $script:Folder
        $before = [System.Runtime.CompilerServices.RuntimeHelpers]::GetHashCode((Get-Module -Name ScoreSignals))
        $output = @(Invoke-SignalScript -Id $Id -Context (New-SignalContext -ArtifactsDir $script:Directory) -Option $option)
        $output | Should -HaveCount 1
        $output[0].module.id | Should -BeExactly $Id
        $output[0].stage | Should -BeExactly 'score'
        (Test-StageModuleResult -Result $output[0]).Valid | Should -BeTrue
        if ($Azure) { $script:Fake.Calls.Count | Should -BeGreaterThan 0 -Because 'the mock of the module scope answered, so the script imported the loaded module and did not reload it' }
        else { $script:Fake.Calls | Should -HaveCount 0 }
        [System.Runtime.CompilerServices.RuntimeHelpers]::GetHashCode((Get-Module -Name ScoreSignals)) | Should -Be $before
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
    }

    It '<Id> with -Preflight answers its one row, makes no call and writes nothing' -ForEach $script:Case {
        Add-SignalScriptRoute -Fake $script:Fake -Id $Id
        $option = Get-SignalScriptOption -Id $Id -Folder $script:Folder
        $row = @(Invoke-SignalScript -Id $Id -Context (New-SignalContext -ArtifactsDir $script:Directory) -Option $option -Extra @{ Preflight = $true })
        $row | Should -HaveCount 1
        $row[0].id | Should -BeExactly 'customer-config'
        $row[0].kind | Should -BeExactly 'customer-config'
        $row[0].ok | Should -BeTrue
        @($row[0].PSObject.Properties.Name) | Should -Not -Contain 'remediation'
        $script:Fake.Calls | Should -HaveCount 0
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
    }

    It '<Id> answers -Preflight with ok false and a remediation for an option that cannot be used, and the run with unavailable(customer-config)' -ForEach $script:Case {
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $option = Get-SignalScriptOption -Id $Id -Folder $script:Folder
        $option['timeoutMinutes'] = 241
        $row = @(Invoke-SignalScript -Id $Id -Context $context -Option $option -Extra @{ Preflight = $true })
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -BeExactly 'The option timeoutMinutes cannot be used.'
        $row[0].remediation.Length | Should -BeGreaterThan 10
        $result = @(Invoke-SignalScript -Id $Id -Context $context -Option $option)
        $result | Should -HaveCount 1
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'customer-config'
        $script:Fake.Calls | Should -HaveCount 0
    }

    It 'wara-benchmark answers -Preflight with ok false, naming resultPath, when it is given no path, and the run with unavailable(customer-config)' {
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $row = @(Invoke-SignalScript -Id 'wara-benchmark' -Context $context -Extra @{ Preflight = $true })
        $row | Should -HaveCount 1
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -BeExactly 'The option resultPath is not given.'
        $result = @(Invoke-SignalScript -Id 'wara-benchmark' -Context $context)
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'customer-config'
    }

    It '<Id> run with -WhatIf gives the same result and the same calls as without it (-WhatIf is not looked at)' -ForEach $script:Case {
        Add-SignalScriptRoute -Fake $script:Fake -Id $Id
        $option = Get-SignalScriptOption -Id $Id -Folder $script:Folder
        $plain = @(Invoke-SignalScript -Id $Id -Context (New-SignalContext -ArtifactsDir $script:Directory) -Option $option)
        $plainCalls = @($script:Fake.Calls | ForEach-Object { $_.Uri })
        $script:Fake = New-SignalFake
        Add-SignalScriptRoute -Fake $script:Fake -Id $Id
        $whatIf = @(Invoke-SignalScript -Id $Id -Context (New-SignalContext -ArtifactsDir $script:Directory) -Option $option -Extra @{ WhatIf = $true })
        $whatIf | Should -HaveCount 1
        (ConvertTo-Json -InputObject $whatIf[0] -Depth 30 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $plain[0] -Depth 30 -Compress)
        @($script:Fake.Calls | ForEach-Object { $_.Uri }) | Should -Be $plainCalls
    }

    It '<Id> loads ScoreSignals.psm1 by itself in a clean process and answers -Preflight there' -ForEach $script:Case {
        $path = (Join-Path $script:ScriptRoot "$Id.ps1").Replace("'", "''")
        $options = if ($Azure) { '@{}' } else { "@{ resultPath = 'benchmark.json' }" }
        $command = "`$row = & '$path' -Context ([pscustomobject]@{}) -Options $options -Preflight; `$row | ConvertTo-Json -Compress"
        $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $command)
        $LASTEXITCODE | Should -Be 0
        $row = ConvertFrom-Json -InputObject ($output | Select-Object -Last 1)
        $row.id | Should -BeExactly 'customer-config'
        $row.ok | Should -BeTrue
    }
}

Describe 'the entrypoints of the optional signals: the default context of the stage-module framework kit (a plain error from az, no path)' {

    BeforeEach {
        $script:Stand = $null
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { [datetimeoffset]::new(2026, 11, 12, 5, 0, 0, [timespan]::Zero) }
    }

    AfterEach {
        if ($null -ne $script:Stand) { Disable-SignalAzStandIn -State $script:Stand }
        $script:Stand = $null
    }

    It '<Id> answers unavailable(engine-error) with no finding when az throws a plain error, as the stand-in of the stage-module framework kit does, and the result is valid' -ForEach $script:AzureCase {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Plain = $true })
        $output = @(Invoke-SignalScript -Id $Id -Context (New-SignalContext -ArtifactsDir $script:Directory) -Option @{ timeoutMinutes = 15 })
        $output | Should -HaveCount 1
        (Test-StageModuleResult -Result $output[0]).Valid | Should -BeTrue
        $output[0].coverage.state | Should -BeExactly 'unavailable'
        $output[0].coverage.reason | Should -BeExactly 'engine-error'
        @($output[0].findings) | Should -HaveCount 0
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 1
        @(Get-SignalCallProblem -Call $calls) | Should -HaveCount 0
    }

    It '<Id> makes no call to az and answers unavailable(timeout) when the deadline of the context has passed' -ForEach $script:AzureCase {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Plain = $true })
        $late = New-SignalContext -ArtifactsDir $script:Directory -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))
        $output = @(Invoke-SignalScript -Id $Id -Context $late)
        $output | Should -HaveCount 1
        (Test-StageModuleResult -Result $output[0]).Valid | Should -BeTrue
        $output[0].coverage.state | Should -BeExactly 'unavailable'
        $output[0].coverage.reason | Should -BeExactly 'timeout'
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 0
    }

    It 'wara-benchmark answers unavailable(customer-config) with no finding when it is given no path, with a deadline that has passed as well, and calls nothing' {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Plain = $true })
        foreach ($deadline in @($null, [datetime]::UtcNow.AddSeconds(-1))) {
            $output = @(Invoke-SignalScript -Id 'wara-benchmark' -Context (New-SignalContext -ArtifactsDir $script:Directory -DeadlineUtc $deadline) -Option @{ timeoutMinutes = 15 })
            $output | Should -HaveCount 1
            (Test-StageModuleResult -Result $output[0]).Valid | Should -BeTrue
            $output[0].coverage.state | Should -BeExactly 'unavailable'
            $output[0].coverage.reason | Should -BeExactly 'customer-config'
            @($output[0].findings) | Should -HaveCount 0
        }
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 0
    }
}
