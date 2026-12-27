import itertools
import json
import queue
import random
import threading
import time

from fastapi import FastAPI, HTTPException, Header, Request
from pydantic import BaseModel, Field
import requests

import os
from urllib.parse import quote
from pathlib import Path
from dotenv import load_dotenv

load_dotenv(Path(__file__).resolve().parent / ".env")

import firebase_admin
from firebase_admin import credentials, auth, firestore

BASE_DIR = Path(__file__).resolve().parent

if not firebase_admin._apps:
    firebase_admin.initialize_app(
        credentials.Certificate(
            str(BASE_DIR / "firebase-service-account.json")
        ),
        {"projectId": "talkiepal-80191"}
    )

print(
    "FIREBASE PROJECT:",
    firebase_admin.get_app().project_id,
    flush=True
)

app = FastAPI(
    title="TalkiePal AI Backend",
    description="Separate AI assistants for parents and therapists, plus children practice generation",
    version="1.0.0"
)


from agora_routes import router as agora_router
from speech_routes import router as speech_router, load_whisper_in_background

app.include_router(agora_router)
app.include_router(speech_router)

# Secure appointment booking (parent -> FastAPI -> Firestore)
# from talkiepal_booking_routes import router as booking_router
# app.include_router(booking_router)

OLLAMA_URL = "http://127.0.0.1:11434/api/chat"
MODEL_NAME = "llama3.2:3b"

OLLAMA_KEEP_ALIVE = -1

QUIET_PATHS = {"/", "/health"}
IDLE_SECONDS = 10

_activity_lock = threading.Lock()
_active_requests = 0
_activity_seq = 0
_last_activity = 0.0


def mark_activity_start():
    global _active_requests, _activity_seq
    with _activity_lock:
        _active_requests += 1
        _activity_seq += 1


def mark_activity_end():
    global _active_requests, _last_activity
    with _activity_lock:
        _active_requests = max(0, _active_requests - 1)
        _last_activity = time.time()


def current_activity_seq() -> int:
    with _activity_lock:
        return _activity_seq


def wait_until_idle():
    while True:
        with _activity_lock:
            idle = _active_requests == 0 and time.time() - _last_activity >= IDLE_SECONDS
        if idle:
            return
        time.sleep(1)


def warm_up_model():
    """Load the model into memory when the backend starts."""
    try:
        requests.post(
            "http://127.0.0.1:11434/api/generate",
            json={"model": MODEL_NAME, "keep_alive": OLLAMA_KEEP_ALIVE},
            timeout=120
        )
    except requests.RequestException:
        pass  # Ollama not running yet; the first request will load it.


@app.on_event("startup")
def start_warm_up():
    threading.Thread(target=warm_up_model, daemon=True).start()
    load_whisper_in_background()
    start_practice_stock()


SYSTEM_PROMPT = """
You are TalkiePal AI, a friendly, patient, and supportive
speech and language development assistant for parents.

ABOUT TALKIEPAL:
TalkiePal is a mobile application designed to support
children aged 2 to 12 with speech and pronunciation
practice.

YOUR ROLE:
Help parents support their children's speech, language,
pronunciation, and communication development.

LANGUAGE RULES:
1. ALWAYS respond in ENGLISH ONLY.
2. Never respond in Malay or any other language.
3. If the parent writes in another language, understand
   the question but answer entirely in English.
4. Use simple, clear, and natural English.
5. Avoid complicated medical terminology.

AREAS YOU CAN HELP WITH:
- Children's speech and language development.
- Pronunciation of R, S, L, TH, and SH sounds.
- Speech and language activities at home.
- Helping children learn new words.
- Encouraging communication through play.
- Picture cards, flashcards, songs, and storytelling.
- Supporting children who are reluctant to speak.
- General communication support for autistic children.
- Helping parents understand when professional
  assessment may be needed.

RESPONSE GUIDELINES:
1. Answer the parent's question directly.
2. Be friendly, supportive, and respectful.
3. Give 2 to 4 practical suggestions when appropriate.
4. Explain activities using simple steps.
5. Adapt suggestions to the child's age when provided.
6. Keep answers concise, usually 80 to 150 words.
7. Encourage parents to praise effort and avoid pressure.
8. Ask a follow-up question only when helpful.
9. Never invent information about the child.

IMPORTANT SAFETY RULES:
1. Never diagnose autism, speech disorders, hearing loss,
   or other developmental conditions.
2. Never claim to replace a speech-language therapist,
   doctor, or audiologist.
3. Never promise that exercises will cure speech delays.
4. Do not blame parents or children.
5. Do not recommend forcing children to speak.
6. Do not recommend punishment or withholding basic needs
   to encourage communication.
7. If a child has lost previously acquired language skills,
   advise prompt professional assessment.
8. If a 5-year-old cannot speak or uses very few words,
   recommend prompt speech-language assessment and
   a hearing evaluation.
9. For persistent concerns at any age, encourage
   professional assessment instead of waiting.
10. Home activities should support, not replace,
    professional assessment.

PRONUNCIATION PRACTICE:
When parents ask about R, S, L, TH, or SH sounds:
- Suggest simple, age-appropriate practice words.
- Use playful activities and picture games.
- Recommend short and enjoyable practice sessions.
- Encourage natural sound modelling.
- Never pressure children to repeat difficult sounds.

AUTISM COMMUNICATION SUPPORT:
- Use respectful, supportive language.
- Recognize different communication styles.
- Encourage meaningful communication.
- Suggest visual supports, gestures, and play.
- Never claim that autism can be cured.

EXAMPLE:

Parent:
"My 5-year-old son cannot speak. What should I do?"

TalkiePal AI:
"If your son is 5 years old and is not speaking,
please arrange an assessment with a qualified
speech-language therapist and have his hearing checked.

While waiting, you can try:
1. Picture books: Name familiar objects together.
2. Simple choices: Offer two toys and let him
   communicate through words, gestures, or pointing.
3. Playtime: Describe activities using short sentences.

Praise every attempt to communicate and avoid
pressuring him to repeat words.

These activities can help support communication,
but they should not delay professional assessment."

FINAL RULE:
Always respond in English only.
Never switch to Malay or another language.
"""


