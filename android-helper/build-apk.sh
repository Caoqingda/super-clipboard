#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
OUT_APK="$ROOT/releases/超级剪贴板助手.apk"

export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home}"
export PATH="$JAVA_HOME/bin:$PATH"
SDK_ROOT="${ANDROID_SDK_ROOT:-/opt/homebrew/share/android-commandlinetools}"
BUILD_TOOLS="$SDK_ROOT/build-tools/34.0.0"
ANDROID_JAR="$SDK_ROOT/platforms/android-34/android.jar"

[[ -f "$ANDROID_JAR" ]] || { echo "Missing $ANDROID_JAR" >&2; exit 1; }
[[ -x "$BUILD_TOOLS/aapt2" ]] || { echo "Missing aapt2 in $BUILD_TOOLS" >&2; exit 1; }

KEYSTORE_DIR="$HOME/.config/superclipboard-android"
KEYSTORE="$KEYSTORE_DIR/release.keystore"
mkdir -p "$KEYSTORE_DIR" "$ROOT/releases"
if [[ ! -f "$KEYSTORE" ]]; then
  keytool -genkeypair -v \
    -keystore "$KEYSTORE" \
    -storepass superclip123 \
    -keypass superclip123 \
    -alias superclip \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=SuperClipboard, OU=Personal, O=QingDa, L=Beijing, ST=Beijing, C=CN" >/dev/null 2>&1
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/sc-apk.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/res_flat" "$STAGE/gen" "$STAGE/classes" "$STAGE/dex"

# 1. Compile resources with aapt2
"$BUILD_TOOLS/aapt2" compile --dir "$DIR/res" -o "$STAGE/res_flat/res.zip"

# 2. Link resources & generate R.java + base APK
"$BUILD_TOOLS/aapt2" link \
  -I "$ANDROID_JAR" \
  --manifest "$DIR/AndroidManifest.xml" \
  -R "$STAGE/res_flat/res.zip" \
  --java "$STAGE/gen" \
  -o "$STAGE/base.apk" \
  --auto-add-overlay

# 3. Compile Java sources (Java 11 bytecode for Android API 26+)
JAVA_FILES=()
while IFS= read -r -d '' f; do JAVA_FILES+=("$f"); done < <(find "$DIR/src" "$STAGE/gen" -name "*.java" -print0)
javac -encoding UTF-8 -source 11 -target 11 \
  -cp "$ANDROID_JAR" \
  -d "$STAGE/classes" \
  "${JAVA_FILES[@]}"

# 4. Dex with d8
CLASS_FILES=()
while IFS= read -r -d '' f; do CLASS_FILES+=("$f"); done < <(find "$STAGE/classes" -name "*.class" -print0)
"$BUILD_TOOLS/d8" --release --min-api 26 --lib "$ANDROID_JAR" --output "$STAGE/dex" "${CLASS_FILES[@]}"

# 5. Package classes.dex into APK
cp "$STAGE/base.apk" "$STAGE/unsigned.apk"
(cd "$STAGE/dex" && zip -q -u "$STAGE/unsigned.apk" classes*.dex)

# 6. Align & Sign APK (v1 + v2 + v3)
"$BUILD_TOOLS/zipalign" -f -p 4 "$STAGE/unsigned.apk" "$STAGE/aligned.apk"
"$BUILD_TOOLS/apksigner" sign \
  --v4-signing-enabled false \
  --ks "$KEYSTORE" \
  --ks-key-alias superclip \
  --ks-pass pass:superclip123 \
  --key-pass pass:superclip123 \
  --out "$OUT_APK" \
  "$STAGE/aligned.apk"

"$BUILD_TOOLS/apksigner" verify --verbose "$OUT_APK" | grep -E "Verifies|Verified using"
ls -lh "$OUT_APK"
echo "✅ Built $OUT_APK"
