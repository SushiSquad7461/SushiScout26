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

# A build without a DSN works, but its errors reach nobody. One shipped that way.
if [ -z "${SENTRY_DSN:-}" ]; then
  {
    echo "**********************************************************************"
    echo "WARNING: SENTRY_DSN is empty. This build does NOT report crashes."
    echo "To report crashes, set SENTRY_DSN in this shell and build again."
    echo "**********************************************************************"
  } >&2
fi

flutter build web --release \
  --dart-define=SENTRY_DSN="${SENTRY_DSN:-}" \
  --dart-define=SENTRY_ENVIRONMENT="${SENTRY_ENVIRONMENT:-production}"
