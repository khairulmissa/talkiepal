"""Appointment notifications for the existing TalkiePal notification worker.

Booking stays in Firestore. This module writes the existing per-user
notification history and reuses the existing, privacy-preserving FCM sender.
Run only from the trusted notification worker, not from a public API.
"""

import hashlib
import logging
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

from firebase_admin import firestore
from google.cloud.firestore_v1.base_query import FieldFilter
from firebase_service import db
from notification_service import (
    _classify_delivery_outcome,
    _is_eligible_user,
    _send_push_notifications,
)

logger = logging.getLogger(__name__)
TZ = ZoneInfo('Asia/Kuala_Lumpur')
EVENT_COLLECTION = 'appointment_notification_events'
ACTIVE_STATUSES = {'booked', 'confirmed'}
BOOKING_GRACE = timedelta(hours=24)
CANCELLATION_GRACE = timedelta(hours=24)
REMINDER_24H_GRACE = timedelta(hours=1)
REMINDER_30M_GRACE = timedelta(minutes=10)
START_GRACE = timedelta(minutes=5)

# Avoid re-reading completed event records on every 30-second cycle.
# Firestore remains the durable source of deduplication after a restart.
_seen_events = set()


def _utc(value):
    if not isinstance(value, datetime) or value.utcoffset() is None:
        return None
    return value.astimezone(timezone.utc)


def _valid_id(value):
    return isinstance(value, str) and bool(value.strip()) and (
        value not in ('.', '..') and '/' not in value and len(value) <= 1500
    )


def _appointment_fields(data):
    parent = data.get('parentId')
    therapist = data.get('therapistId')
    child = data.get('childId')
    start = _utc(data.get('startAt'))
    end = _utc(data.get('endAt'))
    created = _utc(data.get('createdAt'))
    if (
        not all(_valid_id(value) for value in (parent, therapist, child))
        or parent == therapist
        or start is None or end is None or created is None
        or end <= start or created > start
    ):
        return None
    return parent, therapist, child, start, end, created


def _due_events(data, update_time, now):
    """Choose the events due now. Late reminders are not queued forever."""
    fields = _appointment_fields(data)
    if fields is None:
        return []
    _, _, _, start, end, created = fields
    status = data.get('status')

    if status == 'cancelled':
        # The supplied booking schema does not contain cancelledAt yet.
        # A real cancellation timestamp, when available, takes priority.
        cancelled = _utc(data.get('cancelledAt')) or _utc(update_time)
        if (
            cancelled is not None
            and created <= cancelled <= now
            and now - cancelled <= CANCELLATION_GRACE
        ):
            return ['cancelled']
        return []

    if status not in ACTIVE_STATUSES or now >= end or created > now:
        return []

    events = []
    if created <= now < start and now - created <= BOOKING_GRACE:
        events.append('booked')

    for kind, advance, grace in (
        ('reminder_24h', timedelta(hours=24), REMINDER_24H_GRACE),
        ('reminder_30m', timedelta(minutes=30), REMINDER_30M_GRACE),
    ):
        due = start - advance
        # Short-notice bookings do not receive reminders for times that
        # already passed before the booking was made.
        if created <= due <= now < min(due + grace, start):
            events.append(kind)

    if start <= now < min(end, start + START_GRACE):
        events.append('session_start')

    return events


def _event_id(appointment_id, data, kind, recipient_uid):
    fields = _appointment_fields(data)
    if fields is None:
        raise ValueError('Invalid appointment')
    parent, therapist, child, start, _, created = fields
    raw = '|'.join([
        appointment_id, parent, therapist, child,
        created.isoformat(), start.isoformat(), kind, recipient_uid,
    ])
    return 'appt_' + hashlib.sha256(raw.encode('utf-8')).hexdigest()


def _local_time(start):
    local = start.astimezone(TZ)
    return local.strftime('%d %b %Y, %I:%M %p')


