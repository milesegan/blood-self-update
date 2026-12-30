# Sandboxed macOS updates in 0.5.0

This preview targets directly distributed, user-owned Developer ID apps on macOS 15+
on Apple silicon. The host keeps App Sandbox. A separately signed, unsandboxed XPC
service runs on demand as the logged-in user. There is no daemon registration,
elevation, shell, privileged file operation or network client in the install protocol.
Use a trusted installation directory on a volume supporting atomic directory exchange.
Keep application data outside the app bundle.

## Run the offline example

Use Blood 0.0.26 with its locked dependencies already cached, Xcode, Python 3,
Node with Ed25519 support, an interactive macOS session and a local Developer ID
Application identity. Run from this checkout.

```sh
bash fixture/build.sh
BLOOD_FIXTURE_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
  blood --frozen test fixture --show-output --timeout 220
```

The regular suite skips signing unless the variable is set. The opt-in test
creates a Blood TempDir, a fresh bundle identifier and an ephemeral Rune key.
It signs inside out with hardened runtime and without a timestamp for offline use.
Build 10 reads its fake feed and archive from sealed resources, saves a synthetic
draft in the sandbox temporary directory, and exits after acknowledging readiness.
Build 11 can signal success only after reading the draft. The harness observes
a marker, checks the installed build and signature and checks for leftover stages.
macOS manages the disposable app's sandbox container and Launch Services records.
No existing app or preferences are used. The fixture never publishes anything.

## Package a host

1. Build from a matching checkout. The first build in [the script](../fixture/build.sh)
   produces the Blood static library and C header for the installer. Link
   [main.m](../installer/main.m) with them, AppKit, Security and ARC, using the
   include directories in the script. Keep the installer entry and bridge together.
   The normal Blood host dependency builds mac.m itself. A C host linking a Blood
   static archive must also compile mac.m as the fixture does.
2. Put the resulting executable at
   `Your.app/Contents/XPCServices/Installer.xpc/Contents/MacOS/Installer`.
   Set its Info.plist package type to `XPC!`, executable to `Installer`, identifier
   to the host identifier plus `.installer`, and the `XPCService` dictionary to
   `ServiceType = Application` and `JoinExistingSession = true`. Use the default
   dispatch run loop. See [the exact plist construction](../fixture/run.py).
3. Set the host package type to `APPL`, include a numeric `LSMinimumSystemVersion`,
   and put this dictionary under `BloodUpdate` in the host Info.plist, replacing
   the example values. Use a dedicated Rune signing key. Only its public part ships.

```json
{
  "app": "demo",
  "artifact": "desktop",
  "channel": "stable",
  "target": "darwin-aarch64",
  "name": "Demo",
  "feed": "https://updates.example.org/feed.json",
  "directory": "https://updates.example.org/releases/",
  "key": "<standard base64 of 32 public key bytes>"
}
```

4. Sign the helper first with Developer ID Application and hardened runtime,
   without sandbox inheritance. Sign the host with the same team, hardened runtime
   and `com.apple.security.app-sandbox`. A networked host also needs
   `com.apple.security.network.client`. Do not add file access exceptions.
   Verify both signatures and inspect the final entitlements. For distribution,
   use secure timestamps, notarize and staple, then verify the extracted result
   on a clean machine. The offline signing script omits those distribution steps.
5. Package a single `Demo.app/` tree as `Demo-0.7.0.tar.gz` in the pinned directory.
   Prefer USTAR with regular files and directories only. The existing extractor
   refuses links and special members in the bundle, normalizes modes to 0644 or
   0755 and does not restore extended attributes. Check that all required resources,
   code seals and notarization survive. Frameworks with symlinks, including common
   Sparkle layouts, need a different packaging plan. ZIP, DMG, delta updates and
   phased rollouts are outside this profile. Limits are 1 MiB of JSON, 128 MiB
   of compressed data and 512 MiB of decompressed data. Budget memory for copies.
6. Sign the exact final bytes using Rune schema 1 full targets. See the
   [independent fixture signer](../fixture/sign.mjs). The URL must equal the pinned
   HTTPS directory plus the versioned filename. Rune signs size and SHA-256 along
   with identity, target, release version and sequence. The URL itself is unsigned.
   Keep the directory fixed and supply no query string or fragment. The manual
   fallback uses this same URL.

## Host behavior

Run [the example](../examples/sandbox.blood) on a worker. Connect `Progress` to
the UI on the appropriate thread. `check` returns an optional offer. The host
can present the marketing version and build before downloading. Resolve unsaved
work and obtain consent before `install_and_relaunch`. A `.Manual(url)` response
means keep running and present a download link. On errors stay open. On `.Quit`
terminate normally within 30 seconds. Do not start another launcher. The final
success signal is the new running build. The host waits at most 120 seconds for
the helper reply. The helper gives the client five seconds to acknowledge it.

For Spry-style numbering, use `CFBundleShortVersionString = 0.7` and
`CFBundleVersion = 10` with Rune version `0.7.0` and sequence 10. Sequence **must
equal** the positive decimal build number and increase even across marketing
version changes. Build 11 may have the same marketing version. Use unique archive
URLs for successive builds, for example with a new marketing patch number.
The installed signed build is the replay floor. Unlike RuneFeed.check, this path
does not persist the highest offer seen before installation. Use a dedicated
channel with no prereleases. The old in-process APIs and their SemVer behavior
remain available to existing callers.

