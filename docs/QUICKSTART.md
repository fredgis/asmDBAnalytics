# Sync a database to a lakehouse

Start in a Fabric workspace where **asmDB Sync Hub** is available. If you do not see the item, follow [Installation](INSTALLATION.md). You also need a premium asmDB database you can reach in asmDB Cloud and an existing lakehouse in the workspace. The screenshots come from a reference tenant. Database and lakehouse names are examples.

## Open the editor

Choose **New item > asmDB Sync Hub**, give it a name and open it. Accept the Fabric sign-in prompt if one appears. Opening the item creates nothing in the workspace and starts no Spark job.

The header shows **Connected at** once the editor reached its backend. The four counters read live sources, never a cached sample:

| Counter | Source |
| --- | --- |
| **Premium databases** | asmDB Cloud, through the backend, with your identity. Free and standard databases are not offered. |
| **Lakehouses** | Fabric, for the current workspace. |
| **Sync links** | This item's definition. |
| **Recent run health** | Successful runs over all runs that Fabric reports for the generated notebooks. |

A dash means the value is unknown, not zero. The message under each counter tells you whether the source is not configured, empty or failing. The editor opens in **Light**. **System** follows the Fabric theme and **Dark** forces the dark one.

## Create a sync link

1. In **Sync links**, choose a **Source Database** and a **Target Lakehouse**.
2. Optionally enter a **Target Table Prefix**. One asmDB database is one Delta table, so the table name is the prefix followed by the database name: `sales_` and `orders_db` give `sales_orders_db`.
3. Leave **Decoder** on **None** unless the `content` field holds encoded data. **Fetch CDC sample** loads real content from the database, and **Decoded preview** shows the result in your browser. The counter reads against the engine's 176-byte field, of which 175 bytes are usable.
4. Select **Preview CDC** to read one bounded page of the change log. Superseded rows are marked, and a **Table replaced** row means a `TRUNCATE`, `RESTORE` or `BENCH` happened there.
5. Select **Create link**.

![Sync links with the link form, content decoding, the lineage and a ready CDC preview](images/sync-links.png)

The editor saves the link in the item definition, then asks the backend to create a notebook named `asmDB Sync - <database> to <lakehouse>`. When it succeeds, the editor switches to **Notebooks**. If the notebook cannot be created, the link stays saved with the error, and the link reads **Warning**.

The decoder is an assertion about data the workload did not write. The notebook always keeps the original text in `content_raw` and never drops a row that fails to decode. Changing the decoder of an existing table requires a reseed, because earlier rows were decoded the old way.

**Current lineage** draws each link from its database to its lakehouse. Select an edge or a node to open **Sync link details**, with the reason for its state, the decoder and prefix, and **Delete link**. These edges belong to the workload. Fabric's own lineage view does not show them.

## Run the notebook

In **Notebooks**, select a notebook:

- **Open in Fabric** opens the generated notebook in a new tab. This is the code that runs. Read it, or let a data engineer review it before the first run.
- **Run now** submits one job. Fabric answers *202 Accepted* and the editor reads the run list back.
- **PySpark preview** outlines what the notebook does for this link: source, target, prefix and decoder.
- **Recent runs** shows the last five jobs Fabric reports, including runs started by a schedule or from the Fabric portal.

The first run creates the table from the change log, then writes the watermark. Later runs only read the frames after it. If retention has already trimmed the start of the log, the first run fails and says so: the notebook never builds a table from a partial log.

![Notebooks with three generated notebooks, a daily schedule and recent runs](images/notebooks.png)

### Schedule it

Choose a **Cadence**: **By the minute**, **Hourly**, **Daily**, **Weekly** or **Monthly**. Set the time, start, end and **Time zone**, then select **Save schedule**. **Disable** keeps the schedule but stops future runs. Neither action starts a run now.

The time zone is a Windows identifier such as `Romance Standard Time` or `UTC`, because the Fabric scheduler requires one. The editor fills it from your browser when it can.

> [!IMPORTANT]
> A native notebook schedule runs as the user who created or last updated it. When that person's access changes, the sync stops with a Key Vault error that names nobody. For unattended production syncs, [schedule a pipeline with workspace identity](INSTALLATION.md#schedule-for-production) instead.

## Check what actually ran

**Monitoring** reads job history from Fabric for every generated notebook. **Recent sync activity** lists the latest runs of each notebook with their start time and Fabric status. **Coverage and readiness** lists every link with its state and the sentence that justifies it.

| State | When |
| --- | --- |
| **Warning** | The notebook could not be created, or its most recent run failed. The reason is Fabric's own `failureReason`. |
| **Active** | A run is in progress, a schedule is enabled, or the most recent run succeeded. |
| **Planned** | The link is saved but nothing runs its notebook yet. |

Warning wins over Active: a scheduled link whose last run failed is a Warning, because a schedule is not proof that the sync works. A **Planned** link is the most common silent failure. Run it once or schedule it.

![Monitoring in the dark theme with three successful runs and two links](images/monitoring-dark.png)

If Fabric refuses part of the history, the panel names the notebook it could not read rather than showing an empty list. Select **Refresh** after a scheduled run.

## Query the Delta table

The table lives in the target lakehouse. Deleted rows stay as tombstones:

```sql
SELECT id, value, tag, content_raw, created, updated
FROM sales_orders_db
WHERE _deleted = false;
```

The watermark is the last change-log sequence applied to the table. It is a table property, written right after each merge, so it can never run ahead of the data:

```sql
SHOW TBLPROPERTIES sales_orders_db ('asmdb.cdc.watermark');
```

See [the Delta table](ARCHITECTURE.md#the-delta-table) for every column, including `_commit_seq`, `_deleted`, `_decode_error` and `_synced_at`.

## Delete a link

Open **Sync link details** and select **Delete link**, then confirm. The editor deletes the generated notebook first, then removes the link and its lineage edge. If the notebook cannot be deleted, the link is still removed and the message says that the notebook remains in the workspace.

Deleting a link never drops the Delta table or the data in it. Deleting the Sync Hub item removes its links and lineage, not the notebooks, schedules or tables.
