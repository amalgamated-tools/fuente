# Fuente

Fuente exports your Apple Health data, all of it, and keeps the export up to date. The first sync copies your full history. Each sync after that copies only what changed, including samples you deleted in Health.

It's free, and it doesn't send your data anywhere you didn't choose. You can send it to either of these:

- **A folder**, for example in iCloud Drive. You get plain JSON files you can open with any tool. No server needed.
- **Your own Fuente server**: a small Go server you run yourself, which stores everything in SQLite or PostgreSQL.

The Fuente app collects nothing about you. The optional server sends a one-time anonymous usage report only if you turn it on. See the [privacy policy](PRIVACY.md).

## Quick start: export to a folder

1. Install the app (see [Getting the app](#getting-the-app)).
2. Open Fuente and tap **Grant Health Permissions**. Turn on everything you want exported.
3. Tap the gear icon, set **Sync To** to **Folder**, tap **Choose Folder…**, pick a folder (iCloud Drive works well), then tap **Save**.
4. Tap **Sync to Folder**. Keep the app open and the screen on for the first sync. With years of data it can take a few minutes.

Sync again whenever you like. Only new and deleted samples are copied. After the first sync, Fuente also syncs in the background; see [Syncing in the background](#syncing-in-the-background).

To export everything again from scratch, tap **Re-export Everything on Next Sync**.

## Quick start: send to your own server

To host it on Render instead of your own machine, see [On Render](#on-render).

1. Start the server with Docker:

   ```bash
   export FUENTE_API_TOKEN=$(openssl rand -hex 32)
   echo "FUENTE_API_TOKEN=$FUENTE_API_TOKEN" >> .env   # keep the token
   docker compose up -d
   ```

2. Show a setup QR code. Use the address your iPhone uses to reach this machine:

   ```bash
   docker compose exec fuente ./fuente setup-qr --url http://192.168.1.10:8080
   ```

3. Scan the code with the iPhone Camera app, tap the Fuente banner, check the address, and tap **Connect**.
4. In Fuente, tap **Grant Health Permissions**, then **Sync to Fuente Server**.

The QR code contains your token, so don't share it or keep screenshots of it. See [Running the server](#running-the-server) for PostgreSQL, HTTPS and all the settings.

## Syncing in the background

Once the first sync has finished in the app, Fuente keeps the export up to date without being opened, to a folder or a server:

- **On a schedule, with Shortcuts.** This is the reliable way. Fuente adds a **Sync Fuente** action. In the Shortcuts app, create a personal automation that runs **Sync Fuente** and is set to run immediately. Pick a time when your iPhone is usually unlocked, such as every day at 8:00. **When iPhone connects to power** also works, but only if you plug it in while it's unlocked.
- **When Health gets new data.** A new weight, blood pressure or blood glucose reading, sleep or workout can wake Fuente, which then sends everything that changed, not just that reading. Data that changes all day, such as steps, doesn't wake it, so it doesn't use up the wake-ups iOS allows. These wake-ups are best effort: iOS decides when they happen, at most about once an hour and sometimes hours later, and one that comes while the iPhone is locked is lost until Health gets new data again.

A few things stop background syncs:

- **A locked iPhone.** Health data can't be read while it's locked. A sync that starts while it's locked, or gets locked partway through, stops quietly, and the next one catches up. Nothing is lost: the data waits in Health.
- **Swiping Fuente away in the app switcher.** iOS then doesn't wake Fuente for new Health data until you open it again. Leave Fuente with the Home gesture instead. Shortcuts automations still run.
- **No finished sync in the app yet.** The first sync, and any sync after **Re-export Everything on Next Sync** or a change of destination, has to finish in the app. If you've already synced with Fuente 1.0, that counts, so you don't need to sync again after updating.

## What gets exported

| Kind | What you get |
|---|---|
| Measurements | About 50 types, such as steps, heart rate, weight, energy, distance, VO₂ max and nutrition, each with its value and unit |
| Events and states | Sleep, mindful minutes, symptoms, cycle tracking and similar category types |
| Workouts | Type, duration, distance, energy, plus events such as pauses and laps |
| Workout routes | Every GPS point: time, position, altitude, speed, course and accuracy, linked to its workout |
| Blood pressure | Systolic and diastolic as one reading |
| ECGs | Classification, average heart rate, symptoms and the full voltage trace |
| Hearing | Audiogram hearing levels for each ear and frequency |
| State of Mind | Momentary or daily, how you felt, plus labels and associations |
| Medications | Each logged dose: medication name, taken or skipped, and the amount |
| Profile | Birth date, biological sex, blood type, skin type, wheelchair use |

Every sample keeps its source app, device, time zone and metadata.

**Medications** are shared one at a time. iOS asks once when you first grant access. After that, choose which medications Fuente can read in **Health → your profile picture → Apps → Fuente**. If you stop sharing a medication, any of its doses Fuente hasn't exported yet are exported without the medication's name.

## The folder format

Fuente creates a `Fuente` folder inside the folder you picked:

```text
Fuente/
├── README.md               how to read the files
├── manifest.json           format version, last write time, types present
├── profile.json            latest profile values
├── StepCount/2026-12.jsonl one file per type per month (UTC, by start time)
├── Workout/2026-12.jsonl
├── ...
└── _deletions/2026-12.jsonl samples deleted from Health
```

Each `.jsonl` file holds one JSON object per line. Files are only ever added to, so to get your current data:

1. Read every line. Skip any line that isn't valid JSON, which can happen if a write was cut off.
2. Keep the last line for each `uuid`.
3. Drop every `uuid` listed in `_deletions`.

Times are ISO 8601 in the time zone where the sample was recorded. Special kinds such as ECGs, routes and medication doses keep their readings in a `detail` object. The `README.md` that Fuente writes into the folder describes each field.

## Getting the app

Fuente is in App Store review. Until it's approved, build it with Xcode:

1. Open `ios/Fuente/Fuente.xcodeproj` in Xcode 26 or later.
2. Select the **Fuente** target. Under **Signing & Capabilities**, pick your own team and change the bundle identifier to one of yours, for example `com.yourname.Fuente`.
3. Connect your iPhone (iOS 26 or later) and press Run.

## Running the server

The server is optional. You only need it if you want your data in a database.

### On Render

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/amalgamated-tools/fuente)

The button creates the services in [`render.yaml`](render.yaml): the Fuente server, built from `backend/Dockerfile`, and a PostgreSQL database. Render generates `FUENTE_API_TOKEN` for you. Both use paid instance types, because a free database is deleted after 30 days. You can pick different plans before you apply the Blueprint.

After the deploy finishes:

1. In the Render Dashboard, open the **fuente** service and click **Shell**. The shell runs inside the service, so the token is already set.
2. Show a setup QR code, using the service's `onrender.com` address:

   ```sh
   ./fuente setup-qr --url https://fuente-xxxx.onrender.com
   ```

   If the code won't scan, zoom the browser out or make the window bigger.

3. Scan the code with the iPhone Camera app, tap the Fuente banner, and tap **Connect**. Or enter the address and the token from **Environment** by hand (see [Connecting the app by hand](#connecting-the-app-by-hand)).

The Shell tab needs a paid instance type, which the Blueprint uses. Close the shell afterwards, since the QR code contains your token.

**Database size.** The Blueprint starts the database on `basic-256mb`. During a first sync of several years of Health data, a database that small has restarted mid-upload, and the app showed server errors. The app picks up where it left off on the next sync, but a larger plan such as `basic-1gb` gives it more room.

#### Checking what was synced

The database only accepts connections from your Render services, so query it from the same **Shell** tab. The image doesn't include `psql`, so install it first. The install is lost at the next deploy.

```sh
apk add --no-cache postgresql-client
psql "$DATABASE_URL"
```

```sql
-- Records per type, most first
SELECT type, count(*) AS records, min(start_date) AS earliest, max(start_date) AS latest
FROM health_records GROUP BY type ORDER BY records DESC;

-- Total records, and when the newest one arrived
SELECT count(*), max(created_at) AS last_received FROM health_records;

-- Workouts
SELECT count(*) FROM workouts;
```

Type `\dt` to list the tables and `\q` to quit. The same queries work on a Docker or local PostgreSQL database. For SQLite, use `sqlite3` on the file at `DATABASE_PATH`.

### With Docker

```bash
export FUENTE_API_TOKEN=$(openssl rand -hex 32)

# SQLite, stored in the fuente-data Docker volume
docker compose up -d

# Or PostgreSQL
POSTGRES_PASSWORD=secret docker compose -f docker-compose.yml -f docker-compose.postgres.yml up -d
```

### Without Docker

```bash
cd backend
export FUENTE_API_TOKEN=$(openssl rand -hex 32)
go run ./cmd/server
go run ./cmd/server setup-qr --url http://192.168.1.10:8080   # in another terminal, same token
```

### Connecting the app by hand

Instead of scanning the QR code, tap the gear icon, set **Sync To** to **Fuente Server**, and enter the server address and the token. The token is stored in the iPhone's Keychain.

The app sends the token with every request, so it only allows plain `http://` for local and Tailscale addresses: private IPs, `localhost`, `.local` names, single-word hostnames, and Tailscale's `100.64.0.0/10` range. Anything else needs `https://`, for example behind a reverse proxy or `tailscale serve`.

### Settings

Copy `.env.sample` to `.env` and adjust as needed.

| Variable | Default | Description |
|---|---|---|
| `FUENTE_API_TOKEN` | — | **Required.** Token the app sends, at least 16 characters. Generate with `openssl rand -hex 32`. |
| `FUENTE_PUBLIC_URL` | — | Server address the iPhone uses, for `setup-qr` when `--url` isn't given |
| `FUENTE_AUTH_DISABLED` | `false` | Set to `true` to run without a token (local development only) |
| `PORT` | `8080` | HTTP listen port |
| `DATABASE_URL` | — | PostgreSQL connection string, e.g. `postgres://user:password@host:5432/fuente?sslmode=disable`. Omit to use SQLite. |
| `DATABASE_PATH` | auto | SQLite file path. Defaults to `/data/fuente.db` if `/data` is writable, otherwise the OS cache dir or `$TMPDIR/fuente/fuente.db`. Ignored when `DATABASE_URL` is set. |
| `LOG_FORMAT` | `json` | `json` or `text` |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, or `error` |
| `TELEMETRY_ENABLED` | `false` | Opt in to anonymous telemetry |
| `TELEMETRY_ENDPOINT` | `https://telemetry-worker.amalgamated-tools.workers.dev` | Telemetry endpoint, used only when `TELEMETRY_ENABLED=true` |

### API

The two data routes require `Authorization: Bearer <FUENTE_API_TOKEN>`. The health check is public.

- `GET  /api/health`: returns `{"status":"ok"}`
- `GET  /api/v1/ping`: checks the token and that the database is reachable. Returns `{"status":"ok"}`, `401` for a bad token, or `503` when the database is down. The app calls it when you connect.
- `POST /api/v1/tracks/stream`: a binary protobuf `HealthExportPayload`. New records are inserted (deduplicated by UUID), and records listed in `deleted_uuids` are deleted, in one transaction. Special kinds are stored as JSON in the `detail` column of `health_records`.
- `POST /api/v1/tracks/ingest`: a `multipart/form-data` upload of an Apple Health export ZIP in a `file` part. This route is unfinished: it checks and parses `export.xml` but doesn't store anything yet.

Migrations are built into the binary and run on startup.

## Development

### Repository layout

```text
.
├── backend/                  Go server
│   ├── cmd/server/           Entrypoint and the setup-qr command
│   ├── db/migrations/        SQL migrations (postgres/ and sqlite/)
│   └── internal/             Database, ingest, logging, protobuf types, HTTP, telemetry
├── ios/Fuente/               SwiftUI iOS app
├── proto/health.proto        Shared protobuf schema
├── testfile/                 Sample Apple Health export fixtures
└── compile_protos.sh         Regenerates Go and Swift protobuf code
```

### How the app syncs

For each data type, the app runs an anchored HealthKit query, converts new samples to `HealthRecord` protobuf messages, and hands them with any deleted UUIDs to the chosen destination. A type's anchor is saved only after the destination accepts the batch, so an interrupted sync picks up where it left off.

Key files are in `ios/Fuente/Fuente/Services/`:

- `SyncEngine.swift`: the sync loop
- `HealthKitService.swift`: HealthKit access
- `HealthRecordMapper.swift` and `HealthRecordDetail.swift`: HealthKit to protobuf
- `SyncDestination.swift` and `FolderDestination.swift`: the server and folder destinations
- `AnchorStore.swift`: saved query anchors
- `BackgroundDelivery.swift`: syncing when Health gets new data. The Shortcuts action is in `Intents/SyncFuenteIntent.swift`.

### Prerequisites

- Go `1.26.4` ([mise](https://mise.jdx.dev/) picks it up from `mise.toml`)
- Xcode 26 or later for the iOS app
- `protoc`, `protoc-gen-go` and `protoc-gen-swift`, only to regenerate protobufs

### Common tasks

```bash
make run       # start the server
make dev       # start with live reload (air)
make test      # backend tests (go test -race ./...)
make build     # build the server
make protos    # regenerate protobuf code after editing proto/health.proto
```

Run the iOS tests in Xcode (⌘U) or with:

```bash
cd ios/Fuente
xcodebuild test -project Fuente.xcodeproj -scheme Fuente -destination 'platform=iOS Simulator,name=iPhone 17'
```

The fixtures in `testfile/` (`mock_export.zip` and `apple_health_export/export.xml`) are for testing the ZIP route's parsing.
