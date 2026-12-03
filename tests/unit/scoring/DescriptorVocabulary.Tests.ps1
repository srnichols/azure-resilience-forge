#Requires -Version 7.4

# The descriptor vocabulary that the score modules rely on. The stage-module framework owns stage-module-descriptor.schema.json
# and defines the classes metrics-collector and score-engine and the identity-role scopes vault, subscription and workspace; this file only checks
# that they are there and that the schema still refuses what it must. If one of the values is missing, the fix belongs in the stage-module framework and not here.

BeforeDiscovery {
    $script:ScoreClass = @('metrics-collector', 'score-engine')
    $script:RoleScope = @('vault', 'subscription', 'workspace')
    $script:UnknownClass = @('metrics-collectors', 'Metrics-Collector', 'metrics-collector ', 'score', 'scorer', 'collector', '')
    $script:UnknownScope = @('tenant', 'Vault', 'vault ', 'resource-group', 'management-group', 'workspaces', '')
}

BeforeAll {
    $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..' '..' '..' 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))

    # A descriptor with the twenty required members, valid for the stage score. The shape follows the descriptors of the catalog: one prerequisite, the five CELL types
    # off by default, the options schema of a module with one timeout, no billing and a Reader role.
    function Get-ScoreDescriptor {
        param([string]$Class = 'metrics-collector', [string]$Scope = 'subscription', [string]$Stage = 'score')
        $cellType = [ordered]@{ enabled = $false; mode = 'advisory'; required = $false }
        [ordered]@{
            id            = 'vocabulary-check'
            displayName   = 'Descriptor vocabulary check'
            tier          = 'P1'
            group         = 'recovery-score'
            status        = 'in-development'
            stage         = $Stage
            class         = $Class
            maturity      = 'ga'
            native        = $true
            appliesTo     = @('environment')
            verdictSource = 'control-plane'
            weight        = 0
            prerequisites = @([ordered]@{ id = 'vocabulary-prereq'; kind = 'customer-config'; description = 'A test double: the row exists so that a plan can show one' })
            defaults      = [ordered]@{
                byCellType = [ordered]@{
                    'validation-twin'          = $cellType
                    'recovery-twin-ephemeral'  = $cellType
                    'recovery-twin-persistent' = $cellType
                    'forensic'                 = $cellType
                    'analytics'                = $cellType
                }
            }
            options       = [ordered]@{
                defaults = [ordered]@{ timeoutMinutes = 15 }
                schema   = [ordered]@{
                    type                 = 'object'
                    additionalProperties = $false
                    properties           = [ordered]@{ timeoutMinutes = [ordered]@{ type = 'integer'; minimum = 1; maximum = 240 } }
                }
            }
            billing       = [ordered]@{ model = 'none'; unit = 'none'; notes = 'A test double: it reads nothing and costs nothing' }
            egress        = @()
            identityRoles = @([ordered]@{ kind = 'builtin'; name = 'Reader'; scope = $Scope; reason = 'A test double reads nothing; the role is listed so that the descriptor is complete' })
            docs          = @('S05')
            retires       = @()
        }
    }
    function Test-Descriptor {
        param([Parameter(Mandatory)]$Descriptor)
        [bool](Test-Json -Json (ConvertTo-Json -InputObject $Descriptor -Depth 20 -Compress) -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }
}

Describe 'stage-module-descriptor.schema.json: the vocabulary of the score modules' {
    It 'is read and not silently ignored: it refuses an empty object' {
        [bool](Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'accepts a minimal descriptor of the class <_> in the stage score' -ForEach $script:ScoreClass {
        Test-Descriptor -Descriptor (Get-ScoreDescriptor -Class $_) | Should -BeTrue
    }

    It 'accepts an identity role at the scope <_>' -ForEach $script:RoleScope {
        Test-Descriptor -Descriptor (Get-ScoreDescriptor -Scope $_) | Should -BeTrue
    }

    It 'refuses the unknown class "<_>"' -ForEach $script:UnknownClass {
        Test-Descriptor -Descriptor (Get-ScoreDescriptor -Class $_) | Should -BeFalse
    }

    It 'refuses the unknown role scope "<_>"' -ForEach $script:UnknownScope {
        Test-Descriptor -Descriptor (Get-ScoreDescriptor -Scope $_) | Should -BeFalse
    }

    It 'keeps the scan classes and the other classes apart: metrics-collector is refused in the stage scan and a scan class in the stage score' {
        Test-Descriptor -Descriptor (Get-ScoreDescriptor -Class 'metrics-collector' -Stage 'scan') | Should -BeFalse
        Test-Descriptor -Descriptor (Get-ScoreDescriptor -Class 'score-engine' -Stage 'scan') | Should -BeFalse
        Test-Descriptor -Descriptor (Get-ScoreDescriptor -Class 'malware' -Stage 'score') | Should -BeFalse
    }
}
