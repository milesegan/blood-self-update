# API design for 0.2

Status: built. The README covers how to use it, and this file records why it looks this way.

## What a caller writes

```blood
let config = self_update.Config {
    name: "demo"
    current_version: "1.0.0"
    source: .Github { owner: "owner", repo: "project" }
    platform: self_update.Platform.host()?
    destination: .File { path: "/opt/demo/bin/demo" }
}

let found = self_update.check(config)?
let .Some(plan) = found.update else { return }
// Show plan.release().version and ask, log, or just continue.
let done = plan.download()?.install()?
```

`self_update.update(config)?` does the same without stopping. Progress is silent by default.

`main` chooses how to fetch and what to trust:

```blood
provide {
    tls.Unaudited, http.Client.Host, self_update.Progress.Silent,
    self_update.Fetch.Anonymous, self_update.Inspector.None,
    self_update.Verifier.Zipsign([self_update.verifying_key(PUBLIC_KEY)?])
} { .. }
```

## Rules behind the design

1. **Data is a value, open behaviour is a service.** Sources, platforms and destinations are
   enums or structs, so they can come from a config file. Fetching, verification and inspection are
   services, so any package can supply its own.
2. **Trust has no default.** Downloads require a `Verifier` and commits require an `Inspector`. Skipping
   verification means writing `Verifier.Unverified` where a reviewer will see it.
3. **Only verified bytes can be installed.** `Verified` has private fields, so only
   `Plan.download` can make one. `install` consumes it.
4. **Nothing is passed over silently.** `check` reports newer releases it did not choose.
5. **Typed failures.** Each step declares the classes of failure callers need to handle.
   `restart` and `CheckInterval` keep their own.
6. **Numbers are refined, strings are not.** Limits are `std.NonZeroU64`, so a zero literal is a
   compile error and the runtime checks are gone. In Blood 0.0.23 a refined `str` can't be proved
   from a literal and has no `.check`, only a constructor that traps. Paths, names and addresses
   often come from config files, so they stay `str` and fail with `InvalidConfig`.

## Pipeline

```blood
pub fn list(source: Source, pages: std.NonZeroU64) -> Listing needs { Fetch } fails { ConfigError, FetchError, ReleaseError }
pub fn choose(config: Config, listing: Listing) -> Check fails { ConfigError, ReleaseError }
pub fn check(config: Config) -> Check needs { Fetch, Progress } fails { ConfigError, FetchError, ReleaseError }

pub fn Plan.download(move plan: Plan) -> Verified needs { Fetch, Verifier, Progress } fails { ConfigError, FetchError, ReleaseError, TrustError }
pub fn Verified.install(move v: Verified) -> Installed needs { std.sys.Fs, Inspector, Progress } fails { ReleaseError, TrustError, InstallError }

// `install` in two halves, to inspect the new version first.
pub fn Verified.stage(move v: Verified) -> Staged needs { std.sys.Fs, Progress } fails { ReleaseError, InstallError }
pub fn Staged.path(s: Staged) -> str
pub fn Staged.commit(move s: Staged) -> Installed needs { std.sys.Fs, Inspector, Progress } fails { TrustError, InstallError }
pub fn Staged.discard(move s: Staged) needs { std.sys.Fs }

pub fn update(config: Config) -> Option<Installed> needs { Fetch, Verifier, std.sys.Fs, Inspector, Progress } fails { ConfigError, FetchError, ReleaseError, TrustError, InstallError }
pub fn can_replace(destination: Destination) -> bool needs { std.sys.Fs }
pub fn rollback(destination: Destination) needs { std.sys.Fs } fails { ConfigError, InstallError }

pub struct Check { pub update: Option<Plan>, pub skipped: Vec<Skipped>, pub truncated: bool }
pub struct Skipped { pub version: str, pub why: Skip }
pub enum Skip { Major, Prerelease, NoAsset }
pub struct Installed { pub version: str, pub path: str, pub previous: Option<str> }
```

`check` is `list` followed by `choose`. `choose` does no I/O, so a custom source only has to
build a `Listing`, and selection tests need no fake server.

`install` unpacks and checks everything before it touches the destination. `Staged` is linear, so
forgetting to commit or discard one is a compile error. Every commit runs the chosen inspector.

## Configuration

