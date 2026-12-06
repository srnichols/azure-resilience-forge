#Requires -Version 7.4
#Requires -Modules Pester

# TwinBuilder.psm1 (the builder that turns a SourceTopology into a TwinPlan and into the parameters of the twin stack template). Offline: the module reads and writes nothing, and no process
# is started; the only real catalog that is read is the stage-module catalog of this repository (Get-TwinFlavor) and a stand-in catalog of a test.
# What it guards: the options and the SSH key (every position and both bounds of every refusal), the names of the shells, the plan of a topology (shells by OS family, never a generic machine; the group
# and its names; the tags, which come only from the real Get-ForgeRunTag; the coverage and its precedence), the check of a plan (schema, references, tags, isolation), the parameters of the template (no
# secret, the key only as adminSshPublicKey) and the scans of the module (no process, no REST call, no literal of the role or the lab tag).

BeforeDiscovery {
    $script:TagName = @('forge-environment', 'forge-owner', 'forge-cost-center', 'forge-customer-id', 'forge-cell-type', 'forge-cell-id', 'forge-data-residency', 'forge-classification-level', 'forge-immutability-policy', 'forge-deployment-model', 'forge-partner-name', 'forge-created-date')
    $script:MissingTag = @($script:TagName | ForEach-Object { @{ Key = $_ } })
    $script:OptionRefusal = @(
        @{ Name = 'an option that does not exist'; Detail = 'unknown-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['bogus'] = 1 } }
        @{ Name = 'an option in another letter case'; Detail = 'unknown-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['ShellSize'] = 'Standard_D4s_v5' } }
        @{ Name = 'a size that is not approved'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = 'Standard_D2s_v5' } }
        @{ Name = 'an approved size in lower case'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = 'standard_d4s_v5' } }
        @{ Name = 'an approved size with a trailing line feed'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = "Standard_D4s_v5`n" } }
        @{ Name = 'an approved size with a zero-width space'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = ('Standard_D4s_v5' + [char]0x200B) } }
        @{ Name = 'an approved size with a soft hyphen'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = ('Standard_D4s_' + [char]0x00AD + 'v5') } }
        @{ Name = 'a size that is a number'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = 4 } }
        @{ Name = 'an empty size'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = '' } }
        @{ Name = 'a size that is null'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellSize'] = $null } }
        @{ Name = 'no size'; Detail = 'shell-size-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1.Remove('shellSize') } }
        @{ Name = 'shellsPerOsFamily 0'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = 0 } }
        @{ Name = 'shellsPerOsFamily 4'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = 4 } }
        @{ Name = 'shellsPerOsFamily -1'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = -1 } }
        @{ Name = 'shellsPerOsFamily as text'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = '1' } }
        @{ Name = 'shellsPerOsFamily as a fraction'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = 1.5 } }
        @{ Name = 'shellsPerOsFamily as a boolean'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = $true } }
        @{ Name = 'shellsPerOsFamily as null'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = $null } }
        @{ Name = 'no shellsPerOsFamily'; Detail = 'shells-per-family-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1.Remove('shellsPerOsFamily') } }
        @{ Name = 'osFamilies as text'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = 'linux' } }
        @{ Name = 'osFamilies in capitals'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = @('Linux') } }
        @{ Name = 'osFamilies that repeats a family'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = @('linux', 'linux') } }
        @{ Name = 'osFamilies that names another family'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = @('linux', 'freebsd') } }
        @{ Name = 'osFamilies with a number'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = @(1) } }
        @{ Name = 'osFamilies with a null item'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = @($null) } }
        @{ Name = 'osFamilies that is null'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = $null } }
        @{ Name = 'osFamilies with a trailing space'; Detail = 'os-families-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['osFamilies'] = @('linux ') } }
        @{ Name = 'securityType in the case of the plan'; Detail = 'security-type-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['securityType'] = 'TrustedLaunch' } }
        @{ Name = 'securityType confidential'; Detail = 'security-type-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['securityType'] = 'confidential' } }
        @{ Name = 'securityType with a trailing line feed'; Detail = 'security-type-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['securityType'] = "standard`n" } }
        @{ Name = 'an empty securityType'; Detail = 'security-type-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['securityType'] = '' } }
        @{ Name = 'securityType that is null'; Detail = 'security-type-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['securityType'] = $null } }
        @{ Name = 'no securityType'; Detail = 'security-type-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1.Remove('securityType') } }
        @{ Name = 'no images'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1.Remove('images') } }
        @{ Name = 'images that is null'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images'] = $null } }
        @{ Name = 'images that is text'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images'] = 'text' } }
        @{ Name = 'images that is a list'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images'] = @('linux', 'windows') } }
        @{ Name = 'images with only linux'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images'].Remove('windows') } }
        @{ Name = 'images with a third family'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['freebsd'] = $m1['images']['linux'] } }
        @{ Name = 'an image without a sku'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux'].Remove('sku') } }
        @{ Name = 'an image with an extra member'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['extra'] = 'x' } }
        @{ Name = 'an image whose windows entry is text'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['windows'] = 'x' } }
        @{ Name = 'an empty publisher'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['publisher'] = '' } }
        @{ Name = 'a publisher with a space'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['publisher'] = 'Canon ical' } }
        @{ Name = 'a publisher of 129 characters'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['publisher'] = ('p' * 129) } }
        @{ Name = 'an offer with a trailing line feed'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['offer'] = "offer`n" } }
        @{ Name = 'a sku with a zero-width space'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['windows']['sku'] = ('sku' + [char]0x200B) } }
        @{ Name = 'a version of two numbers'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['version'] = '1.0' } }
        @{ Name = 'a version of four numbers'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['version'] = '1.0.0.0' } }
        @{ Name = 'the version Latest'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['version'] = 'Latest' } }
        @{ Name = 'a generation V3'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['linux']['hyperVGeneration'] = 'V3' } }
        @{ Name = 'a generation in lower case'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['windows']['hyperVGeneration'] = 'v2' } }
        @{ Name = 'a generation that is null'; Detail = 'images-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['images']['windows']['hyperVGeneration'] = $null } }
        @{ Name = 'a lab of one character'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = 'a' } }
        @{ Name = 'a lab of 42 characters'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = ('a' * 42) } }
        @{ Name = 'a lab with a trailing line feed'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = "good-lab`n" } }
        @{ Name = 'a lab with an upper-case letter'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = 'Good-lab' } }
        @{ Name = 'a lab with a zero-width space'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = ('good-lab' + [char]0x200B) } }
        @{ Name = 'a lab that starts with a digit'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = '1lab' } }
        @{ Name = 'a lab that starts with a hyphen'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = '-lab' } }
        @{ Name = 'a lab that is empty'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = '' } }
        @{ Name = 'a lab that is null'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = $null } }
        @{ Name = 'a lab that is a number'; Detail = 'lab-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['lab'] = 5 } }
        @{ Name = 'an add-on'; Detail = 'add-ons-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['addOns'] = @('some-add-on') } }
        @{ Name = 'addOns that is text'; Detail = 'add-ons-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['addOns'] = 'some-add-on' } }
        @{ Name = 'addOns that is null'; Detail = 'add-ons-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['addOns'] = $null } }
        @{ Name = 'addOns that is an object'; Detail = 'add-ons-option'; Reason = 'customer-config'; Mutate = { param($m1) $m1['addOns'] = @{ name = 'x' } } }
        @{ Name = 'a vault id with a trailing line feed'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'] + "`n" } }
        @{ Name = 'a vault id of another provider'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('Microsoft.KeyVault', 'Microsoft.Storage') } }
        @{ Name = 'a vault id of another resource type'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('/vaults/', '/managedHSMs/') } }
        @{ Name = 'a vault id whose subscription is not a GUID'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = '/subscriptions/not-a-guid/resourceGroups/rg-kv/providers/Microsoft.KeyVault/vaults/kv-twin1' } }
        @{ Name = 'a vault id without a group'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = '/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.KeyVault/vaults/kv-twin1' } }
        @{ Name = 'a vault name of 2 characters'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('kv-twin1', 'kv') } }
        @{ Name = 'a vault name of 25 characters'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('kv-twin1', ('k' * 25)) } }
        @{ Name = 'a vault name with an underscore'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('kv-twin1', 'kv_twin1') } }
        @{ Name = 'a vault id with a zero-width space'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('Microsoft.', ('Microsoft' + [char]0x200B + '.')) } }
        @{ Name = 'a vault id with the Kelvin sign in KeyVault'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('KeyVault', ([string][char]0x212A + 'eyVault')) } }
        @{ Name = 'a vault id that is a number'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = 5 } }
        @{ Name = 'a vault id that is null'; Detail = 'credential-vault-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $null } }
        @{ Name = 'a credential name with a space'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = 'twin admin' } }
        @{ Name = 'a credential name with an underscore'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = 'twin_admin' } }
        @{ Name = 'a credential name of 128 characters'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = ('c' * 128) } }
        @{ Name = 'a credential name with a trailing line feed'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = "twin-admin`n" } }
        @{ Name = 'a credential name with a slash'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = 'twin/admin' } }
        @{ Name = 'a credential name with a zero-width space'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = ('twin' + [char]0x200B) } }
        @{ Name = 'a credential name that is a number'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = 7 } }
        @{ Name = 'a credential name that is null'; Detail = 'credential-name-option'; Reason = 'key-access'; Mutate = { param($m1) $m1['adminCredentialName'] = $null } }
    )
    $script:OptionAccepted = @(
        @{ Name = 'the size Standard_D4s_v5'; Mutate = { param($m1) $m1['shellSize'] = 'Standard_D4s_v5' } }
        @{ Name = 'the size Standard_D8s_v5'; Mutate = { param($m1) $m1['shellSize'] = 'Standard_D8s_v5' } }
        @{ Name = 'the size Standard_D16s_v5'; Mutate = { param($m1) $m1['shellSize'] = 'Standard_D16s_v5' } }
        @{ Name = 'shellsPerOsFamily 1'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = 1 } }
        @{ Name = 'shellsPerOsFamily 2 as a long'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = [long]2 } }
        @{ Name = 'shellsPerOsFamily 3'; Mutate = { param($m1) $m1['shellsPerOsFamily'] = 3 } }
        @{ Name = 'a lab of 2 characters'; Mutate = { param($m1) $m1['lab'] = 'ab' } }
        @{ Name = 'a lab of 41 characters'; Mutate = { param($m1) $m1['lab'] = ('a' + ('b' * 40)) } }
        @{ Name = 'a lab with digits and hyphens'; Mutate = { param($m1) $m1['lab'] = 'lab-2-b' } }
        @{ Name = 'an empty addOns list'; Mutate = { param($m1) $m1['addOns'] = @() } }
        @{ Name = 'a vault name of 3 characters'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('kv-twin1', 'kv1') } }
        @{ Name = 'a vault name of 24 characters'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].Replace('kv-twin1', ('k' * 24)) } }
        @{ Name = 'a vault id in lower case'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = $m1['adminCredentialVaultId'].ToLowerInvariant() } }
        @{ Name = 'a credential name of 1 character'; Mutate = { param($m1) $m1['adminCredentialName'] = 'c' } }
        @{ Name = 'a credential name of 127 characters'; Mutate = { param($m1) $m1['adminCredentialName'] = ('c' * 127) } }
        @{ Name = 'an empty vault id and an empty credential name (not set)'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = ''; $m1['adminCredentialName'] = '' } }
        @{ Name = 'no vault id and no credential name'; Mutate = { param($m1) $m1.Remove('adminCredentialVaultId'); $m1.Remove('adminCredentialName') } }
        @{ Name = 'every option together'; Mutate = { param($m1) $m1['osFamilies'] = @('windows', 'linux'); $m1['lab'] = 'lab-1'; $m1['addOns'] = @(); $m1['securityType'] = 'standard' } }
    )
    $script:TagRefusal = @(
        @{ Name = 'no tags'; Key = ''; Mutate = { param($m1) $m1.Remove('tags') } }
        @{ Name = 'tags that are null'; Key = ''; Mutate = { param($m1) $m1['tags'] = $null } }
        @{ Name = 'tags that are text'; Key = ''; Mutate = { param($m1) $m1['tags'] = 'text' } }
        @{ Name = 'tags that are a list'; Key = ''; Mutate = { param($m1) $m1['tags'] = @('forge-owner') } }
        @{ Name = 'an empty value'; Key = 'forge-owner'; Mutate = { param($m1) $m1['tags']['forge-owner'] = '' } }
        @{ Name = 'a value of 257 characters'; Key = 'forge-cell-id'; Mutate = { param($m1) $m1['tags']['forge-cell-id'] = ('v' * 257) } }
        @{ Name = 'a value that is a number'; Key = 'forge-cost-center'; Mutate = { param($m1) $m1['tags']['forge-cost-center'] = 5 } }
        @{ Name = 'a value that is null'; Key = 'forge-partner-name'; Mutate = { param($m1) $m1['tags']['forge-partner-name'] = $null } }
        @{ Name = 'a key that does not belong'; Key = 'forge-extra'; Mutate = { param($m1) $m1['tags']['forge-extra'] = 'x' } }
        @{ Name = 'a key that does not belong and is not safe to show'; Key = ''; Mutate = { param($m1) $m1['tags']['a key with spaces'] = 'x' } }
        @{ Name = 'a key in another letter case (the key of the twelve is then missing)'; Key = 'forge-owner'; Mutate = { param($m1) $m1['tags'].Remove('forge-owner'); $m1['tags']['Forge-Owner'] = 'x' } }
    )
    $script:SshKeyAccepted = @(
        @{ Name = 'ssh-ed25519'; Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0FakeKeyForTestsOnly' }
        @{ Name = 'ssh-rsa with a comment'; Key = 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDFakeKeyForTestsOnly+/= user@host' }
        @{ Name = 'ecdsa-sha2-nistp256'; Key = 'ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTY=' }
        @{ Name = 'ecdsa-sha2-nistp384'; Key = 'ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQ=' }
        @{ Name = 'ecdsa-sha2-nistp521'; Key = 'ecdsa-sha2-nistp521 AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1MjE=' }
        @{ Name = 'a comment with spaces'; Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0 my laptop (work)' }
        @{ Name = 'a comment that says private in lower case'; Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0 me@private-host' }
    )
    $script:SshKeyRefused = @(
        @{ Name = 'a key with a trailing line feed'; Key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0`n" }
        @{ Name = 'a key with a trailing carriage return'; Key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0`r" }
        @{ Name = 'two lines'; Key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0`nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo1" }
        @{ Name = 'a leading space'; Key = ' ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0' }
        @{ Name = 'a type in capitals'; Key = 'SSH-ED25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0' }
        @{ Name = 'a type that is not accepted (ssh-dss)'; Key = 'ssh-dss AAAAB3NzaC1kc3MAAACBAFakeKey' }
        @{ Name = 'a certificate type'; Key = 'ssh-rsa-cert-v01@openssh.com AAAAHHNzaC1yc2EtY2VydC12MDFAb3BlbnNzaC5jb20AAAAg' }
        @{ Name = 'a type that is a prefix of another word'; Key = 'ssh-rsaX AAAAB3NzaC1yc2E' }
        @{ Name = 'a key without a blob'; Key = 'ssh-ed25519' }
        @{ Name = 'a key with a space and no blob'; Key = 'ssh-ed25519 ' }
        @{ Name = 'a blob with an invalid character'; Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA!OO0' }
        @{ Name = 'a blob with a zero-width space'; Key = ('ssh-ed25519 AAAAC3NzaC1lZDI1NTE5' + [char]0x200B + 'AAAAIOo0') }
        @{ Name = 'a blob with a soft hyphen'; Key = ('ssh-ed25519 AAAAC3NzaC1lZDI1NTE5' + [char]0x00AD + 'AAAAIOo0') }
        @{ Name = 'a blob with four padding characters'; Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5====' }
        @{ Name = 'a type of the cert family with the word PRIVATE in the comment'; Key = ('ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0 -----BEGIN OPENSSH ' + 'PRIVATE KEY-----') }
        @{ Name = 'the word PRIVATE in the blob position'; Key = 'ssh-rsa PRIVATE' }
        @{ Name = 'a comment with a tab'; Key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0 a`tb" }
        @{ Name = 'a comment with a null character'; Key = ('ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0 a' + [char]0 + 'b') }
        @{ Name = 'a private key block'; Key = ('-----BEGIN OPENSSH ' + 'PRIVATE KEY-----') }
        @{ Name = 'an empty text'; Key = '' }
    )
    $script:ComputerNameRunId = @(
        @{ RunId = 'run-1'; Hash = '4e65d3fb' }
        @{ RunId = 'a'; Hash = 'ca978112' }
        @{ RunId = 'abc'; Hash = 'ba7816bf' }
    )
    $script:BadRunId = @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = '41 characters'; Value = ('a' * 41) }
        @{ Name = 'an upper-case letter'; Value = 'Run-1' }
        @{ Name = 'a leading hyphen'; Value = '-run' }
        @{ Name = 'a trailing line feed'; Value = "run-1`n" }
        @{ Name = 'a zero-width space'; Value = ('run' + [char]0x200B) }
        @{ Name = 'a soft hyphen'; Value = ('ru' + [char]0x00AD + 'n') }
        @{ Name = 'an underscore'; Value = 'run_1' }
        @{ Name = 'a full-width digit'; Value = ('run-' + [char]0xFF11) }
    )
    $script:BadRegion = @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = '2 characters'; Value = 'we' }
        @{ Name = '31 characters'; Value = ('w' * 31) }
        @{ Name = 'a capital letter'; Value = 'WestEurope' }
        @{ Name = 'a leading digit'; Value = '1west' }
        @{ Name = 'a trailing line feed'; Value = "westeurope`n" }
        @{ Name = 'a hyphen'; Value = 'west-europe' }
        @{ Name = 'a zero-width space'; Value = ('west' + [char]0x200B) }
    )
    $script:BadTtl = @(
        @{ Name = '0'; Value = 0 }
        @{ Name = '20161'; Value = 20161 }
        @{ Name = '-5'; Value = -5 }
        @{ Name = 'text'; Value = '480' }
        @{ Name = 'a fraction'; Value = 480.5 }
        @{ Name = 'a boolean'; Value = $true }
        @{ Name = 'null'; Value = $null }
    )
    $script:CreateNameRefusal = @(
        @{ Name = 'the name of another run'; Value = 'rg-forge-dt-16c-run-2'; Detail = 'group-name' }
        @{ Name = 'the prefix alone'; Value = 'rg-forge-dt-16c-'; Detail = 'group-name' }
        @{ Name = 'the derived name in capitals'; Value = 'RG-FORGE-DT-16C-RUN-1'; Detail = 'group-name' }
        @{ Name = 'the derived name with a trailing line feed'; Value = "rg-forge-dt-16c-run-1`n"; Detail = 'group-name' }
        @{ Name = 'the derived name with a zero-width space'; Value = ('rg-forge-dt-16c-run-1' + [char]0x200B); Detail = 'group-name' }
        @{ Name = 'an allowed prefix that is not the derived name'; Value = 'rg-forge-dt-run-1'; Detail = 'group-name' }
        @{ Name = 'the vtwin prefix'; Value = 'rg-forge-vtwin-run-1'; Detail = 'group-name' }
        @{ Name = 'the name of the disposable source role'; Value = 'rg-forge-dt-16c-src-run-1'; Detail = 'group-name' }
        @{ Name = 'an empty name'; Value = ''; Detail = 'group-name' }
        @{ Name = 'a name of the source cell group'; Value = 'rg-src-1'; Detail = 'source-group' }
    )
    $script:AdoptName = @(
        @{ Name = 'the vtwin prefix'; Value = 'rg-forge-vtwin-run-1'; Mode = 'adopt'; Detail = '' }
        @{ Name = 'the dt prefix'; Value = 'rg-forge-dt-run-1'; Mode = 'adopt'; Detail = '' }
        @{ Name = 'the derived name'; Value = 'rg-forge-dt-16c-run-1'; Mode = 'adopt'; Detail = '' }
        @{ Name = 'a prefix in capitals'; Value = 'RG-FORGE-DT-x'; Mode = 'adopt'; Detail = '' }
        @{ Name = 'a name of 90 characters'; Value = ('rg-forge-dt-' + ('x' * 78)); Mode = 'adopt'; Detail = '' }
        @{ Name = 'a name without an allowed prefix'; Value = 'rg-other'; Mode = ''; Detail = 'prefix' }
        @{ Name = 'the prefix alone'; Value = 'rg-forge-dt-'; Mode = ''; Detail = 'prefix' }
        @{ Name = 'a prefix that is only similar'; Value = 'rg-forge-dtx-1'; Mode = ''; Detail = 'prefix' }
        @{ Name = 'a protected group'; Value = 'rg-forge-cell-1'; Mode = ''; Detail = 'prefix' }
        @{ Name = 'a name of 91 characters'; Value = ('rg-forge-dt-' + ('x' * 79)); Mode = ''; Detail = 'group-name' }
        @{ Name = 'a name with a trailing line feed'; Value = "rg-forge-dt-run-1`n"; Mode = ''; Detail = 'group-name' }
        @{ Name = 'a name with a slash'; Value = 'rg-forge-dt-run/1'; Mode = ''; Detail = 'group-name' }
        @{ Name = 'a name with a trailing period'; Value = 'rg-forge-dt-run-1.'; Mode = ''; Detail = 'group-name' }
    )
    $script:ConflictDetail = @(
        @{ Detail = 'source-group' }
        @{ Detail = 'group-name' }
        @{ Detail = 'prefix' }
        @{ Detail = 'no-run-tag' }
        @{ Detail = 'other-run' }
        @{ Detail = 'group-unreadable' }
    )
    $script:PlanMutation = @(
        @{ Name = 'schemaVersion 2'; Error = 'schema'; Mutate = { param($m3) $m3['schemaVersion'] = 2 } }
        @{ Name = 'a member that the schema does not name'; Error = 'schema'; Mutate = { param($m3) $m3['extra'] = 1 } }
        @{ Name = 'a source member that says something else'; Error = 'schema'; Mutate = { param($m3) $m3['source'] = 'live' } }
        @{ Name = 'no group'; Error = 'schema'; Mutate = { param($m3) $m3.Remove('group') } }
        @{ Name = 'a group mode that is neither create nor adopt'; Error = 'schema'; Mutate = { param($m3) $m3['group']['mode'] = 'reuse' } }
        @{ Name = 'a created group whose name is outside the pattern'; Error = 'schema'; Mutate = { param($m3) $m3['group']['name'] = 'rg-other' } }
        @{ Name = 'a created group whose name has the prefix of the dt groups and not the 16c one'; Error = 'schema'; Mutate = { param($m3) $m3['group']['name'] = 'rg-forge-dt-x' } }
        @{ Name = 'a run id of 41 characters'; Error = 'schema'; Mutate = { param($m3) $m3['runId'] = ('a' * 41) } }
        @{ Name = 'a run id with a trailing line feed'; Error = 'schema'; Mutate = { param($m3) $m3['runId'] = "run-1`n" } }
        @{ Name = 'tags without drillId'; Error = 'schema'; Mutate = { param($m3) $m3['tags'].Remove('drillId') } }
        @{ Name = 'a tag value of 257 characters'; Error = 'schema'; Mutate = { param($m3) $m3['tags']['forge-owner'] = ('v' * 257) } }
        @{ Name = 'a tag name that looks like a secret'; Error = 'schema'; Mutate = { param($m3) $m3['tags']['db-Password'] = 'x' } }
        @{ Name = 'a subnet with default outbound access on'; Error = 'schema'; Mutate = { param($m3) $m3['network']['vnets'][0]['subnets'][0]['defaultOutboundAccess'] = $true } }
        @{ Name = 'a subnet without defaultOutboundAccess'; Error = 'schema'; Mutate = { param($m3) $m3['network']['vnets'][0]['subnets'][0].Remove('defaultOutboundAccess') } }
        @{ Name = 'a route to the Internet'; Error = 'schema'; Mutate = { param($m3) $m3['network']['routeTables'][0]['routes'][0]['nextHopType'] = 'Internet' } }
        @{ Name = 'an appliance route without an address'; Error = 'schema'; Mutate = { param($m3) $m3['network']['routeTables'][0]['routes'][5]['nextHopIp'] = $null } }
        @{ Name = 'a None route with an address'; Error = 'schema'; Mutate = { param($m3) $m3['network']['routeTables'][0]['routes'][0]['nextHopIp'] = '192.0.2.4' } }
        @{ Name = 'a security rule with no sources'; Error = 'schema'; Mutate = { param($m3) $m3['network']['securityGroups'][0]['rules'][0]['sources'] = @() } }
        @{ Name = 'a security rule with a direction that does not exist'; Error = 'schema'; Mutate = { param($m3) $m3['network']['securityGroups'][0]['rules'][0]['direction'] = 'Sideways' } }
        @{ Name = 'an add-on'; Error = 'schema'; Mutate = { param($m3) $m3['addOns'] = @(@{ name = 'x' }) } }
        @{ Name = 'a flavor that is neither handwritten nor avm'; Error = 'schema'; Mutate = { param($m3) $m3['flavor'] = 'bicep' } }
        @{ Name = 'a guardrails member that looks like a secret'; Error = 'schema'; Mutate = { param($m3) $m3['guardrails'] = @{ mySecret = 1 } } }
        @{ Name = 'a Windows shell with ssh auth'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][1]['auth'] = @{ kind = 'ssh' } } }
        @{ Name = 'a Linux shell with a Key Vault reference'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][0]['auth'] = $m3['compute']['shells'][1]['auth'] } }
        @{ Name = 'a shell auth that carries a password'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][1]['auth']['adminPassword'] = 'x' } }
        @{ Name = 'a Linux shell whose ssh auth carries a password'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][0]['auth']['adminPassword'] = 'x' } }
        @{ Name = 'seven shells'; Error = 'schema'; Mutate = { param($m3) $shells = @($m3['compute']['shells']); $m3['compute']['shells'] = @($shells + $shells + $shells + $shells[0]) } }
        @{ Name = 'a shell without forge-os-family'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][0]['tags'].Remove('forge-os-family') } }
        @{ Name = 'a shell size that is not a size'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][0]['size'] = 'D4s' } }
        @{ Name = 'a shell security type that does not exist'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][0]['securityType'] = 'Trusted' } }
        @{ Name = 'a shell subnet reference without a slash'; Error = 'schema'; Mutate = { param($m3) $m3['compute']['shells'][0]['subnetRef'] = 'subnet-2' } }
        @{ Name = 'an omitted item of a kind that is not in the list'; Error = 'schema'; Mutate = { param($m3) $m3['omitted'] += @{ kind = 'gateway'; ref = 'gw'; reason = 'peering' } } }
        @{ Name = 'a substituted item with a reason that is not in the list'; Error = 'schema'; Mutate = { param($m3) $m3['substituted'][0]['reason'] = 'because' } }
        @{ Name = 'an added item with a reason that is not in the list'; Error = 'schema'; Mutate = { param($m3) $m3['added'][0]['reason'] = 'because' } }
        @{ Name = 'a subnet that names a security group that is not in the plan'; Error = 'reference:nsg'; Mutate = { param($m3) $m3['network']['vnets'][0]['subnets'][0]['nsg'] = 'nsg-missing' } }
        @{ Name = 'a subnet that names a route table that is not in the plan'; Error = 'reference:route-table'; Mutate = { param($m3) $m3['network']['vnets'][0]['subnets'][0]['routeTable'] = 'rt-missing' } }
        @{ Name = 'a zone that links a network that is not in the plan'; Error = 'reference:zone-link'; Mutate = { param($m3) $m3['network']['privateDnsZones'][0]['linkedVnets'] = @('vnet-missing') } }
        @{ Name = 'a shell in a subnet that is not in the plan'; Error = 'reference:subnet-ref'; Mutate = { param($m3) $m3['compute']['shells'][0]['subnetRef'] = 'vnet-1/subnet-missing' } }
        @{ Name = 'two networks of one name that differ in case'; Error = 'duplicate:network'; Mutate = { param($m3) $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $m3['network']['vnets'][0] -Depth 20) -AsHashtable; $copy['name'] = 'VNET-1'; $m3['network']['vnets'] += $copy } }
        @{ Name = 'two security groups of one name'; Error = 'duplicate:security-group'; Mutate = { param($m3) $m3['network']['securityGroups'] += $m3['network']['securityGroups'][0] } }
        @{ Name = 'two route tables of one name'; Error = 'duplicate:route-table'; Mutate = { param($m3) $m3['network']['routeTables'] += $m3['network']['routeTables'][0] } }
        @{ Name = 'two zones of one name'; Error = 'duplicate:zone'; Mutate = { param($m3) $m3['network']['privateDnsZones'] += $m3['network']['privateDnsZones'][0] } }
        @{ Name = 'two rules of one name'; Error = 'duplicate:rule,rule-priority'; Mutate = { param($m3) $m3['network']['securityGroups'][0]['rules'] += $m3['network']['securityGroups'][0]['rules'][0] } }
        @{ Name = 'two rules with one direction and priority'; Error = 'rule-priority'; Mutate = { param($m3) $m3['network']['securityGroups'][0]['rules'][1]['priority'] = 100 } }
        @{ Name = 'two routes of one name'; Error = 'duplicate:route'; Mutate = { param($m3) $m3['network']['routeTables'][0]['routes'][1]['name'] = 'route-1' } }
        @{ Name = 'two subnets of one name (the shells then lose theirs)'; Error = 'duplicate:subnet,reference:subnet-ref'; Mutate = { param($m3) $m3['network']['vnets'][0]['subnets'][1]['name'] = 'subnet-1' } }
        @{ Name = 'two shells of one name'; Error = 'duplicate:shell'; Mutate = { param($m3) $m3['compute']['shells'] += $m3['compute']['shells'][0] } }
        @{ Name = 'a Windows computer name of 16 characters'; Error = 'computer-name'; Mutate = { param($m3) $m3['compute']['shells'][1]['name'] = 'tw-4e65d3fb-1abc'; foreach ($item in $m3['added']) { $item['ref'] = $item['ref'].Replace('tw-4e65d3fb-1', 'tw-4e65d3fb-1abc') } } }
        @{ Name = 'a drillId that is not the run id'; Error = 'tags:run-id'; Mutate = { param($m3) $m3['tags']['drillId'] = 'run-2' } }
        @{ Name = 'a forge-drill-id that is not the run id'; Error = 'tags:run-id'; Mutate = { param($m3) $m3['tags']['forge-drill-id'] = 'run-2' } }
        @{ Name = 'a ttl that is not a number'; Error = 'tags:ttl'; Mutate = { param($m3) $m3['tags']['forge-ttl-minutes'] = 'abc' } }
        @{ Name = 'a ttl above 20160'; Error = 'tags:ttl'; Mutate = { param($m3) $m3['tags']['forge-ttl-minutes'] = '20161' } }
        @{ Name = 'an expiry that is not a second in UTC'; Error = 'tags:expires,tags:shell-run'; Mutate = { param($m3) $m3['tags']['forge-expires-utc'] = '2026-11-12' } }
        @{ Name = 'a shell with another expiry'; Error = 'tags:shell-run'; Mutate = { param($m3) $m3['compute']['shells'][0]['tags']['forge-expires-utc'] = '2026-11-13T18:00:00Z' } }
        @{ Name = 'a shell with another run id'; Error = 'tags:shell-run'; Mutate = { param($m3) $m3['compute']['shells'][0]['tags']['drillId'] = 'run-2' } }
        @{ Name = 'a shell with another ForgeTag'; Error = 'tags:shell-forge-tags'; Mutate = { param($m3) $m3['compute']['shells'][0]['tags']['forge-owner'] = 'someone-else' } }
        @{ Name = 'a shell whose family tag is the other family'; Error = 'tags:shell-os-family'; Mutate = { param($m3) $m3['compute']['shells'][0]['tags']['forge-os-family'] = 'windows' } }
        @{ Name = 'an added item that is missing'; Error = 'added:mismatch'; Mutate = { param($m3) $m3['added'] = @($m3['added'][0..($m3['added'].Count - 2)]) } }
        @{ Name = 'an added item that nobody planned'; Error = 'added:mismatch'; Mutate = { param($m3) $m3['added'] += @{ kind = 'disk'; ref = 'other-osdisk'; reason = 'compute-shell' } } }
        @{ Name = 'an added identity that the plan does not name'; Error = 'added:mismatch'; Mutate = { param($m3) $m3['added'][0]['ref'] = 'id-twin-other' } }
        @{ Name = 'a created group whose name is that of another run'; Error = 'group-name'; Mutate = { param($m3) $m3['group']['name'] = 'rg-forge-dt-16c-run-2' } }
        @{ Name = 'an appliance route outside the twin address space'; Error = 'isolation:route-next-hop'; Mutate = { param($m3) $m3['network']['routeTables'][0]['routes'][5]['nextHopIp'] = '198.51.100.4' } }
    )
    # The data key is Expect, not Error: a variable of that name would shadow the automatic variable of PowerShell.
    $script:PlanMutation = @($script:PlanMutation | ForEach-Object { @{ Name = $_.Name; Expect = $_.Error; Mutate = $_.Mutate } })
    $fixtureRoot = Join-Path $PSScriptRoot '..' '..' 'twin-fidelity' 'fixtures' 'plan'
    $script:PlanFixture = @(Get-ChildItem -LiteralPath $fixtureRoot -Filter '*.json' -File | Sort-Object Name | ForEach-Object { @{ Name = $_.BaseName; Path = $_.FullName } })
    $script:InvalidFixture = @(
        @{ Name = 'unknown-next-hop'; Fix = { param($m3) $m3['network']['routeTables'][0]['routes'][0]['nextHopType'] = 'None' } }
        @{ Name = 'removed-next-hop'; Fix = { param($m3) $m3['network']['routeTables'][0]['routes'][0]['nextHopType'] = 'None' } }
        @{ Name = 'add-ons'; Fix = { param($m3) $m3['addOns'] = @() } }
        @{ Name = 'secret-member'; Fix = { param($m3) $m3.Remove('guardrails') } }
        @{ Name = 'public-subnet'; Fix = { param($m3) $m3['network']['vnets'][0]['subnets'][0]['defaultOutboundAccess'] = $false } }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:TopologyDir = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'topology'
    $script:ModulePath = Join-Path $script:Lib 'TwinBuilder.psm1'
    $script:TagName = @('forge-environment', 'forge-owner', 'forge-cost-center', 'forge-customer-id', 'forge-cell-type', 'forge-cell-id', 'forge-data-residency', 'forge-classification-level', 'forge-immutability-policy', 'forge-deployment-model', 'forge-partner-name', 'forge-created-date')
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'twin-plan.schema.json'
    # No -Force on any import: a Mock in the scope of a shared module is kept, and another file may hold the same modules.
    Import-Module (Join-Path $script:Lib 'ScanJson.psm1')
    Import-Module (Join-Path $script:Lib 'ForgeRunTag.psm1')
    Import-Module (Join-Path $script:Lib 'TopologyReader.psm1')
    Import-Module (Join-Path $script:Lib 'IsolatedReip.psm1')
    Import-Module (Join-Path $script:Lib 'TwinStack.psm1')
    Import-Module $script:ModulePath
    $script:Module = Get-Module -Name 'TwinBuilder'

    $script:Now = [datetime]::new(2026, 11, 12, 10, 0, 0, [System.DateTimeKind]::Utc)
    $script:VaultId = '/subscriptions/{0}/resourceGroups/rg-kv/providers/Microsoft.KeyVault/vaults/kv-twin1' -f [guid]::NewGuid().ToString()
    $script:SshKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0FakeKeyForTestsOnly twin@test'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'plan'
    $script:PlaceholderVaultId = '/subscriptions/<subscription-id>/resourceGroups/rg-kv/providers/Microsoft.KeyVault/vaults/kv-twin1'

    # What the leak check finds in a plan fixture. An address of the three RFC 5737 documentation ranges is the address space of the twin and is allowed (the check reads every IPv4 address as a leak);
    # every other address stays a leak.
    function Get-PlanFixtureLeak {
        param([Parameter(Mandatory)][string]$Text)
        $leak = @(Get-FixtureLeak -Text $Text)
        $outside = @([regex]::Matches($Text, '(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9.])') | Where-Object { $_.Value -notmatch '\A(?:192\.0\.2|198\.51\.100|203\.0\.113)\.[0-9]{1,3}\z' })
        if ($outside.Count -eq 0) { $leak = @($leak | Where-Object { $_ -cne 'IPv4 address' }) }
        $leak
    }

    function New-TestTopology {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:TopologyDir 'expected-topology.json'))) -Depth 30
    }

    function New-TestTag {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        [ordered]@{
            'forge-environment' = 'dev'; 'forge-owner' = 'owner-1'; 'forge-cost-center' = 'cc-1'; 'forge-customer-id' = 'customer-1'; 'forge-cell-type' = 'validation-twin'; 'forge-cell-id' = 'cell-1'
            'forge-data-residency' = 'eu'; 'forge-classification-level' = 'internal'; 'forge-immutability-policy' = 'none'; 'forge-deployment-model' = 'standalone'; 'forge-partner-name' = 'none'; 'forge-created-date' = '2026-11-12T10:00:00Z'
        }
    }

    # The options as the orchestrator hands them over: the defaults of the descriptor (the images, the size, the shells per family, the security type) merged with what the manifest sets (tags, the Key Vault pair).
    function New-TestOption {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([scriptblock]$Mutate)
        $option = [ordered]@{
            shellSize              = 'Standard_D4s_v5'
            shellsPerOsFamily      = 1
            securityType           = 'trustedLaunch'
            images                 = [ordered]@{
                linux   = [ordered]@{ publisher = 'Canonical'; offer = '0001-com-ubuntu-server-jammy'; sku = '22_04-lts-gen2'; version = 'latest'; hyperVGeneration = 'V2' }
                windows = [ordered]@{ publisher = 'MicrosoftWindowsServer'; offer = 'WindowsServer'; sku = '2022-datacenter-azure-edition'; version = 'latest'; hyperVGeneration = 'V2' }
            }
            adminCredentialVaultId = $script:VaultId
            adminCredentialName    = 'twin-admin'
            tags                   = New-TestTag
        }
        if ($null -ne $Mutate) { & $Mutate $option }
        $option
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([hashtable]$Override = @{})
        $context = [ordered]@{ RunId = 'run-1'; Region = 'westeurope'; TwinRg = 'rg-forge-dt-16c-run-1'; SourceCellRg = 'rg-src-1'; Extension = [pscustomobject]@{ TtlMinutes = 480 } }
        foreach ($key in $Override.Keys) { $context[$key] = $Override[$key] }
        [pscustomobject]$context
    }

    # One call of the builder with the baseline of these tests; a test names only what it changes.
    function Invoke-TestPlan {
        param(
            [object]$Topology,
            [object]$Option,
            [object]$Context,
            [string]$GroupState = 'absent',
            [string]$GroupDetail = '',
            [string]$Flavor = 'handwritten',
            [datetime]$At = $script:Now
        )
        if ($null -eq $Topology) { $Topology = New-TestTopology }
        if ($null -eq $Option) { $Option = New-TestOption }
        if ($null -eq $Context) { $Context = New-TestContext }
        $arguments = @{ Topology = $Topology; Context = $Context; Options = $Option; GroupState = $GroupState; Now = $At; Flavor = $Flavor }
        if ($GroupDetail.Length -gt 0) { $arguments['GroupDetail'] = $GroupDetail }
        New-TwinPlan @arguments
    }

    function Get-PlanJson {
        param([Parameter(Mandatory)]$Value)
        ConvertTo-ScanJson -InputObject $Value -Depth 20
    }

    function Get-Sha256Prefix {
        # Independent of the module: the first 8 hex characters of the SHA-256 of the UTF-8 bytes of a text.
        param([Parameter(Mandatory)][string]$Text)
        $bytes = [System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
        (($bytes | ForEach-Object { $_.ToString('x2', [System.Globalization.CultureInfo]::InvariantCulture) }) -join '').Substring(0, 8)
    }

    # A plan as a table that a test can change. A date-looking text of a tag is protected on the way in and restored on the way out, because ConvertFrom-Json would turn it into a date and the round trip
    # would write another text.
    function ConvertTo-PlanTable {
        param([Parameter(Mandatory)]$Plan)
        $text = [regex]::Replace((Get-PlanJson -Value $Plan), '"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)"', '"D$1"')
        ConvertFrom-Json -InputObject $text -AsHashtable -Depth 30
    }
    function ConvertFrom-PlanTable {
        param([Parameter(Mandatory)]$Table)
        $text = ConvertTo-Json -InputObject $Table -Depth 30
        [regex]::Replace($text, '"D([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)"', '"$1"')
    }

    # ---- the topology of a test: the expected topology (a Linux vm-1 in the delegated subnet-1, a Windows vm-2 in subnet-2) and what a test adds to it ----
    function Get-TestSubnetId {
        param([Parameter(Mandatory)]$Topology, [Parameter(Mandatory)][string]$Subnet)
        '{0}/subnets/{1}' -f $Topology.networks[0].id, $Subnet
    }
    function Add-TestSubnet {
        param([Parameter(Mandatory)]$Topology, [Parameter(Mandatory)][string]$Name, [string]$Prefix = '192.0.2.96/27', [string[]]$Delegation = @(), [bool]$Platform = $false)
        $Topology.networks[0].subnets = @($Topology.networks[0].subnets) + [pscustomobject]@{ name = $Name; prefixes = @($Prefix); delegations = $Delegation; serviceEndpoints = @(); defaultOutboundAccess = $null; nsgRef = $null; routeTableRef = $null; platform = $Platform }
    }
    function Clear-TestMachine {
        param([Parameter(Mandatory)]$Topology)
        $Topology.compute = @()
        $Topology.nics = @()
    }
    # One machine with one network interface for each subnet name given (an empty name is an interface without a subnet).
    function Add-TestMachine {
        param([Parameter(Mandatory)]$Topology, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Family, [string[]]$SubnetName = @())
        $base = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft'
        $machineId = "$base.Compute/virtualMachines/$Name"
        $Topology.compute = @($Topology.compute) + [pscustomobject]@{ id = $machineId; name = $Name; osFamily = $Family; size = 'Standard_D2s_v5'; securityType = $null; zones = @() }
        $index = 0
        foreach ($each in $SubnetName) {
            $index++
            $reference = $(if ($each.Length -gt 0) { Get-TestSubnetId -Topology $Topology -Subnet $each } else { $null })
            $Topology.nics = @($Topology.nics) + [pscustomobject]@{ id = "$base.Network/networkInterfaces/$Name-nic$index"; name = "$Name-nic$index"; subnetRef = $reference; hasPublicAddress = $false; vmRef = $machineId }
        }
    }
    function Get-ShellSubnet {
        param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$Family)
        (@($Result.Plan.compute.shells | Where-Object { $_.osFamily -ceq $Family } | ForEach-Object { $_.subnetRef }) -join ',')
    }

    # The paths of the members and values of a tree that look like a secret: a name with password, secret, token, connectionstring, accountkey, sastoken, privatekey or key, and a value that looks like a key block,
    # a connection string, a signature or a long base64 text. The names in -AllowedPath are the one exception.
    function Find-SecretShape {
        param([AllowNull()]$Value, [string]$Path = '$', [string[]]$AllowedPath = @())
        $nameRx = '(?i)password|secret|token|connectionstring|accountkey|sastoken|privatekey|key'
        $valueRx = '(?i)-----BEGIN|AccountKey=|SharedAccessSignature|[?&]sig=|password=|pwd=|[A-Za-z0-9+/]{60,}={0,2}'
        if ($null -eq $Value) { return }
        if ($Value -is [string]) { if ([regex]::IsMatch($Value, $valueRx)) { $Path }; return }
        if ($Value -is [System.ValueType]) { return }
        if ($Value -is [System.Collections.IDictionary]) { $pairs = @($Value.GetEnumerator() | ForEach-Object { , @($_.Key, $_.Value) }) }
        elseif ($Value -is [System.Collections.IEnumerable]) { $index = 0; foreach ($item in $Value) { Find-SecretShape -Value $item -Path ('{0}[{1}]' -f $Path, $index) -AllowedPath $AllowedPath; $index++ }; return }
        else { $pairs = @($Value.PSObject.Properties | ForEach-Object { , @($_.Name, $_.Value) }) }
        foreach ($pair in $pairs) {
            $childPath = '{0}.{1}' -f $Path, $pair[0]
            if ([regex]::IsMatch([string]$pair[0], $nameRx) -and $AllowedPath -cnotcontains $childPath) { $childPath; continue }
            Find-SecretShape -Value $pair[1] -Path $childPath -AllowedPath $AllowedPath
        }
    }

    # A catalog root of its own with one stage-module descriptor avm-blocks (a copy of the descriptor of topology-reader with another id), for Get-TwinFlavor.
    function New-StandInCatalog {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][string]$Root, [string]$Id = 'avm-blocks', [string]$Maturity = 'ga')
        $folder = Join-Path $Root 'stage-modules' 'deploy'
        [void][System.IO.Directory]::CreateDirectory($folder)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'topology-reader.json'))
        $text = $text.Replace('"id": "topology-reader"', ('"id": "{0}"' -f $Id)).Replace('"script": "topology-reader.ps1"', ('"script": "{0}.ps1"' -f $Id)).Replace('"maturity": "ga"', ('"maturity": "{0}"' -f $Maturity))
        [System.IO.File]::WriteAllText((Join-Path $folder ($Id + '.json')), $text, [System.Text.UTF8Encoding]::new($false))
    }

    # ---- the scans: the syntax tree of a file, with the planted text of the tests below ----
    function ConvertTo-ScanTree {
        param([Parameter(Mandatory)][string]$Text)
        $tokens = $null; $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
        $tree
    }
    function Find-CommandCall {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$NamePattern)
        $Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
            Where-Object { $_.GetCommandName() -match $NamePattern } |
            ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Name = $_.GetCommandName() } }
    }
    function Find-ForbiddenLibraryCall {
        param([Parameter(Mandatory)]$Tree)
        @(Find-CommandCall -Tree $Tree -NamePattern '^(?i:az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex|Start-Job|Start-ThreadJob|Invoke-Command|Invoke-ScanAz[A-Za-z]*|Invoke-Twin[A-Za-z]*|New-TwinStack|Remove-TwinStack|Write-Host)$')
    }
    function Find-TagLiteral {
        # The string literals of a syntax tree that hold the name of the role tag or of the lab tag (the text is built here so that this file holds neither name).
        param([Parameter(Mandatory)]$Tree)
        $role = 'forge-' + 'role'
        $lab = 'forge-' + 'lab'
        $strings = $Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true)
        @($strings | Where-Object { $_.Value.Contains($role) -or $_.Value.Contains($lab) } | ForEach-Object { $_.Extent.StartLineNumber })
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'TwinBuilder.psm1: the module and its scans' {
    It 'exports exactly the nine functions of the builder' {
        $names = [string[]]@((Get-Command -Module TwinBuilder).Name)
        [array]::Sort($names, [System.StringComparer]::Ordinal)
        ($names -join ',') | Should -BeExactly 'ConvertTo-TwinBicepParameters,Get-TwinComputeShell,Get-TwinComputerName,Get-TwinFlavor,New-TwinPlan,Test-TwinBuilderOption,Test-TwinGroupName,Test-TwinPlan,Test-TwinSshPublicKey'
    }

    It 'starts no process and makes no REST call, calls nothing of TwinStack.psm1 and writes no host output' {
        $tree = ConvertTo-ScanTree -Text ([System.IO.File]::ReadAllText($script:ModulePath))
        @(Find-ForbiddenLibraryCall -Tree $tree) | Should -HaveCount 0
    }

    It 'finds a planted process start, REST call and call of TwinStack (control)' {
        $tree = ConvertTo-ScanTree -Text "az bicep build --file x`nInvoke-RestMethod -Uri x`nStart-Process x`nNew-TwinStack -Plan x`nInvoke-ScanAzRest -Uri x`nWrite-Host x"
        @(Find-ForbiddenLibraryCall -Tree $tree) | Should -HaveCount 6
    }

    It 'imports nothing of the Azure door and only the four modules that it names' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match 'ScanEngine'
        $text | Should -Not -Match 'Invoke-ScanAz'
        $imports = @([regex]::Matches($text, "(?m)^Import-Module \(Join-Path \`$PSScriptRoot '([^']+)'\)") | ForEach-Object { $_.Groups[1].Value })
        ($imports -join ',') | Should -BeExactly 'ScanJson.psm1,ForgeRunTag.psm1,StageProfile.psm1,IsolatedReip.psm1'
    }

    It 'holds no string literal with the name of the role tag or of the lab tag, and no mention of either in a comment' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        @(Find-TagLiteral -Tree (ConvertTo-ScanTree -Text $text)) | Should -HaveCount 0
        $text.Contains('forge-' + 'role') | Should -BeFalse
        $text.Contains('forge-' + 'lab') | Should -BeFalse
    }

    It 'finds a planted literal of the role tag and of the lab tag (control)' {
        $tree = ConvertTo-ScanTree -Text ("`$a = '" + 'forge-' + "role'`n`$b = `"" + 'forge-' + "lab`"`n`$c = 'drillId'")
        @(Find-TagLiteral -Tree $tree) | Should -HaveCount 2
    }

    It 'is ASCII, which the Bicep side and the stage-module catalog rely on' {
        $bytes = [System.IO.File]::ReadAllBytes($script:ModulePath)
        @($bytes | Where-Object { $_ -gt 127 }) | Should -HaveCount 0
    }

    It 'approves the three sizes and no other' {
        $size = & $script:Module { , [string[]]@($script:ApprovedSizeSet | Sort-Object -CaseSensitive) }
        ($size -join ',') | Should -BeExactly 'Standard_D16s_v5,Standard_D4s_v5,Standard_D8s_v5'
    }
}

Describe 'Test-TwinBuilderOption: the options are checked by name, type and range' {
    It 'accepts the baseline and returns the checked values' {
        $result = Test-TwinBuilderOption -Options (New-TestOption)
        $result.Valid | Should -BeTrue
        $result.Reason | Should -BeNullOrEmpty
        $result.Detail | Should -BeNullOrEmpty
        $result.Key | Should -BeNullOrEmpty
        $option = $result.Option
        $option.ShellSize | Should -BeExactly 'Standard_D4s_v5'
        $option.ShellsPerOsFamily | Should -Be 1
        $option.SecurityType | Should -BeExactly 'TrustedLaunch'
        @($option.OsFamily) | Should -HaveCount 0
        $option.Lab | Should -BeNullOrEmpty
        $option.VaultId | Should -BeExactly $script:VaultId
        $option.CredentialName | Should -BeExactly 'twin-admin'
        ($option.Image.Keys -join ',') | Should -BeExactly 'linux,windows'
        $option.Image['linux'].publisher | Should -BeExactly 'Canonical'
        $option.Image['windows'].hyperVGeneration | Should -BeExactly 'V2'
        (($option.Tag.Keys) -join ',') | Should -BeExactly ($script:TagName -join ',')
    }

    It 'reads no options as an empty set and refuses it for the first option that has no default: no options' {
        $result = Test-TwinBuilderOption -Options $null
        $result.Valid | Should -BeFalse
        $result.Detail | Should -BeExactly 'shell-size-option'
    }

    It 'refuses options that are not a dictionary' {
        foreach ($value in @('text', 5, @(1, 2))) {
            $result = Test-TwinBuilderOption -Options $value
            $result.Valid | Should -BeFalse
            $result.Reason | Should -BeExactly 'customer-config'
            $result.Detail | Should -BeExactly 'options'
        }
    }

    It 'refuses a key that is not text' {
        $options = New-TestOption
        $options.Add(5, 'x')
        $result = Test-TwinBuilderOption -Options $options
        $result.Valid | Should -BeFalse
        $result.Detail | Should -BeExactly 'unknown-option'
    }

    It 'tells a key of another letter case from the key of the twelve when the dictionary compares ordinally' {
        $tag = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        foreach ($pair in (New-TestTag).GetEnumerator()) { $tag.Add($pair.Key, $pair.Value) }
        $tag.Add('Forge-Owner', 'x')
        $result = Test-TwinBuilderOption -Options (New-TestOption) -Tags $tag
        $result.Valid | Should -BeFalse
        $result.Detail | Should -BeExactly 'tags-option'
        $result.Key | Should -BeExactly 'Forge-Owner'
    }

    It 'refuses and names the option, never a value: <Name>' -ForEach $script:OptionRefusal {
        $options = New-TestOption -Mutate $Mutate
        $result = Test-TwinBuilderOption -Options $options
        $result.Valid | Should -BeFalse
        $result.Reason | Should -BeExactly $Reason
        $result.Detail | Should -BeExactly $Detail
        $result.Option | Should -BeNullOrEmpty
        $result.Key | Should -BeNullOrEmpty
    }

    It 'accepts: <Name>' -ForEach $script:OptionAccepted {
        $options = New-TestOption -Mutate $Mutate
        $result = Test-TwinBuilderOption -Options $options
        $result.Valid | Should -BeTrue -Because ('Detail ' + $result.Detail)
    }

    It 'refuses the tags and names the key of the twelve that is at fault: <Name>' -ForEach $script:TagRefusal {
        $options = New-TestOption -Mutate $Mutate
        $result = Test-TwinBuilderOption -Options $options
        $result.Valid | Should -BeFalse
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'tags-option'
        [string]$result.Key | Should -BeExactly $Key
    }

    It 'refuses a missing tag and names it: <Key>' -ForEach $script:MissingTag {
        $options = New-TestOption
        $options['tags'].Remove($Key)
        $result = Test-TwinBuilderOption -Options $options
        $result.Valid | Should -BeFalse
        $result.Detail | Should -BeExactly 'tags-option'
        $result.Key | Should -BeExactly $Key
    }

    It 'accepts a tag value of 1 and of 256 characters, and writes a date that ConvertFrom-Json made of an ISO text back as text' {
        $options = New-TestOption -Mutate { param($m1) $m1['tags']['forge-owner'] = 'o'; $m1['tags']['forge-cell-id'] = ('c' * 256) }
        (Test-TwinBuilderOption -Options $options).Valid | Should -BeTrue
        $json = '{"forge-environment":"dev","forge-owner":"o","forge-cost-center":"c","forge-customer-id":"c","forge-cell-type":"t","forge-cell-id":"c","forge-data-residency":"eu","forge-classification-level":"i","forge-immutability-policy":"n","forge-deployment-model":"s","forge-partner-name":"n","forge-created-date":"2026-11-12T10:00:00Z"}'
        $parsed = ConvertFrom-Json -InputObject $json
        $parsed.'forge-created-date' | Should -BeOfType [datetime]
        $withDate = New-TestOption -Mutate { param($m1) $m1.Remove('tags') }
        $result = Test-TwinBuilderOption -Options $withDate -Tags $parsed
        $result.Valid | Should -BeTrue
        $result.Option.Tag['forge-created-date'] | Should -BeExactly '2026-11-12T10:00:00Z'
    }

    It 'reads the tags from -Tags when it is given, whatever the option says' {
        $options = New-TestOption -Mutate { param($m1) $m1['tags'] = 'garbage' }
        $good = New-TestTag
        (Test-TwinBuilderOption -Options $options -Tags $good).Valid | Should -BeTrue
        (Test-TwinBuilderOption -Options (New-TestOption) -Tags 'garbage').Detail | Should -BeExactly 'tags-option'
    }

    It 'normalizes osFamilies to the order linux, windows' {
        $result = Test-TwinBuilderOption -Options (New-TestOption -Mutate { param($m1) $m1['osFamilies'] = @('windows', 'linux') })
        $result.Valid | Should -BeTrue
        (@($result.Option.OsFamily) -join ',') | Should -BeExactly 'linux,windows'
    }

    It 'reads securityType standard as Standard and trustedLaunch as TrustedLaunch' {
        (Test-TwinBuilderOption -Options (New-TestOption -Mutate { param($m1) $m1['securityType'] = 'standard' })).Option.SecurityType | Should -BeExactly 'Standard'
        (Test-TwinBuilderOption -Options (New-TestOption -Mutate { param($m1) $m1['securityType'] = 'trustedLaunch' })).Option.SecurityType | Should -BeExactly 'TrustedLaunch'
    }

    It 'treats an empty vault id and an empty credential name as not set' {
        $result = Test-TwinBuilderOption -Options (New-TestOption -Mutate { param($m1) $m1['adminCredentialVaultId'] = ''; $m1['adminCredentialName'] = '' })
        $result.Valid | Should -BeTrue
        $result.Option.VaultId | Should -BeNullOrEmpty
        $result.Option.CredentialName | Should -BeNullOrEmpty
    }

    It 'takes the options from an object as well as from a dictionary (nested objects of ConvertFrom-Json)' {
        $json = ConvertTo-Json -InputObject (New-TestOption) -Depth 10
        $result = Test-TwinBuilderOption -Options (ConvertFrom-Json -InputObject $json -AsHashtable)
        $result.Valid | Should -BeTrue
        $images = (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (New-TestOption).images -Depth 10))
        $asObject = New-TestOption -Mutate { param($m1) $m1.Remove('images') }
        $asObject['images'] = $images
        (Test-TwinBuilderOption -Options $asObject).Valid | Should -BeTrue
    }
}

Describe 'Test-TwinSshPublicKey: one line of an accepted type, a blob and an optional comment, never a private key' {
    It 'accepts: <Name>' -ForEach $script:SshKeyAccepted {
        Test-TwinSshPublicKey -Value $Key | Should -BeTrue
    }

    It 'refuses: <Name>' -ForEach $script:SshKeyRefused {
        Test-TwinSshPublicKey -Value $Key | Should -BeFalse
    }

    It 'refuses a value that is not text' {
        Test-TwinSshPublicKey -Value $null | Should -BeFalse
        Test-TwinSshPublicKey -Value 5 | Should -BeFalse
        Test-TwinSshPublicKey -Value @('ssh-ed25519 AAAA') | Should -BeFalse
    }

    It 'accepts a key of exactly 16384 characters and refuses one of 16385' {
        $head = 'ssh-ed25519 '
        Test-TwinSshPublicKey -Value ($head + ('A' * (16384 - $head.Length))) | Should -BeTrue
        Test-TwinSshPublicKey -Value ($head + ('A' * (16385 - $head.Length))) | Should -BeFalse
    }
}

Describe 'Test-TwinGroupName: the name of the group is judged for both states before the group is read' {
    It 'says Create <Create>, Adopt <Adopt> and Detail <Detail> for <Name>' -ForEach @(
        @{ Name = 'the derived name'; Value = 'rg-forge-dt-16c-run-1'; Create = $true; Adopt = $true; Detail = '' }
        @{ Name = 'the derived name in capitals'; Value = 'RG-FORGE-DT-16C-RUN-1'; Create = $false; Adopt = $true; Detail = '' }
        @{ Name = 'the derived name of another run'; Value = 'rg-forge-dt-16c-run-2'; Create = $false; Adopt = $true; Detail = '' }
        @{ Name = 'the name of the disposable source role'; Value = 'rg-forge-dt-16c-src-run-1'; Create = $false; Adopt = $true; Detail = '' }
        @{ Name = 'the vtwin prefix'; Value = 'rg-forge-vtwin-run-1'; Create = $false; Adopt = $true; Detail = '' }
        @{ Name = 'the dt prefix'; Value = 'rg-forge-dt-run-1'; Create = $false; Adopt = $true; Detail = '' }
        @{ Name = 'a name of 90 characters with an allowed prefix'; Value = ('rg-forge-dt-' + ('x' * 78)); Create = $false; Adopt = $true; Detail = '' }
        @{ Name = 'a name without an allowed prefix'; Value = 'rg-other'; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'the prefix alone'; Value = 'rg-forge-dt-'; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'a prefix that is only similar'; Value = 'rg-forge-dtx-1'; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'a protected group'; Value = 'rg-forge-cell-1'; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'a name of 91 characters'; Value = ('rg-forge-dt-' + ('x' * 79)); Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'a name with a trailing line feed'; Value = "rg-forge-dt-run-1`n"; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'the derived name with a trailing line feed'; Value = "rg-forge-dt-16c-run-1`n"; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'a name with a slash'; Value = 'rg-forge-dt-run/1'; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'a name with a trailing period'; Value = 'rg-forge-dt-run-1.'; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'an empty name'; Value = ''; Create = $false; Adopt = $false; Detail = 'group-name' }
        @{ Name = 'the source cell group'; Value = 'rg-src-1'; Create = $false; Adopt = $false; Detail = 'source-group' }
        @{ Name = 'the source cell group in capitals'; Value = 'RG-SRC-1'; Create = $false; Adopt = $false; Detail = 'source-group' }
    ) {
        $result = Test-TwinGroupName -Name $Value -RunId 'run-1' -SourceCellRg 'rg-src-1'
        $result.Create | Should -Be $Create
        $result.Adopt | Should -Be $Adopt
        [string]$result.Detail | Should -BeExactly $Detail
    }

    It 'reads a name that is null as no name' {
        $result = Test-TwinGroupName -Name $null -RunId 'run-1' -SourceCellRg 'rg-src-1'
        $result.Create | Should -BeFalse
        $result.Adopt | Should -BeFalse
        $result.Detail | Should -BeExactly 'group-name'
    }

    It 'lets the source group outrank the derived name: <Source>' -ForEach @(
        @{ Source = 'RG-FORGE-DT-16C-RUN-1' }
        @{ Source = '  rg-forge-dt-16c-run-1  ' }
    ) {
        $result = Test-TwinGroupName -Name 'rg-forge-dt-16c-run-1' -RunId 'run-1' -SourceCellRg $Source
        $result.Create | Should -BeFalse
        $result.Adopt | Should -BeFalse
        $result.Detail | Should -BeExactly 'source-group'
    }

    It 'has no source group when none is given, an empty one or a blank one: <Name>' -ForEach @(
        @{ Name = 'an empty text'; Source = '' }
        @{ Name = 'a blank text'; Source = '   ' }
        @{ Name = 'null'; Source = $null }
    ) {
        $result = Test-TwinGroupName -Name 'rg-forge-dt-16c-run-1' -RunId 'run-1' -SourceCellRg $Source
        $result.Create | Should -BeTrue
        $result.Adopt | Should -BeTrue
        $result.Detail | Should -BeNullOrEmpty
        (Test-TwinGroupName -Name 'rg-forge-dt-16c-run-1' -RunId 'run-1').Create | Should -BeTrue
    }

    It 'returns exactly the members Create, Adopt and Detail' {
        $result = Test-TwinGroupName -Name 'rg-forge-dt-16c-run-1' -RunId 'run-1'
        (@($result.PSObject.Properties.Name) -join ',') | Should -BeExactly 'Create,Adopt,Detail'
    }

    It 'agrees with New-TwinPlan about both states for <Name>' -ForEach (@($script:CreateNameRefusal) + @($script:AdoptName)) {
        $verdict = Test-TwinGroupName -Name $Value -RunId 'run-1' -SourceCellRg 'rg-src-1'
        $asCreate = Invoke-TestPlan -Context (New-TestContext -Override @{ TwinRg = $Value }) -GroupState absent
        $asAdopt = Invoke-TestPlan -Context (New-TestContext -Override @{ TwinRg = $Value }) -GroupState owned-by-run
        $verdict.Create | Should -Be ($asCreate.State -cne 'unavailable')
        $verdict.Adopt | Should -Be ($asAdopt.State -cne 'unavailable')
        if ($verdict.Create -or $verdict.Adopt) { $verdict.Detail | Should -BeNullOrEmpty }
        else { $verdict.Detail | Should -BeExactly $asCreate.Detail }
    }

    It 'refuses a run id that is not valid: <Name>' -ForEach $script:BadRunId {
        { Test-TwinGroupName -Name 'rg-forge-dt-16c-run-1' -RunId $Value } | Should -Throw -ExceptionType ([System.ArgumentException])
    }
}

Describe 'Get-TwinComputerName: the name of a shell is derived from the run id by hash' {
    It 'is <Hash> for the run id <RunId> (the first 8 hex characters of its SHA-256), a prefix per family and the index' -ForEach $script:ComputerNameRunId {
        (Get-Sha256Prefix -Text $RunId) | Should -BeExactly $Hash
        Get-TwinComputerName -RunId $RunId -OsFamily linux -Index 1 | Should -BeExactly "tl-$Hash-1"
        Get-TwinComputerName -RunId $RunId -OsFamily windows -Index 3 | Should -BeExactly "tw-$Hash-3"
    }

    It 'is deterministic, differs by run id, family and index, and defaults to the index 1' {
        $a = Get-TwinComputerName -RunId 'run-1' -OsFamily linux -Index 2
        $a | Should -BeExactly (Get-TwinComputerName -RunId 'run-1' -OsFamily linux -Index 2)
        $a | Should -Not -BeExactly (Get-TwinComputerName -RunId 'run-2' -OsFamily linux -Index 2)
        $a | Should -Not -BeExactly (Get-TwinComputerName -RunId 'run-1' -OsFamily windows -Index 2)
        $a | Should -Not -BeExactly (Get-TwinComputerName -RunId 'run-1' -OsFamily linux -Index 3)
        Get-TwinComputerName -RunId 'run-1' -OsFamily linux | Should -BeExactly 'tl-4e65d3fb-1'
    }

    It 'gives a Windows computer name of at most 15 characters for the longest run id and every index' {
        $longest = 'a' + ('b' * 39)
        foreach ($index in 1..3) {
            $name = Get-TwinComputerName -RunId $longest -OsFamily windows -Index $index
            $name.Length | Should -BeLessOrEqual 15
            $name | Should -MatchExactly '\Atw-[0-9a-f]{8}-[1-3]\z'
        }
    }

    It 'refuses a run id that is not valid: <Name>' -ForEach $script:BadRunId {
        { Get-TwinComputerName -RunId $Value -OsFamily linux } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'accepts a run id of 1 and of 40 characters' {
        { Get-TwinComputerName -RunId 'a' -OsFamily linux } | Should -Not -Throw
        { Get-TwinComputerName -RunId ('a' * 40) -OsFamily linux } | Should -Not -Throw
    }

    It 'refuses a family or an index that does not exist' {
        { Get-TwinComputerName -RunId 'run-1' -OsFamily Linux } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-TwinComputerName -RunId 'run-1' -OsFamily 'linux ' } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-TwinComputerName -RunId 'run-1' -OsFamily '' } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-TwinComputerName -RunId 'run-1' -OsFamily linux -Index 0 } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Get-TwinComputerName -RunId 'run-1' -OsFamily linux -Index 4 } | Should -Throw -ExceptionType ([System.ArgumentException])
    }
}

Describe 'Get-TwinFlavor: handwritten, or avm exactly when an avm-blocks row is enabled and would run' {
    BeforeAll {
        $script:EmptyManifest = ConvertFrom-Json -InputObject '{}'
        $script:EnabledManifest = ConvertFrom-Json -InputObject '{"spec":{"modules":{"avm-blocks":{"enabled":true}}}}'
        $script:DisabledManifest = ConvertFrom-Json -InputObject '{"spec":{"modules":{"avm-blocks":{"enabled":false}}}}'
        $script:GaCatalog = Join-Path $TestDrive 'catalog-ga'
        $script:PlannedCatalog = Join-Path $TestDrive 'catalog-planned'
        $script:OtherCatalog = Join-Path $TestDrive 'catalog-other'
        New-StandInCatalog -Root $script:GaCatalog
        New-StandInCatalog -Root $script:PlannedCatalog -Maturity planned
        New-StandInCatalog -Root $script:OtherCatalog -Id 'other-blocks'
    }

    It 'is handwritten for the real catalog of this repository when the manifest says nothing' {
        Get-TwinFlavor -Context ([pscustomobject]@{ Manifest = $script:EmptyManifest; CellType = 'validation-twin' }) | Should -BeExactly 'handwritten'
    }

    It 'is avm when the catalog holds avm-blocks and the manifest enables it, for the CELL type <CellType>' -ForEach @(
        @{ CellType = 'validation-twin' }
        @{ CellType = 'recovery-twin-ephemeral' }
        @{ CellType = 'recovery-twin-persistent' }
        @{ CellType = 'forensic' }
        @{ CellType = 'analytics' }
    ) {
        Get-TwinFlavor -Context ([pscustomobject]@{ Manifest = $script:EnabledManifest; CellType = $CellType }) -CatalogRoot $script:GaCatalog | Should -BeExactly 'avm'
    }

    It 'is handwritten when the manifest leaves avm-blocks off or says nothing (the descriptor is disabled by default)' {
        $context = [pscustomobject]@{ Manifest = $script:EmptyManifest; CellType = 'validation-twin' }
        Get-TwinFlavor -Context $context -CatalogRoot $script:GaCatalog | Should -BeExactly 'handwritten'
        Get-TwinFlavor -Context ([pscustomobject]@{ Manifest = $script:DisabledManifest; CellType = 'validation-twin' }) -CatalogRoot $script:GaCatalog | Should -BeExactly 'handwritten'
    }

    It 'is handwritten when the module is of maturity planned: the row is enabled and carries a reason, so it would not run' {
        Get-TwinFlavor -Context ([pscustomobject]@{ Manifest = $script:EnabledManifest; CellType = 'validation-twin' }) -CatalogRoot $script:PlannedCatalog | Should -BeExactly 'handwritten'
    }

    It 'is handwritten when the manifest names avm-blocks and no such descriptor exists (the typed StageProfileInvalid)' {
        Get-TwinFlavor -Context ([pscustomobject]@{ Manifest = $script:EnabledManifest; CellType = 'validation-twin' }) -CatalogRoot $script:OtherCatalog | Should -BeExactly 'handwritten'
    }

    It 'lets every other error pass: a catalog root that does not exist' {
        { Get-TwinFlavor -Context ([pscustomobject]@{ Manifest = $script:EmptyManifest; CellType = 'validation-twin' }) -CatalogRoot (Join-Path $TestDrive 'no-such-catalog') } | Should -Throw
    }

    It 'reads the rows that Resolve-StageProfile returns: <Name>' -ForEach @(
        @{ Name = 'an enabled row'; Id = 'avm-blocks'; Enabled = $true; Reason = ''; Expect = 'avm' }
        @{ Name = 'an enabled row with a reason'; Id = 'avm-blocks'; Enabled = $true; Reason = 'maturity-planned'; Expect = 'handwritten' }
        @{ Name = 'a disabled row'; Id = 'avm-blocks'; Enabled = $false; Reason = 'disabled'; Expect = 'handwritten' }
        @{ Name = 'an id in capitals'; Id = 'AVM-BLOCKS'; Enabled = $true; Reason = ''; Expect = 'handwritten' }
        @{ Name = 'another module'; Id = 'topology-reader'; Enabled = $true; Reason = ''; Expect = 'handwritten' }
        @{ Name = 'a flag that is the text true'; Id = 'avm-blocks'; Enabled = 'true'; Reason = ''; Expect = 'handwritten' }
    ) {
        $rows = @([pscustomobject]@{ id = $Id; enabled = $Enabled; reason = $(if ($Reason.Length -gt 0) { $Reason } else { $null }) })
        Mock Resolve-StageProfile -ModuleName TwinBuilder -MockWith { $rows }.GetNewClosure()
        Get-TwinFlavor -Context ([pscustomobject]@{ Manifest = $script:EmptyManifest; CellType = 'forensic' }) | Should -BeExactly $Expect
    }

    It 'asks once for the stage deploy of the CELL type of the context, with its manifest and a catalog root only when one is given' {
        $calls = [System.Collections.Generic.List[object]]::new()
        Mock Resolve-StageProfile -ModuleName TwinBuilder -MockWith {
            param($Manifest, $CellType, $Stage, $CatalogRoot)
            $calls.Add(@{ Manifest = $Manifest; CellType = $CellType; Stage = $Stage; CatalogRoot = $CatalogRoot; Bound = @($PSBoundParameters.Keys | Sort-Object) })
            @()
        }.GetNewClosure()
        $context = [pscustomobject]@{ Manifest = $script:EnabledManifest; CellType = 'analytics' }
        Get-TwinFlavor -Context $context | Should -BeExactly 'handwritten'
        Get-TwinFlavor -Context $context -CatalogRoot 'catalog-root' | Should -BeExactly 'handwritten'
        $calls | Should -HaveCount 2
        $calls[0].Stage | Should -BeExactly 'deploy'
        $calls[0].CellType | Should -BeExactly 'analytics'
        [object]::ReferenceEquals($calls[0].Manifest, $script:EnabledManifest) | Should -BeTrue
        ($calls[0].Bound -join ',') | Should -BeExactly 'CellType,Manifest,Stage'
        ($calls[1].Bound -join ',') | Should -BeExactly 'CatalogRoot,CellType,Manifest,Stage'
        $calls[1].CatalogRoot | Should -BeExactly 'catalog-root'
    }
}

Describe 'New-TwinPlan: the plan of the expected topology' {
    BeforeAll {
        $script:Base = Invoke-TestPlan
        $script:BaseText = Get-PlanJson -Value $script:Base.Plan
    }

    It 'is complete, with the scope of the eight kinds of the topology' {
        $script:Base.State | Should -BeExactly 'complete'
        $script:Base.Reason | Should -BeNullOrEmpty
        $script:Base.Detail | Should -BeNullOrEmpty
        $script:Base.Key | Should -BeNullOrEmpty
        $script:Base.Scope.unit | Should -BeExactly 'kind'
        $script:Base.Scope.total | Should -Be 8
        $script:Base.Scope.inspected | Should -Be 8
    }

    It 'holds the members of a plan, in order, and no other' {
        ($script:Base.Plan.PSObject.Properties.Name -join ',') | Should -BeExactly 'schemaVersion,runId,group,tags,network,compute,identity,omitted,substituted,added,addOns,flavor'
        ($script:Base.Plan.network.PSObject.Properties.Name -join ',') | Should -BeExactly 'vnets,securityGroups,routeTables,privateDnsZones'
        ($script:Base.Plan.group.PSObject.Properties.Name -join ',') | Should -BeExactly 'name,mode,region'
    }

    It 'says who it is for: the run, the group in mode create, the region, the flavor and no add-on' {
        $plan = $script:Base.Plan
        $plan.schemaVersion | Should -Be 1
        $plan.runId | Should -BeExactly 'run-1'
        $plan.group.name | Should -BeExactly 'rg-forge-dt-16c-run-1'
        $plan.group.mode | Should -BeExactly 'create'
        $plan.group.region | Should -BeExactly 'westeurope'
        $plan.flavor | Should -BeExactly 'handwritten'
        @($plan.addOns) | Should -HaveCount 0
        $script:BaseText | Should -Match '"addOns": \[\]'
    }

    It 'validates against the schema, the references, the tags and the isolation rule table, as an object and as text' {
        $byObject = Test-TwinPlan -Plan $script:Base.Plan
        $byObject.Valid | Should -BeTrue -Because ($byObject.Errors -join ',')
        $byText = Test-TwinPlan -Json $script:BaseText
        $byText.Valid | Should -BeTrue -Because ($byText.Errors -join ',')
        @($byText.Errors) | Should -HaveCount 0
    }

    It 'passes the isolation rule table' {
        $verdict = Test-TwinIsolation -Plan $script:Base.Plan
        $verdict.Compliant | Should -BeTrue
    }

    It 'builds the same text again, whatever the order of the lists of the topology' {
        (Get-PlanJson -Value (Invoke-TestPlan).Plan) | Should -BeExactly $script:BaseText
        $topology = New-TestTopology
        foreach ($name in @('compute', 'nics', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities')) {
            $list = @($topology.$name)
            [array]::Reverse($list)
            $topology.$name = $list
        }
        $subnets = @($topology.networks[0].subnets)
        [array]::Reverse($subnets)
        $topology.networks[0].subnets = $subnets
        foreach ($table in $topology.routeTables) { $routes = @($table.routes); [array]::Reverse($routes); $table.routes = $routes }
        foreach ($group in $topology.securityGroups) { $rules = @($group.rules); [array]::Reverse($rules); $group.rules = $rules }
        (Get-PlanJson -Value (Invoke-TestPlan -Topology $topology).Plan) | Should -BeExactly $script:BaseText
    }

    It 'names the identity after the run id by hash, and the shells too' {
        $hash = Get-Sha256Prefix -Text 'run-1'
        $script:Base.Plan.identity.name | Should -BeExactly "id-twin-$hash"
        (@($script:Base.Plan.compute.shells | ForEach-Object { $_.name }) -join ',') | Should -BeExactly "tl-$hash-1,tw-$hash-1"
    }

    It 'lists what it added: the identity and, for each shell, the machine, the network interface and the OS disk' {
        $hash = Get-Sha256Prefix -Text 'run-1'
        $added = @($script:Base.Plan.added | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.ref, $_.reason })
        ($added -join ';') | Should -BeExactly ((@("identity|id-twin-$hash|twin-only", "virtualMachine|tl-$hash-1|compute-shell", "virtualMachine|tw-$hash-1|compute-shell", "networkInterface|tl-$hash-1-nic|compute-shell", "networkInterface|tw-$hash-1-nic|compute-shell", "disk|tl-$hash-1-osdisk|compute-shell", "disk|tw-$hash-1-osdisk|compute-shell")) -join ';')
    }

    It 'lists what it left out and what it changed, with the closed words of the plan schema and bare refs' {
        $omitted = @($script:Base.Plan.omitted | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.ref, $_.reason })
        ($omitted -join ';') | Should -BeExactly 'subnet|GatewaySubnet|platform-subnet;peering|vnet-1|peering;privateEndpoint|pe-1|external-target;privateEndpoint|pe-2|external-target;dnsZoneLink|zone-2|external-network'
        $substituted = @($script:Base.Plan.substituted | ForEach-Object { '{0}|{1}|{2}|{3}|{4}' -f $_.kind, $_.ref, $_.from, $_.to, $_.reason })
        ($substituted -join ';') | Should -BeExactly 'route|route-1|Internet|None|next-hop-not-allowed;route|route-2|VirtualNetworkGateway|None|next-hop-not-allowed;route|route-3|VirtualApplianceEcmp|None|next-hop-not-allowed;route|route-4|VirtualNetworkServiceEndpoint|None|next-hop-not-allowed;route|route-5|VirtualAppliance|None|next-hop-not-allowed;route|route-7|VirtualAppliance|None|next-hop-not-allowed;dnsServers|vnet-1|custom|azure-provided|external-dns'
    }

    It 'holds no address of a DNS server, of a network interface or of an appliance outside the twin, and nothing that the leak check finds' {
        $script:BaseText | Should -Not -Match '198\.51\.100\.5'
        $script:BaseText | Should -Not -Match '198\.51\.100\.4'
        $withoutVault = $script:BaseText.Replace($script:VaultId, '/subscriptions/<subscription-id>/resourceGroups/rg-kv/providers/Microsoft.KeyVault/vaults/kv-twin1')
        $addresses = @([regex]::Matches($withoutVault, '(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9.])') | ForEach-Object { $_.Value })
        $addresses | Should -Not -BeNullOrEmpty
        foreach ($address in $addresses) { $address | Should -Match '\A(?:192\.0\.2|198\.51\.100|203\.0\.113)\.[0-9]{1,3}\z' }
        $leak = @(Get-FixtureLeak -Text $withoutVault | Where-Object { $_ -cne 'IPv4 address' })
        $leak | Should -HaveCount 0
    }

    It 'changes none of its inputs' {
        $topology = New-TestTopology
        $option = New-TestOption
        $context = New-TestContext
        $before = @((Get-PlanJson -Value $topology), (Get-PlanJson -Value $option), (Get-PlanJson -Value $context))
        [void](Invoke-TestPlan -Topology $topology -Option $option -Context $context)
        (Get-PlanJson -Value $topology) | Should -BeExactly $before[0]
        (Get-PlanJson -Value $option) | Should -BeExactly $before[1]
        (Get-PlanJson -Value $context) | Should -BeExactly $before[2]
    }

    It 'throws, and does not refuse, for a topology that is not an object' {
        foreach ($value in @($null, 'text', 5, @(1, 2))) {
            { New-TwinPlan -Topology $value -Context (New-TestContext) -Options (New-TestOption) -GroupState absent -Now $script:Now } | Should -Throw -ExceptionType ([System.ArgumentException])
        }
    }
}

Describe 'New-TwinPlan: every run, role and lab tag is the output of the real Get-ForgeRunTag' {
    BeforeAll {
        $script:Run = Get-ForgeRunTag -RunId 'run-1' -TtlMinutes 480 -Now $script:Now
        $script:ShellRun = Get-ForgeRunTag -RunId 'run-1' -TtlMinutes 480 -Now $script:Now -Role 'compute-shell'
        $script:LabRun = Get-ForgeRunTag -RunId 'run-1' -TtlMinutes 480 -Now $script:Now -Lab 'lab-1'
        function Get-SortedKey {
            param([Parameter(Mandatory)][hashtable]$Table)
            $key = [string[]]@($Table.Keys)
            [array]::Sort($key, [System.StringComparer]::Ordinal)
            $key
        }
    }

    It 'puts the twelve ForgeTags and the whole map of Get-ForgeRunTag on the group, in that order and with those values' {
        $plan = (Invoke-TestPlan).Plan
        $expectedName = @($script:TagName) + @(Get-SortedKey -Table $script:Run)
        @($plan.tags.PSObject.Properties.Name) | Should -Be $expectedName
        foreach ($key in $script:TagName) { $plan.tags.$key | Should -BeExactly (New-TestTag)[$key] }
        foreach ($key in $script:Run.Keys) { $plan.tags.$key | Should -BeExactly $script:Run[$key] }
        $plan.tags.'forge-expires-utc' | Should -BeExactly '2026-11-12T18:00:00Z'
        $plan.tags.'forge-ttl-minutes' | Should -BeExactly '480'
    }

    It 'puts the twelve ForgeTags, the whole map for the role compute-shell and forge-os-family on each shell' {
        $plan = (Invoke-TestPlan).Plan
        $plan.compute.shells | Should -HaveCount 2
        foreach ($shell in $plan.compute.shells) {
            $expectedName = @($script:TagName) + @(Get-SortedKey -Table $script:ShellRun) + @('forge-os-family')
            @($shell.tags.PSObject.Properties.Name) | Should -Be $expectedName
            foreach ($key in $script:ShellRun.Keys) { $shell.tags.$key | Should -BeExactly $script:ShellRun[$key] }
            foreach ($key in $script:TagName) { $shell.tags.$key | Should -BeExactly (New-TestTag)[$key] }
            $shell.tags.'forge-os-family' | Should -BeExactly $shell.osFamily
        }
        $groupKeyCount = @($plan.tags.PSObject.Properties.Name).Count
        @($plan.compute.shells[0].tags.PSObject.Properties.Name).Count | Should -Be ($groupKeyCount + 2)
    }

    It 'gives the group and every shell the same run id and the same expiry (one -Now for every call)' {
        $plan = (Invoke-TestPlan).Plan
        foreach ($shell in $plan.compute.shells) {
            $shell.tags.drillId | Should -BeExactly $plan.tags.drillId
            $shell.tags.'forge-expires-utc' | Should -BeExactly $plan.tags.'forge-expires-utc'
            $shell.tags.'forge-ttl-minutes' | Should -BeExactly $plan.tags.'forge-ttl-minutes'
        }
    }

    It 'reads the clock once when -Now is not given, so that the group and the shells still agree' {
        $before = [datetime]::UtcNow
        $result = New-TwinPlan -Topology (New-TestTopology) -Context (New-TestContext) -Options (New-TestOption) -GroupState absent
        $after = [datetime]::UtcNow
        $expires = [datetime]::ParseExact($result.Plan.tags.'forge-expires-utc', "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        $expires | Should -BeGreaterOrEqual $before.AddMinutes(480).AddSeconds(-2)
        $expires | Should -BeLessOrEqual $after.AddMinutes(480)
        foreach ($shell in $result.Plan.compute.shells) { $shell.tags.'forge-expires-utc' | Should -BeExactly $result.Plan.tags.'forge-expires-utc' }
    }

    It 'adds the lab tag to the group and to nothing else when the option lab is set' {
        $without = (Invoke-TestPlan).Plan
        $with = (Invoke-TestPlan -Option (New-TestOption -Mutate { param($m1) $m1['lab'] = 'lab-1' })).Plan
        $labKey = @($script:LabRun.Keys | Where-Object { -not $script:Run.ContainsKey($_) })
        $labKey | Should -HaveCount 1
        @($with.tags.PSObject.Properties.Name).Count | Should -Be (@($without.tags.PSObject.Properties.Name).Count + 1)
        $with.tags.($labKey[0]) | Should -BeExactly 'lab-1'
        $without.tags.PSObject.Properties.Name | Should -Not -Contain $labKey[0]
        foreach ($shell in $with.compute.shells) { $shell.tags.PSObject.Properties.Name | Should -Not -Contain $labKey[0] }
        (Get-PlanJson -Value $with.compute) | Should -BeExactly (Get-PlanJson -Value $without.compute)
        (Test-TwinPlan -Plan $with).Valid | Should -BeTrue
    }

    It 'counts the expiry from -Now in UTC, and a local time gives the same instant' {
        $local = $script:Now.ToLocalTime()
        $local.Kind | Should -Be ([System.DateTimeKind]::Local)
        (Get-PlanJson -Value (Invoke-TestPlan -At $local).Plan) | Should -BeExactly (Get-PlanJson -Value (Invoke-TestPlan).Plan)
    }

    It 'refuses a -Now of the kind Unspecified, which could be read an hour off' {
        { Invoke-TestPlan -At ([datetime]::new(2026, 11, 12, 10, 0, 0)) } | Should -Throw
    }

    It 'takes the lifetime from Extension.TtlMinutes of the context: <Ttl>' -ForEach @(
        @{ Ttl = 1; Expires = '2026-11-12T10:01:00Z' }
        @{ Ttl = 30; Expires = '2026-11-12T10:30:00Z' }
        @{ Ttl = 1440; Expires = '2026-11-13T10:00:00Z' }
        @{ Ttl = 20160; Expires = '2026-11-26T10:00:00Z' }
    ) {
        $plan = (Invoke-TestPlan -Context (New-TestContext -Override @{ Extension = [pscustomobject]@{ TtlMinutes = $Ttl } })).Plan
        $plan.tags.'forge-ttl-minutes' | Should -BeExactly ([string]$Ttl)
        $plan.tags.'forge-expires-utc' | Should -BeExactly $Expires
        $plan.compute.shells[0].tags.'forge-expires-utc' | Should -BeExactly $Expires
    }

    It 'accepts a lifetime that is a long' {
        $plan = (Invoke-TestPlan -Context (New-TestContext -Override @{ Extension = [pscustomobject]@{ TtlMinutes = [long]60 } })).Plan
        $plan.tags.'forge-ttl-minutes' | Should -BeExactly '60'
    }

    It 'writes a date that ConvertFrom-Json made of forge-created-date back as text in the plan' {
        $parsed = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (New-TestTag))
        $parsed.'forge-created-date' | Should -BeOfType [datetime]
        $option = New-TestOption -Mutate { param($m1) $m1.Remove('tags') }
        $result = New-TwinPlan -Topology (New-TestTopology) -Context (New-TestContext) -Options $option -Tags $parsed -GroupState absent -Now $script:Now
        $result.State | Should -BeExactly 'complete'
        $result.Plan.tags.'forge-created-date' | Should -BeExactly '2026-11-12T10:00:00Z'
    }
}

Describe 'New-TwinPlan: the context, the options and the group are refused before anything is read from the topology' {
    It 'refuses a run id that is not valid: <Name>' -ForEach $script:BadRunId {
        $result = Invoke-TestPlan -Context (New-TestContext -Override @{ RunId = $Value })
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'run-id'
        $result.Plan | Should -BeNullOrEmpty
        $result.Scope | Should -BeNullOrEmpty
    }

    It 'refuses a region that is not valid: <Name>' -ForEach $script:BadRegion {
        $result = Invoke-TestPlan -Context (New-TestContext -Override @{ Region = $Value })
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'region'
    }

    It 'accepts a region of 3 and of 30 characters' {
        (Invoke-TestPlan -Context (New-TestContext -Override @{ Region = 'abc' })).State | Should -BeExactly 'complete'
        (Invoke-TestPlan -Context (New-TestContext -Override @{ Region = ('a' + ('b' * 29)) })).State | Should -BeExactly 'complete'
    }

    It 'refuses a lifetime that is not a whole number from 1 to 20160: <Name>' -ForEach $script:BadTtl {
        $result = Invoke-TestPlan -Context (New-TestContext -Override @{ Extension = [pscustomobject]@{ TtlMinutes = $Value } })
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'ttl'
    }

    It 'refuses a context without a lifetime, and a context that is not an object' {
        (Invoke-TestPlan -Context (New-TestContext -Override @{ Extension = $null })).Detail | Should -BeExactly 'ttl'
        (Invoke-TestPlan -Context (New-TestContext -Override @{ Extension = [pscustomobject]@{} })).Detail | Should -BeExactly 'ttl'
        $result = New-TwinPlan -Topology (New-TestTopology) -Context $null -Options (New-TestOption) -GroupState absent -Now $script:Now
        $result.State | Should -BeExactly 'unavailable'
        $result.Detail | Should -BeExactly 'run-id'
    }

    It 'refuses an option and names it, never its value, with no plan: <Name>' -ForEach $script:OptionRefusal {
        $result = Invoke-TestPlan -Option (New-TestOption -Mutate $Mutate)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly $Reason
        $result.Detail | Should -BeExactly $Detail
        $result.Plan | Should -BeNullOrEmpty
        $result.Scope | Should -BeNullOrEmpty
    }

    It 'refuses the tags and names the key that is at fault: <Name>' -ForEach $script:TagRefusal {
        $result = Invoke-TestPlan -Option (New-TestOption -Mutate $Mutate)
        $result.Detail | Should -BeExactly 'tags-option'
        [string]$result.Key | Should -BeExactly $Key
    }

    It 'takes -Tags in place of the option tags' {
        $option = New-TestOption -Mutate { param($m1) $m1.Remove('tags') }
        $result = New-TwinPlan -Topology (New-TestTopology) -Context (New-TestContext) -Options $option -Tags (New-TestTag) -GroupState absent -Now $script:Now
        $result.State | Should -BeExactly 'complete'
        (New-TwinPlan -Topology (New-TestTopology) -Context (New-TestContext) -Options (New-TestOption) -Tags 'garbage' -GroupState absent -Now $script:Now).Detail | Should -BeExactly 'tags-option'
    }

    It 'refuses a group in mode create whose name is not exactly the derived name: <Name>' -ForEach $script:CreateNameRefusal {
        $result = Invoke-TestPlan -Context (New-TestContext -Override @{ TwinRg = $Value })
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'twin-group-conflict'
        $result.Detail | Should -BeExactly $Detail
        $result.Plan | Should -BeNullOrEmpty
    }

    It 'judges a group in mode adopt by its prefix, its name and the source group: <Name>' -ForEach $script:AdoptName {
        $result = Invoke-TestPlan -Context (New-TestContext -Override @{ TwinRg = $Value }) -GroupState owned-by-run
        if ($Mode -ceq 'adopt') {
            $result.State | Should -BeExactly 'complete'
            $result.Plan.group.mode | Should -BeExactly 'adopt'
            $result.Plan.group.name | Should -BeExactly $Value
            (Test-TwinPlan -Plan $result.Plan).Valid | Should -BeTrue
        }
        else {
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'twin-group-conflict'
            $result.Detail | Should -BeExactly $Detail
        }
    }

    It 'agrees with Test-TwinGroupAdoptable of TwinStack about adopting <Name>' -ForEach ($script:AdoptName | Where-Object { $_.Detail -cne 'group-name' }) {
        $state = [pscustomobject]@{ exists = $true; name = $Value; tags = @{ drillId = 'run-1' }; resources = @() }
        $decision = Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group $Value -SourceCellRg 'rg-src-1'
        $builder = Invoke-TestPlan -Context (New-TestContext -Override @{ TwinRg = $Value }) -GroupState owned-by-run
        ($builder.State -cne 'unavailable') | Should -Be ($decision.Mode -ceq 'adopt')
        if ($decision.Mode -cne 'adopt') { $builder.Detail | Should -BeExactly $decision.Reason }
    }

    It 'refuses the source group in either mode, as TwinStack does: source-group' {
        $same = New-TestContext -Override @{ TwinRg = 'rg-forge-dt-16c-run-1'; SourceCellRg = 'RG-FORGE-DT-16C-RUN-1' }
        (Invoke-TestPlan -Context $same).Detail | Should -BeExactly 'source-group'
        (Invoke-TestPlan -Context $same -GroupState owned-by-run).Detail | Should -BeExactly 'source-group'
        $state = [pscustomobject]@{ exists = $true; name = 'x'; tags = @{ drillId = 'run-1' }; resources = @() }
        (Test-TwinGroupAdoptable -GroupState $state -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1' -SourceCellRg 'RG-FORGE-DT-16C-RUN-1').Reason | Should -BeExactly 'source-group'
    }

    It 'accepts the derived name in mode create, as TwinStack does, and refuses the name of the disposable source role, which only the builder of a twin refuses' {
        $absent = [pscustomobject]@{ exists = $false; name = 'x'; tags = @{}; resources = @() }
        (Test-TwinGroupAdoptable -GroupState $absent -RunId 'run-1' -Group 'rg-forge-dt-16c-run-1').Mode | Should -BeExactly 'create'
        (Invoke-TestPlan).State | Should -BeExactly 'complete'
        (Test-TwinGroupAdoptable -GroupState $absent -RunId 'run-1' -Group 'rg-forge-dt-16c-src-run-1').Mode | Should -BeExactly 'create'
        (Invoke-TestPlan -Context (New-TestContext -Override @{ TwinRg = 'rg-forge-dt-16c-src-run-1' })).State | Should -BeExactly 'unavailable'
    }

    It 'passes the detail of a conflict that the caller decided: <Detail>' -ForEach $script:ConflictDetail {
        $result = Invoke-TestPlan -GroupState other -GroupDetail $Detail
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'twin-group-conflict'
        $result.Detail | Should -BeExactly $Detail
        $result.Plan | Should -BeNullOrEmpty
    }

    It 'reads a conflict without a detail as group-name' {
        $result = Invoke-TestPlan -GroupState other
        $result.Reason | Should -BeExactly 'twin-group-conflict'
        $result.Detail | Should -BeExactly 'group-name'
    }

    It 'throws for a group state, a detail or a flavor that does not exist' {
        { Invoke-TestPlan -GroupState exists } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Invoke-TestPlan -GroupState 'absent ' } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Invoke-TestPlan -GroupState '' } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Invoke-TestPlan -GroupState other -GroupDetail 'because' } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Invoke-TestPlan -Flavor bicep } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'sets the flavor of the plan to the one it is given' {
        (Invoke-TestPlan -Flavor avm).Plan.flavor | Should -BeExactly 'avm'
        (Invoke-TestPlan -Flavor handwritten).Plan.flavor | Should -BeExactly 'handwritten'
        (Test-TwinPlan -Plan (Invoke-TestPlan -Flavor avm).Plan).Valid | Should -BeTrue
    }

    It 'refuses with the Windows reference as key-access when a Windows shell is planned without it: <Name>' -ForEach @(
        @{ Name = 'no pair'; Mutate = { param($m1) $m1.Remove('adminCredentialVaultId'); $m1.Remove('adminCredentialName') } }
        @{ Name = 'only the vault'; Mutate = { param($m1) $m1.Remove('adminCredentialName') } }
        @{ Name = 'only the name'; Mutate = { param($m1) $m1.Remove('adminCredentialVaultId') } }
        @{ Name = 'empty texts'; Mutate = { param($m1) $m1['adminCredentialVaultId'] = ''; $m1['adminCredentialName'] = '' } }
    ) {
        $result = Invoke-TestPlan -Option (New-TestOption -Mutate $Mutate)
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'key-access'
        $result.Detail | Should -BeExactly 'credential-reference'
        $result.Plan | Should -BeNullOrEmpty
    }

    It 'needs no Windows reference for a topology with no Windows machine, and does for a Windows leg that an option asks for' {
        $topology = New-TestTopology
        $topology.compute = @($topology.compute | Where-Object { $_.osFamily -ceq 'linux' })
        $topology.nics = @($topology.nics | Where-Object { $_.name -ceq 'nic-1' })
        $bare = New-TestOption -Mutate { param($m1) $m1.Remove('adminCredentialVaultId'); $m1.Remove('adminCredentialName') }
        (Invoke-TestPlan -Topology $topology -Option $bare).State | Should -BeExactly 'complete'
        $leg = New-TestOption -Mutate { param($m1) $m1.Remove('adminCredentialVaultId'); $m1.Remove('adminCredentialName'); $m1['osFamilies'] = @('linux', 'windows') }
        (Invoke-TestPlan -Topology $topology -Option $leg).Detail | Should -BeExactly 'credential-reference'
    }
}

Describe 'New-TwinPlan: the shells, one per OS family and never a generic machine' {
    It 'builds one Linux and one Windows shell for a topology that has both, in that order, each with the auth of its family' {
        $plan = (Invoke-TestPlan).Plan
        (@($plan.compute.shells | ForEach-Object { $_.osFamily }) -join ',') | Should -BeExactly 'linux,windows'
        $plan.compute.shells[0].auth.kind | Should -BeExactly 'ssh'
        (@($plan.compute.shells[0].auth.PSObject.Properties.Name) -join ',') | Should -BeExactly 'kind'
        $plan.compute.shells[1].auth.kind | Should -BeExactly 'keyVaultSecret'
        $plan.compute.shells[1].auth.adminCredentialVaultId | Should -BeExactly $script:VaultId
        $plan.compute.shells[1].auth.adminCredentialName | Should -BeExactly 'twin-admin'
    }

    It 'builds no shell for a topology without machines, and lists only the identity as added' {
        $topology = New-TestTopology
        Clear-TestMachine -Topology $topology
        $result = Invoke-TestPlan -Topology $topology
        $result.State | Should -BeExactly 'complete'
        @($result.Plan.compute.shells) | Should -HaveCount 0
        (Get-PlanJson -Value $result.Plan) | Should -Match '"shells": \[\]'
        @($result.Plan.added) | Should -HaveCount 1
        $result.Plan.added[0].kind | Should -BeExactly 'identity'
        (Test-TwinPlan -Plan $result.Plan).Valid | Should -BeTrue
    }

    It 'builds only a Linux shell for a Linux source, and needs no Windows reference' {
        $topology = New-TestTopology
        $topology.compute = @($topology.compute | Where-Object { $_.osFamily -ceq 'linux' })
        $option = New-TestOption -Mutate { param($m1) $m1.Remove('adminCredentialVaultId'); $m1.Remove('adminCredentialName') }
        $plan = (Invoke-TestPlan -Topology $topology -Option $option).Plan
        (@($plan.compute.shells | ForEach-Object { $_.osFamily }) -join ',') | Should -BeExactly 'linux'
        (Test-TwinPlan -Plan $plan).Valid | Should -BeTrue
    }

    It 'builds only a Windows shell for a Windows source' {
        $topology = New-TestTopology
        $topology.compute = @($topology.compute | Where-Object { $_.osFamily -ceq 'windows' })
        $plan = (Invoke-TestPlan -Topology $topology).Plan
        (@($plan.compute.shells | ForEach-Object { $_.osFamily }) -join ',') | Should -BeExactly 'windows'
        (Test-TwinPlan -Plan $plan).Valid | Should -BeTrue
    }

    It 'follows the option osFamilies in place of the families of the topology: <Name>' -ForEach @(
        @{ Name = 'windows only on a topology with both'; Families = @('windows'); Expect = 'windows' }
        @{ Name = 'linux only on a topology with both'; Families = @('linux'); Expect = 'linux' }
        @{ Name = 'both, in any order'; Families = @('windows', 'linux'); Expect = 'linux,windows' }
        @{ Name = 'an empty list: the families of the topology'; Families = @(); Expect = 'linux,windows' }
    ) {
        $option = New-TestOption
        $option['osFamilies'] = $Families
        $plan = (Invoke-TestPlan -Option $option).Plan
        (@($plan.compute.shells | ForEach-Object { $_.osFamily } | Select-Object -Unique) -join ',') | Should -BeExactly $Expect
    }

    It 'builds each family once, in the order linux, windows, whatever the order and the number of the machines of the topology' {
        $topology = New-TestTopology
        Clear-TestMachine -Topology $topology
        Add-TestMachine -Topology $topology -Name 'vm-w' -Family windows -SubnetName @('subnet-2')
        Add-TestMachine -Topology $topology -Name 'vm-w2' -Family windows -SubnetName @('subnet-2')
        Add-TestMachine -Topology $topology -Name 'vm-l' -Family linux -SubnetName @('subnet-2')
        $plan = (Invoke-TestPlan -Topology $topology).Plan
        (@($plan.compute.shells | ForEach-Object { $_.osFamily }) -join ',') | Should -BeExactly 'linux,windows'
    }

    It 'passes over a machine whose family is neither linux nor windows, as the topology schema does not allow one and a document that was edited might hold one: <Family>' -ForEach @(
        @{ Family = 'freebsd' }
        @{ Family = 'Linux' }
        @{ Family = 'windows ' }
        @{ Family = ' ' }
    ) {
        $topology = New-TestTopology
        Clear-TestMachine -Topology $topology
        Add-TestMachine -Topology $topology -Name 'vm-x' -Family $Family -SubnetName @('subnet-2')
        $result = Invoke-TestPlan -Topology $topology
        $result.State | Should -BeExactly 'complete'
        @($result.Plan.compute.shells) | Should -HaveCount 0
    }

    It 'builds a shell of a family that the topology lacks when the option asks for it, in the first subnet that has no delegation' {
        $topology = New-TestTopology
        $topology.compute = @($topology.compute | Where-Object { $_.osFamily -ceq 'linux' })
        $option = New-TestOption -Mutate { param($m1) $m1['osFamilies'] = @('windows') }
        $plan = (Invoke-TestPlan -Topology $topology -Option $option).Plan
        @($plan.compute.shells) | Should -HaveCount 1
        $plan.compute.shells[0].osFamily | Should -BeExactly 'windows'
        $plan.compute.shells[0].subnetRef | Should -BeExactly 'vnet-1/subnet-2'
    }

    It 'builds shellsPerOsFamily shells for each family: <Count>' -ForEach @(@{ Count = 1 }, @{ Count = 2 }, @{ Count = 3 }) {
        $option = New-TestOption
        $option['shellsPerOsFamily'] = $Count
        $plan = (Invoke-TestPlan -Option $option).Plan
        @($plan.compute.shells) | Should -HaveCount (2 * $Count)
        $hash = Get-Sha256Prefix -Text 'run-1'
        $linux = @($plan.compute.shells | Where-Object { $_.osFamily -ceq 'linux' } | ForEach-Object { $_.name })
        $windows = @($plan.compute.shells | Where-Object { $_.osFamily -ceq 'windows' } | ForEach-Object { $_.name })
        ($linux -join ',') | Should -BeExactly ((@(1..$Count | ForEach-Object { "tl-$hash-$_" })) -join ',')
        ($windows -join ',') | Should -BeExactly ((@(1..$Count | ForEach-Object { "tw-$hash-$_" })) -join ',')
        foreach ($name in $windows) { $name.Length | Should -BeLessOrEqual 15 }
        @($plan.added).Count | Should -Be (1 + (3 * 2 * $Count))
        (Test-TwinPlan -Plan $plan).Valid | Should -BeTrue
    }

    It 'uses the size of the option: <Size>' -ForEach @(@{ Size = 'Standard_D4s_v5' }, @{ Size = 'Standard_D8s_v5' }, @{ Size = 'Standard_D16s_v5' }) {
        $option = New-TestOption
        $option['shellSize'] = $Size
        $plan = (Invoke-TestPlan -Option $option).Plan
        foreach ($shell in $plan.compute.shells) { $shell.size | Should -BeExactly $Size }
    }

    It 'copies the image of the family as the option gives it, without the generation' {
        $plan = (Invoke-TestPlan).Plan
        $linux = $plan.compute.shells[0].image
        $windows = $plan.compute.shells[1].image
        (@($linux.PSObject.Properties.Name) -join ',') | Should -BeExactly 'publisher,offer,sku,version'
        ($linux.publisher, $linux.offer, $linux.sku, $linux.version -join '|') | Should -BeExactly 'Canonical|0001-com-ubuntu-server-jammy|22_04-lts-gen2|latest'
        ($windows.publisher, $windows.offer, $windows.sku, $windows.version -join '|') | Should -BeExactly 'MicrosoftWindowsServer|WindowsServer|2022-datacenter-azure-edition|latest'
    }

    It 'makes the security type TrustedLaunch exactly when the option says so and the image says V2, else Standard with the reason gen1-image' {
        $option = New-TestOption
        $option['images']['linux']['hyperVGeneration'] = 'V1'
        $plan = (Invoke-TestPlan -Option $option).Plan
        $plan.compute.shells[0].securityType | Should -BeExactly 'Standard'
        $plan.compute.shells[1].securityType | Should -BeExactly 'TrustedLaunch'
        $item = @($plan.substituted | Where-Object { $_.kind -ceq 'securityType' })
        $item | Should -HaveCount 1
        $item[0].ref | Should -BeExactly $plan.compute.shells[0].name
        ($item[0].from, $item[0].to, $item[0].reason -join '|') | Should -BeExactly 'TrustedLaunch|Standard|gen1-image'
        $plan.substituted[-1].kind | Should -BeExactly 'securityType'
        (Test-TwinPlan -Plan $plan).Valid | Should -BeTrue
    }

    It 'makes the security type Standard without an allowance when the option asks for standard, whatever the image says' {
        $option = New-TestOption
        $option['securityType'] = 'standard'
        $plan = (Invoke-TestPlan -Option $option).Plan
        foreach ($shell in $plan.compute.shells) { $shell.securityType | Should -BeExactly 'Standard' }
        @($plan.substituted | Where-Object { $_.kind -ceq 'securityType' }) | Should -HaveCount 0
    }

    It 'makes both shells Standard with an item each when both images are Generation 1' {
        $option = New-TestOption
        $option['images']['linux']['hyperVGeneration'] = 'V1'
        $option['images']['windows']['hyperVGeneration'] = 'V1'
        $plan = (Invoke-TestPlan -Option $option).Plan
        @($plan.substituted | Where-Object { $_.kind -ceq 'securityType' }) | Should -HaveCount 2
        foreach ($shell in $plan.compute.shells) { $shell.securityType | Should -BeExactly 'Standard' }
    }

    It 'never plans the confidential type or an address: a shell holds a size, an image, a subnet, an auth and tags' {
        $plan = (Invoke-TestPlan).Plan
        foreach ($shell in $plan.compute.shells) {
            (@($shell.PSObject.Properties.Name) -join ',') | Should -BeExactly 'name,osFamily,size,image,securityType,subnetRef,auth,tags'
            $shell.securityType | Should -Not -BeExactly 'ConfidentialVM'
        }
    }

    It 'puts the shells in the subnet of the first machine of the family that lies in a kept subnet with no delegation: <Name>' -ForEach @(
        @{ Name = 'the baseline: the Linux machine lies in a delegated subnet, so the first free subnet; the Windows machine lies in subnet-2'; Expect = 'vnet-1/subnet-2|vnet-1/subnet-2' }
    ) {
        $result = Invoke-TestPlan
        ((Get-ShellSubnet -Result $result -Family linux) + '|' + (Get-ShellSubnet -Result $result -Family windows)) | Should -BeExactly $Expect
    }

    It 'puts a shell in the subnet of its own machine, not in the first free subnet' {
        $topology = New-TestTopology
        Add-TestSubnet -Topology $topology -Name 'subnet-0' -Prefix '192.0.2.96/28'
        Add-TestSubnet -Topology $topology -Name 'subnet-3' -Prefix '192.0.2.112/28'
        Clear-TestMachine -Topology $topology
        Add-TestMachine -Topology $topology -Name 'vm-a' -Family linux -SubnetName @('subnet-3')
        $result = Invoke-TestPlan -Topology $topology
        Get-ShellSubnet -Result $result -Family linux | Should -BeExactly 'vnet-1/subnet-3'
    }

    It 'takes the first machine of the family by id that lies in a free subnet, and skips one in a delegated subnet' {
        $topology = New-TestTopology
        Add-TestSubnet -Topology $topology -Name 'subnet-3' -Prefix '192.0.2.112/28'
        Add-TestSubnet -Topology $topology -Name 'subnet-4' -Prefix '192.0.2.96/28'
        Clear-TestMachine -Topology $topology
        Add-TestMachine -Topology $topology -Name 'vm-b' -Family linux -SubnetName @('subnet-3')
        Add-TestMachine -Topology $topology -Name 'vm-a' -Family linux -SubnetName @('subnet-1')
        Add-TestMachine -Topology $topology -Name 'vm-c' -Family linux -SubnetName @('subnet-4')
        (Get-ShellSubnet -Result (Invoke-TestPlan -Topology $topology) -Family linux) | Should -BeExactly 'vnet-1/subnet-3'
        $topology2 = New-TestTopology
        Add-TestSubnet -Topology $topology2 -Name 'subnet-3' -Prefix '192.0.2.112/28'
        Add-TestSubnet -Topology $topology2 -Name 'subnet-4' -Prefix '192.0.2.96/28'
        Clear-TestMachine -Topology $topology2
        Add-TestMachine -Topology $topology2 -Name 'vm-a' -Family linux -SubnetName @('subnet-4')
        Add-TestMachine -Topology $topology2 -Name 'vm-b' -Family linux -SubnetName @('subnet-3')
        (Get-ShellSubnet -Result (Invoke-TestPlan -Topology $topology2) -Family linux) | Should -BeExactly 'vnet-1/subnet-4'
    }

    It 'takes the first interface of a machine that lies in a free subnet' {
        $topology = New-TestTopology
        Add-TestSubnet -Topology $topology -Name 'subnet-3' -Prefix '192.0.2.112/28'
        Clear-TestMachine -Topology $topology
        Add-TestMachine -Topology $topology -Name 'vm-a' -Family linux -SubnetName @('subnet-1', 'subnet-3')
        (Get-ShellSubnet -Result (Invoke-TestPlan -Topology $topology) -Family linux) | Should -BeExactly 'vnet-1/subnet-3'
    }

    It 'skips an interface without a subnet, a machine without an interface and a machine in a platform subnet' {
        $topology = New-TestTopology
        Add-TestSubnet -Topology $topology -Name 'subnet-0' -Prefix '192.0.2.96/28'
        Clear-TestMachine -Topology $topology
        Add-TestMachine -Topology $topology -Name 'vm-a' -Family linux -SubnetName @('')
        Add-TestMachine -Topology $topology -Name 'vm-b' -Family linux
        Add-TestMachine -Topology $topology -Name 'vm-c' -Family linux -SubnetName @('GatewaySubnet')
        (Get-ShellSubnet -Result (Invoke-TestPlan -Topology $topology) -Family linux) | Should -BeExactly 'vnet-1/subnet-0'
    }

    It 'matches the id of a subnet ignoring case' {
        $topology = New-TestTopology
        Add-TestSubnet -Topology $topology -Name 'subnet-0' -Prefix '192.0.2.96/28'
        Clear-TestMachine -Topology $topology
        Add-TestMachine -Topology $topology -Name 'vm-a' -Family linux -SubnetName @('subnet-2')
        $topology.nics[0].subnetRef = $topology.nics[0].subnetRef.ToUpperInvariant()
        (Get-ShellSubnet -Result (Invoke-TestPlan -Topology $topology) -Family linux) | Should -BeExactly 'vnet-1/subnet-2'
    }

    It 'refuses a topology with no subnet for a shell: no-shell-subnet' {
        $topology = New-TestTopology
        $topology.networks[0].subnets[1].delegations = @('Microsoft.Web/serverFarms')
        $result = Invoke-TestPlan -Topology $topology
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'topology-unsupported'
        $result.Detail | Should -BeExactly 'no-shell-subnet'
        $result.Plan | Should -BeNullOrEmpty
        $none = New-TestTopology
        $none.networks = @()
        $none.securityGroups = @()
        $none.routeTables = @()
        $none.privateEndpoints = @()
        $none.privateDnsZones = @()
        $none.nics = @()
        (Invoke-TestPlan -Topology $none).Detail | Should -BeExactly 'no-shell-subnet'
    }

    It 'refuses a topology whose next hop is a word outside the seven with unknown-next-hop, and plans nothing' {
        $topology = New-TestTopology
        $topology.routeTables[0].routes[0].nextHopType = 'Bogus'
        $result = Invoke-TestPlan -Topology $topology
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'topology-unsupported'
        $result.Detail | Should -BeExactly 'unknown-next-hop'
        $result.Plan | Should -BeNullOrEmpty
    }

    It 'refuses the group before it reads anything of the topology: a bad group name with a topology that would also be refused' {
        $topology = New-TestTopology
        $topology.routeTables[0].routes[0].nextHopType = 'Bogus'
        $result = Invoke-TestPlan -Topology $topology -Context (New-TestContext -Override @{ TwinRg = 'rg-other' })
        $result.Reason | Should -BeExactly 'twin-group-conflict'
    }
}

Describe 'New-TwinPlan: the coverage of the plan' {
    It 'is partial with the reason max-items and the kinds that were cut taken off the scope: <Cut>' -ForEach @(
        @{ Cut = @('compute'); Inspected = 7 }
        @{ Cut = @('compute', 'nics'); Inspected = 6 }
        @{ Cut = @('compute', 'nics', 'networks'); Inspected = 5 }
    ) {
        $topology = New-TestTopology
        $topology.limits.truncated = $Cut
        $result = Invoke-TestPlan -Topology $topology
        $result.State | Should -BeExactly 'partial'
        $result.Reason | Should -BeExactly 'max-items'
        $result.Detail | Should -BeNullOrEmpty
        $result.Scope.unit | Should -BeExactly 'kind'
        $result.Scope.total | Should -Be 8
        $result.Scope.inspected | Should -Be $Inspected
        $result.Plan | Should -Not -BeNullOrEmpty
        (Test-TwinPlan -Plan $result.Plan).Valid | Should -BeTrue
    }

    It 'is partial with topology-unsupported and several-networks for more than one network' {
        $topology = New-TestTopology
        $base = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network'
        $topology.networks = @($topology.networks) + [pscustomobject]@{
            id = "$base/virtualNetworks/vnet-2"; name = 'vnet-2'; addressSpaces = @('198.51.100.0/24'); dnsServers = @(); peeringCount = 0
            subnets = @([pscustomobject]@{ name = 'subnet-b'; prefixes = @('198.51.100.0/26'); delegations = @(); serviceEndpoints = @(); defaultOutboundAccess = $null; nsgRef = $null; routeTableRef = $null; platform = $false })
        }
        $result = Invoke-TestPlan -Topology $topology
        $result.State | Should -BeExactly 'partial'
        $result.Reason | Should -BeExactly 'topology-unsupported'
        $result.Detail | Should -BeExactly 'several-networks'
        $result.Scope.inspected | Should -Be 8
        @($result.Plan.network.vnets) | Should -HaveCount 2
        (Test-TwinPlan -Plan $result.Plan).Valid | Should -BeTrue
    }

    It 'is partial with topology-unsupported and asg-reference for a rule that names an application security group, and says which rule' {
        $topology = New-TestTopology
        $topology.securityGroups[0].rules[0].sources = @()
        $result = Invoke-TestPlan -Topology $topology
        $result.State | Should -BeExactly 'partial'
        $result.Reason | Should -BeExactly 'topology-unsupported'
        $result.Detail | Should -BeExactly 'asg-reference'
        $item = @($result.Plan.omitted | Where-Object { $_.kind -ceq 'securityRule' })
        $item | Should -HaveCount 1
        ($item[0].ref, $item[0].reason -join '|') | Should -BeExactly 'rule-1|asg-reference'
        (@($result.Plan.network.securityGroups[0].rules | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'rule-2,rule-3'
        (Test-TwinPlan -Plan $result.Plan).Valid | Should -BeTrue
    }

    It 'reads an empty list of destinations as an application security group too, and never as any' {
        $topology = New-TestTopology
        $topology.securityGroups[0].rules[2].destinations = @()
        $result = Invoke-TestPlan -Topology $topology
        $result.Detail | Should -BeExactly 'asg-reference'
        $refs = @($result.Plan.omitted | Where-Object { $_.kind -ceq 'securityRule' } | ForEach-Object { $_.ref })
        ($refs -join ',') | Should -BeExactly 'rule-3'
        (@($result.Plan.network.securityGroups[0].rules | ForEach-Object { $_.name }) -join ',') | Should -BeExactly 'rule-1,rule-2'
    }

    It 'ranks the reasons: max-items before several-networks before asg-reference' {
        $topology = New-TestTopology
        $topology.securityGroups[0].rules[0].sources = @()
        $base = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network'
        $topology.networks = @($topology.networks) + [pscustomobject]@{
            id = "$base/virtualNetworks/vnet-2"; name = 'vnet-2'; addressSpaces = @('198.51.100.0/24'); dnsServers = @(); peeringCount = 0
            subnets = @([pscustomobject]@{ name = 'subnet-b'; prefixes = @('198.51.100.0/26'); delegations = @(); serviceEndpoints = @(); defaultOutboundAccess = $null; nsgRef = $null; routeTableRef = $null; platform = $false })
        }
        $both = Invoke-TestPlan -Topology $topology
        $both.Detail | Should -BeExactly 'several-networks'
        $topology.limits.truncated = @('privateEndpoints')
        $all = Invoke-TestPlan -Topology $topology
        $all.Reason | Should -BeExactly 'max-items'
        $all.Detail | Should -BeNullOrEmpty
        $all.Scope.inspected | Should -Be 7
    }

    It 'stays complete for the by-design allowances alone (platform subnets, peerings, endpoints, routes, DNS)' {
        $result = Invoke-TestPlan
        @($result.Plan.omitted).Count | Should -BeGreaterThan 0
        @($result.Plan.substituted).Count | Should -BeGreaterThan 0
        $result.State | Should -BeExactly 'complete'
    }
}

Describe 'Test-TwinPlan: the schema, the references, the tags, the added items and the isolation rules' {
    BeforeAll {
        $script:PlanResult = Invoke-TestPlan
        $script:PlanText = Get-PlanJson -Value $script:PlanResult.Plan
    }

    It 'judges a plan from an object, from text and from a file alike' {
        $path = Join-Path $TestDrive 'plan.json'
        [System.IO.File]::WriteAllText($path, $script:PlanText, [System.Text.UTF8Encoding]::new($false))
        (Test-TwinPlan -Plan $script:PlanResult.Plan).Valid | Should -BeTrue
        (Test-TwinPlan -Json $script:PlanText).Valid | Should -BeTrue
        (Test-TwinPlan -Path $path).Valid | Should -BeTrue
    }

    It 'judges: <Name>' -ForEach $script:PlanMutation {
        $table = ConvertTo-PlanTable -Plan $script:PlanResult.Plan
        & $Mutate $table
        $result = Test-TwinPlan -Json (ConvertFrom-PlanTable -Table $table)
        $result.Valid | Should -BeFalse
        ($result.Errors -join ',') | Should -BeExactly $Expect
    }

    It 'accepts the plan again after the mutation helpers change nothing (control for the table round trip)' {
        $table = ConvertTo-PlanTable -Plan $script:PlanResult.Plan
        $result = Test-TwinPlan -Json (ConvertFrom-PlanTable -Table $table)
        $result.Valid | Should -BeTrue -Because ($result.Errors -join ',')
        (ConvertFrom-PlanTable -Table $table).Replace("`r`n", "`n") | Should -Not -BeNullOrEmpty
    }

    It 'accepts the documentation member source in a hand-written plan and nothing else there' {
        $table = ConvertTo-PlanTable -Plan $script:PlanResult.Plan
        $table['source'] = 'documentation'
        (Test-TwinPlan -Json (ConvertFrom-PlanTable -Table $table)).Valid | Should -BeTrue
    }

    It 'accepts a guardrails object whose members do not look like secrets, and a nested one' {
        $table = ConvertTo-PlanTable -Plan $script:PlanResult.Plan
        $table['guardrails'] = @{ policies = @(@{ name = 'p1'; effect = 'Audit' }); enforce = $true; level = 2 }
        (Test-TwinPlan -Json (ConvertFrom-PlanTable -Table $table)).Valid | Should -BeTrue
    }

    It 'refuses a member named after each secret word of the member-name rule, in any letter case, in the guardrails and in the tags of the group and of a shell' {
        foreach ($word in @('adminPassword', 'CLIENTSECRET', 'accessToken', 'connectionString', 'storageAccountKey', 'sasToken')) {
            foreach ($place in @('guardrails', 'tags', 'shell tags')) {
                $table = ConvertTo-PlanTable -Plan $script:PlanResult.Plan
                switch ($place) {
                    'guardrails' { $table['guardrails'] = @{ $word = 1 } }
                    'tags' { $table['tags'][$word] = 'x' }
                    'shell tags' { $table['compute']['shells'][0]['tags'][$word] = 'x' }
                }
                $result = Test-TwinPlan -Json (ConvertFrom-PlanTable -Table $table)
                $result.Valid | Should -BeFalse -Because "$word in $place"
                ($result.Errors -join ',') | Should -BeExactly 'schema' -Because "$word in $place"
            }
        }
    }

    It 'says schema, and nothing else, for a text that is not JSON, an empty text, a missing file and a null plan' {
        (Test-TwinPlan -Json 'not json').Errors -join ',' | Should -BeExactly 'schema'
        (Test-TwinPlan -Json '').Errors -join ',' | Should -BeExactly 'schema'
        (Test-TwinPlan -Json '[]').Errors -join ',' | Should -BeExactly 'schema'
        (Test-TwinPlan -Path (Join-Path $TestDrive 'absent.json')).Errors -join ',' | Should -BeExactly 'schema'
        (Test-TwinPlan -Path '').Errors -join ',' | Should -BeExactly 'schema'
        (Test-TwinPlan -Plan $null).Errors -join ',' | Should -BeExactly 'schema'
    }

    It 'orders the errors ordinally and names no value' {
        $table = ConvertTo-PlanTable -Plan $script:PlanResult.Plan
        $table['network']['vnets'][0]['subnets'][0]['nsg'] = 'secret-nsg-name'
        $table['network']['vnets'][0]['subnets'][0]['routeTable'] = 'secret-table-name'
        $result = Test-TwinPlan -Json (ConvertFrom-PlanTable -Table $table)
        ($result.Errors -join ',') | Should -BeExactly 'reference:nsg,reference:route-table'
        ($result.Errors -join ',') | Should -Not -Match 'secret-'
    }

    It 'asks Test-Json again when it answers false, for a process that is starved, and gives up after three answers' {
        $calls = [System.Collections.Generic.List[object]]::new()
        $answers = [System.Collections.Generic.Queue[bool]]::new([bool[]]@($false, $false, $true))
        Mock Test-Json -ModuleName TwinBuilder -MockWith {
            param($Json, $SchemaFile)
            $calls.Add(@{ Json = $Json; Schema = $SchemaFile })
            $answers.Dequeue()
        }.GetNewClosure()
        (Test-TwinPlan -Json $script:PlanText).Valid | Should -BeTrue
        $calls | Should -HaveCount 3
        $calls[0].Schema | Should -BeExactly $script:SchemaPath
        $calls[0].Json | Should -BeExactly $script:PlanText
        $calls.Clear()
        $answers.Clear()
        foreach ($answer in @($false, $false, $false, $true)) { $answers.Enqueue($answer) }
        ((Test-TwinPlan -Json $script:PlanText).Errors -join ',') | Should -BeExactly 'schema'
        $calls | Should -HaveCount 3
    }

    It 'does not trust a schema that accepts everything: the schema file refuses an empty object' {
        (Test-Json -Json '{}' -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:SchemaPath))
        @($schema.required).Count | Should -BeGreaterThan 10
        $schema.additionalProperties | Should -BeFalse
        $schema.'$id' | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/twin-plan.schema.json'
    }
}

