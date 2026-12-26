# Ideas for more sheet stats: pick list and drive team

Date: 2026-12-25

Status: **not built.** This document is an example for future work.

The Sheets export colors each event tab and adds one stats tab
(`functions/services/sheet_style.py`). This document describes two larger
stats tabs. The team can add one of them later.

The numbers in the pictures are made up. The pictures are drawings, not
screenshots of Google Sheets.

## Rules for both ideas

- Each event has its own tab. A formula reads only the tab of its event.
- The function creates the tab once. After that, formulas do all the work. A
  new report costs no extra API call.
- Reference whole columns, such as `'2026demo'!G:G`. A range such as `G2:G`
  moves when a row is inserted under the header.
- Separate arguments with `;`. Use `HSTACK` and `VSTACK`, not `{a,b}`. A sheet
  with a European locale rejects the other forms.
- A rating of 0 means "not rated". Leave it out of each average.
- Fuel scores only in an active hub. The app does not record the hub state. So
  each point total is an estimate.
- Never create the tab again if it exists. A person types in it.

In the formulas below, the event tab is `2026demo` and the columns are the FRC
columns:

| Column | Content |
| --- | --- |
| C | Match # |
| D | Team # |
| G | Auto Fuel |
| H | Auto L1 Hang |
| I | Teleop Fuel |
| J | Climb Level |
| M | Robot Died |

## Idea 1: pick list

![Pick list board](assets/2026-12-25-sheet-pick-list.png)

**Use:** the strategy lead uses this board at alliance selection.

- The board has one row per team. The best team is first.
- Six yellow cells hold weights from 0 to 10: points, recent form, climb,
  reliability, driver, and defense. The board sorts again when a weight changes.
- A person types the number of each picked team in row 4. That team moves to
  the bottom, and its text gets a line through it.
- A person types notes in a separate table, beside a team number. A note that
  starts with `DNP` moves the team down.
- Each row has a small chart of the points per match.

**Why picks and notes have their own cells.** The board is one sorted formula.
A note beside a row stays in its cell when the teams move, and then it belongs
to the wrong team. So the board finds each note by the team number.

### Formulas

The hidden columns AR to BS hold one line per team, in team order.

| Column | Value | Formula |
| --- | --- | --- |
| AR | Team | `SORT(UNIQUE(FILTER(D:D;ISNUMBER(D:D))))` |
| AS | Number of reports | `COUNTIFS` on the team |
| AT | Average points | `SUMIFS` and `COUNTIFS`, divided by AS |
| AU | Average of the last 3 matches | See below |
| AY | Average climb points | `COUNTIFS` per level |
| BA | Share of matches in which the robot died | `COUNTIFS` divided by AS |
| BB, BC | Average driver and defense rating | `AVERAGEIFS(...;">0")` |
| BD | Number of defense ratings | `COUNTIFS(...;">0")` |
| BR | 0 = available, 1 = DNP, 2 = picked | `IF(COUNTIF($F$4:$AC$4;$AR7);2;IF(LEFT($BQ7;3)="DNP";1;0))` |
| BS | Score from 0 to 100 | See below |

The last 3 matches, where `mm` holds the match numbers and `pts` the points of
one team:

```
AVERAGE(ARRAY_CONSTRAIN(INDEX(SORT(HSTACK(mm;pts);1;FALSE);0;2);3;1))
```

The score. The weights are in F3, G3, L3, N3, O3, and P3:

```
=IFERROR(ROUND(100*(
    N($F$3)*$AT7/MAX(1;MAX($AT$7:$AT$106))
   +N($G$3)*MIN(1;$AU7/MAX(1;MAX($AT$7:$AT$106)))
   +N($L$3)*$AY7/30
   +N($N$3)*(1-$BA7)
   +N($O$3)*IF(ISNUMBER($BB7);$BB7;3)/5
   +N($P$3)*IF(ISNUMBER($BC7);$BC7*MIN($BD7;3)/15;0)
  )/(N($F$3)+N($G$3)+N($L$3)+N($N$3)+N($O$3)+N($P$3));1);0)
```

The board order. This is the only sort. All other visible cells find their
value by the team number:

```
=ARRAYFORMULA(IFERROR(INDEX(SORT(
  FILTER(HSTACK($AR$7:$AR$106;$BR$7:$BR$106;$BS$7:$BS$106;$AT$7:$AT$106);
         ISNUMBER($AR$7:$AR$106));
  2;TRUE;3;FALSE;4;FALSE;1;TRUE);0;1);""))
```

### Weak points

- The score depends on the weights. The default weights (5, 2, 2, 3, 2, 1) are
  a guess.
- A team with few reports can rank high by luck.
- The table has many columns. It is hard to read on a phone.

## Idea 2: drive team

![Drive team match preview](assets/2026-12-25-sheet-drive-team.png)

**Use:** the drive coach reads this tab a few minutes before a match.

- A person selects three red and three blue teams from lists. FTC has two teams
  per alliance.
- Each team gets a card: points, trend, climbs, ratings, abilities, deaths with
  their reasons, and the last three comments.
- A lower part compares red and blue: the estimated totals, two charts, the
  largest differences, and the risks.
- One more list selects a single team. It shows a line chart and each report of
  that team.
- A second tab, `<event> Teams`, lists all teams.

### Formulas

A hidden table in columns S to AP holds one row per report, in team and match
order. The cards read this table: S is the team, T is the match, U is the points,
and Z is 1 if the robot died. AL and AM are the time and the reason.

| Value | Formula for the team in B3 |
| --- | --- |
| Reports (K4) | `COUNTIF($S:$S;B$3)` |
| Average points | `AVERAGEIF($S:$S;B$3;$U:$U)` |
| Last 3 matches | `AVERAGE(ARRAY_CONSTRAIN(SORT(FILTER($U:$U;$S:$S=B$3);FILTER($T:$T;$S:$S=B$3);FALSE);3;1))` |
| Driver skill | `AVERAGEIFS($AA:$AA;$S:$S;B$3;$AA:$AA;">0")` |

The reasons why a robot died:

```
=ARRAYFORMULA(IF(N(K$4)>0;TEXTJOIN(CHAR(10);TRUE;IFERROR(FILTER(
  "Q"&$T:$T&IF($AL:$AL="";"";" · "&$AL:$AL)&" · "&IF($AM:$AM="";"no reason";$AM:$AM);
  $S:$S=B$3;$Z:$Z=1);""));""))
```

### Weak points

- The sheet holds no match schedule. So a person must select each team.
- All people share the same lists. Two people overwrite each other. A copy of
  the tab solves this.
- An upgrade of this tab must not write to the seven cells that a person fills.

## What we checked

- We ran the formulas in Excel 365, with a made-up event of 24 teams and 192
  reports. Pick list: 264 of 264 values were correct. Drive team: 240 of 240
  values were correct.
- Both tabs gave no errors with 0 reports and with 1 report.
- A full calculation in Excel took about 1 second for the pick list, and about
  5 seconds for the drive team.

**We did not run these formulas in Google Sheets.** Excel has no `SPARKLINE`, so
the small charts are not tested. Excel also needed small changes to `SORT`,
`FILTER`, and `ARRAY_CONSTRAIN`. Test each idea in a real sheet first, and
measure the speed there.
