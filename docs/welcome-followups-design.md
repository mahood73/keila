# Native welcome follow-ups — design interview

Status: consolidated proof approved by Mark on 8 December 2026. Backend implementation authorized; production deployment and actual live test recipients remain separate steps.

## Established requirements

- Extend the form-level Welcome Email with optional ordered follow-ups.
- Mark Hood Author needs Welcome 1, then a configurable delay, Welcome 2, then another configurable delay, Welcome 3. Do not infer EmailOctopus timings.
- Prototype one delayed backend follow-up before adding editor controls.
- Reuse Keila's individual-message renderer, sender, queue and unsubscribe handling. Do not create campaigns per recipient.
- No automation canvas, branches, unrelated triggers, segmentation or n8n dependency.
- Double-opt-in forms must not send welcome emails before confirmation.
- No automatic backfill of imported/existing contacts. A genuine resubscription may start a new sequence; there is no lifetime once-only history requirement for the proof of concept. Delivery retries and replayed confirmations must not accidentally duplicate a step. A deliberate repeat signup on the same form starts a new run after any required confirmation, cancelling the prior run’s pending steps.
- Forms without configured follow-ups retain their existing behavior.
- Each delay starts at the preceding message's verified sender handoff, rather than enqueue time or opens.
- Keep one pending step per enrolment. Use a durable unique enrolment/step identity; retries must not create another outgoing message.
- An ambiguous sender result requires reconciliation, not an automatic resend.
- Recheck current subscription/suppression immediately before sending; disabling follow-ups stops pending steps.
- Footer unsubscribe and one-click unsubscribe headers must work; unsubscribe cancels subsequent steps.
- Preserve order across retries and restarts, and stop after the last step.
- Use an isolated mail sink or expressly approved test inboxes. Leave real subscribers, live forms/templates and EmailOctopus unchanged.
- All work stays local or in Mark's fork when separately authorized. Never modify upstream without express permission.

## Source baseline

Local fork `/Users/mark/Coding/Forks/keila`, based on deployed fork merge
`2f0a2ec2ebc2df781d0d37beb962df1721ce2296` (Keila 0.40.2).
The prior image delivery exercise changed no Keila application source.

## Settled decisions — round 1 (8 December 2026)

1. Support an ordered list of follow-ups, initially two for Mark Hood Author; prove one backend follow-up first.
2. Allow resubscription to start a fresh sequence, since the welcome message already sends on a return signup and the sequence may have changed. Do not build permanent once-per-project enrolment history for this proof of concept. Keep the active-run/outgoing-message records needed for retry safety; round 2 settles deliberate repeat submissions on the same form as a restart after any required confirmation.
3. Use the latest configured content for messages not yet sent. Do not preserve old copies of messages/templates. An edit to email 3 before the reader reaches it may be used for that reader's email 3. Round 2 fixes an already-scheduled step’s due time; edited delays apply when scheduling subsequent steps.
4. Interpret a day as 24 elapsed hours from the previous verified sender handoff. No local-calendar or time-of-day scheduling is required.

These decisions replace the earlier proposals for lifetime once-only enrolment
and a frozen copy of each reader's sequence. They do not relax durable step
identity, safe retries, unsubscribe/suppression checks or ambiguous-send handling.

## Settled decisions — round 2

5. A deliberate repeat signup through the same form cancels the remaining steps of the prior run and restarts with Welcome 1 after any required confirmation. Distinguish a new deliberate signup from replaying the same confirmation or delivery attempt.
6. Once a step has a scheduled timestamp, keep it. Later content edits apply to that unsent email; delay edits apply only when scheduling subsequent steps.
7. Disabling follow-ups permanently cancels pending steps. Re-enabling affects subsequent signups and does not release old pending messages.
8. If sender acceptance is ambiguous, block that reader's run for manual investigation. Backend status and logs are enough for the proof of concept. Do not resend automatically or advance the run until the uncertainty is resolved.

## Settled decisions — round 3

9. Adding, removing or reordering follow-up steps cancels active follow-ups for that form. The new structure applies to subsequent signups. Content edits do not cancel runs, and delay edits keep the scheduling rule from round 2.
10. Different forms operate independently, including forms in the same project. A new accepted signup replaces only the previous run for that same contact/form. The shared project subscription still governs eligibility: unsubscribing stops that contact's pending sends across the project.
11. Missing templates, rejected email and other failures stop that reader's run and are logged. Do not skip failed steps or add a new automatic recovery system for this proof of concept.
12. Use current content until the first send attempt begins, then freeze that outgoing Message for investigation or safe recovery. This is the existing outgoing-message record, not an archive of old form/template versions.

