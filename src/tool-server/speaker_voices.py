"""Splits a conversation's audio into voices.

Audio arrives in segments (one per recording). Each segment is reduced to its
speech and embedded in short overlapping windows as it streams in. When a turn
claims its segments, the windows are sorted into voices that persist for the
whole conversation. Short windows only sort speech; who a voice belongs to is
decided from its pooled audio (see speaker_service.py).
"""

import math
from dataclasses import dataclass, field

import numpy as np

from config import SpeakerSettings

SAMPLE_RATE = 16_000
FRAME = SAMPLE_RATE // 50


def normalize(vector):
    norm = np.linalg.norm(vector)
    return vector / norm if norm > 0 else vector


def cosine(a, b):
    return float(np.dot(a, b))


@dataclass
class Window:
    segment_id: int
    start: int
    end: int
    embedding: np.ndarray
    voice: "Voice | None" = None
    similarity: float | None = None
    # Clearly one voice: good enough to learn from.
    clean: bool = False
    reason: str = ""

    @property
    def seconds(self):
        return (self.end - self.start) / SAMPLE_RATE

    def overlaps(self, other):
        return (
            self.segment_id == other.segment_id
            and self.start < other.end
            and other.start < self.end
        )


class Segment:
    def __init__(self, segment_id, embed, settings: SpeakerSettings):
        self.id = segment_id
        self.embed = embed
        self.settings = settings
        self.windows: list[Window] = []
        self.claimed = False
        self.raw_seconds = 0.0
        self._pending = np.zeros(0, dtype=np.float32)
        self._levels: list[float] = []
        self._hangover = 0
        self._speech: list[np.ndarray] = []
        self._speech_samples = 0

    @property
    def seconds(self):
        return self._speech_samples / SAMPLE_RATE

    @property
    def speech(self):
        if len(self._speech) > 1:
            self._speech = [np.concatenate(self._speech)]
        return self._speech[0] if self._speech else np.zeros(0, dtype=np.float32)

    @property
    def level_db(self):
        speech = self.speech
        if not len(speech):
            return None
        return round(20 * math.log10(float(np.sqrt(np.mean(speech**2))) + 1e-9), 1)

    def append(self, samples):
        self.raw_seconds += len(samples) / SAMPLE_RATE
        audio = np.concatenate([self._pending, samples])
        count = len(audio) // FRAME
        self._pending = audio[count * FRAME :]
        for index in range(count):
            self._append_frame(audio[index * FRAME : (index + 1) * FRAME])

        size = int(self.settings.window_seconds * SAMPLE_RATE)
        hop = int(self.settings.hop_seconds * SAMPLE_RATE)
        start = self.windows[-1].start + hop if self.windows else 0
        while self._speech_samples >= start + size:
            self._add_window(start, start + size)
            start += hop

    def _append_frame(self, frame):
        level = float(np.sqrt(np.mean(frame**2)))
        self._levels.append(level)
        threshold = max(
            self.settings.speech_level_floor,
            self.settings.speech_level_ratio * float(np.percentile(self._levels[-500:], 95)),
        )
        if level >= threshold:
            self._hangover = self.settings.speech_hangover_frames
        elif self._hangover > 0:
            self._hangover -= 1
        else:
            return
        self._speech.append(frame)
        self._speech_samples += len(frame)

    def finish(self):
        """Covers the tail that didn't fill a whole window."""
        total = self._speech_samples
        covered = self.windows[-1].end if self.windows else 0
        minimum = int(self.settings.min_window_seconds * SAMPLE_RATE)
        if total - covered < minimum:
            return
        size = int(self.settings.window_seconds * SAMPLE_RATE)
        self._add_window(max(0, total - size), total)

    def _add_window(self, start, end):
        self.windows.append(
            Window(self.id, start, end, self.embed(self.speech[start:end]))
        )

    def audio_of(self, voice, clean_only):
        """Speech covered only by (clean) windows of `voice`."""

        def usable(window):
            return window.voice is voice and (window.clean or not clean_only)

        keep = np.zeros(self._speech_samples, dtype=bool)
        for window in self.windows:
            if usable(window):
                keep[window.start : window.end] = True
        for window in self.windows:
            if not usable(window):
                keep[window.start : window.end] = False
        return self.speech[keep]


@dataclass(eq=False)
class Voice:
    index: int
    windows: list[Window] = field(default_factory=list)
    # Who this is, as decided by the service.
    profile_id: int | None = None
    confidence: str = "unknown"
    pinned: bool = False
    score: float | None = None
    scores: list[dict] = field(default_factory=list)
    embedding: np.ndarray | None = None
    pooled_seconds: float = 0.0
    # First segment of each turn this voice spoke in. A continued turn is
    # identified again with more segments, but still counts once.
    turns: set[int] = field(default_factory=set)

    @property
    def centroid(self):
        clean = [w for w in self.windows if w.clean] or self.windows
        return normalize(sum(w.embedding * w.seconds for w in clean))

    def similarity(self, window):
        """How well `window` fits this voice. Overlapping windows share audio,
        so they'd make the seconds around a speaker change look like a match."""
        clean = [w for w in self.windows if w.clean and w is not window]
        apart = [w for w in clean if not w.overlaps(window)]
        others = apart or clean or self.windows
        return cosine(window.embedding, normalize(sum(w.embedding for w in others)))

    @property
    def coherence(self):
        """The worst fit among the voice's clean windows. Low means the voice
        is probably more than one person."""
        clean = [w for w in self.windows if w.clean]
        fits = [
            self.similarity(w)
            for w in clean
            if any(not w.overlaps(other) for other in clean if other is not w)
        ]
        return min(fits, default=1.0)


