# SushiScout

[![test](https://github.com/SushiSquad7461/SushiScout26/actions/workflows/test.yml/badge.svg)](https://github.com/SushiSquad7461/SushiScout26/actions/workflows/test.yml)

SushiScout is a scouting app for FRC and FTC robotics competitions. It is built by [SushiSquad 7461](https://github.com/SushiSquad7461). Scouts use the app to record match data on a phone, a tablet, or a computer, even offline. The app syncs the data to Firestore and to Google Sheets for analysis.

## Features

- **Android, Windows, and web.** Scouts use the Android app, the Windows app, or the web app. An iPhone user installs the web app on the home screen. See [Supported platforms](#supported-platforms).
- **Offline-first.** The app works fully without internet access. It syncs when the connection returns.
- **FRC and FTC support.** The app shows a different scouting form for each program.
- **Team isolation.** The server enforces this rule: a team's events and matches stay private to that team. Two teams can scout the same competition at the same time and not see each other's data.
- **Sheets export.** Each team can connect its own Google Sheet. Match data flows one way, from Firestore to that sheet, for analysis. Each event has a colored tab with its reports, and a stats tab that ranks the teams.

## Supported platforms

| Platform | Status |
|----------|--------|
| Android | Released |
| Web | Released. An iPhone or iPad uses this version from the home screen. |
| Windows | Released. See [Install the Windows app](#install-the-windows-app). |
| macOS | Not tested and not released |
| iOS (native app) | Does not work. The app has no URL scheme for Google sign-in. |
| Linux | Does not work. The app has no Firebase configuration for Linux, so it stops when it starts. |

The repository contains a project folder for each platform, because Flutter
creates them. A folder does not mean that the platform works.

### Install the Windows app

1. Install the [Microsoft Visual C++ Redistributable (x64)](https://aka.ms/vs/17/release/vc_redist.x64.exe).
   The app does not start without it. Many computers have it already.
2. Download `sushiscout-windows-x64.zip` from the latest release, and unzip it.
3. Run `frontend.exe`.

Sushi Squad 7461 signs the app with its own certificate. Windows does not know
this certificate, so it can show "Windows protected your PC".
If you downloaded the file from the releases page of this repository, select
**More info**, and then **Run anyway**. If Smart App Control blocks the app,
use the web app.

The Windows app has no Google sign-in, and it cannot create an account. Before
you use it for the first time:

1. Sign in with Google on Android or the web. This creates your account.
2. In the Windows app, enter the same email, and select **Forgot Password?**.
3. Set a password with the link in the email.
4. Sign in with your email and the new password.

## Architecture

```
┌─────────────────────────────────────────────────┐
│                  Flutter App                     │
│  ┌───────────┐  ┌────────────┐  ┌────────────┐  │
│  │ Scouting  │  │  Dashboard │  │    Auth     │  │
│  │   Forms   │  │  & Stats   │  │  & Teams   │  │
│  └─────┬─────┘  └─────┬──────┘  └─────┬──────┘  │
│        │              │               │          │
│  ┌─────┴──────────────┴───────────────┴──────┐   │
│  │           Firestore Repository            │   │
│  │  (single store; Firestore's own on-disk   │   │
│  │   persistence provides offline support)   │   │
│  └──────────────────────┬───────────────────┘    │
└─────────────────────────┼─────────────────────────┘
                           │
                    ┌──────┴────────────────────────┐
                    │     Firebase Cloud Functions   │
                    │     ┌────────┐ ┌────────┐      │
                    │     │ Sheets │ │  Team  │      │
                    │     │ Export │ │ Member │      │
                    │     └────────┘ └────────┘      │
                    └───────────────────────────────┘
   The membership callables are the only code that can change who is in a
   team, who its admins are, and who owns it. Each callable sets a custom
   auth claim, and Firestore rules enforce that claim.
```

## Quick Start

### Prerequisites

Install these tools before you set up the project:

- [Flutter SDK](https://docs.flutter.dev/get-started/install), version 3.10 or later
- [Python 3.11](https://www.python.org/downloads/), for Cloud Functions. Use exactly version 3.11. This must match the `python311` runtime in `firebase.json`. The Firebase CLI looks for `functions/venv/bin/python3.11` and fails to deploy if that path is missing.
- [Firebase CLI](https://firebase.google.com/docs/cli)
- [Node.js](https://nodejs.org/), for the Firestore rules test suite only

### Setup

```bash
git clone https://github.com/SushiSquad7461/SushiScout26.git
cd SushiScout26

# Install Flutter dependencies and generate code
cd frontend
flutter pub get
dart run build_runner build --delete-conflicting-outputs

# Run the app
flutter run -d windows    # or chrome, or the id of an Android device
```

> **Note on the web build:** use `flutter run -d chrome`. Or build a release
> bundle with `flutter build web --release` and serve `build/web`.
> Do not use `flutter run -d web-server`. In debug mode this command loads
> every module without an error, but the app never starts. You see a blank
> page with no error message.

### Cloud Functions (optional, for deployment)

```bash
cd functions
python3.11 -m venv venv        # must be 3.11 (see Prerequisites)
source venv/bin/activate       # Windows: venv\Scripts\activate
pip install -r requirements.txt
python -m pytest tests/ -v     # Verify tests pass
```

### Debug builds

The GitHub Action `.github/workflows/debug-build.yml` builds debug versions for
Android, Windows, and the web. It runs for each pull request and each push to
`master` that changes `frontend/`. It needs no approval, and it publishes
nothing.

To get an app, open the run in **Actions** and download `android-debug` or
`windows-debug`. GitHub deletes them after 7 days. These builds have limits:

- They are for tests only. Do not give them to scouts.
- They use the live Firebase project. Use a test team.
- Each Android build has a new debug key. Android does not install it over a
  release or over an older debug build. Google Sign-In does not accept this key.
- The Windows build needs a computer with Visual Studio, because it uses the
  debug version of the C++ libraries.

### Release builds for Android and Windows

GitHub Actions builds the releases, so your computer does not need the signing
key:

1. Set the new version in `frontend/pubspec.yaml`, and merge it into `master`.
2. Open **Actions**, select **release**, and select **Run workflow**.
3. Enter the tag, for example `v1.0.1`. It must match the version.
4. Approve the `sign` and `sign-windows` jobs when GitHub asks you.
5. Open the draft release, examine it, and publish it.

Approve the job only if you started the run, or you know why it runs.

#### The signing key

The key is a secret of the `release` environment. That environment accepts only
`master`, and it waits for an approval. To upload the key again, restore the
keystore and its `key.properties` from your backup into one folder. Then run:

```bash
scripts/release/set_signing_secrets.sh path/to/key.properties
```

A new key needs three more steps:

1. Put its SHA-256 fingerprint in `release.yml` and in the script.
2. Add its SHA-1 and SHA-256 fingerprints to the Android app in Firebase.
3. Download `google-services.json` again.

The Windows app has a different key: a self-signed certificate with the name
"Sushi Squad 7461". Its secrets are `WINDOWS_CERTIFICATE_BASE64` (the PFX file)
and `WINDOWS_CERTIFICATE_PASSWORD`. For a new certificate, put its SHA-256
fingerprint in `release.yml`.

The workflow also uses the secret `SENTRY_AUTH_TOKEN` of that environment, and
the repository variable `SENTRY_DSN`.

GitHub does not show a secret again. Keep a backup of the keystore and its
passwords in a password manager. If you lose the key, each person must remove
the app before they install a new version. Reports that did not upload are
lost.

#### Local builds

To build on a Windows computer, run the script for your platform. `SENTRY_DSN` tells
the app where to send crash reports. The script prints a warning if you do
not set it, because the app then sends no crash reports.

```bat
set SENTRY_DSN=<the DSN from your Sentry project>
scripts\flutter\build_android.bat
scripts\flutter\build_windows.bat
```

### Crash reports (Sentry)

The team's Sentry organization is `sushi-squad-7461`. It has two projects:

| Project | Source | Where the DSN is |
| --- | --- | --- |
| `sushiscout` | The app | `SENTRY_DSN` in your shell at build time |
| `sushiscout-functions` | Cloud Functions | `functions/.env.sushiscout26-a8f5d` |

To find the DSN of the app, open the settings of the `sushiscout` project.
Then select **Client Keys (DSN)**.

A release build of the web app has minified code. To get readable stack traces:

1. Create an auth token in the settings of the Sentry organization.
2. Set `SENTRY_AUTH_TOKEN` in your shell. Do not commit the token.
3. Build or deploy as usual. `build_web.sh`, `build_windows.bat`, and
   `build_android.bat` upload the debug files. The other build scripts do not.

A report contains no error text from the server and no scouting data. Read the
full text of a server error in the Firebase logs.

### Tests that need the Firestore emulator

The emulator needs JDK 21 or later. Run these commands from the repo root.

This suite checks the security rules in `firestore.rules`:

```bash
cd test/firestore-rules && npm ci && cd ../..
firebase emulators:exec --only firestore \
  "cd test/firestore-rules && ./node_modules/.bin/jest --runInBand"
```

These tests make membership changes and Sheets exports at the same moment.
Without the emulator, pytest skips them.

```bash
firebase emulators:exec --only firestore --project demo-sushiscout \
  "cd functions && ./venv/bin/python -m pytest tests/test_membership_emulator.py tests/test_sheet_lease_emulator.py"
```

On Windows, use `.\node_modules\.bin\jest` and
`.\venv\Scripts\python` in these commands.

## Web app and iOS install without the App Store

Firebase Hosting serves the Flutter web build. An iPhone user can install
SushiScout from Safari as a home-screen app: tap **Share**, then **Add to
Home Screen**. This install method needs no Apple Developer account and no
TestFlight.

**Live app:** https://sushiscout26-a8f5d.web.app

### Deploying

A push to `master` does not update the live app. The GitHub Action
`.github/workflows/deploy-web.yml` builds and deploys the web app only when you
start it:

1. Open **Actions**, select **deploy-web**, and select **Run workflow** on
   `master`.
2. Open the run, and examine the commit that it deploys.
3. Select **Review deployments**, and approve `web`.

A newer run cancels an older run that waits for approval.

You can also deploy from your computer. Run `flutter analyze` and `flutter test`
first. Then run this command:

```bash
firebase deploy --only hosting
```

The `hosting.predeploy` setting in `firebase.json` runs
`flutter build web --release` for you. This step prevents a stale
`build/web` directory from reaching production.

### One-time CI setup

The workflow uses no key. With Workload Identity Federation, Google gives a
short-lived token to this workflow only. The token can change Hosting only. Do
these steps once, after the workflow is on `master`:

1. In Google Cloud Shell, clone this repository. Then run
   `bash scripts/deploy/setup_web_deploy.sh google`.
2. On your computer, run `bash scripts/deploy/setup_web_deploy.sh github`. It
   asks for a Sentry auth token. Then it enables the workflow.

Do not enable the workflow before step 2. GitHub would create the `web`
environment with no approval.

The workflow also uses the repository variable `SENTRY_DSN`.

### iOS PWA limits

Read this section before you tell scouts to rely on the web build at a
competition.

- **iOS has no background sync.** Queued writes flush to the server only
  while the app stays open and in the foreground. Watch the connection
  indicator clear before you close the app.
- **A cold load transfers 3.6 MB.** This is `main.dart.js` (1.27 MB) plus
  `canvaskit.wasm` (2.12 MB) plus fonts and other assets, all compressed. A
  repeat load inside the cache window costs nothing. The project uses the
  Blaze billing plan, so the first 360 MB per day of Hosting traffic is
  free; traffic above that costs $0.15 per GB. A typical competition day
  (15 scouts, 20 loads each) uses about 390 MB. That costs under one cent.
  Cost is not a risk here.
- **The app has no offline shell.** Flutter 3.41 ships a service worker
  that only unregisters itself. The build has no `--pwa-strategy` flag to
  change this behavior, so nothing precaches the app. The server sends the
  shell with `max-age=300`. This means a scout whose wifi drops can reopen
  the app for about five minutes, then can no longer reopen it. Firestore
  still holds the scout's data offline during this time — this limit is
  only about whether the app itself can *start*. A correct fix needs a
  hand-written service worker. Flutter's bootstrap code actively removes
  any such worker (it registers its own stub over any existing
  registration), so this is not a simple change.
- **Safari deletes site data after 7 days without an app open.** Firestore
  stores its offline cache in IndexedDB, and iOS clears that data for
  sites the user has not visited in a week. A scout with unsynced matches
  queued could in principle lose that data. In practice this is not a
  concern, because scouts open the app far more often than once a week
  during a season. But keep this limit in mind: do not treat the local
  cache as durable storage. Anything that must survive syncs to Firestore.

## How It Works

### Scouting Flow

1. The scout opens the app and selects an event.
2. The scout enters the match number and the team number by hand.
3. The scout fills in the form. The app selects the FRC or FTC form
   automatically, based on the event type.
4. The app writes the data to Firestore. This write completes instantly,
   even offline, because Firestore queues the write on disk and sends it
   when the connection returns.
5. A Cloud Function exports the match, one way, to the team's Google Sheet
   for analysis.

### Team System

- A scout signs in with Google (on Android or the web) or with email and
  password (on Windows).
- A scout can create a team or join one with an 8-character invite code.
- The app scopes all data to the scout's team. Other teams cannot see
  these matches, even when they scout the same competition.
- Team membership is **server-authoritative**. A Cloud Function validates
  each join request and mints a signed auth claim. Firestore rules trust
  only that claim. A client cannot grant itself membership.
- Each person in a team has one of these roles:

  | | Member | Admin | Owner |
  |---|---|---|---|
  | Scout, and see the team's data | Yes | Yes | Yes |
  | Change the invite code, connect the Google Sheet | | Yes | Yes |
  | Remove a member | | Yes | Yes |
  | Remove an admin | | | Yes |
  | Make a person an admin, or a regular member again | | | Yes |
  | Transfer the team to another person | | | Yes |
  | Delete the team | | | Yes |

- The person who creates a team is its owner. A team has exactly one owner.
- When a person is removed, the invite code changes too.
- Each member can leave a team in the settings. The owner transfers the team
  first.
- The owner can delete the team. This deletes all its reports. Rows that are
  already in the Google Sheet stay there.

### App versions

Only a compatible version of the app can sync. Version 1.0.0 is not
compatible with earlier versions.

- An earlier version cannot join a team, create a team, or upload a report.
- If a later release is not compatible with 1.0.0, the older app shows an
  "Update SushiScout" screen.

When you deploy version 1.0.0 for the first time, use this order. Do it when
no person is scouting:

1. Deploy the functions.
2. Deploy the web app, and publish the Android and Windows apps.
3. Ask each scout to open the app with a connection, and to wait until all
   reports upload.
4. Deploy the Firestore rules.

A report that an earlier version saved offline does not have the new fields.
After step 4, the server refuses it, even if the scout installed version 1.0.0.
The app shows no warning if the scout closed it after the save.

If you deploy the rules first, the server refuses every report from the web
app until you deploy the new web app. The scout sees "Match Saved!" first. The
web app then shows a warning, but it loses the report when the scout closes the
app. The Android and Windows apps up to version 1.0.0-rc.2 show no warning.

### Offline Support

Firestore is the app's only data store, on every platform.

- **Firestore's on-disk persistence** (`persistenceEnabled`, with an
  unlimited cache size) queues writes durably when the network is
  unreachable. It sends the writes when the connection returns. The app
  keeps no separate local database and no separate sync queue.
- **Connection status comes from Firestore's own snapshot metadata**
  (`isFromCache` and `hasPendingWrites`), not from the device's network
  state. A captive portal can report "connected" while it blocks all
  traffic. The app trusts what Firestore actually observed instead of
  what the device reports.

## Tech Stack

| Layer | Technology |
|-------|-----------|
| Frontend | Flutter, Riverpod |
| Auth | Firebase Auth, Google Sign-In |
| Database | Cloud Firestore, with on-disk offline persistence |
| Backend | Python 3.11 Firebase Cloud Functions |
| Sync | Google Sheets API |
| Platforms | Android, Windows, and web |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup steps, commit rules, and
the development workflow.

## License

SushiSquad 7461 maintains this project for FIRST Robotics Competition
scouting.