For a future Sparkle handoff, deliver the transition release through the existing
trusted channel, retain `SUPublicEDKey` in that release and embed the independent
Rune key. Ensure only one updater owns a given installation at a time. Validate
the archive layout before enabling Rune. No Spry or Plastaq pipeline changes
are part of this checkout.

## Installer implementation

Rebuild both static libraries and regenerate the headers when changing the
bridge. The host sends only manifest and archive bytes. The installer creates
an opaque `Session` for one synchronous Blood call. It passes the handle to
the native operations explicitly. The pointer never goes over XPC, and the
asynchronous reply and launch callbacks never capture it.

Blood separates authority by phase.

| Service | Responsibility |
| --- | --- |
| `BundleTrust` | Supply authenticated host evidence and inspect signed candidates |
| `HostLifetime` | Obtain acknowledgment and wait for process exit |
| `Relaunch` | Request launch of the authenticated original or candidate |
| `Progress` | Observe work without influencing trust decisions |
| `Fetch` | Download on the host only |

The native bridge reports platform evidence. Blood compares the normalized
marketing version, numeric build, architecture and minimum OS, and supplies
all four deadlines. A private validated policy precedes offer selection.
Only a payload verified against the selected Rune digest can enter the
sandbox staging function. The ordinary download path shares that check.

The [transaction](../self_update/sandbox_transaction.blood) moves the lock from
`Prepared` to `HostExited` to `Exchanged`. A failure before exchange discards
the candidate. After exchange each structured path consumes the transaction
by finalizing, restoring or preserving the two copies. The installer logs
only an error category. The host protocol exposes readiness, manual fallback
or refusal. Failures after the ready reply cannot be delivered to the old host.

## Boundaries and recovery

Both XPC endpoints impose Developer ID, team and signing identifier requirements
using [Apple’s XPC peer checks](https://developer.apple.com/documentation/xpc/xpc_connection_set_peer_code_signing_requirement%28_%3A_%3A%29).
The installer obtains the sender's SecCode from the message audit token and
derives the host path from that code. It checks the physical nesting of Installer.xpc,
the running and disk code hashes, signed host plist and sandbox entitlement.
The service's main bundle identifies only the helper. The request carries two
byte buffers. No caller-supplied destination, launch options or executable are accepted.

The helper authenticates the manifest again, verifies a private copy of the archive
and uses Blood's bounded bundle extractor and directory lock. It checks nested
code, all architectures, the running CPU, bundle identity, minimum OS and exact
release/build binding before replying and again after exit. An explicit XPC transaction
covers work after sending the ready reply, including stage cleanup on disconnect. A kernel exit watch registered before
authentication avoids polling a recycled PID. The helper requires an acknowledgment
on the ready reply’s own XPC reply port. Without it the helper discards the stage
even if the host exits. The worker waits for exit, rechecks
the stage and exchanges directories atomically. Timeouts before exchange discard
the candidate. On explicit Launch Services failure it tries to exchange back and
reopen the original. If either launch times out or reports a different bundle
path, the installer leaves both copies in place. Before rollback the new app
is live. After rollback the original is live. The installer rechecks both
bundle identities after each launch request before removing the stage.
There is no persistent rollback backup after success.

Recovery ends after the launch request. A hard kill can leave private scratch
beside the complete old or new app and require a manual reopen. Failed reverse
exchange preserves the original in scratch. Do not blindly delete matching paths.
The directory lock coordinates cooperating writers. A malicious local process
able to rewrite the installation directory is outside the trust model.

## Validation status

Tested locally on Apple silicon using real Developer ID signatures, a sandboxed
host and an embedded XPC service. The signed tests covered a damaged app seal
inside an authenticated payload, a read-only parent, three consecutive abandoned handoffs,
a cancelled quit with stage cleanup, and a successful 10 → 11 exchange, relaunch and draft restoration.
Offline Blood tests cover malformed feeds and builds, stale and changed candidates,
payload tampering, exit timeout, simulated launch rejection with rollback and
retention of both versions when launch completion is unknown.

The [finite model](../self_update/sandbox_model_tests.blood) explores interleavings
of two attempts against one original. It shares the production settlement rule.
The safety checks cover exclusive replacement, acknowledgment before exchange,
preservation on uncertain outcomes and lock release. Liveness assumes each
attempt gets a turn, including timeouts. A deliberately faulty model that
skips confirmation must fail verification. These checks model exchange as
atomic and do not prove the behavior of XPC or the filesystem.

Separate offline tests exit a child process immediately before and after a
real directory exchange and check both trees and the lock from the parent.
These tests use temporary directories and fake platform services.

Still validate timestamped and notarized distribution on clean supported Macs,
Gatekeeper quarantine and translocation, App Management permissions, real
user-owned Applications folders, certificate rotation, incompatible architectures,
wrong-team peers, power loss and hard kills around exchange, multiple running
copies, large archives and post-launch crashes. Test actual Sparkle migration
separately. The local fixture does not establish production readiness.
