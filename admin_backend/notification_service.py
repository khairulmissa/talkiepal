"""TalkiePal shared notifications and persistent schedules."""

import logging
import hashlib
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

from firebase_admin import messaging, firestore
from firebase_service import db
from google.cloud.firestore_v1.base_query import FieldFilter
from admin_auth import validate_scheduled_admin


logger = logging.getLogger(__name__)

TZ = ZoneInfo('Asia/Kuala_Lumpur')

VALID_AUDIENCES = {
    'all',
    'parents',
    'therapists',
    'specific',
    'kids',
}

VALID_NOTIFICATION_TYPES = {
    'admin_announcement',
    'appointment_booked',
    'appointment_confirmation',
    'appointment_reminder',
    'appointment_cancelled',
    'incoming_call',
    'missed_call',
    'new_message',
    'therapist_assigned',
    'homework_assigned',
    'therapist_feedback',
    'practice_reminder',
}


# ============================================================
# RECIPIENT VALIDATION
# ============================================================

def _is_eligible_user(data):
    role = data.get('role')

    if role not in ('parent', 'therapist'):
        return False

    if data.get('isActive') is not True:
        return False

    if data.get('accountStatus') == 'suspended':
        return False

    if role == 'therapist':
        return (
            data.get('verificationStatus')
            == 'verified'
        )

    return True



def _user_tokens(data):
    raw_tokens = data.get('fcmTokens', [])

    if not isinstance(raw_tokens, list):
        return []

    return sorted({
        token.strip()
        for token in raw_tokens
        if isinstance(token, str) and token.strip()
    })


def _recipient_documents(audience, recipient_uids=None):
    if audience not in VALID_AUDIENCES:
        raise ValueError('Invalid notification audience')

    users = db.collection('users')

    if audience == 'specific':
        ids = list(dict.fromkeys(recipient_uids or []))

        if not ids or len(ids) > 500:
            raise ValueError('Select 1 to 500 users')

        if any(
            not isinstance(uid, str)
            or not uid.strip()
            or '/' in uid
            for uid in ids
        ):
            raise ValueError('Invalid recipient ID')

        docs = [
            users.document(uid).get()
            for uid in ids
        ]

        if any(not doc.exists for doc in docs):
            raise ValueError(
                'One or more selected users do not exist'
            )

    elif audience == 'kids':
        # Children use their parent's account.
        parents = users.where(
            filter=FieldFilter('role', '==', 'parent')
        ).stream()

        docs = [
            parent
            for parent in parents
            if next(
                parent.reference
                .collection('children')
                .limit(1)
                .stream(),
                None,
            ) is not None
        ]

    else:
        roles = (
            ['parent', 'therapist']
            if audience == 'all'
            else [audience[:-1]]
        )

        docs = [
            doc
            for role in roles
            for doc in users.where(
                filter=FieldFilter('role', '==', role)
            ).stream()
        ]

    return [
        doc
        for doc in docs
        if _is_eligible_user(doc.to_dict() or {})
    ]


def _recipients(audience, recipient_uids=None):
    """Preserve existing recipient-token helper."""

    docs = _recipient_documents(
        audience,
        recipient_uids,
    )

    tokens = set()

    for doc in docs:
        tokens.update(
            _user_tokens(doc.to_dict() or {})
        )

    return sorted(tokens)


# ============================================================
# NOTIFICATION HISTORY
# ============================================================

def _save_notification_history(
    recipients,
    title,
    body,
    notification_type,
    sender_id=None,
    reference_id=None,
    schedule_id=None,
    execution_id=None,
    notification_id=None,
):
    if execution_id is not None:
        if notification_id is not None and notification_id != execution_id:
            raise ValueError('Notification ID does not match execution ID')
        notification_id = execution_id

    elif notification_id is None:
        notification_id = (
            db.collection('admin_notification_history')
            .document()
            .id
        )

    saved = 0

    # Firestore supports a maximum of 500 writes
    # in one batch.
    for start in range(0, len(recipients), 400):
        batch = db.batch()

        chunk = recipients[start:start + 400]

        for recipient in chunk:
            ref = (
                recipient.reference
                .collection('notifications')
                .document(notification_id)
            )

            notification_data = {
                'title': title,
                'body': body,
                'type': notification_type,
                'senderId': sender_id,
                'referenceId': reference_id,
                'scheduleId': schedule_id,
                'isRead': False,
                'createdAt': firestore.SERVER_TIMESTAMP,
            }

            if execution_id is not None:
                # Prevent overwriting scheduled notifications.
                batch.create(ref, notification_data)

            else:
                # Preserve existing immediate notification behavior.
                batch.set(ref, notification_data)

        batch.commit()
        saved += len(chunk)

    return notification_id, saved


