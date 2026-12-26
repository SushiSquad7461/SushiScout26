# Operations

## New game

Follow [NEW_GAME.md](NEW_GAME.md). It needs no release.

## Release all apps

1. Set the new version in `frontend/pubspec.yaml`, and merge it into `master`.
2. Open **Actions**, select **release**, and select **Run workflow**.
3. Enter the tag, for example `v1.0.1`. It must match the version.
4. Open the run, select **Review deployments**, and approve `approval`. You can
   do this as soon as the run starts, also from a phone. Approve only a run that
   you started or understand.
5. Wait for the run to end. It deploys the web app, and drafts the release.
6. Examine the draft release, and publish it.

The run needs one approval. If a test or a build fails, no job signs or deploys.

The web app goes live before you publish the draft release. A pre-release tag, for
example `v1.3.0-rc.1`, does not change the live web app.

A newer run of **release** or **deploy-web** cancels an older run of both. Do not
start one while a release runs.

For a local build on Windows:

```bat
set SENTRY_DSN=<the DSN from your Sentry project>
scripts\flutter\build_android.bat
scripts\flutter\build_windows.bat
```

Without `SENTRY_DSN`, the app sends no crash reports.

The `debug-build` workflow makes test builds, and GitHub deletes them after
7 days. They use the live Firebase project, so use a test team. Do not give them
to scouts.

## Signing keys

The `release` environment holds the secrets. It accepts only `master`. The approval
is in the `approval` environment, and each job that signs needs it.

Keep a backup of the keystore and its passwords in a password manager. GitHub
does not show a secret again. If you lose the Android key, each person must
remove the app before they install a new version. Reports that did not upload
are lost.

To upload the Android key again, restore the keystore and `key.properties` into
one folder. Then run:

```bash
scripts/release/set_signing_secrets.sh path/to/key.properties
```

A new Android key needs these steps:

1. Put its SHA-256 fingerprint in `release.yml` and in the script.
2. Add its SHA-1 and SHA-256 fingerprints to the Android app in Firebase.
3. Download `google-services.json` again.

The Windows key is a self-signed certificate with the name "Sushi Squad 7461".
Its secrets are `WINDOWS_CERTIFICATE_BASE64` (the PFX file) and
`WINDOWS_CERTIFICATE_PASSWORD`. For a new certificate, put its SHA-256
fingerprint in `release.yml`.

The workflow also uses the secret `SENTRY_AUTH_TOKEN` and the repository
variable `SENTRY_DSN`.

## Deploy the web app only

A release deploys the web app too. A push to `master` does not update the live app.

1. Open **Actions**, select **deploy-web**, and select **Run workflow** on
   `master`.
2. Open the run, and examine the commit.
3. Select **Review deployments**, and approve `approval`.

A newer run cancels an older run that waits for approval.

To deploy from your computer, run `flutter analyze` and `flutter test` first.
Then run `firebase deploy --only hosting`.

### One-time setup

The workflow uses Workload Identity Federation, so it needs no Google key. Do
these steps once, after the workflows are on `master`:

1. In Google Cloud Shell, clone this repository.
2. Run `bash scripts/deploy/setup_web_deploy.sh google` in Cloud Shell.
3. Run `bash scripts/deploy/setup_web_deploy.sh github` on your computer. It
   creates the `approval` environment with its reviewer. It then removes the
   reviewer from `release` and `web`, and enables the workflow. If the Sentry auth
   token is missing, it asks for it.

If the `approval` environment is missing, GitHub creates it with no reviewer. The
`approve` job then fails, and no job signs or deploys.

## Deploy the backend

```bash
firebase deploy --only functions
firebase deploy --only firestore:rules
firebase deploy --only firestore:indexes
```

The functions need these secrets in Firebase: `GOOGLE_SHEETS_CREDENTIALS`,
`TBA_API_KEY`, `FTC_API_USERNAME`, and `FTC_API_KEY`. One missing secret stops
the whole deploy.

## Crash reports

The Sentry organization is `sushi-squad-7461`.

| Project | Source | Where to set the DSN |
| --- | --- | --- |
| `sushiscout` | The app | `SENTRY_DSN` in your shell at build time |
| `sushiscout-functions` | Cloud Functions | `functions/.env.sushiscout26-a8f5d` |

To find a DSN, open the project settings, and select **Client Keys (DSN)**.

For readable web stack traces, set `SENTRY_AUTH_TOKEN` in your shell before you
build. Do not commit the token. `build_web.sh`, `build_windows.bat`, and
`build_android.bat` upload the debug files. The other build scripts do not.

A report contains no server error text and no scouting data. Read server errors
in the Firebase logs.

## App versions

An app older than 1.0.0 cannot join or create a team, or upload a report.

All apps with the same major number must work together. So raise the minimum sync
version only for a new major version. Do these steps between events:

1. Increase `syncVersion`, and release the app on every platform.
2. Ask the scouts to open the app with a connection, and to upload all reports.
3. Set `minSyncVersion` in the `config/app` document to the new number.

The server refuses a report that an old app saved offline, and the scout loses
it. An older app shows an "Update SushiScout" screen.

## Web app limits

- **No background sync on iOS.** Queued reports upload only while the app is
  open in the foreground.
- **No offline shell.** The app can open offline only for about 5 minutes after
  it last loaded. A fix needs a hand-written service worker, and Flutter's
  bootstrap code removes such workers.
- **Safari deletes site data after 7 days without use.** This includes reports
  that did not upload.
- **Traffic cost is small.** A cold load is 3.6 MB. The first 360 MB per day are
  free, and more costs $0.15 per GB.
