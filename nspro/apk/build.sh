#!/usr/bin/env bash
# Zero-Gradle CLI builder for the SONOFF NSPanel Pro immersive fullscreen Unified Wall OS APK.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${PROJECT_DIR}/build"
GEN_DIR="${BUILD_DIR}/gen"
OBJ_DIR="${BUILD_DIR}/obj"
DEX_DIR="${BUILD_DIR}/dex"
RES_FLAT_DIR="${BUILD_DIR}/res_flat"

ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-/opt/android-sdk}"
ANDROID_JAR="${ANDROID_JAR:-${ANDROID_SDK_ROOT}/platforms/android-34/android.jar}"
BUILD_TOOLS="${BUILD_TOOLS:-${ANDROID_SDK_ROOT}/build-tools/34.0.0}"

AAPT2="${BUILD_TOOLS}/aapt2"
D8="${BUILD_TOOLS}/d8"
ZIPALIGN="${BUILD_TOOLS}/zipalign"
APKSIGNER="${BUILD_TOOLS}/apksigner"

FINAL_APK="${BUILD_DIR}/UnifiedWallPanel_v0.2.0.apk"

python3 "${PROJECT_DIR}/generate_icon.py"

rm -rf "${GEN_DIR}" "${OBJ_DIR}" "${DEX_DIR}" "${RES_FLAT_DIR}" \
       "${BUILD_DIR}/unaligned.apk" "${BUILD_DIR}/aligned.apk" "${FINAL_APK}"
mkdir -p "${GEN_DIR}" "${OBJ_DIR}" "${DEX_DIR}" "${RES_FLAT_DIR}"

"${AAPT2}" compile --dir "${PROJECT_DIR}/res" -o "${RES_FLAT_DIR}/res.zip"
"${AAPT2}" link \
    -I "${ANDROID_JAR}" \
    --min-sdk-version 26 \
    --target-sdk-version 28 \
    --manifest "${PROJECT_DIR}/AndroidManifest.xml" \
    --java "${GEN_DIR}" \
    -o "${BUILD_DIR}/unaligned.apk" \
    "${RES_FLAT_DIR}/res.zip"

mapfile -t JAVA_FILES < <(find "${PROJECT_DIR}/src" "${GEN_DIR}" -name "*.java" | sort)
javac --release 8 -classpath "${ANDROID_JAR}" -d "${OBJ_DIR}" "${JAVA_FILES[@]}"

mapfile -t CLASS_FILES < <(find "${OBJ_DIR}" -name "*.class" | sort)
"${D8}" --min-api 26 --lib "${ANDROID_JAR}" --output "${DEX_DIR}" "${CLASS_FILES[@]}"

python3 -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "a") as zf:
    zf.write(sys.argv[2], "classes.dex", compress_type=zipfile.ZIP_DEFLATED)
' "${BUILD_DIR}/unaligned.apk" "${DEX_DIR}/classes.dex"

"${ZIPALIGN}" -f -p 4 "${BUILD_DIR}/unaligned.apk" "${BUILD_DIR}/aligned.apk"

KEYSTORE="${KEYSTORE_PATH:-${BUILD_DIR}/debug.keystore}"
KS_ALIAS="${KEYSTORE_ALIAS:-androiddebugkey}"
KS_PASS="${KEYSTORE_PASS:-android}"

if [[ ! -f "${KEYSTORE}" ]]; then
    keytool -genkeypair -v \
        -keystore "${KEYSTORE}" \
        -storepass "${KS_PASS}" \
        -alias "${KS_ALIAS}" \
        -keypass "${KS_PASS}" \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=UnifiedWallOS,O=OpenSource,C=US" >/dev/null 2>&1
fi

"${APKSIGNER}" sign \
    --ks "${KEYSTORE}" \
    --ks-key-alias "${KS_ALIAS}" \
    --ks-pass "pass:${KS_PASS}" \
    --key-pass "pass:${KS_PASS}" \
    --v1-signing-enabled true \
    --v2-signing-enabled true \
    --out "${FINAL_APK}" \
    "${BUILD_DIR}/aligned.apk"

rm -f "${BUILD_DIR}/unaligned.apk" "${BUILD_DIR}/aligned.apk"
"${APKSIGNER}" verify "${FINAL_APK}"
echo "Built signed NSPanel Pro APK: ${FINAL_APK}"