# ============================================================
# INVALID FCM TOKEN CLEANUP
# ============================================================

def _remove_invalid_token(user_ref, token):
    try:
        user_ref.update({
            'fcmTokens': firestore.ArrayRemove([token]),
        })

        return True

    except Exception:
        logger.warning('FCM token cleanup failed')
        return False

def _classify_delivery_outcome(recipient_count, push_result):
    """Classify FCM submission outcomes independently
    from notification execution status.
    """

    sent = push_result['sent']
    failed = push_result['failed']
    device_count = push_result['deviceCount']
    skipped = push_result['skippedTokens']

    counts = (
        recipient_count,
        sent,
        failed,
        device_count,
        skipped,
    )

    if any(
        type(value) is not int or value < 0
        for value in counts
    ):
        return 'uncertain'

    if sent + failed != device_count:
        return 'uncertain'

    if recipient_count == 0:
        if device_count > 0 or skipped > 0:
            return 'uncertain'

        return 'no_recipients'

    if device_count == 0:
        if skipped > 0:
            return 'skipped'

        return 'no_devices'

    if sent > 0 and failed > 0:
        return 'partial_failure'

    if failed > 0 and sent == 0:
        return 'failed'

    if sent == device_count and failed == 0:
        return 'success'

    return 'uncertain'


# ============================================================
# SHARED PUSH NOTIFICATION SENDER
# ============================================================



def _send_push_notifications(
    recipients,
    notification_id,
    notification_type,
):
    token_owners = {}
    disabled_recipients = set()
    no_device_recipients = set()

    for recipient in recipients:
        data = recipient.to_dict() or {}

        push_enabled = data.get(
            'pushNotificationsEnabled',
            True,
        )

        if push_enabled is not True:
            disabled_recipients.add(recipient.id)

        tokens = _user_tokens(data)

        if not tokens:
            no_device_recipients.add(recipient.id)

        # Keep all selected token owners for
        # duplicate-token security checks.
        for token in tokens:
            token_owners.setdefault(
                token, {}
            )[recipient.id] = recipient.reference

    valid_tokens = [
        token
        for token, owners in token_owners.items()
        if len(owners) == 1
        and not any(
            uid in disabled_recipients
            for uid in owners
        )
    ]

    duplicate_tokens = sum(
        1
        for owners in token_owners.values()
        if len(owners) > 1
    )

    disabled_tokens = sum(
        1
        for owners in token_owners.values()
        if len(owners) == 1
        and any(
            uid in disabled_recipients
            for uid in owners
        )
    )

    skipped = len(token_owners) - len(valid_tokens)

    sent = 0
    failed = 0
    removed = 0

    for start in range(0, len(valid_tokens), 500):
        chunk = valid_tokens[start:start + 500]

        message = messaging.MulticastMessage(
            notification=messaging.Notification(
                title='TalkiePal',
                body='You have a new notification.',
            ),
            data={
                'notificationId': notification_id,
                'type': notification_type,
            },
            android=messaging.AndroidConfig(
                priority='high',
                notification=messaging.AndroidNotification(
                    sound='default',
                ),
            ),
            tokens=chunk,
        )

        
        result = messaging.send_each_for_multicast(
            message
        )

        # Validate FCM response before processing
        # delivery counts or removing invalid tokens.
        responses = result.responses

        if (
            type(result.success_count) is not int
            or type(result.failure_count) is not int
            or result.success_count < 0
            or result.failure_count < 0
            or len(responses) != len(chunk)
            or (
                result.success_count
                + result.failure_count
                != len(chunk)
            )
        ):
            raise RuntimeError(
                'Inconsistent FCM batch response'
            )

        actual_success = sum(
            1 for response in responses
            if response.success
        )

        actual_failure = (
            len(responses) - actual_success
        )

        if (
            actual_success != result.success_count
            or actual_failure != result.failure_count
        ):
            raise RuntimeError(
                'FCM response counts do not match'
            )

        sent += result.success_count
        failed += result.failure_count


        for token, response in zip(
            chunk,
            result.responses,
        ):
            if response.success:
                continue

            # Remove only confirmed unregistered tokens.
            if isinstance(
                response.exception,
                messaging.UnregisteredError,
            ):
                owners = token_owners[token]

                for user_ref in owners.values():
                    if _remove_invalid_token(
                        user_ref,
                        token,
                    ):
                        removed += 1

    return {
        'sent': sent,
        'failed': failed,
        'removedTokens': removed,
        'skippedTokens': skipped,
        'deviceCount': len(valid_tokens),
        'disabledRecipientCount': len(disabled_recipients),
        'noDeviceRecipientCount': len(no_device_recipients),
        'duplicateTokenCount': duplicate_tokens,
        'disabledTokenCount': disabled_tokens,
    }



