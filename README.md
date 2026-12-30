# self_update for Blood

Lets a Blood program find, verify and install its own updates. It can replace

- a single executable on macOS or Linux, or
- a whole macOS app bundle, checked and then exchanged in one step.

Releases can come from GitHub, GitLab, Gitea, Gitee, an S3 bucket or a JSON manifest. Archives
can be required to carry a publisher signature. Ordinary installs keep the replaced version
by default. The sandbox installer holds it through the launch request. Calls block until
they finish. Run updates in a background task if your program has a UI.
Progress is silent by default.

HTTP and TLS come from Blood's own packages, so no external HTTP program is needed. Built with
Blood 0.0.28. The release discovery and single-file installation started as a port of the Rust
crate [self_update 1.4.0](https://docs.rs/self_update/1.4.0/self_update/).

**Blood's TLS and cryptography are pre-alpha and unaudited, and so is the signature check here.
Do not rely on them alone. For a macOS app, also check the new bundle with `codesign`.**

## Add it to a project

```blood
Dep {
    name: "self_update"
    source: .Git {
        url: "https://github.com/milesegan/blood-self-update.git"
        tag: "v0.5.0"
        path: "self_update"
    }
    caps: [.Clock, .Env, .Fs, .Net, .Process, .Random, .Scheduler]
    allow_ffi: true
}
Dep { name: "http", source: .Blood, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
Dep { name: "tls", source: .Blood, caps: [.Fs] }
```

`restart` calls `execve`, which is why `allow_ffi` is needed. Copy
the `grants` from [workspace.blood](workspace.blood) into your own workspace, then run
`blood pkg lock`. The optional `Inspector.Codesign` layer runs `/usr/bin/codesign` through
`std.sys.Process`.

## Sandboxed Developer ID apps (preview)

Available starting with v0.5.0. Use `self_update` and the [installer](installer) from the
same tag, with the same capabilities and `allow_ffi: true`. The host uses Foundation and Security. Only the separately signed
XPC service needs AppKit for relaunch. See the [packaging and test guide](docs/sandbox.md)
and the [offline signed fixture](fixture/run.py).

Provide `MacNative`, `MacHandoff`, your usual `Fetch` and a `Progress` observer.
Display `offer.version()` and `offer.number()` before asking to install.
The handoff reports readiness to quit. It cannot report successful installation
to a process that has already exited.

Rebuild the host and helper together when updating from the earlier preview.
The native handoff signature now includes deadlines and the generated installer
header uses an opaque session pointer. The application-facing methods below and
the 0.4.0 APIs are unchanged. No additional host capabilities are required.
The helper provides `BundleTrust`, `HostLifetime` and `Relaunch` to
`serve_sandbox(manifest, archive)`. Typed `HandoffError` values stay local to
the helper. The `verify` package is a test-only dependency.

```blood
namespace demo.sandbox

/// Run on a worker with MacNative, MacHandoff, Fetch and Progress provided at the root.
/// A UI can keep the offer and call install_and_relaunch after the user agrees to quit.
pub fn check() -> Option<self_update.SandboxUpdate>
    needs { self_update.MacNative, self_update.MacHandoff, self_update.Fetch, self_update.Progress }
    fails { self_update.ConfigError, self_update.FetchError, self_update.ReleaseError, self_update.TrustError } {
    let policy = self_update.SandboxPolicy.running() ?? return .None
    policy.check()?
}

/// On Quit, finish saving state and exit normally. On Manual, show the URL and keep running.
pub fn install(move offer: self_update.SandboxUpdate) -> self_update.Handoff
    needs { self_update.Fetch, self_update.MacHandoff, self_update.Progress }
    fails { self_update.ConfigError, self_update.FetchError, self_update.ReleaseError, self_update.TrustError } {
    offer.install_and_relaunch()?
}
```

## Replace an executable

```blood
namespace demo.update

/// The publisher's 32-byte zipsign public key, in base64. Use your own: this one is a placeholder.
priv const PUBLISHER: str = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="

/// Replaces a single executable. Edit the names before you run it.
pub fn main() fails { self_update.ConfigError, self_update.Error } {
    provide {
        tls.Unaudited, http.Client.Host, self_update.Progress.Silent,
        self_update.Fetch.Anonymous, self_update.Inspector.None,
        self_update.Verifier.Zipsign([self_update.verifying_key(PUBLISHER)?])
    } {
        let config = self_update.Config {
            name: "demo"
            current_version: "1.0.0"
            source: .Github { owner: "owner", repo: "project" }
            platform: self_update.Platform.host()?
            destination: .File { path: "/opt/demo/bin/demo" }
            asset: .Named("demo-{{ version }}-{{ target }}.tar.gz")
        }
        let _ = config.update()?
    }
}
```

An update goes through these steps, and you can stop, ask or log between any of them:

| Step | Does |
|---|---|
| `check(config)` | Lists releases and picks one. `.update` is a `Plan`, or `.None` |
| `plan.download()` | Downloads into memory and runs the `Verifier`. Only this makes a `Verified` |
| `verified.install()` | Unpacks beside the installed version, runs the `Inspector`, then swaps it in |

`update(config)` does all three without stopping. Use `verified.stage()` instead of `install` to
look at the unpacked version first. Consume the result with `Staged.discard(move staged)` or
`Staged.commit(move staged)?`. A manual preview retains the verified archive in memory.
Commit extracts a fresh candidate from those bytes and runs the inspector on that candidate.
Edits to the preview do not carry over. Direct `install` extracts only once.

`current_version` is the version that is running, and `path` is an absolute path in an existing
directory. `Platform.host()` assumes GNU on Linux, so set `libc: .Musl` for a musl build. The
update takes effect at the next launch. `restart(path, args)` replaces the running process through
POSIX exec, keeps the environment and prepends the program name. To limit how often you check,
`CheckInterval` keeps a timestamp in a file you choose: call `should_check` before checking and
`record_check` after a successful check.

All commits and rollbacks take a nonblocking lock on the destination’s parent
directory. Two updates in the same directory can contend even when they replace
different programs. Retry after a lock error with a fresh check. Commit compares
the destination’s file identity with the one captured at staging, including absence.
This detects replacement by another installer, not changes to a file in place.

## Update the running Developer ID app

Starting with v0.4.0, the package links Foundation and Security on macOS for `MacNative`.
Other platforms can continue using the portable API. No new capabilities are required.

Provide `self_update.MacNative` at the application entry point. Read
`self_update.MacBundle.running("MyUpdateFeedURL")` with the name of your
Info.plist field. The returned bundle contains the path, identifier, version,
build and feed. An empty feed disables discovery for unbundled executables,
missing versions and invalid or non-HTTPS URLs.

Use that path for `Destination.Bundle` and the running version for
`Config.current_version`. After selecting a release, call `plan.install_macos()?`
with the usual fetch, verifier, filesystem and progress providers. It verifies
the download, stages it and takes a nonblocking lock on the parent directory through
inspection, exchange and backup. Inspection requires the running app's Developer
ID team and identifier, validates nested code and all architectures, checks
the selected version and host compatibility, and rereads the installed bundle
to reject a stale replacement. It supplies its own inspector. For a custom
requirement, use the general bundle API below.

## Replace a macOS app

Replacing only the executable inside an app breaks its code signature, so replace the bundle.
Provide the same host, progress, fetch and verifier layers as above. This example supplies its
own inspector. Replace `com.example.demo` and `TEAMID` with your bundle and team identifiers.

```blood
namespace demo.bundle

/// Replaces the macOS app that `executable` runs from. `.None` when it can't be replaced or
/// nothing newer fits.
pub fn update_app(executable: str) -> Option<self_update.Installed>
    needs { self_update.Fetch, self_update.Verifier, self_update.Progress, std.sys.Env, std.sys.Fs, std.sys.Process }
    fails { self_update.ConfigError, self_update.Error } {
    let .Some(app) = self_update.enclosing_app(executable) else { return .None }
    let destination = self_update.Destination.Bundle { path: app, member: "Demo.app" }
    if !self_update.can_replace(destination) { return .None }
    let config = self_update.Config {
        name: "demo"
        current_version: "1.0.0"
        source: .Github { owner: "owner", repo: "project" }
        platform: self_update.Platform.host()?
        destination: move destination
        asset: .Named("Demo-{{ version }}.tar.gz")
    }
    let requirement = "identifier \"com.example.demo\" and anchor apple generic and certificate leaf[subject.OU] = \"TEAMID\""
    provide { self_update.Inspector.Codesign(requirement) } {
        config.update()?
    }
}
```

- The archive must be a `.tar.gz` or `.tgz`. `member` is the bundle's path inside it.
- `enclosing_app` finds the bundle around an executable. `can_replace` tells whether the folder
  holding it is writable, which is false on a read-only disk image.
- Links in the bundle are refused, so a bundle whose frameworks contain symlinks can't be
  installed.
- `commit` exchanges the two bundles in one step. If it fails, for example because another user
  owns the app, the installed app stays as it was.
- To restart, start the new bundle with `/usr/bin/open -n` and exit. `restart` needs the
  executable's path, which can change between versions.

## Go back

The replaced version is kept beside the new one, as `.demo.previous` or `.Demo.app.previous`.
`rollback(destination)` puts it back when no supervised trial is pending. For supervised
installs use `feed.rollback(destination)` with the same private state directory. One
version is kept, so it works once per update and then fails with `NoBackup`. Set
`recovery: .DiscardPrevious` to keep none.

### Migrating existing callers

| Previous API | Current API |
|---|---|
| `plan.release.version` | `plan.release().version` |
| `plan.asset.name` | `plan.asset().name` |
| `Config.keep_previous: true` | Omit `recovery` or use `.KeepPrevious` |
| `Config.keep_previous: false` | Set `Config.recovery` to `.DiscardPrevious` |
| `RuneFeed.supervised: true` | Set `Config.recovery` to `.Supervised` and call `feed.check(config)` |

The accessors borrow the selected metadata. To keep a value after consuming the
plan, copy just that field first, for example `let name = plan.asset().name.clone()`.
Ordinary `check` and `choose` reject `.Supervised` because they lack a signed Rune target.

## Find releases

| Source | Notes |
|---|---|
| `.Github { owner, repo }` | Set `api` for GitHub Enterprise |
| `.Gitlab { project }` | Set `server` for your own |
| `.Gitea { server, owner, repo }` | |
| `.Gitee { owner, repo }` | |
| `.S3 { bucket_url, key_prefix }` | ListObjectsV2, with keys like `dist/demo-v1.2.3-aarch64-apple-darwin.zip` |
| `.Manifest { url }` | `{"schema":1,"releases":[{"version":"1.2.3","assets":[{"name":"demo-linux","url":"demo-linux"}]}]}` |

Servers and buckets omit the trailing slash. Forges accept a `tag_prefix` for monorepos.

- `upgrade` is `.Compatible` by default, which never crosses a major version, or a minor version
  below 1.0. `.Major` takes the newest release. `.Exact` takes one version, including a downgrade.
- Automatic upgrades ignore changes to build metadata alone and skip prereleases unless
  you set `prereleases: true`. `.Exact` can select a specific build or prerelease.
- `check` also reports newer releases that it passed over in `skipped`, with the reason. A release
  with no file for this platform is skipped, and the next one is tried.
- At most `limits.pages` pages are read. `truncated` means the limit was reached and more
  releases may exist. S3 lists keys alphabetically, so a truncated bucket may be missing its
  newest release. Repeated page URLs, repeated S3 tokens and conflicting S3 pagination
  fields fail with `ReleaseError.BadListing`.
- `choose(config, listing)` does the same without I/O, for a `Listing` you build yourself.

Name the asset when you can: `asset: .Named("demo-{{ version }}-{{ target }}.tar.gz")`. Patterns
accept `{{ name }}`, `{{ version }}` and `{{ target }}`. The default, `.Auto`, looks for the target
triple and then for the OS and architecture under their usual aliases. It ignores checksums,
signatures and packages such as `.deb` and `.dmg`, and fails with `AssetAmbiguous` instead of
guessing between two files. `.Named` also fails with `AssetAmbiguous` if the name occurs
more than once in the release. macOS files marked only `universal` need `.Named`.

## Use a signed Rune feed

`RuneFeed` is available starting with v0.4.0. The existing grants and
FFI settings still apply. Use `feed.check(config)` for Rune schema 1 full releases.
The regular `config.check()` continues to read our separate `releases[]` format.

Set `source` to `.Manifest { url: "https://updates.example.org/latest.json" }` and
`asset` to `.Named("Demo-{{ version }}.tar.gz")`. For the example below, use the
running Developer ID app's version and bundle destination with member `Demo.app`.
Supply a trusted public key out of band. The example expects an Apple silicon
build. Set the exact Rune target for your distribution, including any libc policy.

- The reader accepts up to 1 MiB of JSON, 64 targets and 16 trusted keys. It
  checks every target with Ed25519 over Rune's canonical app, artifact, channel,
  sequence, version, target key, size and SHA-256. Overlap trusted keys during
  rotation. A malformed or unsigned target rejects the feed. No matching target
  means no selection. Patches and unsigned rollout instructions are ignored.
- The URL is unsigned. The selected URL must equal the configured directory
  plus the expected filename after expansion. Use a trailing slash, no query
  or fragment, and the usual asset variables. The built-in fetchers apply the
  same HTTPS redirect and credential rules as other downloads.
- The signed length and digest are mandatory even with `Verifier.Unverified`.
  The application’s verifier runs afterward. The archive formats supported by
  each destination still apply. In particular, bundle installs require TGZ.
- Provide an existing, trusted, owner-only directory (mode 0700) outside the
  destination and backup. Keep its absolute path and the installation path
  stable. Use the same paths in every process. A successful authentication and
  location check records the highest sequence for this installation, app,
  artifact, channel and target, including offers skipped by version policy.
  Reusing a sequence requires identical version, size and digest. Set
  `minimum_sequence` for a first-use floor. Deleting state loses replay history.
  Rollback and `.Exact` never lower it. Commit rechecks the record and rejects
  a destination replaced since the signed check.

### Prepare now and install on quit

`plan.download()` holds verified bytes in memory. `plan.download_cached()` also
stores the original archive in the state directory for reuse after a fresh signed
check. Both require a verifier. Cache hits repeat verification. Discard previews
and extract afresh for installation. The host can remove unused `.archive` files
between updates. A corrupt cache entry fails verification, so remove that entry
or use `download()` for a fresh transfer.

```blood
namespace demo.rune

pub enum Update {
    Disabled
    Unwritable
    Current
    Ready(self_update.Verified)
}

/// Run on a worker. Provide Fetch, Progress and a Verifier at the application root.
pub fn prepare(enabled: bool, state_dir: str, key: [u8; 32], config: self_update.Config) -> Update
    needs { self_update.Fetch, self_update.Progress, self_update.Verifier, std.sys.Fs }
    fails { self_update.ConfigError, self_update.FetchError, self_update.ReleaseError,
        self_update.TrustError, self_update.InstallError } {
    if !enabled { return .Disabled }
    let feed = self_update.RuneFeed {
        app: "demo", artifact: "desktop", channel: "stable", target: "darwin-aarch64"
        keys: [key], state_dir: state_dir.clone()
        directory: "https://updates.example.org/v{{ version }}/"
    }
    let .Some(plan) = feed.check(config)?.update else { return .Current }
    if !self_update.can_replace(config.destination) { return .Unwritable }
    .Ready(plan.download_cached()?)
}

/// Call only after the app has agreed to quit.
pub fn on_quit(move update: Update) -> Option<self_update.Installed>
    needs { std.sys.Fs, self_update.Progress, self_update.MacNative } fails { self_update.Error } {
    let .Ready(verified) = move update else { return .None }
    .Some(verified.install_macos()?)
}
```

If the user cancels, drop the ready value. No replacement takes place until
`on_quit`. Use `verified.install()` with an explicit inspector for other destinations.
`RuneFeed.check` and `Plan.download_cached` add filesystem access and can report
the five error types listed below. `Verified.install_macos` returns the combined
`Error` and supplies the same inspector as `Plan.install_macos`.

### Supervise startup

Set `recovery: .Supervised` on `Config` only with a separate launcher that survives
application failure. This policy keeps a backup and requires an existing installation and atomic
filesystem exchange even for single files. Use one trusted state directory per
installation. No process is launched automatically.

1. Have the launcher call `feed.pending(destination)?` before starting the app.
   This reconciles an interrupted swap or backup. With no pending trial, launch
   normally. If `restore_failed` is true, stop and request explicit intervention.
2. For a pending trial, pass its token to that launch only. After initialization,
   call `feed.confirm(destination, token)?`. The previous version remains available.
3. On an explicit startup failure, the launcher calls
   `feed.startup_failed(destination, token)?` to quarantine that version and digest
   and restore the previous installation. Each failed build stays quarantined
   independently. A timeout alone is insufficient.
   If restoration fails, do not loop. Inspect the failure before retrying.
   A corrected build needs a new digest and higher sequence.

During a trial, a sibling marker such as `.demo.trial-pending` blocks path-only
rollback and other commits. Leave it in place. For a manual rollback call
`feed.rollback(destination)?`. It reconciles the private journal and restores the
immediate predecessor under one lock. If the swap never happened or restoration
already happened, it finishes cleanup without going back another version.
With no trial it performs ordinary rollback. Manual rollback does not quarantine
a build. Use `startup_failed` for an observed startup failure.
Ambiguous disk state is an error. Recovery covers the journaled replacement
through startup, not a process killed during download or early extraction.
The launcher methods need `std.sys.Fs` and fail with `ConfigError` or `InstallError`.

## Choose what to trust

There is no default. Leaving out a `Verifier` is a compile error.

| Layer | Trusts |
|---|---|
| `Verifier.Zipsign(keys)` | A [zipsign](https://github.com/Kijewski/zipsign) signature inside a `.tar.gz` |
| `Verifier.Ed25519(key, suffix)` | A raw 64-byte signature in a second asset, such as `demo.sig` |
| `Verifier.Pinned(digest)` | One known `sha256:hex` or `sha512:hex` |
| `Verifier.ListedDigest` | The digest in the release listing |
| `Verifier.SumsFile(pattern)` | A checksum file in the same release |
| `Verifier.Unverified` | Everything |

- Only the first three protect you from a hijacked release server. The two after them find
  damaged downloads.
- `Zipsign` refuses an asset whose name lacks the exact release version, because the signature
  covers the name but not the release that lists it. This stops an old signed archive from passing
  as a new release. Keep the platform in the name too.
- `Ed25519` covers only the bytes, so it can't stop an old signed file from being offered as new.
- To add your own check, write a layer that declares `needs { Verifier }`, calls the one below it
  and then fails with `Untrusted` if your check does.

## Inspect before replacement

Every commit requires an explicit `Inspector`, including commits through `install` or `update`.
The `Verifier` still checks the downloaded bytes before unpacking.

- `Inspector.None` skips additional checks on the staged files.
- `Inspector.Codesign(requirement)` runs macOS code signature verification on the staged
  path. A two-minute timeout raises an inspection I/O error with kind `TimedOut`.
  A blank requirement or one containing control characters
  fails with `ConfigError` when the layer is created.
- To add your own check, implement `Inspector.inspect(path, destination)`. Read the candidate
  at `path` and treat both the candidate and the destination as read-only. To combine checks,
  declare `needs { Inspector }` and call `Inspector.inspect(path, destination)?` in your layer.

A refusal (`Distrust`) becomes `TrustError.Untrusted` with the original asset name.
A `std.sys.IoError` becomes `InstallError.Io` with step `"inspect"`. Either failure removes
the staged files and leaves the installation and its previous version alone.

## Download progress

The core package needs no `.Stdio` grant. For terminal output, add the optional package
at the same tag as `self_update` and provide `self_update.terminal.Terminal` in place of
`self_update.Progress.Silent`. This replaces the former `Progress.Terminal` layer.

```blood
Dep {
    name: "self_update.terminal"
    source: .Git {
        url: "https://github.com/milesegan/blood-self-update.git"
        tag: "v0.5.0"
        path: "terminal"
    }
    caps: [.Clock, .Env, .Fs, .Net, .Process, .Random, .Scheduler, .Stdio]
}
```

The layer writes phase messages to stderr and a live byte count on a terminal.
The display refreshes up to ten times a second and shows a percentage when the response
has a usable `Content-Length`. Redirected stderr gets one line per phase. Use `Progress.Silent`
to disable output. Both layers work with the same update code.

For a GUI or logger, supply your own `Progress` layer. Its infallible `report(event: Event)`
runs synchronously. Keep it quick and forward events to the UI thread if needed.
Use a separate observer per concurrent update to keep their counters distinct.

| Event | Meaning |
|---|---|
| `Checking`, then `Available { version }` or `NoUpdate { truncated }` | A check started and returned a plan or no selection. A truncated search may have missed a release. |
| `Downloading { asset }` | Start a fresh counter for this file. |
| `Transfer { received, total }` | Cumulative bytes read so far. An uncertain `total` is `.None`. A final empty read can confirm or retract the total at the same byte count. |
| `Downloaded { bytes }` | The complete file passed the download size and nonempty checks. |
| `Verifying` | The verifier may download a separate signature or checksum with its own counter. |
| `Staging`, `Inspecting`, `Installing`, `Installed { version }` | Unpack, inspect, replace and report success after staging cleanup. |

`check`, `download`, `stage` and `commit` report their own phases, so manual workflows see the
same events as `update`. `choose` stays pure. A failure stops the sequence and propagates through
the normal typed errors. Use `Downloaded` to identify completion even if a server advertises a size.

Add `Progress` to the `needs` of helpers that call these operations. Provide it alongside the
fetch and verifier layers so they share the same observer. The library reports download
start and completion even with a custom `Fetch`. To report intermediate counts, check
`Progress.wants_transfers()` and report `Transfer` while reading a successful binary response.
The method defaults to true. Return false for a phase-only observer.

## Connect

- `Fetch.Anonymous` sends no credentials. It connects directly over public IPv4 with HTTP/1.1 and
  TLS 1.3, and follows up to eight HTTPS redirects within five minutes.
- `Fetch.Bearer("https://api.github.com", token)` is for private releases. The token goes only to
  that exact origin, including the port, and is dropped on redirects elsewhere.
- Blood 0.0.27 and later have you choose the TLS backend. Provide `tls.Unaudited`, Blood's own,
  or another `tls.Tls` layer beside the HTTP client. `http.ClientFetch` needs one too.
- Use `http.Client.Host` at the program root for live progress. It provides `std.sys.Host`,
  `std.tasks.PoolTasks`, `http.DnsLookup` and `http.Client.Live`. If you already provide the
  other three, use `http.Client.Live` directly. The older `http.ClientFetch` buffers the
  response before the first read, so its events cannot track the network transfer.
- For a proxy, private addresses or another trust policy, write your own `Fetch` layer.

## Limits and failures

- Downloads are held in memory. The defaults in `limits` are 128 MiB downloaded and 512 MiB
  unpacked. Bundles unpack to disk in pieces and everything else in memory.
- `.File` reads plain files, gzip, XZ, TAR, TGZ, TXZ and ZIP. Its `member` is the exact path in the
  archive, `{{ name }}` by default, and is ignored for plain files.
- `.Tree` replaces a **whole directory** with the files you list. Files you don't list disappear.
  Each archive member and each destination path can occur only once. A mapped file
  cannot also be a parent directory of another mapped file.
- `.Tree` and `.Bundle` need a filesystem that can exchange two directories. Symlinked
  destinations are refused.
- A failure leaves the installed version in place and removes what was staged.

### Handling failures

Use `config.check()?`, `plan.install()?` or `config.update()?` for a single
`self_update.Error`. The first two let the user approve a specific plan. Installing that
plan downloads and verifies it without repeating discovery. The third runs the whole flow.
Each method supports `try` to get a `Result`. The wrapper preserves the underlying
error and its display text in `.Config`, `.Fetch`, `.Release`, `.Trust` or `.Install`.

```blood
let result = config.update() catch {
    self_update.Error.Trust(_) => return 2
    e => { std.sys.Stdio.eprintln("Update failed · $e"); return 1 }
}
```

Setup calls such as `Platform.host()` still raise `ConfigError`. To propagate them
through the same error type, use `Platform.host() catch { e => fail .Config(e) }`.

The functions below expose narrower failure sets. Each error implements `Eq` and `Show`.
Catch a specific variant and use `_ => ?` to propagate the other failures.

```blood
let found = self_update.check(config) catch {
    self_update.FetchError.RateLimited { .. } => return
    _ => ?
}
```

| Type | What to check |
|---|---|
| `ConfigError` | Settings, destination paths, credentials or verifier configuration |
| `FetchError` | Connectivity, HTTP status or a rate limit's optional `retry_after` in seconds |
| `ReleaseError` | Listing, asset selection, unsafe names, size limits or archive contents |
| `TrustError` | `Untrusted` carries the asset name and a `Distrust` reason |
| `InstallError` | Local I/O, a destination of the wrong kind or a missing backup |

| Operation | Possible failures |
|---|---|
| `choose` | `ConfigError`, `ReleaseError` |
| `Fetch.get`, `list`, `check` | `ConfigError`, `FetchError`, `ReleaseError` |
| `Verifier.verify`, `plan.download` | `ConfigError`, `FetchError`, `ReleaseError`, `TrustError` |
| `verified.stage` | `ReleaseError`, `InstallError` |
| `Inspector.inspect` | `Distrust`, `std.sys.IoError` |
| `Staged.commit` | `TrustError`, `InstallError` |
| `verified.install` | `ReleaseError`, `TrustError`, `InstallError` |
| `rollback` | `ConfigError`, `InstallError` |
| `update` | All five |

An unsafe destination mapping raises `ConfigError`. An unsafe name or invalid HTTPS
address in a selected asset, signature or checksum file raises `ReleaseError` before
the fetch layer runs. A missing signature or checksum raises `TrustError`.

Custom layers can declare just the failures they use. To print `"$e"` in a catch arm,
handle enough variants first that only one error type remains.

## Not included

Windows self-replacement, code signing, zipsign for `.zip`, symlinks in archives and signed
AWS requests. Of the Rust crate's API, the Cargo macros and async client
are also left out.

## Work on it

```sh
blood pkg fetch
blood check
blood test
blood lint
blood run demo.main
```

The tests are offline. On macOS a test uses `codesign` to ad hoc sign a temporary copy of the
test executable and check matching and mismatched identifiers. No signing identity is needed.
`demo.main` lists a public project's GitHub releases without installing
anything. The examples above are [update.blood](examples/update.blood), [bundle.blood](examples/bundle.blood) and
[rune.blood](examples/rune.blood). The library is in `self_update/`. [AGENTS.md](AGENTS.md)
describes the layout and the rules that keep updates safe.

MIT. Upstream attribution is retained in LICENSE.
