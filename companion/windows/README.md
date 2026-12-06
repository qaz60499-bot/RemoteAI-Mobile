# Native CLI consumption receipts

The original-session update adds `cli_native_inbox.py` for Claude Code's native
authenticated Windows pipe. This requires the matching Windows Agent adapter and
discovery changes in the staged Windows build; the legacy `deploy.py` below is
only the older Codex queue integration and cannot activate Claude input by itself.

The Claude helper verifies process creation FILETIME, executable, HOME, native
registry/session/transcript and the connected pipe's actual server PID. It saves
an exclusive command intent before one write and never retries an uncertain
dispatch. The sender remains a `prompting` peer: native hold/refuse policies are
preserved. `native-inbox-dispatched` means only a completed transport write.
Consumption requires the exact original transcript's peer `msg_id`, native
session, sender, body hash, event offset and timestamp; equal text is insufficient.
The phone keeps pending delivery visible and provides the original composer while
the receiver is busy. Stop and permission approval remain owned by the terminal.

Run `python -m unittest discover -s companion/windows -q` for both receipt types.

## Earlier Codex queue integration

This companion is versioned with the iOS consumer because the running Windows
Agent must remain online. It adds two exact, hash-checked hunks to the existing
short-lived queue/discovery helpers. It does not replace the Agent, start a service,
change ports, or write any native Codex database/transcript.

`python deploy.py --root <Windows worktree> --backup <evidence directory>` checks
the exact reviewed helper versions; add `--apply` to back up and apply the hunks.
Other dirty Windows files are neither committed nor overwritten. The module is
copied before either entry point changes. Existing helper processes finish their
original invocation; subsequent invocations use the new code.

Before sending, capture the exact transcript identity/cursor and active RemoteAI
commands. After native queue submission, bind the returned queue UUID to its
read-only native row and capture its `client_id` and payload hash. Reconciliation
requires an `item_completed/UserMessage` event after the cursor with the same
thread, client ID and full payload hash. It enriches only the unique matching
completed RemoteAI command result using compare-and-swap. Command IDs, queue IDs,
timestamps and the original queue acceptance result remain intact.

An empty queue, equal text, a response from an assistant or a failed queue-row
capture cannot establish consumption. Immediate consumption before capture stays
unconfirmed. No retry or resend is authorized by receipt inspection.

`import_captured_receipt.py` supports an explicitly supplied archived queue proof
for old sends: its original queue payload hash must match exactly one native user
message, and the live command must still match queue/thread/command identity.
The old send had no recorded cursor, so the imported receipt explicitly labels its
cursor as a reconstructed prefix before queue creation. No text-only migration is
performed; all other old records remain unconfirmed.

Run isolated tests with `python -m unittest discover -s companion/windows -v`.
