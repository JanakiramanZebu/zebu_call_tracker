# In-app updates

Zebu Echo is not on Play (READ_CALL_LOG keeps it off), so new APKs are hosted
on the company server and the app updates itself from there: it checks, offers
the update, downloads the APK through the authenticated API, verifies its
SHA-256 and hands it to the **Android package installer**. The employee always
confirms the install in the system dialog. Nothing is ever installed silently.

The server side (upload, review, publish, rollback, rollout) is described in
the server repo: `docs/APP_UPDATES.md` and `docs/ADMIN_PANEL.md` §19.

## How it works

| Piece | Where |
|---|---|
| Wire model + pure decisions (optional / mandatory, throttle, URL resolution) | `lib/features/app_update/domain/app_update_info.dart` |
| Check, events, download (resume, retry, SHA-256) | `lib/features/app_update/data/app_update_repository.dart` |
| State machine (Riverpod) | `lib/features/app_update/data/app_update_controller.dart` |
| UI: gate, optional dialog, progress, mandatory screen | `lib/features/app_update/presentation/` |
| Dart side of the platform channel | `lib/core/platform/app_update_bridge.dart` |
| Platform channel `in.mynt.zebu_call_tracker/app_update` | `android/.../update/AppUpdateChannel.kt` (registered in `MainActivity`) |
| `APP_UPDATE` push: notification + "check now" flag | `android/.../update/AppUpdatePush.kt`, branch in `push/CallTrackMessagingService.kt` |
| Install permission, FileProvider | `AndroidManifest.xml`, `res/xml/app_update_paths.xml` |
| Tests | `test/unit/app_update_test.dart` |

### When it checks

`AppGate` wraps the signed-in home shell in `AppUpdateGate`, so a check only
ever runs with a session. It calls `GET /app-updates/check` with the package
name, `versionCode` (`AppVersion.buildNumber`) and `versionName`:

- at startup (once the shell is mounted),
- on every resume, at most every 30 minutes,
- on the next start or resume after an `APP_UPDATE` push, ignoring the 30
  minutes (the push sets a flag natively; the app reads and clears it over
  the channel),
- on every resume while a mandatory update is on screen.

The check also tells the server which version is installed. After an update
installs, the next check reports the new versionCode and the server records it
as installed. That is the install verification; the app sends nothing extra.

`404 APP_NOT_FOUND` (app not registered on the server yet) and `429` are
silent "no update". Any other failure of the check is logged in debug builds
and otherwise ignored.

### What it shows

- **Optional** (`update_available`, not forced): a dialog with the version, the
  download size, the release notes and **Later / Update**. Shown once per
  version per app run. "Later" hides that versionCode for 24 hours
  (SharedPreferences `app_update.snooze_*`).
- **Mandatory** (`force_update`, or installed versionCode below
  `minimum_supported_version_code`): the home shell is replaced by a full-screen
  "Update required" screen. Back does nothing and there is no close button.
  Anything pushed on top (Settings, a call) is popped. Call capture and upload
  keep running natively underneath.

An answer whose versionCode is not newer than the installed build, or that has
no `download_url`, is treated as "no update".

### Download

`download_url` is a host-relative path (`/api/v1/...`). It is resolved against
the API origin, not appended to the base URL. If the API is served under a path
prefix that the server left off, the prefix is put back.

The APK streams through the app's one `ApiClient` (`getStream`, same Bearer
token and 401 refresh as every other request) to
`<cache>/app_update/<package>-<versionCode>.apk.part`:

- a partial file is resumed with `Range: bytes=N-` (206); a 200 restarts it and
  a 416 deletes it and starts over;
- up to 3 attempts with 2 s / 4 s backoff for network or 5xx errors;
- `404 APP_RELEASE_NOT_AVAILABLE`: the release was withdrawn. The app checks
  again at once (there may be another release, or none);
- `410`: the file is missing on the server. Shown as an error, with retry;
- the finished file's SHA-256 is compared with the check's `sha256` (fallback:
  the `X-Checksum-SHA256` header). On a mismatch the file is deleted and
  `checksum_failed` is reported. Only a verified file is renamed to `.apk`;