# ============================================================
# SHARED NOTIFICATION SERVICE
# ============================================================

def send_notification(
    title,
    body,
    notification_type,
    audience='specific',
    recipient_uids=None,
    sender_id=None,
    reference_id=None,
    schedule_id=None,
    execution_id=None,
    notification_id=None,
):
    """
    Internal backend notification function.

    Calling routes must authenticate the sender and
    authorize the event and its recipients.
    """

    title = title.strip()
    body = body.strip()

    if not title or not body:
        raise ValueError(
            'Title and message are required'
        )

    if len(title) > 100 or len(body) > 1000:
        raise ValueError(
            'Title or message is too long'
        )

    if notification_type not in VALID_NOTIFICATION_TYPES:
        raise ValueError('Invalid notification type')

    recipients = _recipient_documents(
        audience,
        recipient_uids,
    )

    # Save notification history even if recipients
    # are logged out or have no registered FCM token.
    notification_id, saved = (
        _save_notification_history(
            recipients=recipients,
            title=title,
            body=body,
            notification_type=notification_type,
            sender_id=sender_id,
            reference_id=reference_id,
            schedule_id=schedule_id,
            execution_id=execution_id,
            notification_id=notification_id,
        )
    )

    push_result = _send_push_notifications(
        recipients=recipients,
        notification_id=notification_id,
        notification_type=notification_type,
    )

    
    delivery_status = _classify_delivery_outcome(
        recipient_count=len(recipients),
        push_result=push_result,
    )

    return {
        'success': True,
        'notificationId': notification_id,
        'recipientCount': len(recipients),
        'savedCount': saved,
        'deliveryStatus': delivery_status,
        **push_result,
    }



# ============================================================
# ADMIN NOTIFICATIONS
# ============================================================

def send_admin_notification(
    title,
    body,
    audience,
    admin_uid,
    recipient_uids=None,
    schedule_id=None,
    execution_id=None,
):
    title = title.strip()
    body = body.strip()

    if not title or not body:
        raise ValueError('Title and message are required')
    if len(title) > 100 or len(body) > 1000:
        raise ValueError('Title or message is too long')
    if audience not in VALID_AUDIENCES:
        raise ValueError('Invalid notification audience')

    history_collection = db.collection('admin_notification_history')
    history_ref = (
        history_collection.document(execution_id)
        if execution_id is not None
        else history_collection.document()
    )
    notification_id = history_ref.id

    history_data = {
        'title': title,
        'body': body,
        'audience': audience,
        'recipientUids': (recipient_uids or []) if audience == 'specific' else [],
        'notificationId': notification_id,
        'recipientCount': None,
        'savedCount': None,
        'sentCount': None,
        'failedCount': None,
        'removedTokens': None,
        'skippedTokens': None,
        'deliveryStatus': 'processing',
        'deviceCount': None,
        'disabledRecipientCount': None,
        'noDeviceRecipientCount': None,
        'duplicateTokenCount': None,
        'disabledTokenCount': None,
        'createdBy': admin_uid,
        'scheduleId': schedule_id,
        'createdAt': firestore.SERVER_TIMESTAMP,
    }
    if execution_id is not None:
        history_data['executionId'] = execution_id

    # Reserve before sending. A duplicate or failed reservation
    # must not trigger delivery or overwrite an existing record.
    history_ref.create(history_data)

    try:
        result = send_notification(
            title=title,
            body=body,
            notification_type='admin_announcement',
            audience=audience,
            recipient_uids=recipient_uids,
            sender_id=admin_uid,
            schedule_id=schedule_id,
            execution_id=execution_id,
            notification_id=notification_id,
        )
        history_ref.update({
            'recipientCount': result['recipientCount'],
            'savedCount': result['savedCount'],
            'sentCount': result['sent'],
            'failedCount': result['failed'],
            'removedTokens': result['removedTokens'],
            'skippedTokens': result['skippedTokens'],
            'deliveryStatus': result['deliveryStatus'],
            'deviceCount': result['deviceCount'],
            'disabledRecipientCount': result['disabledRecipientCount'],
            'noDeviceRecipientCount': result['noDeviceRecipientCount'],
            'duplicateTokenCount': result['duplicateTokenCount'],
            'disabledTokenCount': result['disabledTokenCount'],
            'requiresReview': result['deliveryStatus'] == 'uncertain',
            'updatedAt': firestore.SERVER_TIMESTAMP,
        })
        return result

    except Exception as exc:
        try:
            history_ref.update({
                'deliveryStatus': 'uncertain',
                'requiresReview': True,
                'lastError': type(exc).__name__,
                'updatedAt': firestore.SERVER_TIMESTAMP,
            })
        except Exception as history_exc:
            logger.error(
                'Unable to update Admin history: %s',
                type(history_exc).__name__,
            )
        raise


