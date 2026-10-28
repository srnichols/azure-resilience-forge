# Content policy

This repository is public, and anyone can read its entire commit history. Treat every commit as published.

## Never commit

| Category | Examples |
|---|---|
| Credentials and keys | Passwords, connection strings, storage account keys, SAS tokens, private keys, certificates |
| Environment identifiers | Subscription IDs, tenant IDs, resource IDs from real environments, private hostnames |
| Contributor contact details | Corporate email addresses and aliases |
| Customer and partner information | Customer names, partner-confidential material, commercial terms |
| Internal planning material | Strategy documents, business cases, funding requests, briefings |
| Unscannable documents | `.docx`, `.pptx`, `.xlsx`, and `.pdf` files |

Use placeholders instead:

- `00000000-0000-0000-0000-000000000000` for subscription, tenant, and object IDs
- `contoso.com`, `fabrikam.com`, or `example.com` for domains and email addresses
- Parameters for anything environment-specific

## How the content gate works

[`scripts/Test-ContentGate.ps1`](../scripts/Test-ContentGate.ps1) scans every tracked file and every new file that git doesn't ignore. It reports a finding for:

1. **Generic rules** in [`.content-gate/patterns.txt`](../.content-gate/patterns.txt), which are safe to commit. They catch corporate email addresses, private hostnames, internal package feed URLs, internal program names and document markings, real-looking subscription and tenant IDs, and common credential formats.
2. **Private literals**, which are exact strings that must never appear, such as real subscription IDs, aliases, or third-party product names. They're kept outside the repository and fully redacted in output:
   - In CI: the `CONTENT_GATE_DENYLIST` repository secret, one literal per line
   - Locally: `.content-gate/local-denylist.txt`, which git ignores

   Literals match whole words, so a short alias doesn't match inside a longer word. Prefix a literal with `~` to match it anywhere, including inside identifiers such as `NameBackupStatus_CL`.
3. **Blocked formats**: Office documents and PDFs are rejected because their contents can't be inspected.

Text payloads in base64 data URIs, such as icons embedded in SVG diagrams, are decoded and checked with the same rules. Those findings are reported with an `(embedded)` suffix on the rule name.

Other matches are partially masked in the output so that logs don't re-expose them.

The **Content Gate** workflow runs the gate, its tests, and a [gitleaks](https://github.com/gitleaks/gitleaks) secret scan of the full history on every push and pull request.

## Allow-list

[`.content-gate/allowlist.txt`](../.content-gate/allowlist.txt) permits specific matches. Every entry needs a comment that explains why it's safe.

An entry that starts with `token:` describes a longer token, such as a framework API name, that contains a private literal as a substring. A match is permitted only when it sits entirely inside a token that the expression matches, so the literal on its own is still reported.

## If something sensitive gets committed

Deleting it in a new commit isn't enough, because it stays in history, and anyone may already have cloned or forked it.

1. Stop, and tell a maintainer. Report a vulnerability or an exposed credential privately, as described in [SECURITY.md](../SECURITY.md).
2. Rotate any exposed credential immediately, and treat it as compromised: removing it from history doesn't remove the copies that others hold.
3. A maintainer removes it from history and asks GitHub Support to clear the cached views and pull request references that still show it. Existing clones and forks can't be cleaned.