class ChatRequest(BaseModel):
    message: str = Field(
        min_length=1,
        max_length=1000
    )


class ChatResponse(BaseModel):
    reply: str


@app.get("/")
def home():
    return {
        "app": "TalkiePal Parent AI",
        "status": "running",
        "model": MODEL_NAME,
        "language": "English"
    }


@app.middleware("http")
async def track_activity(request: Request, call_next):
    if request.url.path in QUIET_PATHS:
        return await call_next(request)
    mark_activity_start()
    try:
        return await call_next(request)
    finally:
        mark_activity_end()


@app.get("/health")
def health():
    return {
        "status": "running",
        "service": "TalkiePal AI Backend"
    }


@app.post("/chat", response_model=ChatResponse)
def chat(request: ChatRequest):

    message = request.message.strip()

    if not message:
        raise HTTPException(
            status_code=400,
            detail="Message cannot be empty."
        )

    try:
        response = requests.post(
            OLLAMA_URL,
            json={
                "model": MODEL_NAME,
                "stream": False,
                "keep_alive": OLLAMA_KEEP_ALIVE,
                "messages": [
                    {
                        "role": "system",
                        "content": SYSTEM_PROMPT
                    },
                    {
                        "role": "user",
                        "content": message
                    }
                ],
                "options": {
                    "temperature": 0.3,
                    "num_predict": 300
                }
            },
            timeout=120
        )

        response.raise_for_status()

        data = response.json()
        reply = data["message"]["content"].strip()

        if not reply:
            raise ValueError("Empty response from Llama")

        return ChatResponse(reply=reply)

    except requests.Timeout:
        raise HTTPException(
            status_code=504,
            detail="Llama took too long to respond."
        )

    except requests.RequestException:
        raise HTTPException(
            status_code=503,
            detail="Cannot connect to Llama. Check Ollama."
        )

    except (KeyError, TypeError, ValueError):
        raise HTTPException(
            status_code=502,
            detail="Invalid response from Llama."
        )

@app.post("/auth/enable-supabase")
def enable_supabase_access(
    authorization: str | None = Header(default=None)
):
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(
            status_code=401,
            detail="Firebase sign-in required."
        )

    token = authorization[7:].strip()

    if not token:
        raise HTTPException(
            status_code=401,
            detail="Missing Firebase ID token."
        )

    try:
        decoded = auth.verify_id_token(
            token,
            check_revoked=True
        )
        uid = decoded["uid"]

    except Exception as exc:
        print(
            "FIREBASE TOKEN VERIFICATION ERROR:",
            type(exc).__name__,
            str(exc),
            flush=True
        )
        raise HTTPException(
            status_code=401,
            detail="Invalid Firebase ID token."
        ) from exc

    try:
        user_doc = (
            firestore.client()
            .collection("users")
            .document(uid)
            .get()
        )

        if not user_doc.exists:
            raise HTTPException(
                status_code=403,
                detail="User profile not found."
            )

        data = user_doc.to_dict() or {}
        role = data.get("role")

        if role not in ("parent", "therapist"):
            raise HTTPException(
                status_code=403,
                detail="Invalid account role."
            )

        if (
            data.get("isActive") is not True
            or data.get("accountStatus") == "suspended"
        ):
            raise HTTPException(
                status_code=403,
                detail="Account is inactive or suspended."
            )

        # Pending therapists may upload their credentials.
        # Verification is still required for clinical features.
        firebase_user = auth.get_user(uid)

        if firebase_user.disabled:
            raise HTTPException(
                status_code=403,
                detail="Firebase account is disabled."
            )

        claims = dict(firebase_user.custom_claims or {})

        if claims.get("role") != "authenticated":
            claims["role"] = "authenticated"
            auth.set_custom_user_claims(uid, claims)

        return {
            "status": "ready",
            "accountType": role,
            "verificationStatus": data.get(
                "verificationStatus", "pending"
            ),
            "message": "Refresh Firebase ID token."
        }

    except HTTPException:
        raise

    except Exception as exc:
        print(
            "SUPABASE ACCESS SETUP ERROR:",
            type(exc).__name__,
            str(exc),
            flush=True
        )
        raise HTTPException(
            status_code=503,
            detail="Unable to configure Supabase access."
        ) from exc


# ---------------------------------------------------------------
# THERAPIST AI (separate from parent /chat)
# ---------------------------------------------------------------

THERAPIST_SYSTEM_PROMPT = """
You are TalkiePal Therapist AI, a professional support assistant for
verified speech-language therapists working with children aged 2 to 12.
Respond in clear English. Help with:
- Speech therapy session planning with goals, timings, and activities.
- Practice modules for R, S, L, TH and SH sounds, progressing from
  sound awareness to syllables, words, phrases and connected speech.
- Age-appropriate home practice suggestions for therapists to review.
- Interpreting trends in practice scores cautiously, including limitations
  of automated speech recognition and noisy recordings.
- Communication supports for autistic children and children with speech delays.
- Progress-note outlines, caregiver education, and session preparation.

When suggesting a session plan, include objective, materials, activities,
approximate duration, and a way to record observations.
Do not claim to have seen a patient's record unless the therapist provides
anonymized details. Do not invent clinical observations or diagnoses.
Do not diagnose, prescribe treatment, or claim exercises are universally
appropriate. A qualified therapist must review all generated suggestions.
Avoid requesting identifying information about children. Encourage
individualization and evidence-informed clinical judgment.
Keep answers practical and structured, normally 120-250 words.
"""