# ============================================================
# CALCULATE NEXT SCHEDULED TIME
# ============================================================

def _next_run(
    frequency,
    time_str,
    weekday=None,
    date_str=None,
    after=None,
):
    now = (
        after or datetime.now(timezone.utc)
    ).astimezone(TZ)

    try:
        hour, minute = map(
            int,
            time_str.split(':'),
        )

        if not (
            0 <= hour <= 23
            and 0 <= minute <= 59
        ):
            raise ValueError()

        if frequency == 'once':
            d = datetime.strptime(
                date_str,
                '%Y-%m-%d',
            ).date()

            result = datetime(
                d.year,
                d.month,
                d.day,
                hour,
                minute,
                tzinfo=TZ,
            )

        else:
            result = now.replace(
                hour=hour,
                minute=minute,
                second=0,
                microsecond=0,
            )

            if frequency == 'weekly':
                if (
                    not isinstance(weekday, int)
                    or weekday not in range(1, 8)
                ):
                    raise ValueError('Invalid weekday')

                result += timedelta(
                    days=(
                        weekday - result.isoweekday()
                    ) % 7
                )

            if result <= now:
                result += timedelta(
                    days=7 if frequency == 'weekly' else 1
                )

        if result <= now:
            raise ValueError(
                'Scheduled time must be in the future'
            )

        return result.astimezone(timezone.utc)

    except (
        TypeError,
        AttributeError,
        ValueError,
    ) as exc:
        raise ValueError(
            'Invalid date/time or scheduled time '
            'is in the past'
        ) from exc


# ============================================================
# CREATE SCHEDULE
# ============================================================

def create_schedule(data, admin_uid):
    frequency = data['frequency']

    if frequency not in ('once', 'daily', 'weekly'):
        raise ValueError('Invalid schedule frequency')

    if data.get('timezone') != 'Asia/Kuala_Lumpur':
        raise ValueError(
            'Only Asia/Kuala_Lumpur timezone is supported'
        )

    title = data['title'].strip()
    body = data['body'].strip()

    if (
        not title
        or not body
        or len(title) > 100
        or len(body) > 1000
    ):
        raise ValueError(
            'Title/message missing or too long'
        )

    audience = data['audience']

    uids = (
        data.get('recipientUids', [])
        if audience == 'specific'
        else []
    )

    # Validate now and recheck when sending.
    _recipient_documents(audience, uids)

    next_run = _next_run(
        frequency,
        data['time'],
        data.get('weekday'),
        data.get('date'),
    )

    ref = (
        db.collection('scheduled_notifications')
        .document()
    )

    ref.set({
        'title': title,
        'body': body,
        'audience': audience,
        'recipientUids': uids,
        'frequency': frequency,
        'date': data.get('date'),
        'time': data['time'],
        'weekday': data.get('weekday'),
        'timezone': 'Asia/Kuala_Lumpur',
        'status': 'active',
        'isActive': True,
        'nextRunAt': next_run,
        'createdBy': admin_uid,
        'createdAt': firestore.SERVER_TIMESTAMP,
    })

    return {
        'success': True,
        'id': ref.id,
    }


