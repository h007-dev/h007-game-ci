#!/usr/bin/env bash
# Drives the H007 game on a booted Android emulator and captures evidence.
# Usage: drive-game.sh <apk-file> [package-id]
# Test hook: file /data/data/<pkg>/files/h007_test.flag (contents starting with
# "low" forces low quality), or intent extras, or five taps on the build line.
set -uo pipefail

APK="${1:-app.apk}"
PKG="${2:-com.connectplus.game}"
ACT="$PKG/com.godot.game.GodotApp"
ART="artifacts"
mkdir -p "$ART"
note() { echo "[drive] $*"; }
stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
T0=$(date +%s)
echo "start=$(stamp)" > "$ART/timeline.txt"

adb wait-for-device
adb shell getprop ro.product.cpu.abilist | tr -d '\r' | tee "$ART/abi.txt"
adb shell getprop ro.build.version.sdk | tr -d '\r' | tee "$ART/sdk.txt"
adb shell getprop ro.product.model | tr -d '\r' | tee "$ART/model.txt"

# root first: needed for the hook flag file and the locale
ROOT=no
if adb root >/dev/null 2>&1; then
  sleep 3; adb wait-for-device; ROOT=yes
fi
echo "adb_root=$ROOT" | tee "$ART/root.txt"

# Match his phone: 720x1600 at density 320
adb shell wm size reset >/dev/null 2>&1; adb shell wm size 2>&1 | tr -d '\r' > "$ART/wm_size.txt"; adb shell wm size 720x1600 2>&1 | tr -d '\r' | tee "$ART/wm_size.txt"
adb shell wm density 320 2>&1 | tr -d '\r' | tee -a "$ART/wm_size.txt"
adb shell wm size 2>&1 | tr -d '\r' | tee -a "$ART/wm_size.txt"
W=$(adb shell wm size 2>/dev/null | tr -d '\r' | grep -E 'Override|Physical' | tail -1 | grep -oE '[0-9]+x' | tr -d x | head -1)
W=${W:-720}
echo "layout_width=$W" | tee -a "$ART/wm_size.txt"

# Arabic locale, best effort
if [ "$ROOT" = yes ]; then
  adb shell setprop persist.sys.locale ar-EG
  adb shell setprop ctl.restart zygote
  sleep 12; adb wait-for-device
fi
adb shell getprop persist.sys.locale | tr -d '\r' | tee "$ART/locale.txt"

note "installing $APK"
adb install -r "$APK" > "$ART/install.txt" 2>&1
echo "install_exit=$?" | tee -a "$ART/install.txt"
adb shell pm path "$PKG" | tr -d '\r' | tee "$ART/pm_path.txt"
echo "installed=$(stamp)" >> "$ART/timeline.txt"

# ---- arm the test hook by flag file --------------------------------------
printf 'low\n' > "$ART/h007_test.flag"
adb push "$ART/h007_test.flag" /data/local/tmp/h007_test.flag >/dev/null 2>&1
if [ "$ROOT" = yes ]; then
  adb shell "mkdir -p /data/data/$PKG/files && cp /data/local/tmp/h007_test.flag /data/data/$PKG/files/h007_test.flag && chown \$(stat -c %u:%g /data/data/$PKG) /data/data/$PKG/files/h007_test.flag" 2>&1 | tee "$ART/flag-push.txt"
  adb shell "ls -l /data/data/$PKG/files/" 2>&1 | tr -d '\r' | tee -a "$ART/flag-push.txt"
else
  adb shell "run-as $PKG sh -c 'mkdir -p files' 2>/dev/null" >/dev/null 2>&1
  cat "$ART/h007_test.flag" | adb shell "run-as $PKG sh -c 'cat > files/h007_test.flag'" 2>&1 | tee "$ART/flag-push.txt"
  adb shell "run-as $PKG ls -l files" 2>&1 | tr -d '\r' | tee -a "$ART/flag-push.txt"
fi

# ---- launch --------------------------------------------------------------
launch() {
  local tag="$1"; shift
  adb logcat -c
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  sleep 1
  "$@" > "$ART/launch-$tag.txt" 2>&1
  sleep 20
  adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' | tr -d '\r' | tee "$ART/focus-$tag.txt"
  adb logcat -d > "$ART/logcat-$tag.txt" 2>&1
  grep 'H007TEST' "$ART/logcat-$tag.txt" > "$ART/h007test-$tag.txt" 2>/dev/null
  local n; n=$(wc -l < "$ART/h007test-$tag.txt" 2>/dev/null || echo 0)
  note "hook lines after launch ($tag): $n"
  echo "hook_$tag=$n" >> "$ART/timeline.txt"
}

note "launching"
launch plain adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1
if [ "$(wc -l < "$ART/h007test-plain.txt" 2>/dev/null || echo 0)" -eq 0 ]; then
  launch ez adb shell am start -n "$ACT" --ez h007test true
fi
if [ "$(wc -l < "$ART/h007test-ez.txt" 2>/dev/null || echo 0)" -eq 0 ]; then
  launch args adb shell am start -n "$ACT" --esa args --h007test