- other versions' files in that folder are deleted before each download. A
  verified `.apk` already there is re-hashed and reused without downloading.

### Install

1. If Android 8+ does not yet allow this app to install apps
   (`canRequestPackageInstalls`), the screen explains it and **Open settings**
   opens "Install unknown apps" for Zebu Echo. On return, the install continues
   by itself. Some Android 8–10 builds restart the app when that switch is
   flipped. The verified APK is still in the cache, so **Update** then goes
   straight to the installer.
2. `install_started` is reported, then the APK goes to the system installer
   through a `content://` URI from `AppUpdateFileProvider` (authority
   `<applicationId>.appupdate.fileprovider`, limited to `cache/app_update/`).
3. A successful install replaces the process. If the app resumes still on the
   old version, `install_failed` (`not_installed`) is reported and the screen
   offers **Install again**. The mandatory screen stays until the new version
   is running.

### Events

`POST /app-updates/events` is fire-and-forget and never blocks the UI:
`prompt_shown`, `prompt_dismissed`, `download_completed`, `download_failed`,
`checksum_failed`, `install_started`, `install_failed`.

## Release checklist

1. Bump the build number in `pubspec.yaml`: `version: 1.0.5+6` → `1.0.6+7`.
   **Every release needs a higher versionCode** (the `+N`). The server refuses a
   versionCode it has seen before, and Android refuses to "update" to a lower
   or equal one.
2. Same package name (`in.mynt.zebu_call_tracker`) and the **same release
   keystore** (`android/key.properties`). The server pins the signing
   certificate on the first upload and refuses any other. Android also
   refuses an update signed with a different key. Never upload a debug-signed
   build.
3. Build the release APK with the production config:
   - `scripts/shorebird.sh release` (preferred: the APK can still receive
     Shorebird patches), or
   - `flutter build apk --release --dart-define-from-file=env/production.json`
     (JDK 17, see CLAUDE.md). An APK built this way gets no Shorebird patches.
4. Admin console → **App updates** → choose the app → upload
   `build/app/outputs/flutter-apk/app-release.apk`.
5. Check what the server read (package, versionName/versionCode, certificate),
   write the release notes, choose optional or **mandatory** (or set a minimum
   supported versionCode).
6. **Publish** with "Notify devices now". Phones get the `APP_UPDATE` push.
   Phones that miss it see the update at their next startup or resume check.
7. Watch the rollout panel for downloads, installed versions and events.

## One-time manual install

The updater needs native pieces: the `REQUEST_INSTALL_PACKAGES` permission,
the FileProvider, the method channel and the push branch. **Shorebird cannot
deliver native changes**, only Dart. Phones running a build from before the
updater therefore cannot update themselves. Install the first
updater-capable APK on each of them **once, by hand**: download it from its
release row in the console, or push it through your MDM or internal channel,
and install it over the existing app. Use the same keystore so app data and the
pairing survive. From then on every update arrives in-app.

The console's installations table shows the phones still waiting: they report
an `app_version` at heartbeat but have never called the update check.

## Shorebird interplay

- **Shorebird patch** = Dart-only, over the air, applied on the second launch
  after download, and only to the exact release (versionName + versionCode)
  it was made for. Use it for small Dart fixes.
- **In-app update** = a whole new APK with a new versionCode. Needed for any
  Kotlin, manifest, plugin or Flutter-engine change, and for anything that
  must reach rarely-opened phones fast (the push plus the mandatory screen).
- After a phone installs a new APK, patches made for the old release no longer
  apply to it. Patch the new release instead (`scripts/shorebird.sh patch`
  targets the release in `pubspec.yaml`).
- Build in-app releases with `scripts/shorebird.sh release` so they stay
  patchable. A plain `flutter build apk` release installs fine but can never be
  patched.
- Shorebird never changes the versionCode, so a patch never triggers an
  in-app update prompt, and an in-app update never conflicts with a pending
  patch: the installed APK replaces the old release and its patches.