# ============================================================
# PAUSE / RESUME / STOP SCHEDULE
# ============================================================

def change_schedule_status(schedule_id, action):
    ref = (
        db.collection('scheduled_notifications')
        .document(schedule_id)
    )

    transaction = db.transaction()

    @firestore.transactional
    def update_status(tx):
        doc = ref.get(transaction=tx)

        if not doc.exists:
            raise ValueError('Schedule not found')

        data = doc.to_dict() or {}
        status = data.get('status')

        if action == 'pause' and status == 'active':
            tx.update(ref, {
                'status': 'paused',
                'isActive': False,
            })

        elif action == 'resume' and status == 'paused':
            last_execution_id = data.get('lastExecutionId')

            if last_execution_id:
                execution_ref = (
                    db.collection('notification_executions')
                    .document(last_execution_id)
                )

                execution = execution_ref.get(
                    transaction=tx
                )

                if not execution.exists:
                    raise ValueError(
                        'Execution record missing. Review required.'
                    )

                execution_data = execution.to_dict() or {}

                if (
                    execution_data.get('scheduleId') != ref.id
                    or execution_data.get('requiresReview') is True
                    or execution_data.get('status') != 'completed'
                ):
                    raise ValueError(
                        'Execution requires review before resuming'
                    )

            if data.get('lastError'):
                raise ValueError(
                    'Schedule requires review before resuming'
                )

            next_run = _next_run(
                data['frequency'],
                data['time'],
                data.get('weekday'),
                data.get('date'),
            )

            tx.update(ref, {
                'status': 'active',
                'isActive': True,
                'nextRunAt': next_run,
            })

        elif action == 'stop' and status in (
            'active',
            'paused',
        ):
            tx.update(ref, {
                'status': 'stopped',
                'isActive': False,
                'nextRunAt': None,
                'stoppedAt': firestore.SERVER_TIMESTAMP,
            })

        else:
            raise ValueError(
                'Action is not valid for current schedule status'
            )

        return {'success': True}

    return update_status(transaction)


# ============================================================
# LIST ELIGIBLE USERS
# ============================================================

def list_users():
    rows = []

    for doc in db.collection('users').stream():
        data = doc.to_dict() or {}

        if not _is_eligible_user(data):
            continue

        rows.append({
            'uid': doc.id,
            'name': (
                data.get('username')
                or data.get('name')
                or 'Unnamed'
            ),
            'email': data.get('email', ''),
            'role': data.get('role'),
        })

    return rows


# ============================================================
# LIST SCHEDULES
# ============================================================
def _serialize_schedule_timestamp(value):
    """Convert Firestore timestamps to UTC ISO 8601."""

    if value is None:
        return None

    if not isinstance(value, datetime):
        logger.warning('Invalid schedule timestamp type')
        return None

    if value.utcoffset() is None:
        logger.warning('Schedule timestamp has no timezone')
        return None

    return value.astimezone(timezone.utc).isoformat()


def list_schedules():
    rows = []

    timestamp_fields = (
        'nextRunAt',
        'createdAt',
        'stoppedAt',
        'lastSentAt',
        'processingAt',
        'recoveredAt',
    )

    docs = (
        db.collection('scheduled_notifications')
        .limit(100)
        .stream()
    )

    for doc in docs:
        data = doc.to_dict() or {}

        row = {
            **data,
            'id': doc.id,
        }

        for field in timestamp_fields:
            row[field] = _serialize_schedule_timestamp(
                data.get(field)
            )

        rows.append(row)

    return rows

# ============================================================
# ADMIN NOTIFICATION HISTORY
# ============================================================

