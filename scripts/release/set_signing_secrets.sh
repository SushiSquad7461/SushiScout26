#!/usr/bin/env bash
# Copies the Android release key into the `release` environment of the GitHub
# repository, so .github/workflows/release.yml can sign the app. Run it once,
# on the computer that has frontend/android/key.properties. It needs `gh`
# (signed in as a repository admin) and `keytool` (from the JDK).
#
# The script prints no password and writes no file. GitHub encrypts each value,
# and does not show it again, so keep your own backup of the keystore.
set -euo pipefail

repo=SushiSquad7461/SushiScout
# The certificate of the apps that people have. Keep in step with release.yml.
expected=1dec8c1f96534fa8009b3cfdb5f2b964114c9dbaa4be81a48749e28bc90dfcad

android="$(cd "$(dirname "$0")/../../frontend/android" && pwd)"
properties="$android/key.properties"
[ -f "$properties" ] || { echo "Not found: $properties" >&2; exit 1; }

property() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$properties" | tr -d '\r' | head -n 1
}

keystore="$(property storeFile)"
# Gradle reads a relative path from frontend/android.
[[ "$keystore" = /* ]] || keystore="$android/$keystore"
[ -f "$keystore" ] || { echo "Not found: $keystore" >&2; exit 1; }

export STORE_PASSWORD
STORE_PASSWORD="$(property storePassword)"
key_alias="$(property keyAlias)"
key_password="$(property keyPassword)"

actual="$(keytool -list -v -keystore "$keystore" -alias "$key_alias" -storepass:env STORE_PASSWORD |
  sed -n 's/.*SHA256: *//p' | head -n 1 | tr -d ':\r ' | tr 'A-F' 'a-f')"
if [ "$actual" != "$expected" ]; then
  echo "This is not the key that signed the released apps. Nothing was uploaded." >&2
  exit 1
fi

# `gh secret set` reads the value from standard input, so it never shows in the
# process list or in your shell history.
put() { gh secret set "$1" --env release --repo "$repo"; }

base64 < "$keystore" | put ANDROID_KEYSTORE_BASE64
printf '%s' "$STORE_PASSWORD" | put ANDROID_KEYSTORE_PASSWORD
printf '%s' "$key_alias" | put ANDROID_KEY_ALIAS
printf '%s' "$key_password" | put ANDROID_KEY_PASSWORD

gh secret list --env release --repo "$repo"