fi

# ---- startup motion ------------------------------------------------------
note "capturing startup frames"
for i in 1 2 3 4 5 6 7 8 9 10; do
  adb exec-out screencap -p > "$ART/1${i}-startup.png"
  sleep 1
done
adb exec-out screencap -p > "$ART/20-menu.png"
adb logcat -d > "$ART/21-logcat-menu.txt" 2>&1
grep 'H007TEST' "$ART/21-logcat-menu.txt" | tail -80 > "$ART/22-h007test-menu.txt"
echo "menu=$(stamp)" >> "$ART/timeline.txt"

# ---- board, two-tap match, mismatch --------------------------------------
python3 - "$ART/21-logcat-menu.txt" "$W" > "$ART/taps.txt" <<'PY'
import re, sys
log, W = sys.argv[1], int(sys.argv[2])
scale = W / 412.0
tiles = {}
for line in open(log, encoding="utf-8", errors="replace"):
    if "H007TEST" not in line or "TILE" not in line:
        continue
    tail = line.split("TILE", 1)[1]
    nums = re.findall(r'-?\d+', tail)
    if len(nums) < 4:
        continue
    tid = nums[0]
    x, y, w, h = (int(n) for n in nums[1:5])
    cm = re.search(r'(?:color|col|c)=([A-Za-z0-9_#]+)', tail)
    colour = cm.group(1) if cm else (re.findall(r'#?[A-Za-z]{3,}', tail) or ["?"])[0]
    tiles[tid] = (x, y, w, h, colour)
by = {}
for tid, t in tiles.items():
    by.setdefault(t[4], []).append((tid, t))
pair = None
for colour, group in by.items():
    if len(group) >= 2:
        pair = (group[0], group[1]); break
if pair:
    for tid, t in pair:
        print(f"{int((t[0] + t[2] / 2) * scale)} {int((t[1] + t[3] / 2) * scale)}  # match tile {tid} colour {t[4]}")
    others = [g for c, g in by.items() if g and c != pair[0][1][4]]
    if len(others) >= 2:
        a, b = others[0][0], others[1][0]
        print(f"{int((a[1][0]+a[1][2]/2)*scale)} {int((a[1][1]+a[1][3]/2)*scale)}  # mismatch tile {a[0]}")
        print(f"{int((b[1][0]+b[1][2]/2)*scale)} {int((b[1][1]+b[1][3]/2)*scale)}  # mismatch tile {b[0]}")
PY
grep -c '#' "$ART/taps.txt" 2>/dev/null | tee "$ART/taps-count.txt"
cat "$ART/taps.txt"

N=0
while read -r X Y _; do
  case "${X:-}" in ''|'#'*) continue;; esac
  N=$((N + 1))
  note "tap $N at $X,$Y"
  adb shell input tap "$X" "$Y" < /dev/null
  sleep 2
  adb exec-out screencap -p < /dev/null > "$ART/3${N}-tap.png"
  adb logcat -d > "$ART/3${N}-logcat.txt" 2>&1
  grep 'H007TEST' "$ART/3${N}-logcat.txt" | tail -20 > "$ART/3${N}-h007test.txt"
done < "$ART/taps.txt"
sleep 2
adb exec-out screencap -p > "$ART/40-after-taps.png"
adb logcat -d > "$ART/41-logcat-after.txt" 2>&1
grep 'H007TEST' "$ART/41-logcat-after.txt" | grep -E 'MATCH|MISMATCH|SELECT|DESELECT|FPS|MODE|OVERLAY' | tail -60 > "$ART/42-match-lines.txt"
cat "$ART/42-match-lines.txt"

# ---- settings / versus: best-effort taps, screenshots for review ---------
note "screen state"
adb exec-out screencap -p > "$ART/50-state.png"
adb shell dumpsys window | grep -E 'mCurrentFocus' | tr -d '\r' | tee "$ART/51-focus.txt"
adb shell dumpsys gfxinfo "$PKG" > "$ART/60-gfxinfo.txt" 2>&1
adb logcat -d > "$ART/61-logcat-final.txt" 2>&1
grep 'H007TEST' "$ART/61-logcat-final.txt" | tail -150 > "$ART/62-h007test-final.txt"
adb exec-out screencap -p > "$ART/99-final.png"

# ---- second pass: default quality (flag removed) -------------------------
if [ "$ROOT" = yes ]; then
  adb shell "rm -f /data/data/$PKG/files/h007_test.flag"
  launch defaultq adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1
  sleep 5
  for i in 1 2 3; do adb exec-out screencap -p > "$ART/7${i}-default.png"; sleep 2; done
  adb logcat -d > "$ART/75-logcat-default.txt" 2>&1
  grep 'H007TEST' "$ART/75-logcat-default.txt" | tail -60 > "$ART/76-h007test-default.txt"
fi

T1=$(date +%s)
echo "end=$(stamp)" >> "$ART/timeline.txt"
echo "wall_seconds=$((T1 - T0))" | tee -a "$ART/timeline.txt"
ls -la "$ART" | tee "$ART/manifest.txt"
note "done"
