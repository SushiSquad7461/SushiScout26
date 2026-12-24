#!/usr/bin/env bash
# Copies the Android release key into the `release` environment of the GitHub
# repository, so .github/workflows/release.yml can sign the app. It needs `gh`
# (signed in as a repository admin) and `keytool` (from the JDK).
#
# Usage: set_signing_secrets.sh [path/to/key.properties]
# The default is frontend/android/key.properties. A relative storeFile starts
# from the folder of that file.
#
# The script prints no password and writes no file. GitHub encrypts each value,
# and does not show it again, so keep your own backup of the keystore.
set -euo pipefail

repo=SushiSquad7461/SushiScout
# The certificate of the released apps. Keep in step with release.yml.
expected=8a77bd2ff23013c2863af66810752cfaeb57750b41529be7509f3bc7f3e23163

properties="${1:-$(dirname "$0")/../../frontend/android/key.properties}"
[ -f "$properties" ] || { echo "Not found: $properties" >&2; exit 1; }

# Gradle reads the file as Java properties, so remove the backslash escapes.
property() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$properties" | tr -d '\r' | head -n 1 |
    sed 's/\\\(.\)/\1/g'
}

keystore="$(property storeFile)"
[[ "$keystore" = /* || "$keystore" = [A-Za-z]:* ]] || keystore="$(dirname "$properties")/$keystore"
[ -f "$keystore" ] || { echo "Not found: $keystore" >&2; exit 1; }

export STORE_PASSWORD
STORE_PASSWORD="$(property storePassword)"
key_alias="$(property keyAlias)"
key_password="$(property keyPassword)"

[ -n "$key_password" ] || { echo "keyPassword is empty in $properties" >&2; exit 1; }
export KEY_PASSWORD="$key_password"

# keytool writes its errors to standard output.
listing="$(keytool -list -v -keystore "$keystore" -alias "$key_alias" -storepass:env STORE_PASSWORD)" ||
  { printf '%s\n' "$listing" >&2; exit 1; }
actual="$(printf '%s\n' "$listing" |
  sed -n 's/.*SHA256: *//p' | head -n 1 | tr -d ':\r ' | tr 'A-F' 'a-f')"
if [ "$actual" != "$expected" ]; then
  echo "This is not the release key. Nothing was uploaded." >&2
  exit 1
fi

# A certificate request needs the private key, so it tests keyPassword. keytool
# ignores -keypass for a PKCS12 keystore, so this test covers JKS only.
request="$(keytool -certreq -keystore "$keystore" -alias "$key_alias" \
  -storepass:env STORE_PASSWORD -keypass:env KEY_PASSWORD 2>&1)" ||
  { echo "keyPassword is wrong. Nothing was uploaded." >&2; exit 1; }

# `gh secret set` reads the value from standard input, so it never shows in the
# process list or in your shell history.
put() { gh secret set "$1" --env release --repo "$repo"; }

# One line, so that GitHub can mask the whole value in a log.
base64 < "$keystore" | tr -d '\r\n' | put ANDROID_KEYSTORE_BASE64
printf '%s' "$STORE_PASSWORD" | put ANDROID_KEYSTORE_PASSWORD
printf '%s' "$key_alias" | put ANDROID_KEY_ALIAS
printf '%s' "$key_password" | put ANDROID_KEY_PASSWORD

gh secret list --env release --repo "$repo"