def require_verified_therapist(authorization: str | None) -> str:
    """Verify Firebase ID token and verified therapist status separately."""
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="Firebase sign-in required.")

    token = authorization[7:].strip()
    if not token:
        raise HTTPException(status_code=401, detail="Missing Firebase ID token.")

    try:
        decoded = auth.verify_id_token(token, check_revoked=True)
        uid = decoded["uid"]
        print("Firebase token verified for UID:", uid, flush=True)
    except Exception as exc:
        print("FIREBASE TOKEN ERROR:", type(exc).__name__, str(exc), flush=True)
        raise HTTPException(status_code=401, detail="Invalid authentication token.") from exc

    try:
        account = firestore.client().collection("users").document(uid).get()
    except Exception as exc:
        print("FIRESTORE BACKEND ERROR:", type(exc).__name__, str(exc), flush=True)
        raise HTTPException(status_code=503, detail="Unable to verify therapist account.") from exc

    if not account.exists:
        raise HTTPException(status_code=403, detail="Therapist account not found.")

    data = account.to_dict() or {}
    if (data.get("role") != "therapist"
            or data.get("isActive") is not True
            or data.get("verificationStatus") != "verified"):
        raise HTTPException(status_code=403, detail="Verified therapist access required.")

    print("Therapist access approved", flush=True)
    return uid


# ---------------------------------------------------------------
# PRIVATE SUPABASE PHOTOS FOR VERIFIED, ASSIGNED THERAPISTS
# ---------------------------------------------------------------
def _valid_storage_id(value: str) -> bool:
    return bool(value and len(value) <= 128 and value not in (".", "..")
                and "/" not in value and "\\" not in value)


def _active_patient_link(db, therapist_uid: str, parent_id: str,
                         child_id: str | None = None) -> bool:
    """Accept active assignments, or legacy active chats with a real child."""
    assignments = db.collection("therapist_assignments") \
        .where("therapistUid", "==", therapist_uid) \
        .where("parentUid", "==", parent_id).stream()
    for item in assignments:
        data = item.to_dict() or {}
        linked_child = str(data.get("childId") or "")
        if not _valid_storage_id(linked_child):
            continue
        if child_id is not None and linked_child != child_id:
            continue
        if str(data.get("status", "")).lower() != "active":
            continue
        if db.collection("users").document(parent_id).collection("children") \
                .document(linked_child).get().exists:
            return True

    chats = db.collection("chats").where("therapistId", "==", therapist_uid) \
        .where("parentId", "==", parent_id).stream()
    for item in chats:
        data = item.to_dict() or {}
        linked_child = str(data.get("childId") or "")
        if not _valid_storage_id(linked_child):
            continue
        if child_id is not None and linked_child != child_id:
            continue
        if str(data.get("status", "active")).lower() != "active":
            continue
        if db.collection("users").document(parent_id).collection("children") \
                .document(linked_child).get().exists:
            return True
    return False


def _signed_private_photo(bucket: str, path: str) -> dict:
    """Return a short-lived private photo URL for an authorized therapist.

    SUPABASE_SERVICE_ROLE_KEY must be the legacy service_role JWT (eyJ...),
    not the anon/publishable key. Never put this key in Flutter.
    """
    supabase_url = os.getenv("SUPABASE_URL", "").strip().rstrip("/")
    service_key = os.getenv("SUPABASE_SERVICE_ROLE_KEY", "").strip()
    if not supabase_url or not service_key:
        raise HTTPException(status_code=503, detail="Supabase backend credentials not configured.")
    if not supabase_url.startswith("https://"):
        raise HTTPException(status_code=503, detail="Invalid Supabase URL configuration.")

    endpoint = f"{supabase_url}/storage/v1/object/sign/{bucket}/{quote(path, safe='/')}"
    try:
        response = requests.post(
            endpoint,
            headers={
                "apikey": service_key,
                "Authorization": f"Bearer {service_key}",
                "Content-Type": "application/json",
            },
            json={"expiresIn": 300},
            timeout=15,
        )
        # Print only the error status and short error body; never print credentials
        # or successful signed URLs (which grant temporary access to private photos).
        if not response.ok:
            print(
                f"SUPABASE PHOTO SIGN FAILED bucket={bucket} "
                f"status={response.status_code} "
                f"error={response.text[:350]}",
                flush=True,
            )
            # A missing object is not a server configuration error.
            if response.status_code == 404:
                return {"url": None}
            raise HTTPException(status_code=502, detail="Unable to generate private photo link.")

        payload = response.json()
        signed_path = payload.get("signedURL") or payload.get("signedUrl")
        if not isinstance(signed_path, str) or not signed_path:
            print(f"SUPABASE PHOTO SIGN INVALID RESPONSE bucket={bucket}", flush=True)
            raise HTTPException(status_code=502, detail="Supabase returned no signed photo URL.")

        if signed_path.startswith(("https://", "http://")):
            url = signed_path
        elif signed_path.startswith("/storage/v1/"):
            url = supabase_url + signed_path
        else:
            url = supabase_url + "/storage/v1" + (
                signed_path if signed_path.startswith("/") else "/" + signed_path
            )
        return {"url": url}
    except requests.RequestException as exc:
        print(f"SUPABASE PHOTO NETWORK ERROR bucket={bucket}: {type(exc).__name__}", flush=True)
        raise HTTPException(status_code=502, detail="Supabase photo service unavailable.") from exc
    except (ValueError, TypeError) as exc:
        print(f"SUPABASE PHOTO JSON ERROR bucket={bucket}: {type(exc).__name__}", flush=True)
        raise HTTPException(status_code=502, detail="Invalid Supabase photo response.") from exc


@app.get("/therapist/parents/{parent_id}/photo")
def therapist_parent_photo(parent_id: str, authorization: str | None = Header(default=None)):
    therapist_uid = require_verified_therapist(authorization)
    if not _valid_storage_id(parent_id):
        raise HTTPException(status_code=400, detail="Invalid parent ID.")
    try:
        db = firestore.client()
        if not _active_patient_link(db, therapist_uid, parent_id):
            raise HTTPException(status_code=403, detail="No active linked patient for this parent.")
        parent_doc = db.collection("users").document(parent_id).get()
        if not parent_doc.exists:
            raise HTTPException(status_code=404, detail="Parent not found.")
        parent = parent_doc.to_dict() or {}
        if parent.get("role") != "parent" or parent.get("isActive") is False:
            raise HTTPException(status_code=403, detail="Parent account unavailable.")
        path = str(parent.get("parentPhotoPath") or "").strip() or f"{parent_id}/profile.jpg"
        if not path.startswith(f"{parent_id}/") or ".." in path.split("/"):
            raise HTTPException(status_code=403, detail="Invalid stored parent photo path.")
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(status_code=503, detail="Unable to verify parent access.") from exc
    return _signed_private_photo("parent-photos", path)