```blood
pub struct Config {
    pub name: str
    pub current_version: str
    pub source: Source
    pub platform: Platform
    pub destination: Destination
    pub upgrade: Upgrade = Upgrade.Compatible
    pub prereleases: bool = false
    pub asset: AssetName = AssetName.Auto
    pub recovery: RecoveryPolicy = .KeepPrevious
    pub limits: Limits = Limits {}
}

pub enum Source {
    Github { owner: str, repo: str, tag_prefix: str = "", api: str = "https://api.github.com" }
    Gitlab { project: str, tag_prefix: str = "", server: str = "https://gitlab.com" }
    Gitea { server: str, owner: str, repo: str, tag_prefix: str = "" }
    Gitee { owner: str, repo: str, tag_prefix: str = "" }
    S3 { bucket_url: str, key_prefix: str = "" }
    Manifest { url: str }
}

pub enum Upgrade { Compatible, Major, Exact { version: str } }
pub enum AssetName { Auto, Named { pattern: str } }

pub enum Destination {
    File { path: str, member: str = "{{ name }}", executable: bool = true }
    Tree { path: str, files: Vec<Mapping> }
    Bundle { path: str, member: str = "{{ name }}.app" }
}

pub struct Limits {
    pub download: std.NonZeroU64 = 134_217_728
    pub unpacked: std.NonZeroU64 = 536_870_912
    pub pages: std.NonZeroU64 = 32
}

pub struct Platform { pub os: std.os.Os, pub arch: std.os.CpuArch, pub libc: Libc = Libc.Gnu }
```

Patterns accept `{{ name }}`, `{{ version }}` and `{{ target }}`.

### Choosing a release

- `Compatible` never crosses a major version, or a minor version below 1.0. Those releases
  are reported as `Skip.Major`.
- `Major` takes the newest release.
- `Exact` takes that version, including a downgrade or prerelease. It returns no update if
  that version is already current.
- `prereleases: false` ignores a release if either its version or the forge marks it as a
  prerelease. A current prerelease can still move to the matching stable version.
- A release with no asset for the platform is reported as `Skip.NoAsset`, and the next best
  one is tried.
- Reaching the page limit sets `truncated` and keeps what was found. S3 lists keys
  alphabetically, so a truncated bucket may be missing the newest release. An `Exact` version
  not found in a truncated list fails with `BadListing`, not `ReleaseMissing`.

### Choosing an asset

`Named` is the recommended form, for example `"demo-{{ version }}-{{ target }}.tar.gz"`.

`Auto` compares name parts without regard to case:

1. Drop checksum and signature files, and formats this package can't install, such as `.deb`,
   `.dmg`, `.msi` and `.zst`.
2. Keep names containing the exact target triple. If there are none, keep names containing
   both the OS and the architecture, using these aliases: `darwin`/`macos`,
   `aarch64`/`arm64`, `x86_64`/`amd64`/`x64`. An OS name may end in digits, as in `macos14`.
   Android files don't count as Linux. macOS files marked only `universal` need `Named`.
3. On Linux, a GNU platform prefers GNU or unmarked files, then accepts musl. A musl platform
   prefers musl, then accepts unmarked files, and never accepts a file marked GNU.
4. One match wins. None means `NoAsset`. Several fail with `AssetAmbiguous`, listing the names.

There is no fallback that ignores the platform.

## Verification

```blood
pub service Verifier {
    fn verify(release: Release, asset: Asset, data: [u8]) fails { ConfigError, FetchError, ReleaseError, TrustError }
}
```

| Layer | Trusts |
|---|---|
| `Verifier.Zipsign(keys)` | A zipsign signature inside a `.tar.gz`, by any of the keys |
| `Verifier.Ed25519(key, suffix)` | A detached signature beside the asset, such as `app.tar.gz.sig` |
| `Verifier.Pinned(digest)` | One known digest |
| `Verifier.ListedDigest` | The digest in the release listing |
| `Verifier.SumsFile(pattern)` | A checksum file in the same release |
| `Verifier.Unverified` | Everything |

Only the first three protect against a compromised release server. `ListedDigest` and
`SumsFile` detect damaged downloads. A zipsign signature also covers the file's name, so
`Zipsign` requires the release version in it and an old signed archive can't pass as a new one.
The Ed25519 signature covers the bytes only and can't tell. Closing that gap needs a signed
manifest, which this design leaves for later.

A layer that declares `needs { Verifier }` stacks on another one, so checks can be combined.
Layers can hold a runtime key, which the current `fn([u8]) -> bool` hooks cannot.

Blood's cryptography is still unaudited, so the README warning stays.

## Fetching

```blood
pub service Fetch {
    fn get(url: str, accept: Accept, limit: std.NonZeroU64) -> Response fails { ConfigError, FetchError, ReleaseError }
}
pub enum Accept { Listing, Binary }
pub struct Response { pub data: Vec<u8>, pub final_url: str = "", pub next: Option<str> = .None }
```

- `Fetch.Anonymous` sends no credentials.
- `Fetch.Bearer(origin, token)` sends the token only to that exact origin. The caller supplies
  the token, so the library no longer reads `SELF_UPDATE_TOKEN`.

`Fetch` replaces `Http`, which is easily confused with the `http` package.

## Progress

```blood
pub shareable service Progress default Progress.Silent {
    fn report(event: Event)
    fn wants_transfers() -> bool { true }
}
```

Each phase reports its own events. `choose` remains pure and failures use the existing error
types. The application provides the same observer to the update, the built-in fetch layers
and the verifiers that fetch companions. `Progress.Terminal` needs `std.sys.Stdio` and
`std.sys.Clock`. `Progress.Silent` opts out of per-read accounting.

