This is a Blood workspace: the `self_update` library, and `examples` with a read-only demo and the README's examples.
Other repositories depend on the library by Git commit, with `path: "self_update"`.

Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, and `blood guide list` for all topics.
Run `blood check`, `blood test` and `blood lint` after edits. All three should be clean.

## Layout of `self_update/`

- `lib.blood`: `Asset`, `Release` and `Listing`. `error.blood`: `Error` and `Distrust`. `config.blood`: `Config` and its parts.
- `sources.blood`: forge, S3 and manifest listings. `network.blood`: the `Fetch` service, its layers and paging.
- `choose.blood`: choosing a release, `Plan` and `check`. `matching.blood`: choosing its asset.
- `verifier.blood`: the `Verifier` service and its layers.
- `update.blood`: `Verified`, `Installed` and the `update` flow.
- `archive.blood`: checksums and reading archive members in memory. `bundle.blood`: unpacking a macOS app to disk.
- `stage.blood`: staging, `commit`, the kept previous version and `rollback`.
- `zipsign.blood`: publisher signatures. `ed25519ph.blood`: the verify-only signature arithmetic.
- `install.blood`: `restart` and `CheckInterval`.
- `*_tests.blood` and `tests.blood`: tests.

## Rules that keep updates safe

- Treat release metadata, archive paths and signature blocks as hostile. Check names with `safe_name` or `safe_member` before they reach the filesystem.
- Verify before unpacking, and never write to the installed program. Stage beside it, then rename or exchange.
- Any failure must leave the installed version working and nothing staged behind. Only `Plan.download` may make a `Verified`.
- A signature covers an archive's bytes and filename, not the release that lists it. Keep the check that the name carries the release version.
- Give every refusal a test. Keep the RFC 8032 vector and the archive signed by the real `zipsign` tool passing when you touch the signature code.

## Tests

- Tests must stay offline: provide a fake `Http` layer.
- Tests that touch files use `std.r#test.TempDir` and never a real install.

When the public API, the required `caps` or the FFI setting changes, update README.md too. Its examples are copies of `examples/update.blood` and `examples/bundle.blood`, so change both together.
