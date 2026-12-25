# self_update for Blood

Lets a Blood program find, verify and install its own updates. It can replace

- a single executable on macOS or Linux, or
- a whole macOS app bundle, checked and then exchanged in one step.

Releases can come from GitHub, GitLab, Gitea, Gitee, an S3 bucket or a JSON manifest. Archives
can be required to carry a publisher signature. Every call blocks until it finishes, so run
updates in a background task if your program has a UI.

HTTP and TLS come from Blood's own packages, so no external HTTP program is needed. Built with
Blood 0.0.23. The release discovery and single-file installation started as a port of the Rust
crate [self_update 1.4.0](https://docs.rs/self_update/1.4.0/self_update/).

**Blood's TLS and cryptography are pre-alpha and unaudited, and so is the signature check here.
Do not rely on them alone. For a macOS app, also check the new bundle with `codesign`.**

## Add it to a project

```blood
Dep {
    name: "self_update"
    source: .Git {
        url: "https://github.com/milesegan/blood-self-update.git"
        rev: "<commit>"
        path: "self_update"
    }
    caps: [.Clock, .Env, .Fs, .Net, .Process, .Random, .Scheduler, .Stdio]
    allow_ffi: true
}
Dep { name: "http", source: .Blood, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
```

`rev` is a full commit hash. `restart` calls `execve`, which is why `allow_ffi` is needed. Copy
the `grants` from [workspace.blood](workspace.blood) into your own workspace, then run
`blood pkg lock`. The package itself starts no other programs.

## Replace an executable

```blood
namespace demo

pub fn main() fails { self_update.Error, std.sys.IoError } {
    provide {
        std.sys.Host, http.DnsLookup, http.ClientFetch(http.ClientFetchConfig.default()),
        self_update.Native("")
    } {
        let config = self_update.Config {
            source: self_update.github("owner", "project"),
            selection: self_update.Selection {
                current_version: "1.0.0",
                target: self_update.get_target()?
            },
            bin_name: "demo",
            install_path: "/opt/demo/bin/demo",
            require_digest: true
        }
        let status = self_update.update(config)?
        std.sys.Stdio.write_out("Version ${status.version}\n")?
    }
}
```

Supply the actual running version and a trusted absolute destination in an existing directory.
`get_target` uses the host CPU and assumes GNU on Linux, so set `target` yourself for cross
builds or musl. By default the user must confirm. For services set `no_confirm: true` and
`show_output: false`.

The update takes effect at the next launch. `restart(path, args)` replaces the running process
through POSIX exec, keeps the environment and prepends the program name. To limit how often you
check, `CheckInterval` keeps a timestamp in a file you choose: call `should_check` before
checking and `record_check` after a successful check.

## Replace a macOS app

Replacing only the executable inside an app breaks its code signature, so replace the bundle:

```blood
namespace demo.bundle

/// Installs `release` over the app that `executable` runs from. False when it can't.
pub fn install(config: self_update.Config, release: self_update.Release, executable: str) -> bool
    needs { self_update.Http, std.sys.Fs, std.sys.Process } fails { self_update.Error, std.sys.IoError } {
    let .Some(app) = self_update.enclosing_app(executable) else { return false }
    if !self_update.can_replace(app) { return false }
    let asset = self_update.selected_asset(release, config.selection)?
    let data = self_update.verified_download(config, release, asset)?
    let staged = self_update.stage_bundle(app, asset.name, data, "Demo.app", config.max_unpacked_size)?
    if !signed_by_us(staged.path()) {
        self_update.StagedBundle.discard(move staged)
        fail self_update.Error.VerificationFailed
    }
    self_update.StagedBundle.commit(move staged)?
    true
}

fn signed_by_us(app: str) -> bool needs { std.sys.Process } {
    let team = "anchor apple generic and certificate leaf[subject.OU] = \"TEAMID\""
    let command = std.sys.Command {
        program: "/usr/bin/codesign"
        args: ["--verify", "--deep", "--strict", "-R=$team", app.clone()]
        cwd: "", stdout: .Null, stderr: .Null, timeout_ns: 120_000_000_000
    }
    let result = std.sys.Process.run_status(command) catch { std.sys.IoError { .. } => return false }
    result.status == .Code(0)
}
```

- The archive must be a `.tar.gz` or `.tgz`. `"Demo.app"` is the bundle's path inside it.
- `enclosing_app` finds the bundle around an executable. `can_replace` tells whether the folder
  holding it is writable, which is false on a read-only disk image.
- `stage_bundle` unpacks beside the installed app and refuses links, so it can't install a
  bundle whose frameworks contain symlinks.
- `commit` exchanges the two bundles in one step and removes the old one. If it fails, for
  example because another user owns the app, the installed app stays as it was.
- To restart, start the new bundle with `/usr/bin/open -n` and exit. `restart` needs the
  executable's path, which can change between versions.

## Find releases

- Use `github(owner, repo)`, `gitlab(project)`, `gitea(server, owner, repo)`,
  `gitee(owner, repo)`, `s3(bucket_url, key_prefix)` or `manifest(url)`.
  Server and bucket roots omit the trailing slash. S3 uses ListObjectsV2 and keys
  like `dist/demo-v1.2.3-aarch64-apple-darwin.zip`. Manifest schema 1 uses
  `{"schema":1,"releases":[{"version":"1.2.3","assets":[{"name":"demo-linux","url":"demo-linux"}]}]}`.
  Forge URLs can be overridden with a full release list endpoint. Set `tag_prefix`
  for monorepos. Listings use Link metadata with a page-size fallback or S3 continuation
  tokens, with a 32-page default cap and a 16 MiB limit per page.
- `list_releases` returns source order. `check` returns an optional release without
  downloading it. `choose_latest_release` accepts custom releases. The default prefers
  the newest compatible version, then falls back to the newest upgrade. Use
  `.Latest` to ignore compatibility, `include_prereleases: false` for stable releases,
  or `target_version` to force a listed version, including a downgrade.
- Set `asset_name` for an exact match. Automatic matching skips common checksum and
  signature suffixes and tries the target substring, then architecture and OS. An optional
  `identifier` must match and is also the final fallback on its own. Inspect
  `selected_asset` before deployment, especially for mixed-platform releases.

## Connect

- Provide one `http.ClientFetch` around the update sequence as shown above to
  reuse parsed trust roots across requests. `Native` adapts the provided
  `http.Client` to the updater's `Http` service.
- Use `Native("")` for anonymous HTTPS requests. The client connects directly
  over public IPv4 using HTTP/1.1 and TLS 1.3. It follows up to eight HTTPS
  redirects with a shared five-minute budget. It does not read proxy settings
  or custom CA file settings from an external HTTP program. Use a custom `Http`
  layer if you require a proxy, private IPs or a different trust policy.
- For private releases use `Native("https://api.github.com")` and set
  `SELF_UPDATE_TOKEN`. The origin match is exact, including port, with no trailing
  slash. Cross-origin redirects drop authorization. Treat endpoints and metadata
  as trusted input.

## Verify downloads

- `verified_download` checks any supplied asset digest. Set `require_digest` to reject missing
  metadata, `checksum` to pin a trusted `sha256:hex` or `sha512:hex`, `sums_asset` for a
  matching sums file, or `verify_archive` for your own check of the downloaded bytes. `update`
  also calls `verify` with the extracted bytes.
- Without these settings an asset with no digest is accepted. A checksum from the same server
  can't prove who published a file. A signature can.
- Set `verifying_keys` to require a publisher signature from
  [zipsign](https://github.com/Kijewski/zipsign) on a `.tar.gz` asset. `verifying_key` decodes a
  base64 key. `verify_zipsign_tar` runs the same check on bytes you already have.
- The signature covers the archive's filename but not the release that lists it. Assets whose
  name lacks the exact release version are therefore refused, which stops an old signed archive
  from passing as a new release. Keep the platform in the name too.

## Unpack and install

- Downloads are held in memory, with defaults of 128 MiB downloaded and 512 MiB unpacked.
  `stage_bundle` unpacks to disk in pieces. Everything else unpacks in memory.
- `update` and `extract` read plain files, gzip, XZ, TAR, TGZ, TXZ and ZIP. Set `member` to an
  exact archive path such as `{{ bin }}-{{ version }}-{{ target }}/{{ bin }}`. Plain payloads
  ignore this path.
- `install_file` replaces a single file with an atomic rename.
- `install_tree` replaces a dedicated directory with the regular files you list. It exchanges
  the **whole tree**, so existing files you don't list disappear.
- Replacing an existing directory needs a filesystem that can exchange two directories. Use
  only trusted destinations and parents, and try releases in a disposable directory first.

## Not included

Windows self-replacement, code signing, zipsign for `.zip`, symlinks in archives, progress
reporting and signed AWS requests. Of the Rust crate's API, the Cargo macros and async client
are also left out.

## Work on it

```sh
blood pkg fetch
blood check
blood test
blood lint
blood run demo.main
```

The tests are offline. `demo.main` lists a public project's GitHub releases without installing
anything. The library is in `self_update/`. [AGENTS.md](AGENTS.md) describes the layout and the
rules that keep updates safe.

MIT. Upstream attribution is retained in LICENSE.
