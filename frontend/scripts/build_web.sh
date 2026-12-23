#!/usr/bin/env bash
# firebase.json's hosting.predeploy invokes this script instead of running
# `flutter build web --dart-define=...` directly. Firebase's predeploy hooks
# run through cross-env-shell, which parses the WHOLE command as a single
# string looking for `word=value` env-setter tokens (its syntax for
# `VAR=val command`) — any `=` anywhere in that string, including inside a
# --dart-define flag, gets swallowed as a bogus assignment and the command
# silently never runs (exit 0, no output, nothing rebuilt). Keeping the `=`
# characters inside this script instead of in the predeploy command string
# sidesteps that parser entirely.
set -euo pipefail
cd "$(dirname "$0")/.."

# .github/workflows/deploy-web.yml passes this option. Its build job has no
# token, and a later job uploads the source maps and then removes them. The
# predeploy hook passes no option.
keep_source_maps=""
if [ "${1:-}" = "--keep-source-maps" ]; then
  keep_source_maps=1
fi

# A build without a DSN works, but its errors reach nobody. One shipped that way.
if [ -z "${SENTRY_DSN:-}" ]; then
  {
    echo "**********************************************************************"
    echo "WARNING: SENTRY_DSN is empty. This build does NOT report crashes."
    echo "To report crashes, set SENTRY_DSN in this shell and build again."
    echo "**********************************************************************"
  } >&2
fi

# Source maps let Sentry name real files and lines. Their upload needs a token.
source_maps=""
if [ -n "$keep_source_maps" ] || [ -n "${SENTRY_AUTH_TOKEN:-}" ]; then
  source_maps="--source-maps"
fi

flutter build web --release $source_maps \
  --dart-define=SENTRY_DSN="${SENTRY_DSN:-}" \
  --dart-define=SENTRY_ENVIRONMENT="${SENTRY_ENVIRONMENT:-production}"

if [ -n "$keep_source_maps" ]; then
  exit 0
fi

if [ -n "$source_maps" ]; then
  # A web build has no native symbols. Without the define, the plugin scans the
  # whole folder for them, and fails on long Windows paths under build/.
  # A failed upload must not stop a deploy at an event.
  dart run sentry_dart_plugin --sentry-define=upload_debug_symbols=false ||
    echo "WARNING: the upload to Sentry failed. Crash reports will not be readable." >&2
else
  echo "SENTRY_AUTH_TOKEN is empty. Crash reports from this build are minified." >&2
fi

# Never publish the source maps.
find build/web -name '*.map' -delete