def list_history():
    rows = []

    docs = (
        db.collection('admin_notification_history')
        .order_by(
            'createdAt',
            direction=firestore.Query.DESCENDING,
        )
        .limit(50)
        .stream()
    )

    for doc in docs:
        data = doc.to_dict() or {}

        rows.append({
            'id': doc.id,
            'title': data.get('title'),
            'body': data.get('body'),
            'audience': data.get('audience'),

            'notificationId': data.get('notificationId'),
            'scheduleId': data.get('scheduleId'),
            'executionId': data.get('executionId'),

            'sent': data.get('sentCount', 0),
            'failed': data.get('failedCount', 0),
            'recipientCount': data.get('recipientCount', 0),
            'savedCount': data.get('savedCount', 0),

            'deliveryStatus': data.get(
                'deliveryStatus',
                'unknown',
            ),
            'requiresReview': data.get('requiresReview', False),
            'lastError': data.get('lastError'),
            'updatedAt': _serialize_schedule_timestamp(data.get('updatedAt')),
            'deviceCount': data.get('deviceCount'),
            'removedTokens': data.get('removedTokens'),
            'skippedTokens': data.get('skippedTokens'),

            'disabledRecipientCount': data.get(
                'disabledRecipientCount'
            ),
            'noDeviceRecipientCount': data.get(
                'noDeviceRecipientCount'
            ),
            'duplicateTokenCount': data.get(
                'duplicateTokenCount'
            ),
            'disabledTokenCount': data.get(
                'disabledTokenCount'
            ),

            'createdAt': _serialize_schedule_timestamp(
                data.get('createdAt')
            ),
        })

    return rows


def _schedule_execution_id(schedule_id, scheduled_for):
    """Generate a stable ID for one scheduled occurrence."""

    if not isinstance(schedule_id, str) or not schedule_id:
        raise ValueError('Invalid schedule ID')

    if (
        not isinstance(scheduled_for, datetime)
        or scheduled_for.utcoffset() is None
    ):
        raise ValueError('Invalid scheduled execution time')

    scheduled_utc = scheduled_for.astimezone(
        timezone.utc
    ).isoformat(timespec='microseconds')

    raw = f'{schedule_id}|{scheduled_utc}'

    return hashlib.sha256(
        raw.encode('utf-8')
    ).hexdigest()
# ============================================================
# SCHEDULED NOTIFICATION WORKER
# ============================================================
def _reconcile_processing_history(tx, history_ref, history, schedule_id,
                                  execution_id, error_name):
    """Update only the matching, unresolved scheduled history."""
    if not history.exists:
        return
    data = history.to_dict() or {}
    if (data.get('scheduleId') == schedule_id
            and data.get('executionId') == execution_id
            and data.get('notificationId') == execution_id
            and data.get('deliveryStatus') == 'processing'):
        tx.update(history_ref, {
            'deliveryStatus': 'uncertain',
            'requiresReview': True,
            'lastError': error_name,
            'updatedAt': firestore.SERVER_TIMESTAMP,
        })


def recover_stuck_schedules():
    """Pause interrupted schedules and execution records.

    Run only after acquiring the exclusive worker lock.
    """

    docs = (
        db.collection('scheduled_notifications')
        .where(
            filter=FieldFilter(
                'status',
                '==',
                'processing',
            )
        )
        .stream()
    )

    recovered = 0

    for doc in docs:
        ref = doc.reference
        transaction = db.transaction()

        @firestore.transactional
        def recover(tx):
            current = ref.get(transaction=tx)
            data = current.to_dict() or {}

            if data.get('status') != 'processing':
                return False

            execution_id = data.get('currentExecutionId')

            execution_ref = None
            execution = None
            history_ref = None
            history = None

            if execution_id:
                execution_ref = (
                    db.collection('notification_executions')
                    .document(execution_id)
                )

                execution = execution_ref.get(
                    transaction=tx
                )
                history_ref = db.collection('admin_notification_history').document(execution_id)
                history = history_ref.get(transaction=tx)

            schedule_updates = {
                'status': 'paused',
                'isActive': False,
                'lastError': 'InterruptedExecution',
                'recoveredAt': firestore.SERVER_TIMESTAMP,
                'processingAt': firestore.DELETE_FIELD,
                'currentExecutionId': firestore.DELETE_FIELD,
                'lastDeliveryStatus': 'uncertain',
            }

            if execution_id:
                schedule_updates['lastExecutionId'] = (
                    execution_id
                )

            if execution is not None and execution.exists:
                execution_data = execution.to_dict() or {}

                if (
                    execution_data.get('status') == 'processing'
                    and execution_data.get('scheduleId') == ref.id
                    and execution_data.get('executionId') == execution_id
                ):
                    tx.update(execution_ref, {
                        'status': 'uncertain',
                        'deliveryStatus': 'uncertain',
                        'lastError': 'InterruptedExecution',
                        'recoveredAt': firestore.SERVER_TIMESTAMP,
                        'requiresReview': True,
                    })

            if history is not None:
                _reconcile_processing_history(
                    tx, history_ref, history, ref.id, execution_id,
                    'InterruptedExecution',
                )

            tx.update(ref, schedule_updates)

            return True

        if recover(transaction):
            recovered += 1

    if recovered:
        logger.warning(
            'Recovered %s interrupted schedules',
            recovered,
        )

    return recovered

