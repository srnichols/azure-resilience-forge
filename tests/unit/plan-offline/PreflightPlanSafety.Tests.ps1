#Requires -Version 7.4
#Requires -Modules Pester

Describe 'preflight plan safety: the parser keeps the action surface explicit' {
    BeforeAll {
        $script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:PipelineRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline'
        $script:WrapperName = 'Invoke-(ScanAzRest|AzureBackupRest|RestDoor|TwinResourceRest|AsrRest|RestoreAzRest)'
        $script:ParseErrors = [System.Collections.Generic.List[object]]::new()
        $script:AstByFile = @{}

        function Get-PipelinePath {
            param([Parameter(Mandatory)][string]$Relative)

            $path = $script:PipelineRoot
            foreach ($part in @($Relative -split '[\\/]')) {
                $path = Join-Path $path $part
            }
            $path
        }

        function Get-CommandMethod {
            param([Parameter(Mandatory)][System.Management.Automation.Language.CommandAst]$Command)

            $elements = $Command.CommandElements
            for ($index = 1; $index -lt $elements.Count; $index++) {
                $element = $elements[$index]
                if ($element -isnot [System.Management.Automation.Language.CommandParameterAst] -or $element.ParameterName -notmatch '^(Method|HttpMethod|Verb)$') { continue }
                $argument = if ($null -ne $element.Argument) {
                    $element.Argument
                }
                elseif ($index + 1 -lt $elements.Count) {
                    $elements[$index + 1]
                }
                else {
                    $null
                }
                if ($argument -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return $argument.Value }
                if ($null -ne $argument) { return $argument.Extent.Text.Trim("'`"") }
                return $null
            }
            $null
        }

        function Get-CommandOwner {
            param([Parameter(Mandatory)][System.Management.Automation.Language.CommandAst]$Command)

            $parent = $Command.Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $parent = $parent.Parent
            }
            if ($null -eq $parent) { return '<script>' }
            $parent.Name
        }

        $script:DirectAz = [System.Collections.Generic.List[object]]::new()
        $script:DirectNetwork = [System.Collections.Generic.List[object]]::new()
        $script:NonGetDoor = [System.Collections.Generic.List[object]]::new()
        $script:UnresolvedDoor = [System.Collections.Generic.List[object]]::new()
        $files = @(Get-ChildItem -LiteralPath $script:PipelineRoot -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1' })
        foreach ($file in $files) {
            $token = $null
            $parseError = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$token, [ref]$parseError)
            if (@($parseError).Count -gt 0) {
                $script:ParseErrors.Add([pscustomobject]@{ File = $file.FullName; Error = @($parseError) })
                continue
            }
            $script:AstByFile[$file.FullName] = $ast
            foreach ($command in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = [string]$command.GetCommandName()
                $relative = $file.FullName.Substring($script:PipelineRoot.Length + 1).Replace('\', '/')
                $owner = Get-CommandOwner -Command $command
                if ($name -imatch '^az(\.cmd|\.exe)?$') {
                    $script:DirectAz.Add([pscustomobject]@{ File = $relative; Owner = $owner; Line = $command.Extent.StartLineNumber; Text = $command.Extent.Text })
                }
                if ($name -imatch '^(Invoke-RestMethod|Invoke-WebRequest|Start-Process)$') {
                    $script:DirectNetwork.Add([pscustomobject]@{ File = $relative; Owner = $owner; Line = $command.Extent.StartLineNumber; Callee = $name })
                }
                if ($name -imatch "^$($script:WrapperName)$") {
                    $method = Get-CommandMethod -Command $command
                    if ($null -ne $method -and $method -cnotin @('GET')) {
                        $script:NonGetDoor.Add([pscustomobject]@{ File = $relative; Owner = $owner; Line = $command.Extent.StartLineNumber; Callee = $name; Method = $method })
                    }
                    elseif ($null -eq $method) {
                        $splats = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted })
                        if ($splats.Count -gt 0) {
                            $script:UnresolvedDoor.Add([pscustomobject]@{ File = $relative; Owner = $owner; Line = $command.Extent.StartLineNumber; Callee = $name; Splat = ($splats.VariablePath.UserPath -join ',') })
                        }
                    }
                }
            }
        }
    }

    It 'parses every pipeline PowerShell file' {
        $script:ParseErrors | Should -HaveCount 0
    }

    It 'pins the direct az call inventory, which the safety review has to inspect explicitly' {
        $script:DirectAz | Should -HaveCount 9 -Because 'a new direct az call in the pipeline must get an explicit preflight-safety review'
        @($script:DirectAz | Where-Object { $_.File -ceq 'lib/ConnectInstall.psm1' -and $_.Owner -ceq 'Get-ConnectSignedInSubscription' }) | Should -HaveCount 1
        @($script:DirectAz | Where-Object { $_.File -ceq 'lib/ConnectPackage.psm1' -and $_.Owner -ceq 'Get-ConnectPackageSubscription' }) | Should -HaveCount 1
    }

    It 'pins the explicit non-GET door call inventory, including variable methods and the wrappers they call' {
        $script:NonGetDoor | Should -HaveCount 50 -Because 'a new PUT, POST, PATCH, DELETE, or variable method must get an explicit preflight-safety review'
        @($script:NonGetDoor | Where-Object { $_.File -ceq 'stage-modules/restore/azure-backup-blob.ps1' -and $_.Owner -ceq 'Get-OperationalRange' -and $_.Method -ceq 'POST' }) | Should -HaveCount 1
        @($script:NonGetDoor | Where-Object { $_.File -ceq 'lib/MarsRestore.psm1' -and $_.Owner -ceq 'Invoke-ConnectHostScript' -and $_.Callee -ceq 'Invoke-ScanAzRest' -and $_.Method -ceq 'POST' }) | Should -HaveCount 1
        @($script:NonGetDoor | Where-Object { $_.File -ceq 'stage-modules/restore/mars-restore.ps1' -and $_.Owner -ceq '<script>' -and $_.Callee -ceq 'Invoke-ScanAzRest' -and $_.Method -ceq 'PUT' }) | Should -HaveCount 1
    }

    It 'pins every splatted wrapper call because its action cannot be read from the call site' {
        $script:UnresolvedDoor | Should -HaveCount 15 -Because 'a new splatted wrapper call needs a review of its assigned action table'
        @($script:UnresolvedDoor | Where-Object { $_.File -ceq 'lib/ConnectInstall.psm1' -and $_.Owner -ceq 'Invoke-ConnectRest' -and $_.Callee -ceq 'Invoke-ScanAzRest' -and $_.Splat -ceq 'arguments' }) | Should -HaveCount 1
        @($script:UnresolvedDoor | Where-Object { $_.File -ceq 'lib/IngestPath.psm1' -and $_.Owner -ceq 'Invoke-IngestGet' -and $_.Callee -ceq 'Invoke-ScanAzRest' -and $_.Splat -ceq 'arguments' }) | Should -HaveCount 1
        @($script:UnresolvedDoor | Where-Object { $_.File -ceq 'lib/ConnectPackage.psm1' -and $_.Owner -ceq 'Invoke-ConnectPackageRest' -and $_.Callee -ceq 'Invoke-ScanAzRest' -and $_.Splat -ceq 'arguments' }) | Should -HaveCount 1
    }

    It 'pins direct HTTP and process commands that can bypass the Azure wrapper' {
        $script:DirectNetwork | Should -HaveCount 3 -Because 'a new direct network or process command must be reviewed for plan-preflight reachability'
        @($script:DirectNetwork | Where-Object { $_.File -ceq 'lib/MarsHostRestore.ps1' -and $_.Owner -ceq 'Get-ConnectPassphrase' -and $_.Callee -ceq 'Invoke-RestMethod' }) | Should -HaveCount 2
    }

    It 'marks a plan preflight as plan and leaves real orchestrator contexts unmarked' {
        foreach ($item in @(
                @{ File = 'Get-StagePlan.ps1'; Plan = $true }
                @{ File = 'Get-ScanPlan.ps1'; Plan = $true }
                @{ File = 'lib/StageOrchestrator.psm1'; Plan = $false }
                @{ File = 'lib/ScanOrchestrator.psm1'; Plan = $false }
            )) {
            $path = Get-PipelinePath -Relative $item.File
            $text = [System.IO.File]::ReadAllText($path)
            if ($item.Plan) {
                $text | Should -Match 'New-PlanPreflightContext' -Because "$($item.File) must label the preflight as a plan"
            }
            else {
                $text | Should -Not -Match 'PreflightMode' -Because "$($item.File) must keep the established run-context shape"
            }
        }
    }

    It 'checks the plan read policy before the first body file can be written' {
        $path = Get-PipelinePath -Relative 'lib/ScanEngine.Common.psm1'
        $ast = $script:AstByFile[$path]
        $wrapper = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-ScanAzRest'
            }, $true))
        $wrapper | Should -HaveCount 1
        $policyCall = @($wrapper[0].FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Test-ScanAzPlanContext'
            }, $true))
        $tempFileCall = @($wrapper[0].FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Write-ScanAzTempFile'
            }, $true))
        $policyCall | Should -HaveCount 1
        $tempFileCall | Should -HaveCount 3
        $policyCall[0].Extent.StartOffset | Should -BeLessThan $tempFileCall[0].Extent.StartOffset -Because 'the plan policy refuses a request before a body file is made'
        $text = [System.IO.File]::ReadAllText($path)
        $text | Should -Match ([regex]::Escape('Microsoft\.ResourceGraph/resources'))
        $text | Should -Match ([regex]::Escape('api\.loganalytics\.io'))
        $text | Should -Match '/findRestorableTimeRanges'
    }
}
