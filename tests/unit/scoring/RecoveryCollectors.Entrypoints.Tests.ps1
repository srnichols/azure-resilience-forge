#Requires -Version 7.4

# The two entrypoints of the platform collectors: src/scripts/dr-pipeline/stage-modules/score/rto-collector.ps1 and rpo-collector.ps1. The surface that the orchestrator and the stage-module framework kit read
# (-Context, -Options, -Preflight), the rule for -WhatIf (SupportsShouldProcess, the one suppression of defender-ti.ps1, no ShouldProcess call, the words in the help), the plain import of
# the module, and a run through each script: one result, one row for -Preflight, the same answer with -WhatIf, and the default context of the stage-module framework kit (no call, unavailable(job-not-found)).

BeforeDiscovery {
    $script:Case = @(
        @{ Id = 'rto-collector'; Collector = 'Invoke-RtoCollector'; Evidence = 'rto-collector.evidence.json' }
        @{ Id = 'rpo-collector'; Collector = 'Invoke-RpoCollector'; Evidence = 'rpo-collector.evidence.json' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'RecoveryCollectorsTestSupport.ps1')
    $script:Import = Import-CollectorModule -Orchestrator
    $script:RepoRoot = Get-CollectorRepoRoot
    $script:ScriptRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score'
    $script:ModulePath = Get-CollectorLibPath -Name $script:CollectorModuleName
    $script:RsVault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate

    function Invoke-CollectorScript {
        # Runs the entrypoint of a module with the context and the options, and any other argument in -Extra (Preflight, WhatIf).
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$Id,
            [Parameter(Mandatory)][pscustomobject]$Context,
            [hashtable]$Option = @{},
            [hashtable]$Extra = @{}
        )

        $argument = @{ Context = $Context; Options = $Option }
        foreach ($name in $Extra.Keys) { $argument[$name] = $Extra[$name] }
        & (Join-Path $script:ScriptRoot "$Id.ps1") @argument
    }

    function Add-CollectorPlatformRoute {
        [CmdletBinding()]
        param()

        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
    }

    function Get-CollectorKitContext {
        # The Restore member of the default context of the stage-module framework kit (StageModuleContract.Tests.ps1): a provider named by a text, three restored refs with no vault, no recovery point and no timing.
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param([Parameter(Mandatory)][string]$ArtifactsDir, [Nullable[datetime]]$DeadlineUtc = $null)

        $base = "/subscriptions/$script:CollectorSubscription/resourceGroups/rg-twin/providers"
        $restore = [pscustomobject]@{
            Provider     = 'contract'
            RestoredRefs = @(
                [pscustomobject]@{ kind = 'blob-container'; shape = 'files'; resourceId = "$base/Microsoft.Storage/storageAccounts/stacct/blobServices/default/containers/c" }
                [pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = "$base/Microsoft.Compute/virtualMachines/vm1" }
                [pscustomobject]@{ kind = 'sql-database'; shape = 'database'; resourceId = "$base/Microsoft.Sql/servers/sql1/databases/db1" }
            )
        }
        New-CollectorContext -Restore $restore -DeadlineUtc $DeadlineUtc -ArtifactsDir $ArtifactsDir
    }

    function Get-CollectorScriptTree {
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
    Remove-CollectorModule -State $script:Import
}

Describe 'the entrypoints of the platform collectors: the surface that the orchestrator and the stage-module framework kit read' {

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
    }

    It '<Id> declares SupportsShouldProcess, carries the one PSShouldProcess suppression of defender-ti.ps1 and makes no ShouldProcess call' -ForEach $script:Case {
        $tree = Get-CollectorScriptTree -Id $Id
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
        $help = (Get-CollectorScriptTree -Id $Id).GetHelpContent()
        $description = ($help.Description -replace '\s+', ' ')
        $description | Should -BeLikeExactly '*-WhatIf*the common parameter is accepted and this script does not look at it*'
        $description | Should -BeLikeExactly '*makes no ShouldProcess call*'
        $help.Synopsis | Should -BeLikeExactly "*$Id*"
        @($help.Parameters.Keys | Sort-Object) | Should -Be @('CONTEXT', 'OPTIONS', 'PREFLIGHT')
    }

    It '<Id> holds no logic: it sets strict mode, finds the library folder from its own folder, imports the module plainly and calls its function' -ForEach $script:Case {
        $tree = Get-CollectorScriptTree -Id $Id
        $command = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $name = @($command | ForEach-Object { $_.GetCommandName() })
        ($name | Sort-Object -Unique) | Should -Be (@('Import-Module', $Collector, 'Join-Path', 'Set-StrictMode', 'Split-Path') | Sort-Object)
        $parameter = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandParameterAst] }, $true) | ForEach-Object { $_.ParameterName })
        $parameter | Should -Not -Contain 'Force' -Because 'a plain import keeps the mock of a test and the module that the orchestrator holds'
        @($command | Where-Object { $_.GetCommandName() -ceq 'Import-Module' }) | Should -HaveCount 1
        @($command | Where-Object { $_.GetCommandName() -ceq $Collector }) | Should -HaveCount 1
    }

    It 'keeps the module, both scripts and both descriptors to ASCII text (the analyzer rule of the source files)' {
        $path = @($script:ModulePath)
        foreach ($id in @('rto-collector', 'rpo-collector')) {
            $path += Join-Path $script:ScriptRoot "$id.ps1"
            $path += Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' "$id.json"
        }
        foreach ($file in $path) {
            $above = 0
            foreach ($byte in [System.IO.File]::ReadAllBytes($file)) { if ($byte -gt 127) { $above++ } }
            $above | Should -Be 0 -Because $file
        }
    }
}

