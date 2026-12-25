"""Replays logged conversations through speaker identification.

    uv run python speaker_replay.py ../../logs
    uv run python speaker_replay.py ../../logs --set confident=0.45 same_voice=0.25
    uv run python speaker_replay.py ../../logs --channel vad --labels labels.csv

Starts from an empty temporary database, so it never touches real profiles.
labels.csv has rows of `path fragment,name` (for example
`conversation-3/turn-2,Andy`) and adds an accuracy report.
"""

import argparse
import csv
import os
import re
import tempfile
import wave
from collections import Counter, defaultdict
from dataclasses import fields, replace
from pathlib import Path


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("logs", type=Path)
    parser.add_argument("--channel", choices=["speech", "vad"], default="speech")
    parser.add_argument("--set", nargs="*", default=[], metavar="SETTING=VALUE")
    parser.add_argument("--model", help="SpeechBrain model to use instead")
    parser.add_argument("--labels", type=Path)
    parser.add_argument("--quiet", action="store_true", help="summary only")
    return parser.parse_args()


def turn_number(path):
    return int(re.search(r"turn-(\d+)", path.name)[1])


def conversations(root, channel):
    pattern = "turn-*-speech.wav" if channel == "speech" else "turn-*-speech-vad.wav"
    folders = defaultdict(list)
    for path in root.rglob(pattern):
        if path.parent.name.startswith("conversation-"):
            folders[path.parent].append(path)
    for folder in sorted(
        folders, key=lambda f: (f.parent.name, int(f.name.split("-")[1]))
    ):
        yield folder, sorted(folders[folder], key=turn_number)


def read_pcm(path):
    with wave.open(str(path)) as wav:
        if wav.getframerate() != 16_000 or wav.getnchannels() != 1:
            raise SystemExit(f"{path} is not 16 kHz mono.")
        return wav.readframes(wav.getnframes())


def main():
    args = parse_args()
    # Must be set before anything imports config.
    database = tempfile.TemporaryDirectory()
    os.environ["ATLAS_DATABASE_PATH"] = str(Path(database.name) / "replay.db")

    from config import SpeakerSettings
    from repository import Repository
    from speaker_service import SpeakerService, load_embedder

    types = {f.name: f.type for f in fields(SpeakerSettings)}
    overrides = {}
    for item in args.set:
        key, _, value = item.partition("=")
        if key not in types:
            raise SystemExit(f"Unknown setting {key}. Choose from: {', '.join(types)}")
        overrides[key] = types[key](value)
    settings = replace(SpeakerSettings(), **overrides)

    embed = (
        load_embedder(args.model, Path(database.name) / "model")
        if args.model
        else load_embedder()
    )
    repository = Repository()
    repository.initialize()
    service = SpeakerService(repository, embed, settings)

    labels = []
    if args.labels:
        with args.labels.open() as file:
            labels = [(row[0], row[1]) for row in csv.reader(file) if len(row) >= 2]

    outcomes, reasons, actions, voice_counts = Counter(), Counter(), Counter(), Counter()
    by_profile = defaultdict(Counter)

    for folder, paths in conversations(args.logs, args.channel):
        session_id = str(folder)
        if not args.quiet:
            print(f"\n{folder.parent.name}/{folder.name}")
        for index, path in enumerate(paths):
            service.append_audio(session_id, index, read_pcm(path))
            result = service.identify(session_id, [index])
            speakers = result["speakers"]
            outcomes[speakers[0]["confidence"] if speakers else "none"] += 1
            for segment in result["debug"]["segments"]:
                reasons.update(w["reason"] for w in segment["windows"])
            label = next((name for key, name in labels if key in str(path)), None)
            if label and speakers:
                by_profile[speakers[0]["profile_id"]][label] += 1
            if not args.quiet:
                seconds = sum(s["speech_seconds"] for s in result["debug"]["segments"])
                voices = ", ".join(
                    f"voice {v['voice']} -> {v['confidence']}"
                    + (
                        f" #{v['profile_id']} ({v['scores'][0]['score']:.2f})"
                        if v["profile_id"]
                        else ""
                    )
                    for v in result["debug"]["voices"]
                )
                print(f"  turn {turn_number(path)}: {seconds:.1f}s speech | {voices or 'no voice'}")
        report = service.end_session(session_id)
        voice_counts[len(report["voices"])] += 1
        for voice in report["voices"]:
            actions[voice["action"] + ": " + voice.get("reason", "")] += 1
            if not args.quiet:
                print(
                    f"  end: voice {voice['voice']} {voice['action']} {voice.get('reason', '')}"
                    f" ({voice['clean_seconds']}s clean, coherence {voice['coherence']})"
                )

    print("\nTurns by confidence:", dict(outcomes))
    print("Windows:", dict(reasons))
    print("Voices per conversation:", dict(sorted(voice_counts.items())))
    print("Learning:", dict(actions))
    print("Profiles:")
    for profile in service.list_profiles():
        print(f"  #{profile['id']}: {profile['samples']} samples, {profile['conversations']} conversations")
    if labels:
        identified = {k: v for k, v in by_profile.items() if k is not None}
        total = sum(sum(c.values()) for c in identified.values())
        right = sum(c.most_common(1)[0][1] for c in identified.values())
        print(f"Labelled turns matched to a profile: {total}, of which consistent: {right}")
        for profile_id, counts in sorted(identified.items()):
            print(f"  #{profile_id}: {dict(counts)}")

    database.cleanup()


if __name__ == "__main__":
    main()
