import uuid

from firebase_admin import firestore
from firebase_service import db


class NotificationWorkerLock:

    def __init__(self):
        self.owner_id = uuid.uuid4().hex

        self.ref = (
            db.collection("system_locks")
            .document("notification_worker")
        )

        self.acquired = False

    def acquire(self):
        transaction = db.transaction()

        @firestore.transactional
        def acquire_lock(tx):
            snapshot = self.ref.get(transaction=tx)

            if snapshot.exists:
                return False

            tx.set(self.ref, {
                "ownerId": self.owner_id,
                "service": "notification_worker",
                "acquiredAt": firestore.SERVER_TIMESTAMP,
            })

            return True

        self.acquired = acquire_lock(transaction)

        return self.acquired

    def release(self):
        if not self.acquired:
            return False

        transaction = db.transaction()

        @firestore.transactional
        def release_lock(tx):
            snapshot = self.ref.get(transaction=tx)

            if not snapshot.exists:
                return False

            data = snapshot.to_dict() or {}

            if data.get("ownerId") != self.owner_id:
                return False

            tx.delete(self.ref)

            return True

        released = release_lock(transaction)

        self.acquired = False

        return released