def _content(kind, role, start, rescheduled=False):
    when = _local_time(start)
    if kind == 'booked':
        if rescheduled:
            return ('Appointment rescheduled',
                    f'Your therapy appointment has been moved to {when}.',
                    'appointment_booked')
        if role == 'parent':
            return (
                'Appointment booked',
                f'Your therapy appointment is booked for {when}.',
                'appointment_booked',
            )
        return (
            'New appointment',
            f'A parent has booked a therapy appointment for {when}.',
            'appointment_booked',
        )
    if kind == 'cancelled':
        return (
            'Appointment cancelled',
            f'The therapy appointment scheduled for {when} was cancelled.',
            'appointment_cancelled',
        )
    if kind == 'reminder_24h':
        return (
            'Appointment reminder',
            f'Your therapy appointment is scheduled for {when}. Please get ready.',
            'appointment_reminder',
        )
    if kind == 'reminder_30m':
        return (
            'Upcoming therapy session',
            f'Your therapy appointment starts soon at {when}.',
            'appointment_reminder',
        )
    if kind == 'session_start':
        return (
            'Therapy session is ready',
            'Your scheduled therapy session has started. Open TalkiePal to join.',
            'appointment_reminder',
        )
    raise ValueError('Unknown appointment notification event')


def _claim(appointment_ref, kind, role, expected_id, now):
    """Revalidate and atomically create one event and its inbox record.

    If the worker stops before FCM completes, the user's notification history
    still exists. Never blindly retry a push that may already have been sent.
    """
    event_ref = db.collection(EVENT_COLLECTION).document(expected_id)
    tx = db.transaction()

    @firestore.transactional
    def claim(transaction):
        appointment = appointment_ref.get(transaction=transaction)
        if not appointment.exists:
            return None
        data = appointment.to_dict() or {}
        fields = _appointment_fields(data)
        if fields is None:
            return None
        parent, therapist, child, start, _, _ = fields
        uid = parent if role == 'parent' else therapist

        if _event_id(appointment_ref.id, data, kind, uid) != expected_id:
            return None
        if kind not in _due_events(data, appointment.update_time, now):
            return None

        event = event_ref.get(transaction=transaction)
        if event.exists:
            return False  # Already reserved or delivered.

        user_ref = db.collection('users').document(uid)
        user = user_ref.get(transaction=transaction)
        profile = user.to_dict() or {}
        if not user.exists or profile.get('role') != role:
            return None
        if not _is_eligible_user(profile):
            return None

        child_ref = db.collection('users').document(parent).collection(
            'children'
        ).document(child)
        child_snapshot = child_ref.get(transaction=transaction)
        if not child_snapshot.exists and kind != 'cancelled':
            return None
        child_data = child_snapshot.to_dict() or {}
        assigned = child_data.get('primaryTherapistId')
        if assigned is None:
            assigned = child_data.get('assignedTherapistId')
        # The current booking screen requires the therapist to be assigned.
        # Fail closed on an unrecognised or changed assignment.
        if assigned != therapist and kind != 'cancelled':
            return None

        inbox_ref = user_ref.collection('notifications').document(expected_id)
        inbox = inbox_ref.get(transaction=transaction)
        if inbox.exists:
            return False  # Never reset a notification that may have been read.

        title, body, notification_type = _content(kind, role, start,
                                                  rescheduled=bool(data.get('rescheduledFrom')))
        transaction.create(event_ref, {
            'eventId': expected_id,
            'appointmentId': appointment_ref.id,
            'recipientUid': uid,
            'recipientRole': role,
            'eventType': kind,
            'notificationType': notification_type,
            'status': 'processing',
            'startedAt': firestore.SERVER_TIMESTAMP,
        })
        transaction.create(inbox_ref, {
            'title': title,
            'body': body,
            'type': notification_type,
            'senderId': None,
            'referenceId': appointment_ref.id,
            'scheduleId': None,
            'isRead': False,
            'createdAt': firestore.SERVER_TIMESTAMP,
        })
        return user_ref, notification_type

    return claim(tx)


def _finish(event_id, updates):
    event_ref = db.collection(EVENT_COLLECTION).document(event_id)
    transaction = db.transaction()

    @firestore.transactional
    def finish(tx):
        event = event_ref.get(transaction=tx)
        if event.exists and (event.to_dict() or {}).get('status') == 'processing':
            tx.update(event_ref, updates)

    finish(transaction)


