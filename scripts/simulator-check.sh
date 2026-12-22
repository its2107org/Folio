#!/bin/bash
# Builds Folio for the simulator, runs its built-in self-test on real books in every format,
# and takes screenshots along the way. Usage: scripts/simulator-check.sh [iPhone|iPad]
set -eo pipefail
KIND=${1:-iPhone}

xcrun simctl list runtimes | grep -i ios || true
# Newest iOS runtime unless IOS is set (e.g. IOS=26.5), so we test what's on people's phones.
UDID=$(xcrun simctl list devices available -j | KIND=$KIND IOS=${IOS:-} python3 -c '
import json,sys,os,re
k=os.environ["KIND"]; want=os.environ["IOS"].replace(".","-")
d=json.load(sys.stdin)["devices"]
def ver(r): return tuple(int(x) for x in re.findall(r"iOS-([\d-]+)", r)[0].split("-")) if "iOS-" in r else (0,)
rts=[r for r in d if "iOS" in r and (not want or r.endswith("iOS-"+want))]
rts.sort(key=ver)
for r in reversed(rts):
    c=[x for x in d[r] if x["name"].startswith(k) and "Pro" in x["name"] and "Max" not in x["name"]] or [x for x in d[r] if x["name"].startswith(k)]
    if c:
        c.sort(key=lambda x:x["name"]); print(c[-1]["udid"]); sys.stderr.write("runtime %s device %s\n" % (r, c[-1]["name"])); break
')
echo "Using simulator $UDID"

if [ ! -d build/Build/Products/Debug-iphonesimulator/Folio.app ]; then
  xcodebuild -project Folio.xcodeproj -scheme Folio -configuration Debug -sdk iphonesimulator \
    -destination "id=$UDID" -derivedDataPath build -skipMacroValidation -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO build-for-testing 2>&1 | tee build.log | grep -E "error:|BUILD (SUCCEEDED|FAILED)|TEST BUILD (SUCCEEDED|FAILED)" || true
  grep -qE "(BUILD|TEST BUILD) SUCCEEDED" build.log || { echo "::error::Build failed"; grep -E "error:" build.log | sort -u | head -80 | sed 's/^/::error::/'; exit 1; }
fi

APP=build/Build/Products/Debug-iphonesimulator/Folio.app
BID=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$APP/Info.plist")

xcrun simctl boot "$UDID" || true
xcrun simctl bootstatus "$UDID" -b
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 || true
xcrun simctl uninstall "$UDID" "$BID" 2>/dev/null || true
xcrun simctl install "$UDID" "$APP"
xcrun simctl ui "$UDID" appearance light
SHOTS=shots/$KIND
mkdir -p "$SHOTS"

DATA=$(xcrun simctl get_app_container "$UDID" "$BID" data)
mkdir -p "$DATA/Documents/SelfTest"
cp testbooks/* "$DATA/Documents/SelfTest/"
mkdir -p "$DATA/Documents/SelfTestFolder"
cp scripts/test-audio/* "$DATA/Documents/SelfTestFolder/"

xcrun simctl launch --terminate-running-process "$UDID" "$BID" -FolioSelfTest
LAST=""
for i in $(seq 1 2400); do
  if [ -f "$DATA/Documents/selftest.json" ]; then
    STAGE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("stage",""))' "$DATA/Documents/selftest.json" 2>/dev/null || true)
    if [ -n "$STAGE" ] && [ "$STAGE" != "$LAST" ]; then
      LAST=$STAGE
      echo "stage: $STAGE"
      case "$STAGE" in starting|done) ;; *) xcrun simctl io "$UDID" screenshot "$SHOTS/$STAGE.png" >/dev/null 2>&1 || true; printf '%s' "$STAGE" > "$DATA/Documents/shot-ack.txt" ;; esac
      [ "$STAGE" = "done" ] && break
    fi
  fi
  if [ $((i % 12)) -eq 0 ] && ! pgrep -f "Folio.app/Folio" >/dev/null && { sleep 3; ! pgrep -f "Folio.app/Folio" >/dev/null; }; then
    echo "::error::Folio stopped unexpectedly during the self-test (stage: $LAST)"
    sleep 25
    CRASH=$(find ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports -name '*.ips' -mmin -10 2>/dev/null | xargs ls -t 2>/dev/null | head -1)
    echo "crash report: ${CRASH:-none found}"
    if [ -n "$CRASH" ]; then
      cp "$CRASH" "$SHOTS/crash.ips"
      python3 - "$CRASH" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
head, _, body = raw.partition("\n")
try:
    d = json.loads(body)
except Exception:
    print(raw[:4000]); sys.exit()
print("::error::crash " + json.dumps(d.get("exception")) + " " + str(d.get("termination", ""))[:300])
imgs = d.get("usedImages", [])
for t in d.get("threads", []):
    if t.get("triggered"):
        for f in t.get("frames", [])[:30]:
            img = imgs[f.get("imageIndex", 0)].get("name", "?") if imgs else "?"
            print("::notice::frame %s %s +%s" % (img, f.get("symbol", "?"), f.get("symbolLocation", "")))
PY
    fi
    xcrun simctl spawn "$UDID" log show --last 3m --style compact --predicate 'process == "Folio"' 2>/dev/null | tail -60 | sed 's/^/::notice::log /'
    break
  fi
  sleep 0.25
done

if [ -f "$DATA/Documents/selftest.json" ]; then
  cp "$DATA/Documents/selftest.json" "$SHOTS/selftest.json"
  python3 - "$SHOTS/selftest.json" <<'PY' || FAILED=1
import json, sys
d = json.load(open(sys.argv[1]))
for b in d.get("books", []):
    print("::notice::" + json.dumps(b)[:2500])
for f in d.get("failures", []):
    print("::error::" + f[:900])
print("::notice::search hits: %s, passed: %s, stage: %s" % (d.get("searchHits"), d.get("passed"), d.get("stage")))
sys.exit(0 if d.get("passed") else 1)
PY
else
  echo "::error::Self-test produced no result"
  exit 1
fi

# Real finger swipes and taps on the reading screen.
echo "--- Swipe tests ---"
set +e
TEST_RUNNER_SHOTS_DIR="$PWD/$SHOTS" xcodebuild test-without-building -project Folio.xcodeproj -scheme Folio \
  -destination "id=$UDID" -derivedDataPath build -resultBundlePath "build/ui-$KIND.xcresult" 2>&1 | tee "ui-$KIND.log" | grep -E "error:|XCTAssert|failed|passed|Test Case" | head -60
UI=${PIPESTATUS[0]}
set -e
grep -E "error: -\[" "ui-$KIND.log" | sed 's/^/::error::/' | head -20 || true
[ "$UI" = 0 ] || { echo "::error::Swipe tests failed on $KIND"; FAILED=1; }

# Library screenshots in dark mode too (the self-test has filled the library).
xcrun simctl ui "$UDID" appearance dark
xcrun simctl launch --terminate-running-process "$UDID" "$BID"
sleep 5
xcrun simctl io "$UDID" screenshot "$SHOTS/library-dark.png" >/dev/null
xcrun simctl terminate "$UDID" "$BID" || true
xcrun simctl shutdown "$UDID" || true
ls -la "$SHOTS"
[ -z "$FAILED" ] || exit 1
