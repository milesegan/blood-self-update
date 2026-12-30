# Adopting Rune updater features

Implementation notes for the five phases planned against `d6b0c79`. See the
[README](../README.md#use-a-signed-rune-feed) for the API. Linux and macOS use
parent-directory locking. Journal recovery is opt-in for supervised Rune installs.
The application provides the launcher. The final section on later work remains
outside these phases.

## What to borrow

| Implementation reviewed | Adopt | Leave behind |
|---|---|---|
| [Rune](https://github.com/anomalyco/rune/tree/56c687a6f1a81f1fe42cc8d2e5c9df35c66566d0/crates/rune-update/src) | [Stable installation locks](https://github.com/anomalyco/rune/blob/56c687a6f1a81f1fe42cc8d2e5c9df35c66566d0/crates/rune-update/src/tx/mod.rs), [target signatures](https://github.com/anomalyco/rune/blob/56c687a6f1a81f1fe42cc8d2e5c9df35c66566d0/crates/rune-update/src/trust.rs), [failure records by build](https://github.com/anomalyco/rune/blob/56c687a6f1a81f1fe42cc8d2e5c9df35c66566d0/crates/rune-update/src/store.rs) | Framework lifecycle, UI, privileged helper and publishing tools |
| [Cowork](https://github.com/mweinbach/agent-coworker/tree/a88d1b0846168da8cc9137c74cf49aa727ad8519/blood/updater/src) | Duplicate-key rejection, bounded parsing, checks on every target, exact payload location, per-target checkpoints and fresh extraction after preview | Hard-coded repository and app identity. Its install and rollback exercise a temporary tree only |
| [Viyal](https://github.com/praveenjuge/viyal/tree/480e6d1d49559262e8b4465829bdcb1d977c7897/src/update) | A Rust-published test feed, early replaceability check, deferred installation and a final check of the actual candidate | Best-effort sequence writes, version-only cache reuse, two renames and shell relaunch. Keep our atomic exchange, previous version and SemVer rules |

These are design references. Implement against the existing Blood services. Keep the
existing unsigned manifest, forge sources, pure `choose`, explicit verifier and inspector,
and the rule that only `Plan.download` creates a `Verified`.

## 1. Serialize replacement and rollback

**First pull request.** Move locking from [mac.blood](../self_update/mac.blood) to
the shared transaction code in [stage.blood](../self_update/stage.blood). Today the
native lock follows the old bundle through exchange. Another process can open the
new bundle before backup publication finishes. Generic commit and rollback take no lock.

- Lock the destination parent on macOS. On Linux, start with the same approach if
  supported by Blood and the filesystem. This serializes siblings. If that proves too
  restrictive, use a persistent per-destination lock with no-follow and identity checks.
- Acquire once, nonblocking, before final inspection. Recheck parent identity, live
  destination and backup under lock. Keep the native stale-version check. Hold through
  replacement, backup publication or undo, cleanup and parent sync. Release before
  reporting `Installed`. Rollback uses the same lock. Never hold it over the network.
- Fail cleanly on contention and consume the staged value. Locking alone cannot tell
  whether a previously approved plan is obsolete. For generic delayed installs compare
  a captured destination identity, including initial absence, before commit.

**Acceptance.** Pause after exchange but before publishing the backup. A second
commit and rollback must both fail busy. Retry after release and after process exit.
Cover files, trees, bundles, changed destinations, inspector failure and cleanup.
Extend [transaction tests](../self_update/transaction_tests.blood) and the native lock test.

## 2. Read a signed full-release feed

Split this into a pure codec PR and an integration PR. Ship the public entry point
with the checkpoint support in step 3. Keep schema 1 Rune feeds separate from
our schema 1 `releases[]` format. Never fall back to unsigned parsing on failure.

1. Add a bounded parser in `rune.blood`. Start with Ed25519, SHA-256 and full
   targets. Reject duplicate decoded keys at every level, embedded NULs, invalid
   sizes, malformed digests or signatures, unsupported formats and excessive target
   counts. Verify every listed target before exposing the offer. This deliberately
   rejects mixed feeds containing unsupported targets. Missing host targets in a
   valid feed yield no update.
2. Configure app, artifact, channel, exact Rune target key, trusted public keys,
   expected asset name pattern and allowed payload location locally. Support overlapping
   keys for rotation. Use the existing Ed25519 verification API and retain the README
   caveat. Do not add signature arithmetic. Map `darwin-aarch64` explicitly, for
   example. A Rune key alone does not distinguish GNU from musl.
3. Match Rune's [canonical message](https://github.com/anomalyco/rune/blob/56c687a6f1a81f1fe42cc8d2e5c9df35c66566d0/crates/rune-update/src/trust.rs#L381-L411).
   Each field ends in NUL, including the last. Use decimal integers and lowercase hex.

   ```text
   rune-update-v1 | target | app | artifact | channel | sequence | version | target_key | size | sha256:hex
   ```

   The bars show field boundaries only. The URL, filename, notes, rollout and
   required flag are unsigned. Derive the accepted filename and archive format
   from local policy and signed fields. Require an exact allowed HTTPS location
   before fetching. Apply redirect and credential restrictions on every hop.
   Ignore rollout and required flags for authorization. Treat notes as plain text.
4. Add a dedicated signed check returning the usual `Check`. Reuse version policy
   from [choose.blood](../self_update/choose.blood) on the exact selected target.
   Keep private authenticated fields on the plan. Public release and asset fields
   must never override them. Enforce signed size and local limits before and during
   transfer, then exact length and digest in [Plan.download](../self_update/update.blood)
   before the caller's verifier. Even `Verifier.Unverified` cannot bypass these checks.
   Preserve the native inspector and Zipsign's version-in-name rule.

**Acceptance.** Check in an independently Rust-signed, two-target fixture and public
key, following [Viyal's interoperability test](https://github.com/praveenjuge/viyal/blob/480e6d1d49559262e8b4465829bdcb1d977c7897/src/update/update_tests.blood).
Mutate each signed field separately. Test escaped duplicate keys, an invalid second
target, key rotation, URL substitution, changed extension, redirects, plan mutation,
short and oversized bodies, and wrong bytes. Assert zero payload requests on feed
refusal and zero staging on payload refusal.

## 3. Persist the highest authenticated offer

Follow [Cowork's checkpoint comparison](https://github.com/mweinbach/agent-coworker/blob/a88d1b0846168da8cc9137c74cf49aa727ad8519/blood/updater/src/desktop.blood#L115-L141).
Use a caller-selected private state directory outside the replaced tree. Scope records
by installation, app, artifact, channel and target. Store sequence, exact version,
size and digest. Keep the signing key out of the scope so rotation preserves history.

- After authentication and location checks, atomically compare and record the highest
  valid offer before returning it, even if version policy skips it. Equal sequences
  must describe the identical build. Retries after an interrupted download remain valid.
- Serialize read, compare and durable write. Distinguish first use from corrupt or
  inaccessible state. Fail closed on storage errors. Support a publisher-supplied
  minimum sequence for first use. Local state cannot protect against its own deletion.
- Recheck under the shared lock before installing a previously approved plan. Use
  the same lock order for checks and commits. Keep state access scoped to the signed
  API. Neither `.Exact` nor local rollback lowers the floor. A publisher can authorize
  a downgrade with a higher sequence and explicit version selection.

**Acceptance.** Test lower sequence, conflicting equal sequence, identical retry,
independent channels and architectures, corrupt records, failed writes, concurrent
checks, a superseded plan and rollback followed by replay.

## 4. Prepare now and install on restart

Expose a small example using the existing check, download and install phases.
Keep disabled, unwritable, up-to-date, ready and failed outcomes distinct. Use
`can_replace` as a hint before a large transfer. Repeat inspection under lock.
A first version can retain `Verified` in memory until quit.

For cross-launch reuse, cache the original archive privately by authenticated digest.
Reauthenticate the offer and bytes through `Plan.download` and extract afresh on
commit, as in [Cowork's session](https://github.com/mweinbach/agent-coworker/blob/a88d1b0846168da8cc9137c74cf49aa727ad8519/blood/updater/src/session.blood).
Test changed cache bytes, swapped previews, refusal to quit and changed installations.

**Compatibility boundary.** Step 2 reads the feed. It cannot install Viyal's ZIP
bundle or Cowork's tar.zst with today's TGZ-only bundle reader. Add each format
separately when a consumer needs it. Share path validation, bounds on entry count
and expanded bytes, and hostile archive fixtures. Keep symlinks refused until a
separate confinement design covers framework links, aliases and dangling targets.

## 5. Recover across process death

First add subprocess tests that terminate a temporary installer before and after
exchange, backup publication and rollback. Use the observed disk states to design a
small durable journal. Record transaction identity and expected old and new file
identities before swapping. Under lock, reconcile only owned paths and refuse
ambiguous state. A cleanup handler cannot run after abrupt termination.

Then add opt-in startup confirmation for installations with a backup. A launcher
or supervisor must survive a broken replacement. Require a matching transaction
and explicit failure signal before automatic restoration. A timeout alone can mean
slow startup. Quarantine the failed version and authenticated digest, preserve the
sequence floor and allow a corrected digest at a higher sequence. Never loop on
failed rollback. Test successful confirmation, early exit, late confirmation,
repeated recovery and a failed restore. Keep manual rollback available independently.

## Later work

- Stream into private files before adding resume. Today's `Fetch.get` and
  `Verifier.verify` accept whole buffers. Prototype a bounded reader for signed
  SHA-256 downloads and streaming bundle extraction first. Measure peak memory.
  Preserve the buffered path for byte-oriented verifiers. Resume only with validated
  ranges, a stable validator and complete final verification.
- Keep retry timing, jitter and manual checks in a pure helper next to
  `CheckInterval`. Leave scheduling and consent to the host.
- Defer deltas, Windows replacement and privileged installation until a concrete
  consumer can exercise their recovery paths.

## Completion criteria for each implementation PR

Use fake HTTP and temporary directories only. Give every refusal a test. Retain
the RFC 8032 and real Zipsign fixtures. Run `blood check`, `blood test` and
`blood lint`. Update the README and matching examples with any public API,
capability or FFI changes. No release or publication is part of this plan.
