import os
import hashlib
import logging

from datetime import datetime, timezone

from fastapi import APIRouter, Header, HTTPException, Query
from firebase_admin import auth, firestore
from agora_token_builder import RtcTokenBuilder


router = APIRouter(
    prefix="/agora",
    tags=["Agora Video Call"]
)

logger = logging.getLogger(__name__)


# ==========================================
# FIREBASE AUTHENTICATION
# ==========================================

def get_firebase_user(authorization: str | None):

    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(
            status_code=401,
            detail="Firebase authentication required"
        )

    token = authorization.split(" ", 1)[1].strip()

    try:
        decoded = auth.verify_id_token(
            token,
            check_revoked=True
        )

        return decoded["uid"]

    except Exception:
        raise HTTPException(
            status_code=401,
            detail="Invalid or expired Firebase ID token"
        )


# ==========================================
# GENERATE AGORA USER ID
# ==========================================

def agora_uid_for(firebase_uid: str) -> int:

    digest = hashlib.sha256(
        firebase_uid.encode("utf-8")
    ).digest()

    return (
        int.from_bytes(digest[:4], "big")
        % 2147483646
    ) + 1


# ==========================================
# CONVERT FIRESTORE TIMESTAMP TO UTC
# ==========================================

def to_utc(value):

    if (
        not isinstance(value, datetime)
        or value.tzinfo is None
    ):
        raise HTTPException(
            status_code=409,
            detail="Appointment timestamps must be timezone-aware"
        )

    return value.astimezone(timezone.utc)


# ==========================================
# GENERATE AGORA TOKEN
# ==========================================

@router.get("/token/{appointment_id}")
def get_agora_token(
    appointment_id: str,
    callId: str = Query(..., min_length=1),
    authorization: str | None = Header(default=None),
):

    firebase_uid = get_firebase_user(authorization)

    app_id = os.getenv("AGORA_APP_ID")
    certificate = os.getenv("AGORA_APP_CERTIFICATE")

    if not app_id or not certificate:
        raise HTTPException(
            status_code=500,
            detail="Agora backend credentials are missing"
        )

    db = firestore.client()

    # ======================================
    # CHECK APPOINTMENT
    # ======================================

    appointment = (
        db.collection("appointments")
        .document(appointment_id)
        .get()
    )

    if not appointment.exists:
        raise HTTPException(
            status_code=404,
            detail="Appointment not found"
        )

    data = appointment.to_dict() or {}

    parent_id = data.get("parentId")
    therapist_id = data.get("therapistId")
    child_id = data.get("childId")

    if (
        not parent_id
        or not therapist_id
        or not child_id
        or parent_id == therapist_id
    ):
        raise HTTPException(
            status_code=409,
            detail="Appointment participants are invalid"
        )

    if firebase_uid not in (parent_id, therapist_id):
        raise HTTPException(
            status_code=403,
            detail="Not a participant in this appointment"
        )

    if data.get("status") not in ("booked", "confirmed"):
        raise HTTPException(
            status_code=403,
            detail="Appointment is not booked or confirmed"
        )

    # ======================================
    # CHECK APPOINTMENT TIME
    # ======================================

    start_at = to_utc(data.get("startAt"))
    end_at = to_utc(data.get("endAt"))

    now = datetime.now(timezone.utc)

    if end_at <= start_at:
        raise HTTPException(
            status_code=409,
            detail="Invalid appointment time range"
        )

    if not start_at <= now < end_at:
        raise HTTPException(
            status_code=403,
            detail="Outside scheduled video session"
        )

    # ======================================
    # CHECK ACTIVE CALL
    # ======================================

    if data.get("activeCallId") != callId:
        raise HTTPException(
            status_code=403,
            detail="This is not the active video call"
        )

    call_doc = (
        db.collection("video_calls")
        .document(callId)
        .get()
    )

    if not call_doc.exists:
        raise HTTPException(
            status_code=404,
            detail="Video call not found"
        )

    call = call_doc.to_dict() or {}

    if (
        call.get("appointmentId") != appointment_id
        or call.get("parentId") != parent_id
        or call.get("therapistId") != therapist_id
        or call.get("childId") != child_id
    ):
        raise HTTPException(
            status_code=403,
            detail="Call does not match appointment"
        )

    caller = call.get("callerId")
    receiver = call.get("receiverId")

    if (
        {caller, receiver} != {parent_id, therapist_id}
        or caller == receiver
    ):
        raise HTTPException(
            status_code=403,
            detail="Invalid call participants"
        )

    expected_role = (
        "parent"
        if caller == parent_id
        else "therapist"
    )

    if call.get("callerRole") != expected_role:
        raise HTTPException(
            status_code=403,
            detail="Invalid caller role"
        )

    if (
        call.get("status") != "accepted"
        or call.get("answeredAt") is None
        or call.get("endedAt") is not None
    ):
        raise HTTPException(
            status_code=403,
            detail="Call is not active or accepted"
        )

    answered_at = to_utc(call.get("answeredAt"))

    if not start_at <= answered_at <= now:
        raise HTTPException(
            status_code=403,
            detail="Invalid call acceptance time"
        )

    # ======================================
    # GENERATE PRIVATE CHANNEL
    # ======================================

    channel_key = f"{appointment_id}:{callId}"

    channel_name = (
        "talkiepal_"
        + hashlib.sha256(
            channel_key.encode("utf-8")
        ).hexdigest()[:32]
    )

    agora_uid = agora_uid_for(firebase_uid)

    if agora_uid_for(parent_id) == agora_uid_for(therapist_id):
        raise HTTPException(
            status_code=409,
            detail="Agora UID collision"
        )

    # ======================================
    # TOKEN EXPIRATION
    # ======================================

    now = datetime.now(timezone.utc)

    expires_at = int(end_at.timestamp())

    if expires_at <= int(now.timestamp()):
        raise HTTPException(
            status_code=403,
            detail="Session ended"
        )

    # ======================================
    # BUILD AGORA TOKEN
    # ======================================

    try:

        token = RtcTokenBuilder.buildTokenWithUid(
            app_id,
            certificate,
            channel_name,
            agora_uid,
            1,
            expires_at
        )

        if not token:
            raise ValueError("Empty Agora token")

    except Exception:

        logger.exception("Agora token generation failed")

        raise HTTPException(
            status_code=500,
            detail="Could not generate Agora token"
        )

    # ======================================
    # RETURN VIDEO CALL CREDENTIALS
    # ======================================

    return {
        "appId": app_id,
        "token": token,
        "channelName": channel_name,
        "uid": agora_uid,
        "appointmentId": appointment_id,
        "callId": callId,
        "expiresAt": expires_at,
        "sessionEndAt": end_at.isoformat(),
    }