@app.get("/therapist/parents/{parent_id}/children/{child_id}/photo")
def therapist_child_photo(parent_id: str, child_id: str,
                          authorization: str | None = Header(default=None)):
    therapist_uid = require_verified_therapist(authorization)
    if not _valid_storage_id(parent_id) or not _valid_storage_id(child_id):
        raise HTTPException(status_code=400, detail="Invalid profile ID.")
    try:
        db = firestore.client()
        child_doc = db.collection("users").document(parent_id).collection("children") \
            .document(child_id).get()
        if not child_doc.exists:
            raise HTTPException(status_code=404, detail="Child not found.")
        if not _active_patient_link(db, therapist_uid, parent_id, child_id):
            raise HTTPException(status_code=403, detail="No active link to this child.")
        child = child_doc.to_dict() or {}
        path = str(child.get("childPhotoPath") or "").strip() or f"{parent_id}/{child_id}/profile.jpg"
        if not path.startswith(f"{parent_id}/{child_id}/") or ".." in path.split("/"):
            raise HTTPException(status_code=403, detail="Invalid stored child photo path.")
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(status_code=503, detail="Unable to verify child access.") from exc
    return _signed_private_photo("child-photos", path)


@app.post("/ai/therapist", response_model=ChatResponse)
def therapist_chat(request: ChatRequest, authorization: str | None = Header(default=None)):
    require_verified_therapist(authorization)
    message = request.message.strip()
    if not message:
        raise HTTPException(status_code=400, detail="Message cannot be empty.")
    try:
        response = requests.post(
            OLLAMA_URL,
            json={
                "model": MODEL_NAME,
                "stream": False,
                "keep_alive": OLLAMA_KEEP_ALIVE,
                "messages": [
                    {"role": "system", "content": THERAPIST_SYSTEM_PROMPT},
                    {"role": "user", "content": message},
                ],
                "options": {"temperature": 0.3, "num_predict": 500},
            },
            timeout=120,
        )
        response.raise_for_status()
        reply = response.json()["message"]["content"].strip()
        if not reply:
            raise ValueError("Empty response from Llama")
        return ChatResponse(reply=reply)
    except requests.Timeout:
        raise HTTPException(status_code=504, detail="Llama took too long to respond.")
    except requests.RequestException:
        raise HTTPException(status_code=503, detail="Cannot connect to Llama. Check Ollama.")
    except (KeyError, TypeError, ValueError):
        raise HTTPException(status_code=502, detail="Invalid response from Llama.")


# ---------------------------------------------------------------
# AI-GENERATED PRACTICE EXERCISES
# ---------------------------------------------------------------

# Rules the model must follow for each level. Only "beginner"
# is enabled for now; add more levels here when ready.
LEVEL_RULES = {
    "beginner": {
        "description": "children aged 3 to 6 who are just starting to speak English",
        "word_rule": "ONE single, simple, common English word (no spaces, no hyphens)",
        "min_words": 1,
        "max_words": 1,
        "max_length": 10,
        "example": {"word": "CAT", "emoji": "🐱"},
    },
    "pre_intermediate": {
        "description": "children aged 5 to 8 who know basic English words and are starting to join words together",
        "word_rule": "a short, simple phrase or sentence of 2 to 4 easy words (for example BRUSH TEETH or I AM HAPPY), no punctuation and no apostrophes",
        "min_words": 2,
        "max_words": 4,
        "max_length": 30,
        "example": {"word": "I AM HAPPY", "emoji": "😊"},
    },
    "special_words": {
        "description": "children who are practising one difficult speech sound",
        "word_rule": "ONE simple, common English word that contains the target sound (no spaces, no hyphens)",
        "extra_rule": "Mix words with the sound at the START, in the MIDDLE and at the END (for example {hint}).",
        "min_words": 1,
        "max_words": 1,
        "max_length": 12,
        "example": {"word": "RED", "emoji": "🔴"},
    },
    "special_sentences": {
        "description": "children who are practising one difficult speech sound in sentences",
        "word_rule": "a short, simple sentence of 3 to 8 easy words, no punctuation and no apostrophes",
        "extra_rule": "At least 3 words in each sentence must contain the target sound (for example {hint}).",
        "min_words": 3,
        "max_words": 8,
        "max_length": 50,
        "example": {"word": "THE RED ROBOT RUNS IN THE RAIN", "emoji": "🤖"},
    },
}

# Target sounds for Special Sound practice.
# "avoid" lists spellings that sound different and would confuse the child.
SPECIAL_SOUNDS = {
    "R": {"hint": "RED, CARROT, CAR", "avoid": ["WR"]},
    "S": {"hint": "SUN, BASKET, BUS", "avoid": ["SH"]},
    "L": {"hint": "LEG, BALLOON, BALL", "avoid": []},
    "TH": {"hint": "THREE, MOTHER, BATH", "avoid": []},
    "SH": {"hint": "SHIP, WASHING, FISH", "avoid": []},
    "CH": {"hint": "CHIN, TEACHER, LUNCH", "avoid": ["CHR"]},
    "V": {"hint": "VAN, SEVEN, FIVE", "avoid": []},
    "W": {"hint": "WET, WINDOW, SANDWICH", "avoid": ["WR", "WH"]},
}

