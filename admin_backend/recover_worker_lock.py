"""Manual recovery for an abandoned notification worker lock.

Never run recovery while a notification worker is active.
"""

from firebase_admin import firestore
from firebase_service import db


EXPECTED_PROJECT = "talkiepal-80191"


def main():

    print("Firebase project:", db.project)

    if db.project != EXPECTED_PROJECT:
        print("ABORTED: Unexpected Firebase project.")
        return 1

    ref = (
        db.collection("system_locks")
        .document("notification_worker")
    )

    snapshot = ref.get()

    if not snapshot.exists:
        print("No existing worker lock.")
        print("Recovery is not required.")
        return 0

    data = snapshot.to_dict() or {}

    owner_id = data.get("ownerId")
    acquired_at = data.get("acquiredAt")

    print("\nExisting worker lock:")
    print("Owner ID:", owner_id)
    print("Acquired at:", acquired_at)

    if not isinstance(owner_id, str) or not owner_id:
        print("ABORTED: Invalid lock owner.")
        return 1

    print("\nWARNING:")
    print("Stop all notification workers on every device.")
    print("Check teammate laptops and deployed servers.")
    print("Do not restart any worker during recovery.")

    confirmation = input(
        "\nType ALL WORKERS STOPPED to continue: "
    ).strip()

    if confirmation != "ALL WORKERS STOPPED":
        print("Recovery cancelled.")
        return 1

    transaction = db.transaction()

    @firestore.transactional
    def remove_lock(tx):

        current = ref.get(transaction=tx)

        if not current.exists:
            return "Lock already removed"

        current_data = current.to_dict() or {}

        if (
            current_data.get("ownerId") != owner_id
            or current.update_time != snapshot.update_time
        ):
            return "ABORTED: Lock changed during recovery"

        tx.delete(ref)

        return "Stale lock removed successfully"

    result = remove_lock(transaction)

    print("\nRecovery result:", result)

    remaining = ref.get().exists

    print("Lock exists after recovery:", remaining)

    if remaining or result.startswith("ABORTED"):
        print("Recovery requires further investigation.")
        return 1

    print("Recovery completed.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())

    except (KeyboardInterrupt, EOFError):
        print("\nRecovery cancelled.")
        raise SystemExit(1)

    except Exception as exc:
        print(f"Recovery failed: {type(exc).__name__}")
        raise SystemExit(1)
    