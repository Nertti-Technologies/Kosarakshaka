# Kośarakṣaka

A transparent, conservative disk-cleanup utility for developers on macOS 27.
It finds large **regenerable** files (build output, package caches, developer
tool caches, large re-downloadable files) and reclaims space only after you
review the exact paths. It then tells you what changed, measured rather than
estimated.

The main window is a terrain map of your disk:

- **Rivers** are folders of many files. A river's width follows its size.
- **Lakes** are single large files, above a size you choose.
- **Dammed reservoirs** are protected data.
- **The sea** is used space. The **tidal flats** it exposes as the level drops are your free space.

Cleaning dries the selected rivers and lakes and lets the tide out. Every fact
on the map is also in the list beside it.

## Prerequisites

- macOS 27, Xcode 27 (Swift 6.4), and the full Xcode app. Not just the Command Line Tools.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (MIT; development only, never shipped): `brew install xcodegen`.
- `git` (part of the Xcode tools).

## Quick start

```sh
make sandbox      # build and launch against a fresh sandbox home with sample data
make run          # build and launch against your real home folder
make test         # licence gate + unit/integration tests + UI journeys
```

`make` passes `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`, so
your `xcode-select` setting does not matter. `make project` regenerates
`Kosarakshaka.xcodeproj` from `project.yml`. Do not edit the project file by hand.

**Sandbox mode** (debug builds only) runs against a fake home folder under
`.build/sandbox`. Every acceptance scenario is in it:

- a symlink into `~/Documents` inside a cache;
- a folder macOS will not let you read;
- Docker scripted as not running;
- large single files;
- a git repository with dirty, unpushed, merged and detached worktrees;
- seeded history, including an archived scan, an expired review and a failed background check.

Sandbox caches are sparse files: they show realistic sizes but use almost no disk.

## Environment variables

There are no secrets and nothing needs to be configured to run the app. See
`.env.example`:

- `DEVELOPER_DIR` is used by the build.
- `KOSA_SANDBOX_ROOT` points the monitor helper at a sandbox (debug builds only).

## Data, migrations and seed data

- **Where data lives.** The database is `~/Library/Application Support/Kosarakshaka/kosa.db` (SQLite, the copy that ships with macOS). Its folder is mode 0700 and the file is mode 0600.
- **Migrations** are numbered SQL files with a matching rollback: `Sources/KosaCore/Resources/Migrations/NNNN_name.up.sql` and `.down.sql`. Pending migrations are applied automatically at launch, each in its own transaction.
- **A backup is taken before every schema change.** It goes to `Backups/` next to the database, made with `VACUUM INTO`.
- **Rolling back:** quit the app and copy the newest `Backups/kosa-…-pre-migrate.db` over `kosa.db`. `Migrator.rollback` runs the `.down.sql` files; it is exercised by the tests.
- **Seed data** is the sandbox (`make sandbox`). The real app starts empty.

## Tests

`make test` runs:

1. **The licence gate** (`scripts/license-gate.sh`).
2. **42 unit and integration tests** (Swift Testing, `Tests/KosaCoreTests`), covering:
   - the three acceptance scenarios, run against a real sandbox home, real git and a real temporary database;
   - path canonicalisation and escape detection;
   - the worktree decision rule;
   - the cleanup state machine: plan fingerprint, expiry, idempotency, stop, crash recovery;
   - database invariants: CHECK constraints, append-only triggers, the one-active-scan index, frozen rules;
   - every adapter's success, timeout, retry and rejection paths, including no shell interpretation and a scrubbed environment;
   - the monitor: slot deduplication, quiet hours across midnight, notification hysteresis, backoff to failure;
   - optimise toggles and exclusions;
   - CSV formula neutralisation and time zones.
3. **UI journeys** (XCUITest, `Tests/UITests`), one per journey plus a compact-window run. Each launches the debug app against its own fresh sandbox.

The first UI test run may ask you to allow Xcode to control the app (System Settings › Privacy & Security › Accessibility).

