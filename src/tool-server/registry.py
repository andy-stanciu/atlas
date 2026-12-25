import json
from pathlib import Path
from lights import LightService
from music import MusicService
from speaker_service import SpeakerService
from time_utils import ValidationError, current_datetime


class ToolRegistry:
    def __init__(
        self,
        tools_path: Path,
        service,
        lights: LightService,
        music: MusicService,
        speakers: SpeakerService,
    ):
        self.tools = load_tools(tools_path)
        self.service = service
        self.lights = lights
        self.music = music
        self.speakers = speakers

    def run(self, name, arguments, speaker_session=None):
        if not isinstance(arguments, dict):
            return {"ok": False, "error": "Tool arguments must be a JSON object."}

        handlers = {
            "get_current_datetime": lambda: {"ok": True, **current_datetime()},
            "get_light_status": lambda: self.lights.get(arguments.get("room")),
            "set_light": lambda: self.lights.set(
                arguments.get("room"), arguments.get("power")
            ),
            "schedule_reminder": lambda: self.service.schedule_reminder(arguments),
            "list_reminders": self.service.list_reminders,
            "cancel_reminder": lambda: self.service.cancel_reminder(arguments),
            "address_reminder": lambda: self.service.address_reminder(),
            "schedule_sequence": lambda: self.service.schedule_sequence(arguments),
            "list_sequences": self.service.list_sequences,
            "cancel_sequence": lambda: self.service.cancel_sequence(arguments),
            "music_play": lambda: self.music.play(arguments.get("query")),
            "music_pause": self.music.pause,
            "music_resume": self.music.resume,
            "music_skip": self.music.skip,
            "music_previous": self.music.previous,
            "music_volume": lambda: self.music.volume(arguments.get("percent")),
            "music_status": self.music.status,
            "set_user_name": lambda: self.speakers.set_user_name(
                arguments, speaker_session
            ),
            "forget_user_name": lambda: self.speakers.forget_user_name(speaker_session),
        }

        handler = handlers.get(name)

        if handler is None:
            return {"ok": False, "error": f"Unknown tool: {name}."}

        try:
            return handler()
        except ValidationError as error:
            return {"ok": False, "error": str(error)}
        except Exception as error:
            return {"ok": False, "error": f"{type(error).__name__}: {error}"}


def load_tools(path):
    with path.open(encoding="utf-8") as file:
        tools = json.load(file)

    if not isinstance(tools, list):
        raise RuntimeError("tools.json must contain an array.")

    return tools