Describe 'the entrypoints of the platform collectors: a run through the script' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        # The mock reads $Fake and not $script:Fake: with an entrypoint script on the call stack, $script: in the body of a mock is the script scope of that script, and the plain name is found in the test file.
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It '<Id> returns exactly one result of its module in the stage score, valid under the stage-result contract, and reads through the module that is loaded' -ForEach $script:Case {
        Add-CollectorPlatformRoute
        $before = [System.Runtime.CompilerServices.RuntimeHelpers]::GetHashCode((Get-Module -Name RecoveryCollectors))
        $output = @(Invoke-CollectorScript -Id $Id -Context (Get-CollectorRunContext -ArtifactsDir $script:Directory))
        $output | Should -HaveCount 1
        $output[0].module.id | Should -BeExactly $Id
        $output[0].stage | Should -BeExactly 'score'
        (Test-StageModuleResult -Result $output[0]).Valid | Should -BeTrue
        $script:Fake.Calls.Count | Should -BeGreaterThan 0 -Because 'the mock of the module scope answered, so the script imported the loaded module and did not reload it'
        [System.Runtime.CompilerServices.RuntimeHelpers]::GetHashCode((Get-Module -Name RecoveryCollectors)) | Should -Be $before
        Test-Path -LiteralPath (Join-Path $script:Directory $Evidence) -PathType Leaf | Should -BeTrue
    }

    It '<Id> with -Preflight answers its one row, makes no call and writes nothing' -ForEach $script:Case {
        Add-CollectorPlatformRoute
        $row = @(Invoke-CollectorScript -Id $Id -Context (Get-CollectorRunContext -ArtifactsDir $script:Directory) -Extra @{ Preflight = $true })
        $row | Should -HaveCount 1
        $row[0].id | Should -BeExactly 'customer-config'
        $row[0].kind | Should -BeExactly 'customer-config'
        $row[0].ok | Should -BeTrue
        @($row[0].PSObject.Properties.Name) | Should -Not -Contain 'remediation'
        $script:Fake.Calls | Should -HaveCount 0
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
    }

    It '<Id> answers -Preflight with ok false and a remediation for an option that cannot be used, and the run with unavailable(customer-config)' -ForEach $script:Case {
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        $row = @(Invoke-CollectorScript -Id $Id -Context $context -Option @{ timeoutMinutes = 241 } -Extra @{ Preflight = $true })
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -BeExactly 'The option timeoutMinutes cannot be used.'
        $row[0].remediation.Length | Should -BeGreaterThan 10
        $result = @(Invoke-CollectorScript -Id $Id -Context $context -Option @{ timeoutMinutes = 241 })
        $result | Should -HaveCount 1
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'customer-config'
        $script:Fake.Calls | Should -HaveCount 0
    }

    It '<Id> run with -WhatIf gives the same result, the same calls and the same evidence file as without it (-WhatIf is not looked at)' -ForEach $script:Case {
        Add-CollectorPlatformRoute
        $plain = @(Invoke-CollectorScript -Id $Id -Context (Get-CollectorRunContext -ArtifactsDir $script:Directory))
        $plainCalls = @($script:Fake.Calls | ForEach-Object { $_.Uri })
        $plainEvidence = [System.IO.File]::ReadAllText((Join-Path $script:Directory $Evidence))
        $script:Fake = New-CollectorFake
        Add-CollectorPlatformRoute
        $script:Directory = Join-Path $TestDrive ('whatif-' + [guid]::NewGuid().ToString('N'))
        $whatIf = @(Invoke-CollectorScript -Id $Id -Context (Get-CollectorRunContext -ArtifactsDir $script:Directory) -Extra @{ WhatIf = $true })
        $whatIf | Should -HaveCount 1
        (ConvertTo-Json -InputObject $whatIf[0] -Depth 30 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $plain[0] -Depth 30 -Compress)
        @($script:Fake.Calls | ForEach-Object { $_.Uri }) | Should -Be $plainCalls
        [System.IO.File]::ReadAllText((Join-Path $script:Directory $Evidence)) | Should -BeExactly $plainEvidence
    }

    It '<Id> given the default context of the stage-module framework kit makes no call and says unavailable(job-not-found), with a deadline that has passed as well' -ForEach $script:Case {
        Add-CollectorPlatformRoute
        foreach ($deadline in @($null, [datetime]::UtcNow.AddSeconds(-1))) {
            $result = @(Invoke-CollectorScript -Id $Id -Context (Get-CollectorKitContext -ArtifactsDir $script:Directory -DeadlineUtc $deadline) -Option @{ lookbackMinutes = 480; timeoutMinutes = 15 })
            $result | Should -HaveCount 1
            $result[0].coverage.state | Should -BeExactly 'unavailable'
            $result[0].coverage.reason | Should -BeExactly 'job-not-found'
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        }
        $script:Fake.Calls | Should -HaveCount 0
    }

    It '<Id> loads RecoveryCollectors.psm1 by itself in a clean process and answers -Preflight there' -ForEach $script:Case {
        $path = (Join-Path $script:ScriptRoot "$Id.ps1").Replace("'", "''")
        $command = "`$row = & '$path' -Context ([pscustomobject]@{}) -Options @{} -Preflight; `$row | ConvertTo-Json -Compress"
        $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $command)
        $LASTEXITCODE | Should -Be 0
        $row = ConvertFrom-Json -InputObject ($output | Select-Object -Last 1)
        $row.id | Should -BeExactly 'customer-config'
        $row.ok | Should -BeTrue
    }
}