## Consolidated proof brief

### First milestone

Backend only: a synthetic double-opt-in test form, existing Welcome 1, one
configurable delayed Follow-up 2, and an isolated mail sink. Use short test delays;
user-facing days mean 24 elapsed hours. Do not choose Mark Hood Author's real
values. Prove one follow-up before the form-editor work or a full three-email
fixture. No real contact imports, production settings or provider cutover.

### Behavior

- Accepting a new confirmed signup event starts one run and cancels the previous
  same-contact/same-form run. Replaying that confirmation is the same event,
  not another signup. No backfill occurs just because follow-ups are enabled.
- Welcome 1 participates in the run's delivery safeguards. Forms without
  follow-ups keep their existing behavior outside this scoped feature.
- After a positive sender response is durably recorded for step 1, schedule one
  step 2 for handoff time plus its configured delay. Never advance from queued
  time, an open, a failed/unknown result or an unconfirmed signup.
- Load the latest step content before the first send attempt. Editing an
  already-scheduled delay does not move that appointment. A subsequent step's
  delay is read when it is scheduled.
- Recheck subscription, suppression, run/configuration validity and enable flags
  immediately before sender handoff. Recheck run cancellation before scheduling
  another step. Stop after the last step.
- Unsubscribe/complaint/bounce stops eligible pending work. A valid unsubscribe
  must affect the current subscription even when an old message link has already
  been used before a later resubscription. Unsubscribe acts across that contact's
  project, while restarting one form does not restart/cancel a different form.
- Disabling follow-ups or Welcome Email, or changing sequence structure, cancels
  pending follow-ups. Re-enabling does not resume cancelled runs. Cancellation
  cannot recall an email whose sender handoff has already started.
- A definite failure stops the run; uncertain acceptance blocks it for manual
  investigation. Neither case automatically advances or creates a new outgoing
  message. Backend state/reasons and logs are sufficient; no recovery screen.

### Minimum durable machinery

Reuse normal individual Messages, rendering, templates, senders, unsubscribe
URLs/headers and Oban. Add only the durable run/step state necessary to:

- distinguish a fresh signup from replay of the same accepted confirmation;
- keep at most one pending step per run and one outgoing Message per run/step;
- claim a send attempt once, before calling the sender;
- preserve evidence of an attempted handoff across worker crashes, Oban rescue,
  restarts and job replay; an unresolved attempt must not call the sender again;
- record positive sender acceptance and schedule the next step transactionally.

Provider acceptance and a PostgreSQL commit cannot be atomic. If a process dies
around handoff, prefer a stopped/uncertain run over risking a second email. This
may require manual investigation even when the email was never actually sent.
No permanent once-only enrolment policy, frozen sequence/template copies,
automation canvas, segment workflow, campaigns per recipient, new triggers or
reconciliation UI is part of this proof.

### Acceptance evidence

Use synthetic `.invalid` contacts and an isolated mail sink, without live mail
credentials or an Internet route from the application. Verify:

1. No welcome/follow-up before double-opt-in confirmation; no enablement backfill.
2. One accepted confirmation produces one run/Welcome 1 despite concurrent or
   replayed confirmation requests. A genuinely new signup starts again and
   cancels the old same-form pending step.
3. Follow-up 2 is due only after step 1's verified handoff plus the test delay;
   restarts/queue delays do not cause an early send or a catch-up burst.
4. Worker/job replays cannot create another Message or repeat a handoff. Inject
   crashes before/after sender acceptance and DB persistence; uncertain results
   remain blocked until manually reconciled.
5. Unsubscribe after queueing prevents handoff. Footer links and HTTPS one-click
   List-Unsubscribe/List-Unsubscribe-Post work. Reuse an old unsubscribe link
   after resubscription and verify that current pending steps stop too.
6. Suppression, disable, structural edit and restart cancellation are enforced at
   the sending boundary. Re-enabling never releases cancelled work.
7. Latest content is used before the first attempt; scheduled timestamps stay
   fixed when delay settings change. A failed/uncertain step does not advance.
8. The final step ends the run, no campaign rows are created, and forms without
   configured follow-ups retain their previous behavior.

### Later milestone