For binary requests the built-in layers wrap `http.Client` for one redirect chain. The
wrapper observes successful body reads and reports cumulative counts after releasing its
lock. The HTTP client retains responsibility for deadlines, redirects, credentials, byte
limits and closing each body. `http.Client.Live` reads incrementally. The final download
still lives in memory so verification precedes extraction.

## Staged inspection

```blood
pub service Inspector {
    fn inspect(path: str, destination: Destination) fails { Distrust, std.sys.IoError }
}
```

`Inspector.None` explicitly skips further checks. `Inspector.Codesign(requirement)` needs
`std.sys.Process` and can fail with `ConfigError` during construction. Custom inspectors may
stack by calling the inspector below them. They must leave the staged and installed files alone.

The commit owns cleanup and knows the original asset name. It maps an inspector's `Distrust`
to `TrustError.Untrusted` and an I/O failure to `InstallError.Io` with step `"inspect"`.

## Installing and rolling back

1. Stage beside the destination, with the candidate in a separate directory from scratch files.
2. Write and sync the new files.
3. Inspect the staged path before touching the destination or backup.
4. For a file with backups enabled, hard-link or copy the current file into staging before
   renaming the new file into place. For a directory, exchange the two. If keeping a backup,
   publish the displaced version at `.App.previous` in one step.
5. Sync the parent directory.

The destination is never missing during this. A backup failure in step 4 triggers an attempt to undo the swap. If the undo
fails too, the verified update stands and `previous` is `.None`. This path and
`recovery: .DiscardPrevious` both retire any older backup. Retirement moves the backup into
staging for cleanup or removes it in place if the move fails. If the filesystem denies
both operations, a stale or incomplete backup can remain.

`rollback` works from the path instead of an `Installed` value, because the need for it usually
shows up after a restart. It fails with `NoBackup` if there is nothing to restore.

Symlinked destinations are still refused. Callers who want to follow one can pass
`std.sys.Fs.resolve(path)?`.

## Errors

```blood
pub enum ConfigError {
    InvalidConfig { field: str, reason: str }
}

pub enum FetchError {
    Network { host: str, reason: str }
    /// `retry_after` is in seconds, when the server says.
    RateLimited { retry_after: Option<u64> }
    HttpStatus { host: str, status: u64 }
}

pub enum ReleaseError {
    BadListing { reason: str }
    ReleaseMissing { version: str }
    AssetMissing { version: str }
    /// Several files fit the platform equally well. Set `Config.asset` to name one.
    AssetAmbiguous { version: str, names: Vec<str> }
    TooLarge { what: str, limit: u64 }
    BadArchive { asset: str, reason: str }
    MemberMissing { asset: str, member: str }
    /// The name is left out of the text because it may hold control characters.
    UnsafeName { name: str }
}

pub enum TrustError {
    Untrusted { asset: str, why: Distrust }
}

pub enum InstallError {
    Io { step: str, cause: std.sys.IoError }
    /// `rollback` found no previous version.
    NoBackup { path: str }
    /// The existing path is a link or has the wrong type. `directory` is the expected kind.
    WrongKind { path: str, directory: bool }
}
pub enum Distrust { Missing, Mismatch, Unsupported, Rejected { reason: str } }
```

Each error type has a hand-written `Show` that gives one readable line. It names hosts but never prints
full URLs, which can contain tokens. `AssetMissing` is used when an `Exact` release has no
matching asset.

## What changes for callers

| Today | 0.2 |
|---|---|
| `Selection`, `Strategy`, `target_version` | `Upgrade` and `prereleases` |
| `target: str`, `get_target()` | `Platform`, `Platform.host()` |
| `asset_name`, `identifier` | `AssetName.Named` |
| `github(..)`, `s3(..)` and the other source functions | `Source` variants |
| `bin_name`, `install_path`, `member`, `executable` | `name` and `Destination.File` |
| `install_tree(..)` | `Destination.Tree` through the normal pipeline |
| `stage_bundle(..)`, `StagedBundle` | `Destination.Bundle`, then `Verified.stage` and `Staged` |
| `can_replace(path)` | `can_replace(destination)` |
| `verifying_keys` | `Verifier.Zipsign` |
| `Error.SignatureMissing`, `Error.VerificationFailed` | `TrustError.Untrusted`, with a `Distrust` |
| `require_digest`, `checksum`, `sums_asset`, `verify`, `verify_archive` | A `Verifier` layer |
| `no_confirm`, `show_output`, `Error.Declined` | Removed. The caller prompts between `check` and `download` |
| `Http`, `Native("")` | `Fetch`, `Fetch.Anonymous` |
| `Status` | `Option<Installed>` |
| `parse_page`, `Page`, `safe_name`, `safe_member`, `member_path`, `Variables`, `checksum_from_sums`, `version.*`, `verify_zipsign_tar`, `ed25519ph_verify` | Private |

`restart` and `CheckInterval` stay as they are.

## Not in this version

Signed manifests, streaming downloads to disk, Windows replacement, and zstd. `Verified` hides its storage, so streaming can be added without another API break.
