# self_update for Blood

A synchronous Blood port of [self_update 1.4.0](https://docs.rs/self_update/1.4.0/self_update/).
It discovers releases, compares SemVer versions, verifies an artifact and replaces a
POSIX executable. Built with Blood 0.0.23. The default transport requires curl 8.4+
on PATH. All parsing, version decisions, checksums, decompression and file operations
run in Blood. No Rust runtime or Cargo dependency.

## Try it

```sh
blood pkg fetch
blood test
blood run demo.main
```

The example lists public GitHub releases without installing anything. Tests are offline.
The library lives in `self_update/`. To use it from a sibling workspace member, add
`Dep { name: "self_update", source: .Path { path: "../self_update" } }`
and run `blood pkg lock`. Include both packages in the workspace.

```blood
namespace demo

pub fn main() fails { self_update.Error, std.sys.IoError } {
    provide { std.sys.Host, self_update.Curl("") } {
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

Supply the actual running version and a trusted absolute destination in an existing
directory. Select an explicit target for cross builds or musl. The helper uses the
host CPU and assumes GNU on Linux. By default the user must confirm. For services set
`no_confirm: true` and `show_output: false`. An update affects the next launch.
`restart(path, args)` invokes POSIX exec with inherited environment and prepends
the program name. `CheckInterval` uses a caller-chosen timestamp file. Call
`should_check` before checking and `record_check` after a successful check.

## Selection and verification

- Use `github(owner, repo)`, `gitlab(project)`, `gitea(server, owner, repo)`,
  `gitee(owner, repo)`, `s3(bucket_url, key_prefix)` or `manifest(url)`.
  Server and bucket roots omit the trailing slash. S3 uses ListObjectsV2 and keys
  like `dist/demo-v1.2.3-aarch64-apple-darwin.zip`. Manifest schema 1 uses
  `{"schema":1,"releases":[{"version":"1.2.3","assets":[{"name":"demo-linux","url":"demo-linux"}]}]}`.
  Forge URLs can be overridden with a full release list endpoint. Set `tag_prefix`
  for monorepos. Listings use Link metadata with a page-size fallback or S3 continuation tokens, with a 32-page
  default cap and a 16 MiB limit per page.
- `list_releases` returns source order. `check` returns an optional release without
  downloading it. `choose_latest_release` accepts custom releases. The default prefers
  the newest compatible version, then falls back to the newest upgrade. Use
  `.Latest` to ignore compatibility, `include_prereleases: false` for stable releases,
  or `target_version` to force a listed version, including a downgrade.
- Set `asset_name` for an exact match. Automatic matching skips common checksum and signature suffixes and tries the target substring, then architecture and OS. An optional
  `identifier` must match and is also the final fallback on its own. Inspect
  `selected_asset` before deployment, especially for mixed-platform releases.
- The default transport only accepts HTTPS. It honors curl's proxy and CA environment. Each request uses a temporary private curl config, removed on return, to keep signed links out of process arguments.
  For private releases use `Curl("https://api.github.com")` and set
  `SELF_UPDATE_TOKEN` for that exact origin. A custom `Http` layer can supply other
  credentials or a different client. Treat endpoints and metadata as trusted input.
- `verified_download` checks any supplied asset digest. Set `require_digest` to
  reject missing metadata, `checksum` to pin a trusted `sha256:hex` or `sha512:hex`,
  `sums_asset` for a matching sums file, `verify_archive` for downloaded bytes, or `verify` for extracted bytes.
  Without these settings an asset with no digest is accepted. A checksum from the same
  server cannot authenticate a publisher. Blood's pre-alpha crypto is unaudited.
- Downloads and extraction use memory, with defaults of 128 MiB downloaded and
  512 MiB unpacked. Plain files, gzip, XZ, TAR, TGZ, TXZ and ZIP are supported.
  Set `member` to an exact archive path such as
  `{{ bin }}-{{ version }}-{{ target }}/{{ bin }}`. Plain payloads ignore this path.
  Use `install_file` for a single atomic rename. For a dedicated bundle directory,
  `install_tree` stages explicit, distinct regular-file mappings and exchanges the **whole tree**.
  Any existing unmapped files disappear. Existing trees need atomic directory exchange
  support. Use only trusted destinations and parents.

## Port boundaries

This uses Blood records, services and typed failures. It does not reproduce Cargo macros,
Rust async/client feature flags, progress bars, AWS signing, built-in zipsign,
arbitrary symlink restoration, Windows self-replacement or platform code signing.
Supply custom transport or verification where needed. A bundle needs explicit mappings.
Test releases and backups in a disposable directory before deploying.

MIT. Upstream attribution is retained in LICENSE.
