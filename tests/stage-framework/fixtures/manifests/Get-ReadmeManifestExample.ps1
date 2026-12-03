#Requires -Version 7.4

# Reads the manifest examples of src/manifests/README.md for the tests of the stage-module framework. Dot-source
# this file; it defines functions only and changes nothing. The README holds its examples as YAML and as JSON blocks, and the examples are
# read from the document itself, never copied into a fixture: a copy can drift from the README, and a documentation sweep rewrites
# those examples. A YAML block is read with ConvertFrom-Yaml of the powershell-yaml module, which ci-powershell.yml installs before it
# runs the unit tests; no product script reads YAML.
#
#   Get-ReadmeFencedBlock     every fenced block of a Markdown file: Index (from 1), Language and Body
#   Get-ReadmeManifestExample the yaml and json blocks that hold a manifest: a document with a spec section, a Cosmos template whose
#                             manifest member has one (Role template-manifest) and an overrides document whose overrides member has one
#                             (Role overrides-fragment). Another kind of document (an agent state manifest) and a block that is no
#                             manifest are left out. A block that does not parse is an error, never a skipped example.

function Get-ReadmeFencedBlock {
    <#
    .SYNOPSIS
        The fenced code blocks of a Markdown file, in order.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)][string]$Path)

    $text = [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false, $true))
    $index = 0
    foreach ($match in [regex]::Matches($text, '(?ms)^```(?<lang>[A-Za-z]*)[ \t]*\r?\n(?<body>.*?)^```[ \t]*\r?$', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
        $index++
        [pscustomobject]@{ Index = $index; Language = $match.Groups['lang'].Value; Body = $match.Groups['body'].Value }
    }
}

function Get-ReadmeDocumentMember {
    <#
    .SYNOPSIS
        The member of a parsed YAML or JSON document by name (compared exactly), as { Found; Value }.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()]$Document, [Parameter(Mandatory)][string]$Name)

    if ($Document -is [System.Collections.IDictionary]) {
        foreach ($key in @($Document.Keys)) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Found = $true; Value = $Document[$key] } }
        }
    }
    elseif ($null -ne $Document -and $Document.GetType().FullName -ceq 'System.Management.Automation.PSCustomObject') {
        foreach ($property in @($Document.PSObject.Properties)) {
            if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Found = $true; Value = $property.Value } }
        }
    }
    [pscustomobject]@{ Found = $false; Value = $null }
}

function Get-ReadmeManifestExample {
    <#
    .SYNOPSIS
        The manifest examples of a README: { Label; Index; Language; Role; Manifest }, in the order of the blocks.

    .DESCRIPTION
        The Manifest member is the parsed manifest as the reader made it: a Hashtable for YAML and a PSCustomObject for JSON, which is what a
        caller of Test-ManifestExtension has in hand.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)][string]$Path)

    Import-Module powershell-yaml -ErrorAction Stop

    foreach ($block in @(Get-ReadmeFencedBlock -Path $Path)) {
        if ($block.Language -cne 'yaml' -and $block.Language -cne 'json') { continue }
        $document = if ($block.Language -ceq 'yaml') { ConvertFrom-Yaml -Yaml $block.Body } else { ConvertFrom-Json -InputObject $block.Body }

        $manifest = $null
        $role = $null
        if ((Get-ReadmeDocumentMember -Document $document -Name 'spec').Found) { $manifest = $document; $role = 'manifest' }
        else {
            foreach ($candidate in @(@{ Name = 'manifest'; Role = 'template-manifest' }, @{ Name = 'overrides'; Role = 'overrides-fragment' })) {
                $member = Get-ReadmeDocumentMember -Document $document -Name $candidate.Name
                if ($member.Found -and (Get-ReadmeDocumentMember -Document $member.Value -Name 'spec').Found) { $manifest = $member.Value; $role = $candidate.Role; break }
            }
        }
        if ($null -eq $manifest) { continue }
        $kind = Get-ReadmeDocumentMember -Document $manifest -Name 'kind'
        if ($kind.Found -and -not [string]::Equals([string]$kind.Value, 'CellManifest', [System.StringComparison]::Ordinal)) { continue }

        [pscustomobject]@{
            Label    = 'README block {0} ({1}, {2})' -f $block.Index, $block.Language, $role
            Index    = $block.Index
            Language = $block.Language
            Role     = $role
            Manifest = $manifest
        }
    }
}
