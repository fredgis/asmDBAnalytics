![asmDB Analytical Capabilities for Microsoft Fabric: from an asmDB change log to a Delta table in your lakehouse](docs/images/banner.png)

# asmDB Analytical Capabilities for Microsoft Fabric

[asmDB](https://github.com/fredgis/asmDB) is a transactional engine written in x86-64 assembly: one fixed 256-byte record, one table per database, no joins and no aggregation. This Fabric workload is its analytical side. It turns a premium asmDB database into a Delta table in your lakehouse and keeps it current from the change log the engine already writes.

**Fabric Spark writes the Delta tables, not the workload.** Each sync link generates a PySpark notebook in your workspace. Fabric runs it on your capacity, and your data engineers can read every line of it, change it or replace it.

[Sync a database](docs/QUICKSTART.md) · [Install the workload](docs/INSTALLATION.md) · [Architecture](docs/ARCHITECTURE.md) · [Workload reference](docs/WORKLOAD.md)

## Architecture

```mermaid
flowchart LR
  subgraph publisher["asmDB Cloud · publisher"]
    db[("Premium database<br/>.cdc change log")] -. Read only .-> gateway["CDC gateway"]
    gateway -->|Frames| backend["Workload backend"]
    vault["Azure Key Vault<br/>Gateway token"]
  end

  subgraph customer["Customer · Fabric workspace"]
    hub["asmDB Sync Hub<br/>Editor in Fabric"]
    notebook["PySpark notebook"]
    lake[("Lakehouse<br/>Delta table")]
  end

  hub -->|Generate, run| notebook
  backend -->|/api/sync| notebook
  vault -. Token .-> notebook
  notebook -->|MERGE| lake

  classDef azure fill:#EAF4FF,stroke:#0078D4,color:#12395B
  classDef data fill:#DDF4EC,stroke:#11806A,color:#084C41
  class gateway,backend,vault azure
  class notebook,lake data
  style db fill:#0B1324,stroke:#22D3EE,color:#FFFFFF
  style hub fill:#006C61,stroke:#004C44,color:#FFFFFF
  style publisher fill:transparent,stroke:#0078D4,stroke-width:2px,stroke-dasharray:6 4
  style customer fill:transparent,stroke:#109383,stroke-width:2px,stroke-dasharray:6 4
```

The CDC gateway reads each database's change log from a read-only mount and stores nothing. The notebook reads the gateway token through a managed private endpoint, applies the changes with `MERGE`, and only then writes its watermark into the Delta table's own properties. The publisher also hosts the editor files on Azure Static Web Apps, and Fabric loads them into the Sync Hub item. [How a run works](docs/ARCHITECTURE.md#one-run)

## In the Workload Hub

A Fabric administrator uploads the package and activates it for the tenant. Everyone else meets the workload in the Workload Hub, with the **asmDB Sync Hub** item type, the publisher links, a Get started card and an **At a glance** carousel.

![The workload's page in the Fabric Workload Hub: the banner and title, the asmDB Sync Hub item type, publisher support links, a Get started card and the At a glance carousel](docs/images/workload-hub.png)

This capture shows package 1.0.1, published from the asmDB repository. Package 1.1.0 from this repository replaces the banner, the Get started card and the carousel. [Install the workload](docs/INSTALLATION.md)

## From a database to a Delta table

In a Fabric workspace, choose **New item > asmDB Sync Hub**. The editor lists the premium asmDB databases you can reach and the lakehouses in the workspace. The screenshots come from a reference tenant with example databases.

### 1. Create a sync link

Choose a **source database** and a **target lakehouse**. One database becomes one Delta table, named after the database with an optional prefix. Leave **Decoder** on **None** unless the `content` field holds JSON, CSV, hex, Base64 or MessagePack. **Preview CDC** reads one bounded page of the change log so you can check the data before you commit to it.

**Create link** saves the link in the item and generates its notebook. The lineage shows which database feeds which lakehouse.

![Sync links: two premium databases, five lakehouses, three links, the link form with content decoding, the lineage and a ready CDC preview](docs/images/sync-links.png)

### 2. Read the notebook, then run or schedule it

**Notebooks** lists every generated notebook. Select **Open in Fabric** to read the code, **Run now** to start a sync, or set a schedule. The schedule is a native Fabric schedule on that notebook. It runs as the person who saved it, so use a [pipeline with workspace identity](docs/INSTALLATION.md#schedule-for-production) for unattended production syncs.

![Notebooks: three generated notebooks, the selected smilesdb to SlimeAnalytics notebook with Run now, a daily schedule and a PySpark outline](docs/images/notebooks.png)

### 3. Check what actually ran

A link is **Active**, **Planned** or **Warning** according to its notebook's job history in Fabric, not the moment it was created. A **Warning** quotes Fabric's own failure reason. **Monitoring** counts the runs read from Fabric and lists every link with the sentence that justifies its state.

![Monitoring in the dark theme: three successful runs read from Fabric, recent sync activity and two links, one active and one planned](docs/images/monitoring-dark.png)

## How the sync stays correct

| Situation | What the notebook does |
| --- | --- |
| Retention trimmed the frames it needs (`cdc_gap`) | Rebuilds from the log only if it still starts at sequence 0. Otherwise it fails and says why. It never reloads a partial tail and calls it complete. |
| `TRUNCATE`, `RESTORE` or `BENCH` replaced the table | Seeds the table from a snapshot pinned to a change-log sequence, then resumes from that sequence. |
| A run crashed between the data and the watermark | Replays the same batch. `MERGE` on `id` with full row images makes the replay harmless. |
| A row was deleted | Keeps it with `_deleted = true`, so history and time travel survive. |
| The content does not decode | Keeps the row, its `content_raw` and the reason in `_decode_error`. |

## Guides

| Task | Where to start |
| --- | --- |
| Sync a first database | [Quickstart](docs/QUICKSTART.md) · [Delta columns](docs/ARCHITECTURE.md#the-delta-table) · [Link states](docs/QUICKSTART.md#check-what-actually-ran) |
| Install or upgrade a tenant | [Before you start](docs/INSTALLATION.md#before-you-start) · [Deployment order](docs/INSTALLATION.md#the-order-matters) · [Upgrade](docs/INSTALLATION.md#upgrade) |
| Understand the system | [How Fabric hosts the workload](docs/WORKLOAD.md) · [CDC gateway and notebook](docs/ARCHITECTURE.md) · [Design record](docs/DESIGN.md) |
| Investigate a problem | [Troubleshooting](docs/INSTALLATION.md#troubleshooting) · [Gateway errors](docs/ARCHITECTURE.md#error-vocabulary) |
| Work on the project | [Run locally and contribute](CONTRIBUTING.md) · [Report an issue](https://github.com/fredgis/asmDBAnalytics/issues/new) · [MIT license](LICENSE) |

The screenshots show the deployed editor in a reference Fabric tenant. A workspace name and a database ID are masked. The CDC format, the engine and asmDB Cloud live in the [asmDB repository](https://github.com/fredgis/asmDB). [Scope](docs/WORKLOAD.md#scope) · [MIT license](LICENSE)
