# Local welcome follow-up prototype

This is an opt-in prototype on Keila 0.40.2. Ordered welcome follow-ups use
normal individual Messages, the existing renderer/sender scheduler/delivery
worker and Oban. The form editor now supports adding, editing and removing
follow-up emails with whole-day delays. No campaign objects or production
configuration changes are involved. The original SMTP proof exercises one
follow-up; the integration suite also verifies Welcome 1 → Welcome 2 → Welcome 3.

Author How-To's public form is live. Mark Hood Author is the target of this work
and is not live; its existing forms/templates and EmailOctopus remain unchanged.
Do not publish a Mark Hood Author form or deploy this image to the shared VPS
as part of running the local proof.

## Run

On a native ARM64 Docker engine:

```sh
docker build --platform linux/arm64 --build-arg WITH_EXTRA=0 \
  --build-arg KEILA_CLOUD=0 -f ops/Dockerfile -t keila:welcome-followup-proof .
python3 ops/welcome-proof.py
```

The script creates a fresh named Compose project, disposable Postgres volume,
Mailpit SMTP sink and HTTPS loopback gateway on ports 18452/18453. App, database
and mail sink use only an internal network; only the fixed-upstream gateway
also has an ingress network. No live credentials/data are loaded. Synthetic
recipients use `example.invalid`. The HTTPS certificate is generated locally and
trusted explicitly by the proof client, without disabling certificate checks.

Default cleanup stops/removes only that generated project and its volume.
Evidence and temporary private configuration are retained in the temporary
directory printed by the script. `--keep` leaves the isolated services available
for inspection and prints their exact cleanup command. Existing local Keila
trial projects and production services are not used.

The SMTP proof checks real concurrent confirmation requests, no welcome before
confirmation, exact handoff-relative scheduling, restart persistence, actual
follow-up delivery, footer/one-click unsubscribe, cancellation across restart,
and the end of the run without campaigns. It also kills a worker process after
real SMTP acceptance but before recording success, restarts the app, replays the
delivery job, and requires exactly one captured email and an uncertain run.

## Backend configuration

`Keila.Mailings.WelcomeSequence.configure/3` accepts a form ID, ordered list and
optional `enabled: false`. It delegates to the normal form context and validates
that configured templates belong to the form's project. The proof requires a
double-opt-in form; it never backfills existing contacts when enabled.

Example list, using synthetic content:

```elixir
[%{
  delay_seconds: 86_400,
  email: %{type: :markdown, subject: "Welcome 2", text_body: "Follow-up content"}
}]
```

Use the existing step's `id` and email embed `id` when editing content/delay;
omitting/replacing step IDs represents a structural edit and cancels active
runs. Content edits take effect before first handoff. An existing scheduled
timestamp is fixed; later delay edits affect steps not yet scheduled. Delays
are positive seconds (up to one year in this proof); the future editor converts
whole days to seconds. No real EmailOctopus delay values have been selected.

A fresh confirmed signup replaces the prior same-contact/same-form run. A
replayed confirmation is not a new signup, including after the form is disabled
or its follow-ups removed. Other forms run independently, but their shared
project subscription governs unsubscribe/suppression for all of them.

Disabling follow-ups or Welcome Email, changing the sender, or changing step
order/identity cancels pending work. Re-enabling never releases old pending
steps. Contact suppression is checked again before handoff even if a caller
bypasses the eager cancellation hook. Forms without follow-ups retain their
legacy welcome path; the regression suite covers that existing behavior.

## Durable state and failure boundary

The additive migration defaults existing forms to disabled with an empty list.
`welcome_runs` identifies a confirmed signup and its form revision.
`welcome_steps` identifies each position, due time and handoff state. Unique
constraints enforce one outgoing Message per step and at most one pending step
per run. No permanent once-only subscriber policy or template-version archive
is added.

Before sender handoff, current content is rendered into the existing Message
and a send-attempt marker is committed. A second transaction locks the relevant
form/contact/run/step, rechecks eligibility, performs the handoff and commits
acceptance plus the next scheduled step. The earlier attempt marker survives
process death or rollback in that second transaction. A rescued/replayed job
cannot call the sender again for an unresolved attempt.

Holding these locks intentionally favors simple serialization over throughput
for this proof. An unsubscribe racing an already-started handoff can wait for
that operation; an accepted email cannot be recalled. The application does not
claim exactly-once provider delivery: it conservatively blocks uncertain results
instead of risking a second handoff.

Known preparation failures stop the run; sender errors/interruptions whose
acceptance cannot be established mark it uncertain. Step/run IDs and reasons
are logged without copying recipient data or sender credentials. Backend state
and logs are the investigation interface. There is no automatic resend,
skip-ahead policy or recovery UI; manual investigation is required before any
further recovery work.

Controlled inbox acceptance uses only explicitly authorized addresses. This
does not authorize sending to real subscribers, altering Author How-To's live
flow, or publishing forms.

## Recorded acceptance — 8 December 2026

