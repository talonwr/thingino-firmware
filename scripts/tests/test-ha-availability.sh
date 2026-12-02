#!/bin/sh
# Functional test for the availability re-assert in
# package/thingino-ha/files/ha-daemon (+ ha_pub_online in ha-common).
# Runs the real ha-daemon and ha-common with mocked ha-state, ha-commands,
# ha-discovery, ha-mqtt-pubd, mosquitto_pub, jct and a fast sleep.
# No broker, camera or root needed.
#
# Usage: scripts/tests/test-ha-availability.sh [shell]   (default: sh)
set -u
WT="$(cd "$(dirname "$0")/../.." && pwd)"
SH="${1:-sh}"
FILES=$WT/package/thingino-ha/files
T=$(mktemp -d "${TMPDIR:-/tmp}/ha-avail-test.XXXXXX")
PASS=0
FAIL=0

cleanup_test() {
	pkill -f "$T/" 2>/dev/null
	rm -rf "$T"
}
trap cleanup_test EXIT

mkdir -p "$T/bin" "$T/tmp" "$T/run"
STATE=$T/state
export STATE

# Both publish paths append to one log so ordering can be checked.
cat >"$T/bin/ha-mqtt-pubd" <<'EOF'
#!/bin/sh
while IFS="	" read -r retain topic file; do
	printf 'fifo %s %s %s\n' "$retain" "$topic" "$(cat "$file")" >>"$STATE/pub"
	rm -f "$file"
done <"$1"
EOF

cat >"$T/bin/mosquitto_pub" <<'EOF'
#!/bin/sh
r=0 t= m=
while [ $# -gt 0 ]; do
	case "$1" in
		-r) r=1 ;;
		-t) t=$2; shift ;;
		-m) m=$2; shift ;;
	esac
	shift
done
printf 'direct %s %s %s\n' "$r" "$t" "$m" >>"$STATE/pub"
EOF

# ha-state: count polls, stop the daemon at poll $STOP_AT.
cat >"$T/bin/ha-state" <<'EOF'
#!/bin/sh
[ "${1:-}" = force ] && exit 0
echo poll >>"$STATE/polls"
n=$(wc -l <"$STATE/polls")
[ "$n" -ge "$STOP_AT" ] && kill -TERM "$PPID"
exit 0
EOF

cat >"$T/bin/ha-commands" <<'EOF'
#!/bin/sh
exec /bin/sleep 1000
EOF

cat >"$T/bin/ha-discovery" <<'EOF'
#!/bin/sh
exit 0
EOF

# jct <file> get <key>: values come from a key=value file
cat >"$T/bin/jct" <<'EOF'
#!/bin/sh
v=$(sed -n "s/^$3=//p" "$1" 2>/dev/null)
[ -n "$v" ] || exit 1
printf '%s\n' "$v"
EOF

cat >"$T/bin/sleep" <<'EOF'
#!/bin/sh
exec /bin/sleep 0.02
EOF

cat >"$T/bin/timeout" <<'EOF'
#!/bin/sh
shift
exec "$@"
EOF

cat >"$T/bin/killall" <<EOF
#!/bin/sh
pkill -f "$T/bin/ha-mqtt-pubd"
exit 0
EOF

cat >"$T/bin/usleep" <<'EOF'
#!/bin/sh
exit 0
EOF

chmod +x "$T"/bin/*

{
	echo "#!$(command -v "$SH")"
	tail -n +2 "$FILES/ha-daemon"
} | sed "s|/usr/share/ha-common|$T/ha-common|; s|/run/ha|$T/run|g; s|/tmp/|$T/tmp/|g" >"$T/ha-daemon"
chmod +x "$T/ha-daemon"
sed "s|/run/ha|$T/run|g; s|/tmp/|$T/tmp/|g" "$FILES/ha-common" >"$T/ha-common"

export PATH="$T/bin:$PATH"
export HA_CONFIG_FILE=$T/thingino.json
export HA_CAMERA_ID=cam1
export HA_CAMERA_IP=192.0.2.10

ok() {
	if eval "$2"; then
		PASS=$((PASS + 1))
		echo "PASS: $1"
	else
		FAIL=$((FAIL + 1))
		echo "FAIL: $1"
		sed 's/^/    pub: /' "$STATE/pub"
	fi
}

avail() {
	grep -c "^$1 1 cameras/cam1/status $2\$" "$STATE/pub" 2>/dev/null || true
}

# run_daemon <polls before stop> <config lines>
run_daemon() {
	rm -rf "$STATE" "$T/run" "$T/tmp"
	mkdir -p "$STATE" "$T/run" "$T/tmp"
	: >"$STATE/pub"
	: >"$STATE/polls"
	STOP_AT=$1
	export STOP_AT
	shift
	printf '%s\n' "ha.mqtt.host=broker" "ha.enable_live_view=false" "$@" >"$HA_CONFIG_FILE"
	"$T/ha-daemon" >/dev/null 2>&1 &
	dpid=$!
	i=0
	while kill -0 "$dpid" 2>/dev/null && [ "$i" -lt 200 ]; do
		/bin/sleep 0.1
		i=$((i + 1))
	done
	kill -0 "$dpid" 2>/dev/null && kill -9 "$dpid"
	/bin/sleep 0.2
}

echo "== shell: $SH"

# 1. Default 15 s polls: 'online' every 4th poll, retained, via ha-mqtt-pubd.
run_daemon 14
ok "daemon ran 14 polls" '[ "$(wc -l <"$STATE/polls")" -eq 14 ]'
ok "online re-asserted 3 times in 14 polls (every 60 s)" '[ "$(avail fifo online)" = 3 ]'
ok "re-assert goes through ha-mqtt-pubd, not mosquitto_pub" '[ "$(avail direct online)" = 0 ]'
ok "clean stop publishes retained offline" '[ "$(avail direct offline)" = 1 ]'
ok "offline is the last availability message" 'grep "cameras/cam1/status" "$STATE/pub" | tail -1 | grep -q " offline$"'

# 2. A state_interval above 60 s re-asserts on every poll.
run_daemon 4 "ha.state_interval=90"
ok "state_interval 90: online on each of the first 3 polls" '[ "$(avail fifo online)" = 3 ]'
ok "state_interval 90: offline last" 'grep "cameras/cam1/status" "$STATE/pub" | tail -1 | grep -q " offline$"'

# 3. Stopping before a minute has passed: no re-assert yet.
run_daemon 3
ok "under 60 s: no re-assert" '[ "$(avail fifo online)" = 0 ] && [ "$(avail direct offline)" = 1 ]'

echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