Describe 'ConvertTo-TwinBicepParameters: the parameters file of the template' {
    BeforeAll {
        $script:BothPlan = (Invoke-TestPlan).Plan
        $linuxOnly = New-TestTopology
        $linuxOnly.compute = @($linuxOnly.compute | Where-Object { $_.osFamily -ceq 'linux' })
        $script:LinuxPlan = (Invoke-TestPlan -Topology $linuxOnly -Option (New-TestOption -Mutate { param($m1) $m1.Remove('adminCredentialVaultId'); $m1.Remove('adminCredentialName') })).Plan
        $windowsOnly = New-TestTopology
        $windowsOnly.compute = @($windowsOnly.compute | Where-Object { $_.osFamily -ceq 'windows' })
        $script:WindowsPlan = (Invoke-TestPlan -Topology $windowsOnly).Plan
        $noMachine = New-TestTopology
        Clear-TestMachine -Topology $noMachine
        $script:NonePlan = (Invoke-TestPlan -Topology $noMachine).Plan
        $script:BothParameters = ConvertTo-TwinBicepParameters -Plan $script:BothPlan -SshPublicKey $script:SshKey
        $script:BothText = Get-PlanJson -Value $script:BothParameters.Parameters
    }

    It 'is complete and holds one member, parameters, whose members are {value} objects and have the names of the template, in order' {
        $script:BothParameters.State | Should -BeExactly 'complete'
        $script:BothParameters.Reason | Should -BeNullOrEmpty
        $script:BothParameters.Detail | Should -BeNullOrEmpty
        (@($script:BothParameters.Parameters.PSObject.Properties.Name) -join ',') | Should -BeExactly 'parameters'
        $names = @($script:BothParameters.Parameters.parameters.PSObject.Properties.Name)
        ($names -join ',') | Should -BeExactly 'location,groupName,groupMode,tags,vnets,securityGroups,routeTables,privateDnsZones,shells,identityName,primaryVnetName,adminSshPublicKey,adminCredentialVaultId,adminCredentialName'
        foreach ($name in $names) { (@($script:BothParameters.Parameters.parameters.$name.PSObject.Properties.Name) -join ',') | Should -BeExactly 'value' }
        $script:BothText | Should -Not -Match '\$schema'
        $script:BothText | Should -Not -Match 'contentVersion'
    }

    It 'writes the region as location, and the group, its mode and its tags as the plan has them' {
        $p = $script:BothParameters.Parameters.parameters
        $p.location.value | Should -BeExactly 'westeurope'
        $p.groupName.value | Should -BeExactly 'rg-forge-dt-16c-run-1'
        $p.groupMode.value | Should -BeExactly 'create'
        (Get-PlanJson -Value $p.tags.value) | Should -BeExactly (Get-PlanJson -Value $script:BothPlan.tags)
        $p.identityName.value | Should -BeExactly $script:BothPlan.identity.name
        $p.primaryVnetName.value | Should -BeExactly 'vnet-1'
    }

    It 'writes the four lists of the network exactly as the plan has them' {
        $p = $script:BothParameters.Parameters.parameters
        (Get-PlanJson -Value $p.vnets.value) | Should -BeExactly (Get-PlanJson -Value $script:BothPlan.network.vnets)
        (Get-PlanJson -Value $p.securityGroups.value) | Should -BeExactly (Get-PlanJson -Value $script:BothPlan.network.securityGroups)
        (Get-PlanJson -Value $p.routeTables.value) | Should -BeExactly (Get-PlanJson -Value $script:BothPlan.network.routeTables)
        (Get-PlanJson -Value $p.privateDnsZones.value) | Should -BeExactly (Get-PlanJson -Value $script:BothPlan.network.privateDnsZones)
    }

    It 'writes the shells without auth, each with the tags of the plan' {
        $shells = @($script:BothParameters.Parameters.parameters.shells.value)
        $shells | Should -HaveCount 2
        for ($index = 0; $index -lt 2; $index++) {
            (@($shells[$index].PSObject.Properties.Name) -join ',') | Should -BeExactly 'name,osFamily,size,image,securityType,subnetRef,tags'
            (Get-PlanJson -Value $shells[$index].tags) | Should -BeExactly (Get-PlanJson -Value $script:BothPlan.compute.shells[$index].tags)
            (Get-PlanJson -Value $shells[$index].image) | Should -BeExactly (Get-PlanJson -Value $script:BothPlan.compute.shells[$index].image)
        }
    }

    It 'keeps a list of one a list in the text' {
        $script:BothText | Should -Match '"vnets": \{\s+"value": \[\s+\{'
        $script:BothText | Should -Match '"securityGroups": \{\s+"value": \[\s+\{'
    }

    It 'writes the key parameters that the shells need and no other: <Name>' -ForEach @(
        @{ Name = 'a Linux and a Windows shell'; Plan = 'BothPlan'; Expect = 'adminSshPublicKey,adminCredentialVaultId,adminCredentialName' }
        @{ Name = 'a Linux shell only'; Plan = 'LinuxPlan'; Expect = 'adminSshPublicKey' }
        @{ Name = 'a Windows shell only'; Plan = 'WindowsPlan'; Expect = 'adminCredentialVaultId,adminCredentialName' }
        @{ Name = 'no shell'; Plan = 'NonePlan'; Expect = '' }
    ) {
        $plan = Get-Variable -Name $Plan -Scope Script -ValueOnly
        $result = ConvertTo-TwinBicepParameters -Plan $plan -SshPublicKey $script:SshKey
        $result.State | Should -BeExactly 'complete'
        $names = @($result.Parameters.parameters.PSObject.Properties.Name)
        $tail = @($names | Select-Object -Skip 11)
        ($tail -join ',') | Should -BeExactly $Expect
        $names[0..10] -join ',' | Should -BeExactly 'location,groupName,groupMode,tags,vnets,securityGroups,routeTables,privateDnsZones,shells,identityName,primaryVnetName'
    }

    It 'writes the vault and the secret name of the first Windows shell as two parameters' {
        $p = $script:BothParameters.Parameters.parameters
        $p.adminCredentialVaultId.value | Should -BeExactly $script:VaultId
        $p.adminCredentialName.value | Should -BeExactly 'twin-admin'
    }

    It 'writes the key once, as adminSshPublicKey and nowhere else, and never in the plan' {
        $p = $script:BothParameters.Parameters.parameters
        $p.adminSshPublicKey.value | Should -BeExactly $script:SshKey
        ([regex]::Matches($script:BothText, [regex]::Escape($script:SshKey))).Count | Should -Be 1
        (Get-PlanJson -Value $script:BothPlan).Contains($script:SshKey) | Should -BeFalse
    }

    It 'refuses a Linux shell without a key of the accepted shape, names no value and returns no parameters: <Name>' -ForEach $script:SshKeyRefused {
        $result = ConvertTo-TwinBicepParameters -Plan $script:BothPlan -SshPublicKey $Key
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'ssh-key'
        $result.Parameters | Should -BeNullOrEmpty
        if ($Key.Length -gt 0) { (Get-PlanJson -Value $result).Contains($Key) | Should -BeFalse }
    }

    It 'refuses a missing key, a key that is null and a key that is not text' {
        foreach ($value in @($null, 5, @('ssh-ed25519 AAAA'))) {
            $result = ConvertTo-TwinBicepParameters -Plan $script:BothPlan -SshPublicKey $value
            $result.Detail | Should -BeExactly 'ssh-key'
        }
        (ConvertTo-TwinBicepParameters -Plan $script:BothPlan).Detail | Should -BeExactly 'ssh-key'
    }

    It 'accepts the key: <Name>' -ForEach $script:SshKeyAccepted {
        $result = ConvertTo-TwinBicepParameters -Plan $script:LinuxPlan -SshPublicKey $Key
        $result.State | Should -BeExactly 'complete'
        $result.Parameters.parameters.adminSshPublicKey.value | Should -BeExactly $Key
    }

    It 'ignores a key, valid or not, that no shell needs, and writes none' {
        foreach ($key in @('garbage', $script:SshKey, $null)) {
            $result = ConvertTo-TwinBicepParameters -Plan $script:WindowsPlan -SshPublicKey $key
            $result.State | Should -BeExactly 'complete'
            $result.Parameters.parameters.PSObject.Properties.Name | Should -Not -Contain 'adminSshPublicKey'
        }
        (ConvertTo-TwinBicepParameters -Plan $script:NonePlan).State | Should -BeExactly 'complete'
    }

    It 'writes networkFlavor only for the flavor avm' {
        $avm = (Invoke-TestPlan -Flavor avm).Plan
        $result = ConvertTo-TwinBicepParameters -Plan $avm -SshPublicKey $script:SshKey
        $result.Parameters.parameters.networkFlavor.value | Should -BeExactly 'avm'
        $script:BothParameters.Parameters.parameters.PSObject.Properties.Name | Should -Not -Contain 'networkFlavor'
    }

    It 'refuses a Windows shell whose Key Vault pair is missing or differs from that of another Windows shell: <Name>' -ForEach @(
        @{ Name = 'no secret name'; Mutate = { param($m3) $m3['compute']['shells'][1]['auth'].Remove('adminCredentialName') } }
        @{ Name = 'no vault id'; Mutate = { param($m3) $m3['compute']['shells'][1]['auth'].Remove('adminCredentialVaultId') } }
        @{ Name = 'no auth at all'; Mutate = { param($m3) $m3['compute']['shells'][1].Remove('auth') } }
        @{ Name = 'another secret name on the second Windows shell'; Mutate = { param($m3) $m3['compute']['shells'] += ($m3['compute']['shells'][1] | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable); $m3['compute']['shells'][2]['auth']['adminCredentialName'] = 'other' } }
        @{ Name = 'another vault on the second Windows shell'; Mutate = { param($m3) $m3['compute']['shells'] += ($m3['compute']['shells'][1] | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable); $m3['compute']['shells'][2]['auth']['adminCredentialVaultId'] = $m3['compute']['shells'][2]['auth']['adminCredentialVaultId'].Replace('kv-twin1', 'kv-other') } }
    ) {
        $table = ConvertTo-PlanTable -Plan $script:BothPlan
        & $Mutate $table
        $result = ConvertTo-TwinBicepParameters -Plan $table -SshPublicKey $script:SshKey
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'key-access'
        $result.Detail | Should -BeExactly 'credential-reference'
        $result.Parameters | Should -BeNullOrEmpty
    }

    It 'accepts two Windows shells that share one pair' {
        $table = ConvertTo-PlanTable -Plan $script:BothPlan
        $table['compute']['shells'] += ($table['compute']['shells'][1] | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable)
        (ConvertTo-TwinBicepParameters -Plan $table -SshPublicKey $script:SshKey).State | Should -BeExactly 'complete'
    }

    It 'names as the primary network that of the first shell, else the first network by name, else nothing' {
        (ConvertTo-TwinBicepParameters -Plan $script:NonePlan).Parameters.parameters.primaryVnetName.value | Should -BeExactly 'vnet-1'
        $table = ConvertTo-PlanTable -Plan $script:NonePlan
        $table['network']['vnets'] = @()
        (ConvertTo-TwinBicepParameters -Plan $table).Parameters.parameters.primaryVnetName.value | Should -BeExactly ''
        $topology = New-TestTopology
        $base = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft'
        $topology.networks = @($topology.networks) + [pscustomobject]@{
            id = "$base.Network/virtualNetworks/vnet-9"; name = 'vnet-9'; addressSpaces = @('198.51.100.0/24'); dnsServers = @(); peeringCount = 0
            subnets = @([pscustomobject]@{ name = 's0'; prefixes = @('198.51.100.0/26'); delegations = @(); serviceEndpoints = @(); defaultOutboundAccess = $null; nsgRef = $null; routeTableRef = $null; platform = $false })
        }
        Clear-TestMachine -Topology $topology
        $topology.compute = @([pscustomobject]@{ id = "$base.Compute/virtualMachines/vm-w"; name = 'vm-w'; osFamily = 'windows'; size = 'Standard_D2s_v5'; securityType = $null; zones = @() })
        $topology.nics = @([pscustomobject]@{ id = "$base.Network/networkInterfaces/nic-w"; name = 'nic-w'; subnetRef = "$base.Network/virtualNetworks/vnet-9/subnets/s0"; hasPublicAddress = $false; vmRef = "$base.Compute/virtualMachines/vm-w" })
        $plan = (Invoke-TestPlan -Topology $topology).Plan
        $plan.compute.shells[0].subnetRef | Should -BeExactly 'vnet-9/s0'
        (ConvertTo-TwinBicepParameters -Plan $plan).Parameters.parameters.primaryVnetName.value | Should -BeExactly 'vnet-9'
    }

    It 'holds no name and no value that looks like a password, a secret or a key, apart from adminSshPublicKey (the one named exception)' {
        @(Find-SecretShape -Value $script:BothParameters.Parameters -AllowedPath @('$.parameters.adminSshPublicKey')) | Should -HaveCount 0
        @(Find-SecretShape -Value $script:BothParameters.Parameters) | Should -HaveCount 1
        @(Find-SecretShape -Value $script:BothPlan) | Should -HaveCount 0
        @(Find-SecretShape -Value $script:LinuxPlan) | Should -HaveCount 0
        @(Find-SecretShape -Value (ConvertTo-TwinBicepParameters -Plan $script:WindowsPlan).Parameters) | Should -HaveCount 0
        @(Find-SecretShape -Value (ConvertTo-TwinBicepParameters -Plan $script:NonePlan).Parameters) | Should -HaveCount 0
    }

    It 'finds a planted secret by name and by value (control for the walker)' {
        @(Find-SecretShape -Value ([pscustomobject]@{ adminPassword = 'x' })) | Should -HaveCount 1
        @(Find-SecretShape -Value @{ parameters = @{ clientSecret = @{ value = 'x' } } }) | Should -HaveCount 1
        @(Find-SecretShape -Value @{ a = @(@{ b = ('-----BEGIN OPENSSH ' + 'PRIVATE KEY-----') }) }) | Should -HaveCount 1
        @(Find-SecretShape -Value @{ a = 'DefaultEndpointsProtocol=https;AccountKey=abc' }) | Should -HaveCount 1
        @(Find-SecretShape -Value @{ a = ('A' * 80) }) | Should -HaveCount 1
        @(Find-SecretShape -Value @{ a = 'https://x/y?sig=abc' }) | Should -HaveCount 1
        @(Find-SecretShape -Value ([pscustomobject]@{ fine = 'value'; list = @(1, 'two') })) | Should -HaveCount 0
    }

    It 'holds no address of a network interface, no DNS server and no outside appliance in the parameters' {
        $script:BothText | Should -Not -Match '198\.51\.100\.5'
        $script:BothText | Should -Not -Match '198\.51\.100\.4'
    }
}

