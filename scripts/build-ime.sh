#!/bin/bash
# Build the MacDroid input method (Helper/IME) into Vendor/share/macdroid/macdroid-ime.apk.
# Why an APK (not a dex jar like appindex): Android binds only input methods declared by an installed package.
# MacDroid installs it over adb and selects it for the session, so typed text goes in through commitText
# (works in terminals, unlike clipboard + Ctrl+V).
# Requires the Android SDK (platforms/android-*, build-tools/* with aapt2, d8, zipalign, apksigner) and a JDK.
# Signing: the standard Android debug keystore (created if missing) unless MACDROID_IME_KEYSTORE is set.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Helper/IME"
OUT_DIR="$ROOT/Vendor/share/macdroid"
OUT="$OUT_DIR/macdroid-ime.apk"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"

# Up to date: skip (sources and this script older than the apk)
if [[ -f "$OUT" && -z "$(find "$SRC" -type f -newer "$OUT")" && ! "$0" -nt "$OUT" ]]; then
  echo "macdroid-ime.apk up to date"
  exit 0
fi

ANDROID_JAR="${ANDROID_JAR:-$(ls "$SDK"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -1)}"
BUILD_TOOLS="$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1)"
AAPT2="$BUILD_TOOLS/aapt2"
D8="$BUILD_TOOLS/d8"
ZIPALIGN="$BUILD_TOOLS/zipalign"
APKSIGNER="$BUILD_TOOLS/apksigner"
for tool in "$AAPT2" "$D8" "$ZIPALIGN" "$APKSIGNER"; do
  [[ -x "$tool" ]] || { echo "missing $tool (set ANDROID_HOME)" >&2; exit 1; }
done
[[ -f "$ANDROID_JAR" ]] || { echo "missing Android SDK android.jar (set ANDROID_HOME)" >&2; exit 1; }

KEYSTORE="${MACDROID_IME_KEYSTORE:-$HOME/.android/debug.keystore}"
KS_PASS="${MACDROID_IME_KS_PASS:-android}"
KS_ALIAS="${MACDROID_IME_KS_ALIAS:-androiddebugkey}"
if [[ ! -f "$KEYSTORE" ]]; then
  mkdir -p "$(dirname "$KEYSTORE")"
  keytool -genkeypair -keystore "$KEYSTORE" -storepass "$KS_PASS" -keypass "$KS_PASS" \
    -alias "$KS_ALIAS" -dname "CN=Android Debug,O=Android,C=US" -keyalg RSA -keysize 2048 -validity 10000
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/classes" "$OUT_DIR"

"$AAPT2" compile --dir "$SRC/res" -o "$TMP/res.zip"
"$AAPT2" link -I "$ANDROID_JAR" --manifest "$SRC/AndroidManifest.xml" \
  --min-sdk-version 28 --target-sdk-version 35 --version-code 1 --version-name 1.0 \
  -o "$TMP/unsigned.apk" "$TMP/res.zip"
javac --release 11 -cp "$ANDROID_JAR" -d "$TMP/classes" $(find "$SRC/src" -name '*.java')
"$D8" --min-api 28 --lib "$ANDROID_JAR" --output "$TMP" $(find "$TMP/classes" -name '*.class')
(cd "$TMP" && zip -q unsigned.apk classes.dex)
"$ZIPALIGN" -f -p 4 "$TMP/unsigned.apk" "$TMP/aligned.apk"
"$APKSIGNER" sign --ks "$KEYSTORE" --ks-pass "pass:$KS_PASS" --ks-key-alias "$KS_ALIAS" \
  --key-pass "pass:$KS_PASS" --out "$OUT" "$TMP/aligned.apk"
rm -f "$OUT.idsig"
echo "built $OUT"
