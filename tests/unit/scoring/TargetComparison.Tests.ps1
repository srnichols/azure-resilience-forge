#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    Get-RecoveryTargets, the manifest reader of the recovery-score group: what it reads, what it returns and what it leaves out.

.DESCRIPTION
    Get-RecoveryTargets -Manifest (a document as an object) or -Path (one JSON file) reads spec.backupPolicies[] of a CellManifest, or of a document that holds one under manifest, and
    returns the rows {workload, rto, rpo, policies[]} ordered by workload (ordinal) with the raw values of the strictest policy, the strictest compared in seconds through
    ConvertTo-RecoveryDuration. The errors (InvalidTarget, ManifestFormat) are in TargetComparison.Errors.Tests.ps1.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-MeasuredModule

    # A CellManifest as ConvertFrom-Json makes it (or as a dictionary), holding the policies; -UnderManifest wraps it the way a template document holds it.
    function Get-TargetManifest {
        param([object[]]$Policy = @(), [switch]$AsDictionary, [switch]$UnderManifest)
        $document = @{ apiVersion = 'bcdr/v1'; kind = 'CellManifest'; spec = @{ backupPolicies = $Policy } }
        if ($UnderManifest) { $document = @{ id = 'template-1'; type = 'scenario-template'; manifest = $document } }
        $json = ConvertTo-Json -InputObject $document -Depth 12
        if ($AsDictionary) { return (ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate) }
        ConvertFrom-Json -InputObject $json -NoEnumerate
    }
    function Get-TargetRows {
        # The rows of Get-RecoveryTargets as the one value that they are (the function returns the list with a leading comma, so this one does too).
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'A helper of the test that is named after the rows of the function that it calls')]
        param([Parameter(Mandatory)][object]$Manifest)
        $rows = Get-RecoveryTargets -Manifest $Manifest
        , $rows
    }
}

AfterAll {
    Remove-MeasuredModule -State $script:Import
}

Describe 'Get-RecoveryTargets: the surface' {
    It 'is exported by MeasuredRecovery with the parameter sets Manifest and Path and CmdletBinding' {
        $command = Get-Command -Name 'Get-RecoveryTargets' -Module 'MeasuredRecovery'
        $command.CommandType | Should -Be 'Function'
        @($command.ParameterSets.Name | Sort-Object) | Should -Be @('Manifest', 'Path')
        $command.CmdletBinding | Should -BeTrue
        $command.Parameters.ContainsKey('Manifest') | Should -BeTrue
        $command.Parameters.ContainsKey('Path') | Should -BeTrue
        $command.Parameters['Manifest'].ParameterSets.Keys | Should -Contain 'Manifest'
        $command.Parameters['Path'].ParameterSets.Keys | Should -Contain 'Path'
    }

    It 'has no parameter besides Manifest, Path and the common ones' {
        $command = Get-Command -Name 'Get-RecoveryTargets' -Module 'MeasuredRecovery'
        $common = [System.Management.Automation.Cmdlet]::CommonParameters + [System.Management.Automation.Cmdlet]::OptionalCommonParameters
        @($command.Parameters.Keys | Where-Object { $_ -cnotin $common } | Sort-Object) | Should -Be @('Manifest', 'Path')
    }
}

