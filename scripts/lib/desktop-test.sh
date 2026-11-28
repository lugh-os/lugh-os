# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Helpers for scripts/test-desktop.sh (sourced; expects ROOT, SHOTS, LOGS,
# SERIAL, QMP, AGENT, VNC, keep and qemu_pid to be set by the caller).
# Guest commands are single-quoted on purpose: they expand in the guest.
# shellcheck disable=SC2016,SC2154,SC2034

log()  { printf 'test-desktop: %s\n' "$*" >&2; }
die()  { printf 'test-desktop: error: %s\n' "$*" >&2; exit 2; }

vm()  { python3 "$ROOT/scripts/lib/vm.py" --qmp "$QMP" --agent "$AGENT" --vnc "$VNC" "$@"; }
# g <command>: run as root in the guest.  gu <command>: as the desktop user.
g()   { vm run --timeout "${GT:-40}" "$1"; }
gu()  { g "as-user $(printf '%q' "$1")"; }
key() { vm key "$@"; }
shot() { vm shot "$SHOTS/$1" && log "  screenshot out/vm-shots/$1"; }
now_ms() { date +%s%3N; }
# secs_since <ms>: seconds since a now_ms timestamp, one decimal.
secs_since() { awk -v ms=$(( $(now_ms) - $1 )) 'BEGIN { printf "%.1f", ms / 1000 }'; }

# shellcheck disable=SC2329  # called from the traps in test-desktop.sh
stop_vm() {
  ((keep)) && return 0
  [[ -n "$qemu_pid" ]] || return 0
  vm quit >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do kill -0 "$qemu_pid" 2>/dev/null || break; sleep 0.1; done
  kill -KILL "$qemu_pid" 2>/dev/null || true
  wait "$qemu_pid" 2>/dev/null || true
  qemu_pid=""
}

# --- results --------------------------------------------------------------------
names=() results=() details=()
failed=0
record() { # record <name> <pass|FAIL|skip> <detail>
  names+=("$1"); results+=("$2"); details+=("${3:-}")
  [[ "$2" == FAIL ]] && failed=1
  log "$(printf '%-34s %-4s %s' "$1" "$2" "${3:-}")"
}
# check <name> <detail-on-pass> <command...>: pass when the command succeeds.
check() {
  local name="$1" detail="$2" out; shift 2
  if out="$("$@" 2>&1)"; then record "$name" pass "$detail"
  else record "$name" FAIL "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"; fi
}

# marker_count <text>: how often a marker is in the serial log so far.
marker_count() { grep -ac "$1" "$SERIAL" 2>/dev/null || true; }
# wait_marker <text> <count> <timeout s>
wait_marker() {
  local deadline=$(( $(date +%s) + $3 ))
  while (( $(marker_count "$1") < $2 )); do
    (( $(date +%s) < deadline )) || return 1
    if [[ -n "$qemu_pid" ]] && ! kill -0 "$qemu_pid" 2>/dev/null; then return 1; fi
    sleep 0.5
  done
}
# wait_guest <timeout s> <command>: until the guest command succeeds.
wait_guest() {
  local deadline=$(( $(date +%s) + $1 ))
  until g "$2" >/dev/null 2>&1; do
    (( $(date +%s) < deadline )) || return 1
    sleep 0.5
  done
}
layer_mapped() { gu 'hyprctl layers' | grep -q "namespace: $1\b"; }
layer_gone()   { ! layer_mapped "$1"; }
# wait_layer <namespace> <mapped|gone> [timeout s]
wait_layer() {
  local deadline=$(( $(date +%s) + ${3:-8} ))
  while :; do
    if [[ "$2" == mapped ]]; then layer_mapped "$1" && return 0; else layer_gone "$1" && return 0; fi
    (( $(date +%s) < deadline )) || return 1
    sleep 0.4
  done
}
# expect_layer <step> <namespace> <mapped|gone> <fail detail> [timeout s]
expect_layer() {
  if wait_layer "$2" "$3" "${5:-8}"; then record "$1" pass ""; else record "$1" FAIL "$4"; fi
}
# has_hyprbars: the title-bar plugin is loaded in the session.
has_hyprbars() { gu 'hyprctl plugin list' 2>/dev/null | grep -qi hyprbars; }

