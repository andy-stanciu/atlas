import re
import threading
import time
from dataclasses import asdict, dataclass, field

import numpy as np

from config import (
    SPEAKER_MAX_SAMPLES,
    SPEAKER_MODEL_DIR,
    SPEAKER_MODEL_NAME,
    SPEAKER_SESSION_IDLE_SECONDS,
    SpeakerSettings,
)
from repository import Repository
from speaker_voices import SAMPLE_RATE, Voice, VoiceTracker, cosine, normalize
from time_utils import ValidationError

GUEST = "Guest"
MAX_NAME_LENGTH = 40


def load_embedder(model_name=SPEAKER_MODEL_NAME, model_dir=SPEAKER_MODEL_DIR):
    import torch
    from speechbrain.inference.speaker import EncoderClassifier

    model_dir.mkdir(parents=True, exist_ok=True)
    classifier = EncoderClassifier.from_hparams(
        source=model_name,
        savedir=str(model_dir),
        run_opts={"device": "cpu"},
    )

    def embed(samples):
        with torch.inference_mode():
            waveform = torch.from_numpy(np.array(samples, dtype=np.float32))
            embedding = classifier.encode_batch(waveform.unsqueeze(0))
        return normalize(embedding.squeeze().cpu().numpy())

    return embed


@dataclass
class SpeakerSession:
    tracker: VoiceTracker
    lock: threading.RLock = field(default_factory=threading.RLock)
    last_used: float = field(default_factory=time.monotonic)
    # Voices in the latest turn, most speech first.
    turn: list[Voice] = field(default_factory=list)
    # Voices per name, in order of appearance, so "Andy #2" stays Andy #2.
    label_order: dict[str, list[Voice]] = field(default_factory=dict)
    # Times a name tool couldn't tell who was talking.
    unclear: int = 0