Describe 'Get-RecoveryTargets: the rows of a manifest' {
    It 'reads spec.backupPolicies of a CellManifest and returns {workload, rto, rpo, policies} with the raw values' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'gold-tier'; rpo = '1h'; rto = '15m'; targets = @('sql-primary', 'app-tier-vms') })

        $rows = Get-TargetRows -Manifest $manifest

        $rows.Count | Should -Be 2
        @($rows[0].PSObject.Properties.Name) | Should -Be @('workload', 'rto', 'rpo', 'policies')
        $rows[0].workload | Should -BeExactly 'app-tier-vms'
        $rows[0].rto | Should -BeExactly '15m'
        $rows[0].rpo | Should -BeExactly '1h'
        $rows[1].workload | Should -BeExactly 'sql-primary'
        @($rows[0].policies) | Should -Be @('gold-tier')
        ($rows[0].policies -is [array]) | Should -BeTrue
    }

    It 'reads the policies of a document that holds the manifest under manifest' {
        $manifest = Get-TargetManifest -UnderManifest -Policy @(@{ name = 'standard'; rpo = '4h'; rto = '1h'; targets = @() })

        $rows = Get-TargetRows -Manifest $manifest

        $rows.Count | Should -Be 1
        $rows[0].workload | Should -BeExactly 'drill'
        $rows[0].rto | Should -BeExactly '1h'
        $rows[0].rpo | Should -BeExactly '4h'
    }

    It 'reads a dictionary exactly as it reads an object' {
        $policy = @(
            @{ name = 'gold'; rto = 'PT30M'; rpo = '1h'; targets = @('web', 'db') }
            @{ name = 'silver'; rto = '1h'; rpo = '4h'; targets = @('db', 'queue') }
        )
        $asObject = Get-TargetRows -Manifest (Get-TargetManifest -Policy $policy)
        $asDictionary = Get-TargetRows -Manifest (Get-TargetManifest -Policy $policy -AsDictionary)
        (ConvertTo-Json -InputObject $asDictionary -Depth 6 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $asObject -Depth 6 -Compress)
        $asObject.Count | Should -Be 3
    }

    It 'gives a policy with an empty, an absent or a null targets list to the workload drill' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'a'; rto = '1h'; targets = @() })
        (Get-TargetRows -Manifest $manifest)[0].workload | Should -BeExactly 'drill'
        $manifest = Get-TargetManifest -Policy @(@{ name = 'a'; rto = '1h' })
        (Get-TargetRows -Manifest $manifest)[0].workload | Should -BeExactly 'drill'
        $manifest = Get-TargetManifest -Policy @(@{ name = 'a'; rto = '1h'; targets = $null })
        (Get-TargetRows -Manifest $manifest)[0].workload | Should -BeExactly 'drill'
    }

    It 'merges an explicit target named drill with the policies that have no targets' {
        $manifest = Get-TargetManifest -Policy @(
            @{ name = 'all'; rto = '2h'; rpo = '8h'; targets = @() }
            @{ name = 'named'; rto = '1h'; targets = @('drill') }
        )
        $rows = Get-TargetRows -Manifest $manifest
        $rows.Count | Should -Be 1
        $rows[0].workload | Should -BeExactly 'drill'
        $rows[0].rto | Should -BeExactly '1h'
        $rows[0].rpo | Should -BeExactly '8h'
        @($rows[0].policies) | Should -Be @('all', 'named')
    }

    It 'orders the rows by workload in the ordinal order, so a capital letter comes before a small one' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; targets = @('beta', 'Zeta', 'alpha', 'Alpha', 'drill') })
        $rows = Get-TargetRows -Manifest $manifest
        @($rows | ForEach-Object { $_.workload }) | Should -Be @('Alpha', 'Zeta', 'alpha', 'beta', 'drill')
    }

    It 'keeps a workload label as the operator wrote it, in its letter case' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; targets = @('SQL-Primary', 'sql-primary') })
        $rows = Get-TargetRows -Manifest $manifest
        $rows.Count | Should -Be 2
        @($rows | ForEach-Object { $_.workload }) | Should -Be @('SQL-Primary', 'sql-primary')
    }

    It 'gives a row for a workload when at least one of its metrics has a value, and null for the other' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; rpo = $null; targets = @('onlyrto') }, @{ name = 'q'; rpo = '4h'; targets = @('onlyrpo') }, @{ name = 'r'; targets = @('novalue') })
        $rows = Get-TargetRows -Manifest $manifest
        @($rows | ForEach-Object { $_.workload }) | Should -Be @('onlyrpo', 'onlyrto')
        $rows[0].rto | Should -BeNullOrEmpty
        $rows[0].PSObject.Properties['rto'] | Should -Not -BeNullOrEmpty
        $rows[0].rpo | Should -BeExactly '4h'
        $rows[1].rpo | Should -BeNullOrEmpty
        $rows[1].rto | Should -BeExactly '1h'
    }

    It 'lets a workload that appears twice in one policy count once' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; targets = @('web', 'web') })
        $rows = Get-TargetRows -Manifest $manifest
        $rows.Count | Should -Be 1
        @($rows[0].policies) | Should -Be @('p')
    }
}

