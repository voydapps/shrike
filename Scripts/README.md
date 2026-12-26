# Shrike scripts

Shrike ships two ways, with no App Store and no Apple notarization:

1. **Local install** in `/Applications` on this Mac: `install-local.sh`.
2. **A downloadable DMG** for the website: `make-package.sh`.

Both sign with the **Apple Development** certificate (hardened runtime +
secure timestamp) when it is in the keychain, else **ad-hoc** with a warning,
so they also work on another Mac. The **public** DMG is always made with
`--adhoc`, because a certificate puts the developer's name into the signature. The install steps for people are in the main `README.md` and in
the text file inside the DMG (`Scripts/dmg/How to open Shrike.txt`).

Requirements: macOS 14+, Xcode 26 (Swift 6), `brew install xcodegen` (CI pins 2.45.4, see `Scripts/install-xcodegen.sh`).
No `sudo`: `/Applications` is writable by admin users.

## `install-local.sh` — build and install into /Applications

```sh
Scripts/install-local.sh              # build, sign, verify, install
Scripts/install-local.sh --no-build   # re-install the last build
Scripts/install-local.sh --keep-old   # move the replaced app to the Trash
SHRIKE_INSTALL_DIR=~/Applications Scripts/install-local.sh   # other folder
```

What it does:

1. `xcodegen generate`, then `xcodebuild archive` of the **working tree**
   (uncommitted changes included): Release, arm64 + x86_64, stripped
   (a plain `xcodebuild build` keeps the symbols and is much bigger). Build number = `git rev-list --count HEAD`.
   Xcode does not sign; the script signs once, explicitly (next step).
2. `codesign --options runtime --timestamp --entitlements
   App/Resources/Shrike.entitlements` (so no `get-task-allow`).
3. Checks, before anything in the destination is touched:
   `codesign --verify --deep --strict`, hardened runtime, certificate-based
   identity, timestamp, no `get-task-allow`, both architectures, app icon.
4. If Shrike is running **from the destination**, asks it to quit the normal
   way (an Apple event), so it can ask about unsaved work. It waits up to
   45 s (`SHRIKE_QUIT_WAIT`). If Shrike is still open, the script stops and
   changes nothing; it never kills Shrike. `--force` (CI only) sends SIGTERM,
   then SIGKILL. Other copies (Xcode builds) are left alone. The first time,
   macOS may ask to let Terminal control Shrike (Automation); if you say no,
   quit Shrike yourself and run again.
5. Copies the new app next to the old one (`.Shrike.app.new-<pid>`),
   verifies the copy, then renames it into place. If anything fails, the
   old app is put back.
6. `lsregister -f` on the installed app, and `lsregister -u` on stale Shrike
   builds (Xcode DerivedData, `.derived/`, `build/`, archives, temp dirs),
   so Finder's "Open With" does not pick an old Debug build.
   `--no-prune` skips this.

Environment: `SHRIKE_INSTALL_DIR` (default `/Applications`),
`SHRIKE_SIGN_IDENTITY` (SHA-1, name, or `adhoc`), `SHRIKE_WORK_DIR`
(default `build/local`). `SHRIKE_QUIT_MATCH_EXE` and `SHRIKE_QUIT_CMD` are
test hooks only.

## `make-package.sh` — the website DMG

```sh
Scripts/make-package.sh               # dist/Shrike-<version>.dmg + .sha256
Scripts/make-package.sh 0.2.20        # same, but first checks the version
Scripts/make-package.sh --zip         # also dist/Shrike-<version>.zip
Scripts/make-package.sh --force       # overwrite an existing DMG
Scripts/make-package.sh --adhoc       # sign ad-hoc: the PUBLIC download (no name in the signature)
```

What it does:

1. Exports the **last commit** (`git archive HEAD`) into `build/package/src`.
   Uncommitted changes are never packaged; every DMG maps to one commit.
2. Version = `MARKETING_VERSION` in `project.yml`. An optional argument
   must match it. An existing DMG of the same version is kept unless
   `--force` is given.
