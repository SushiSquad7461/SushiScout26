#!/usr/bin/env python3
"""Make, check, and publish a scouting game. docs/NEW_GAME.md has the steps.

    python scripts/games.py new frc-2027 "GAME NAME"   start a new game
    python scripts/games.py check                      check the files, update the app
    python scripts/games.py publish                    send the games to every app
    python scripts/games.py status                     show what the apps use now
    python scripts/games.py print                      the text for the Firebase console

It needs only Python 3.11 or later. `publish` and `status` also need the Google
Cloud CLI: run `gcloud auth login` one time."""

import argparse
import json
import os
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'functions'))

from services import games, sheet_style  # noqa: E402

APP_FILE = ROOT / 'frontend' / 'lib' / 'data' / 'games' / 'bundled_games.g.dart'
STARTER = ROOT / 'scripts' / 'starter_game.json'


def stop(message: str):
    sys.exit(f'\nSTOP: {message}')


def starter(game_id: str, name: str) -> str:
    """The text of a new game file, which has one field of each kind."""
    text = STARTER.read_text(encoding='utf-8')
    for old, new in (('ID', game_id), ('PROGRAM', game_id.split('-')[0].upper()), ('NAME', name)):
        text = text.replace(f'"{old}"', json.dumps(new, ensure_ascii=False), 1)
    return text


def app_file(catalog: games.Catalog) -> str:
    """The Dart file that holds the games for an app that is offline."""
    # A raw string ends at ''' and the escape keeps it valid JSON.
    text = json.dumps(catalog.data, ensure_ascii=False, indent=1).replace("'", '\\u0027')
    return ('// GENERATED CODE - DO NOT MODIFY BY HAND\n'
            '// Run "python scripts/games.py check" after a change in functions/games.\n\n'
            f"const String bundledGamesJson = r'''\n{text}\n''';\n")


def write(path: Path, text: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding='utf-8', newline='\n')


def load() -> games.Catalog:
    try:
        catalog = games.load_files()
    except games.GameError as e:
        stop(str(e))
    for game in catalog.games.values():  # what the export sends to Google
        sheet_style.event_tab_requests(1, game)
        sheet_style.stats_tab_requests(2, 'event', game)
        sheet_style.stats_chart_requests(2, 'event', game)
    return catalog


def describe(catalog: games.Catalog):
    for program in games.PROGRAMS:
        game = catalog.current(program)
        print(f'\n{program}: {game.id} "{game.data["name"]}"')
        for page in games.PAGES:
            print(f'  {page}')
            for field in (f for f in game.fields if f['page'] == page):
                points = (', '.join(f'{o["label"]} = {o.get("points", 0)}' for o in field['options'])
                          if field['type'] == 'select' else field.get('points', '-'))
                print(f'    {field["type"]:8} {field["label"]:24} points: {points}')


# --- Commands -----------------------------------------------------------------

def new(args):
    program = args.id.split('-')[0].upper()
    if program not in games.PROGRAMS:
        stop('the id must start with "frc-" or "ftc-", for example "frc-2027"')
    path = games.GAMES_DIR / f'{args.id}.json'
    if path.exists():
        stop(f'{path.name} exists already')
    text = starter(args.id, args.name)
    if problems := games.check(json.loads(text)):
        stop('\n'.join(problems))
    write(path, text)
    roles_path = games.GAMES_DIR / 'catalog.json'
    roles = json.loads(roles_path.read_text(encoding='utf-8'))
    roles['current'][program] = args.id
    write(roles_path, json.dumps(roles, indent=2) + '\n')
    print(f'Made {path.relative_to(ROOT)}. New {program} events use it after you publish.\n'
          'Edit it, and then run: python scripts/games.py check')


def check(args):
    catalog = load()
    write(APP_FILE, app_file(catalog))
    describe(catalog)
    print('\nThe games are correct. The app file is up to date.')


def print_text(args):
    print(load().to_json())


def status(args):
    text = read_live()
    if text is None:
        print('Nothing is published. Each app uses the games that came with it.')
    else:
        describe(games.published(text))


