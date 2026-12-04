# Reader fixtures: the answers that the vault facts library parses

These five files are hand-written. They hold invented values and follow the shape of the answers that `Get-VaultFacts` reads: a Resource Graph answer
for the vaults (`vaults.json`), for their backup policies (`policies.json`) and for the protected items of a subscription (`items.json`), the list of
subscriptions (`subscriptions.json`) and an empty list of Resource Guard proxies (`proxies-empty.json`). Their shapes are observed-shape: they follow
what was seen once in a live answer, and no recording is published here; recorded answers are published only with the live validation.

The tests bind three placeholders before they parse a file: `<guid-1>` (the subscription id), `<name-1>` (the resource group) and `<name-2>` (the vault
name). The other tokens in angle brackets (`<name-3>`, `<guid-2>` and so on) stay as they are: they are names that no test looks up.

Built and tested offline, not yet validated live.
