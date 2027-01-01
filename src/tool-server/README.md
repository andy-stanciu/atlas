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
| `speaker_voices.py` | Splits a conversation's audio into speech windows and sorts them into voices. |
| `speaker_service.py` | Matches voices to profiles, runs the name tools, learns when a conversation ends. |
| `speaker_replay.py` | Replays logged conversations to compare thresholds, mic channels and models. |
| `tests/` | Speaker and name-tool tests with synthetic voices. |

## HTTP API

| Method & path | Purpose |
|---|---|
| `GET /health` | `{"ok": true}` |
| `GET /tools` | `{"tools": [...]}` from `tools.json` |
| `POST /tools/call` | `{"name", "arguments", "speaker_session"?}` → the tool's JSON result (always HTTP 200; failures are `ok: false`) |
| `GET /speech/next` | The active speech item, or else the oldest queued one (marked active), or `null` |
| `POST /speech/announcement/<id>/delivered` | Mark an announcement delivered |
| `GET /speaker/profiles` | List speaker profiles |
| `POST /speaker/sessions/<id>/segments/<n>/audio` | Append raw 16 kHz s16le mono audio to a segment |
| `POST /speaker/sessions/<id>/identify` | `{"segments": [n, …]}` → `speakers` (`label`, `name`, `confidence`, `profile_id`), `ask_name_voice`, `debug` |
| `POST /speaker/sessions/<id>/voices/<n>/asked` | Record that this voice was asked for a name; saves the voice if it's new |
| `POST /speaker/sessions/<id>/end` | Learn from the conversation; returns what was done |

## Tools

| Tool | Notes |
|---|---|
| `set_light`, `get_light_status` | `room` ∈ kitchen, living_room, office, bathroom, bedroom (aliases: "living room", "lounge", "study"). |
| `schedule_reminder` | `text` + (`in_minutes` \| `time` [+ `date`]) [+ `repeat`]. |
| `list_reminders`, `cancel_reminder` | By `reminder_id`. |
| `address_reminder` | none; turns off the reminder that's repeating now. |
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
        active --> acknowledged: address_reminder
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

Short clips are enough to notice that the voice changed, but too noisy to say whose it is. So the two jobs use different audio (`speechbrain/spkrec-ecapa-voxceleb` embeddings, cosine similarity):

1. **Windows → voices.** Speech is cut into 2 s windows every second as it streams in. Each window is compared with the *non-overlapping* windows of the voices heard so far, since a window straddling a speaker change resembles both people. A new voice needs two windows that match each other and nobody else. Anything shorter than a window stays with the current speaker unless it's clearly someone else.
2. **Voices → profiles.** All of a voice's speech in the conversation (up to 10 s) is pooled (short clips too, until there are 2 s of clean speech) and compared with the average of each profile's samples: **confident** ≥ 0.50 and clearly ahead of the next person, **tentative** ≥ 0.35, otherwise **unknown**.

**Learning** happens once, when the conversation ends. A voice needs at least 4 s of clean speech and has to sound like one person throughout (`min_coherence`). Tentative matches teach nothing. Unknown voices become anonymous profiles, and those need only 1.5 s (`min_anonymous_seconds`), so short commands count. Profiles keep at most 10 samples; when full, the most redundant is replaced.

**Names**
- `name` is null for anonymous profiles, and names can repeat. Two Andys in one turn are labelled "Andy #1" and "Andy #2", fixed for the conversation.
- `set_user_name` returns `named`, `renamed`, `already_named` or `linked_to_existing` (another profile has that name and the voice fits it). It changes nothing on `speaker_unclear` (weak match) or `multiple_speakers`; the error tells the LLM what to ask.
- `forget_user_name` makes the profile anonymous but keeps the voice.
- An unnamed voice is asked for its name on its third turn (`ask_after_turns`), counted across conversations since many are a single command. It's asked once, ever (`name_asked`), only when it's the only one talking, and not when it might be someone Atlas knows (any named profile at 0.35 or more).
- Anonymous profiles that were never asked are deleted after 7 days without use. Asked ones are kept, so a "no" is remembered.
- Profiles that match confidently are merged when a conversation ends if they have the same name or one is unnamed (a poor recording can start a duplicate). For the same reason, a named profile wins a close tentative match.

**Tuning:** thresholds are in `SpeakerSettings` (`config.py`). `speaker_replay.py` runs logged conversations through the whole pipeline with an empty temporary database:

```bash
uv run python speaker_replay.py ../../logs --quiet --set confident=0.45
uv run python speaker_replay.py ../../logs --channel vad --labels labels.csv
```

