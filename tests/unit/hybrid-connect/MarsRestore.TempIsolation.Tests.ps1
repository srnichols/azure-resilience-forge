#Requires -Version 7.4
#Requires -Modules Pester

# The canary test of MarsRestore.Tests.ps1 must not read every file of the real temp folder that is newer than the start of its
# file. On Linux that folder holds the named pipes (clr-debug-pipe-*) of every .NET process that starts in it, and reading a named pipe that no process writes blocks for ever: a pipe that another
# process made meanwhile (another job on a shared runner, another agent in a shared WSL distro) hung the whole Pester process, and PowerShell cannot tell a pipe from a file (UnixMode and Attributes
# look like those of a regular file), so a filter is no fix.
#
# This test runs the canary test alone, in a pwsh and a Pester of their own, with a temp folder of its own (TMPDIR) that holds a named pipe whose modification time lies in the future, which a read of
# that folder cannot get past, and asserts that the canary test passes within a limit. The pwsh is killed at the limit, so a canary test that reads the shared temp folder again fails here after the
# limit and does not hang the run. The pipe is planted in the temp folder of the child and nowhere else: nothing that another process reads is touched.
#
# Linux only: the hang needs a named pipe in the folder that a read of the temp folder meets (and mkfifo); Windows has neither, and the test is skipped there.

BeforeDiscovery {
    $script:OnLinux = [bool]$IsLinux
}

BeforeAll {
    $script:TestFile = Join-Path $PSScriptRoot 'MarsRestore.Tests.ps1'
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:PesterModule = (Get-Module -Name Pester | Select-Object -First 1).Path
    $script:LimitSeconds = 240
    # The child runs the canary test only (the four rows of its -ForEach) and prints one line with the counts.
    $script:ChildCode = @'
$ErrorActionPreference = 'Stop'
Import-Module $env:MARSTEMP_PESTER
$config = New-PesterConfiguration
$config.Run.Path = $env:MARSTEMP_FILE
$config.Filter.FullName = '*keeps every canary out of every result*'
$config.Run.PassThru = $true
$config.Run.Exit = $false
$config.Output.Verbosity = 'None'
$config.TestResult.Enabled = $false
$run = Invoke-Pester -Configuration $config
$summary = [ordered]@{
    total       = $run.TotalCount
    passed      = $run.PassedCount
    failed      = $run.FailedCount
    skipped     = $run.SkippedCount
    notRun      = $run.NotRunCount
    failedNames = @($run.Failed | Select-Object -First 5 | ForEach-Object { $_.ExpandedPath })
}
[Console]::Out.WriteLine('CHILD-RESULT ' + (ConvertTo-Json -InputObject $summary -Compress -Depth 4))
'@
}

Describe 'the canary test of MarsRestore.Tests.ps1 in a temp folder that holds a named pipe (Linux only)' {

    It 'passes in a pwsh of its own although the temp folder of that pwsh holds a named pipe with a modification time in the future' -Skip:(-not $script:OnLinux) {
        $temp = Join-Path $TestDrive 'temp-of-the-child'
        [void](New-Item -ItemType Directory -Path $temp -Force)
        $pipe = Join-Path $temp 'planted.pipe'
        & mkfifo $pipe
        $LASTEXITCODE | Should -Be 0
        [System.IO.File]::SetLastWriteTimeUtc($pipe, [datetime]::UtcNow.AddMinutes(10))
        ([System.IO.File]::GetLastWriteTimeUtc($pipe) -gt [datetime]::UtcNow) | Should -BeTrue

        $info = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        foreach ($item in @('-NoProfile', '-NonInteractive', '-Command', $script:ChildCode)) { $info.ArgumentList.Add($item) }
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.Environment['TMPDIR'] = $temp
        $info.Environment['MARSTEMP_PESTER'] = $script:PesterModule
        $info.Environment['MARSTEMP_FILE'] = $script:TestFile
        $process = [System.Diagnostics.Process]::Start($info)
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        $finished = $process.WaitForExit([int]($script:LimitSeconds * 1000))
        if (-not $finished) {
            $process.Kill($true)
            $process.WaitForExit()
        }
        $text = @(($out.Result -split "`r?`n") + ($err.Result -split "`r?`n") | Where-Object { $_.Length -gt 0 })
        $last = (@($text) | Select-Object -Last 3) -join ' | '
        if (-not $finished) { throw "The canary test did not finish within $($script:LimitSeconds) seconds: it is blocked on the named pipe in its temp folder, and its pwsh was killed. Its last lines: $last" }
        $line = @($text | Where-Object { $_.StartsWith('CHILD-RESULT ', [System.StringComparison]::Ordinal) })
        if ($line.Count -ne 1) { throw "The pwsh of the canary test gave no result line (exit code $($process.ExitCode)). Its last lines: $last" }
        $result = ConvertFrom-Json -InputObject $line[0].Substring('CHILD-RESULT '.Length)
        $result.failed | Should -Be 0 -Because ('failed: ' + (@($result.failedNames) -join ' | '))
        $result.skipped | Should -Be 0
        $result.passed | Should -Be 4
    }
}
