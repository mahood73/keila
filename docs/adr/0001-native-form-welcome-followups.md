# Keep welcome follow-ups in the form's individual-message flow

Extend Keila's form-level Welcome Email with an ordered list of optional
follow-ups, using the existing individual-message renderer, sender and
unsubscribe machinery. Do not implement the earlier segment-based approach,
an automation canvas, external workflow engine or campaign per recipient: the
required behavior is a linear introduction after a form signup, and these
alternatives add a second system to configure and operate.

For the proof, different forms run independently; a fresh accepted signup can
restart the same form's sequence. Do not enforce permanent once-per-project
history or keep frozen versions of every configured sequence. Current content
is used until first send attempt, fixed pending timestamps keep timing simple,
and structural edits cancel existing runs rather than migrating them.
