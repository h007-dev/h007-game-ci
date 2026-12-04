#!/usr/bin/env bash
# Drives the H007 game on a booted Android emulator and captures evidence.
# Usage: drive-game.sh <apk-file> [package-id]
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

adb shell getprop ro.product.cpu.abilist | tr -d '\r' | tee "$ART/abi.txt"
adb shell getprop ro.build.version.sdk | tr -d '\r' | tee "$ART/sdk.txt"
adb shell getprop ro.product.model | tr -d '\r' | tee "$ART/model.txt"

# Match his phone: 720x1600 at density 320
adb shell wm size 720x1600 | tee "$ART/wm_size.txt"
adb shell wm density 320 | tee -a "$ART/wm_size.txt"
W=720

# Arabic locale, best effort (needs a non-Play image)
if adb root >/dev/null 2>&1; then
  sleep 3
  adb shell setprop persist.sys.locale ar-EG
  adb shell setprop ctl.restart zygote
  sleep 12
  adb shell getprop persist.sys.locale | tr -d '\r' | tee "$ART/locale.txt"
else
  note "adb root unavailable, locale left as is"
fi

note "installing $APK"
adb install -r "$APK" > "$ART/install.txt" 2>&1
echo "install_exit=$?" | tee -a "$ART/install.txt"
adb shell pm path "$PKG" | tr -d '\r' | tee "$ART/pm_path.txt"
echo "installed=$(stamp)" >> "$ART/timeline.txt"

# ---- launch with the test hook, trying each documented form ---------------
try_launch() {
  local tag="$1"; shift
  adb logcat -c
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  sleep 1
  "$@" > "$ART/launch-$tag.txt" 2>&1
  sleep 18
  adb logcat -d > "$ART/logcat-$tag.txt" 2>&1
  if grep -q 'H007TEST' "$ART/logcat-$tag.txt"; then
    note "test hook active via $tag"
    echo "hook=$tag" >> "$ART/timeline.txt"
    return 0
  fi
  return 1
}

HOOK=no
if try_launch ez adb shell am start -n "$ACT" --ez h007test true; then HOOK=ez
elif try_launch es adb shell am start -n "$ACT" --es h007test 1; then HOOK=es
elif try_launch args adb shell am start -n "$ACT" --esa args --h007test; then HOOK=args
else
  note "hook not detected with intent extras, plain launch"
  adb logcat -c
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  sleep 1
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 > "$ART/launch-plain.txt" 2>&1
  sleep 18
  adb logcat -d > "$ART/logcat-plain.txt" 2>&1
  if grep -q 'H007TEST' "$ART/logcat-plain.txt"; then HOOK=plain; fi
fi

# ---- startup motion: sample frames over the first seconds ----------------
note "capturing startup frames"
for i in 1 2 3 4 5 6 7 8; do
  adb exec-out screencap -p > "$ART/1${i}-startup.png"
  sleep 1
done
adb exec-out screencap -p > "$ART/20-menu.png"
adb logcat -d > "$ART/21-logcat-menu.txt" 2>&1
grep 'H007TEST' "$ART/21-logcat-menu.txt" | tail -60 > "$ART/22-h007test-menu.txt"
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
    nums = re.findall(r'-?\d+', line.split("TILE", 1)[1])
    if len(nums) < 4:
        continue
    tid = nums[0]
    x, y, w, h = (int(n) for n in nums[1:5])
    tail = line.split("TILE", 1)[1]
    cm = re.search(r'(?:color|col|c)=([A-Za-z0-9_#]+)', tail)
    colour = cm.group(1) if cm else (re.findall(r'#?[A-Za-z]{3,}', tail) or ["?"])[0]
    tiles[tid] = (x, y, w, h, colour)
order = list(tiles.items())
by = {}
for tid, t in order:
    by.setdefault(t[4], []).append((tid, t))
pair = None
for colour, group in by.items():
    if len(group) >= 2:
        pair = (group[0], group[1])
        break
if pair:
    for tid, t in pair:
        cx = int((t[0] + t[2] / 2) * scale)
        cy = int((t[1] + t[3] / 2) * scale)
        print(f"{cx} {cy}  # tile {tid} colour {t[4]}")
    # a mismatching pair, if a third colour exists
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
done < "$ART/taps.txt"
sleep 2
adb exec-out screencap -p > "$ART/40-after-taps.png"
adb logcat -d > "$ART/41-logcat-after.txt" 2>&1
grep 'H007TEST' "$ART/41-logcat-after.txt" | grep -E 'MATCH|MISMATCH|SELECT|DESELECT|FPS' | tail -40 > "$ART/42-match-lines.txt"
cat "$ART/42-match-lines.txt"

# ---- settings and versus: best-effort taps, screenshots for review -------
note "capturing current screen state"
adb exec-out screencap -p > "$ART/50-state.png"
adb shell dumpsys window | grep -E 'mCurrentFocus' | tr -d '\r' | tee "$ART/51-focus.txt"

adb shell dumpsys gfxinfo "$PKG" > "$ART/60-gfxinfo.txt" 2>&1
adb logcat -d > "$ART/61-logcat-final.txt" 2>&1
grep 'H007TEST' "$ART/61-logcat-final.txt" | tail -120 > "$ART/62-h007test-final.txt"
adb exec-out screencap -p > "$ART/99-final.png"

T1=$(date +%s)
echo "end=$(stamp)" >> "$ART/timeline.txt"
echo "wall_seconds=$((T1 - T0))" | tee -a "$ART/timeline.txt"
ls -la "$ART" | tee "$ART/manifest.txt"
note "done"
