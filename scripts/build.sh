#!/bin/bash
# Build the self-contained macOS app.
# Requirements: macOS 14+, Xcode command line tools (swiftc), Apple Silicon.
# API keys are never read or embedded by this script.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/app/Sources"
APP="$ROOT/build/SimIntMin.app"
MACOS="$APP/Contents/MacOS"
LOG="$ROOT/logs"
BUNDLE_ID="com.simint.app"

mkdir -p "$LOG" "$ROOT/build"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
echo "SDK=$SDK" | tee "$LOG/build.meta.txt"
echo "start_cst=$(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$LOG/build.meta.txt"
echo "swiftc=$(/usr/bin/swiftc --version | tr '\n' ' ')" | tee -a "$LOG/build.meta.txt"
echo "bundle_id=$BUNDLE_ID" | tee -a "$LOG/build.meta.txt"

if [ -e "$APP" ]; then
  echo "REFUSED: $APP already exists. Remove build/SimIntMin.app before rebuilding." >&2
  exit 3
fi
if [ ! -x "$ROOT/vendor/python/bin/python3" ]; then
  echo "REFUSED: vendor/python/bin/python3 is missing." >&2
  exit 4
fi

mkdir -p "$MACOS" "$APP/Contents/Resources"
cp "$ROOT/app/Info.plist" "$APP/Contents/Info.plist"
echo -n "APPL????" > "$APP/Contents/PkgInfo"
cp "$ROOT/app/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/app/Resources/"*.png "$APP/Contents/Resources/" 2>/dev/null || true

if [ -d "$ROOT/licenses" ]; then
  mkdir -p "$APP/Contents/Resources/licenses"
  cp -R "$ROOT/licenses/"* "$APP/Contents/Resources/licenses/" 2>/dev/null || true
fi
if [ -f "$ROOT/THIRD_PARTY_NOTICES.md" ]; then
  cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
fi
if [ -f "$ROOT/LICENSE" ]; then
  cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
fi
if [ -f "$ROOT/NOTICE" ]; then
  cp "$ROOT/NOTICE" "$APP/Contents/Resources/NOTICE"
fi

# Self-contained runtime: worker, config and a relocatable CPython + NumPy.
mkdir -p "$APP/Contents/Resources/worker" "$APP/Contents/Resources/config"
cp "$ROOT/worker/simint_worker.py" "$ROOT/worker/bailian_client.py" "$APP/Contents/Resources/worker/"
cp "$ROOT/config/bailian-local.json" "$APP/Contents/Resources/config/"
rm -rf "$APP/Contents/Resources/python"
ditto "$ROOT/vendor/python" "$APP/Contents/Resources/python"

set +e
/usr/bin/swiftc -swift-version 5 -sdk "$SDK" -O -target arm64-apple-macosx14.0 \
  -parse-as-library \
  -framework AppKit -framework Foundation \
  -framework SwiftUI -framework Combine -framework Security \
  -framework AVFoundation -framework AVFAudio \
  -framework ScreenCaptureKit -framework CoreMedia -framework CoreAudio \
  -o "$MACOS/SimIntMin" \
  "$SRC/CapturePath.swift" "$SRC/AudioDevices.swift" "$SRC/CapturePump.swift" "$SRC/EventClient.swift" \
  "$SRC/LivePCMClient.swift" "$SRC/RealtimeSyntheticFeed.swift" \
  "$SRC/SyntheticInject.swift" "$SRC/PipelineCounters.swift" \
  "$SRC/InMemoryTone.swift" "$SRC/MockLiveSink.swift" \
  "$SRC/SessionBudget.swift" "$SRC/DiagnosticExport.swift" \
  "$SRC/BudgetPersistSelfTest.swift" \
  "$SRC/PCMConvertSelfTest.swift" \
  "$SRC/PipelineSelfTest.swift" "$SRC/StabilitySelfTest.swift" "$SRC/SessionTextPersist.swift" "$SRC/ShutdownPersistSelfTest.swift" "$SRC/ExitAndSavePolicy.swift" "$SRC/FinalUIPolicySelfTest.swift" "$SRC/InterfacePolicy.swift" "$SRC/CaptionOrder.swift" "$SRC/ProductSession.swift" "$SRC/InferenceBackend.swift" "$SRC/ConversationUI.swift" "$SRC/V31UI.swift" "$SRC/MainApp.swift" \
  > "$LOG/build.stdout.log" 2> "$LOG/build.stderr.log"
SW=$?
set -e
echo "$SW" > "$LOG/build.swiftc.exitcode"
echo "swiftc_exit=$SW" | tee -a "$LOG/build.meta.txt"
if [ "$SW" -ne 0 ]; then
  echo "swiftc failed with $SW; see $LOG/build.stderr.log" | tee -a "$LOG/build.meta.txt"
  exit "$SW"
fi

# Ad-hoc signing is the default for local builds. Set SIMINT_SIGN_IDENTITY
# to a Developer ID/self-signed identity if you need a stable identity across builds.
IDENTITY="${SIMINT_SIGN_IDENTITY:--}"
if [ "$IDENTITY" = "-" ]; then
  echo "sign_identity=ad-hoc (default; set SIMINT_SIGN_IDENTITY for a stable identity)" | tee -a "$LOG/build.meta.txt"
else
  echo "sign_identity=$IDENTITY" | tee -a "$LOG/build.meta.txt"
fi
SIGN_ARGS=(--force --sign "$IDENTITY" --identifier "$BUNDLE_ID")

/usr/bin/xattr -cr "$APP" 2>/dev/null || true
NESTED_SIGN_FAIL=0
NESTED_SIGN_COUNT=0
while IFS= read -r -d '' f; do
  if /usr/bin/file -b "$f" 2>/dev/null | /usr/bin/grep -q 'Mach-O'; then
    if ! /usr/bin/codesign --force --sign "$IDENTITY" "$f" >> "$LOG/nested_codesign.log" 2>&1; then
      echo "nested_codesign_failed: $f" >> "$LOG/nested_codesign.log"
      NESTED_SIGN_FAIL=1
    fi
    NESTED_SIGN_COUNT=$((NESTED_SIGN_COUNT + 1))
  fi
done < <(/usr/bin/find "$APP/Contents/Resources/python" -type f -print0)
echo "nested_signed=$NESTED_SIGN_COUNT fail=$NESTED_SIGN_FAIL" | tee -a "$LOG/build.meta.txt"
if [ "$NESTED_SIGN_FAIL" -ne 0 ]; then
  echo "nested codesign failed; see $LOG/nested_codesign.log" >&2
  exit 5
fi

set +e
/usr/bin/codesign "${SIGN_ARGS[@]}" "$APP" \
  > "$LOG/codesign.stdout.log" 2> "$LOG/codesign.stderr.log"
CS=$?
set -e
echo "$CS" > "$LOG/codesign.exitcode"
echo "codesign_exit=$CS" | tee -a "$LOG/build.meta.txt"
if [ "$CS" -ne 0 ]; then exit "$CS"; fi
/usr/bin/codesign -dv --verbose=4 "$APP" > "$LOG/codesign_dv.txt" 2>&1
/usr/bin/codesign --verify --deep --strict --verbose=4 "$APP" > "$LOG/codesign_verify.txt" 2>&1 || { echo "verify_exit=$?" | tee -a "$LOG/build.meta.txt"; exit 6; }
ls -la "$MACOS/SimIntMin" | tee -a "$LOG/build.meta.txt"
echo "end_cst=$(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$LOG/build.meta.txt"
echo "BUILT $APP"
