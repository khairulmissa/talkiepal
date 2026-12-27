import sys
import os
from pathlib import Path

from dotenv import load_dotenv

# =====================================================
# PROJECT CONFIGURATION
# =====================================================

BASE_DIR = Path(__file__).resolve().parent

AI_DIR = BASE_DIR / "ai_backend"
ADMIN_DIR = BASE_DIR / "admin_backend"

sys.path.insert(0, str(AI_DIR))
sys.path.insert(0, str(ADMIN_DIR))

load_dotenv(AI_DIR / ".env", override=True)

os.environ["GOOGLE_APPLICATION_CREDENTIALS"] = str(
    AI_DIR / "firebase-service-account.json"
)

# =====================================================
# IMPORT EXISTING BACKENDS
# =====================================================

from fastapi import FastAPI
from fastapi.routing import APIRoute
from fastapi.middleware.cors import CORSMiddleware

from ai_backend.main import app as ai_app, track_activity
from admin_backend.main import app as admin_app

# Import additional routers
from speech_routes import router as speech_router
from agora_routes import router as agora_router

# =====================================================
# UNIFIED FASTAPI APPLICATION
# =====================================================

app = FastAPI(
    title="TalkiePal Unified Backend",
    description="Central API for TalkiePal Application",
    version="1.0.0",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=[
        "http://localhost:59304",
        "http://127.0.0.1:59304",
    ],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)
app.middleware("http")(track_activity)

# =====================================================
# COMBINE EXISTING ROUTES
# =====================================================

for backend in (ai_app, admin_app):
    for route in backend.router.routes:
        if isinstance(route, APIRoute) and route.path != "/":
            app.router.routes.append(route)

    for handler in backend.router.on_startup:
        app.router.on_startup.append(handler)

    for handler in backend.router.on_shutdown:
        app.router.on_shutdown.append(handler)

# =====================================================
# INCLUDE SPEECH AND AGORA ROUTERS
# =====================================================

app.include_router(speech_router)
app.include_router(agora_router)

# =====================================================
# HOME
# =====================================================

@app.get("/")
def home():
    return {
        "app": "TalkiePal Unified Backend",
        "status": "running",
        "port": 8000,
        "services": [
            "Admin Backend",
            "Parent AI",
            "Therapist AI",
            "Whisper ASR",
            "Pronunciation Scoring",
            "Agora Video Call",
            "Notifications",
            "Supabase Access",
        ],
    }