class VoiceTracker:
    """The voices heard so far in one conversation."""

    def __init__(self, embed, settings: SpeakerSettings):
        self.embed = embed
        self.settings = settings
        self.segments: dict[int, Segment] = {}
        self.voices: list[Voice] = []
        self.unassigned: list[Window] = []
        self.current: Voice | None = None

    def append(self, segment_id, samples):
        segment = self.segments.get(segment_id)
        if segment is None:
            segment = Segment(segment_id, self.embed, self.settings)
            self.segments[segment_id] = segment
        if not segment.claimed:
            segment.append(samples)

    def claim(self, segment_ids):
        """Sorts the segments' windows into voices. Returns the seconds of
        speech per voice in these segments, most first, and the seconds that
        fit no known voice."""
        segments = [self.segments[i] for i in segment_ids if i in self.segments]
        for segment in segments:
            if segment.claimed:
                continue
            segment.claimed = True
            segment.finish()
            for window in segment.windows:
                self._assign(window)
            self._form_voices()

        spoken: dict[Voice, float] = {}
        unknown = 0.0
        for segment in segments:
            for window in segment.windows:
                if window.voice is None:
                    unknown += window.seconds
                else:
                    spoken[window.voice] = spoken.get(window.voice, 0) + window.seconds
        ranked = sorted(spoken.items(), key=lambda item: -item[1])
        if ranked:
            self.current = ranked[0][0]
        return ranked, unknown

    def _assign(self, window):
        if not self.voices:
            self._add(window, self._new_voice(), None, True, "first voice")
            return

        # A voice heard only in short clips (often just the wake word) is too
        # vague to compare against, so the first real speech defines it.
        if len(self.voices) == 1 and not self._is_short(window):
            only = self.voices[0]
            if all(self._is_short(w) for w in only.windows):
                for earlier in only.windows:
                    earlier.clean = False
                self._add(window, only, None, True, "first full window")
                return

        ranked = sorted(
            ((v.similarity(window), v) for v in self.voices),
            key=lambda item: -item[0],
        )
        best_similarity, best = ranked[0]
        runner_up = ranked[1][0] if len(ranked) > 1 else -1.0
        margin = best_similarity - runner_up

        if self._is_short(window):
            current = self.current or best
            current_similarity = current.similarity(window)
            if best_similarity - current_similarity < self.settings.switch_margin:
                self._add(window, current, current_similarity, False, "too short, kept speaker")
            else:
                self._add(window, best, best_similarity, False, "short but clearly closer")
        elif best_similarity >= self.settings.same_voice:
            clean = margin >= self.settings.voice_margin
            self._add(window, best, best_similarity, clean, "match" if clean else "close call")
        elif best_similarity < self.settings.new_voice:
            window.similarity = best_similarity
            window.reason = "unlike known voices"
            self.unassigned.append(window)
        else:
            self._add(window, best, best_similarity, False, "weak match")

    def _is_short(self, window):
        return window.seconds < self.settings.window_seconds

    def _form_voices(self):
        """A new voice needs several unlike-anyone windows that agree."""
        while True:
            group = self._largest_group()
            if len(group) < self.settings.new_voice_windows:
                return
            voice = self._new_voice()
            for window in group:
                self.unassigned.remove(window)
                self._add(window, voice, None, True, "new voice")

    def _largest_group(self):
        best: list[Window] = []
        for seed in self.unassigned:
            group = [
                w
                for w in self.unassigned
                if w is seed or cosine(w.embedding, seed.embedding) >= self.settings.same_voice
            ]
            if len(group) > len(best):
                best = group
        return best

    def _new_voice(self):
        voice = Voice(index=max((v.index for v in self.voices), default=-1) + 1)
        self.voices.append(voice)
        return voice

    def _add(self, window, voice, similarity, clean, reason):
        window.voice = voice
        window.similarity = similarity
        window.clean = clean
        window.reason = reason
        voice.windows.append(window)

    def merge(self, keep: Voice, drop: Voice):
        for window in drop.windows:
            window.voice = keep
        keep.windows.extend(drop.windows)
        keep.turns |= drop.turns
        self.voices.remove(drop)
        if self.current is drop:
            self.current = keep

    def audio_of(self, voice, max_seconds=None, clean_only=True):
        parts = [
            s.audio_of(voice, clean_only)
            for s in self.segments.values()
            if s.claimed
        ]
        audio = np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32)
        if max_seconds is not None:
            audio = audio[-int(max_seconds * SAMPLE_RATE) :]
        return audio