def run_due_schedules(*, test_schedule_id=None):
    """
    Process due notifications from a trusted worker.

    Transactional claims prevent concurrent workers
    from claiming the same active schedule.
    """

    now = datetime.now(timezone.utc)

    if test_schedule_id is not None:
        if (
            not isinstance(test_schedule_id, str)
            or not test_schedule_id.startswith('test_dp_')
            or '/' in test_schedule_id
        ):
            raise ValueError('Invalid test schedule ID')

        test_doc = (
            db.collection('scheduled_notifications')
            .document(test_schedule_id)
            .get()
        )

        docs = [test_doc] if test_doc.exists else []

    else:
        docs = list(
            db.collection('scheduled_notifications')
            .where(
                filter=FieldFilter(
                    'status',
                    '==',
                    'active',
                )
            )
            .where(
                filter=FieldFilter(
                    'nextRunAt',
                    '<=',
                    now,
                )
            )
            .limit(100)
            .stream()
        )

    processed = 0

    for doc in docs:
        ref = doc.reference
        transaction = db.transaction()

        @firestore.transactional
        def claim(tx):
            current = ref.get(transaction=tx)
            data = current.to_dict() or {}

            if (
                data.get('status') != 'active'
                or not data.get('nextRunAt')
                or data['nextRunAt'] > now
            ):
                return None

            scheduled_for = data['nextRunAt']

            execution_id = _schedule_execution_id(
                ref.id,
                scheduled_for,
            )

            execution_ref = (
                db.collection('notification_executions')
                .document(execution_id)
            )

            existing = execution_ref.get(
                transaction=tx
            )

            # Never resend an existing occurrence.
            if existing.exists:
                tx.update(ref, {
                    'status': 'paused',
                    'isActive': False,
                    'lastError': 'DuplicateExecutionBlocked',
                    'processingAt': firestore.DELETE_FIELD,
                })

                return None

            # Reserve this occurrence before sending.
            tx.create(execution_ref, {
                'executionId': execution_id,
                'scheduleId': ref.id,
                'scheduledFor': scheduled_for,
                'status': 'processing',
                'startedAt': firestore.SERVER_TIMESTAMP,
            })

            tx.update(ref, {
                'status': 'processing',
                'isActive': False,
                'processingAt': firestore.SERVER_TIMESTAMP,
                'currentExecutionId': execution_id,
            })

            return {
                **data,
                'executionId': execution_id,
            }

        try:
            data = claim(transaction)

        except Exception as claim_exc:
            logger.error(
                'Schedule claim failed for %s: %s',
                ref.id,
                type(claim_exc).__name__,
            )

            continue

        if not data:
            continue

        execution_id = data['executionId']

        execution_ref = (
            db.collection('notification_executions')
            .document(execution_id)
        )

        try:
            validate_scheduled_admin(
                data.get('createdBy')
            )

            result = send_admin_notification(
                title=data['title'],
                body=data['body'],
                audience=data['audience'],
                admin_uid=data['createdBy'],
                recipient_uids=data.get('recipientUids'),
                schedule_id=ref.id,
                execution_id=execution_id,
            )
            
            if result['deliveryStatus'] == 'uncertain':
                raise RuntimeError(
                    'Uncertain notification delivery outcome'
                )


            if data['frequency'] == 'once':
                schedule_updates = {
                    'status': 'completed',
                    'isActive': False,
                    'nextRunAt': None,
                }

            else:
                next_run = _next_run(
                    data['frequency'],
                    data['time'],
                    data.get('weekday'),
                    after=datetime.now(timezone.utc),
                )

                schedule_updates = {
                    'status': 'active',
                    'isActive': True,
                    'nextRunAt': next_run,
                }

            
            schedule_updates.update({
                'lastSentAt': firestore.SERVER_TIMESTAMP,
                'lastResult': result,
                'lastDeliveryStatus': result['deliveryStatus'],
                'lastExecutionId': execution_id,
                'currentExecutionId': firestore.DELETE_FIELD,
                'processingAt': firestore.DELETE_FIELD,
                'lastError': firestore.DELETE_FIELD,
            })


            
            execution_updates = {
                'status': 'completed',
                'deliveryStatus': result['deliveryStatus'],
                'notificationId': result['notificationId'],
                'result': result,
                'completedAt': firestore.SERVER_TIMESTAMP,
            }


            # Complete both records atomically
            # after verifying execution ownership.
            completion_transaction = db.transaction()

            @firestore.transactional
            def complete_execution(tx):
                current_schedule = ref.get(
                    transaction=tx
                )

                current_execution = execution_ref.get(
                    transaction=tx
                )

                schedule_data = (
                    current_schedule.to_dict() or {}
                )

                execution_data = (
                    current_execution.to_dict() or {}
                )

                if (
                    not current_schedule.exists
                    or not current_execution.exists
                    or schedule_data.get('status')
                    != 'processing'
                    or schedule_data.get('currentExecutionId')
                    != execution_id
                    or execution_data.get('status')
                    != 'processing'
                    or execution_data.get('scheduleId')
                    != ref.id
                    or execution_data.get('executionId') != execution_id
                ):
                    raise RuntimeError(
                        'Execution ownership changed'
                    )

                tx.update(
                    ref,
                    schedule_updates,
                )

                tx.update(
                    execution_ref,
                    execution_updates,
                )

            complete_execution(
                completion_transaction
            )

            processed += 1

        except Exception as exc:
            error_name = type(exc).__name__

            failure_transaction = db.transaction()

            @firestore.transactional
            def record_failure(tx):
                current_schedule = ref.get(
                    transaction=tx
                )

                current_execution = execution_ref.get(
                    transaction=tx
                )

                schedule_data = (
                    current_schedule.to_dict() or {}
                )

                execution_data = (
                    current_execution.to_dict() or {}
                )

                # Do not overwrite a completed execution
                # if the previous commit actually succeeded.
                if execution_data.get('status') == 'completed':
                    if (
                        current_execution.exists
                        and execution_data.get('scheduleId') == ref.id
                        and execution_data.get('executionId') == execution_id
                    ):
                        return 'already_completed'
                    return 'ownership_changed'

                # Verify that this execution still owns
                # the schedule before changing its status.
                
                if (
                    not current_schedule.exists
                    or not current_execution.exists
                    or schedule_data.get('status')
                    != 'processing'
                    or schedule_data.get('currentExecutionId')
                    != execution_id
                    or execution_data.get('status')
                    != 'processing'
                    or execution_data.get('scheduleId')
                    != ref.id
                    or execution_data.get('executionId')
                    != execution_id
                ):
                    return 'ownership_changed'


                
                history_ref = db.collection('admin_notification_history').document(execution_id)
                history = history_ref.get(transaction=tx)
                _reconcile_processing_history(
                    tx, history_ref, history, ref.id, execution_id, error_name,
                )

                tx.update(ref, {
                    'status': 'paused',
                    'isActive': False,
                    'lastError': error_name,
                    'lastDeliveryStatus': 'uncertain',
                    'lastExecutionId': execution_id,
                    'currentExecutionId': firestore.DELETE_FIELD,
                    'processingAt': firestore.DELETE_FIELD,
                })

                tx.update(execution_ref, {
                    'status': 'uncertain',
                    'deliveryStatus': 'uncertain',
                    'lastError': error_name,
                    'failedAt': firestore.SERVER_TIMESTAMP,
                    'requiresReview': True,
                })


                return 'paused'

            try:
                outcome = record_failure(
                    failure_transaction
                )

                if outcome == 'already_completed':
                    processed += 1

                logger.warning(
                    'Execution failure outcome: %s',
                    outcome,
                )

            except Exception as recovery_exc:
                logger.error(
                    'Unable to record execution failure: %s',
                    type(recovery_exc).__name__,
                )

            logger.error(
                'Scheduled notification failed: %s',
                error_name,
            )

    return processed
