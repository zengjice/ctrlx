# CtrlX release process

CtrlX releases bind each binary to an immutable source commit.

Choose the workflow that matches the task:

| Task | Entrypoint |
|---|---|
| Install a development build on this Mac or an iPhone | [Local overwrite installation](#local-overwrite-installation) |
| Build a signed App or local IPA/DMG without installing | [Local build storage](#local-build-storage) |
| Publish the macOS package to the private channel | [Publish only the macOS package](#publish-only-the-macos-package) |
| Publish the hosted Relay and macOS package together | [Combined publication](#publish-the-hosted-relay-and-macos-package-together) |
| Produce a notarized macOS release and appcast | [Formal macOS release](#formal-macos-release) |

## Formal macOS release

Start in the [persistent release worktree](#persistent-release-worktree) for
recurring releases. Use the selected checkout for all five steps.

1. Update `Config/Shared-Base.xcconfig`, version docs and `MODIFICATIONS.md`.
   Increment `CURRENT_PROJECT_VERSION` for each newly distributed build, even
   when `MARKETING_VERSION` changes; do not reset it to 1. Keep the app and
   notification extension on the same build number. iOS uses this build string
   to recognize updates during synchronization; see Apple's
   [version and build guidance](https://help.apple.com/xcode/mac/current/en.lproj/devba7f53ad4.html).
2. Run boundary checks, relevant tests and isolated native-runtime acceptance.
   Mac-only releases do not build the iOS Simulator unless explicitly requested.
3. Commit from the selected worktree and create `v<version>` at that exact commit.
4. On first use, copy `.env.example` to the selected root environment file and
   configure the signing identity, notary profile and owned download URL.
5. Run the zero-parameter `./scripts/release.sh`.

The script refuses dirty or untagged source, missing Developer ID identities or
unusable notarization credentials before building. Configure the Keychain profile
interactively with `xcrun notarytool store-credentials ctrlx-notary`; use an
App-specific password for the same Apple account/team. Keep passwords and private
keys out of environment files, command arguments and logs.

It prepares native dependencies, archives and exports `CtrlX.app`, signs nested
Mach-O files and bundles from the inside out, and checks their Developer ID team,
secure timestamp, Hardened Runtime and exact entitlements. Renderer/GPU helpers
receive JIT permission; other processes retain their scoped entitlements. The
bundled automation engine and CEF framework libraries are included in the inventory.
The original CEF SDK is never signed or modified.
The upstream automation-engine download is hash-verified before signing. Its
signature attests the pinned upstream hash in a fixed identifier; the CLI accepts
either the original pinned bytes or a strict Developer ID signature for that
identifier from its own team. Arbitrarily re-signed engines are rejected.

It submits the app and DMG separately, requires `Accepted`, staples and validates
both tickets, and requires Gatekeeper acceptance before publishing the local
package. It generates `CtrlX-<version>.dmg`, a
Sparkle appcast, SHA-256 file and JSON manifest containing the full source
commit and AGPL license. The appcast is retained for older clients that still
used Sparkle's in-process updater; current clients use the Qcloud installer
below and do not load Sparkle at runtime.

The EdDSA public key in ignored `Config/Local-macOS.xcconfig` is required for
the in-app Qcloud updater to verify the installer script. Gallager's key and
domains are never fallback values.

The in-app Qcloud updater uses the bundled Sparkle EdDSA public key
(`SUPublicEDKey`). Each published `macos/mac.sh` must have a matching
`macos/mac.sh.sig` containing the base64 detached signature of the exact script
bytes, produced with the corresponding Sparkle private key (`sign_update
mac.sh`, taking the base64 value from `sparkle:edSignature`). Missing or invalid
signatures fail closed; HTTPS alone is not the update trust root. The app does
not check the installer merely because Settings → General opened; startup, the
daily maintenance loop and the explicit **Check Again** action trigger a check.

Formal archives reuse this worktree's Mac DerivedData and package downloads.
They target arm64, matching the Apple Silicon-only CEF distribution.
The archive command sets `EAGER_LINKING=NO` so the App link waits for Swift
package objects on warm builds. Other build configurations keep their settings.
When development continues concurrently, use
`CTRLX_RELEASE_PREPARE_ONLY=1 ./scripts/release.sh` to stop after signing and preparing the ZIP. Copy the
retained state/App/ZIP and notary reports into a clean checkout of the exact
same commit, then resume there. This avoids copying compilation caches or
changing the artifact's source identity.
They keep compilation caches. Failed releases retain their staging directory and
notarization reports under `dist/qcloud-release/<version>/`; do not rebuild just
because a notarization wait timed out. Resume the whole workflow using the exact
absolute staging path printed by the failed run:
`CTRLX_RELEASE_RESUME=/path/to/worktree/.build-local/package-macos.XXXXXX ./scripts/release.sh`.
The source revision, signing team and original build stamp must still match.
It reuses the signed App/ZIP, submission IDs and existing DMG; it does not archive
or re-sign them. `scripts/notarize_macos.py` can also query/resume an individual
input using its existing `--profile` and `--report`.
An `Invalid` result retains the notary log and stops publication. Only fully
verified staged packages replace the previous local package and its sidecars.

The simulator build scripts sign both `CtrlxSimulatorHost` and the pinned
`simslim` helper with Hardened Runtime. Validate actual display, input,
accessibility and profile changes in the signed candidate before distribution.
Agent Browser archives require the Developer ID mode and verified nested code;
plain development archives remain blocked. See `docs/agent-browser.md`.

### Persistent release worktree

Run the following from the primary checkout to prepare the committed tip of
`main`. Local edits in the primary checkout stay there.

```bash
release_root="$(python3 scripts/release-worktree.py --prepare main)" && cd "$release_root"
```

The first run creates a detached `.worktrees/release` under the primary checkout.
To retain an existing clean detached release directory instead, register it
**before** the first run with `python3 scripts/release-worktree.py --adopt NAME`,
where `NAME` is its directory name under `.worktrees/`. Registration uses
`git worktree lock` with the reason `CtrlX persistent release worktree`.
Keep the directory name `release` across versions. Native prefixes, CMake and
Xcode build outputs can contain absolute paths.

Use `--path` to locate the registered checkout without switching or
`--prepare v<version>` for an existing tag. The helper prints only the path on
stdout. It refuses a busy build, a dirty checkout, another branch's worktree
or a switch that would strand a detached commit. Finish any active publication
before switching. The helper does not create commits or tags, push, build or
publish. Supply the same path to the private publisher's `--root` option.

Provision ignored signing configuration once in that checkout. Keep
`.build-local/SourcePackages`, `DerivedData`, `device-installer` and
`agent-browser` there between releases. Keep development signing in a separate
checkout. The native helpers use the selected Developer ID certificate's
fingerprint. Before running CMake the browser script checks source, toolchain,
SDK, signing inputs and signed output hashes. A match still requires fresh
signature verification. Archive, export, final signing and notarization checks
remain in effect.

Use `housekeeping` for routine cleanup, including when checked out at an older
tag whose cleaner predates this workflow. To retire this checkout deliberately,
stop builds and publication and run `git worktree unlock "$release_root"` from
the primary checkout. This unregisters the path and keeps its files.

## Publish only the macOS package

For the existing Qcloud private-distribution channel, follow the sibling
`CTRLX_QCLOUD_RELEASE_RUNBOOK.md` section 5 and use:

```bash
../publish-ctrlx-macos.py --check
../publish-ctrlx-macos.py --yes
```

For macOS-only packaging/publication, build macOS only. IPA packaging and iPhone
installation build only the iOS device target. Do not add a Simulator validation
build to either workflow; Simulator checks require an explicit request.

Prepare a tested, clean commit published as remote `main` and matching
`v<version>` tag first. A linked worktree and its local branch are supported;
the exact commit must still match both remote release refs. Select it explicitly:

```bash
python3 /path/to/publish-ctrlx-macos.py --root "$PWD" --check
python3 /path/to/publish-ctrlx-macos.py --root "$PWD" --yes
```

`CTRLX_ROOT` remains supported; without either option, the maintainer's usual
primary checkout remains the default. This path uses
`scripts/package-local-macos.sh` (Apple Development signature, not notarized).
For a formal release prepared with `scripts/release.sh`, pass `--developer-id`
to the private publisher's `--check` and `--yes` commands. It verifies all nested
code, the chosen team, both stapled tickets and Gatekeeper acceptance before
uploading or switching the installer. If the DMG is absent, this mode invokes
`scripts/release.sh`; it never falls back to a development package.
The publishing Mac uploads directly to COS using its exported `COS_SECRET_ID`
and `COS_SECRET_KEY`. Neither publication nor installer/package downloads require
SSH, SCP or the Qcloud host. Publication does not install locally or deploy the Relay.

The sibling maintainer files `publish-ctrlx-macos.py`, `ctrlx-cos.py` and
`install-ctrlx-macos.sh` must be kept together, outside this public repository.
The local installer template is rendered with the release's version, build, source
revision, build stamp and DMG SHA-256. Its stable COS entrypoint is `macos/mac.sh`;
its detached `macos/mac.sh.sig` is published beside it. DMGs and content-addressed
installer backups also live under `macos/`.
The old host's installer is a legacy entrypoint and is not updated by this flow.

`--check-cos` checks local credentials and bucket versioning without requiring
release-ready source. Keys and signed request headers are never put in arguments,
logs or reports. The sibling runbook defines the bucket and CAM permissions.
DMGs use a bounded single PUT with Content-MD5 and `x-cos-forbid-overwrite`;
bucket versioning must never have been enabled. The publisher checks this before
building and again before uploading. Packages over 5 GiB require a separately
validated multipart implementation.

Before switching the installer, the Mac anonymously streams the complete public
COS DMG through SHA-256, checks its size, and compares a bounded 64 KiB HTTP Range
response with the local artifact. `--full-download-verify` instead keeps a complete
local verification copy, removed by successful publication receipt cleanup.
The installer retains its download hash, app signature/source checks, graceful
app exit and installation rollback. Downloads and redirects require HTTPS.
The local template skips installation when the installed App matches the release's
bundle ID, version, build, build stamp and source revision and passes executable
and signature checks. This leaves the running App and its settings alone. Use
`--force` to reinstall that build. Normal output shows download progress on a
terminal and short verification/install/completion messages; `--verbose` also
shows tool output. Detailed logs are kept in `~/Library/Logs/CtrlX/Installer/`;
failures print a bounded log excerpt and its path. Pass flags to the downloaded
script with `bash -s -- --force --verbose`, or through a local `ctrlx-install`
wrapper that forwards `"$@"`. Template changes reach `macos/mac.sh` through the
next normal Mac publication; editing the local template does not update COS.
Updates preserve the installed App's Relay URL and auto-connect preference, even
when those keys are absent. Reinstalls without an App also keep saved Relay
preferences; only a first install with no Relay preferences initializes the
distribution defaults. Installer regressions live alongside the private template
in `test-ctrlx-installer.py` and must pass before publishing its signed bytes.

The public installer polls for process exit for up to 45 seconds after the Quit
request returns; the local development installer allows 45 seconds for the Quit request
and process exit together. Both cover the app's 30-second cleanup deadline and
never force-kill or replace a still-running app. The private
installer log retains the Quit command result and process-exit confirmation.
The app records Quit receipt, cleanup stages and durations, and termination
authorization in the macOS unified log (`com.jicezeng.ctrlx`, category `shutdown`),
independently of `LOG_LEVEL`.

Both installers bound the AppleScript reply wait to 45 seconds and attach the
optional `cxdl` epoch deadline to the standard Quit event. New Hosts allow only
ten seconds to begin cleanup and require the sending process to remain alive;
expired/cancelled requests cannot start a delayed shutdown after installation
has failed. Already-started cleanup retains its 30-second deadline. Ordinary
Quit and old installers remain supported. Publish the changed private template
with its detached signature alongside the Host update; editing the local
template alone does not protect the installed Host or change the COS script.

Installer promotion uses a COS lock object created with overwrite forbidden.
While holding it, the publisher rechecks the previous installer, saves an immutable
backup, replaces `mac.sh` and `mac.sh.sig`, and verifies the anonymous public
responses. Failure restores only this attempt's installer and signature under the
same lock. The stable entrypoint uses `Cache-Control: no-store`. Lock release and
initial-publication rollback need `cos:DeleteObject` only for
`macos/.publish-lock.json`, `macos/mac.sh` and `macos/mac.sh.sig`; release artifacts
are never deleted. A killed publisher may leave a lock: inspect the recorded attempt
and confirm it has stopped before manually clearing that lock; there is no automatic
expiry or lock stealing.

Logs and receipts retain the existing worktree-local `dist/qcloud-release/` path
for cleanup compatibility. First COS publication creates the new installer URL;
repeating an exact release verifies it without replacing the package or installer.

Mac/iOS local packaging and the formal release script accept any Git worktree
root. Build caches and artifacts stay in that worktree's `.build-local/` and
`dist/`; they never write into another worktree. Provision the selected
worktree's ignored local signing config before building. Local development
packaging keeps its existing uncommitted-build workflow; formal releases and
the COS publisher still require clean, exactly tagged source.

## Local overwrite installation

Use one entrypoint for both platforms rather than handwritten copy/install steps:

```bash
python3 scripts/install-local.py macos
xcrun devicectl list devices
python3 scripts/install-local.py ios --device '<CoreDevice UUID>'

# Install a completed signed App without rebuilding (no DMG/IPA required):
python3 scripts/install-local.py macos --skip-build
python3 scripts/install-local.py ios --device '<CoreDevice UUID>' --skip-build

# Repeated Debug device builds: retain compilation caches explicitly.
python3 scripts/install-local.py ios --device '<CoreDevice UUID>' --configuration Debug --keep-build-cache

# Ad Hoc: Apple Distribution, production APNs, registered devices only.
python3 scripts/install-local.py ios --device '<CoreDevice UUID>' --signing-mode ad-hoc
./scripts/package-local-ios.sh --signing-mode ad-hoc
```

The iOS signing mode defaults to `CTRLX_IOS_SIGNING_MODE` from ignored
`Config/Local.xcconfig`, or `development` when omitted. `ad-hoc` requires an
Apple Distribution identity with its private key and two unexpired Ad Hoc
profiles: one for the app and one for the notification extension, both including
the intended iPhone. Keep the existing team, bundle IDs and App/Keychain groups
when changing signing mode to preserve the App's identity. The installer updates
in place; it does not uninstall the development-signed App.

Before compilation, signing preflight matches the team, bundle IDs, distribution
mode, profile expiry, sharing capabilities and a common certificate available
locally for both profiles. It rejects App Store/enterprise profiles and disjoint
device lists. The app's `aps-environment` resolves to `production` for Ad Hoc or
`development` otherwise; both final signatures must match their prepared claims.
Ad Hoc IPAs use `CtrlX-<version>[-Debug]-AdHoc.ipa`, with independent retention
from development packages. The installer prints the recorded App's actual
signing mode and profile APNs environment, including with `--skip-build`; an
explicit conflicting `--signing-mode` fails before installation.

APNs production is a coordinated client/Relay change. After installing the Ad
Hoc App, register its token again and configure the Relay with
`APNS_ENVIRONMENT=production`, keeping `APNS_BUNDLE_ID` equal to the App bundle ID.
A token from a sandbox registration must not be reused for production. An APNs
authentication key authorized for Sandbox & Production can be retained. The
current Relay uses one global APNs environment/topic, so coordinate the cutover
with its maintainer and other development-signed clients. Changing a Keychain
service name does not change the APNs topic. These scripts do not deploy or
reconfigure the Relay. TestFlight/App Store upload remains blocked separately.

### Gravtice identity transition

Current identifiers are `com.gravtice.ctrlx` (iOS),
`com.gravtice.ctrlx.notification-service` (notification extension),
`com.gravtice.ctrlx.share` (share extension), and
`com.gravtice.ctrlx.macos` (Mac). The iOS App Group is
`group.com.gravtice.ctrlx`; all three iOS targets claim the concrete
`$(AppIdentifierPrefix)com.gravtice.ctrlx.shared` Keychain group. Register all three
iOS App IDs, enable Push Notifications on the main App, associate the App
Group with all three, and generate matching provisioning profiles. The share
extension has no push entitlement. Existing installations need a profile for the
new `.share` child ID before packaging; signing preflight requires it before
compilation and verifies it alongside the App and notification extension. The production Relay
topic must be `APNS_BUNDLE_ID=com.gravtice.ctrlx`. A team-scoped APNs key already
authorized for both environments can be reused.

Changing the iOS bundle ID creates another App installation. Retain the old App
and its data, back up its container, and import ordinary settings with
`--initial-preferences` before the new App's first launch. The new Keychain
group starts a separate identity: omit old device/pair records and pair again.
Do not uninstall the old App as part of packaging or migration.

On Mac, the new App copies `com.jicezeng.ctrlx.e2ee` items to
`com.gravtice.ctrlx.e2ee` before initializing settings or encryption, compares
every copied value, and retains the source. Identical partial copies can resume;
conflicts or denied access stop startup without generating replacement keys.
A completion marker prevents later intentional deletions from being restored
from the retained source. It then imports the old preferences domain into
`com.gravtice.ctrlx.macos`, preserving existing new-domain values and the old
domain. Isolated/E2E Apps skip production migration. App support files retain
their existing CtrlX locations; macOS permissions and login-item registration
may need user authorization for the new bundle identity.

The local Mac installer permits only this explicit old-to-new bundle transition
in addition to same-ID installs, retaining its normal rollback backup. The
private publisher/installer must target the new ID before publishing the first
renamed release; keep their pre-transition copies for old release verification.

Default behavior calls `package-local-macos.sh --app-only` /
`package-local-ios.sh --app-only`, reusing their build/sign/verify steps but skipping
the distribution App copy and DMG/IPA compression. Each successful local build
writes `CtrlX.app.build.json` beside (not inside) its signed App. Before rebuilding,
the old record is invalidated; a failed or partially signed build cannot be reused.
Installation verifies the signature and matches the bundle ID, version, source
revision and build stamp against this worktree/configuration-specific record.
`--skip-build` deliberately installs that recorded build, not the current source;
it prints its identity before installing. Builds predating the record need one
fresh build, without `--skip-build`. No automatic choice among phones is made.

iOS rejects an in-place upgrade when the signing team's application-identifier
prefix changes. To keep the old App and its data, use different app/extension
bundle IDs in ignored `Config/Local.xcconfig`; `PRODUCT_DISPLAY_NAME` can distinguish
the parallel App. Its pairing and Keychain identity are separate. For ordinary
settings, `ios --initial-preferences <plist>` imports a UserDefaults dictionary
after installation and before first launch, refusing an already installed bundle
ID. Prepare this file without the old `deviceId`, `pairedHosts` or host-pair-specific
state. A failed import prevents launch and cleanup; it never uninstalls the old App.

Mac replacement targets only `/Applications/CtrlX.app`, without sudo. The current
user needs write permission there. The installer validates a staged new App, asks
the exact installed App to quit normally and waits for its main process to exit.
Same-name test Apps do not block it. A failed quit never leads to a forced kill or
replacement. The old App is saved under this worktree's
`.build-local/mac-install-backup.<suffix>/CtrlX.app`; replacement is by rename, not
merging bundles. A failed replacement/verification restores the previous App.
Launch failure retains the new installation and rollback backup for investigation,
rather than overwriting an App that may already be running.

Mac staging copies are removed on normal/error/interrupted exits. Backups use the
same managed-artifact completion/locking mechanism described below: retain two
completed backups, preserve failed backups. SIGKILL/power loss cannot run cleanup;
any unmarked leftovers require inspection, not a blind global sweep. iOS installs
the signed device App directly with `devicectl`, then launches its bundle ID; it
does not uninstall, clear App data, or create another host-side App copy.

After a successful install/launch, the existing worktree-local pruning runs even
with `--skip-build`. Both Mac and iOS keep incremental caches by default. Use
`--save-space` to remove them explicitly; iOS also accepts `--keep-build-cache`
to select the default. Compiler-cache removal waits until install/launch succeeds;
failure keeps those caches and diagnostic backups. The nested App build defers
retention to this outer success boundary, so cleanup runs once, after installation
and launch.
Local packaging, formal release, native-browser preparation, package tests,
installation and worktree cleanup share `.build-local/operation.lock`; a
conflicting operation fails before writing or deleting. Nested script calls borrow
the same lock, while separate worktrees remain independent. Installation also locks
its destination (the Mac App or explicit iPhone UUID) across worktrees.
Raw `xcodebuild` / `swift test`, Xcode UI builds and ad hoc scripts are not covered:
stop them before cleanup, or wrap them in
`python3 scripts/local_build.py run -- <command>`. Cleanup previews remain available
during builds. Neither installation command commits,
publishes, deploys the Relay, or changes the external public installer.

## Local build storage

Keep the existing entrypoints: two platform packaging scripts, one local installer,
one cleaner. `local_build.py` and `common.sh` are internal shared helpers, not a
second build/signing implementation. To compile/sign without installing or packaging:

```bash
./scripts/package-local-macos.sh --app-only
./scripts/package-local-ios.sh --app-only
./scripts/package-local-ios.sh --app-only --configuration Debug
```

For manual cleanup, run `python3 scripts/clean-build.py <mode>`. The modes below
preview candidates by default; inspect the preview before adding `--yes`.
Stop affected builds, tests and installs before deletion. Worktree modes never
scan another worktree; `system-temp` has a separate current-user scope and lock.

| Mode | Removes | Preserves |
|---|---|---|
| `housekeeping` | Explicitly completed backups/diagnostics and verified public-download copies | Build caches and unmarked evidence |
| `retained` | Older completed verification copies and install backups | Two completed inactive copies per kind; active, failed and unmarked copies |
| `receipts` | Public-download copies with a successful receipt and matching hash | Distribution packages, reports and unmatched copies |
| `idle` | Compilation caches, indexes, redundant dependencies, older managed copies and verified downloads | Signed apps, Swift Build products, packages, shared downloads and the registered release worktree's Mac/iOS device compilation caches |
| `ios-simulator` | Compilation caches, indexes and redundant dependencies in the standard `.build-local/DerivedData/iOS-Simulator` | Mac/device caches, built apps, packages, shared downloads and other DerivedData paths |
| `deep` | Known worktree build/cache directories, including built apps and downloaded build dependencies | `dist/`, signing config, installed apps, browser profiles and `.build-local/cef-sdk/` |
| `system-temp` | Allowlisted stale macOS signing clones, legacy E2E compilation caches and old empty updater directories | Active/recent clones, two inactive clones per bundle ID, products and nonempty updater data |

### Registered external build storage

A verified local migration can retain old paths as bridges to an external APFS
volume. Its private, ignored `.build-local/storage-migration.json` binds the
worktree, mounted volume UUID, storage root and exact migrated paths. Keep this
registration local to that worktree. Unregistered links, changed targets and
links encountered inside the external target remain rejected. A missing or
changed volume fails validation rather than creating a replacement on the
internal disk.

Cleanup resolves registered bridges, including children of a selected directory.
When removing a cache whose root is a bridge, it recreates an empty external
directory so future builds continue writing there. Package replacement stages
files and recovery backups beside each physical destination, preserving rollback
when a package and its sidecars span filesystems. If rollback fails, retain every
reported recovery directory; migrated packages may have recovery files outside
`dist/`. These rules do not migrate new, unregistered output paths automatically.

### Packaging and test cleanup

Without `--app-only`, local scripts create the package and its integrity sidecars
in a temporary worktree directory, validate them, then replace the final files.
Replacement errors restore the previous package and sidecars; a rollback failure
preserves `.package-replace.*` under `dist/` and reports its location. Do not blindly
delete such recovery files after an interruption. Power loss/SIGKILL cannot run
rollback or exit traps. Formal notarized releases retain their separate `.previous`
backup workflow.

Mac and iOS packaging delete their temporary App copies on exit, including
failed builds. Installable apps in DerivedData remain available for device
installation. After successful packaging, each platform retains the just-built
package and the most recently modified other package in `dist/`; older packages
and their `.sha256`, `.manifest.json`, and `.previous` files are deleted.
Release and Debug packages are retained independently. This also applies to
formal Mac releases, but never prunes Qcloud or Inbox files.

Command-line packaging disables index generation. After success, local Mac/iOS
packaging removes that platform's old `Index.noindex` and duplicate DerivedData
`SourcePackages` directory (when the shared dependency directory exists).
Mac and iOS keep build intermediates and compilation/module caches by default.
`--save-space` removes them after successful packaging or installation;
iOS also accepts `--keep-build-cache` to explicitly retain them. Signed installable apps,
IPA/DMG files and shared downloads are kept in either case. Mac publication does
not build an iOS Simulator. Simulator validation is separate and requires
an explicit user request.
Do not run concurrent builds or installs against the same DerivedData directory.

Successful packaging also prunes **managed, completed** local verification copies
and install backups, keeping the two most recently completed directories per kind.
This retention is independent of `--save-space`: it never evicts incremental build
caches or downloaded dependencies. See the managed-artifact workflow below.

Successful packaging also removes completed historical App backups and diagnostic
directories. Completion is explicit: after the investigation or installation
verification has finished and no process uses the directory, put an empty
`.ctrlx-cleanup-ready` file in the immediate child directory of
`.build-local/app-backups/` or `.build-local/diagnostics/`. Unmarked directories
are preserved, regardless of age; build caches, signing files, recovered browser
profiles, source and other worktrees are never selected by this housekeeping.
Only mark an App backup disposable once the replacement App is verified and a
rollback package remains in `dist/`. Never mark an active diagnostic directory.
To run the same housekeeping without rebuilding:

```bash
python3 scripts/clean-build.py housekeeping        # Preview only
python3 scripts/clean-build.py housekeeping --yes  # Remove explicitly completed artifacts
```

It also uses the existing successful-publication receipt and SHA-256 checks for
public-download copies. Legacy downloads without a valid receipt are preserved;
migrate a receipt only after verifying the historical release evidence and hash.
No age-based sweep or automatic cross-worktree cache deletion is performed.

All packaging entrypoints check available disk space before building and warn
below 20 GiB. This is an advisory threshold, not a guarantee or a hard minimum;
packaging still proceeds and never deletes caches to make room before a build.
Formal releases also check their temporary build volume.

Mac, iOS device builds and package tests keep incremental caches for repeated
builds and regression runs. Prefer cleaning finished verification copies and
separate test outputs before evicting the active Mac/device build caches.
Control compilation-cache removal per invocation:

```bash
./scripts/package-local-macos.sh                        # Keep Mac caches
./scripts/package-local-ios.sh                          # Keep iOS device caches
python3 scripts/install-local.py ios --device '<CoreDevice UUID>'  # Keep caches
./scripts/package-local-ios.sh --save-space              # Explicitly trade next-build speed for space
python3 scripts/install-local.py ios --device '<CoreDevice UUID>' --save-space
```

Only after the requested workflow succeeds (verified App, package, or install/launch),
this policy removes the selected platform's `Build/Intermediates.noindex`, compilation/module caches,
explicit precompiled SDK modules and SDK stat caches. It keeps `Build/Products`
(including the signed installable App), IPA/DMG files, shared dependencies,
Chromium SDKs/runtime and logs. The next build recompiles and will be slower;
downloads need not repeat. Failed builds do not trigger this cleanup, and other
platforms/worktrees and the separate Swift package test cache are untouched.
`--save-space` does not solve insufficient space for the current build.
Formal releases remove their successful staging directory, retain Mac DerivedData
for incremental builds and remain zero-parameter.

For an explicitly requested Simulator compile check, use
`python3 scripts/local_build.py run --cleanup-ios-simulator -- <command>` and
set `-derivedDataPath .build-local/DerivedData/iOS-Simulator`. The runner holds
the operation lock through the command and its successful cache cleanup; failed
or interrupted commands keep their caches. Cleanup removes only that standard
directory's compilation caches, indexes and redundant dependencies. Built apps
remain available for later installation/testing. It does not clean a custom
DerivedData path or the full E2E suite's cache. Omit the cleanup option only for
an intentionally repeated Simulator debugging session. The full compile command
is in [AGENTS.md](AGENTS.md#ios-builds-and-signing).

Use `./scripts/unit-tests.sh` for package tests, passing test filters after `--`.
The script fixes the `swiftbuild` backend and disables indexes, so repeated runs
do not accumulate native and Swift Build outputs. Only after tests succeed, it
removes obsolete native outputs for configurations already switched to
`swiftbuild`, plus old test indexes. `--save-space` also removes Swift Build's
compilation caches, but keeps test products and downloaded dependencies. Failed
tests perform no cleanup. The E2E sidecar build uses the same backend and indexing
policy. Do not build or clean the same package cache concurrently.

### Inactive worktrees

Prefer `idle` when a worktree is no longer being built or tested:

```bash
python3 scripts/clean-build.py idle        # Preview only
python3 scripts/clean-build.py idle --yes  # Stop this worktree's builds/installs first
```

It removes package/platform compilation caches, indexes and redundant Xcode
dependency copies, including the legacy layout directly under
`.build-local/DerivedData/`, and applies the same completed-artifact/public-download
retention as packaging. Signed apps in DerivedData, Swift Build products, IPA/DMG
files, dependency downloads, Chromium SDKs and signing configuration remain.
It does not scan other worktrees or automatically decide which ones are idle.
In the [registered release worktree](#persistent-release-worktree), `idle`
preserves the macOS and iOS device compilation caches. Explicit `deep` or
`--save-space` cleanup still removes the corresponding caches.

### macOS user temporary caches

This explicit mode handles the current macOS user's temporary caches across
worktrees. Packaging, `idle` and `housekeeping` never invoke it:

```bash
python3 scripts/clean-build.py system-temp        # Preview only
python3 scripts/clean-build.py system-temp --yes  # Apply after stopping E2E builds/tests
```

It locates `/private/var/folders/.../T` through `getconf DARWIN_USER_TEMP_DIR`;
the inherited `TMPDIR` may instead point into a live updater's staging directory.
Only these three kinds of data are eligible:

- Sibling `X/<bundle-id>.code_sign_clone/code_sign_clone.<six characters>`
  directories for `com.gravtice.ctrlx.macos` (also the legacy
  `com.jicezeng.ctrlx.macos`), `com.ctrlx.embedded-acceptance`,
  `com.ctrlx.extensions-acceptance`, and `com.ctrlx.experimental.browser-probe`.
  A copy must contain exactly one `.app.bundle` with a matching
  `CFBundleIdentifier`. Keep all active copies and the two most recently modified
  inactive copies per bundle ID. Delete an older inactive copy only if its
  directory modification time is more than 24 hours old; recent inactive copies
  count toward the retained two.
- Legacy `T/ctrlx-e2e-derived-data` compilation/module/SDK caches and indexes.
  The directory and selected cache trees must be older than 24 hours, including
  nested cache files. Keep `Build/Products`, `SourcePackages` and logs.
- Empty `T/ctrlx-app-update-<UUID>` directories older than 24 hours, after checking
  open files, process commands and other current-user processes' inherited
  `TMPDIR` values. Full environment contents are not logged. Deletion uses
  `rmdir`, so a new payload arriving after inspection is preserved. Nonempty
  updater directories may hold running builds, logs or verification evidence;
  they require a separate audit after their consumers stop and are never
  recursively deleted by this mode. Test directories and unknown suffixes stay.

The in-app updater keeps its private download path shell-local rather than
exporting it to the new App. Its detached launcher removes only the empty outer
directory after the signed installer's cleanup finishes. The App repairs legacy
updater `TMPDIR` inheritance before services start, but cannot rewrite the
environment of an already running tmux server, shell or Agent. Let those tasks
finish normally; do not kill sessions or delete their temporary directories to
reclaim space. Existing nonempty updater trees are not installation garbage by
name alone.

E2E builds default to worktree-local `.build-local/DerivedData/E2E`, whose
compilation caches are covered by `idle`. `REPORT_DERIVED_DATA` takes precedence
over `SANDBOX_DERIVED_DATA`, then the default. After moving to the new default,
build once without `--skip-build` before reusing its artifacts.

Cleanup checks process arguments and open files, including mapped binaries and
working directories. A process/open-file inspection failure aborts cleanup;
unreadable or unrecognized bundle identities are kept. Applying it takes a
per-user lock and rechecks candidates before deletion. Symlinked targets and paths
owned by another user are rejected. The lock serializes this cleanup mode only;
it does not prevent Xcode or macOS from creating or using caches. Stop E2E builds
and tests first, and do not use `sudo`.

Excluded: other bundle IDs, `cx-upstream-*` evidence, updater staging, simulators,
SDKs, `/tmp`, `/var/tmp` and other apps' caches. `du` can overstate reclaimed space
for APFS clones; compare actual free space before and after cleanup.

### Verification copies and local install backups

Use `use-artifact` for disposable copies in this worktree's `.build-local/`:

```bash
python3 scripts/clean-build.py use-artifact --path "$PROBE_BUILD" -- \
  python3 -u CtrlxPackage/AgentBrowser/tests/upstream_probe.py \
  "$PROBE_BUILD/CtrlX.app" "$PROBE_BUILD/agent-browser" "$PROBE_BUILD/identity"
```

The browser preparation script prints this wrapped command. It holds an exclusive
use lock throughout the command and records completion only on exit code zero.
Reusing a copy must use the wrapper again: it invalidates the old success before
running. A failure, interruption, or missing/malformed completion record preserves
the entire directory for investigation. Keep logs/state that must survive retention
outside the disposable copy. The command must stop its test app and other consumers
before returning; do not wrap a detached launch or an ongoing simulator environment.

Supported direct children of `.build-local/` are deliberately narrow:

- Verification copies: `upstream-browser-proof.<suffix>`.
- Local installation backups, grouped together: `mac-install-backup.<suffix>`,
  `macOS-install-backup.<suffix>`, and `mac-install.<suffix>`.

`install-local.py macos` automatically uses this lifecycle for its rollback backup;
do not wrap it a second time or create another manual backup. Custom authorized
install/verify commands can still use the wrapper, returning success only after
the new installation is verified. A failed install retains its rollback copy.
The cleanup wrapper alone does not install anything or change the public installer.
The wrapper prunes older completed copies after success; Mac/iOS packaging and
`idle` perform the same pruning. Each kind retains two completed, inactive copies;
active and failed directories are extra, never a reason to evict the last known-good
backups. Cleanup holds the use locks through deletion, skips directories referenced
by running process commands, and skips artifact pruning if process inspection fails.

Preview/apply only this policy without clearing build caches:

```bash
python3 scripts/clean-build.py retained
python3 scripts/clean-build.py retained --yes
```

The preview also lists matching legacy directories with no completion record.
Do not bulk mark those as successful: audit them individually before adopting or
removing them. This worktree retention never follows symlinks or reaches another
worktree, `/tmp`, global Xcode caches, simulator devices/profiles, or arbitrary
acceptance/evidence folders.
Those need their owning workflow's explicit shutdown and cleanup, not a directory-name
guess. Prefer keeping incremental caches while actively developing, then run `idle`
from that worktree after its builds and installs stop.

### Public download copies

Packaging also removes `dist/qcloud-release/<version>/public-CtrlX-<version>.dmg`
copies whose latest publication report records success and whose SHA-256 still
matches. The maintainer's Mac publisher performs the same cleanup immediately
after saving a successful report and releasing its lock. Reports, hashes, logs,
installer backups and actual distribution packages remain; failed, active,
unreported or mismatched downloads are preserved for investigation.
To preview cleanup of these verified copies without building:

```bash
python3 scripts/clean-build.py receipts
```

### Deep cleanup

Use `deep` only when removing built apps and downloaded build dependencies is
intended; prefer `idle` to retain them:

```bash
python3 scripts/clean-build.py deep        # Preview only
python3 scripts/clean-build.py deep --yes  # Delete worktree-local build caches
```

Stop builds, packaging and device installs in that worktree first. Deep cleanup
also removes built installable apps and legacy `package-ios`/`package-macos`
copies, but preserves `dist/`, signing configuration, installed apps and browser
profiles. It does not touch other worktrees, Xcode's global caches or simulators.
The next build recompiles and may need to download dependencies/SDKs again.

Keep a playback-verified H.264/AAC CEF binary SDK under `.build-local/cef-sdk/`
and point `CTRLX_CEF_SDK_ROOT` in ignored `Config/Local-macOS.xcconfig` (or the
release environment) at that SDK directory. Formal releases (`scripts/release.sh`,
including cached Developer ID browser reuse and `--resume` paths) and default
local builds fail closed via `scripts/cef_sdk_policy.py` if `CTRLX_CEF_SDK_ROOT`
is unset or its framework does not match the playback-verified allowlist; local
non-release builds may opt into a degraded codec-less SDK only with
`CTRLX_CEF_ALLOW_MINIMAL_CODECS=1`. Both `idle` and `deep` preserve
`.build-local/cef-sdk/`. Keep a backup and the full Chromium source/build tree
on external storage; do not commit the SDK to Git.

Mac-only packaging does not require a local Docker engine or OrbStack. A change
confined to Apple-only dependencies, such as the SwiftTerm revision, does not
make Linux lock generation a prerequisite for this path. Refresh and validate
the Linux lock before a later Relay build if its manifest hash is stale.

## Publish the hosted Relay and macOS package together

Production Relay and installer hosting run on Qcloud. Their host-specific
automation, topology, and credentials stay outside this public repository. On a
configured maintainer Mac, use the sibling runbook and script:

```bash
../deploy-ctrlx-qcloud.sh --preflight-only
../deploy-ctrlx-qcloud.sh --yes
```

The script requires a clean, pushed `main` commit and a new version. It builds
and smoke-tests the `linux/amd64` Relay locally, snapshots production state,
deploys the Relay, packages the Mac app, uploads and verifies the DMG before
switching the installer, then performs a real upgrade test. Qcloud is the only
writable production Relay; do not publish through the retired home-Mac path.

If these external files are unavailable, stop and obtain the maintainer release
environment instead of reconstructing production commands from this document.

TestFlight/App Store upload is intentionally blocked by `scripts/testflight.sh`
until an AGPL/Apple terms review or copyright-holder exception is documented.
Local signed-device builds remain available through
`scripts/package-local-ios.sh`.

Mac App Store distribution has been cancelled. macOS continues through the
existing independent Host/Viewer distribution and Developer ID release process.

For local iOS Store preparation, run `bash scripts/prepare-app-store-ios.sh`.
It creates a new unsigned Release device archive, verifies the App and both
extensions' privacy manifests and bundled policy, and records the source revision
and uncommitted state. This archive cannot be installed or submitted as-is.
It does not export, upload, install, or relax the license gate. Store signing,
production APNs, metadata, review environment and device acceptance remain separate
release requirements; see [the implementation record](docs/app-store-implementation-plan.md).

For a local Store export of that archive, install matching App Store Connect
profiles for the App and both extensions, with a shared Apple Distribution
identity and the required App Group, Keychain and push capabilities. Then run:

```bash
python3 scripts/ios_store.py export --archive <worktree-local.xcarchive> --preflight-only
python3 scripts/ios_store.py export --archive <worktree-local.xcarchive> \
  --output .build-local/DerivedData/iOS-AppStore/Exports/<new-directory>
```

This uses the ignored `Config/Local.xcconfig` team and entitlement settings. It
checks the archive's source fingerprint and App hash, signs a copy, and exports
with manual profiles and `destination=export`. It verifies the exported bundles,
profiles, production APNs and privacy resources. It never installs a Store IPA,
changes developer-account settings, uploads or submits. Local export is available
while license review is pending; `scripts/testflight.sh` remains blocked. The
Store result stays separate from Development / Ad Hoc device packages.

Store copy lives in `docs/app-store/metadata/`.
These files are drafts until applied to the actual
App Store Connect record and checked against the final build. The license
review packet is `docs/app-store/LICENSE_REVIEW.md`.

`scripts/package-local-ios.sh` also verifies those privacy resources before
signing Development or Ad Hoc packages. Both preparation paths remove only the
reviewed swift-crypto 4.5.1 resource's empty required-reason API key, as required
by Apple TN3181; they reject changed SDK declarations rather than rewriting
dependency sources. The shared policy is at
`CtrlxPackage/Sources/CtrlxCommon/Resources/PrivacyPolicy.json`; rebuild both
clients and the standalone website page when changing it. The public policy URL
is `https://ctrlx.zengjice.com:7001/docs/privacy`. Policy-only publication is a
separate maintainer operation and does not authorize a Relay or Mac release.