class SpeakerService:
    def __init__(self, repository: Repository, embed=None, settings=None):
        self.repository = repository
        self.settings = settings or SpeakerSettings()
        self.embed = embed or load_embedder()
        self.sessions: dict[str, SpeakerSession] = {}
        self.sessions_lock = threading.Lock()

    # Sessions

    def append_audio(self, session_id, segment_id, pcm):
        samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32_768
        session = self._session(session_id)
        with session.lock:
            session.tracker.append(segment_id, samples)

    def identify(self, session_id, segment_ids):
        """Who is speaking in a turn made of these segments."""
        session = self._session(session_id)
        with session.lock:
            tracker = session.tracker
            spoken, unknown_seconds = tracker.claim(segment_ids)
            present = [
                voice
                for position, (voice, _) in enumerate(spoken)
                if position == 0
                or any(
                    window.voice is voice and window.clean
                    for segment_id in segment_ids
                    if segment_id in tracker.segments
                    for window in tracker.segments[segment_id].windows
                )
            ]
            if not present and unknown_seconds == 0 and tracker.current:
                present = [tracker.current]

            for voice, _ in spoken:
                voice.turns.add(segment_ids[0])

            profiles = self.repository.speaker_profiles()
            for voice in present:
                self._match(session, voice, profiles)
            present = self._merge_same_person(session, present)
            session.turn = present

            speakers = self._describe(session, profiles)
            if not speakers and unknown_seconds > 0:
                speakers = [
                    {"label": GUEST, "name": None, "confidence": "unknown", "profile_id": None}
                ]
            return {
                "ok": True,
                "speakers": speakers,
                "ask_name_voice": self._voice_to_ask(
                    present, unknown_seconds, profiles
                ),
                "debug": self._debug(session, segment_ids, spoken, unknown_seconds),
            }

    def end_session(self, session_id):
        """The conversation is over: learn from it."""
        with self.sessions_lock:
            session = self.sessions.pop(session_id, None)
        if session is None:
            return {"ok": True, "voices": []}
        with session.lock:
            return {
                "ok": True,
                "voices": [self._learn(session, v) for v in session.tracker.voices],
                "merged_profiles": self._merge_split_profiles(),
            }

    def mark_name_asked(self, session_id, voice_index):
        """Saves the voice if it's new, so it's never asked again."""
        with self.sessions_lock:
            session = self.sessions.get(session_id)
        if session is None:
            return False
        with session.lock:
            voice = next(
                (v for v in session.tracker.voices if v.index == voice_index), None
            )
            if voice is None:
                return False
            if voice.profile_id is None:
                self._pin(
                    voice,
                    self.repository.create_speaker_profile(
                        None, voice.embedding, voice.pooled_seconds
                    ),
                )
            return self.repository.update_speaker_profile(
                voice.profile_id, name_asked=True
            )

    def list_profiles(self):
        return [
            {
                **{k: v for k, v in profile.items() if k != "samples"},
                "samples": len(profile["samples"]),
            }
            for profile in self.repository.speaker_profiles()
        ]

    def _session(self, session_id):
        now = time.monotonic()
        with self.sessions_lock:
            for key, session in list(self.sessions.items()):
                if now - session.last_used > SPEAKER_SESSION_IDLE_SECONDS:
                    del self.sessions[key]
            session = self.sessions.get(session_id)
            if session is None:
                session = SpeakerSession(VoiceTracker(self.embed, self.settings))
                self.sessions[session_id] = session
            session.last_used = now
            return session

    # Matching voices to profiles

    def _voice_embedding(self, session, voice):
        # Several short clips together say a lot more than any one of them, so
        # use them for matching until there's enough clean speech.
        for clean_only in (True, False):
            audio = session.tracker.audio_of(
                voice, self.settings.pooled_seconds, clean_only
            )
            if len(audio) >= self.settings.window_seconds * SAMPLE_RATE:
                return self.embed(audio), len(audio) / SAMPLE_RATE
        return voice.centroid, sum(w.seconds for w in voice.windows)

    def _match(self, session, voice, profiles):
        embedding, seconds = self._voice_embedding(session, voice)
        voice.embedding = embedding
        voice.pooled_seconds = seconds
        ranked = sorted(
            (
                (cosine(embedding, _profile_centroid(profile)), profile)
                for profile in profiles
                if profile["samples"]
            ),
            key=lambda item: -item[0],
        )
        voice.scores = [
            {"profile_id": p["id"], "name": p["name"], "score": round(s, 3)}
            for s, p in ranked
        ]
        by_id = {p["id"]: score for score, p in ranked}
        if voice.pinned:
            voice.score = by_id.get(voice.profile_id)
            return

        taken = {
            other.profile_id
            for other in session.tracker.voices
            if other is not voice and other.confidence == "confident"
        }
        profile, score, confidence = None, None, "unknown"
        if ranked:
            score, best = ranked[0]
            rival = next(
                (s for s, p in ranked[1:] if not _same_name(p["name"], best["name"])),
                -1.0,
            )
            if (
                score >= self.settings.confident
                and score - rival >= self.settings.profile_margin
            ):
                profile, confidence = best, "confident"
            else:
                # Someone else in the room is already known to be this person.
                candidates = [(s, p) for s, p in ranked if p["id"] not in taken]
                if candidates and candidates[0][0] >= self.settings.tentative:
                    # An unnamed profile may just be a poor recording of
                    # someone we know, so a close named one wins.
                    floor = max(
                        self.settings.tentative,
                        candidates[0][0] - self.settings.profile_margin,
                    )
                    score, profile = next(
                        ((s, p) for s, p in candidates if p["name"] and s >= floor),
                        candidates[0],
                    )
                    confidence = "tentative"

        # Don't let one weaker reading undo a confident match.
        if (
            voice.confidence == "confident"
            and confidence != "confident"
            and by_id.get(voice.profile_id, -1.0) >= self.settings.tentative
        ):
            voice.score = by_id[voice.profile_id]
            return

        voice.profile_id = profile["id"] if profile else None
        voice.confidence = confidence
        voice.score = score

    def _merge_same_person(self, session, present):
        kept = []
        for voice in present:
            twin = next(
                (
                    other
                    for other in session.tracker.voices
                    if other is not voice
                    and voice.profile_id is not None
                    and other.profile_id == voice.profile_id
                    and other.confidence == voice.confidence == "confident"
                ),
                None,
            )
            if twin is not None:
                session.tracker.merge(twin, voice)
                for voices in session.label_order.values():
                    if voice in voices:
                        voices.remove(voice)
                voice = twin
            if voice not in kept:
                kept.append(voice)
        return kept

    def _voice_to_ask(self, present, unknown_seconds, profiles):
        if len(present) != 1 or unknown_seconds > 0:
            return None
        voice = present[0]
        if voice.pooled_seconds < self.settings.min_naming_seconds:
            return None
        profile = _find(profiles, voice.profile_id)
        if profile and (profile["name"] is not None or profile["name_asked"]):
            return None
        if any(
            entry["name"] and entry["score"] >= self.settings.tentative
            for entry in voice.scores
        ):
            return None  # It may be someone we know.
        turns = len(voice.turns) + (profile["turns"] if profile else 0)
        return voice.index if turns >= self.settings.ask_after_turns else None

    # Labels

    def _describe(self, session, profiles):
        entries = []
        for voice in session.turn:
            profile = _find(profiles, voice.profile_id)
            entries.append((voice, profile["name"] if profile else None))

        bases = [name or GUEST for _, name in entries]
        speakers = []
        for (voice, name), base in zip(entries, bases):
            order = session.label_order.setdefault(base.casefold(), [])
            if voice not in order:
                order.append(voice)
            shared = sum(_same_name(base, other) for other in bases) > 1
            speakers.append(
                {
                    "label": f"{base} #{order.index(voice) + 1}" if shared else base,
                    "name": name,
                    "confidence": voice.confidence,
                    "profile_id": voice.profile_id,
                }
            )
        return speakers

    # Tools

    def set_user_name(self, arguments, session_id):
        name = _clean_name(arguments.get("name"))
        session, voice, problem = self._tool_speaker(session_id, "set_user_name")
        if problem:
            return problem

        with session.lock:
            profiles = self.repository.speaker_profiles()
            self._match(session, voice, profiles)
            current = _find(profiles, voice.profile_id)
            scores = {entry["profile_id"]: entry["score"] for entry in voice.scores}

            if current and _same_name(current["name"], name):
                self._pin(voice, current["id"])
                self.repository.update_speaker_profile(current["id"], name=name)
                return {"ok": True, "status": "already_named", "name": name}

            namesake = max(
                (p for p in profiles if _same_name(p["name"], name) and p["id"] in scores),
                key=lambda p: scores[p["id"]],
                default=None,
            )
            if namesake and self._voice_fits(voice, current, scores, namesake):
                self._link(voice, current, namesake)
                return {"ok": True, "status": "linked_to_existing", "name": name}

            if voice.confidence == "confident" and current:
                self.repository.update_speaker_profile(
                    current["id"], name=name, name_asked=True
                )
                self._pin(voice, current["id"])
                if current["name"] is None:
                    return {"ok": True, "status": "named", "name": name}
                return {
                    "ok": True,
                    "status": "renamed",
                    "name": name,
                    "old_name": current["name"],
                }

            if (
                voice.confidence == "tentative"
                or voice.pooled_seconds < self.settings.min_naming_seconds
            ):
                return self._speaker_unclear(session, "set_user_name")

            profile_id = self.repository.create_speaker_profile(
                name, voice.embedding, voice.pooled_seconds
            )
            self._pin(voice, profile_id)
            return {"ok": True, "status": "named", "name": name}

    def forget_user_name(self, session_id):
        session, voice, problem = self._tool_speaker(session_id, "forget_user_name")
        if problem:
            return problem

        with session.lock:
            profile = _find(self.repository.speaker_profiles(), voice.profile_id)
            if profile is None or profile["name"] is None:
                return {"ok": True, "status": "no_name_saved"}
            if voice.confidence != "confident":
                return self._speaker_unclear(session, "forget_user_name")
            self.repository.update_speaker_profile(
                profile["id"], name=None, name_asked=True
            )
            self._pin(voice, profile["id"])
            return {"ok": True, "status": "forgotten", "old_name": profile["name"]}

    def _tool_speaker(self, session_id, tool):
        """The one person who's talking, or why there isn't one."""
        with self.sessions_lock:
            session = self.sessions.get(session_id)
        if session is None:
            return None, None, _failure("no_speaker", "Their voice was not heard.", tool)
        if not session.turn:
            return None, None, self._speaker_unclear(session, tool)
        if len(session.turn) > 1:
            return (
                None,
                None,
                _failure(
                    "multiple_speakers",
                    "Several people were talking. Ask that person to say it "
                    "again on their own.",
                    tool,
                ),
            )
        return session, session.turn[0], None

    def _speaker_unclear(self, session, tool):
        session.unclear += 1
        if session.unclear > 1:
            return {
                "ok": False,
                "status": "speaker_unclear",
                "error": (
                    "Nothing was changed because their voice is still not clear "
                    "enough. Do not retry. Tell them you could not save it this "
                    "time and they can try again later."
                ),
            }
        return _failure(
            "speaker_unclear",
            "Their voice was not clear enough. Ask them to say it again in a "
            "full sentence.",
            tool,
        )

    def _voice_fits(self, voice, current, scores, namesake):
        score = scores[namesake["id"]]
        if score < self.settings.tentative:
            return False
        if current is None or current["name"] is None or voice.confidence != "confident":
            return True
        if score >= self.settings.confident:
            return True
        return score >= scores.get(current["id"], 0.0) - self.settings.switch_margin

    def _link(self, voice, current, namesake):
        """The voice belongs to `namesake`, not `current`."""
        if current and voice.confidence == "confident":
            if current["name"] is None:
                self._merge_profiles(namesake, current)
            else:
                self._return_misfiled_samples(current, namesake)
        self._pin(voice, namesake["id"])

    def _return_misfiled_samples(self, source, target):
        target_centroid = _profile_centroid(target)
        misfiled = []
        for sample in source["samples"]:
            rest = [s for s in source["samples"] if s is not sample]
            if not rest:
                continue
            own = _centroid(rest)
            embedding = np.array(sample["embedding"])
            if cosine(embedding, target_centroid) > cosine(embedding, own):
                misfiled.append(sample["id"])
        if misfiled and len(misfiled) < len(source["samples"]):
            self.repository.move_speaker_samples(misfiled, target["id"])

    def _pin(self, voice, profile_id):
        voice.profile_id = profile_id
        voice.confidence = "confident"
        voice.pinned = True

    # Learning

    def _learn(self, session, voice):
        report = {
            "voice": voice.index,
            "windows": len(voice.windows),
            "coherence": round(voice.coherence, 3),
        }
        audio = session.tracker.audio_of(voice)
        seconds = len(audio) / SAMPLE_RATE
        report["clean_seconds"] = round(seconds, 2)

        profiles = self.repository.speaker_profiles()
        self._match(session, voice, profiles)
        profile = _find(profiles, voice.profile_id)
        report |= {
            "profile_id": voice.profile_id,
            "confidence": voice.confidence,
            "scores": voice.scores,
        }
        anonymous = profile is None or profile["name"] is None
        if profile and (voice.confidence == "confident" or anonymous):
            self.repository.record_speaker_conversation(
                profile["id"], len(voice.turns)
            )

        if seconds < (
            self.settings.min_anonymous_seconds
            if anonymous
            else self.settings.min_learning_seconds
        ):
            return report | {"action": "skipped", "reason": "not enough clean speech"}
        if voice.coherence < self.settings.min_coherence:
            return report | {"action": "skipped", "reason": "sounds like more than one voice"}
        if voice.confidence == "tentative":
            return report | {"action": "skipped", "reason": "not sure who this is"}

        if profile is None:
            profile_id = self.repository.create_speaker_profile(
                None, voice.embedding, voice.pooled_seconds
            )
            self.repository.record_speaker_conversation(profile_id, len(voice.turns))
            return report | {"action": "created", "profile_id": profile_id}

        similarities = [
            cosine(voice.embedding, np.array(s["embedding"])) for s in profile["samples"]
        ]
        if similarities and max(similarities) >= self.settings.redundant:
            return report | {"action": "skipped", "reason": "nothing new"}
        self.repository.add_speaker_sample(
            profile["id"],
            voice.embedding,
            voice.pooled_seconds,
            replace_sample_id=(
                _most_redundant(profile["samples"])["id"]
                if len(profile["samples"]) >= SPEAKER_MAX_SAMPLES
                else None
            ),
        )
        return report | {"action": "reinforced"}

    def _merge_split_profiles(self):
        """One person can end up with two profiles: under the same name, or
        with one or both unnamed."""
        merged = []
        profiles = [p for p in self.repository.speaker_profiles() if p["samples"]]
        for index, first in enumerate(profiles):
            for second in profiles[index + 1 :]:
                keep, drop = (first, second) if first["name"] else (second, first)
                if (
                    (drop["name"] is None or _same_name(keep["name"], drop["name"]))
                    and cosine(_profile_centroid(keep), _profile_centroid(drop))
                    >= self.settings.confident
                ):
                    self._merge_profiles(keep, drop)
                    merged.append([keep["id"], drop["id"]])
                    return merged
        return merged

    def _merge_profiles(self, keep, drop):
        self.repository.merge_speaker_profiles(keep["id"], drop["id"])
        samples = keep["samples"] + drop["samples"]
        removed = []
        while len(samples) > SPEAKER_MAX_SAMPLES:
            victim = _most_redundant(samples)
            samples = [s for s in samples if s is not victim]
            removed.append(victim["id"])
        if removed:
            self.repository.delete_speaker_samples(removed)

    # Diagnostics

    def _debug(self, session, segment_ids, spoken, unknown_seconds):
        tracker = session.tracker
        return {
            "settings": asdict(self.settings),
            "unmatched_seconds": round(unknown_seconds, 2),
            "voices": [
                {
                    "voice": voice.index,
                    "turns": len(voice.turns),
                    "turn_seconds": round(seconds, 2),
                    "pooled_seconds": round(voice.pooled_seconds, 2),
                    "coherence": round(voice.coherence, 3),
                    "profile_id": voice.profile_id,
                    "confidence": voice.confidence,
                    "pinned": voice.pinned,
                    "scores": voice.scores,
                }
                for voice, seconds in spoken
            ],
            "segments": [
                {
                    "segment": segment.id,
                    "recorded_seconds": round(segment.raw_seconds, 2),
                    "speech_seconds": round(segment.seconds, 2),
                    "level_db": segment.level_db,
                    "windows": [
                        {
                            "start": round(w.start / SAMPLE_RATE, 2),
                            "end": round(w.end / SAMPLE_RATE, 2),
                            "voice": w.voice.index if w.voice else None,
                            "similarity": (
                                round(w.similarity, 3) if w.similarity is not None else None
                            ),
                            "clean": w.clean,
                            "reason": w.reason,
                        }
                        for w in segment.windows
                    ],
                }
                for segment_id in segment_ids
                if (segment := tracker.segments.get(segment_id))
            ],
        }


def _find(profiles, profile_id):
    return next((p for p in profiles if p["id"] == profile_id), None)


def _same_name(a, b):
    return a is not None and b is not None and a.casefold() == b.casefold()


def _centroid(samples):
    return normalize(np.mean([np.array(s["embedding"]) for s in samples], axis=0))


def _profile_centroid(profile):
    return _centroid(profile["samples"])


def _most_redundant(samples):
    embeddings = np.array([s["embedding"] for s in samples])
    similarity = embeddings @ embeddings.T
    np.fill_diagonal(similarity, -1.0)
    return samples[int(np.argmax(similarity.max(axis=1)))]


def _clean_name(value):
    name = re.sub(r"\s+", " ", value).strip(" .,!?") if isinstance(value, str) else ""
    name = re.sub(r"\s*#\d+$", "", name)
    if not name or len(name) > MAX_NAME_LENGTH or _same_name(name, GUEST):
        raise ValidationError("name must be the user's name, for example Sam.")
    return name.title() if name.islower() else name


def _failure(status, problem, tool):
    return {
        "ok": False,
        "status": status,
        "error": (
            f"Nothing was changed. {problem} Do not call {tool} again until "
            "they answer."
        ),
    }