Describe 'The plan fixtures: documentation plans that the schema, the references, the tags and the isolation rules accept' {
    It 'are exactly these files, so that a fixture that disappears is noticed' {
        (@(Get-ChildItem -LiteralPath $script:FixtureRoot -Filter '*.json' -File | ForEach-Object { $_.BaseName } | Sort-Object { $_ } -CaseSensitive) -join ',') | Should -BeExactly 'adopt-mode,allowances,custom-dns,delegated-subnet,linux-only,mixed,no-vms,platform-subnets,qualified-refs,routes,windows-only'
        (@(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'invalid') -Filter '*.json' -File | ForEach-Object { $_.BaseName } | Sort-Object { $_ } -CaseSensitive) -join ',') | Should -BeExactly 'add-ons,public-subnet,removed-next-hop,secret-member,unknown-next-hop'
        (@(Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'observed') -Filter '*.json' -File | ForEach-Object { $_.BaseName }) -join ',') | Should -BeExactly 'clean'
    }

    It 'validates as a plan, by the schema and by every other check of Test-TwinPlan: <Name>' -ForEach $script:PlanFixture {
        $result = Test-TwinPlan -Path $Path
        $result.Valid | Should -BeTrue -Because ($result.Errors -join ',')
    }

    It 'validates by the boolean of Test-Json against the schema file: <Name>' -ForEach $script:PlanFixture {
        (Test-Json -Json ([System.IO.File]::ReadAllText($Path)) -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'says that it is a documentation plan when it is hand-written, and the generated one says nothing: <Name>' -ForEach $script:PlanFixture {
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($Path))
        if ($Name -ceq 'mixed') { $document.PSObject.Properties.Name | Should -Not -Contain 'source' }
        else { $document.source | Should -BeExactly 'documentation' }
    }

    It 'holds no secret-shaped name or value, no GUID and no address outside the documentation ranges: <Name>' -ForEach $script:PlanFixture {
        $text = [System.IO.File]::ReadAllText($Path)
        @(Get-PlanFixtureLeak -Text $text) | Should -HaveCount 0
        @(Find-SecretShape -Value (ConvertFrom-Json -InputObject $text)) | Should -HaveCount 0
    }

    It 'holds no value that the rule fixtures forbid in a plan: <Name>' -ForEach $script:PlanFixture {
        $text = [System.IO.File]::ReadAllText($Path)
        foreach ($rule in (Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'reip') -Filter '*.json' -File)) {
            $fixture = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($rule.FullName))
            foreach ($forbidden in @($fixture.expected.forbiddenValues)) { $text.Contains([string]$forbidden) | Should -BeFalse -Because "$($rule.BaseName) forbids $forbidden" }
        }
    }

    It 'gives the four run tags that the stack takes, and the same run id in every one: <Name>' -ForEach $script:PlanFixture {
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($Path))
        $tag = ConvertTo-TwinRunTag -Tag $document.tags
        Test-ForgeRunTag -RunTag $tag -RunId $document.runId | Should -BeTrue
    }

    It 'is the output of the real builder for the expected topology: mixed' {
        $text = ((Get-PlanJson -Value (Invoke-TestPlan).Plan).Replace($script:VaultId, $script:PlaceholderVaultId) + "`n").Replace("`r`n", "`n")
        $file = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'mixed.json')).Replace("`r`n", "`n")
        $file | Should -BeExactly $text
    }

    It 'shows every pair of kind and reason of the closed lists, as the schema enumerates them' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:SchemaPath)) -Depth 50
        $defined = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($list in @('omittedItem', 'substitutedItem', 'addedItem')) {
            foreach ($branch in @($schema.'$defs'.$list.oneOf)) { [void]$defined.Add(('{0}|{1}|{2}' -f $list, $branch.properties.kind.const, $branch.properties.reason.const)) }
        }
        $shown = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($file in (Get-ChildItem -LiteralPath $script:FixtureRoot -Filter '*.json' -File)) {
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.FullName))
            foreach ($item in @($document.omitted)) { [void]$shown.Add(('omittedItem|{0}|{1}' -f $item.kind, $item.reason)) }
            foreach ($item in @($document.substituted)) { [void]$shown.Add(('substitutedItem|{0}|{1}' -f $item.kind, $item.reason)) }
            foreach ($item in @($document.added)) { [void]$shown.Add(('addedItem|{0}|{1}' -f $item.kind, $item.reason)) }
        }
        $defined.Count | Should -Be 13
        ($shown -join ';') | Should -BeExactly ($defined -join ';')
    }

    It 'writes a ref as parent slash child only where the same child name occurs under two parents: qualified-refs, and a bare ref in allowances' {
        $qualified = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'qualified-refs.json')))
        @($qualified.omitted | ForEach-Object { $_.ref }) | Should -Contain 'vnet-1/GatewaySubnet'
        @($qualified.omitted | ForEach-Object { $_.ref }) | Should -Contain 'nsg-2/rule-1'
        @($qualified.substituted | ForEach-Object { $_.ref }) | Should -Contain 'rt-2/route-1'
        $bare = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'allowances.json')))
        foreach ($item in @($bare.omitted) + @($bare.substituted)) { $item.ref | Should -Not -Match '/' }
    }

    It 'refuses the plan, and only for the one defect that it plants: <Name>' -ForEach $script:InvalidFixture {
        $path = Join-Path (Join-Path $script:FixtureRoot 'invalid') ($Name + '.json')
        $result = Test-TwinPlan -Path $path
        $result.Valid | Should -BeFalse
        ($result.Errors -join ',') | Should -BeExactly 'schema'
        $protected = [regex]::Replace([System.IO.File]::ReadAllText($path), '"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)"', '"D$1"')
        $table = ConvertFrom-Json -InputObject $protected -AsHashtable -Depth 30
        & $Fix $table
        $mended = Test-TwinPlan -Json (ConvertFrom-PlanTable -Table $table)
        $mended.Valid | Should -BeTrue -Because ($mended.Errors -join ',')
    }

    It 'says in each refused plan that it is a documentation plan, and the secret-shaped one is the only plan with such a name' {
        foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $script:FixtureRoot 'invalid') -Filter '*.json' -File)) {
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.FullName))
            $document.source | Should -BeExactly 'documentation'
            $shape = @(Find-SecretShape -Value $document)
            if ($file.BaseName -ceq 'secret-member') { $shape | Should -HaveCount 1 } else { $shape | Should -HaveCount 0 }
        }
    }
}

