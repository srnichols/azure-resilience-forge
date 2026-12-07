#Requires -Version 7.4
#Requires -Modules Pester

# The hybrid-connect cleanup coherence suite checks what the group deletes and who may.
#   - Handlers: every cleanup kind that a provider of the group creates has exactly one handler file, Remove-<Kind>Resource and Test-<Kind>Provenance, functions only and no DELETE of
#     its own; no group handler lacks a kind and none belongs to a core kind.
#   - Providers call Invoke-RestoreCleanup only in the finally block of a try and only when the call did not complete.
#   - Deletion verbs exist only at the closed table of sites; a recursive deletion is never one.
# Each rule is a function of Coherence.Support.ps1 and the second half of each Describe proves that it refuses made-up bad input. The worlds that run a provider through the real executor
# and handler (an Azure VM host completed, a failure after the container was created, an operator first and second call) are in Coherence.Worlds.Tests.ps1, which builds a fake az with a staging
# container that has a state; the refs, the finding host-staging and the DELETE calls of those worlds are judged by Get-CoherenceWorldProblem. Nothing here reaches Azure.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    . (Join-Path $PSScriptRoot 'Coherence.Support.ps1')
    # What the file loads is put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    $script:StageDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules'
    $script:CleanupDir = Join-Path $script:StageDir 'restore' 'cleanup'
    $script:CoreKind = @('private-dns-zone', 'private-endpoint', 'role-assignment', 'storage-account')
    $script:SourceFile = @(Get-CoherenceGroupFile -RepoRoot $script:RepoRoot | Where-Object { [System.IO.Path]::GetRelativePath($script:RepoRoot, $_).Replace('\', '/') -match '^src/scripts/.*\.(ps1|psm1)\z' })
    $script:Site = @(
        [pscustomobject]@{ File = 'src/scripts/dr-pipeline/lib/MarsHostRestore.ps1'; Function = 'Remove-ConnectStaging' }
        [pscustomobject]@{ File = 'src/scripts/dr-pipeline/lib/ConnectInstall.psm1'; Function = 'Invoke-ConnectStepMarsRegister' }
        [pscustomobject]@{ File = 'src/scripts/dr-pipeline/lib/ConnectInstall.psm1'; Function = 'Invoke-ConnectKeyVaultSecretPut' }
        [pscustomobject]@{ File = 'src/scripts/dr-pipeline/lib/ConnectPackage.psm1'; Function = 'Remove-ConnectBuildLeftover' }
        [pscustomobject]@{ File = 'src/scripts/dr-pipeline/lib/ConnectPackage.psm1'; Function = 'Clear-ConnectEphemeralCertificate' }
    )

    function Get-Relative {
        param([Parameter(Mandatory)][string]$Path)
        [System.IO.Path]::GetRelativePath($script:RepoRoot, $Path).Replace('\', '/')
    }
}

AfterAll {
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'handlers: one handler file for each kind that the group creates, none for a core kind' {

    It 'creates the kind connect-staging-container and no other' {
        $kind = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($name in @('mars-restore.ps1', 'mabs-restore.ps1')) {
            $found = Get-CoherenceCleanupKind -Text ([System.IO.File]::ReadAllText((Join-Path $script:StageDir 'restore' $name)))
            foreach ($entry in $found) { [void]$kind.Add($entry) }
        }
        (@($kind) -join ',') | Should -BeExactly 'connect-staging-container'
    }

    It 'has exactly one handler file named after that kind, and it keeps the rule of a handler' {
        $file = @(Get-ChildItem -LiteralPath $script:CleanupDir -File -Filter 'connect-staging-container.ps1')
        $file | Should -HaveCount 1
        $problem = Get-CoherenceHandlerProblem -Text ([System.IO.File]::ReadAllText($file[0].FullName)) -Kind 'connect-staging-container'
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    # The folder also holds handlers from other provider groups; what this group owns is the one kind that its providers create.
    It 'holds the four core handlers and the one of this group, and the group handler is not named like a core kind' {
        $name = @(Get-ChildItem -LiteralPath $script:CleanupDir -File | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_.Name) } | Sort-Object)
        foreach ($kind in @($script:CoreKind) + @('connect-staging-container')) { $name | Should -Contain $kind }
        $script:CoreKind | Should -Not -Contain 'connect-staging-container'
        @($script:CoreKind).Count | Should -Be 4
    }

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'a handler with no provenance function'; Text = "function Remove-FooResource { }"; Expect = 'does not define exactly one Test-FooProvenance' }
        @{ Case = 'a handler with no removal function'; Text = "function Test-FooProvenance { }"; Expect = 'does not define exactly one Remove-FooResource' }
        @{ Case = 'a handler that defines a function twice'; Text = "function Remove-FooResource { }`nfunction Remove-FooResource { }`nfunction Test-FooProvenance { }"; Expect = 'does not define exactly one Remove-FooResource' }
        @{ Case = 'a handler with a statement that is not a function'; Text = "`$x = 1`nfunction Remove-FooResource { }`nfunction Test-FooProvenance { }"; Expect = 'holds a statement that is not a function definition' }
        @{ Case = 'a handler with a param block'; Text = "param([string]`$x)`nfunction Remove-FooResource { }`nfunction Test-FooProvenance { }"; Expect = 'holds a statement that is not a function definition' }
        @{ Case = 'a handler that sends a DELETE of its own'; Text = "function Remove-FooResource { Invoke-ScanAzRest -Method DELETE -Uri x }`nfunction Test-FooProvenance { }"; Expect = 'holds a DELETE of its own' }
        @{ Case = 'a handler that removes an item itself'; Text = "function Remove-FooResource { Remove-Item -LiteralPath x }`nfunction Test-FooProvenance { }"; Expect = 'removes an item itself' }
        @{ Case = 'a handler that does not parse'; Text = 'function {'; Expect = 'does not parse' }
    ) {
        (Get-CoherenceHandlerProblem -Text $Text -Kind 'foo') -join ';' | Should -Match ([regex]::Escape($Expect))
    }

    It 'accepts a made-up handler that defines the two functions and the helpers it needs, and nothing else' {
        $text = "function Get-Helper { 1 }`nfunction Remove-FooBarResource { Invoke-CleanupDelete -Id x }`nfunction Test-FooBarProvenance { 2 }"
        $problem = Get-CoherenceHandlerProblem -Text $text -Kind 'foo-bar'
        $problem | Should -BeNullOrEmpty
    }

    It 'reads the kind from the constant that a variable holds, and from a literal' {
        $found = Get-CoherenceCleanupKind -Text "`$script:K = 'made-up-kind'`n`$null = Add-RestoreCleanupRef -Context `$c -Kind `$script:K -ResourceId `$id`n`$null = Add-RestoreCleanupRef -Kind 'second-kind' -Context `$c"
        ($found -join ',') | Should -BeExactly 'made-up-kind,second-kind'
    }
}

Describe 'providers: Invoke-RestoreCleanup is called only in the finally block of a try, and only when the call did not complete' {

    It 'holds for <Name>' -ForEach @(
        @{ Name = 'mars-restore.ps1' }
        @{ Name = 'mabs-restore.ps1' }
    ) {
        $problem = Get-CoherenceCleanupCallProblem -Text ([System.IO.File]::ReadAllText((Join-Path $script:StageDir 'restore' $Name)))
        $problem | Should -BeNullOrEmpty -Because ($problem -join '; ')
    }

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'a call in the body of the try'; Text = "try { Invoke-RestoreCleanup -CleanupRefs `$r } finally { }"; Expect = 'outside the finally block' }
        @{ Case = 'a call in the catch block'; Text = "try { 1 } catch { Invoke-RestoreCleanup -CleanupRefs `$r } finally { }"; Expect = 'outside the finally block' }
        @{ Case = 'a call after the try'; Text = "try { 1 } finally { }`nInvoke-RestoreCleanup -CleanupRefs `$r"; Expect = 'outside the finally block' }
        @{ Case = 'a call in the finally block with no test of completion'; Text = "try { 1 } finally { Invoke-RestoreCleanup -CleanupRefs `$r }"; Expect = 'no test that the call did not complete' }
        @{ Case = 'a call under the wrong polarity of the test'; Text = "try { 1 } finally { if (`$completed) { Invoke-RestoreCleanup -CleanupRefs `$r } }"; Expect = 'no test that the call did not complete' }
        @{ Case = 'a provider that never calls it'; Text = "try { 1 } finally { 2 }"; Expect = 'never calls Invoke-RestoreCleanup' }
    ) {
        (Get-CoherenceCleanupCallProblem -Text $Text) -join ';' | Should -Match ([regex]::Escape($Expect))
    }

    It 'accepts the form of the real providers: in the finally block, under -not $completed, around a try' {
        $text = "try { 1 } finally { if (-not `$completed -and `$mine.Count -gt 0) { try { `$null = Invoke-RestoreCleanup -CleanupRefs `$mine -WhatIf:`$false } catch { `$failed = `$true } } }"
        (Get-CoherenceCleanupCallProblem -Text $text) | Should -BeNullOrEmpty
    }
}