- Full test suite: **658 passed** (15 doctests, 643 tests), 7 pre-existing exclusions.
- `mix compile --warnings-as-errors` and `mix format --check-formatted`: passed.
- Focused feature tests: 21, including confirmation replay after configuration
  removal, per-form restarts, current suppression, old unsubscribe links after
  rejoining, latest content, fixed due times, missing templates and ambiguity.
- Real SMTP proof: passed all four phases (confirmation/delay/restart; actual
  SMTP/headers/footer/final-step; unsubscribe/restart/no-send; real SMTP worker
  crash/restart/job replay/no duplicate).
- Exact source in the checkout was compared with the tested build context.
- The proof's generated Compose project, database volume and mail sink were
  removed at completion. Temporary evidence was retained at
  `/var/folders/7x/7h4lx7q11zz2y1ddphpflvbw0000gn/T/keila-welcome-proof-3ranybg1/results.json`.
- This local phase performed no registry upload, production deployment, live
  project/template/form change, subscriber import or real-inbox send.

## Controlled inbox acceptance — 8 December 2026

The same ARM64 prototype image was transferred privately to the VPS and run
in a separate, loopback-only instance with its own disposable database. Only
copies of the Mark Hood Author sender and templates were used; no subscribers
were copied. Database constraints limited contacts and outgoing messages to
one explicitly authorized test address, with empty CC/BCC.

- Mark confirmed receipt of the confirmation email, Welcome 1 and Welcome 2.
- DOI handoff: 13:59:57 UTC. Confirmation was completed privately after Mark
  confirmed receipt; Welcome 1 handoff: 14:02:09 UTC.
- Welcome 2 handoff: 14:03:39 UTC, exactly **90 seconds** after Welcome 1.
- The run completed with two sent steps, no later pending step and zero campaigns.
- A final combined footer assertion failed before the HTTP check. The original
  private database was removed before that check could be separated. Therefore
  a second, **no-send** fixture rendered the copied Welcome 2 template using the
  native renderer, a fake SMTP sender and a message marked sent within the same
  transaction. It verified the HTML footer URL and a trusted-TLS one-click POST:
  HTTP 200 and contact status `unsubscribed`, with no queued messages.
- Plain-text limitation: native HTML-to-text conversion strips link destinations;
  this template's generated plain-text message contains no unsubscribe URL.
  Template content was not changed. Isolated SMTP acceptance verified both
  one-click headers and cancellation; raw headers of the real inbox messages
  were not independently inspected.
- Production container IDs, images and start times, plus both projects' forms,
  templates, senders and contacts, matched before/after fingerprints.
- Both private instances, their database volumes and copied credential files
  were removed; SSH tunnels were closed. Sanitized evidence remains privately
  in `/private/tmp/keila-chain-live/live-results.json`.

The backend proof includes controlled provider/inbox delivery. The shared Keila
service still runs its existing image and schema. The form editor and second
follow-up were subsequently covered below; production rollout remains separate.


## Form editor acceptance — 9 December 2026

The existing Welcome Email tab has an **Add follow-up email** control, a send
follow-ups checkbox and ordered Welcome 2/Welcome 3 rows. Each row has a delay
in whole days (1–365), the shared **Edit email** dialog and **Remove**. New delays
start blank; no EmailOctopus timing has been selected. The dialog reuses subject,
preview text, email type, template, content editor and rendered preview controls.
Changes take effect only when the form is saved. The tab explains double opt-in
and that disabling or structurally editing follow-ups stops pending runs.

- Six LiveView tests cover two saved follow-ups with independent delays/content,
  reopening template emails without changing step/email identity, removing steps,
  invalid/blank/fractional delays, double-opt-in and disabling without losing
  configured content. New rows render an explicit hidden stable step ID so normal
  browser form changes retain unsaved delays.
- A further backend integration test sends all three messages through the delivery
  worker, verifies each delay starts at the prior accepted handoff, verifies only
  the next step exists, and proves the run ends with no fourth step or campaigns.
- Full suite: **665 passed** (15 doctests, 650 tests), 7 existing exclusions.
  Compile with warnings as errors and formatter checks passed.
- Browser acceptance used a local, loopback-only synthetic project and separate
  preview database with Swoosh's test adapter. Added two steps, selected HTML
  templates, edited subject/preview text, inspected the rendered template preview,
  saved and reopened the form. Both independent demonstration delays persisted.
  No mail was sent and no live project or template was edited.
- Deployment is on hold. No fork push, registry publication, shared VPS update or
  upstream operation is part of this editor work. The existing plain-text footer
  limitation recorded above remains unchanged.


## CI image candidate — 9 December 2026

The feature branch `codex/welcome-followup-proof` now triggers the fork's native
ARM64 build and publishes a commit-tagged GHCR candidate only after the test
suite, startup smoke test and `ops/welcome-proof.py --image keila:ci` pass. The
SMTP proof uses synthetic addresses and an isolated sink, with no live keys.
Pull requests also build and test but do not publish. This authorizes preparing
a public candidate image, not merging the feature or deploying to the VPS.