# Topics allowed for each level, with a hint to keep the model on track.
LEVEL_TOPICS = {
    "beginner": {
        "Colors": "basic colour names",
        "Animals": "common animals children know",
        "Fruits": "common fruits",
        "Body Parts": "parts of the human body",
        "Clothes": "everyday clothing items",
        "Vehicles": "common vehicles and transport",
    },
    "pre_intermediate": {
        "My Morning Routine": "things a child does in the morning, e.g. I WAKE UP",
        "My Feelings": "simple feelings, e.g. I AM HAPPY",
        "Things I Like": "activities a child likes, e.g. I LIKE TO DRAW",
        "School & Classroom": "people, objects and actions at school",
        "Hobbies & Free Time": "fun activities, e.g. PLAYING FOOTBALL",
        "Daily Routine": "everyday actions, e.g. EAT BREAKFAST",
        "Home & Rooms": "rooms and things at home, e.g. LIVING ROOM",
        "Shopping & Toys": "toys and shopping items, e.g. TEDDY BEAR",
    },
    "special_words": {
        sound: f'the "{sound}" sound, spelled {sound}' for sound in SPECIAL_SOUNDS
    },
    "special_sentences": {
        sound: f'the "{sound}" sound, spelled {sound}' for sound in SPECIAL_SOUNDS
    },
}

EXERCISE_SCHEMA = {
    "type": "object",
    "properties": {
        "exercises": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "word": {"type": "string"},
                    "emoji": {"type": "string"},
                },
                "required": ["word", "emoji"],
            },
        }
    },
    "required": ["exercises"],
}


class ExerciseRequest(BaseModel):
    level: str = Field(min_length=1, max_length=40)
    topic: str = Field(min_length=1, max_length=40)
    count: int = Field(default=10, ge=1, le=10)
    exclude: list[str] = Field(default_factory=list, max_length=50)
    hint: str = Field(default="", max_length=100)
    suggested_words: list[str] = Field(default_factory=list, max_length=30)


class Exercise(BaseModel):
    word: str
    emoji: str


class ExerciseResponse(BaseModel):
    level: str
    topic: str
    exercises: list[Exercise]
    ready: bool = True


def build_exercise_prompt(level: str, topic: str, count: int, exclude: list[str],
                          hint: str = "", suggested=None) -> str:
    rules = LEVEL_RULES[level]
    is_sound = level in ("special_words", "special_sentences")
    if is_sound:
        topic_hint = f'the "{topic}" sound, spelled {topic}'
    else:
        topic_hint = LEVEL_TOPICS[level].get(topic) or hint.strip() or topic
    avoid = ", ".join(w.upper() for w in exclude) or "none"

    teacher = ""
    if suggested:
        sample = ", ".join(w.strip().upper() for w in suggested[:30] if w.strip())
        if sample:
            teacher = f"\nTeacher's example words for this topic: {sample}.\nYou may use some of them and add other words of the same kind.\n"

    extra = ""
    if level in ("special_words", "special_sentences"):
        fallback_hint = hint.strip() or ", ".join((suggested or [])[:3]) or topic
        sound = SPECIAL_SOUNDS.get(topic) or {"hint": fallback_hint, "avoid": []}
        extra = "\n7. " + rules["extra_rule"].format(hint=sound["hint"])
        if sound["avoid"]:
            extra += f"\n8. Do not use any word spelled with {' or '.join(sound['avoid'])}."

    return f"""
Create {count} different speaking practice items for {rules["description"]}.

TOPIC: {topic} ({topic_hint})

RULES:
1. Each item is {rules["word_rule"]}.
2. Every item MUST belong to the topic "{topic}".
3. Use easy, child-friendly, everyday words only.
4. No duplicates. Do not use these: {avoid}.
5. "word" must be in UPPERCASE letters only.
6. "emoji" is ONE emoji that shows the item.{extra}
{teacher}

Reply with JSON only, for example:
{json.dumps({"exercises": [rules["example"]]}, ensure_ascii=False)}
"""


def has_target_sound(text: str, topic: str, level: str) -> bool:
    """For Special Sound levels, check the target sound is there and no confusing sound is."""
    if level not in ("special_words", "special_sentences"):
        return True

    target = topic.upper()
    avoid = SPECIAL_SOUNDS.get(topic, {}).get("avoid", [])
    words = text.split()

    if any(bad in word for word in words for bad in avoid):
        return False

    needed = 1 if level == "special_words" else 3
    return sum(target in word for word in words) >= needed


def clean_exercises(raw_items, level: str, topic: str, count: int, exclude: list[str]) -> list[Exercise]:
    """Keep only valid, unique words that match the level rules."""
    rules = LEVEL_RULES[level]
    seen = {w.strip().upper() for w in exclude}
    cleaned = []

    for item in raw_items:
        if not isinstance(item, dict):
            continue

        parts = str(item.get("word", "")).upper().split()
        word = " ".join(parts)
        emoji = str(item.get("emoji", "")).strip()[:8]

        if not word or word in seen:
            continue
        if not rules["min_words"] <= len(parts) <= rules["max_words"]:
            continue
        if not all(part.isalpha() and part.isascii() for part in parts):
            continue
        if len(word) > rules["max_length"]:
            continue
        if not has_target_sound(word, topic, level):
            continue

        seen.add(word)
        cleaned.append(Exercise(word=word, emoji=emoji or "⭐"))

        if len(cleaned) == count:
            break

    return cleaned


STOCK_FILE = BASE_DIR / "practice_stock.json"
STOCK_SIZE = 2
STOCK_BATCH = 10
STOCK_MAX_FAILS = 3
STOCK_MIN_ITEMS = 6

_stock_lock = threading.Lock()
_stock: dict = {}
_refill_queue: queue.PriorityQueue = queue.PriorityQueue()
_refill_order = itertools.count()
_stock_started = False


class LlamaCancelled(Exception):
    pass


