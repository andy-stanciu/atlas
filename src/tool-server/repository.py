import json
from sqlalchemy import select, update, delete
from db import Base, Session, engine
from models import (
    ReminderRow,
    ReminderStatus,
    SequenceRow,
    SequenceStatus,
    SpeakerProfileRow,
    SpeakerSampleRow,
    SpeechItemRow,
    SpeechKind,
    SpeechStatus,
)
from recurrence import next_occurrence
from time_utils import now_utc, to_storage, from_storage, TIMEZONE


class Repository:
    def initialize(self):
        Base.metadata.create_all(engine)
        with Session.begin() as session:
            session.execute(
                update(SequenceRow)
                .where(SequenceRow.status == SequenceStatus.EXECUTING)
                .values(status=SequenceStatus.SCHEDULED, error=None)
            )
            session.execute(
                update(SpeechItemRow)
                .where(SpeechItemRow.status == SpeechStatus.ACTIVE)
                .values(status=SpeechStatus.QUEUED, activated_at_utc=None)
            )

    def create_reminder(self, text, scheduled_for, sequence_id=None, recurrence=None):
        now = to_storage(now_utc())
        with Session.begin() as session:
            row = ReminderRow(
                text=text,
                scheduled_for_utc=to_storage(scheduled_for),
                status=ReminderStatus.SCHEDULED,
                sequence_id=sequence_id,
                recurrence_json=json.dumps(recurrence) if recurrence else None,
                created_at_utc=now,
            )
            session.add(row)
            session.flush()
            return row.id

    def list_reminders(self):
        with Session() as session:
            return session.scalars(
                select(ReminderRow)
                .where(ReminderRow.status == ReminderStatus.SCHEDULED)
                .order_by(ReminderRow.scheduled_for_utc)
            ).all()

    def cancel_reminder(self, reminder_id):
        with Session.begin() as session:
            result = session.execute(
                update(ReminderRow)
                .where(
                    ReminderRow.id == reminder_id,
                    ReminderRow.status == ReminderStatus.SCHEDULED,
                )
                .values(status=ReminderStatus.CANCELLED)
            )
            return result.rowcount == 1

    def claim_due_reminder(self, now):
        with Session.begin() as session:
            row = session.scalars(
                select(ReminderRow)
                .where(
                    ReminderRow.status == ReminderStatus.SCHEDULED,
                    ReminderRow.scheduled_for_utc <= to_storage(now),
                )
                .order_by(ReminderRow.scheduled_for_utc, ReminderRow.id)
                .limit(1)
            ).first()
            if row is None:
                return None
            result = session.execute(
                update(ReminderRow)
                .where(
                    ReminderRow.id == row.id,
                    ReminderRow.status == ReminderStatus.SCHEDULED,
                )
                .values(status=ReminderStatus.ACTIVE, activated_at_utc=to_storage(now))
            )
            return (row.id, row.text) if result.rowcount == 1 else None

    def activate_reminder(self, reminder_id):
        now = to_storage(now_utc())
        with Session.begin() as session:
            result = session.execute(
                update(ReminderRow)
                .where(
                    ReminderRow.id == reminder_id,
                    ReminderRow.status == ReminderStatus.SCHEDULED,
                )
                .values(status=ReminderStatus.ACTIVE, activated_at_utc=now)
            )
            return result.rowcount == 1

    def create_sequence(self, actions, scheduled_for, recurrence=None):
        now = to_storage(now_utc())
        with Session.begin() as session:
            row = SequenceRow(
                actions_json=json.dumps(actions),
                scheduled_for_utc=to_storage(scheduled_for),
                status=SequenceStatus.SCHEDULED,
                recurrence_json=json.dumps(recurrence) if recurrence else None,
                created_at_utc=now,
            )
            session.add(row)
            session.flush()
            return row.id

    def list_sequences(self):
        with Session() as session:
            return session.scalars(
                select(SequenceRow)
                .where(SequenceRow.status == SequenceStatus.SCHEDULED)
                .order_by(SequenceRow.scheduled_for_utc, SequenceRow.id)
            ).all()

    def cancel_sequence(self, sequence_id):
        with Session.begin() as session:
            result = session.execute(
                update(SequenceRow)
                .where(
                    SequenceRow.id == sequence_id,
                    SequenceRow.status == SequenceStatus.SCHEDULED,
                )
                .values(status=SequenceStatus.CANCELLED)
            )
            return result.rowcount == 1

    def claim_due_sequence(self, now):
        with Session.begin() as session:
            row = session.scalars(
                select(SequenceRow)
                .where(
                    SequenceRow.status == SequenceStatus.SCHEDULED,
                    SequenceRow.scheduled_for_utc <= to_storage(now),
                )
                .order_by(SequenceRow.scheduled_for_utc, SequenceRow.id)
                .limit(1)
            ).first()
            if row is None:
                return None
            result = session.execute(
                update(SequenceRow)
                .where(
                    SequenceRow.id == row.id,
                    SequenceRow.status == SequenceStatus.SCHEDULED,
                )
                .values(status=SequenceStatus.EXECUTING)
            )
            return (
                (row.id, json.loads(row.actions_json)) if result.rowcount == 1 else None
            )

    def finish_sequence(self, sequence_id, error=None):
        with Session.begin() as session:
            row = session.get(SequenceRow, sequence_id)
            if row is None:
                return

            if error is None and row.recurrence_json:
                rule = json.loads(row.recurrence_json)
                anchor_local = from_storage(row.scheduled_for_utc).astimezone(TIMEZONE)
                next_local = next_occurrence(rule, anchor_local)
                session.execute(
                    update(SequenceRow)
                    .where(SequenceRow.id == sequence_id)
                    .values(
                        status=SequenceStatus.SCHEDULED,
                        scheduled_for_utc=to_storage(next_local),
                        completed_at_utc=to_storage(now_utc()),
                        error=None,
                    )
                )
                return

            session.execute(
                update(SequenceRow)
                .where(SequenceRow.id == sequence_id)
                .values(
                    status=SequenceStatus.FAILED if error else SequenceStatus.COMPLETED,
                    completed_at_utc=to_storage(now_utc()),
                    error=error,
                )
            )

    def enqueue_speech(self, kind, text, reminder_id=None):
        with Session.begin() as session:
            session.add(
                SpeechItemRow(
                    kind=kind,
                    status=SpeechStatus.QUEUED,
                    text=text,
                    reminder_id=reminder_id,
                    created_at_utc=to_storage(now_utc()),
                )
            )

    def next_speech(self):
        now = to_storage(now_utc())
        with Session.begin() as session:
            row = session.scalars(
                select(SpeechItemRow)
                .where(SpeechItemRow.status == SpeechStatus.ACTIVE)
                .order_by(SpeechItemRow.id)
                .limit(1)
            ).first()

            if row is None:
                row = session.scalars(
                    select(SpeechItemRow)
                    .where(SpeechItemRow.status == SpeechStatus.QUEUED)
                    .order_by(SpeechItemRow.created_at_utc, SpeechItemRow.id)
                    .limit(1)
                ).first()
                if row is not None:
                    row.status = SpeechStatus.ACTIVE
                    row.activated_at_utc = now

            if row is None:
                return None

            return {
                "id": row.id,
                "kind": row.kind,
                "text": row.text,
                "reminder_id": row.reminder_id,
            }

    def deliver_announcement(self, speech_id):
        with Session.begin() as session:
            result = session.execute(
                update(SpeechItemRow)
                .where(
                    SpeechItemRow.id == speech_id,
                    SpeechItemRow.kind == SpeechKind.ANNOUNCEMENT,
                    SpeechItemRow.status == SpeechStatus.ACTIVE,
                )
                .values(
                    status=SpeechStatus.DELIVERED,
                    delivered_at_utc=to_storage(now_utc()),
                )
            )
            return result.rowcount == 1

    def acknowledge_active_reminder(self):
        now = to_storage(now_utc())
        with Session.begin() as session:
            item = session.scalars(
                select(SpeechItemRow)
                .where(
                    SpeechItemRow.kind == SpeechKind.REMINDER,
                    SpeechItemRow.status == SpeechStatus.ACTIVE,
                )
                .order_by(SpeechItemRow.id)
                .limit(1)
            ).first()

            if item is None:
                return None

            item.status = SpeechStatus.ACKNOWLEDGED
            item.acknowledged_at_utc = now

            reminder = session.get(ReminderRow, item.reminder_id)
            if reminder is None or reminder.status != ReminderStatus.ACTIVE:
                return None

            if reminder.recurrence_json:
                rule = json.loads(reminder.recurrence_json)
                anchor_local = from_storage(reminder.scheduled_for_utc).astimezone(
                    TIMEZONE
                )
                next_local = next_occurrence(rule, anchor_local)
                reminder.status = ReminderStatus.SCHEDULED
                reminder.scheduled_for_utc = to_storage(next_local)
                reminder.activated_at_utc = None
                reminder.acknowledged_at_utc = now
            else:
                reminder.status = ReminderStatus.ACKNOWLEDGED
                reminder.acknowledged_at_utc = now

            return reminder.id

    def expire_stale_recurring_reminders(self, now):
        now_local = now.astimezone(TIMEZONE)
        superseded = 0

        with Session.begin() as session:
            rows = session.scalars(
                select(ReminderRow).where(
                    ReminderRow.status == ReminderStatus.ACTIVE,
                    ReminderRow.recurrence_json.is_not(None),
                )
            ).all()

            for reminder in rows:
                rule = json.loads(reminder.recurrence_json)
                anchor_local = from_storage(reminder.scheduled_for_utc).astimezone(
                    TIMEZONE
                )
                next_local = next_occurrence(rule, anchor_local)

                if next_local > now_local:
                    continue

                item = session.scalars(
                    select(SpeechItemRow)
                    .where(
                        SpeechItemRow.reminder_id == reminder.id,
                        SpeechItemRow.status == SpeechStatus.ACTIVE,
                    )
                    .limit(1)
                ).first()
                if item is not None:
                    item.status = SpeechStatus.ACKNOWLEDGED
                    item.acknowledged_at_utc = to_storage(now)

                reminder.status = ReminderStatus.SCHEDULED
                reminder.scheduled_for_utc = to_storage(next_local)
                reminder.activated_at_utc = None
                reminder.acknowledged_at_utc = None
                superseded += 1

        return superseded

    def speaker_profiles(self):
        with Session() as session:
            rows = session.scalars(
                select(SpeakerProfileRow).order_by(SpeakerProfileRow.id)
            ).all()
            return [
                {
                    "id": row.id,
                    "name": row.name,
                    "name_asked": row.name_asked,
                    "conversations": row.conversations,
                    "turns": row.turns,
                    "samples": [
                        {
                            "id": sample.id,
                            "embedding": json.loads(sample.embedding_json),
                            "duration_seconds": sample.duration_seconds,
                        }
                        for sample in sorted(row.samples, key=lambda s: s.id)
                    ],
                }
                for row in rows
            ]

    def create_speaker_profile(self, name, embedding, duration_seconds):
        now = to_storage(now_utc())
        with Session.begin() as session:
            row = SpeakerProfileRow(
                name=name,
                name_asked=name is not None,
                created_at_utc=now,
                updated_at_utc=now,
            )
            row.samples.append(_speaker_sample(embedding, duration_seconds, now))
            session.add(row)
            session.flush()
            return row.id

    def update_speaker_profile(self, profile_id, **values):
        """Sets columns on a profile. Returns False if it doesn't exist."""
        with Session.begin() as session:
            result = session.execute(
                update(SpeakerProfileRow)
                .where(SpeakerProfileRow.id == profile_id)
                .values(updated_at_utc=to_storage(now_utc()), **values)
            )
            return result.rowcount > 0

    def record_speaker_conversation(self, profile_id, turns):
        return self.update_speaker_profile(
            profile_id,
            conversations=SpeakerProfileRow.conversations + 1,
            turns=SpeakerProfileRow.turns + turns,
        )

    def add_speaker_sample(
        self, profile_id, embedding, duration_seconds, replace_sample_id=None
    ):
        now = to_storage(now_utc())
        with Session.begin() as session:
            row = session.get(SpeakerProfileRow, profile_id)
            if row is None:
                return
            if replace_sample_id is not None:
                session.execute(
                    delete(SpeakerSampleRow).where(
                        SpeakerSampleRow.id == replace_sample_id
                    )
                )
            row.samples.append(_speaker_sample(embedding, duration_seconds, now))
            row.updated_at_utc = now

    def move_speaker_samples(self, sample_ids, profile_id):
        with Session.begin() as session:
            session.execute(
                update(SpeakerSampleRow)
                .where(SpeakerSampleRow.id.in_(sample_ids))
                .values(speaker_id=profile_id)
            )

    def merge_speaker_profiles(self, keep_id, drop_id):
        with Session.begin() as session:
            keep = session.get(SpeakerProfileRow, keep_id)
            drop = session.get(SpeakerProfileRow, drop_id)
            if keep is None or drop is None:
                return
            session.execute(
                update(SpeakerSampleRow)
                .where(SpeakerSampleRow.speaker_id == drop_id)
                .values(speaker_id=keep_id)
            )
            keep.conversations += drop.conversations
            keep.turns += drop.turns
            keep.name_asked = keep.name_asked or drop.name_asked
            session.execute(
                delete(SpeakerProfileRow).where(SpeakerProfileRow.id == drop_id)
            )

    def delete_speaker_samples(self, sample_ids):
        with Session.begin() as session:
            session.execute(
                delete(SpeakerSampleRow).where(SpeakerSampleRow.id.in_(sample_ids))
            )

    def delete_stale_anonymous_profiles(self, older_than_utc):
        """Voices we already asked are kept, so a "no" is remembered."""
        with Session.begin() as session:
            result = session.execute(
                delete(SpeakerProfileRow).where(
                    SpeakerProfileRow.name.is_(None),
                    SpeakerProfileRow.name_asked.is_(False),
                    SpeakerProfileRow.updated_at_utc < to_storage(older_than_utc),
                )
            )
            return result.rowcount


def _speaker_sample(embedding, duration_seconds, now):
    return SpeakerSampleRow(
        embedding_json=json.dumps([float(value) for value in embedding]),
        duration_seconds=float(duration_seconds),
        created_at_utc=now,
    )
