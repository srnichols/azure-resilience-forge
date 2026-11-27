---
title: Try Forge in 10 minutes
description: Run the Forge operations portal on your own machine with built-in sample data. No Azure subscription needed.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

:::note[Sample data]
Forge is in development, and a real backup restore hasn't been validated end to end. This guide runs the portal and a simulated drill on your own machine.
:::

In about 10 minutes you'll start the Forge operations portal on your own machine, look around, run a simulated drill, and read the result. Then you'll switch to a ransomware scenario and open a clean-room session.

You don't need an Azure subscription, and nothing is created in Azure. The portal runs on sample data, so the scores and times you see are simulated. [What's simulated](#whats-simulated) says exactly what.

:::danger[Keep demo mode private]
This guide runs the control plane in demo mode. Demo mode skips sign-in and treats every visitor as a demo operator with the `platform.admin` role. Run it only on your own machine or a private network, never on a public endpoint.
:::

## What you need

- The [.NET 10 SDK](https://dotnet.microsoft.com/download/dotnet/10.0), version 10.0.400 or later. The repository's `global.json` asks for it.
- Git, and access to the repository. Forge is in a private preview, so `git clone` works only for people who have been invited. If it's refused, ask whoever shared Forge with you.
- PowerShell 7 for step 4. Any MCP client, such as GitHub Copilot, works instead.

## 1. Start the portal

```shell
git clone https://github.com/srnichols/azure-resilience-forge.git
cd azure-resilience-forge/src/control-plane
dotnet run --project src/Forge.ControlPlane
```

The first run builds the project, so it takes a minute or two. When you see `Now listening on: http://localhost:5000`, open `http://localhost:5000` in your browser.

`dotnet run` uses the project's launch profile. The profile sets the Development environment, which turns on demo mode, and it listens on `http://localhost:5000` and `https://localhost:5001`. If you want the HTTPS address without a certificate warning, run `dotnet dev-certs https --trust` once and restart your browser.

## 2. Look around the dashboard

![The Forge operations portal dashboard with three numbered areas: summary counts, a health chart, and recent alerts](../../../../assets/screenshots/portal-tour-1-dashboard.png)

_Figure: The dashboard in the default scenario, with sample data._

1. **Summary counts.** How many customers and Forge Cells there are, by type. A customer is an organization or business unit whose workloads Forge protects, so the sample fleet looks like one team looking after three of them. A Forge Cell is a sealed, temporary environment where a restore is tested.
2. **Health chart.** How many cells are healthy, degraded, or in another state.
3. **Recent alerts.** What needs attention. In this scenario, one cell is degraded.

The header shows the **Demo** badge and a **Scenario** picker. Everything you see comes from that scenario. Switching it replaces the sample data.

## 3. Open a Forge Cell

In the left menu, open **Twins & CELLs** and then **CELLs**. Select `cell-con-eus-01`. The portal still uses the older name "CELL" for what the documentation calls a Forge Cell.

![The details of one Forge Cell, with numbered areas for its type and status, its pairing with a second cell, and its health scores](../../../../assets/screenshots/portal-tour-2-cell.png)

_Figure: The details of a Forge Cell, with sample data._

1. **Type and status.** This is a Recovery Twin that is persistent and active. A *twin* is a Forge Cell doing one job. This one is set up to restore a workload.
2. **Pairing.** A persistent cell can be paired with a second cell in another region. Here the mode is `active-passive`.
3. **Health scores.** An overall score and four parts: infrastructure, plug-in, network, and data.

## 4. Run a drill

First open **Pipeline** in the left menu and leave that tab open. The page shows events that happen while it's open.

Then open a second terminal. The control plane has a drill workflow named `workflow_dr_drill`, and you start it through the Model Context Protocol (MCP) endpoint. This PowerShell 7 snippet does that:

```powershell
$body = @{
    jsonrpc = '2.0'; id = 1; method = 'tools/call'
    params  = @{ name = 'workflow_dr_drill'; arguments = @{ cellId = 'cell-con-eus-01'; region = 'eastus2'; customerId = 'cust-contoso' } }
} | ConvertTo-Json -Depth 5

$response = Invoke-WebRequest -Uri 'http://localhost:5000/mcp' -Method Post -ContentType 'application/json' `
    -Headers @{ Accept = 'application/json, text/event-stream' } -Body $body

$data = ($response.Content -split "`n" | Where-Object { $_ -like 'data:*' }) -replace '^data:\s*', ''
($data | ConvertFrom-Json).result.content[0].text | ConvertFrom-Json | Select-Object workflowName, status, @{ n = 'score'; e = { $_.report.confidenceScore } }
```

You should see something like this. Your score will differ, because the demo generates it:

```text
workflowName      status    score
------------      ------    -----
workflow_dr_drill succeeded 97.10
```

If you use GitHub Copilot or another MCP client, point it at `http://localhost:5000/mcp` instead and ask it to run `workflow_dr_drill` with the same three values. [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/) explains how to connect a client.

## 5. Watch the pipeline

Go back to the **Pipeline** tab. It has updated by itself.

![The Recovery Pipeline page after a drill, with numbered areas for the five stations and the activity log](../../../../assets/screenshots/portal-tour-3-pipeline.png)

_Figure: The Pipeline page after a drill. Station progress is inferred from event names, so a station marked Complete didn't necessarily run._

1. **Stations.** The five jobs a plug-in can do in the pipeline: Ingest, Scan, Forensics, Validate, and Recover. Each one lights up as events arrive.
2. **Activity.** One line for each event the workflow reported, newest first.

## 6. Read the result

Open **Operations**. The drill is near the top of the list as a **DR Validation** operation that succeeded.

![The Operations page with the new drill, a succeeded DR Validation operation, outlined near the top of the list](../../../../assets/screenshots/portal-tour-4-operations.png)

_Figure: The drill in the Operations list. In the preview, the duration and score are simulated, and the row names the temporary Validation Twin, not the source cell._

Then open **DR Reports**. The source badge says **Demo data** because the local tour is still in demo mode.

![The DR Reports page with a confidence trend chart and a history table, with the new drill outlined in the history](../../../../assets/screenshots/portal-tour-5-dr-reports.png)

_Figure: The confidence trend and the history of drills, with sample data._

1. **Confidence trend.** The recovery confidence score of each drill over time. The new drill is the latest point.
2. **History.** For each drill: the score, the recovery time achieved, how many applications passed, and the status.

That's the cycle Forge is built around: restore, check, test, score, and keep the result. In a private deployment, an operator can opt in to recorded `BCDRValidationResult_CL` rows and the badge changes to **Workspace results**; without that configuration it says **Not configured**. The reader changes the source, not the evidence: the values still need to come from a measured restore. See [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/).

## 7. Try a ransomware scenario

In the header, select the **Scenario** picker and choose **Ransomware — active incident**. The dashboard now shows a failed cell. Open **Clean Room** in the left menu and select `rcv-r001`.

![The Clean Room Sessions page with three sessions in different states and the details of one session open, with numbered areas for the session list and the attestation status](../../../../assets/screenshots/portal-tour-6-cleanroom.png)

_Figure: Clean-room sessions in the ransomware scenario, with sample data._

1. **Sessions.** Each is one clean-room recovery, in a different state: active, attesting, or failed.
2. **Attestation.** The check that a restored copy is clean. This one is still pending.

A clean room is the real-incident version of a drill. A person confirms that the restored copy is clean, and only then does it go back to production. See [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/).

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

## What's simulated

Demo mode is for exploring the experience, not for producing evidence:

- Drill durations, recovery time and recovery point values, and confidence scores are generated, not measured.
- Infrastructure discovery shows sample resource groups instead of querying Azure.
- Nothing runs drills on a schedule. The `dr_schedule` tool records a request, and that's all it does today.
- No Azure resources are created, changed, or deleted.

## If something goes wrong

| What you see | What to do |
| --- | --- |
| `A compatible .NET SDK was not found` | Install the .NET 10 SDK, version 10.0.400 or later. |
| The app stops with `KeyVault:Uri ... is required in non-Development environments` | You ran it without the launch profile, so it started in the Production environment. Run it from `src/control-plane` with `dotnet run --project src/Forge.ControlPlane`, or set `ASPNETCORE_ENVIRONMENT=Development`. |
| The port is already in use | Pick another one: `dotnet run --project src/Forge.ControlPlane --urls http://localhost:5080`. |
| The browser warns about the certificate | Use `http://localhost:5000`, or run `dotnet dev-certs https --trust` once. |
| The Pipeline page stays empty after the drill | Open **Pipeline** before you run the drill. It shows events that happen while it's open. |

## Where to go next

- [What works today](/azure-resilience-forge/manual/foundations/what-works-today/) says what is real and what is simulated.
- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/) is a page-by-page guide.
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/) runs the PowerShell pipeline against a Forge Cell in a non-production subscription.
- [Quickstart](/azure-resilience-forge/manual/get-started/quickstart/) deploys an empty Forge Cell to Azure.