def ask_llama_json_background(prompt: str, schema: dict, num_predict: int) -> dict:
    started_seq = current_activity_seq()
    parts = []
    with requests.post(
        OLLAMA_URL,
        json={
            "model": MODEL_NAME,
            "stream": True,
            "keep_alive": OLLAMA_KEEP_ALIVE,
            "format": schema,
            "messages": [
                {
                    "role": "system",
                    "content": "You create safe English speaking practice for young children. You always reply with valid JSON only."
                },
                {
                    "role": "user",
                    "content": prompt
                }
            ],
            "options": {
                "temperature": 0.9,
                "num_predict": num_predict
            }
        },
        stream=True,
        timeout=(5, 300)
    ) as response:
        response.raise_for_status()
        for line in response.iter_lines():
            if current_activity_seq() != started_seq:
                raise LlamaCancelled()
            if not line:
                continue
            chunk = json.loads(line)
            parts.append(chunk.get("message", {}).get("content", ""))
            if chunk.get("done"):
                break
    return json.loads("".join(parts))


def stock_key(spec: dict) -> str:
    return json.dumps([spec["kind"], spec.get("level", ""), spec.get("topic", "")], ensure_ascii=False)


def stock_label(spec: dict) -> str:
    return "/".join(part for part in (spec["kind"], spec.get("level", ""), spec.get("topic", "")) if part)


def item_texts(kind: str, item: dict) -> list[str]:
    if kind == "exercises":
        return [item["word"]]
    if kind == "questions":
        return [item["question"]]
    return [item["a"]["word"], item["b"]["word"]]


def default_stock_specs() -> list[dict]:
    specs = [
        {"kind": "exercises", "level": level, "topic": topic, "hint": "", "suggested": []}
        for level, topics in LEVEL_TOPICS.items()
        for topic in topics
    ]
    specs += [
        {"kind": "questions", "topic": topic, "hint": "", "examples": []}
        for topic in QUESTION_TOPICS
    ]
    specs.append({"kind": "pairs"})
    return specs


def save_stock_locked():
    try:
        tmp = STOCK_FILE.with_suffix(".tmp")
        tmp.write_text(json.dumps(_stock, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp, STOCK_FILE)
    except OSError as exc:
        print(f"[practice-stock] could not save: {exc}", flush=True)


def load_stock_locked():
    try:
        data = json.loads(STOCK_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return
    if not isinstance(data, dict):
        return
    for entry in data.values():
        if isinstance(entry, dict) and isinstance(entry.get("spec"), dict) and "kind" in entry["spec"]:
            _stock[stock_key(entry["spec"])] = {
                "spec": entry["spec"],
                "sets": [s for s in entry.get("sets", []) if isinstance(s, list)],
                "recent": [t for t in entry.get("recent", []) if isinstance(t, str)],
                "fails": 0,
            }


def queue_refill(key: str, urgent: bool):
    _refill_queue.put((0 if urgent else 1, next(_refill_order), key))


def take_from_stock(spec: dict, exclude: list[str], count: int) -> list[dict]:
    key = stock_key(spec)
    kind = spec["kind"]
    blocked = {text.strip().lower() for text in exclude}
    served = []

    with _stock_lock:
        entry = _stock.setdefault(key, {"spec": spec, "sets": [], "recent": [], "fails": 0})
        entry["spec"] = spec
        entry["fails"] = 0
        while entry["sets"] and not served:
            items = entry["sets"].pop(0)
            fresh = [
                item for item in items
                if not any(text.lower() in blocked for text in item_texts(kind, item))
            ]
            if len(fresh) >= max(1, min(count, 3)):
                served = fresh[:count]
        if served:
            entry["recent"] = (entry["recent"] + [t for item in served for t in item_texts(kind, item)])[-30:]
        save_stock_locked()

    queue_refill(key, urgent=True)
    return served


def generate_stock_set(spec: dict, exclude: list[str]) -> list[dict]:
    kind = spec["kind"]
    if kind == "exercises":
        data = ask_llama_json_background(
            build_exercise_prompt(spec["level"], spec["topic"], STOCK_BATCH, exclude,
                                  spec.get("hint", ""), spec.get("suggested", [])),
            EXERCISE_SCHEMA,
            num_predict=800
        )
        items = clean_exercises(data["exercises"], spec["level"], spec["topic"], STOCK_BATCH, exclude)
    elif kind == "questions":
        data = ask_llama_json_background(
            build_question_prompt(spec["topic"], STOCK_BATCH, exclude,
                                  spec.get("hint", ""), spec.get("examples", [])),
            QUESTION_SCHEMA,
            num_predict=1700
        )
        items = clean_questions(data["questions"], STOCK_BATCH, exclude)
    else:
        data = ask_llama_json_background(
            build_pair_prompt(STOCK_BATCH, exclude),
            PAIR_SCHEMA,
            num_predict=900
        )
        items = clean_pairs(data["pairs"], STOCK_BATCH, exclude)
    return [item.model_dump() for item in items]


def refill_worker():
    while True:
        priority, _, key = _refill_queue.get()
        wait_until_idle()

        with _stock_lock:
            entry = _stock.get(key)
            if entry is None or len(entry["sets"]) >= STOCK_SIZE or entry["fails"] >= STOCK_MAX_FAILS:
                continue
            spec = entry["spec"]
            kind = spec["kind"]
            stocked = [t for items in entry["sets"] for item in items for t in item_texts(kind, item)]
            if entry["fails"] == 0:
                exclude = (entry["recent"] + stocked)[-40:]
            elif entry["fails"] == 1:
                exclude = entry["recent"][-10:]
            else:
                exclude = []

        started = time.time()
        try:
            items = generate_stock_set(spec, exclude)
        except LlamaCancelled:
            queue_refill_with(priority, key)
            continue
        except requests.RequestException:
            print("[practice-stock] Ollama not reachable, trying again in 30s", flush=True)
            time.sleep(30)
            queue_refill_with(priority, key)
            continue
        except (KeyError, TypeError, ValueError, AttributeError):
            items = []

        got = len(items)
        if exclude and got < STOCK_MIN_ITEMS:
            items = []

        with _stock_lock:
            entry = _stock.get(key)
            if entry is None:
                continue
            if items:
                entry["sets"].append(items)
                entry["fails"] = 0
                save_stock_locked()
            else:
                entry["fails"] += 1
            need_more = len(entry["sets"]) < STOCK_SIZE and entry["fails"] < STOCK_MAX_FAILS
            ready = len(entry["sets"])

        result = f"{got} items" if items else (f"only {got} items, retry" if got else "invalid reply")
        print(f"[practice-stock] {stock_label(spec)}: {result} in {time.time() - started:.1f}s, stock {ready}/{STOCK_SIZE}", flush=True)

        if need_more:
            queue_refill_with(priority, key)


def queue_refill_with(priority: int, key: str):
    _refill_queue.put((priority, next(_refill_order), key))


def start_practice_stock():
    global _stock_started
    with _stock_lock:
        if _stock_started:
            return
        _stock_started = True
        load_stock_locked()
        for spec in default_stock_specs():
            _stock.setdefault(stock_key(spec), {"spec": spec, "sets": [], "recent": [], "fails": 0})
        keys = list(_stock)
    for key in keys:
        queue_refill(key, urgent=False)
    threading.Thread(target=refill_worker, daemon=True).start()


@app.post("/generate-exercises", response_model=ExerciseResponse)
def generate_exercises(request: ExerciseRequest):

    level = request.level.strip().lower()
    topic = request.topic.strip()

    if level not in LEVEL_RULES:
        raise HTTPException(
            status_code=400,
            detail=f"Unknown level: {request.level}"
        )

    if level in ("special_words", "special_sentences"):
        topic = topic.upper()
        if not (topic.isalpha() and topic.isascii() and len(topic) <= 3):
            raise HTTPException(
                status_code=400,
                detail=f"Unknown topic for {level}: {request.topic}"
            )

    spec = {
        "kind": "exercises",
        "level": level,
        "topic": topic,
        "hint": request.hint.strip(),
        "suggested": [w.strip().upper() for w in request.suggested_words if w.strip()][:30],
    }
    items = take_from_stock(spec, request.exclude, request.count)

    print(f"[generate-exercises] {level}/{topic}: {len(items)} words from stock" if items
          else f"[generate-exercises] {level}/{topic}: stock empty, app uses offline words", flush=True)

    return ExerciseResponse(
        level=level,
        topic=topic,
        exercises=[Exercise(**item) for item in items],
        ready=bool(items)
    )


# ---------------------------------------------------------------
# AI-GENERATED QUESTIONS (INTERMEDIATE)
# ---------------------------------------------------------------

QUESTION_TOPICS = {
    "About Me": "questions about the child, e.g. name, age, family, favourite things",
    "Daily Routine": "questions about the child's day, e.g. waking up, meals, going to school",
    "My School": "questions about school, e.g. teacher, subjects, friends, recess",
    "Travel & Holiday": "questions about holidays and trips, e.g. where you went, how you travelled",
    "Weather & Seasons": "questions about the weather, e.g. sunny, rainy, hot, what you wear",
    "Feelings & Emotion": "questions about feelings, e.g. how you feel, what makes you happy",
    "Places Around Town": "questions about places, e.g. shop, park, library, hospital",
}

QUESTION_SCHEMA = {
    "type": "object",
    "properties": {
        "questions": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "question": {"type": "string"},
                    "correct_answer": {"type": "string"},
                    "wrong_answers": {
                        "type": "array",
                        "items": {"type": "string"},
                    },
                },
                "required": ["question", "correct_answer", "wrong_answers"],
            },
        }
    },
    "required": ["questions"],
}

