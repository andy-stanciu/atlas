# Atlas tool server

A Flask service on the Mac (`127.0.0.1:8090`) and Atlas's system of record. It:
- defines and runs the LLM's tools
- schedules reminders and sequences, and queues their speech for the client
- identifies speakers by voice
- controls Spotify through go-librespot
- stores everything in SQLite

Only the Atlas client talks to it.

## Running

```bash
uv run python app.py
```

The first run downloads the SpeechBrain speaker model into `data/speaker_model/`. Music needs `go-librespot` running with [`spotify/config.yml`](spotify/config.yml) (`start-atlas.sh` starts both):

```bash
go-librespot --config_dir src/tool-server/spotify     # from the repo root
```

The first librespot run uses interactive Spotify login (`credentials.type: interactive`).

### Configuration

Constants are in [`config.py`](config.py). Environment variables can also come from a `.env` file in this directory (gitignored):

| Variable | Default | Purpose |
|---|---|---|
| `ATLAS_DATABASE_PATH` | `data/atlas_v2.db` | SQLite database |
| `ATLAS_LIBRESPOT_URL` | `http://127.0.0.1:3678` | go-librespot API |
| `ATLAS_SPOTIFY_CLIENT_ID` / `_SECRET` | empty | Optional Spotify app credentials for search. Without them, search uses librespot's session token, which is easily rate limited. |

Times are stored in UTC and shown to users in `America/Los_Angeles`.

## Architecture

```mermaid
flowchart TB
    APP["app.py<br/>HTTP routes"] --> REG[registry.py<br/>ToolRegistry]
    APP --> SPK[speaker_service.py]
    APP --> REPO
    REG --> SVC[services.py<br/>AtlasService]
    REG --> LIGHTS[lights.py<br/>LightService]
    REG --> MUSIC[music.py<br/>MusicService]
    SVC --> REPO[repository.py<br/>Repository]
    SCHED[scheduler.py<br/>thread, every 0.5 s] --> REPO
    SCHED --> LIGHTS
    SPK --> REPO
    REPO --> DB[(SQLite<br/>models.py · db.py)]
    MUSIC --> LIBRE[go-librespot]
    MUSIC --> SPOT[Spotify Web API<br/>search]
    SVC --> REC[recurrence.py]
    SVC --> TU[time_utils.py]
```

| File | Responsibility |
|---|---|
| `app.py` | Flask app, HTTP routes, starts the scheduler. |
| `tools.json` | Tool definitions in OpenAI function-calling format, served verbatim to the LLM. |
| `registry.py` | Maps tool names to handlers; turns `ValidationError`s and exceptions into `{"ok": false, "error": …}`. |
| `services.py` | Reminder and sequence tools: argument validation, schedule resolution, responses. |
| `time_utils.py` | `in_minutes` / `time` / `date` → UTC; user-facing `speakable_time` ("tomorrow at 7:30 AM"). |
| `recurrence.py` | Parses spoken repeat phrases ("weekdays", "every other Tuesday", "every 2 hours") and computes the next occurrence. |
| `scheduler.py` | Background thread: fires due reminders and sequences; cleans up stale anonymous speakers. |
| `repository.py`, `models.py`, `db.py` | SQLAlchemy models and all database access (SQLite, WAL mode). |
| `lights.py` | Room lights. **Currently an in-memory stub**: state is a dict of five rooms and resets on restart. |
| `music.py` | Spotify playback through the go-librespot HTTP API. |
| `speaker_service.py` | SpeechBrain ECAPA embeddings; identify, enroll, reinforce, promote. |

## HTTP API

