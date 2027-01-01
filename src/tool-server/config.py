import os
from dataclasses import dataclass
from pathlib import Path
from zoneinfo import ZoneInfo

ROOT = Path(__file__).parent


def _load_env_file():
    path = ROOT / ".env"
    if not path.exists():
        return
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


_load_env_file()

DATABASE_PATH = Path(
    os.environ.get("ATLAS_DATABASE_PATH", ROOT / "data" / "atlas_v2.db")
)
TOOLS_PATH = ROOT / "tools.json"
HOST = "127.0.0.1"
PORT = 8090
TIMEZONE = ZoneInfo("America/Los_Angeles")
LIBRESPOT_URL = os.environ.get("ATLAS_LIBRESPOT_URL", "http://127.0.0.1:3678")
LIBRESPOT_TIMEOUT = 5
SPOTIFY_CLIENT_ID = os.environ.get("ATLAS_SPOTIFY_CLIENT_ID", "")
SPOTIFY_CLIENT_SECRET = os.environ.get("ATLAS_SPOTIFY_CLIENT_SECRET", "")
SCHEDULER_INTERVAL_SECONDS = 0.5

SPEAKER_MODEL_NAME = "speechbrain/spkrec-ecapa-voxceleb"
SPEAKER_MODEL_DIR = ROOT / "data" / "speaker_model"
SPEAKER_MAX_SAMPLES = 10
SPEAKER_SESSION_IDLE_SECONDS = 10 * 60

SPEAKER_ANONYMOUS_GC_INTERVAL_SECONDS = 24 * 60 * 60
SPEAKER_ANONYMOUS_KEEP_SECONDS = 7 * 24 * 60 * 60


# Similarities are cosine similarities. Use speaker_replay.py to try other values.
@dataclass(frozen=True)
class SpeakerSettings:
    # What counts as speech within a recording
    speech_level_floor: float = 0.01
    speech_level_ratio: float = 0.15
    speech_hangover_frames: int = 5

    # Sorting short windows into voices
    window_seconds: float = 2.0
    hop_seconds: float = 1.0
    min_window_seconds: float = 0.5
    same_voice: float = 0.30
    new_voice: float = 0.25
    voice_margin: float = 0.10
    switch_margin: float = 0.15
    new_voice_windows: int = 2

    # Matching a voice's pooled audio to a profile
    pooled_seconds: float = 10.0
    confident: float = 0.50
    tentative: float = 0.35
    profile_margin: float = 0.08

    # Naming and learning
    min_naming_seconds: float = 1.5
    min_learning_seconds: float = 4.0
    min_coherence: float = 0.30
    redundant: float = 0.90

    # Conversations are often one short command, so an unnamed voice is kept
    # and improved from less speech than a named one.
    min_anonymous_seconds: float = 1.5

    # Asking an unnamed voice for a name, counting turns across conversations
    ask_after_turns: int = 3