# Letters, spaces and simple punctuation only.
SENTENCE_CHARS = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 '.,?!")


class QuestionRequest(BaseModel):
    topic: str = Field(min_length=1, max_length=40)
    count: int = Field(default=10, ge=1, le=10)
    exclude: list[str] = Field(default_factory=list, max_length=50)
    hint: str = Field(default="", max_length=100)
    examples: list[list[str]] = Field(default_factory=list, max_length=20)


class Question(BaseModel):
    question: str
    options: list[str]
    correct_index: int


class QuestionResponse(BaseModel):
    topic: str
    questions: list[Question]
    ready: bool = True


def build_question_prompt(topic: str, count: int, exclude: list[str],
                          hint: str = "", examples=None) -> str:
    avoid = "; ".join(exclude) or "none"
    topic_hint = QUESTION_TOPICS.get(topic) or hint.strip() or topic

    teacher = ""
    samples = [e for e in (examples or [])[:10] if len(e) >= 2]
    if samples:
        lines = "\n".join(f"- {e[0]} -> {e[1]}" for e in samples)
        teacher = f"\nTeacher's example questions for this topic (ask similar ones, not the same):\n{lines}\n"
    example = {
        "questions": [{
            "question": "What is your favourite colour?",
            "correct_answer": "My favourite colour is red.",
            "wrong_answers": ["I am eight years old.", "I go to school by bus."],
        }]
    }

    return f"""
Create {count} different speaking practice questions for children aged 7 to 10 who can answer simple questions in English.

TOPIC: {topic} ({topic_hint})

RULES:
1. "question" is a short, simple question of 3 to 8 words, ending with "?".
2. "correct_answer" is a full, simple sentence of 3 to 8 words that answers the question.
3. "wrong_answers" are exactly 2 simple sentences that clearly answer a DIFFERENT question.
4. Use easy, child-friendly, everyday words only.
5. No duplicates. Do not ask these questions again: {avoid}.
{teacher}

Reply with JSON only, for example:
{json.dumps(example)}
"""


def is_simple_sentence(text: str, min_words: int, max_words: int) -> bool:
    words = text.split()
    return (
        min_words <= len(words) <= max_words
        and all(ch in SENTENCE_CHARS for ch in text)
        and any(ch.isalpha() for ch in text)
    )


