# SushiScout

[SushiSquad 7461](https://github.com/SushiSquad7461) built this scouting app
for FRC and FTC. It works offline, and it can export match data to your team's
Google Sheet.

## How to use

### Get the app

| Device | How |
| --- | --- |
| Android | Install `app-release.apk` from the [latest release](https://github.com/SushiSquad7461/SushiScout/releases/latest). |
| iPhone or iPad | Open [the web app](https://sushiscout26-a8f5d.web.app) in Safari. Tap **Share**, then **Add to Home Screen**. |
| Any browser | Open [the web app](https://sushiscout26-a8f5d.web.app). |
| Windows | See the steps below. |

For Windows:

1. Install the [Visual C++ Redistributable (x64)](https://aka.ms/vs/17/release/vc_redist.x64.exe).
2. Download `sushiscout-windows-x64.zip` from the
   [latest release](https://github.com/SushiSquad7461/SushiScout/releases/latest),
   and unzip it.
3. Run `frontend.exe`.
4. If Windows shows "Windows protected your PC", select **More info**, then
   **Run anyway**. If Smart App Control blocks the app, use the web app.

### Sign in and join a team

1. Sign in with Google.
2. Enter your team's 8-character invite code. To start a new team, enter your
   team number on the **Create Team** tab.

The Windows app has no Google sign-in. First, sign in one time on Android or the
web. Then enter the same email in the Windows app, and select
**Forgot Password?** to set a password.

### Scout a match

1. Open **settings**. Enter your name and the event code, for example
   `2026casj`.
2. For a new event, select **FRC** or **FTC**.
3. Tap **start scouting**, fill in the form, and submit it.

Tap a match to see it or edit it. Hold a match to move it to the trash. The menu
has search, the trash, and export to CSV, Excel, or PDF.

### At a competition

- Open the app and sign in while you have a connection.
- You can scout offline. The app uploads the reports when the connection returns.
- Before you close the app, wait until no report is "pending". An iPhone does not
  upload in the background.
- The web app can only open offline for about 5 minutes after it last loaded.
  Keep it open.

### For team admins

- **Google Sheet:** open **settings**, paste the sheet link under **sheets
  export**, and select **save**. If the app cannot open the sheet, share the
  sheet as Editor with the address in the error message. Use **backfill this
  event** to export reports again. Each event
  gets a colored tab with its reports, and a stats tab that ranks the teams.
- **Members:** open **settings** to remove a member or to change the invite code.
- **Owner:** each team has one owner. Only the owner can change admins, transfer
  the team, or delete it.

## Code overview

| Path | Contents |
| --- | --- |
| `frontend/` | The Flutter app, with Riverpod for state |
| `functions/` | Python 3.11 Firebase Cloud Functions |
| `firestore.rules` | Security rules |
| `test/firestore-rules/` | Tests for the security rules |
| `scripts/` | Build, release, and deploy scripts |

- **Data:** Firestore is the only data store. Its on-disk cache gives offline
  support.
- **Teams:** only Cloud Functions change team membership. They set a custom auth
  claim, and the security rules trust only that claim.
- **Sheets:** a Firestore trigger exports each report to the team's sheet. Data
  never flows from the sheet back to Firestore.

Android, web, and Windows are released. macOS is not tested. Native iOS and
Linux do not work.

To run the app:

```bash
cd frontend
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter run -d chrome    # or windows, or the id of an Android device
```

More information:

- [CONTRIBUTING.md](CONTRIBUTING.md): setup, tests, and commit rules
- [docs/NEW_GAME.md](docs/NEW_GAME.md): add the game of a new season
- [docs/OPERATIONS.md](docs/OPERATIONS.md): releases, deploys, and crash reports
- [CLAUDE.md](CLAUDE.md): detailed design rules and their reasons