Describe 'Get-RecoveryTargets: the strictest target wins, compared in seconds' {
    It 'takes the strictest rto and the strictest rpo of each workload, each from its own policy, with the raw text of that policy' {
        $manifest = Get-TargetManifest -Policy @(
            @{ name = 'gold'; rto = 'PT30M'; rpo = '4h'; targets = @('web') }
            @{ name = 'silver'; rto = '1h'; rpo = 'PT1H'; targets = @('web') }
        )
        $rows = Get-TargetRows -Manifest $manifest
        $rows.Count | Should -Be 1
        $rows[0].rto | Should -BeExactly 'PT30M'
        $rows[0].rpo | Should -BeExactly 'PT1H'
        @($rows[0].policies) | Should -Be @('gold', 'silver')
    }

    It 'compares the two forms in seconds: 90m is stricter than 2h, and PT1H30M is stricter than 2h' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'a'; rto = '2h'; targets = @('web') }, @{ name = 'b'; rto = '90m'; targets = @('web') })
        (Get-TargetRows -Manifest $manifest)[0].rto | Should -BeExactly '90m'
        $manifest = Get-TargetManifest -Policy @(@{ name = 'a'; rto = '2h'; targets = @('web') }, @{ name = 'b'; rto = 'PT1H30M'; targets = @('web') })
        (Get-TargetRows -Manifest $manifest)[0].rto | Should -BeExactly 'PT1H30M'
    }

    It 'does not compare the text: 9m is stricter than 10m and 100s is stricter than 2m' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'a'; rto = '10m'; targets = @('web') }, @{ name = 'b'; rto = '9m'; targets = @('web') })
        (Get-TargetRows -Manifest $manifest)[0].rto | Should -BeExactly '9m'
        $manifest = Get-TargetManifest -Policy @(@{ name = 'a'; rto = '2m'; targets = @('web') }, @{ name = 'b'; rto = '100s'; targets = @('web') })
        (Get-TargetRows -Manifest $manifest)[0].rto | Should -BeExactly '100s'
    }

    It 'sends a tie in seconds to the policy that comes first in the document, whatever the text' {
        $first = Get-TargetManifest -Policy @(@{ name = 'a'; rto = 'PT1H'; rpo = '15m'; targets = @('web') }, @{ name = 'b'; rto = '1h'; rpo = 'PT15M'; targets = @('web') })
        $row = (Get-TargetRows -Manifest $first)[0]
        $row.rto | Should -BeExactly 'PT1H'
        $row.rpo | Should -BeExactly '15m'
        $second = Get-TargetManifest -Policy @(@{ name = 'b'; rto = '1h'; rpo = 'PT15M'; targets = @('web') }, @{ name = 'a'; rto = 'PT1H'; rpo = '15m'; targets = @('web') })
        $row = (Get-TargetRows -Manifest $second)[0]
        $row.rto | Should -BeExactly '1h'
        $row.rpo | Should -BeExactly 'PT15M'
    }

    It 'merges the policies of a workload that is named in two policies and in the drill policy separately' {
        $manifest = Get-TargetManifest -Policy @(
            @{ name = 'gold'; rto = '1h'; rpo = '4h'; targets = @('web', 'db') }
            @{ name = 'silver'; rto = '30m'; rpo = '8h'; targets = @('web') }
            @{ name = 'all'; rto = '4h'; rpo = '24h'; targets = @() }
        )
        $rows = Get-TargetRows -Manifest $manifest
        @($rows | ForEach-Object { $_.workload }) | Should -Be @('db', 'drill', 'web')
        $rows[0].rto | Should -BeExactly '1h'
        $rows[1].rto | Should -BeExactly '4h'
        $rows[2].rto | Should -BeExactly '30m'
        $rows[2].rpo | Should -BeExactly '4h'
        @($rows[2].policies) | Should -Be @('gold', 'silver')
    }
}

