---
title: Explore the portal with sample data
description: Run the Forge control plane locally with built-in sample scenarios to explore the operations portal without deploying anything to Azure.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

The Forge control plane includes sample data, so you can explore the operations portal on your own machine before you deploy anything to Azure. In Development mode, the control plane runs in demo mode: it keeps everything in memory, skips sign-in by treating every visitor as a demo operator, and loads one of several sample scenarios.

:::danger[Keep Development mode private]
Development mode gives every visitor full administrative access. Run it only on your own machine or a private network, never on a public endpoint.
:::

## Prerequisites

- [.NET 10 SDK](https://dotnet.microsoft.com/download/dotnet/10.0)
- A clone of the repository

## Run the control plane

1. Trust the .NET development certificate. You only need to do this once per machine.

   ```powershell
   dotnet dev-certs https --trust
   ```

2. Start the control plane in Development mode.

   ```powershell
   Set-Location src/control-plane
   dotnet run --project src/Forge.ControlPlane
   ```

3. Open `https://localhost:5001` in your browser.

`dotnet run` uses the project's launch profile. It sets the Development environment, which turns on demo mode, and it listens on `https://localhost:5001` and `http://localhost:5000`. If your browser warns about the certificate, run the first step again and restart the browser.

The MCP endpoint is `https://localhost:5001/mcp`, and GraphQL is at `https://localhost:5001/graphql`.

## Choose a scenario

| Scenario | ID | What it shows |
| --- | --- | --- |
| Default — mixed fleet | `default` | Three customers, paired persistent Recovery Twins, one degraded plug-in, and one active clean-room session |
| Ransomware — active incident | `ransomware` | An organization under active ransomware attack, with three clean-room sessions in progress |
| Greenfield — first customer | `greenfield` | A single customer being onboarded, with the first Forge Cell provisioning and no drill history yet |

To switch scenarios, use the **Scenario** picker in the portal header. To start in a specific scenario, set the `Forge__Scenario` environment variable before you run the control plane:

```powershell
$env:Forge__Scenario = 'ransomware'
dotnet run --project src/Forge.ControlPlane
```

Switching a scenario replaces all in-memory data for everyone using that instance. Data also resets when the control plane restarts.

## Take the tour

1. Start on the **Dashboard** to see Forge Cell counts, health, and alerts.
2. Open **CELLs** and select a row to see a Forge Cell's details.
3. Open **Pipeline**, then run a drill from an MCP client, as described in [Watch a drill in the portal](/azure-resilience-forge/manual/recovery/first-validation-drill/#watch-a-drill-in-the-portal).
4. Open **Operations** to find the drill you just ran, and **DR Reports** to see the confidence trend.
5. Switch to the **Ransomware — active incident** scenario and open **Clean Room** to follow recovery sessions.

For a page-by-page guide, see [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/).

## What's simulated

Development mode is for exploring the experience, not for producing evidence:

- Drill durations, recovery time and recovery point values, and confidence scores are generated, not measured.
- Infrastructure discovery shows sample resource groups instead of querying Azure.
- No Azure resources are created, changed, or deleted.

## Related

- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)
- [Quickstart](/azure-resilience-forge/manual/get-started/quickstart/)