3. Same build + sign + checks as `install-local.sh`. Here, signing without a
   secure timestamp (offline) is an error unless `SHRIKE_ALLOW_NO_TIMESTAMP=1`.
4. DMG contents: `Shrike.app`, an `Applications` shortcut, and
   `How to open Shrike.txt` (from `Scripts/dmg/`, `@VERSION@` filled in).
   Format ULMO (LZMA, needs macOS 10.15+; Shrike needs 14).
5. `hdiutil verify`, then mounts the image hidden from Finder
   (`-nobrowse`) and runs the same checks on the app inside it, plus an
   informational `spctl --assess` (expected: `rejected`, because the app
   is not notarized). Nothing is opened.
6. Writes `dist/Shrike-<version>.dmg` and `dist/Shrike-<version>.dmg.sha256`.
   Publish the checksum next to the download link.

## Public release (GitHub Actions)

`.github/workflows/release.yml` runs on a new `vMAJOR.MINOR.PATCH` tag, or
an explicitly dispatched existing unreleased tag. The tag must match
`MARKETING_VERSION`, point to the checked-out commit, and be an ancestor of
`origin/main`. Existing published releases, drafts and partial releases are
immutable: publication stops instead of replacing or adding their assets.
Use a new version after an incomplete public release.

The `macos-26` runners require **Xcode 26.4.1** at
`/Applications/Xcode_26.4.1.app/Contents/Developer`; there is no toolchain
fallback. The jobs are:

1. `tests`: three jobs side by side, each one full SwiftPM run on the exact tag
   commit (`Scripts/release-gate.py <tag> --test-run N`). Each passing run
   hands on its log and a receipt that names the commit.
2. `gate`: runs only when all three passed. `release-gate.py <tag> --package`
   refuses unless the three receipts name this commit and tag and match their
   logs, then packages and smoke-launches.
3. `publish`: creates the release.
4. `attest`: records a build provenance attestation for `Shrike.dmg`. Check a
   download with `gh attestation verify Shrike.dmg --repo voydapps/shrike`.

Tracked inputs must be clean, untracked build/test inputs must be committed,
and `Scripts/check-identity.py` must pass. The three runs are on separate fresh
runners: they show failures of a first run more often than failures that only
appear on a second run on the same machine.

The gate uses `Scripts/make-package.sh --adhoc <version>` to archive the
exact commit, produce an optimized universal app for Apple silicon and
Intel, enforce the **20,000,000-byte** signed-app limit, and verify the
hardened ad-hoc signature and mounted disk image. The public app is **not
notarized**. Ad-hoc signing keeps the developer's real name out of the
signature. Binary checks also reject absolute builder paths. The smoke launch
opens a JPEG, a HEIC and a folder (there is no RAW sample with a clear
licence).

`Scripts/publish-release.py` verifies the source/tag, three suite logs,
archive evidence, artifact checksum and provenance before creating a new
GitHub Release as `github-actions[bot]`. It reads every release page with the
job's token so that it can also reject existing drafts; the repository's
`permissions` field is not consulted. Creation uploads assets and publishes
through separate requests; an incomplete release is not resumed or
overwritten.

The release does not deploy the website. Once the release exists, update the
site text, push, wait for CI, then start the `Pages` workflow on `main`.

## Before every push to the public repository

In the clone that is about to be pushed (commits and annotated tags made):

```sh
python3 Scripts/check-identity.py
```

It fails when any commit or tag is not by `voyd <noreply@voydapps.github.io>`,
has a Co-Authored-By line, or (after the history published before this rule)
is not in UTC. Make commits and tags with `TZ=UTC`. CI runs the same check on
every push to `main`.

Every release has three assets:

- `Shrike.dmg` — the stable download name.
- `Shrike.dmg.sha256` — the SHA-256 checksum of that disk image.
- `Shrike.provenance.json` — exact source commit, toolchain, three test-run
  log hashes, archive evidence, architectures, signature policy and app size.