# active_ws: id of the focused workspace.
active_ws() { gu 'hyprctl -j activeworkspace' | tr -d '\r' | python3 -c 'import json,sys; t=sys.stdin.read(); print(json.loads(t[t.index("{"):t.rindex("}")+1])["id"])'; }
# win_fits <class regex> [title regex]: the newest matching window lies inside
# its monitor's usable area (monitor minus the reserved panel strip, with room
# for a server-side title bar above it when it has one). Prints the geometry.
# shellcheck disable=SC2329  # run through check()
win_fits() {
  local json
  json="$(gu 'hyprctl -j monitors; echo @@SPLIT@@; hyprctl -j clients; echo @@SPLIT@@; hyprctl -j layers; echo @@SPLIT@@; hyprctl plugin list 2>/dev/null')" || { echo "hyprctl failed"; return 1; }
  python3 - "$1" "${2:-.}" "$json" <<'PY'
import json, re, sys
cls, title, raw = sys.argv[1], sys.argv[2], sys.argv[3].replace("\r", "")
mons, clients, layers, plugins = raw.split("@@SPLIT@@")[:4]
mons, clients, layers = json.loads(mons), json.loads(clients), json.loads(layers)
win = [c for c in clients if re.search(cls, c.get("class", ""), re.I) and re.search(title, c.get("title", ""), re.I) and c.get("mapped", True)]
if not win:
    print(f"no window of class {cls}"); sys.exit(1)
c = min(win, key=lambda c: c.get("focusHistoryID", 99))
m = next(m for m in mons if m["id"] == c["monitor"])
s = m.get("scale", 1) or 1
lw, lh = m["width"] / s, m["height"] / s
if m.get("transform", 0) % 2: lw, lh = lh, lw
l, t, r, b = m.get("reserved", [0, 0, 0, 0])
x0, y0, x1, y1 = m["x"] + l, m["y"] + t, m["x"] + lw - r, m["y"] + lh - b
# the panel's own layer: its top edge (the reserved strip is what Hyprland uses)
dock = [v for mon in layers.values() for lvl in mon["levels"].values() for v in lvl if v.get("namespace") == "lugh-dock"]
bar = 26 if "hyprbars" in plugins else 0
(x, y), (w, h) = c["at"], c["size"]
print(f"{c['class']} at {x},{y} size {w}x{h}; usable {x0:.0f},{y0:.0f}-{x1:.0f},{y1:.0f} (reserved {l},{t},{r},{b}); "
      f"panel layer {[(d['x'], d['y'], d['w'], d['h']) for d in dock]}; floating {c.get('floating')}")
ok = x >= x0 - 1 and y - bar >= y0 - 1 and x + w <= x1 + 1 and y + h <= y1 + 1 and b > 0
sys.exit(0 if ok else 1)
PY
}

collect_logs() {
  GT=60 g 'journalctl -b --no-pager -o short-monotonic' >"$LOGS/journal.log" 2>&1 || true
  GT=60 gu 'journalctl --user -b -u lugh-shell --no-pager -o short-monotonic' >"$LOGS/lugh-shell.log" 2>&1 || true
  GT=60 g 'journalctl -b -u greetd --no-pager -o short-monotonic' >"$LOGS/greeter.log" 2>&1 || true
  GT=60 g 'journalctl -b -t lugh-hyprland -t lugh-session --no-pager -o short-monotonic' >"$LOGS/hyprland-journal.log" 2>&1 || true
  gu 'cat "$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/hyprland.log"' >"$LOGS/hyprland.log" 2>&1 || true
  g 'systemctl --failed --no-pager; echo; loginctl list-sessions --no-pager; echo; free -m; echo; dpkg-query -W hyprland lugh-shell lugh-greeter lugh-session greetd cage' >"$LOGS/system.txt" 2>&1 || true
}

locked() { gu 'hyprctl layers | grep -q "namespace: lugh-lock"'; }
# kill_shell: SIGKILL lugh-shell, print the ms until the new shell's first frame.
kill_shell() {
  GT=40 g 't0=$(cut -d" " -f1 /proc/uptime)
as-user "systemctl --user kill -s KILL lugh-shell.service"
for i in $(seq 150); do
  t1=$(journalctl -b -t lugh-shell -o short-monotonic --no-pager -g "LUGH-MARK: session-ready" | tail -n1 | sed "s/^\[ *\([0-9.]*\)\].*/\1/")
  if awk -v a="$t0" -v b="${t1:-0}" "BEGIN { exit !(b > a) }"; then
    awk -v a="$t0" -v b="$t1" "BEGIN { printf \"%d\\n\", (b - a) * 1000 }"; exit 0
  fi
  sleep 0.1
done
exit 1' | tr -d '\r' | tail -n1
}
