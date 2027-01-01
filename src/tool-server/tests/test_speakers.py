"""Speaker sessions and name tools, with synthetic voices instead of the model.

    uv run python -m unittest discover tests
"""

import os
import sys
import tempfile
import unittest
from datetime import timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))
_directory = tempfile.TemporaryDirectory()
os.environ["ATLAS_DATABASE_PATH"] = str(Path(_directory.name) / "test.db")

import numpy as np  # noqa: E402

from db import Base, engine  # noqa: E402
from repository import Repository  # noqa: E402
from speaker_service import SpeakerService  # noqa: E402
from speaker_voices import SAMPLE_RATE, normalize  # noqa: E402
from time_utils import now_utc  # noqa: E402

ANDY, PHILIP, SAM = 0, 1, 2


def embed(samples):
    """Fake audio encodes its speaker as a constant level: a voice is an axis,
    and a mix of voices is a mix of axes."""
    vector = np.zeros(8)
    for voice in range(8):
        vector[voice] = np.sum(np.abs(samples - _level(voice)) < 0.005)
    return normalize(vector)


def _level(voice):
    return 0.1 + 0.05 * voice


def audio(voice, seconds):
    level = np.full(int(seconds * SAMPLE_RATE), _level(voice))
    return (level * 32_768).astype("<i2").tobytes()