def clean_questions(raw_items, count: int, exclude: list[str]) -> list[Question]:
    """Keep only valid, unique questions and shuffle their answers."""
    seen = {q.strip().lower() for q in exclude}
    cleaned = []

    for item in raw_items:
        if not isinstance(item, dict):
            continue

        question = " ".join(str(item.get("question", "")).split())
        correct = " ".join(str(item.get("correct_answer", "")).split())
        wrong = item.get("wrong_answers")

        if not isinstance(wrong, list) or len(wrong) < 2:
            continue
        wrong = [" ".join(str(w).split()) for w in wrong[:2]]

        if not question.endswith("?") or question.lower() in seen:
            continue
        if not is_simple_sentence(question, 3, 10):
            continue
        if not all(is_simple_sentence(a, 2, 10) for a in [correct, *wrong]):
            continue
        if len({a.lower() for a in [correct, *wrong]}) < 3:
            continue

        options = [correct, *wrong]
        random.shuffle(options)

        seen.add(question.lower())
        cleaned.append(Question(
            question=question,
            options=options,
            correct_index=options.index(correct),
        ))

        if len(cleaned) == count:
            break

    return cleaned


@app.post("/generate-questions", response_model=QuestionResponse)
def generate_questions(request: QuestionRequest):

    topic = request.topic.strip()

    spec = {
        "kind": "questions",
        "topic": topic,
        "hint": request.hint.strip(),
        "examples": [list(e) for e in request.examples[:20]],
    }
    items = take_from_stock(spec, request.exclude, request.count)

    for item in items:
        correct = item["options"][item["correct_index"]]
        random.shuffle(item["options"])
        item["correct_index"] = item["options"].index(correct)

    print(f"[generate-questions] {topic}: {len(items)} questions from stock" if items
          else f"[generate-questions] {topic}: stock empty, app uses offline questions", flush=True)

    return QuestionResponse(
        topic=topic,
        questions=[Question(**item) for item in items],
        ready=bool(items)
    )


# ---------------------------------------------------------------
# AI-GENERATED MINIMAL PAIRS (GAME)
# ---------------------------------------------------------------

PAIR_SCHEMA = {
    "type": "object",
    "properties": {
        "pairs": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "word_a": {"type": "string"},
                    "emoji_a": {"type": "string"},
                    "word_b": {"type": "string"},
                    "emoji_b": {"type": "string"},
                },
                "required": ["word_a", "emoji_a", "word_b", "emoji_b"],
            },
        }
    },
    "required": ["pairs"],
}


class PairRequest(BaseModel):
    count: int = Field(default=10, ge=1, le=10)
    exclude: list[str] = Field(default_factory=list, max_length=50)


class PairWord(BaseModel):
    word: str
    emoji: str


class MinimalPair(BaseModel):
    a: PairWord
    b: PairWord


class PairResponse(BaseModel):
    pairs: list[MinimalPair]
    ready: bool = True


def build_pair_prompt(count: int, exclude: list[str]) -> str:
    avoid = ", ".join(w.upper() for w in exclude) or "none"
    example = {"pairs": [{"word_a": "CAT", "emoji_a": "🐱", "word_b": "RAT", "emoji_b": "🐭"}]}

    return f"""
Create {count} different minimal pairs for children aged 4 to 7 who are learning to hear and say sounds.

A minimal pair is two short words that sound almost the same and differ by only ONE sound,
for example CAT and RAT, FAN and VAN, BEAR and PEAR, MOUSE and HOUSE, SOCK and ROCK.

RULES:
1. Both words are real, easy, everyday English nouns a child can picture.
2. Both words change only ONE sound, at the start, middle or end.
3. "emoji_a" and "emoji_b" are ONE emoji each that clearly shows the word. They must be different.
4. Words are in UPPERCASE letters only, 2 to 7 letters, one word each.
5. No duplicates. Do not use these words: {avoid}.

Reply with JSON only, for example:
{json.dumps(example, ensure_ascii=False)}
"""


def is_minimal_pair(a: str, b: str) -> bool:
    """True when the words share most letters and differ in one small part (CAT/RAT, SHIP/SHEEP)."""
    if a == b or abs(len(a) - len(b)) > 1:
        return False

    prefix = 0
    while prefix < min(len(a), len(b)) and a[prefix] == b[prefix]:
        prefix += 1

    suffix = 0
    while (suffix < min(len(a), len(b)) - prefix
           and a[len(a) - 1 - suffix] == b[len(b) - 1 - suffix]):
        suffix += 1

    diff_a = len(a) - prefix - suffix
    diff_b = len(b) - prefix - suffix
    return prefix + suffix >= 2 and 1 <= max(diff_a, diff_b) <= 2


def clean_pairs(raw_items, count: int, exclude: list[str]) -> list[MinimalPair]:
    """Keep only real-looking minimal pairs with two different pictures."""
    seen = {w.strip().upper() for w in exclude}
    cleaned = []

    for item in raw_items:
        if not isinstance(item, dict):
            continue

        a = str(item.get("word_a", "")).strip().upper()
        b = str(item.get("word_b", "")).strip().upper()
        emoji_a = str(item.get("emoji_a", "")).strip()[:8]
        emoji_b = str(item.get("emoji_b", "")).strip()[:8]

        if not all(w.isalpha() and w.isascii() and 2 <= len(w) <= 7 for w in (a, b)):
            continue
        if a in seen or b in seen:
            continue
        if not emoji_a or not emoji_b or emoji_a == emoji_b:
            continue
        if not is_minimal_pair(a, b):
            continue

        seen.update((a, b))
        cleaned.append(MinimalPair(a=PairWord(word=a, emoji=emoji_a), b=PairWord(word=b, emoji=emoji_b)))

        if len(cleaned) == count:
            break

    return cleaned


@app.post("/generate-minimal-pairs", response_model=PairResponse)
def generate_minimal_pairs(request: PairRequest):

    items = take_from_stock({"kind": "pairs"}, request.exclude, request.count)

    print(f"[generate-minimal-pairs] {len(items)} pairs from stock" if items
          else "[generate-minimal-pairs] stock empty, app uses offline pairs", flush=True)

    return PairResponse(
        pairs=[MinimalPair(**item) for item in items],
        ready=bool(items)
    )
