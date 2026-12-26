# Add a new game

Use this guide on kickoff day. One file describes the game. The form, the match
list, the exports, the Google Sheet, and the stats tab all read that file. You
write no code, and nobody updates the app.

## Before kickoff

Do these steps one time, some days before kickoff:

1. Release the app from version 1.2.0 or later on every platform, and deploy the
   web app. See [OPERATIONS.md](OPERATIONS.md).
2. Deploy the two functions that write to the sheets. Do not deploy all functions.
   That also deploys `fetch_event_schedule` and `fetch_ftc_schedule`, which the app
   does not use:

   ```bash
   firebase deploy --only functions:on_match_written,functions:backfill_event_to_sheets
   ```

3. Install the [Google Cloud CLI](https://cloud.google.com/sdk/docs/install).
   Run `gcloud auth login` with an account that can edit the Firebase project.
4. Run `python scripts/games.py publish`. This sends the 2026 games, and it shows
   that your access works.
5. Ask all scouts to update the app and to upload their reports.

### The 2027 FRC game needs 2.0.0

All 1.x.x apps must work together, so nothing may stop 1.0.0 during 1.x. But an app
from before 1.2.0 has only the 2026 forms. If it saves the first report of a 2027
event, that event gets the 2026 form for everyone. So the 2027 game comes with
2.0.0. Do these steps in this order, before you publish the game:

1. Release 2.0.0 on every platform. It does not need to contain the 2027 game.
2. Ask all scouts, FRC and FTC, to upload their reports and to install it.
3. Set `minSyncVersion` in `config/app` to `2`. This stops 1.0.0 and 1.1.0. It does
   not stop 1.2.0, which can show the 2027 game. To stop all 1.x.x apps, release
   2.0.0 with sync version 3, and set `3`.

**Warning:** Step 3 stops FTC scouts too. The server refuses the reports that they
saved offline on an old app, and those reports are lost. Do step 3 between events.

## Kickoff day

1. Make the file:

   ```bash
   python scripts/games.py new frc-2027 "GAME NAME"
   ```

2. Open `functions/games/frc-2027.json`. It holds one example of each control.
   Change the fields, the points, and the match lengths.
3. Check the file. This names each mistake and shows the points:

   ```bash
   python scripts/games.py check
   ```

4. Optional: look at the form. This app ignores the published games:

   ```bash
   cd frontend
   flutter run -d chrome --dart-define=LOCAL_GAMES=true
   ```

5. Send the game to all teams:

   ```bash
   python scripts/games.py publish
   ```

6. In the app, enter an event code that nobody used before, and save a test
   report. Look at the form and at your team's sheet.
7. Commit `functions/games` and `bundled_games.g.dart`, and open a pull request.

An event keeps the game that it started with. So an old event code, such as
`2026TEST`, still opens the 2026 form.

## The fields

| Setting | Meaning |
| --- | --- |
| `key` | The name in the database. Use small letters, digits, and `_`. Never change it after a team used it. |
| `type` | `counter`, `bool` (yes or no), `select` (one of 2 to 6 options), or `rating` (0 to 5) |
| `page` | `auto`, `teleop`, or `endgame` |
| `label` | The name on the form |
| `points` | Optional. The points for each piece, or for "yes". Use whole numbers. |
| `options` | For a `select` only. List the worst option first, because the sheet colors go from red to green. Each option has a `value`, a `label`, and optional `points`. |
| `help` | Optional. A short text below the name. |
| `group` | Optional. A heading. Fields that follow each other with the same group share it. |
| `steps` | Optional, for a `counter` only. With `true`, the scout can count several pieces for each tap. |
| `column` | Optional. Another name for the column in the sheet. |
| `short` | Optional. A shorter name for the stats tab. |
| `part` | Optional. Fields with the same part share one color in the points chart. |

Other rules:

- Keep `defense_rating`. The form asks for a cause of defense under it.
- Do not add "robot died", "died at", or "comments". Every game has them.
- A yes/no field without points is an ability. The stats tab lists it if the team
  showed it in half of its matches.
- `summary` is the line in the match list. `{auto_scored}` shows that field.
- `timing` holds the seconds of each phase. `endgame` is a part of `teleop`.

## Change a game later

These changes are always safe. Run `check` and `publish` again:

- Add a field.
- Change `points`, `help`, `group`, `short`, `summary`, or `timing`.
- Change a `label`, if you set `column` to the old label.

The stats tab of an event does not change after it is made. To get the new points
or the new field in it, see the steps below.

The script refuses to rename, move, or remove a column or an option. The export
writes a row by position, so the numbers would stand under the wrong headers. Use
`--force` only before a team scouts a real match. Then do these steps for each
test event:

1. In the team's sheet, delete the tab of the event and its "Stats" tab.
2. In the app, open the settings, and tap **backfill this event**. Only an admin
   sees this button.

## Problems

- **An event has the wrong program.** In the Firebase console, change `programType`
  and `gameId` of the event together. For example, use `FTC` and `ftc-2026`. With
  only one of them changed, the event moves to another game next season.
- **An event has the wrong game.** Set `gameId` of the event in the console. Add the
  field if it is not there. Then
  delete its two tabs, and tap **backfill this event**.
- **`gcloud` does not work.** Run `python scripts/games.py print`. In the Firebase
  console, open `config/games`. Paste the text into the field `json` as a string.
- **A scout sees the old form.** The device had no connection after you published,
  or the event is from last season.
- **"This device does not have the form of this event yet."** Connect the device
  to the internet for some seconds.
- **You published a mistake.** Correct the file, and publish again. An open form
  keeps its fields until the scout closes it.
