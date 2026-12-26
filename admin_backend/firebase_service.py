import os
from pathlib import Path

import firebase_admin
from firebase_admin import credentials, firestore, auth


def initialize_firebase():
    if not firebase_admin._apps:

        key_path = os.environ.get(
            "GOOGLE_APPLICATION_CREDENTIALS"
        )

        # Local development fallback.
        if not key_path:
            key_path = (
                Path(__file__).resolve().parent
                / "firebase-service-account.json"
            )

        key_path = Path(key_path).expanduser()

        if not key_path.is_file():
            raise RuntimeError(
                "Firebase credentials file not found"
            )

        cred = credentials.Certificate(str(key_path))
        firebase_admin.initialize_app(cred)

    return firestore.client()


db = initialize_firebase()