def _deliver(appointment_ref, data, kind, role, now):
    fields = _appointment_fields(data)
    if fields is None:
        return False
    uid = fields[0] if role == 'parent' else fields[1]
    event_id = _event_id(appointment_ref.id, data, kind, uid)
    if event_id in _seen_events:
        return False

    claim = _claim(appointment_ref, kind, role, event_id, now)
    if claim is None:
        return False
    if len(_seen_events) >= 10000:
        _seen_events.clear()
    _seen_events.add(event_id)
    if claim is False:
        return False

    user_ref, notification_type = claim
    try:
        # Refresh the user's current device tokens and push preferences.
        user = user_ref.get()
        profile = user.to_dict() or {}
        if (
            not user.exists
            or profile.get('role') != role
            or not _is_eligible_user(profile)
        ):
            _finish(event_id, {
                'status': 'completed',
                'deliveryStatus': 'no_recipients',
                'completedAt': firestore.SERVER_TIMESTAMP,
            })
            return True

        # Recheck cancellation/rescheduling before submitting a push.
        current = appointment_ref.get()
        current_data = current.to_dict() or {}
        if (
            not current.exists
            or _appointment_fields(current_data) is None
            or _event_id(appointment_ref.id, current_data, kind, uid) != event_id
            or kind not in _due_events(
                current_data, current.update_time, datetime.now(timezone.utc)
            )
        ):
            _finish(event_id, {
                'status': 'completed',
                'deliveryStatus': 'event_no_longer_due',
                'completedAt': firestore.SERVER_TIMESTAMP,
            })
            return True

        # Reuse the existing sender. It keeps sensitive appointment details
        # out of the lock-screen notification and honours push opt-outs.
        result = _send_push_notifications(
            recipients=[user],
            notification_id=event_id,
            notification_type=notification_type,
        )
        delivery_status = _classify_delivery_outcome(1, result)
        _finish(event_id, {
            'status': 'uncertain' if delivery_status == 'uncertain' else 'completed',
            'deliveryStatus': delivery_status,
            'result': result,
            'requiresReview': delivery_status == 'uncertain',
            'completedAt': firestore.SERVER_TIMESTAMP,
        })
        return True
    except Exception as exc:
        # FCM may have accepted the push before a network error occurred.
        # Preserve history and do not automatically submit a duplicate.
        try:
            _finish(event_id, {
                'status': 'uncertain',
                'deliveryStatus': 'uncertain',
                'requiresReview': True,
                'lastError': type(exc).__name__,
                'updatedAt': firestore.SERVER_TIMESTAMP,
            })
        except Exception:
            logger.exception('Unable to record appointment notification outcome')
        logger.warning('Appointment notification delivery uncertain: %s',
                       type(exc).__name__)
        return False


def recover_stuck_appointment_notifications():
    """Call only under the existing exclusive notification-worker lock."""
    docs = db.collection(EVENT_COLLECTION).where(
        filter=FieldFilter('status', '==', 'processing')
    ).stream()
    recovered = 0
    for doc in docs:
        _finish(doc.id, {
            'status': 'uncertain',
            'deliveryStatus': 'uncertain',
            'requiresReview': True,
            'lastError': 'InterruptedExecution',
            'recoveredAt': firestore.SERVER_TIMESTAMP,
        })
        recovered += 1
    return recovered


def run_due_appointment_notifications():
    """Scan recent/current/future bookings from the existing collection.

    The parent booking UI offers up to 90 days ahead. A single-field range
    query avoids requiring a new composite index for a small FYP deployment.
    """
    now = datetime.now(timezone.utc)
    docs = (
        db.collection('appointments')
        .where(filter=FieldFilter('startAt', '>=', now - timedelta(days=1)))
        .where(filter=FieldFilter('startAt', '<=', now + timedelta(days=91)))
        .stream()
    )
    processed = 0
    for doc in docs:
        data = doc.to_dict() or {}
        for kind in _due_events(data, doc.update_time, now):
            for role in ('parent', 'therapist'):
                try:
                    if _deliver(doc.reference, data, kind, role, now):
                        processed += 1
                except Exception as exc:
                    logger.warning('Appointment event processing failed: %s',
                                   type(exc).__name__)
    return processed
