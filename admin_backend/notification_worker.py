"""Local development notification worker.

Only one worker may run for the Firebase project.
"""

import time

from notification_service import (
    recover_stuck_schedules,
    run_due_schedules,
)
from appointment_notification_service import (
    recover_stuck_appointment_notifications,
    run_due_appointment_notifications,
)
from notification_worker_lock import NotificationWorkerLock


def main():
    worker_lock = NotificationWorkerLock()

    try:
        if not worker_lock.acquire():
            print('Another notification worker holds the lock.', flush=True)
            return 1

        print('Notification worker lock acquired.', flush=True)
        print('TalkiePal notification scheduler started.', flush=True)
        print('Appointment notification processing enabled.', flush=True)
        print('Press Ctrl+C to stop.', flush=True)

        while True:
            # Preserve the original admin scheduler. Its failures do not
            # prevent the separate appointment notification pass.
            try:
                recovered = recover_stuck_schedules()
                if recovered:
                    print(f'Recovered {recovered} interrupted schedules.',
                          flush=True)

                count = run_due_schedules()
                if count:
                    print(f'Processed {count} notification schedules',
                          flush=True)
            except Exception as exc:
                print(f'Scheduler error: {type(exc).__name__}', flush=True)

            try:
                recovered = recover_stuck_appointment_notifications()
                if recovered:
                    print(f'Recovered {recovered} interrupted appointment events.',
                          flush=True)

                count = run_due_appointment_notifications()
                if count:
                    print(f'Processed {count} appointment notification events.',
                          flush=True)
            except Exception as exc:
                print(f'Appointment notification error: {type(exc).__name__}',
                      flush=True)

            time.sleep(30)

    except KeyboardInterrupt:
        print('\nTalkiePal notification scheduler stopped.', flush=True)

    except Exception as exc:
        print(f'Worker failed: {type(exc).__name__}', flush=True)
        return 1

    finally:
        if worker_lock.acquired:
            try:
                if worker_lock.release():
                    print('Notification worker lock released.', flush=True)
                else:
                    print('Worker lock was missing or ownership changed.',
                          flush=True)
            except Exception as exc:
                print(f'Lock release failed: {type(exc).__name__}', flush=True)

    return 0


if __name__ == '__main__':
    raise SystemExit(main())
