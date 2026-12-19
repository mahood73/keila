# Block uncertain welcome handoffs instead of automatically resending

Use a durable identity for each run/step and its individual outgoing Message,
and record the attempt before calling the sender. Schedule the next step only
from positively observed sender acceptance recorded durably; a crashed or
ambiguous handoff must not automatically send again, even if Oban rescues or
replays the worker. The provider and PostgreSQL cannot commit atomically, so
prefer a stopped run requiring investigation over a possible duplicate email.

This deliberately sacrifices automatic recovery after some crashes, including
ones where the email may never have left the process. Backend status and logs
are enough for the proof; do not build reconciliation UI or a new resend policy.
A normal failure also stops the run rather than advancing to a later email.