Describe 'Get-RecoveryTargets: the names of the policies' {
    It 'lists the policies that apply to a workload, sorted in the ordinal order, one entry for each policy' {
        $manifest = Get-TargetManifest -Policy @(
            @{ name = 'zeta'; rto = '1h'; targets = @('web') }
            @{ name = 'Alpha'; rto = '2h'; targets = @('web') }
            @{ name = 'beta'; rpo = '2h'; targets = @('web') }
        )
        @((Get-TargetRows -Manifest $manifest)[0].policies) | Should -Be @('Alpha', 'beta', 'zeta')
    }

    It 'replaces a name that is not a safe hint by the 1-based index of the policy as text' {
        $manifest = Get-TargetManifest -Policy @(
            @{ name = 'gold-tier'; rto = '1h'; targets = @('web') }
            @{ name = 'Production DB 1'; rto = '2h'; targets = @('web') }
            @{ name = ('n' * 33); rto = '3h'; targets = @('web') }
            @{ name = '3f2504e0-4f89-11d3-9a0c-0305e82c3301'; rto = '4h'; targets = @('web') }
            @{ rto = '5h'; targets = @('web') }
            @{ name = 5; rto = '6h'; targets = @('web') }
        )
        @((Get-TargetRows -Manifest $manifest)[0].policies) | Should -Be @('2', '3', '4', '5', '6', 'gold-tier')
    }

    It 'keeps a name of exactly 32 safe characters and a name with a dot, a plus and a minus' {
        $name32 = 'a.b+c-' + ('x' * 26)
        $name32.Length | Should -Be 32
        $manifest = Get-TargetManifest -Policy @(@{ name = $name32; rto = '1h'; targets = @('web') })
        @((Get-TargetRows -Manifest $manifest)[0].policies) | Should -Be @($name32)
    }

    It 'lists only the policies that give the workload a value' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'valued'; rto = '1h'; targets = @('web') }, @{ name = 'empty'; targets = @('web') })
        @((Get-TargetRows -Manifest $manifest)[0].policies) | Should -Be @('valued')
    }
}

Describe 'Get-RecoveryTargets: nothing to read' {
    It 'returns an empty array for <Case>' -ForEach @(
        @{ Case = 'a null manifest'; Kind = 'null' }
        @{ Case = 'an empty object'; Kind = 'empty' }
        @{ Case = 'a bare module map (the shape of a profile file)'; Kind = 'modules' }
        @{ Case = 'a spec with no backupPolicies'; Kind = 'nopolicies' }
        @{ Case = 'an empty backupPolicies list'; Kind = 'emptylist' }
        @{ Case = 'a null backupPolicies'; Kind = 'nulllist' }
        @{ Case = 'a manifest under manifest with no policies'; Kind = 'wrapped' }
    ) {
        $manifest = switch ($Kind) {
            'null' { $null }
            'empty' { [pscustomobject]@{} }
            'modules' { [pscustomobject]@{ spec = [pscustomobject]@{ modules = [pscustomobject]@{ 'score-v2' = [pscustomobject]@{ enabled = $true } } } } }
            'nopolicies' { [pscustomobject]@{ spec = [pscustomobject]@{ cell = [pscustomobject]@{ cellSize = 'standard' } } } }
            'emptylist' { Get-TargetManifest -Policy @() }
            'nulllist' { ConvertFrom-Json -InputObject '{"spec":{"backupPolicies":null}}' }
            'wrapped' { [pscustomobject]@{ manifest = [pscustomobject]@{ spec = [pscustomobject]@{} } } }
        }

        $rows = Get-RecoveryTargets -Manifest $manifest

        ($rows -is [object[]]) | Should -BeTrue
        $rows.Count | Should -Be 0
    }

    It 'reads a bare module map as no policies and a module map that is named backupPolicies as nothing but a map' {
        $rows = Get-RecoveryTargets -Manifest ([pscustomobject]@{ 'score-v2' = [pscustomobject]@{ enabled = $true } })
        $rows.Count | Should -Be 0
    }

    It 'returns a list of one row as a list of one row, not as the row' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; targets = @('web') })
        $rows = Get-RecoveryTargets -Manifest $manifest
        ($rows -is [object[]]) | Should -BeTrue
        $rows.Count | Should -Be 1
        $rows[0].workload | Should -BeExactly 'web'
    }
}

