#!/bin/sh
# Functional test for package/thingino-motors/files/ptz_set_home, the
# command behind ONVIF SetHomePosition. Runs the real ptz_presets against
# a temporary thingino.json with a mocked motors binary.
#
# Needs a host build of jct (github.com/themactep/jct, `make`):
#   JCT=/path/to/jct scripts/tests/test-ptz-set-home.sh [shell]
set -u
WT="$(cd "$(dirname "$0")/../.." && pwd)"
SH="${1:-sh}"
JCT="${JCT:-$(command -v jct)}"
[ -x "$JCT" ] || {
	echo "jct not found: set JCT=/path/to/jct" >&2
	exit 2
}
FILES=$WT/package/thingino-motors/files
T=$(mktemp -d "${TMPDIR:-/tmp}/ptz-set-home-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
CONF=$T/thingino.json
PASS=0
FAIL=0

mkdir -p "$T/bin"
ln -s "$JCT" "$T/bin/jct"

cat >"$T/bin/motors" <<'EOF'
#!/bin/sh
[ "$1" = -p ] && cat "$POSFILE"
EOF

cat >"$T/bin/logger" <<'EOF'
#!/bin/sh
shift 2
echo "$*" >>"$LOGFILE"
EOF
chmod +x "$T/bin/motors" "$T/bin/logger"

for f in ptz_presets ptz_set_home; do
	{
		echo "#!$(command -v "$SH")"
		tail -n +2 "$FILES/$f" | sed "s|/etc/thingino.json|$CONF|g; s|/etc/ptz_presets.conf|$T/none.conf|g"
	} >"$T/bin/$f"
	chmod +x "$T/bin/$f"
done

POSFILE=$T/pos
LOGFILE=$T/log
export POSFILE LOGFILE
export PATH="$T/bin:$PATH"

ok() {
	if eval "$2"; then
		PASS=$((PASS + 1))
		echo "PASS: $1"
	else
		FAIL=$((FAIL + 1))
		echo "FAIL: $1"
		sed 's/^/    conf: /' "$CONF"
	fi
}

get() {
	jct "$CONF" get "$1" 2>/dev/null
}

echo "== shell: $SH"

# 1. No presets yet: creates id 0 "Home" at the current position.
echo '{"motors":{"steps_pan":4000,"presets":[]}}' >"$CONF"
echo "1200,800" >"$POSFILE"
: >"$LOGFILE"
ptz_set_home
rc=$?
ok "no presets: exit 0" '[ "$rc" = 0 ]'
ok "no presets: home created as id 0" '[ "$(get motors.presets.0.id)" = 0 ] && [ "$(get motors.presets.0.description)" = Home ]'
ok "no presets: coordinates stored" '[ "$(get motors.presets.0.x)" = 1200 ] && [ "$(get motors.presets.0.y)" = 800 ]'
ok "other motors keys kept" '[ "$(get motors.steps_pan)" = 4000 ]'
ok "logged" 'grep -q "Home position set to 1200,800" "$LOGFILE"'

# 2. Existing presets: the first one moves, keeps its id and name,
#    the others are untouched and the order is kept.
cat >"$CONF" <<'EOF'
{"motors":{"presets":[{"id":3,"description":"Door","x":10,"y":20},{"id":0,"description":"Window","x":30,"y":40}]}}
EOF
echo "2500,1500" >"$POSFILE"
ptz_set_home
rc=$?
ok "existing: exit 0" '[ "$rc" = 0 ]'
ok "existing: first preset moved" '[ "$(get motors.presets.0.x)" = 2500 ] && [ "$(get motors.presets.0.y)" = 1500 ]'
ok "existing: first keeps id and name" '[ "$(get motors.presets.0.id)" = 3 ] && [ "$(get motors.presets.0.description)" = Door ]'
ok "existing: second preset untouched" '[ "$(get motors.presets.1.id)" = 0 ] && [ "$(get motors.presets.1.x)" = 30 ] && [ "$(get motors.presets.1.y)" = 40 ]'
ok "existing: no preset added" '[ -z "$(get motors.presets.2.id)" ]'

# 3. motors -p failing or returning junk: error, config unchanged.
before=$(cat "$CONF")
for bad in "" "abc" "12," ",34" "-5,10"; do
	echo "$bad" >"$POSFILE"
	ptz_set_home 2>/dev/null
	rc=$?
	ok "bad position '$bad' rejected" '[ "$rc" != 0 ] && [ "$(cat "$CONF")" = "$before" ]'
done

# 4. motors -p may print extra fields; only x,y are used.
echo "100,200,0" >"$POSFILE"
ptz_set_home
ok "extra fields ignored" '[ "$(get motors.presets.0.x)" = 100 ] && [ "$(get motors.presets.0.y)" = 200 ]'

echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
