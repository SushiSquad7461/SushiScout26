// GENERATED CODE - DO NOT MODIFY BY HAND
// Run "python scripts/games.py check" after a change in functions/games.

const String bundledGamesJson = r'''
{
 "format": 1,
 "current": {
  "FRC": "frc-2026",
  "FTC": "ftc-2026"
 },
 "legacy": {
  "FRC": "frc-2026",
  "FTC": "ftc-2026"
 },
 "games": [
  {
   "id": "frc-2026",
   "program": "FRC",
   "name": "REBUILT",
   "timing": {
    "auto": 20,
    "transition": 3,
    "teleop": 140,
    "endgame": 30
   },
   "summary": "auto {auto_fuel} · tele {teleop_fuel}",
   "fields": [
    {
     "key": "auto_fuel",
     "type": "counter",
     "page": "auto",
     "label": "Auto Fuel",
     "help": "Pieces scored during autonomous",
     "short": "Auto fuel",
     "points": 1,
     "part": "Auto (fuel + L1)",
     "steps": true
    },
    {
     "key": "auto_tower_l1",
     "type": "bool",
     "page": "auto",
     "label": "L1 Hang",
     "help": "Robot achieved L1 hang",
     "column": "Auto L1 Hang",
     "short": "L1 hang",
     "points": 15,
     "part": "Auto (fuel + L1)"
    },
    {
     "key": "teleop_fuel",
     "type": "counter",
     "page": "teleop",
     "label": "Teleop Fuel",
     "help": "Pieces scored during teleop",
     "short": "Teleop fuel",
     "points": 1,
     "steps": true
    },
    {
     "key": "trench_traverse",
     "type": "bool",
     "page": "teleop",
     "group": "Mobility",
     "label": "Trench Traverse",
     "help": "Robot can traverse the trench",
     "short": "Trench"
    },
    {
     "key": "bump_traverse",
     "type": "bool",
     "page": "teleop",
     "group": "Mobility",
     "label": "Bump Traverse",
     "help": "Robot can traverse the bump",
     "short": "Bump"
    },
    {
     "key": "shooting_range_close",
     "type": "bool",
     "page": "teleop",
     "group": "Shooting Range",
     "label": "Close Range",
     "column": "Shooting Close",
     "short": "Close"
    },
    {
     "key": "shooting_range_mid",
     "type": "bool",
     "page": "teleop",
     "group": "Shooting Range",
     "label": "Mid Range",
     "column": "Shooting Mid",
     "short": "Mid"
    },
    {
     "key": "shooting_range_far",
     "type": "bool",
     "page": "teleop",
     "group": "Shooting Range",
     "label": "Far Range",
     "column": "Shooting Far",
     "short": "Far"
    },
    {
     "key": "teleop_tower_level",
     "type": "select",
     "page": "endgame",
     "label": "Climb Result",
     "column": "Climb Level",
     "short": "Climb pts",
     "part": "Climb",
     "options": [
      {
       "value": 0,
       "label": "No Climb",
       "points": 0
      },
      {
       "value": 1,
       "label": "Level 1",
       "points": 10
      },
      {
       "value": 2,
       "label": "Level 2",
       "points": 20
      },
      {
       "value": 3,
       "label": "Level 3",
       "points": 30
      }
     ]
    },
    {
     "key": "defense_rating",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Defense Rating",
     "short": "Defense"
    },
    {
     "key": "driver_skill",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Driver Skill",
     "short": "Driver"
    },
    {
     "key": "drivetrain_speed",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Drivetrain Speed",
     "short": "Drive-train"
    },
    {
     "key": "intake_speed",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Intake Speed",
     "short": "Intake"
    },
    {
     "key": "shooter_speed",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Shooter Speed",
     "short": "Shooter"
    }
   ],
   "columnOrder": [
    "auto_fuel",
    "auto_tower_l1",
    "teleop_fuel",
    "teleop_tower_level",
    "defense_rating",
    "driver_skill",
    "robot_died",
    "trench_traverse",
    "bump_traverse",
    "shooting_range_close",
    "shooting_range_mid",
    "shooting_range_far",
    "drivetrain_speed",
    "intake_speed",
    "shooter_speed"
   ]
  },
  {
   "id": "ftc-2026",
   "program": "FTC",
   "name": "BIOBUZZ",
   "timing": {
    "auto": 30,
    "transition": 8,
    "teleop": 120,
    "endgame": 20
   },
   "summary": "hive tips: auto {hive_tips_auto} · tele {hive_tips_teleop}",
   "fields": [
    {
     "key": "leave",
     "type": "bool",
     "page": "auto",
     "label": "Leave Start Area",
     "help": "Robot left the starting zone",
     "column": "Leave",
     "short": "Leave",
     "points": 3
    },
    {
     "key": "hive_tips_auto",
     "type": "counter",
     "page": "auto",
     "label": "Auto Hive Tips",
     "help": "Times the hive tipped during autonomous",
     "short": "Auto tips",
     "points": 20
    },
    {
     "key": "hive_tips_teleop",
     "type": "counter",
     "page": "teleop",
     "label": "Teleop Hive Tips",
     "help": "Times the hive tipped during teleop",
     "short": "Teleop tips",
     "points": 20
    },
    {
     "key": "flower_score",
     "type": "bool",
     "page": "teleop",
     "group": "Capabilities",
     "label": "Can Score Flowers",
     "help": "Places pollen or nectar in a flower",
     "column": "Flower Score",
     "short": "Flower"
    },
    {
     "key": "flower_descore",
     "type": "bool",
     "page": "teleop",
     "group": "Capabilities",
     "label": "Can Descore Flowers",
     "help": "Removes pollen through a flower\u0027s base",
     "column": "Flower Descore",
     "short": "Descore"
    },
    {
     "key": "pollen_shooter",
     "type": "bool",
     "page": "teleop",
     "group": "Capabilities",
     "label": "Pollen Shooter",
     "help": "Launches pollen into the hive",
     "short": "Pollen"
    },
    {
     "key": "nectar_shooter",
     "type": "bool",
     "page": "teleop",
     "group": "Capabilities",
     "label": "Nectar Shooter",
     "help": "Launches nectar into the hive",
     "short": "Nectar"
    },
    {
     "key": "park",
     "type": "bool",
     "page": "endgame",
     "label": "Park",
     "help": "Robot parked in the loading zone at the end",
     "points": 5
    },
    {
     "key": "driver_quality",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Driver Quality",
     "short": "Driver"
    },
    {
     "key": "defense_rating",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Defense Rating",
     "short": "Defense"
    },
    {
     "key": "drivetrain_speed",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Drivetrain Speed",
     "short": "Drive-train"
    },
    {
     "key": "intake_speed",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Intake Speed",
     "short": "Intake"
    },
    {
     "key": "shooter_speed",
     "type": "rating",
     "page": "endgame",
     "group": "Qualitative Metrics",
     "label": "Shooter Speed",
     "short": "Shooter"
    }
   ],
   "columnOrder": [
    "leave",
    "hive_tips_auto",
    "hive_tips_teleop",
    "flower_score",
    "flower_descore",
    "pollen_shooter",
    "nectar_shooter",
    "park",
    "driver_quality",
    "robot_died",
    "defense_rating",
    "drivetrain_speed",
    "intake_speed",
    "shooter_speed"
   ]
  }
 ]
}
''';
