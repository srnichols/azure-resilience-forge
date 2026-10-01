# Deploy

Deployment experiences ship with the MVP. This folder will contain:

| File | Purpose |
|---|---|
| `main.bicep` | Subscription-scope composition: control plane, networking, monitoring, and recovery-cell prerequisites |
| `createUiDefinition.json` | Azure portal wizard for the **Deploy to Azure** button |
| `azuredeploy.json` (release asset, not committed) | Compiled ARM template for the **Deploy to Azure** button |

See [docs/release-model.md](../docs/release-model.md) for how releases, upgrades, and usage telemetry work.