def publish(args):
    catalog = load()
    write(APP_FILE, app_file(catalog))
    text = read_live()
    problem = live = None
    try:
        live = games.published(text) if text is not None else None
    except games.GameError as e:  # an edit by hand in the Firebase console
        problem = e
    if live and live.data == catalog.data:
        print('The apps use these games already. Nothing to do.')
        return
    describe(catalog)
    if problem:
        print(f'\nThe published games are not usable, and this replaces them: {problem}')
    danger = []
    for game_id, old in (live.games if live else {}).items():
        if game_id not in catalog.games:
            danger.append(f'{game_id}: the game is gone, so its reports show no labels')
        else:
            danger += [f'{game_id}: {p}' for p in games.breaking_changes(old, catalog.games[game_id])]
    if live and live.data['legacy'] != catalog.data['legacy']:
        danger.append('"legacy" changed, so old events get the columns of another game')
    if danger:
        print('\nThese changes are not safe for a game that a team already scouted with:')
        print('\n'.join(f'  - {line}' for line in danger))
        if not args.force:
            stop('nothing was published. docs/NEW_GAME.md says when --force is safe.')
    if not args.yes:
        answer = input(f'\nSend this to every team in {project()}? Type "publish": ')
        if answer.strip() != 'publish':
            stop('nothing was published.')
    request('PATCH', '?updateMask.fieldPaths=json',
            {'fields': {'json': {'stringValue': catalog.to_json()}}})
    if read_live() != catalog.to_json():
        stop('the server did not store the games. Run "status".')
    print('\nPublished. An open app with a connection gets it in some seconds.\n'
          'Now commit functions/games and the app file.')


# --- Firestore ----------------------------------------------------------------

def project() -> str:
    return os.environ.get('GAMES_PROJECT') or json.loads(
        (ROOT / '.firebaserc').read_text(encoding='utf-8'))['projects']['default']


def token() -> str:
    gcloud = shutil.which('gcloud')
    if not gcloud:
        stop('this needs the Google Cloud CLI. Or run "print", and paste the text into the field '
             '"json" of config/games in the Firebase console.')
    done = subprocess.run([gcloud, 'auth', 'print-access-token'], capture_output=True, text=True)
    if done.returncode:
        stop('run "gcloud auth login" first, with an account that can edit the Firebase project.')
    return done.stdout.strip()


def request(method: str, query: str = '', body=None):
    """Call the Firestore API for config/games. None if it does not exist."""
    emulator = os.environ.get('FIRESTORE_EMULATOR_HOST')
    host, bearer = (f'http://{emulator}', 'owner') if emulator else (
        'https://firestore.googleapis.com', token())
    call = urllib.request.Request(
        f'{host}/v1/projects/{project()}/databases/(default)/documents/config/games{query}',
        method=method, data=json.dumps(body).encode() if body else None,
        headers={'Authorization': f'Bearer {bearer}', 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(call, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as e:
        if e.code == 404 and method == 'GET':
            return None
        stop(f'Firestore said {e.code}: {e.read().decode(errors="replace")[:500]}')
    except urllib.error.URLError as e:
        stop(f'no connection to Firestore: {e.reason}')


def read_live():
    """The published text, or None."""
    document = request('GET')
    return ((document or {}).get('fields', {}).get('json') or {}).get('stringValue')


def main(argv=None):
    if hasattr(sys.stdout, 'reconfigure'):
        # A Windows console otherwise stops at a letter that it does not know.
        sys.stdout.reconfigure(encoding='utf-8')
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(required=True, metavar='command')
    command = commands.add_parser('new')
    command.add_argument('id')
    command.add_argument('name')
    command.set_defaults(run=new)
    for name, run in (('check', check), ('status', status), ('print', print_text)):
        commands.add_parser(name).set_defaults(run=run)
    command = commands.add_parser('publish')
    command.add_argument('--yes', action='store_true', help='do not ask')
    command.add_argument('--force', action='store_true', help='also publish an unsafe change')
    command.set_defaults(run=publish)
    args = parser.parse_args(argv)
    args.run(args)


if __name__ == '__main__':
    main()