class SpeakerTests(unittest.TestCase):
    def setUp(self):
        Base.metadata.drop_all(engine)
        self.repository = Repository()
        self.repository.initialize()
        self.service = SpeakerService(self.repository, embed)
        self.segment = 0

    def say(self, session, *parts):
        self.segment += 1
        for voice, seconds in parts:
            self.service.append_audio(session, self.segment, audio(voice, seconds))
        return self.service.identify(session, [self.segment])

    def name(self, session, name):
        return self.service.set_user_name({"name": name}, session)

    def enroll(self, voice, name, session="enroll"):
        self.say(session, (voice, 5))
        result = self.name(session, name)
        self.service.end_session(session)
        return result

    def add_profile(self, name, **weights):
        vector = np.zeros(8)
        for voice, weight in weights.items():
            vector[int(voice[1:])] = weight
        return self.repository.create_speaker_profile(name, normalize(vector), 5.0)

    def labels(self, result):
        return [speaker["label"] for speaker in result["speakers"]]

    def names(self):
        return [profile["name"] for profile in self.service.list_profiles()]

    # Voices

    def test_two_people_in_one_clip_are_told_apart_and_learned_separately(self):
        result = self.say("a", (ANDY, 8), (PHILIP, 6))
        self.assertEqual(self.labels(result), ["Guest #1", "Guest #2"])

        report = self.service.end_session("a")
        self.assertEqual([v["action"] for v in report["voices"]], ["created", "created"])
        for profile in self.repository.speaker_profiles():
            self.assertGreater(max(profile["samples"][0]["embedding"]), 0.99)

    def test_one_short_window_never_becomes_a_new_voice(self):
        self.enroll(ANDY, "Andy")
        self.say("a", (ANDY, 4))
        result = self.say("a", (PHILIP, 2))
        self.assertEqual(result["speakers"][0]["confidence"], "unknown")
        self.assertEqual(len(self.service.end_session("a")["voices"]), 1)
        self.assertEqual(self.names(), ["Andy"])

    def test_the_wake_word_alone_does_not_split_a_voice(self):
        self.say("a", (PHILIP, 0.6))
        self.say("a", (ANDY, 4))
        self.assertEqual(len(self.service.end_session("a")["voices"]), 1)

    def test_a_mixed_voice_is_not_learned(self):
        self.say("a", (ANDY, 5))
        voice = self.service.sessions["a"].tracker.voices[0]
        voice.windows[-1].embedding = normalize(np.eye(8)[PHILIP])
        report = self.service.end_session("a")["voices"][0]
        self.assertEqual(report["reason"], "sounds like more than one voice")
        self.assertEqual(self.names(), [])

    def test_short_clips_add_up_to_a_match(self):
        self.enroll(ANDY, "Andy")
        # The first clip is a poor recording; the next ones are clear.
        self.say("a", (SAM, 0.3), (ANDY, 0.3))
        for _ in range(4):
            result = self.say("a", (ANDY, 1.2))
        self.assertEqual(result["speakers"][0]["confidence"], "confident")
        self.assertGreater(result["debug"]["voices"][0]["scores"][0]["score"], 0.95)
        self.assertEqual(
            self.service.end_session("a")["voices"][0]["reason"],
            "not enough clean speech",
        )

    def test_silence_keeps_the_current_speaker(self):
        self.enroll(ANDY, "Andy")
        self.say("a", (ANDY, 4))
        self.assertEqual(self.labels(self.service.identify("a", [999])), ["Andy"])

    def test_identifying_a_segment_twice_is_harmless(self):
        self.say("a", (ANDY, 4))
        first = self.segment
        self.say("a", (ANDY, 3))
        result = self.service.identify("a", [first, self.segment])
        self.assertEqual(len(result["speakers"]), 1)
        self.assertEqual(self.service.end_session("a")["voices"][0]["clean_seconds"], 7.0)

    def test_tentative_match_uses_the_name_but_does_not_learn(self):
        self.add_profile("Andy", v0=0.4, v5=0.9)
        result = self.say("a", (ANDY, 5))
        self.assertEqual(result["speakers"][0]["confidence"], "tentative")
        self.assertEqual(self.labels(result), ["Andy"])
        self.assertEqual(
            self.service.end_session("a")["voices"][0]["reason"], "not sure who this is"
        )

    # set_user_name

    def test_names_a_new_voice(self):
        self.assertEqual(self.enroll(SAM, "sam"), {"ok": True, "status": "named", "name": "Sam"})
        self.assertEqual(self.labels(self.say("b", (SAM, 3))), ["Sam"])

    def test_renames_on_a_strong_match(self):
        self.enroll(ANDY, "Andrew")
        self.say("b", (ANDY, 4))
        result = self.name("b", "Andy")
        self.assertEqual((result["status"], result["old_name"]), ("renamed", "Andrew"))
        self.assertEqual(self.names(), ["Andy"])

    def test_weak_match_changes_nothing(self):
        self.add_profile("Philip", v0=0.4, v5=0.9)
        self.say("a", (ANDY, 5))
        result = self.name("a", "Andy")
        self.assertEqual((result["ok"], result["status"]), (False, "speaker_unclear"))
        self.assertEqual(self.names(), ["Philip"])

    def test_links_to_the_existing_profile_and_returns_misfiled_samples(self):
        andy = self.add_profile("Andy", v0=1.0, v5=0.8)
        philip = self.add_profile("Philip", v1=1.0)
        for _ in range(3):
            self.repository.add_speaker_sample(philip, normalize(np.eye(8)[ANDY]), 5.0)
        # Philip's profile is mostly Andy's voice, so it wins at first.
        self.assertEqual(self.labels(self.say("a", (ANDY, 5))), ["Philip"])

        self.assertEqual(self.name("a", "Andy")["status"], "linked_to_existing")
        self.assertEqual(self.names(), ["Andy", "Philip"])
        self.assertEqual(self.labels(self.say("a", (ANDY, 3))), ["Andy"])
        self.assertEqual(andy, 1)

    def test_two_people_can_share_a_name(self):
        self.enroll(ANDY, "Andy")
        self.assertEqual(self.enroll(SAM, "Andy", session="b")["status"], "named")
        self.assertEqual(self.names(), ["Andy", "Andy"])

        result = self.say("c", (SAM, 6), (ANDY, 4))
        self.assertEqual(self.labels(result), ["Andy #1", "Andy #2"])
        # Numbers follow the voice, not who spoke most.
        result = self.say("c", (ANDY, 6), (SAM, 4))
        self.assertEqual(self.labels(result), ["Andy #2", "Andy #1"])
        self.assertEqual(self.labels(self.say("c", (ANDY, 3))), ["Andy"])

    def test_several_people_must_repeat_it_one_at_a_time(self):
        self.enroll(ANDY, "Andy")
        self.say("b", (ANDY, 5), (SAM, 4))
        self.assertEqual(self.name("b", "Sam")["status"], "multiple_speakers")
        self.assertEqual(self.names(), ["Andy"])
        self.say("b", (SAM, 3))
        self.assertEqual(self.name("b", "Sam")["status"], "named")
        self.assertEqual(self.names(), ["Andy", "Sam"])

    def test_gives_up_after_a_second_unclear_attempt(self):
        self.add_profile("Philip", v0=0.4, v5=0.9)
        self.say("a", (ANDY, 5))
        self.assertIn("full sentence", self.name("a", "Andy")["error"])
        self.assertIn("Do not retry", self.name("a", "Andy")["error"])

    def test_an_unknown_session_changes_nothing(self):
        self.assertEqual(self.name("nobody", "Sam")["status"], "no_speaker")

    def test_split_profiles_with_one_name_are_merged(self):
        self.add_profile("Andy", v0=1.0, v5=0.9)
        self.add_profile("Andy", v0=1.0, v6=0.9)
        self.say("a", (ANDY, 5))
        self.assertEqual(len(self.service.end_session("a")["merged_profiles"]), 1)
        self.assertEqual(self.names(), ["Andy"])

    # Forgetting and asking

    def familiar_guest(self):
        for index in range(2):
            self.assertIsNone(self.say(f"visit-{index}", (SAM, 2))["ask_name_voice"])
            self.service.end_session(f"visit-{index}")

    def test_turns_add_up_across_short_conversations(self):
        self.familiar_guest()
        self.assertEqual(self.service.list_profiles()[0]["turns"], 2)
        voice = self.say("a", (SAM, 2))["ask_name_voice"]
        self.assertTrue(self.service.mark_name_asked("a", voice))
        self.assertIsNone(self.say("a", (SAM, 2))["ask_name_voice"])
        self.service.end_session("a")
        self.assertIsNone(self.say("b", (SAM, 2))["ask_name_voice"])
        self.assertEqual(self.names(), [None])

    def test_a_short_clip_does_not_teach_a_named_voice(self):
        self.enroll(ANDY, "Andy")
        self.say("a", (ANDY, 2))
        self.assertEqual(
            self.service.end_session("a")["voices"][0]["reason"],
            "not enough clean speech",
        )

    def test_a_poor_unnamed_duplicate_does_not_hide_a_known_person(self):
        self.add_profile(None, v0=0.45, v5=0.89)
        self.add_profile("Andy", v0=0.42, v6=0.91)
        for _ in range(4):
            result = self.say("a", (ANDY, 2))
            self.assertEqual(self.labels(result), ["Andy"])
            self.assertIsNone(result["ask_name_voice"])

    def test_an_unnamed_duplicate_is_merged_into_the_named_profile(self):
        self.add_profile(None, v0=1.0, v5=0.9)
        self.add_profile("Andy", v0=1.0, v6=0.9)
        self.say("a", (ANDY, 5))
        self.assertEqual(len(self.service.end_session("a")["merged_profiles"]), 1)
        self.assertEqual(self.names(), ["Andy"])

    def test_asks_a_new_voice_on_its_third_turn_and_remembers_the_no(self):
        for _ in range(2):
            self.assertIsNone(self.say("a", (SAM, 1.2))["ask_name_voice"])
        voice = self.say("a", (SAM, 1.2))["ask_name_voice"]
        self.assertIsNotNone(voice)
        self.assertEqual(self.names(), [])
        self.assertTrue(self.service.mark_name_asked("a", voice))
        self.assertIsNone(self.say("a", (SAM, 1.2))["ask_name_voice"])
        self.service.end_session("a")

        for _ in range(4):
            self.assertIsNone(self.say("b", (SAM, 3))["ask_name_voice"])
        self.assertEqual(self.names(), [None])

    def test_answering_the_question_names_that_voice(self):
        for _ in range(3):
            voice = self.say("a", (SAM, 2))["ask_name_voice"]
        self.service.mark_name_asked("a", voice)
        self.say("a", (SAM, 0.6))
        self.assertEqual(self.name("a", "Sam")["status"], "named")
        self.assertEqual(self.names(), ["Sam"])

    def test_an_answer_can_link_to_a_profile_that_was_not_recognized(self):
        self.add_profile("Sam", v2=0.34, v5=0.94)
        for _ in range(3):
            voice = self.say("a", (SAM, 2))["ask_name_voice"]
        self.assertIsNotNone(voice)
        self.service.mark_name_asked("a", voice)
        # The next clip sounds a little more like the saved profile.
        self.repository.add_speaker_sample(1, normalize(np.eye(8)[SAM]), 2.0)
        self.say("a", (SAM, 2))
        self.assertEqual(self.name("a", "Sam")["status"], "linked_to_existing")
        self.assertEqual(self.names(), ["Sam"])

    def test_a_second_person_gets_their_own_three_turns(self):
        self.enroll(ANDY, "Andy")
        for _ in range(4):
            self.assertIsNone(self.say("a", (ANDY, 3))["ask_name_voice"])
        asks = [self.say("a", (SAM, 4))["ask_name_voice"] for _ in range(3)]
        self.assertEqual([ask is not None for ask in asks], [False, False, True])

    def test_a_continued_turn_counts_once(self):
        self.say("a", (SAM, 3))
        first = self.segment
        self.say("a", (SAM, 3))
        self.service.identify("a", [self.segment, self.segment + 1])
        self.assertIsNone(self.service.identify("a", [first])["ask_name_voice"])

    def test_does_not_ask_someone_it_may_know(self):
        self.add_profile("Andy", v0=0.4, v5=0.9)
        for _ in range(4):
            self.assertIsNone(self.say("a", (ANDY, 3))["ask_name_voice"])

    def test_asking_an_unknown_voice_or_session_is_refused(self):
        self.assertFalse(self.service.mark_name_asked("nobody", 0))
        self.say("a", (SAM, 3))
        self.assertFalse(self.service.mark_name_asked("a", 9))

    def test_does_not_ask_while_several_people_talk(self):
        self.familiar_guest()
        self.assertIsNone(self.say("a", (SAM, 5), (ANDY, 4))["ask_name_voice"])

    def test_forgetting_keeps_the_voice_and_never_asks_again(self):
        self.familiar_guest()
        self.say("a", (SAM, 4))
        self.name("a", "Sam")
        self.assertEqual(self.service.forget_user_name("a")["status"], "forgotten")
        self.assertEqual(self.service.forget_user_name("a")["status"], "no_name_saved")
        self.service.end_session("a")

        result = self.say("b", (SAM, 4))
        self.assertEqual(self.labels(result), ["Guest"])
        self.assertEqual(result["speakers"][0]["confidence"], "confident")
        self.assertIsNone(result["ask_name_voice"])

    def test_cleanup_keeps_voices_that_were_asked(self):
        asked = self.add_profile(None, v0=1.0)
        self.add_profile(None, v1=1.0)
        self.repository.update_speaker_profile(asked, name_asked=True)
        later = now_utc() + timedelta(days=2)
        self.assertEqual(self.repository.delete_stale_anonymous_profiles(later), 1)
        self.assertEqual([p["id"] for p in self.service.list_profiles()], [asked])


if __name__ == "__main__":
    unittest.main()