Describe 'Get-RecoveryTargets: it is pure for a document' {
    It 'changes nothing in the document that it reads and gives the same rows twice' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'gold'; rto = 'PT30M'; rpo = '1h'; targets = @('web', 'db') }, @{ name = 'silver'; rto = '1h'; targets = @('db') })
        $before = ConvertTo-Json -InputObject $manifest -Depth 12 -Compress
        $first = ConvertTo-Json -InputObject (Get-TargetRows -Manifest $manifest) -Depth 6 -Compress
        $second = ConvertTo-Json -InputObject (Get-TargetRows -Manifest $manifest) -Depth 6 -Compress
        (ConvertTo-Json -InputObject $manifest -Depth 12 -Compress) | Should -BeExactly $before
        $second | Should -BeExactly $first
    }

    It 'writes nothing but the rows: no host, information, verbose, warning or error output' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; targets = @('web') })
        $everything = @(Get-RecoveryTargets -Manifest $manifest -Verbose 4>&1 5>&1 6>&1 3>&1 2>&1)
        $everything.Count | Should -Be 1
        $everything[0].workload | Should -BeExactly 'web'
    }

    It 'gives rows that Get-MeasuredRecovery takes as its targets, with the extra member policies' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; rpo = '15m'; targets = @('web') })
        $rows = Get-TargetRows -Manifest $manifest
        $object = Get-MeasuredRecovery -Results @() -Targets $rows
        @($object.comparison | ForEach-Object { '{0}/{1}/{2}' -f $_.workload, $_.metric, $_.verdict }) | Should -Be @('web/rpo/unknown', 'web/rto/unknown')
        $object.comparison[0].targetSeconds | Should -Be 900
        $object.comparison[1].targetSeconds | Should -Be 3600
    }
}

Describe 'Get-RecoveryTargets: a JSON file' {
    BeforeEach {
        $script:Folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $script:Folder)
    }

    It 'reads the one JSON file that -Path names, as -Manifest reads the document' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'gold'; rto = '15m'; rpo = '1h'; targets = @('sql-primary') })
        $path = Join-Path $script:Folder 'manifest.json'
        [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $manifest -Depth 12), [System.Text.UTF8Encoding]::new($false))

        $fromFile = Get-RecoveryTargets -Path $path
        $fromDocument = Get-TargetRows -Manifest $manifest

        (ConvertTo-Json -InputObject $fromFile -Depth 6 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $fromDocument -Depth 6 -Compress)
        $fromFile.Count | Should -Be 1
    }

    It 'reads a relative path against the current location and a document with a byte order mark' {
        $manifest = Get-TargetManifest -Policy @(@{ name = 'gold'; rto = '15m'; targets = @('web') })
        $path = Join-Path $script:Folder 'relative.json'
        [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $manifest -Depth 12), [System.Text.UTF8Encoding]::new($true))
        Push-Location -LiteralPath $script:Folder
        try { $rows = Get-RecoveryTargets -Path '.\relative.json' }
        finally { Pop-Location }
        $rows.Count | Should -Be 1
        $rows[0].workload | Should -BeExactly 'web'
    }

    It 'reads a template document that holds the manifest under manifest' {
        $manifest = Get-TargetManifest -UnderManifest -Policy @(@{ name = 'standard'; rto = '1h'; rpo = '4h'; targets = @() })
        $path = Join-Path $script:Folder 'template.json'
        [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $manifest -Depth 12), [System.Text.UTF8Encoding]::new($false))
        $rows = Get-RecoveryTargets -Path $path
        $rows.Count | Should -Be 1
        $rows[0].workload | Should -BeExactly 'drill'
    }

    It 'returns an empty array for a JSON object that holds no backupPolicies' {
        $path = Join-Path $script:Folder 'profile.json'
        [System.IO.File]::WriteAllText($path, '{"score-v2": {"enabled": true}}', [System.Text.UTF8Encoding]::new($false))
        $rows = Get-RecoveryTargets -Path $path
        ($rows -is [object[]]) | Should -BeTrue
        $rows.Count | Should -Be 0
    }

    It 'writes nothing: the folder holds the one file that it read, unchanged' {
        $path = Join-Path $script:Folder 'manifest.json'
        $text = ConvertTo-Json -InputObject (Get-TargetManifest -Policy @(@{ name = 'p'; rto = '1h'; targets = @('web') })) -Depth 12
        [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        [void](Get-RecoveryTargets -Path $path)
        @(Get-ChildItem -LiteralPath $script:Folder -Force | ForEach-Object { $_.Name }) | Should -Be @('manifest.json')
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash | Should -BeExactly $hash
    }
}