| Method & path | Purpose |
|---|---|
| `GET /health` | `{"ok": true}` |
| `GET /tools` | `{"tools": [...]}` from `tools.json` |
| `POST /tools/call` | `{"name", "arguments"}` → the tool's JSON result (always HTTP 200; failures are `ok: false`) |
| `GET /speech/next` | The active speech item, or else the oldest queued one (marked active), or `null` |
| `POST /speech/announcement/<id>/delivered` | Mark an announcement delivered |
| `GET /speaker/profiles` | List speaker profiles |
| `POST /speaker/identify` | multipart `audio` (WAV) → `status` `known`/`uncertain`/`unknown`, `profile_id`, `display_name`, `similarity`, `duration_seconds`, `anonymous` |
| `POST /speaker/enroll` | multipart `audio` (one or more) + `name`, or `anonymous=true` |
| `POST /speaker/<id>/reinforce` | multipart `audio` → `accepted`, `reason`, `ask_identification` |
| `POST /speaker/<id>/promote` | form `name`: rename an anonymous profile |

## Tools

| Tool | Notes |
|---|---|
| `get_current_datetime` | Pacific date, time, day of week. |
| `set_light`, `get_light_status` | `room` ∈ kitchen, living_room, office, bathroom, bedroom (aliases: "living room", "lounge", "study"). |
| `schedule_reminder` | `text` + (`in_minutes` \| `time` [+ `date`]) [+ `repeat`]. |
| `list_reminders`, `cancel_reminder` | By `reminder_id`. |
| `address_reminder` | `acknowledged: bool` for the reminder currently being spoken. |
| `schedule_sequence` | `actions[]` of `light` / `announcement` / `reminder`, same timing arguments as reminders. |
| `list_sequences`, `cancel_sequence` | By `sequence_id`. |
| `music_play` | Free-text `query` (or a `spotify:` URI); searches tracks, albums and playlists. |
| `music_pause`, `music_resume`, `music_skip`, `music_previous`, `music_status`, `music_volume` | `music_volume` takes `percent` 0–100. |

**Adding a tool:**
1. Add its definition to `tools.json`.
2. Add a handler in `ToolRegistry.run`.
3. Give it a canned result in the client's `RegressionToolServer` and add regression cases.

The client picks up new definitions at the start of the next conversation, and the regression suite reads `tools.json` directly.

## Reminders, sequences and the speech queue

```mermaid
stateDiagram-v2
    direction LR
    state "Reminder" as R {
        [*] --> scheduled
        scheduled --> active: due (scheduler)
        active --> acknowledged: address_reminder(true)
        active --> scheduled: acknowledged / missed, if recurring
        scheduled --> cancelled: cancel_reminder
    }
```

- **Due reminders:** every 0.5 s the scheduler claims due reminders (`scheduled → active`) and enqueues a `reminder` speech item.
- **Due sequences:** the scheduler runs each action in order. Lights are set directly; announcements are enqueued; reminders are created, activated and enqueued.
- **Speech items** go `queued → active → delivered` for announcements, or `→ acknowledged` for reminders. Only one item is active at a time; the client keeps repeating an active reminder until it's addressed.
- **Recurring reminders:** acknowledging one moves it to its next occurrence. If an occurrence is still unacknowledged when the next one comes due, it's superseded.
- **Restarts:** on start-up, items left `executing`/`active` by a crash go back to `scheduled`/`queued`.

## Speaker identification

Clips are resampled to 16 kHz mono and embedded with `speechbrain/spkrec-ecapa-voxceleb`. A clip is compared with every stored sample (cosine similarity); the best match decides:

| Best similarity | Result |
|---|---|
| < 0.35 | `unknown` |
| 0.35 – 0.50 | `uncertain` |
| ≥ 0.50 | `known` |

- **Clip lengths:** identify needs ≥ 1.5 s of audio; enroll and reinforce need ≥ 3 s.
- **Reinforce** adds a sample when its best similarity to the profile is ≥ 0.60 and < 0.90 (above 0.90 it's redundant). Profiles keep at most 10 samples; when full, the most redundant sample is replaced.
- **Anonymous profiles** set `ask_identification` on every third accepted sample. Anonymous profiles not updated for 24 h are deleted (checked daily).