Describe 'deletion verbs: only at the closed table of sites, and never a recursive one' {

    It 'finds no deletion verb in any PowerShell file of the group under src outside the table' {
        $hit = [System.Collections.Generic.List[string]]::new()
        foreach ($file in $script:SourceFile) {
            foreach ($entry in @(Get-CoherenceDeletionProblem -Text ([System.IO.File]::ReadAllText($file)) -Relative (Get-Relative -Path $file) -Site $script:Site)) { $hit.Add($entry) }
        }
        @($hit) | Should -HaveCount 0 -Because ($hit -join '; ')
    }

    It 'has the five non-recursive deletions of the host script in Remove-ConnectStaging, the two of mars-register in its finally block and the two of the passphrase PUT in its finally block, and no Remove-Item at any of the three sites' {
        $count = {
            param([string]$Path, [string]$Function)
            $wanted = $Function
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
            $definition = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $wanted }, $true))
            $definition | Should -HaveCount 1
            [pscustomobject]@{
                Delete  = @($definition[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -ceq 'Delete' }, $true)).Count
                Remove  = @($definition[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -imatch '^(Remove-Item|ri|rm|del|rd|rmdir)$' }, $true)).Count
            }
        }
        $hostScript = & $count (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'MarsHostRestore.ps1') 'Remove-ConnectStaging'
        $hostScript.Delete | Should -Be 5
        $hostScript.Remove | Should -Be 0
        $register = & $count (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ConnectInstall.psm1') 'Invoke-ConnectStepMarsRegister'
        $register.Delete | Should -Be 2
        $register.Remove | Should -Be 0
        $put = & $count (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ConnectInstall.psm1') 'Invoke-ConnectKeyVaultSecretPut'
        $put.Delete | Should -Be 2
        $put.Remove | Should -Be 0
    }

    It 'has the five non-recursive deletions of the package in Remove-ConnectBuildLeftover, the one removal of a certificate in Clear-ConnectEphemeralCertificate by an exact thumbprint, and no Remove-Item at either site' {
        $package = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ConnectPackage.psm1'
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($package, [ref]$null, [ref]$null)
        $find = {
            param([string]$Function)
            $wanted = $Function
            $definition = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $wanted }, $true))
            $definition | Should -HaveCount 1
            $definition[0]
        }
        $removeItem = { param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -imatch '^(Remove-Item|ri|rm|del|rd|rmdir)$' }
        $leftover = & $find 'Remove-ConnectBuildLeftover'
        @($leftover.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -ceq 'Delete' }, $true)).Count | Should -Be 5
        @($leftover.FindAll($removeItem, $true)).Count | Should -Be 0
        $certificate = & $find 'Clear-ConnectEphemeralCertificate'
        @($certificate.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -cin @('Remove', 'RemoveRange') }, $true)).Count | Should -Be 1
        @($certificate.FindAll($removeItem, $true)).Count | Should -Be 0
        $certificate.Extent.Text | Should -Match ([regex]::Escape("Find('FindByThumbprint', `$wanted, `$false)"))
        $certificate.Extent.Text | Should -Match 'ThumbprintPattern\.IsMatch'
        [System.IO.File]::ReadAllText($package) | Should -Not -Match 'FindBy(SubjectName|SubjectDistinguishedName|IssuerName|TemplateName|TimeValid)'
    }

    It 'calls Clear-ConnectEphemeralCertificate once, from the finally block of the credential lifecycle, with the thumbprint of the certificate that the call created' {
        $package = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ConnectPackage.psm1'
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($package, [ref]$null, [ref]$null)
        $call = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Clear-ConnectEphemeralCertificate' }, $true))
        $call | Should -HaveCount 1
        $holder = $null
        $inFinally = $false
        for ($parent = $call[0].Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($null -eq $holder -and $parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $holder = $parent.Name }
            if ($parent -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $parent.Finally -and $parent.Finally.Extent.StartOffset -le $call[0].Extent.StartOffset -and $call[0].Extent.EndOffset -le $parent.Finally.Extent.EndOffset) { $inFinally = $true }
        }
        $holder | Should -BeExactly 'Invoke-ConnectGeneratedCredential'
        $inFinally | Should -BeTrue
        $call[0].Extent.Text | Should -Match '-Thumbprint \$thumbprint$'
    }

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'Remove-Item at a site that is not in the table'; Text = "function Get-X { Remove-Item -LiteralPath `$p }"; Expect = 'Remove-Item in Get-X is not a site of the table' }
        @{ Case = 'a method Delete at a site that is not in the table'; Text = "function Get-X { [System.IO.File]::Delete(`$p) }"; Expect = 'Delete method in Get-X is not a site of the table' }
        @{ Case = 'an instance Delete call'; Text = "function Get-X { `$info.Delete() }"; Expect = 'Delete method in Get-X is not a site of the table' }
        @{ Case = 'an HTTP DELETE through the Azure door'; Text = "function Get-X { Invoke-ScanAzRest -Context `$c -Uri u -Method DELETE }"; Expect = 'HTTP DELETE in Get-X is not a site of the table' }
        @{ Case = 'an az command that deletes'; Text = "function Get-X { az group delete --name g }"; Expect = 'az delete in Get-X is not a site of the table' }
        @{ Case = 'a deletion in the script scope'; Text = "Remove-Item -LiteralPath `$p"; Expect = 'Remove-Item in <script> is not a site of the table' }
        @{ Case = 'an alias of Remove-Item'; Text = "function Get-X { rm `$p }"; Expect = 'Remove-Item in Get-X is not a site of the table' }
        @{ Case = 'a recursive Remove-Item at a site of the table'; Text = "function Remove-ConnectStaging { Remove-Item -LiteralPath `$p -Recurse }"; Expect = 'a recursive deletion in Remove-ConnectStaging' }
        @{ Case = 'a recursive Remove-Item given by an abbreviation'; Text = "function Remove-ConnectStaging { Remove-Item -LiteralPath `$p -Rec }"; Expect = 'a recursive deletion in Remove-ConnectStaging' }
        @{ Case = 'a recursive Directory.Delete at a site of the table'; Text = "function Remove-ConnectStaging { [System.IO.Directory]::Delete(`$p, `$true) }"; Expect = 'a recursive deletion in Remove-ConnectStaging' }
        @{ Case = 'a deletion of the table site in another file'; Text = "function Remove-ConnectStaging { [System.IO.File]::Delete(`$p) }"; Relative = 'src/scripts/dr-pipeline/lib/Other.psm1'; Expect = 'Delete method in Remove-ConnectStaging is not a site of the table' }
        @{ Case = 'a Remove on a certificate store at a site that is not in the table'; Text = "function Get-X { `$store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser'); `$store.Remove(`$c) }"; Expect = 'certificate store Remove in Get-X is not a site of the table' }
        @{ Case = 'a RemoveRange on a certificate store made with New-Object'; Text = "function Get-X { `$s = New-Object System.Security.Cryptography.X509Certificates.X509Store 'My'; `$s.RemoveRange(`$c) }"; Expect = 'certificate store Remove in Get-X is not a site of the table' }
        @{ Case = 'a text that does not parse'; Text = 'function {'; Expect = 'does not parse' }
    ) {
        $relative = $(if ($null -ne (Get-Variable -Name Relative -ErrorAction SilentlyContinue)) { $Relative } else { 'src/scripts/dr-pipeline/lib/MarsHostRestore.ps1' })
        (Get-CoherenceDeletionProblem -Text $Text -Relative $relative -Site $script:Site) -join ';' | Should -Match ([regex]::Escape($Expect))
    }

    It 'reads the alias <Alias> as Remove-Item' -ForEach @(
        @{ Alias = 'ri' }
        @{ Alias = 'rm' }
        @{ Alias = 'del' }
        @{ Alias = 'erase' }
        @{ Alias = 'rd' }
        @{ Alias = 'rmdir' }
    ) {
        (Get-CoherenceDeletionProblem -Text "function Get-X { $Alias `$p }" -Relative 'a.ps1' -Site @()) -join ';' | Should -Match 'Remove-Item in Get-X is not a site of the table'
    }

    It 'accepts a non-recursive deletion at a site of the table, a ValidateSet that lists DELETE, a function that reads a file, a Remove on a list and a Remove on a certificate store at its site' {
        $table = @([pscustomobject]@{ File = 'a.ps1'; Function = 'Remove-ConnectStaging' }, [pscustomobject]@{ File = 'a.ps1'; Function = 'Clear-Cert' })
        (Get-CoherenceDeletionProblem -Text "function Remove-ConnectStaging { [System.IO.File]::Delete(`$p); [System.IO.Directory]::Delete(`$d, `$false); [System.IO.Directory]::Delete(`$e) }" -Relative 'a.ps1' -Site $table) | Should -BeNullOrEmpty
        (Get-CoherenceDeletionProblem -Text "function Invoke-Rest { param([ValidateSet('GET', 'DELETE')][string]`$Method) Get-Content -LiteralPath `$p }" -Relative 'a.ps1' -Site $table) | Should -BeNullOrEmpty
        (Get-CoherenceDeletionProblem -Text "function Get-X { `$list = [System.Collections.Generic.List[string]]::new(); [void]`$list.Remove('a'); `$map = @{}; `$map.Remove('b') }" -Relative 'a.ps1' -Site $table) | Should -BeNullOrEmpty
        (Get-CoherenceDeletionProblem -Text "function Clear-Cert { `$store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser'); `$store.Remove(`$c) }" -Relative 'a.ps1' -Site $table) | Should -BeNullOrEmpty
    }
}