The permanent download link is
`https://github.com/voydapps/shrike/releases/latest/download/Shrike.dmg`.
Workflow evidence is retained separately as `release-gate-evidence`.
CI (`ci.yml`) also builds this DMG on every push to `main`, which fails over
the size limit, and starts it on `macos-15` (Apple silicon) and
`macos-15-intel`. macOS 14 has no hosted runner any more, so nothing checks it
automatically. A runner without Metal can only show that the app starts.
Performance acceptance is a separate step.

## Shared code

`lib/common.sh` holds the steps both scripts use: pick the signing
identity, build the archive, sign, verify, and the Launch Services helpers.
Change them there so the two scripts cannot drift apart.

Dependency pinning: `Packages/ShrikeKit/Package.resolved` is committed. Xcode
keeps its own copy inside the generated (git-ignored) `Shrike.xcodeproj`;
the scripts seed it from the committed file when it is missing and compare
the two after the build.

## Other files

| File | Purpose |
|---|---|
| `dmg/How to open Shrike.txt` | First-launch steps shown inside the DMG (macOS 14 / 15 / 26). |
| `generate-test-fixtures.swift` | Writes the small image fixtures for `ShrikeCoreTests`. |
| `make-icon.sh` | Builds the AppIcon PNGs from `Resources/Icon/shrike-icon*.svg`. |
| `make-screenshots.sh` | Makes the website WebP pictures (`site/screenshots/<name>.webp`, `full/<name>.webp`) from your local sources in the git-ignored `site/screenshots/src/<name>.png`. Then update `site/screenshots/README.md` and run `bash Scripts/check-site.sh`. |
| `smoke-launch.sh` | Release smoke test (CI; local only with `SHRIKE_ALLOW_LOCAL_SMOKE=1`). Per target: alive 10 s, no crash report, a window on screen; for a photo the `firstImageFrame` signpost, for a folder a finished `folderHydrate` and a `thumbnail` request that ended (not proof it succeeded). |
| `smoke-fixtures.sh` | Makes the smoke-launch targets (JPEG, HEIC, folder) from the test fixtures. |
| `check-identity.py` | Public commits and tags: identity, no Co-Authored-By, UTC. Test: `python3 Scripts/tests/test-check-identity.py`. |
| `measure-launch.sh` | Cold launch -> first photo frame (`firstImageFrame` signpost), wall-clock from `open`: `Scripts/measure-launch.sh [--warmup N] <photo> <runs> <Shrike.app>...`; several apps alternate runs (A, B, A, B) and get min / median / max each. Scratch Release builds only: refuses a locked screen, an installed app, or a Shrike already running; stops the app with SIGTERM; never sends keys or clicks. |
| `lib/quit-shrike.sh` | Asks a running Shrike to quit (never kills it unless forced); used by `install-local.sh` and `smoke-launch.sh`. Test: `python3 Scripts/tests/test-quit-shrike.py`. |
| `swift-test-guarded.py` | Runs `swift test` for `Packages/ShrikeKit` and stops it if it hangs (no output for 120 s, or 25 min in all): samples xctest, kills the run, exits 124. Refuses to start on a locked screen (exit 3). Usage: `Scripts/swift-test-guarded.py -- <swift test args>`. |
| `generate-embedded-preview-fixture.py` | Writes the JPEG fixture with an embedded EXIF thumbnail (Pillow + piexif). |

## Troubleshooting

- **`xcodebuild archive failed`** — the script prints the `error:` lines;
  the full log is `build/local/build.log` (or `build/package/build.log`).
- **"no valid Apple Development certificate"** — the app is signed ad-hoc.
  It works, but macOS forgets folder permissions after each install.
  Fix: Xcode > Settings > Accounts > Manage Certificates > `+` > Apple
  Development. Check with `security find-identity -v -p codesigning`.
- **Plain `xcodebuild`** signs ad-hoc unless `Config/Local.xcconfig` exists
  (copy `Config/Local.xcconfig.example`; see the README).
- **"Shrike is still running"** — quit Shrike (Cmd-Q) and run again.
