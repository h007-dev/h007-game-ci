#!/usr/bin/env bash
# Drives the installed game on a booted Android emulator and captures evidence.
# Usage: drive-game.sh <apk-file> [package-id]
# Runs inside reactivecircus/android-emulator-runner, so adb is already pointed
# at the emulator. Writes everything into ./artifacts.
set -uo pipefail

APK="${1:-app.apk}"
PKG="${2:-com.connectplus.game}"
ART="artifacts"
mkdir -p "$ART"
note() { echo "[drive] $*"; }
stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

T0=$(date +%s)
echo "start=$(stamp)" > "$ART/timeline.txt"

# ---- device identity -------------------------------------------------------
adb shell getprop ro.product.cpu.abilist | tr -d '\r' | tee "$ART/abi.txt"
adb shell getprop ro.build.version.sdk | tr -d '\r' | tee "$ART/sdk.txt"
adb shell getprop ro.product.model | tr -d '\r' | tee "$ART/model.txt"

# ---- match his screen: 720x1600 -------------------------------------------
adb shell wm size 720x1600 | tee "$ART/wm_size.txt"
adb shell wm density 320 | tee -a "$ART/wm_size.txt"
W=720; H=1600

# ---- Arabic locale (best effort; needs a non-Play image) -------------------
if adb root >/dev/null 2>&1; then
  sleep 3
  adb shell setprop persist.sys.locale ar-EG
  adb shell setprop ctl.restart zygote
  sleep 12
  adb shell getprop persist.sys.locale | tr -d '\r' | tee "$ART/locale.txt"
else
  note "adb root unavailable, leaving device locale as is"
fi

# ---- install --------------------------------------------------------------
note "installing $APK"
adb install -r "$APK" > "$ART/install.txt" 2>&1
INSTALL_RC=$?
echo "install_exit=$INSTALL_RC" | tee -a "$ART/install.txt"
adb shell pm path "$PKG" | tr -d '\r' | tee "$ART/pm_path.txt"

# ---- launch ---------------------------------------------------------------
adb logcat -c
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 > "$ART/launch.txt" 2>&1
sleep 30
adb shell dumpsys window | grep -E 'mCurrentFocus|mFocusedApp' | tr -d '\r' | tee "$ART/focus.txt"
adb exec-out screencap -p > "$ART/01-launch.png"
adb logcat -d -v time > "$ART/02-logcat-launch.txt"
echo "launched=$(stamp)" >> "$ART/timeline.txt"

# ---- drive it -------------------------------------------------------------
# Preferred: the game logs its board so the script can tap two real matches.
# Expected line shape (see RUNBOOK): BOARD tile id=12 x=110 y=420 w=118 h=118 color=red
if grep -q 'BOARD tile' "$ART/02-logcat-launch.txt"; then
  note "board hook found, tapping a real matching pair"
  python3 - "$ART/02-logcat-launch.txt" > "$ART/taps.txt" <<'PY'
import re, sys
seen = {}
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.search(r'BOARD tile id=(\S+) x=(\d+) y=(\d+) w=(\d+) h=(\d+) color=(\S+)', line)
    if m:
        i, x, y, w, h, c = m.groups()
        seen[i] = (int(x), int(y), int(w), int(h), c)
tiles = list(seen.values())
by_color = {}
for t in tiles:
    by_color.setdefault(t[4], []).append(t)
for c, group in by_color.items():
    if len(group) >= 2:
        a, b = group[0], group[1]
        print(a[0] + a[2] // 2, a[1] + a[3] // 2)
        print(b[0] + b[2] // 2, b[1] + b[3] // 2)
        break
PY
  N=0
  while read -r X Y; do
    N=$((N + 1))
    note "tap $N at $X,$Y"
    adb shell input tap "$X" "$Y"
    sleep 2
    adb exec-out screencap -p > "$ART/10-tap${N}.png"
  done < "$ART/taps.txt"
  sleep 3
  adb exec-out screencap -p > "$ART/20-after-match.png"
  adb logcat -d -v time > "$ART/21-logcat-after.txt"
  grep -E 'MATCH|MISMATCH|score|Score' "$ART/21-logcat-after.txt" | tail -20 | tee "$ART/22-match-lines.txt"
else
  note "no BOARD hook in logcat, blind probe of four board positions"
  N=0
  for FX in 0.25 0.75; do
    for FY in 0.40 0.62; do
      N=$((N + 1))
      X=$(awk -v w=$W -v f=$FX 'BEGIN{printf "%d", w*f}')
      Y=$(awk -v h=$H -v f=$FY 'BEGIN{printf "%d", h*f}')
      note "probe $N at $X,$Y"
      adb shell input tap "$X" "$Y"
      sleep 2
      adb exec-out screencap -p > "$ART/11-probe${N}.png"
    done
  done
  adb logcat -d -v time > "$ART/21-logcat-after.txt"
fi

# ---- versus / overlay state ----------------------------------------------
# A screenshot while any "searching for opponent" overlay would be up, plus the
# activity and window stack, so we can see what is on top of the board.
adb shell dumpsys activity activities | grep -E 'ACTIVITY|mResumedActivity' | head -20 | tr -d '\r' | tee "$ART/30-activities.txt"

# ---- frame stats ----------------------------------------------------------
adb shell dumpsys gfxinfo "$PKG" > "$ART/40-gfxinfo.txt" 2>&1
adb shell dumpsys SurfaceFlinger --latency 2>/dev/null | head -40 | tr -d '\r' | tee "$ART/41-latency.txt"

# ---- godot's own log ------------------------------------------------------
adb logcat -d -s godot:V GodotEngine:V Godot:V > "$ART/50-godot-log.txt" 2>&1
adb exec-out screencap -p > "$ART/99-final.png"

T1=$(date +%s)
echo "end=$(stamp)" >> "$ART/timeline.txt"
echo "wall_seconds=$((T1 - T0))" | tee -a "$ART/timeline.txt"
ls -la "$ART" | tee "$ART/manifest.txt"
note "done"