# (end of part 5)

BeforeDiscovery {
    # A refusal of the module that needs no read in Azure: the row that fails (its id and how many rows lead up to it, that one included), what its message says, and the change that causes it. $s holds
    # Option, Override (members of the context), Topology (a table), TopologyText, NoTopology and Key (the SSH public key of the environment).
    $script:BuilderRefusal = @(
        @{ Name = 'no tags'; Words = 'twelve ForgeTags'; Setup = { param($s) $s.Option.Remove('tags') } }
        @{ Name = 'a tag value that is empty, and the key is named'; Words = 'Key: forge-owner'; Setup = { param($s) $s.Option['tags']['forge-owner'] = '' } }
        @{ Name = 'a tag key that does not belong, and the key is named'; Words = 'Key: forge-extra'; Setup = { param($s) $s.Option['tags']['forge-extra'] = 'x' } }
        @{ Name = 'an option that does not exist'; Words = 'does not have'; Setup = { param($s) $s.Option['bogus'] = 1 } }
        @{ Name = 'a size that is not approved'; Words = 'approved sizes'; Setup = { param($s) $s.Option['shellSize'] = 'Standard_D2s_v5' } }
        @{ Name = 'shellsPerOsFamily 4'; Words = 'from 1 to 3'; Setup = { param($s) $s.Option['shellsPerOsFamily'] = 4 } }
        @{ Name = 'a lab that is not valid'; Words = 'lab is not'; Setup = { param($s) $s.Option['lab'] = 'A' } }
        @{ Name = 'an add-on'; Words = 'names an add-on'; Setup = { param($s) $s.Option['addOns'] = @('x') } }
        @{ Name = 'no topology artifact'; Words = 'topology artifact was not found'; Setup = { param($s) $s.NoTopology = $true } }
        @{ Name = 'a topology artifact that is not a topology'; Words = 'does not match its schema'; Setup = { param($s) $s.TopologyText = '{"schemaVersion": 1}' } }
        @{ Name = 'a topology artifact that is not JSON'; Words = 'does not match its schema'; Setup = { param($s) $s.TopologyText = 'this is not json' } }
        @{ Name = 'a run id that is not valid'; Words = 'run id is not'; Setup = { param($s) $s.Override['RunId'] = 'Run 1' } }
        @{ Name = 'a lifetime that is not valid'; Words = 'lifetime of the run'; Setup = { param($s) $s.Override['Extension'] = [pscustomobject]@{ TtlMinutes = 0 } } }
        @{ Name = 'a region that is not valid'; Id = 'region'; RowCount = 2; Words = 'region of the run'; Setup = { param($s) $s.Override['Region'] = 'West Europe' } }
        @{ Name = 'no Windows credential pair'; Id = 'key-access'; RowCount = 3; Words = 'pair adminCredentialVaultId'; Setup = { param($s) $s.Option.Remove('adminCredentialVaultId'); $s.Option.Remove('adminCredentialName') } }
        @{ Name = 'a vault id that is not a vault'; Id = 'key-access'; RowCount = 3; Words = 'adminCredentialVaultId is not'; Setup = { param($s) $s.Option['adminCredentialVaultId'] = '/subscriptions/x' } }
        @{ Name = 'a secret name that is not valid'; Id = 'key-access'; RowCount = 3; Words = 'adminCredentialName is not'; Setup = { param($s) $s.Option['adminCredentialName'] = 'a b' } }
        @{ Name = 'no SSH public key'; Words = 'FORGE_CELL_SSH_PUBKEY'; Setup = { param($s) $s.Key = '' } }
        @{ Name = 'an SSH key that is a private key'; Words = 'FORGE_CELL_SSH_PUBKEY'; Setup = { param($s) $s.Key = ('-----BEGIN OPENSSH ' + 'PRIVATE KEY-----') } }
        @{ Name = 'an SSH key without a blob'; Words = 'FORGE_CELL_SSH_PUBKEY'; Setup = { param($s) $s.Key = 'ssh-ed25519' } }
        @{ Name = 'an SSH key with a character that a key does not have'; Words = 'FORGE_CELL_SSH_PUBKEY'; Setup = { param($s) $s.Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0FakeKey!bad' } }
        @{ Name = 'a twin group that is the source group'; Id = 'twin-group-conflict'; RowCount = 4; Words = 'is the source group'; Setup = { param($s) $s.Override['TwinRg'] = 'rg-src-1' } }
        @{ Name = 'a twin group that has no allowed prefix'; Id = 'twin-group-conflict'; RowCount = 4; Words = 'not a name that the twin may use'; Setup = { param($s) $s.Override['TwinRg'] = 'rg-other' } }
        @{ Name = 'a route with a next-hop type that nobody knows'; Id = 'topology-unsupported'; RowCount = 4; Words = 'documented vocabulary'; Setup = { param($s) $s.Topology['routeTables'][0]['routes'][0]['nextHopType'] = 'Bogus' } }
        @{ Name = 'no subnet that a shell may use'; Id = 'topology-unsupported'; RowCount = 4; Words = 'no subnet that a compute shell may use'; Setup = { param($s) foreach ($subnet in $s.Topology['networks'][0]['subnets']) { $subnet['delegations'] = @('Microsoft.Web/serverFarms') } } }
    )
    $script:BuilderRefusal = @($script:BuilderRefusal | ForEach-Object {
            if (-not $_.ContainsKey('Id')) { $_['Id'] = 'customer-config'; $_['RowCount'] = 1 }
            $_
        })
    $script:BuilderGroupCase = @(
        @{ Name = 'the group is not there: create'; State = 'absent'; Tag = @{ drillId = 'run-1' }; Resource = @(); Calls = 1; Expected = 'complete'; Mode = 'create' }
        @{ Name = 'the group carries this run and its resources too: adopt'; State = 'exists'; Tag = @{ drillId = 'run-1' }; Resource = @(@{ id = 'x'; tags = @{ drillId = 'run-1' } }); Calls = 2; Expected = 'complete'; Mode = 'adopt' }
        @{ Name = 'the group carries this run and holds a resource with no tags: adopt'; State = 'exists'; Tag = @{ drillId = 'run-1' }; Resource = @(@{ id = 'x'; tags = @{} }); Calls = 2; Expected = 'complete'; Mode = 'adopt' }
        @{ Name = 'the group exists and has no tags'; State = 'exists'; Tag = @{}; Resource = @(); Calls = 2; Expected = 'unavailable'; Mode = '' }
        @{ Name = 'the group carries the tag of another run'; State = 'exists'; Tag = @{ drillId = 'run-2' }; Resource = @(); Calls = 2; Expected = 'unavailable'; Mode = '' }
        @{ Name = 'the group holds a resource of another run'; State = 'exists'; Tag = @{ drillId = 'run-1' }; Resource = @(@{ id = 'x'; tags = @{ drillId = 'run-2' } }); Calls = 2; Expected = 'unavailable'; Mode = '' }
        @{ Name = 'the group answers 403'; State = 'forbidden'; Tag = @{}; Resource = @(); Calls = 1; Expected = 'unavailable'; Mode = '' }
        @{ Name = 'the resources of the group cannot be read'; State = 'unreadable-resources'; Tag = @{ drillId = 'run-1' }; Resource = @(); Calls = 2; Expected = 'unavailable'; Mode = '' }
    )
    $script:BuilderPartial = @(
        @{ Name = 'a kind of the topology was cut'; Reason = 'max-items'; Inspected = 7; Setup = { param($t) $t['limits']['truncated'] = @('compute') } }
        @{ Name = 'two kinds were cut'; Reason = 'max-items'; Inspected = 6; Setup = { param($t) $t['limits']['truncated'] = @('compute', 'nics') } }
        @{ Name = 'there is more than one network'; Reason = 'topology-unsupported'; Inspected = 8; Setup = { param($t) $t['networks'] = @($t['networks']) + @(@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-2'; name = 'vnet-2'; addressSpaces = @('198.51.100.0/24'); dnsServers = @(); peeringCount = 0; subnets = @(@{ name = 'subnet-b'; prefixes = @('198.51.100.0/26'); delegations = @(); serviceEndpoints = @(); defaultOutboundAccess = $null; nsgRef = $null; routeTableRef = $null; platform = $false }) }) } }
        @{ Name = 'a rule names an application security group'; Reason = 'topology-unsupported'; Inspected = 8; Setup = { param($t) $t['securityGroups'][0]['rules'][0]['sources'] = @() } }
    )
    $script:BuilderFamilyCase = @(
        @{ Name = 'a Windows source needs no SSH key and no Linux shell'; Families = 'windows'; Key = $false; Pair = $true; Setup = { param($t) $t['compute'] = @($t['compute'] | Where-Object { $_['osFamily'] -ceq 'windows' }) } }
        @{ Name = 'a Linux source needs no Windows credential pair and no Windows shell'; Families = 'linux'; Key = $true; Pair = $false; Setup = { param($t) $t['compute'] = @($t['compute'] | Where-Object { $_['osFamily'] -ceq 'linux' }) } }
        @{ Name = 'a source without machines needs neither and has no shell'; Families = ''; Key = $false; Pair = $false; Setup = { param($t) $t['compute'] = @(); $t['nics'] = @() } }
    )
}

Describe 'twin-builder.ps1: the stage module writes the plan and the parameters of the twin' {
    BeforeAll {
        $script:BuilderEntry = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'twin-builder.ps1'
        $script:BuilderDescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'twin-builder.json'
        $script:ExpectedTopologyPath = Join-Path $script:TopologyDir 'expected-topology.json'
        $script:EntrySub = '00000000-0000-0000-0000-000000000000'
        $script:KeyBlob = 'AAAAC3NzaC1lZDI1NTE5AAAAIOo0FakeKeyForTestsOnly'
        $script:SavedKey = $env:FORGE_CELL_SSH_PUBKEY
        Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1')

        function Set-KeyVariable {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([AllowNull()][AllowEmptyString()][string]$Value)
            if ([string]::IsNullOrEmpty($Value)) { Remove-Item -LiteralPath 'Env:\FORGE_CELL_SSH_PUBKEY' -ErrorAction SilentlyContinue }
            else { Set-Item -LiteralPath 'Env:\FORGE_CELL_SSH_PUBKEY' -Value $Value }
        }

        # The topology of the expected fixture as a table that a test can change. A date-looking text is protected on the way in and restored on the way out (ConvertFrom-PlanTable).
        function Get-TopologyTable {
            $text = [regex]::Replace([System.IO.File]::ReadAllText($script:ExpectedTopologyPath), '"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)"', '"D$1"')
            ConvertFrom-Json -InputObject $text -AsHashtable -Depth 30
        }

        # A fresh artifacts folder in the test drive with the topology artifact in it: the expected topology, or the table of -Topology, or the text of -TopologyText, or none with -NoTopology.
        function New-BuilderRoot {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([switch]$NoTopology, [hashtable]$Topology, [AllowEmptyString()][string]$TopologyText)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $folder = Join-Path $root 'stage-modules' 'deploy'
            [void][System.IO.Directory]::CreateDirectory($folder)
            if (-not $NoTopology) {
                $content = [System.IO.File]::ReadAllText($script:ExpectedTopologyPath)
                if ($PSBoundParameters.ContainsKey('TopologyText')) { $content = $TopologyText }
                elseif ($PSBoundParameters.ContainsKey('Topology')) { $content = ConvertFrom-PlanTable -Table $Topology }
                [System.IO.File]::WriteAllText((Join-Path $folder 'topology-reader.topology.json'), $content, [System.Text.UTF8Encoding]::new($false))
            }
            $root
        }

        function New-BuilderContext {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
            param([Parameter(Mandatory)][string]$Artifacts, [hashtable]$Override = @{})
            $members = @{ ArtifactsDir = $Artifacts; SubscriptionId = $script:EntrySub; Manifest = [pscustomobject]@{}; CellType = 'recovery-twin-ephemeral'; Stage = 'deploy'; DeadlineUtc = [datetime]::UtcNow.AddMinutes(10) }
            foreach ($key in $Override.Keys) { $members[$key] = $Override[$key] }
            New-TestContext -Override $members
        }

        function Invoke-BuilderEntry {
            param([Parameter(Mandatory)]$Context, [Parameter(Mandatory)]$Option, [switch]$Preflight)
            $table = [hashtable]$Option
            if ($Preflight) { return , @(& $script:BuilderEntry -Context $Context -Options $table -Preflight) }
            & $script:BuilderEntry -Context $Context -Options $table
        }

        # The fake Azure of the group read (the one read of the module): the group is absent (404), exists (its tags, then its resources), answers 403, or exists and has resources that cannot be read (500).
        function Install-GroupDoor {
            param([string]$State = 'absent', [hashtable]$Tag = @{ drillId = 'run-1' }, [object[]]$Resource = @())
            $door = [pscustomobject]@{ Calls = [System.Collections.Generic.List[string]]::new() }
            $closure = @{ State = $State; Tag = $Tag; Resource = $Resource; Calls = $door.Calls }
            Mock Invoke-ScanAzRest -ModuleName TwinStack -MockWith {
                param($Uri)
                $closure.Calls.Add($Uri)
                $isList = $Uri -like '*/resources?*'
                $status = 0
                if ($closure.State -ceq 'absent' -and -not $isList) { $status = 404 }
                elseif ($closure.State -ceq 'forbidden' -and -not $isList) { $status = 403 }
                elseif ($closure.State -ceq 'unreadable-resources' -and $isList) { $status = 500 }
                if ($status -ne 0) {
                    $failure = [ScanAzRestFailed]::new(1, $status, 'Code', [string[]]@(), "az rest failed: exit code 1, status $status.")
                    throw [System.Management.Automation.ErrorRecord]::new($failure, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
                if ($isList) { return @{ value = $closure.Resource } }
                @{ tags = $closure.Tag }
            }.GetNewClosure()
            $door
        }

        function Get-TreeSnapshot {
            param([Parameter(Mandatory)][string]$Root)
            (@(Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName | ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks })) -join "`n"
        }

        function Get-BuilderFile {
            param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][ValidateSet('plan', 'parameters')][string]$Kind)
            Join-Path $Root 'stage-modules' 'deploy' "twin-builder.$Kind.json"
        }

        function Get-SchemaPattern {
            # Every pattern of a parsed schema, at every depth.
            param([AllowNull()]$Node)
            if ($null -eq $Node -or $Node -is [string] -or $Node -is [System.ValueType]) { return }
            if ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [System.Collections.IDictionary]) { foreach ($item in $Node) { Get-SchemaPattern -Node $item }; return }
            foreach ($property in $Node.PSObject.Properties) {
                if ($property.Name -ceq 'pattern' -and $property.Value -is [string]) { $property.Value }
                else { Get-SchemaPattern -Node $property.Value }
            }
        }

        # Whether the options pass the option schema of the descriptor: the boolean verdict of Test-Json.
        function Test-DescriptorOption {
            param([Parameter(Mandatory)]$Option)
            $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:BuilderDescriptorPath)) -Depth 30
            $schema = ConvertTo-Json -InputObject $descriptor.options.schema -Depth 30
            [bool](ConvertTo-Json -InputObject $Option -Depth 10 | Test-Json -Schema $schema -ErrorAction SilentlyContinue)
        }
    }

    BeforeEach {
        Set-KeyVariable -Value $script:SshKey
    }

    AfterAll {
        Set-KeyVariable -Value $script:SavedKey
    }

    It 'answers -Preflight with the rows customer-config, region and key-access, all ok, with no read in Azure and no file written' {
        $root = New-BuilderRoot
        $door = Install-GroupDoor
        $before = Get-TreeSnapshot -Root $root
        $rows = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption) -Preflight
        $rows | Should -HaveCount 3
        (@($rows | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'customer-config,region,key-access'
        (@($rows | ForEach-Object { $_.kind }) -join ',') | Should -BeExactly 'customer-config,region,rbac'
        foreach ($row in $rows) {
            $row.ok | Should -BeTrue
            (@($row.PSObject.Properties.Name) -join ',') | Should -BeExactly 'id,ok,kind,message'
        }
        $door.Calls.Count | Should -Be 0
        Get-TreeSnapshot -Root $root | Should -BeExactly $before
    }

    It 'refuses offline, with the same token in the pre-flight and in the run, and reads nothing in Azure and writes no file: <Name>' -ForEach $script:BuilderRefusal {
        $state = @{ Option = (New-TestOption); Override = @{}; Topology = (Get-TopologyTable); TopologyText = $null; NoTopology = $false; Key = $script:SshKey }
        & $Setup $state
        $root = $(if ($state.NoTopology) { New-BuilderRoot -NoTopology } elseif ($null -ne $state.TopologyText) { New-BuilderRoot -TopologyText $state.TopologyText } else { New-BuilderRoot -Topology $state.Topology })
        Set-KeyVariable -Value $state.Key
        Mock Get-TwinFlavor -MockWith { 'handwritten' }
        $door = Install-GroupDoor
        $context = New-BuilderContext -Artifacts $root -Override $state.Override
        $rows = Invoke-BuilderEntry -Context $context -Option $state.Option -Preflight
        $rows | Should -HaveCount $RowCount
        foreach ($earlier in @($rows | Select-Object -First ($RowCount - 1))) { $earlier.ok | Should -BeTrue }
        $failing = @($rows)[$RowCount - 1]
        $failing.id | Should -BeExactly $Id
        $failing.ok | Should -BeFalse
        $failing.message | Should -Match $Words
        $failing.remediation.Length | Should -BeGreaterThan 0
        $result = Invoke-BuilderEntry -Context $context -Option $state.Option
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Id
        @($result.findings) | Should -HaveCount 0
        $door.Calls.Count | Should -Be 0
        Should -Invoke Get-TwinFlavor -Times 0 -Exactly
        Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind plan) | Should -BeFalse
        Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind parameters) | Should -BeFalse
    }

    It 'writes the plan and the parameters of the twin and returns a complete result, after one read of the group that is not there' {
        $root = New-BuilderRoot
        $door = Install-GroupDoor -State absent
        $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption)
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.stage | Should -BeExactly 'deploy'
        $result.module.id | Should -BeExactly 'twin-builder'
        $result.module.class | Should -BeExactly 'twin-builder'
        $result.module.maturity | Should -BeExactly 'ga'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.unit | Should -BeExactly 'kind'
        $result.coverage.scope.total | Should -Be 8
        $result.coverage.scope.inspected | Should -Be 8
        $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/twin-builder.plan.json'
        @($result.findings) | Should -HaveCount 0
        $planPath = Get-BuilderFile -Root $root -Kind plan
        (Test-TwinPlan -Path $planPath).Valid | Should -BeTrue
        $plan = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($planPath)) -Depth 30
        $plan.runId | Should -BeExactly 'run-1'
        $plan.group.name | Should -BeExactly 'rg-forge-dt-16c-run-1'
        $plan.group.mode | Should -BeExactly 'create'
        $plan.group.region | Should -BeExactly 'westeurope'
        $plan.flavor | Should -BeExactly 'handwritten'
        (@($plan.compute.shells | ForEach-Object { $_.osFamily }) -join ',') | Should -BeExactly 'linux,windows'
        $parameters = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind parameters))) -Depth 30
        $parameters.parameters.location.value | Should -BeExactly 'westeurope'
        $parameters.parameters.groupName.value | Should -BeExactly 'rg-forge-dt-16c-run-1'
        $parameters.parameters.groupMode.value | Should -BeExactly 'create'
        $parameters.parameters.adminSshPublicKey.value | Should -BeExactly $script:SshKey
        $parameters.parameters.adminCredentialName.value | Should -BeExactly 'twin-admin'
        $door.Calls.Count | Should -Be 1
        $door.Calls[0] | Should -BeExactly "/subscriptions/$($script:EntrySub)/resourcegroups/rg-forge-dt-16c-run-1?api-version=2021-04-01"
    }

    It 'writes both files as UTF-8 without a byte order mark and with exactly one line feed at the end' {
        $root = New-BuilderRoot
        [void](Install-GroupDoor)
        [void](Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption))
        foreach ($kind in @('plan', 'parameters')) {
            $bytes = [System.IO.File]::ReadAllBytes((Get-BuilderFile -Root $root -Kind $kind))
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            $bytes[$bytes.Length - 1] | Should -Be 10
            $bytes[$bytes.Length - 2] | Should -Not -Be 10
            $bytes[$bytes.Length - 2] | Should -Not -Be 13
        }
    }

    It 'takes the one clock reading for every expiry, and the lifetime of the run for every ttl' {
        $root = New-BuilderRoot
        [void](Install-GroupDoor)
        $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root -Override @{ Extension = [pscustomobject]@{ TtlMinutes = 90 } }) -Option (New-TestOption)
        $plan = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind plan))) -Depth 30
        $started = [datetime]::Parse($result.startedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $expiry = @($plan.tags.'forge-expires-utc') + @($plan.compute.shells | ForEach-Object { $_.tags.'forge-expires-utc' })
        $expiry | Should -HaveCount 3
        @($expiry | ForEach-Object { ([datetime]$_).ToUniversalTime().ToString('o') } | Select-Object -Unique) | Should -HaveCount 1
        [math]::Abs((([datetime]$expiry[0]).ToUniversalTime() - $started.AddMinutes(90)).TotalSeconds) | Should -BeLessThan 2
        $plan.tags.'forge-ttl-minutes' | Should -BeExactly '90'
        @($plan.compute.shells | ForEach-Object { $_.tags.'forge-ttl-minutes' } | Select-Object -Unique) | Should -Be '90'
    }

    It 'writes the SSH public key to the parameters file and to no other place: not to a result, a row, a stream or the plan' {
        $root = New-BuilderRoot
        [void](Install-GroupDoor)
        $context = New-BuilderContext -Artifacts $root
        $table = [hashtable](New-TestOption)
        $output = @(& $script:BuilderEntry -Context $context -Options $table -Verbose 3>&1 4>&1 5>&1 6>&1)
        $rows = @(& $script:BuilderEntry -Context $context -Options $table -Preflight -Verbose 3>&1 4>&1 5>&1 6>&1)
        $isRecord = { param($each) $each -is [System.Management.Automation.InformationalRecord] -or $each -is [System.Management.Automation.InformationRecord] }
        $seen = @(@($output) + @($rows) | ForEach-Object { if (& $isRecord $_) { $_.ToString() } else { ConvertTo-Json -InputObject $_ -Depth 12 } }) -join "`n"
        $seen.Contains('FakeKeyForTestsOnly') | Should -BeFalse
        [System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind plan)).Contains('FakeKeyForTestsOnly') | Should -BeFalse
        [System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind parameters)).Contains($script:KeyBlob) | Should -BeTrue
    }

    It 'never repeats a key that it refuses in the row of the pre-flight' {
        $root = New-BuilderRoot
        Set-KeyVariable -Value 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOo0FakeKey!bad'
        $rows = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption) -Preflight
        $rows[0].ok | Should -BeFalse
        (ConvertTo-Json -InputObject $rows -Depth 5).Contains('FakeKey') | Should -BeFalse
    }

    It 'reads the twin group once and decides: <Name>' -ForEach $script:BuilderGroupCase {
        $root = New-BuilderRoot
        $door = Install-GroupDoor -State $State -Tag $Tag -Resource $Resource
        $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption)
        $door.Calls.Count | Should -Be $Calls
        $result.coverage.state | Should -BeExactly $Expected
        if ($Expected -ceq 'complete') {
            (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind plan))) -Depth 30).group.mode | Should -BeExactly $Mode
            (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind parameters))) -Depth 30).parameters.groupMode.value | Should -BeExactly $Mode
        }
        else {
            $result.coverage.reason | Should -BeExactly 'twin-group-conflict'
            Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind plan) | Should -BeFalse
            Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind parameters) | Should -BeFalse
        }
    }

    It 'refuses the name of the disposable source role after the read, which only the builder of a twin refuses, and adopts a name with an allowed prefix only for a group that exists' {
        $root = New-BuilderRoot
        $door = Install-GroupDoor -State absent
        $source = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root -Override @{ TwinRg = 'rg-forge-dt-16c-src-run-1' }) -Option (New-TestOption)
        $source.coverage.reason | Should -BeExactly 'twin-group-conflict'
        $door.Calls.Count | Should -Be 1
        $absent = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root -Override @{ TwinRg = 'rg-forge-dt-run-1' }) -Option (New-TestOption)
        $absent.coverage.reason | Should -BeExactly 'twin-group-conflict'
        [void](Install-GroupDoor -State exists -Tag @{ drillId = 'run-1' })
        $adopted = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root -Override @{ TwinRg = 'rg-forge-dt-run-1' }) -Option (New-TestOption)
        $adopted.coverage.state | Should -BeExactly 'complete'
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind plan))) -Depth 30).group.name | Should -BeExactly 'rg-forge-dt-run-1'
    }

    It 'is unavailable(customer-config) before any read when the run has no subscription that is a GUID: <Name>' -ForEach @(
        @{ Name = 'an empty subscription'; Value = '' }
        @{ Name = 'text that is not a GUID'; Value = 'not-a-guid' }
        @{ Name = 'a GUID with a trailing line feed'; Value = "00000000-0000-0000-0000-000000000000`n" }
    ) {
        $root = New-BuilderRoot
        $door = Install-GroupDoor
        $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root -Override @{ SubscriptionId = $Value }) -Option (New-TestOption)
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $door.Calls.Count | Should -Be 0
    }

    It 'treats a failure of the read of the group as a group that cannot be read (twin-group-conflict), and lets a passed deadline reach the orchestrator' {
        $root = New-BuilderRoot
        Mock Invoke-ScanAzRest -ModuleName TwinStack -MockWith { throw [System.InvalidOperationException]::new('a plain failure') }
        $plain = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption)
        $plain.coverage.state | Should -BeExactly 'unavailable'
        $plain.coverage.reason | Should -BeExactly 'twin-group-conflict'
        Mock Invoke-ScanAzRest -ModuleName TwinStack -MockWith { throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
        { Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption) } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
        Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind plan) | Should -BeFalse
    }

    It 'answers the pre-flight with the row engine-error, and does not throw, for a failure that it did not expect; the run lets that failure through' {
        $root = New-BuilderRoot
        Mock Test-SourceTopology -MockWith { throw [System.InvalidOperationException]::new('unexpected') }
        $context = New-BuilderContext -Artifacts $root
        $rows = Invoke-BuilderEntry -Context $context -Option (New-TestOption) -Preflight
        $rows | Should -HaveCount 1
        $rows[0].id | Should -BeExactly 'engine-error'
        $rows[0].ok | Should -BeFalse
        $rows[0].kind | Should -BeExactly 'tool'
        $rows[0].message | Should -BeExactly 'InvalidOperationException'
        { Invoke-BuilderEntry -Context $context -Option (New-TestOption) } | Should -Throw -ExceptionType ([System.InvalidOperationException])
    }

    It 'writes both files and returns a partial result when the plan is partial: <Name>' -ForEach $script:BuilderPartial {
        $topology = Get-TopologyTable
        & $Setup $topology
        $root = New-BuilderRoot -Topology $topology
        [void](Install-GroupDoor)
        $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption)
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly $Reason
        $result.coverage.scope.total | Should -Be 8
        $result.coverage.scope.inspected | Should -Be $Inspected
        $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/twin-builder.plan.json'
        (Test-TwinPlan -Path (Get-BuilderFile -Root $root -Kind plan)).Valid | Should -BeTrue
        Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind parameters) | Should -BeTrue
    }

    It 'builds only what the source has: <Name>' -ForEach $script:BuilderFamilyCase {
        $topology = Get-TopologyTable
        & $Setup $topology
        $root = New-BuilderRoot -Topology $topology
        $option = New-TestOption
        if (-not $Pair) { $option.Remove('adminCredentialVaultId'); $option.Remove('adminCredentialName') }
        Set-KeyVariable -Value $(if ($Key) { $script:SshKey } else { '' })
        [void](Install-GroupDoor)
        $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option $option
        $result.coverage.state | Should -BeExactly 'complete'
        $plan = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind plan))) -Depth 30
        (@($plan.compute.shells | ForEach-Object { $_.osFamily }) -join ',') | Should -BeExactly $Families
        $names = @((ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $root -Kind parameters))) -Depth 30).parameters.PSObject.Properties.Name)
        ($names -contains 'adminSshPublicKey') | Should -Be ($Families -ceq 'linux')
        ($names -contains 'adminCredentialVaultId') | Should -Be ($Families -ceq 'windows')
    }

    It 'removes the plan and the parameters of an earlier run before it decides, and leaves every other file: a refusal leaves none behind, a success replaces them' {
        $root = New-BuilderRoot
        [void](Install-GroupDoor)
        $folder = Join-Path $root 'stage-modules' 'deploy'
        $other = Join-Path $folder 'other.txt'
        [System.IO.File]::WriteAllText($other, 'keep me')
        [System.IO.File]::WriteAllText((Get-BuilderFile -Root $root -Kind plan), 'stale plan')
        [System.IO.File]::WriteAllText((Get-BuilderFile -Root $root -Kind parameters), 'stale parameters')
        $refused = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option ([hashtable](New-TestOption -Mutate { param($m1) $m1.Remove('tags') }))
        $refused.coverage.state | Should -BeExactly 'unavailable'
        Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind plan) | Should -BeFalse
        Test-Path -LiteralPath (Get-BuilderFile -Root $root -Kind parameters) | Should -BeFalse
        [System.IO.File]::ReadAllText($other) | Should -BeExactly 'keep me'
        Test-Path -LiteralPath (Join-Path $folder 'topology-reader.topology.json') | Should -BeTrue
        [System.IO.File]::WriteAllText((Get-BuilderFile -Root $root -Kind plan), 'stale plan')
        $done = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption)
        $done.coverage.state | Should -BeExactly 'complete'
        (Test-TwinPlan -Path (Get-BuilderFile -Root $root -Kind plan)).Valid | Should -BeTrue
    }

    It 'sets the flavor from the profile of the stage: handwritten when no avm-blocks row is enabled, avm when one is, and the parameter networkFlavor only for avm' {
        $handwritten = New-BuilderRoot
        [void](Install-GroupDoor)
        [void](Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $handwritten) -Option (New-TestOption))
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $handwritten -Kind plan))) -Depth 30).flavor | Should -BeExactly 'handwritten'
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $handwritten -Kind parameters))) -Depth 30).parameters.PSObject.Properties.Name | Should -Not -Contain 'networkFlavor'
        Mock Get-TwinFlavor -MockWith { 'avm' }
        $avm = New-BuilderRoot
        $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $avm) -Option (New-TestOption)
        $result.coverage.state | Should -BeExactly 'complete'
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $avm -Kind plan))) -Depth 30).flavor | Should -BeExactly 'avm'
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-BuilderFile -Root $avm -Kind parameters))) -Depth 30).parameters.networkFlavor.value | Should -BeExactly 'avm'
        Should -Invoke Get-TwinFlavor -Times 1 -Exactly -ParameterFilter { $Context.RunId -ceq 'run-1' }
    }

    It 'writes artifacts that the plan reader of TwinStack reads and the stack plan accepts, in mode create and in mode adopt (the fit of the two modules)' {
        foreach ($case in @(@{ State = 'absent'; Mode = 'create' }, @{ State = 'exists'; Mode = 'adopt' })) {
            $root = New-BuilderRoot
            [void](Install-GroupDoor -State $case.State -Tag @{ drillId = 'run-1' })
            $result = Invoke-BuilderEntry -Context (New-BuilderContext -Artifacts $root) -Option (New-TestOption)
            $result.coverage.state | Should -BeExactly 'complete'
            $read = Read-TwinBuilderPlan -ArtifactsDir $root
            $read.GroupName | Should -BeExactly 'rg-forge-dt-16c-run-1'
            $read.GroupMode | Should -BeExactly $case.Mode
            $read.Region | Should -BeExactly 'westeurope'
            $read.ParametersFile | Should -BeExactly (Get-BuilderFile -Root $root -Kind parameters)
            $tag = ConvertTo-TwinRunTag -Tag $read.Tag
            (@($tag.Keys | Sort-Object -CaseSensitive) -join ',') | Should -BeExactly 'drillId,forge-drill-id,forge-expires-utc,forge-ttl-minutes'
            $stack = New-TwinStackPlan -RunId 'run-1' -GroupName $read.GroupName -GroupMode $read.GroupMode -Region $read.Region -TemplateFile (Join-Path $TestDrive 'twin' 'main.bicep') -ParametersFile $read.ParametersFile -Tag $tag
            $stack.StackName | Should -BeExactly 'stack-forge-twin-run-1'
            $stack.GroupMode | Should -BeExactly $case.Mode
            $stack.Arguments | Should -Contain ('@' + $read.ParametersFile)
            $stack.Arguments | Should -Contain 'forge-ttl-minutes=480'
        }
    }

    It 'agrees with its descriptor: the sizes, the defaults, the twelve tags, the prerequisites, the reasons, the role and the script' {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:BuilderDescriptorPath)) -Depth 30
        $descriptor.id | Should -BeExactly 'twin-builder'
        $descriptor.stage | Should -BeExactly 'deploy'
        $descriptor.class | Should -BeExactly 'twin-builder'
        $descriptor.implementation.script | Should -BeExactly 'twin-builder.ps1'
        (Split-Path -Leaf $script:BuilderEntry) | Should -BeExactly $descriptor.implementation.script
        $schema = $descriptor.options.schema
        $schema.additionalProperties | Should -BeFalse
        $approved = & $script:Module { , [string[]]@($script:ApprovedSizeSet | Sort-Object -CaseSensitive) }
        ((@($schema.properties.shellSize.enum) | Sort-Object -CaseSensitive) -join ',') | Should -BeExactly ($approved -join ',')
        $descriptor.options.defaults.shellSize | Should -BeExactly 'Standard_D4s_v5'
        $descriptor.options.defaults.shellsPerOsFamily | Should -Be 1
        $descriptor.options.defaults.securityType | Should -BeExactly 'trustedLaunch'
        @($descriptor.options.defaults.osFamilies) | Should -HaveCount 0
        @($descriptor.options.defaults.addOns) | Should -HaveCount 0
        $descriptor.options.defaults.images.linux.hyperVGeneration | Should -BeExactly 'V2'
        $descriptor.options.defaults.images.windows.hyperVGeneration | Should -BeExactly 'V2'
        $schema.properties.tags.additionalProperties | Should -BeFalse
        $tagKey = & $script:Module { , [string[]]@($script:TagKey) }
        (@($schema.properties.tags.required) -join ',') | Should -BeExactly ($tagKey -join ',')
        (@($schema.properties.tags.properties.PSObject.Properties.Name) -join ',') | Should -BeExactly ($tagKey -join ',')
        $schema.PSObject.Properties.Name | Should -Not -Contain 'required'
        $patterns = @(Get-SchemaPattern -Node $schema)
        $patterns.Count | Should -BeGreaterThan 10
        foreach ($pattern in $patterns) {
            $pattern.EndsWith('(?![\s\S])', [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the pattern $pattern ends the text with a lookahead, as the schema engine of the stage modules reads it"
            $pattern.Contains('\z') | Should -BeFalse
        }
        (@($descriptor.prerequisites | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'customer-config,region,key-access'
        (@($descriptor.prerequisites | ForEach-Object { $_.kind }) -join ',') | Should -BeExactly 'customer-config,region,rbac'
        (@($descriptor.reasons) -join ',') | Should -BeExactly 'topology-unsupported,twin-group-conflict,max-items'
        @($descriptor.identityRoles) | Should -HaveCount 1
        $descriptor.identityRoles[0].kind | Should -BeExactly 'custom'
        $descriptor.identityRoles[0].name | Should -BeExactly 'Forge Twin Vault Deployer'
        $descriptor.identityRoles[0].scope | Should -BeExactly 'key'
        (@($descriptor.identityRoles[0].actions) -join ',') | Should -BeExactly 'Microsoft.KeyVault/vaults/deploy/action'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.billing.model | Should -BeExactly 'none'
        @($descriptor.egress) | Should -HaveCount 0
        $descriptor.defaults.byCellType.PSObject.Properties.Value | ForEach-Object { $_.enabled | Should -BeFalse }
        (@($descriptor.docs) -join ',') | Should -BeExactly 'S01,S05,S06'
    }

    It 'uses the options of the descriptor, with the twelve tags and the credential pair, as a valid set that the library and the schema accept' {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:BuilderDescriptorPath)) -Depth 30 -AsHashtable
        $option = $descriptor.options.defaults
        Test-DescriptorOption -Option $option | Should -BeTrue
        (Test-TwinBuilderOption -Options $option).Reason | Should -BeExactly 'customer-config'
        (Test-TwinBuilderOption -Options $option).Detail | Should -BeExactly 'tags-option'
        $option['tags'] = New-TestTag
        $option['adminCredentialVaultId'] = $script:VaultId
        $option['adminCredentialName'] = 'twin-admin'
        Test-DescriptorOption -Option $option | Should -BeTrue
        (Test-TwinBuilderOption -Options $option).Valid | Should -BeTrue
    }

    It 'judges every option of the library cases as the descriptor schema does, except what only the library needs: required options that the schema leaves to the defaults' -ForEach @(@{ Refusal = $script:OptionRefusal; Accepted = $script:OptionAccepted; Tag = $script:TagRefusal }) {
        # The library requires shellSize, shellsPerOsFamily, securityType, images and tags to be present (the orchestrator merges the defaults of the descriptor first), so a case that only removes one of them is not
        # a case for the schema, where they are optional.
        $onlyRemoval = @('no size', 'no shellsPerOsFamily', 'no securityType', 'no images', 'no tags')
        $disagree = [System.Collections.Generic.List[string]]::new()
        foreach ($case in @($Refusal) + @($Tag)) {
            if ($onlyRemoval -ccontains $case.Name) { continue }
            if (Test-DescriptorOption -Option (New-TestOption -Mutate $case.Mutate)) { $disagree.Add("accepted by the schema, refused by the library: $($case.Name)") }
        }
        foreach ($case in @($Accepted)) {
            if (-not (Test-DescriptorOption -Option (New-TestOption -Mutate $case.Mutate))) { $disagree.Add("refused by the schema, accepted by the library: $($case.Name)") }
        }
        $disagree | Should -HaveCount 0
        (Test-DescriptorOption -Option (New-TestOption)) | Should -BeTrue
    }

    It 'returns only reasons that the descriptor declares or that are canonical: every id of a refusal above is a prerequisite or a declared reason, and so are the two reasons of a partial result' -ForEach @(@{ Ids = @($script:BuilderRefusal | ForEach-Object { $_.Id } | Select-Object -Unique) }) {
        $descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:BuilderDescriptorPath)) -Depth 30
        $declared = @(@($descriptor.prerequisites | ForEach-Object { $_.id }) + @($descriptor.reasons))
        $Ids | Should -Not -BeNullOrEmpty
        foreach ($each in $Ids) { $declared | Should -Contain $each }
        foreach ($each in @('max-items', 'topology-unsupported', 'twin-group-conflict')) { $declared | Should -Contain $each }
        $declared | Should -Not -Contain 'engine-error'
    }

    It 'starts no process, makes no REST call and no Resource Graph call, and writes nothing to the host, in the entrypoint' {
        $tree = ConvertTo-ScanTree -Text ([System.IO.File]::ReadAllText($script:BuilderEntry))
        @(Find-ForbiddenLibraryCall -Tree $tree) | Should -HaveCount 0
        @(Find-CommandCall -Tree $tree -NamePattern '^(?i:Write-Host|Invoke-ScanAzRest|Invoke-ScanAzGraph|Get-TwinEffectivePermission|New-TwinStack)$') | Should -HaveCount 0
        $reads = @(Find-CommandCall -Tree $tree -NamePattern '^(?i:Get-TwinGroupState)$')
        $reads | Should -HaveCount 1
    }
}

# (end of part 6)
