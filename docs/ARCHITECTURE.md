# From a change log to a Delta table

asmDB writes one durable frame per committed transaction to `<db>.cdc`, next to the table file `<db>.dat`. Each frame carries the full 256-byte image of every row it touched. The workload never queries the database: a gateway reads that log from a read-only mount, and a notebook in the customer's workspace applies it to a Delta table.

```mermaid
flowchart LR
  share[("Azure Files<br/>.dat · .wal · .cdc")] -. Read only .-> gw[CDC gateway]
  gw -->|Private VNet| be[Workload backend]
  be -->|/api/sync| nb[PySpark notebook]
  vault[Key Vault] -->|Token| nb
  nb -->|MERGE, then watermark| delta[(Delta table)]
```

That is the data path. The editor never sees a row: it saves links in the item, asks the backend to create notebooks and calls Fabric to run and schedule them. [Who calls what](WORKLOAD.md#who-calls-what)

The [format of the change log](https://github.com/fredgis/asmDB/blob/main/docs/CDC.md) belongs to the engine. This repository holds the gateway, the backend, the editor, the notebook template and the Fabric package.

## Who owns what

The publisher operates asmDB Cloud, the CDC gateway, the workload backend, the static editor and the Key Vault that holds the gateway token. The customer's tenant owns the Fabric workspace, the Sync Hub items, the generated notebooks and the lakehouse. Its workspace identity reads the token through a managed private endpoint. Fabric Spark does the writing and the customer's capacity pays for it.

Rows pass through two components the publisher operates. The gateway reads the share read-only and stores nothing. It refuses to start if the operating system reports the mount as writable. The backend relays the gateway's pages to the notebooks without storing them, because Fabric Spark cannot reach the gateway directly. [Why](#reaching-the-gateway-from-spark)

| Component | Path | Responsibility |
| --- | --- | --- |
| CDC gateway | [`Workload/Gateway`](../Workload/Gateway) | Go service. Serves complete change frames and pinned snapshots as NDJSON from a read-only mount. |
| Workload backend | [`Workload/Backend`](../Workload/Backend) | Node.js token broker. Validates the Fabric token, calls asmDB Cloud and Fabric on behalf of the user, creates notebooks and relays `/api/sync` to the gateway. |
| Editor | [`Workload/Frontend`](../Workload/Frontend) | React and Fluent UI in the Fabric iframe. Saves links, runs and schedules notebooks through Fabric REST, and reads job history. |
| Notebook template | [`notebooks/sync_template.py`](../notebooks/sync_template.py) | PySpark sync. The backend embeds it and fills in the gateway URL, database, table, vault and decoder. |

## One run

Every branch below is reachable in production. Each refusal exists because the alternative is a lakehouse that quietly disagrees with the database. A `503` from the gateway is retried with exponential backoff before any of this.

```mermaid
flowchart TD
  start([Run starts]) --> wm[Read the watermark]
  wm --> fetch["GET /cdc?from=watermark<br/>from is exclusive"]
  fetch --> what{What came back?}
  what -->|Frames| more{More pages?}
  more -->|Yes| fetch
  more -->|No| collapse[One row per id,<br/>last write wins]
  collapse --> merge[MERGE INTO the table]
  merge --> write[Write the watermark<br/>after the data]
  what -->|RESET frame| cap{Under three<br/>reseeds?}
  cap -->|No| refuse2([Fail: replaced faster<br/>than it can follow])
  cap -->|Yes| snap[Stage a snapshot<br/>pinned to one sequence]
  snap --> seed[Replace the table,<br/>watermark = snapshot]
  seed --> fetch
  what -->|cdc_gap, cdc_corrupt| base{Log starts<br/>at sequence 0?}
  base -->|No| refuse1([Fail: history trimmed])
  base -->|Yes| replay[Replay the whole log]
  replay --> replace[Replace the table,<br/>then the watermark]

  classDef ok fill:#DDF4EC,stroke:#11806A,color:#084C41
  classDef stop fill:#FDE7E9,stroke:#C50F1F,color:#5C0A10
  classDef reseed fill:#F1E8FD,stroke:#8B5CF6,color:#3B1D6E
  class wm,fetch,collapse,merge,write,replay,replace ok
  class refuse1,refuse2 stop
  class snap,seed reseed
```

Three rules carry the design:

- **`from` is exclusive.** The notebook pages from the last sequence it consumed, never that plus one. Asking for `watermark + 1` skips exactly one frame per call, and the run still reports success.
- **The watermark follows the data.** A crash between the `MERGE` and the property update replays an idempotent batch. The reverse order would skip rows forever, so the code asserts the order.
- **A `RESET` cannot be replayed.** `TRUNCATE`, `RESTORE` and `BENCH` each emit one frame without rows. Folding it would empty the table, so the notebook seeds from a snapshot pinned to a change-log sequence and resumes from there.

The first run reads the log from sequence 0. A snapshot is used only after a `RESET`, not to shorten a first sync, so a database whose log was already trimmed cannot be linked until a reset or a full log is available.

After a commit, the notebook calls an acknowledgement path so that asmDB could trim acknowledged frames with `CDCTRIM`. The gateway does not serve that route yet, so the notebook logs a warning and succeeds. Retention is not automated by the workload.

## The CDC gateway

`ASMDB_SHARE_ROOT` points at the mounted share. Each instance is a subdirectory with exactly one `.cdc` file and the matching `.dat` file. Mount the share read-only, for example with the NFS option `ro`. At startup the gateway asks the operating system whether the root is read-only and exits if it is writable or if it cannot tell. The guarantee is structural rather than a coding convention.

The container runs as uid `100:101`, the owner of the engine's files. The engine creates them with mode `0600`, and Azure Files over NFS has no uid mapping. Matching the owner keeps that mode intact.

| Route | Authentication | Returns |
| --- | --- | --- |
| `GET /healthz` | None | Whether the share root can be read |
| `GET /cdc/{instanceId}/head` | Bearer token | `baseSeq`, `lastSeq` and the live row count |
| `GET /cdc/{instanceId}?from=<seq>&limit=<n>` | Bearer token | One JSON object per complete frame after `from` |
| `GET /snapshot/{instanceId}?after=<slot>&limit=<n>` | Bearer token | One upsert per live row of the current `.dat` image |

`limit` defaults to 100 and is capped at 1,000 frames or rows. A snapshot page also scans at most 8,192 slots, so a sparse table can return zero rows with `X-Asmdb-Has-More: true`. Clients continue from `X-Asmdb-Next-After`.

CDC pages carry `X-Asmdb-Base-Seq`, `X-Asmdb-Last-Seq` and `X-Asmdb-Has-More`. Snapshot pages carry `X-Asmdb-Snapshot-Seq`, `X-Asmdb-Live-Rows`, `X-Asmdb-Rows`, `X-Asmdb-Has-More` and `X-Asmdb-Next-After`. Every relay must forward them. A dropped header is a page the notebook cannot follow.

A torn tail is not an error. If an append is in flight, the gateway serves frames up to the last complete, CRC-valid frame, and the next page picks up the rest.

### Error vocabulary

| Status | Code | Meaning | What the consumer does |
| ---: | --- | --- | --- |
| 400 | `invalid_request` | Bad `from`, `limit` or instance ID | Fix the caller. Do not retry unchanged. |
| 401 | `unauthorized` | Missing or invalid bearer token | Check the secret in Key Vault. |
| 404 | `not_found` | No instance directory or no `.cdc` file | Treat the link as misconfigured or deleted. |
| 409 | `cdc_gap` | `from` is below the log's `baseSeq`: history was trimmed | Stop incremental reads. Rebuild only if the log starts at 0. |
| 409 | `cdc_corrupt` | A complete frame failed validation | Stop, alert an operator, rebuild only if the log starts at 0. |
| 409 | `snapshot_moved` | The table changed while a snapshot page was read | Retry the page. Never use the torn response. |
| 503 | `snapshot_unstable` | A `TRUNCATE`, `RESTORE`, `BENCH` or reset is in flight | Retry later. The lakehouse table stays untouched. |
| 503 | `share_unreadable` | The share or a file cannot be read right now | Retry with backoff. |

`cdc_gap` is the single most important line in the contract. An empty `200` for a trimmed position would read as "nothing changed", and the lakehouse would diverge from the database quietly and for good.

## Reaching the gateway from Spark

The gateway runs in an internal Container Apps environment, on a private address in the service VNet. The backend reaches it through regional VNet integration.

A Fabric notebook cannot. Spark runs in Microsoft's managed network, and a managed private endpoint to a Container Apps environment provisions and reports **Approved** while the name keeps resolving to the public address. The TLS handshake then fails with an `SSLError` that looks like a certificate problem and is a DNS one.

So the notebooks read through the backend, which mirrors the gateway's contract under `/api/sync`:

```text
GET /api/sync/cdc/{instanceId}?from=<seq>&limit=<n>
GET /api/sync/snapshot/{instanceId}?after=<slot>&limit=<n>
```

The backend forwards the caller's bearer token untouched, so the gateway remains the only authority on who may read a change log. It clamps `limit` to the gateway maximum instead of rejecting a larger page, because the notebook asks for 5,000. These routes sit outside the Fabric token check: a Spark notebook holds no Fabric token for this application.

The trade-off is that change-log rows cross a public TLS endpoint protected by the gateway token. That is acceptable for a single-tenant reference deployment and not for a customer's data. The production design is a managed private endpoint created by REST with `targetFQDNs`, terminating on a Private Link Service that can reach only the gateway, with workspace outbound access protection. It is documented, not built, in the [asmDB network design](https://github.com/fredgis/asmDB/blob/main/docs/NETWORK.md#the-hole-part-1-leaves-open).

## The notebook

The backend renders [`sync_template.py`](../notebooks/sync_template.py) into a two-cell notebook. The first cell binds the default lakehouse with `%%configure`. The second holds the template with the gateway URL, database ID, table name, vault URL, secret name and decoder filled in, followed by `run_sync()`.

The rendered notebook contains no secret. It reads the gateway token at run time with [NotebookUtils](https://learn.microsoft.com/fabric/data-engineering/notebookutils/notebookutils-credentials):

```python
notebookutils.credentials.getSecret(KEY_VAULT_URL, KEY_VAULT_SECRET_NAME)
```

`DefaultAzureCredential` does not work in a Fabric notebook, and the workload does not use it. The secret is read as the identity that runs the notebook:

| Trigger | Runs as | Unattended? |
| --- | --- | --- |
| Interactive run or **Run now** | The person who started it | No |
| Native notebook schedule | The user who created or last updated the schedule | No |
| Pipeline Notebook activity, default connection | The pipeline's last-modified user | No |
| Pipeline Notebook activity with **Workspace Identity** | The workspace service principal | Yes |

Pure functions in the template parse NDJSON, classify gateway errors, detect resets, collapse frames and decode content. The [tests](../tests/test_sync.py) cover them without Spark or Fabric. `MERGE INTO`, NotebookUtils and the acknowledgement path can only be checked in a real workspace.

To render a notebook by hand, for a review or a pipeline outside the workload:

```powershell
python .\notebooks\render.py --gateway-url https://<backend>/api/sync --instance-id <db_id> `
  --target-table <lakehouse>.<table> --key-vault-url https://<vault>.vault.azure.net/ `
  --secret-name asmdb-gateway-token --decoder JSON --output .\rendered_sync.py
```

`render.py` also accepts `--decoder-config-json`, `--page-limit` and `--hard-delete`. Hard delete removes rows instead of marking them and cannot be undone, so the workload never sets it.

## The Delta table

One asmDB database is one Delta table, `<prefix><database name>`, in the link's lakehouse.

| Column | Source | Type |
| --- | --- | --- |
| `id` | Record `id` | `long` |
| `value` | Record `value` | `long` |
| `tag` | Record `tag`, 39 usable bytes | `string` |
| `content_raw` | Record `content`, 175 usable bytes | `string` |
| `content_*` | Decoded `content`, when a decoder is set | Typed from the decoded values |
| `created`, `updated` | Record timestamps | `timestamp` |
| `_commit_seq` | Frame sequence | `long` |
| `_deleted` | `true` after a delete | `boolean` |
| `_decode_error` | Why decoding failed, if it did | `string` |
| `_synced_at` | Notebook run time | `timestamp` |

The table property `asmdb.cdc.watermark` holds the last applied sequence. The notebook stages each batch with an explicit schema, because schema inference fails when an optional column is null in every row.

| Decoder | Produces |
| --- | --- |
| `None` (default) | `content_raw` only, as text |
| `Hex`, `Base64` | `content_decoded`, the UTF-8 text of the decoded bytes |
| `JSON`, `MessagePack` | One `content_<field>` column per top-level field, or `content_decoded` for a scalar |
| `CSV` | `content_csv_0`, `content_csv_1` and so on. A hand-rendered notebook can name them with `--decoder-config-json '{"columns":["a","b"]}'`. |

A decoder never drops a row. A row that fails keeps `content_raw` and records the reason in `_decode_error`.

## Limits

- Analytics cadence, not real time. Fabric scheduling gives minutes, not seconds.
- One direction only. Fabric never writes back to asmDB.
- Only `premium` databases are offered. A free database holds 393,216 rows and a standard one 1,572,864. The filter is a product choice, not a security boundary: asmDB Cloud decides who sees what.
- The workload adds no transformation layer. Model the data in the lakehouse.
- Each link writes one table. Do not point two links at the same table name.
- The edges in **Current lineage** belong to the workload. Fabric offers no API for a custom workload to contribute lineage.
- The gateway serves at most 1,000 frames per page and the backend relays up to 16 MiB per notebook response.