## Integration setup on a real Mac

- **Full Disk Access.** On macOS 27.0.1, none of the locations Kośarakṣaka scans needs it (checked 2026-10-12). If a location ever does, the app says how many and offers a button that opens the right Settings pane; until then, that location is listed as not scanned, never as empty.
- **Simulator tools.** When the Mac's developer tools are set to the Command Line Tools, which have no `simctl`, Kośarakṣaka runs the simulator commands with the newest installed Xcode instead and says so in Diagnostics. It never changes the Mac's `xcode-select` setting.
- **Package-manager tools.** brew, npm, yarn, pnpm, pip3, go, pod and docker are found on a fixed path (`/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, …). When a tool is installed, its own cleanup command is used; otherwise the cache folder is removed directly.
- **The background monitor** is *Kośarakṣaka Monitor*, a small menu-bar app inside Kośarakṣaka (`Contents/Library/LoginItems`). Turning monitoring on registers it as a login item with `SMAppService`; macOS may ask you to approve it under *System Settings › General › Login Items*, and asks once whether it may show notifications. Its menu-bar icon shows free space; the menu shows the alert threshold, the last check and the alert state, with **Check Free Space Now** (reads free space only, never scans), **Pause Alerts for a Day** and **Open Kośarakṣaka**. Turning monitoring off removes it. Low-space alerts come from *Kośarakṣaka Monitor*.

## Distribution (direct download)

`make release` builds the Release configuration, then:

1. Signs the app, `KosaCore.framework`, the *Kośarakṣaka Monitor* login item and the `kosa` tool with **Developer ID Application: SURESH SUBRAMANIAN (8MPY5FTFAK)**, using the hardened runtime and a secure timestamp.
2. Verifies the signatures (`codesign --verify --deep --strict`).
3. Notarises and staples it if a notarytool keychain profile exists, trying `kosarakshaka-notary` and then `xedni-notary`. The profile belongs to your team, so one profile serves all your apps. The stapled app is zipped to `dist/Kosarakshaka-<version>.zip`.
4. Packages the stapled app as a disk image, `dist/Kosarakshaka-<version>.dmg`: a window holding the app and an Applications shortcut to drag it onto. The image is signed with the same Developer ID, notarised and stapled, so it opens without a warning, even offline. `make dmg` rebuilds only the image from the last notarised release (`scripts/dmg.sh`). It uses macOS's own `hdiutil`; nothing third-party is added.

Finished downloads live in `dist/`, which git ignores and `make clean` keeps. Build intermediates, including the signed app and the archive, stay in `.build/release/`. Without a notary profile, nothing is written to `dist/`.

To create the profile once, run the command below. It asks for an app-specific password from account.apple.com (your normal Apple ID password is not accepted), and nothing is stored in this repository.

```sh
xcrun notarytool store-credentials xedni-notary --apple-id <your Apple ID> --team-id 8MPY5FTFAK
```

The app is **not** sandboxed. It must read other tools' caches and run git, brew, launchctl and tmutil, so it cannot be distributed through the Mac App Store.

## Command-line view (read-only)

The app bundle includes `kosa`, which reports what the app has measured, as plain text or JSON. It never scans, cleans or removes anything, and it opens the database read-only.

```sh
# Once, to put it on your PATH (a link you make yourself):
ln -s /Applications/Kosarakshaka.app/Contents/Helpers/kosa /usr/local/bin/kosa

kosa status --json        # free space now and the last scan
kosa targets --json       # what the last scan found (--tier safe|review|protected)
kosa report <run-id> --json
kosa coverage --json      # locations the last scan could not fully read
```

| Exit code | Meaning |
|---|---|
| 0 | Done |
| 64 | Usage error |
| 65 | Nothing to report: no scan yet, or no such run |
| 74 | The database could not be read |

Each target's `id` is its rule and its path, so the ids stay the same from one scan to the next.

## Security decisions

- **Explicit allowlist.** Only the locations listed in `Sources/KosaCore/Domain/Rules.swift` (versioned) are scanned. Anything unknown is protected or ignored. Model weights, toolchains, Docker's disk and personal folders are never removed.
- **Canonical paths.** Every target is a canonical path, checked component by component against its allowed root. Symlinks are never followed. A link that escapes its root is shown as rejected, and neither the link nor its destination is touched.
- **Re-check before acting.** Every path is checked again immediately before it is touched.
- **The confirmation boundary.** You see the exact paths and commands, then press Confirm. If the cleanup includes anything marked for review, or removes a git worktree, macOS also asks for your password or Touch ID; items marked safe are regenerable, so they do not. Only the plan you reviewed can run: its fingerprint is checked again before execution.
- **Commands are allowlisted.** They run with arguments passed directly (never through a shell), in a scrubbed environment, with timeouts.
- **Worktree removal needs proof.** Git must report the worktree clean and fully merged into your integration branch. You type the branch name, git is re-checked immediately before removal, and removal uses `git worktree remove` without `--force`. **Branches are never deleted.**
- **The database enforces the rules.** Protected items cannot be selected (CHECK constraint). Only one scan or cleanup can run at a time (unique indexes). Recorded outcomes and the audit history cannot be changed (triggers).
- **Logs.** Logs use the unified log (`log stream --predicate 'subsystem == "app.kosarakshaka"'`), carry correlation IDs, and show home paths as `~`.
- **No network.** The app collects no personal data and makes no network requests.

## Third-party software

Kośarakṣaka bundles **no third-party packages**: it uses Apple frameworks and
the system SQLite. `THIRD_PARTY_NOTICES.md` is generated by
`scripts/notices.sh`, ships inside the app (*Settings › Diagnostics ›
Third-party licences*), and is checked by `make check`. The licence gate
(`license-policy.json`) fails the build if a Swift package or vendored code
appears without approval.

The app icon is our own artwork. `scripts/icon/render.swift` draws the terrain
with a Metal shader written for this project, `scripts/icon/letter.swift`
draws the K as plain geometry (no font, so no font licence applies), and `scripts/icon/make-icon.sh` builds
`Sources/App/Resources/AppIcon.icon` (the Icon Composer format) from it. No
images, fonts or icon sets from anyone else are used.

## Retention and deletion

- Archived scans lose their item lists after 90 days.
- Cleanup runs, per-item outcomes and the audit history are kept.
- To delete everything, quit the app and remove `~/Library/Application Support/Kosarakshaka`.
- The app creates no other files, except `.metadata_never_index` markers in folders you exclude from Spotlight. Including the folder again removes the marker.

## Known limitations

- **Notarisation needs a one-time step on a new Mac.** Release builds are Developer ID–signed. Notarisation needs a stored notarytool profile (see Distribution). Debug builds are ad-hoc signed.
- **Login items are not listed.** Login items registered through macOS's Background Task Management need administrator rights to read. Only launch agents and daemons are listed.
- **Full Disk Access is checked per location, not asked directly.** macOS has no API that reports the grant, and on macOS 27 the privacy database cannot be read even when it is granted. So the app opens (never reads) each location it scans, once, and asks for Full Disk Access only when macOS refuses one of them. When nothing it scans is protected, Diagnostics says so rather than claiming the grant. Other apps' containers are left to the scan, because opening them can raise a separate macOS prompt. It checks again whenever the app becomes active, and every two seconds while Diagnostics is open.
- **Real tools are not exercised by the automated tests.** The tests run each adapter's process handling for real, but drive brew, docker, tmutil and launchctl through sandbox fakes.
- **Some sources are combined on the map.** The map shows up to 15 rivers and 6 lakes. Smaller sources in the same area are combined into one stream, and every item is still in the list.
- **No in-app rollback.** Migrations roll back by restoring the automatic backup; there is no in-app rollback command.