After backend acceptance, add the existing form editor's ordered follow-up
controls, reusing subject, preview text and template controls. Use the form's
sender; no per-step sender selection is planned. Validate the three-message
journey with synthetic content. Do not edit the three live Mark Hood Author
templates or live forms, and leave EmailOctopus live until a separate decision.

## Design tree status

All twelve product questions are settled. The first proof is intentionally
limited to the double-opt-in backend path and an isolated sink. No actual
production delay values are required for that work. Mark confirmed the consolidated brief and authorized implementation on 8 December 2026.

## Verified baseline facts

Read against the pinned source above, not inferred from the editor wording:

- `lib/keila/contacts/form_action_handler.ex` calls welcome delivery after every successful contact insert/update. Existing contacts and repeated submissions are not deduplicated.
- The double-opt-in path stores pending form parameters; successful confirmation re-enters the form action. Contact saving and welcome-message creation are separate transactions.
- `lib/keila/mailings/welcome_message.ex` creates and renders a normal individual Message with a message-specific unsubscribe URL. It has no durable enrolment/step identity.
- The scheduler marks ready Messages queued and inserts delivery jobs. `lib/keila/mailings/delivery_worker.ex` hands a queued Message to its sender, then separately persists adapter success as `sent_at` and a receipt. Sender acceptance and local persistence are not atomic.
- The delivery worker currently does not reload/recheck current Contact subscription status before handoff. Unsubscribe/bounce/complaint handling updates status but does not itself cancel queued mail.
- Welcome messages already get List-Unsubscribe and, for HTTPS links, List-Unsubscribe-Post defaults. Custom headers can override them. These paths still require isolated end-to-end acceptance for the prototype.
- The existing form editor configures one welcome email and sender. There is no follow-up list, enrolment model, step identity or ambiguous-handoff reconciliation mechanism in the inspected path.
- DeliveryWorker marks returned errors/exceptions failed and cancels the job; this does not prove the provider rejected the email. Oban crash retry/rescue can still replay an interrupted worker, so ordinary Message/job identity is insufficient to guarantee one handoff.
- Existing unsubscribe handling skips the contact-status update when the source Message was already stamped unsubscribed. With repeat enrolment allowed, a previously used old link therefore needs explicit acceptance coverage against the current subscription.

These are implementation gaps to address within the agreed feature scope, not
new product requirements or authorization to change live forms.

## Project and test boundary clarification — 8 December 2026

Author How-To has a live form and must retain its existing behavior. The target
for this proof is Mark Hood Author, which is not live and has no forms reachable
by the public. Local isolated testing remains first. Mark permits later live
acceptance with controlled inboxes and confirms the `hood.haus` domain is under
his control; exact recipient addresses will be specified later. Do not make a
Mark Hood Author form public, change live Author How-To settings, send to other
subscribers or cut over EmailOctopus as part of this proof.

## Backend implementation boundary

The opt-in backend proof requires double opt-in. Configuration is via the
backend context only; there are no new form-editor controls yet. The backend
stores positive delays in seconds so isolated tests can run quickly; the later
editor will convert days to seconds. Changing the form sender is also treated
as a structural change, cancelling old runs rather than handing them off under
a different sender's rate limit.

Initial implementation uses normal Messages and the native sender scheduler.
A delayed Oban job prepares the next Message only when due. The delivery worker
re-renders it with current content, commits a send-attempt marker, then performs
the final eligibility check and sender call under form/contact/run/step locks.
Sender acceptance, Message status and the next Oban job are persisted together.
The earlier attempt marker survives a crash or rollback around that final
transaction. Errors do not create new outgoing Messages.

## Local backend proof completed — 8 December 2026

The approved first milestone passed the full 658-check suite and the isolated
real SMTP/restart/crash-replay proof. See [proof instructions and evidence](welcome-followup-proof.md).
No form-editor work, fork push, registry publication, production deployment or
real-inbox sends were included. Controlled Mark Hood Author acceptance is a
subsequent review step, with exact inboxes to be specified later.


## Form editor implemented — 9 December 2026

The local prototype now includes the Welcome Email tab's ordered follow-up
controls, shared email dialogs and whole-day delays. Six editor integration tests
and a three-message backend test bring the full suite to 665 passing checks.
Browser save/reopen acceptance used synthetic templates only. This supersedes
the initial backend-only scope above; see [current proof and acceptance](welcome-followup-proof.md).
Deployment remains on hold and live project/template content is unchanged.
