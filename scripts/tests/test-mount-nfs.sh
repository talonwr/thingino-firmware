#!/bin/sh
# Functional test for overlay/etc/network/if-up.d/mount_nfs and
# if-post-down.d/umount_nfs with mocked jct, ip, mount, mountpoint,
# logger, setsid and sleep. No network, NFS server or root needed.
#
# Usage: scripts/tests/test-mount-nfs.sh [shell]   (default: sh)
# Run it under every POSIX shell you have (dash, bash, busybox ash).
set -u
WT="$(cd "$(dirname "$0")/../.." && pwd)"
SH="${1:-sh}"
UP=$WT/overlay/etc/network/if-up.d/mount_nfs
DOWN=$WT/overlay/etc/network/if-post-down.d/umount_nfs
T=$(mktemp -d "${TMPDIR:-/tmp}/mount-nfs-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0

mkdir -p "$T/bin"

# jct <file> get <key>: values come from a key=value file
cat >"$T/bin/jct" <<'EOF'
#!/bin/sh
[ "$2" = get ] || exit 1
v=$(sed -n "s/^$3=//p" "$1" 2>/dev/null)
[ -n "$v" ] || exit 1
printf '%s\n' "$v"
EOF

cat >"$T/bin/ip" <<'EOF'
#!/bin/sh
echo "ip $*" >>"$STATE/calls"
[ ! -f "$STATE/noroute" ]
EOF

# mount fails while $STATE/fails > 0, decrementing it each time
cat >"$T/bin/mount" <<'EOF'
#!/bin/sh
echo "mount $*" >>"$STATE/calls"
n=$(cat "$STATE/fails" 2>/dev/null || echo 0)
if [ "$n" -gt 0 ]; then
	echo $((n - 1)) >"$STATE/fails"
	echo "mount: mounting srv:/x on /mnt/nfs failed: Connection refused" >&2
	exit 255
fi
touch "$STATE/mounted"
EOF

cat >"$T/bin/umount" <<'EOF'
#!/bin/sh
echo "umount $*" >>"$STATE/calls"
rm -f "$STATE/mounted"
EOF

cat >"$T/bin/mountpoint" <<'EOF'
#!/bin/sh
[ -f "$STATE/mounted" ]
EOF

cat >"$T/bin/logger" <<'EOF'
#!/bin/sh
shift 2
echo "$*" >>"$STATE/log"
EOF

cat >"$T/bin/setsid" <<'EOF'
#!/bin/sh
echo "setsid $*" >>"$STATE/calls"
exec "$@"
EOF

# sleep records the delay; $STATE/slowsleep makes it really wait
cat >"$T/bin/sleep" <<'EOF'
#!/bin/sh
echo "$1" >>"$STATE/sleeps"
[ -f "$STATE/slowsleep" ] && exec /bin/sleep 30
exit 0
EOF

chmod +x "$T"/bin/*

# The hooks re-exec "$0", so run copies whose shebang is the shell
# under test.
for f in "$UP" "$DOWN"; do
	{
		echo "#!$(command -v "$SH")"
		tail -n +2 "$f"
	} >"$T/$(basename "$f")"
	chmod +x "$T/$(basename "$f")"
done

STATE=$T/state
export STATE
export PATH="$T/bin:$PATH"
export NFS_MOUNT=$T/mnt
export NFS_RETRY_PID=$T/state/mount_nfs.pid
export CONFIG_FILE=$T/thingino.json

reset() {
	rm -rf "$STATE" "$T/mnt"
	mkdir -p "$STATE"
	: >"$STATE/calls"
	: >"$STATE/log"
	: >"$STATE/sleeps"
	printf 'nfs_share=srv:/x\n' >"$CONFIG_FILE"
}

# wait for the background retry loop to finish (pid file removed)
wait_loop() {
	i=0
	while [ -f "$NFS_RETRY_PID" ] && [ "$i" -lt 100 ]; do
		/bin/sleep 0.1
		i=$((i + 1))
	done
	/bin/sleep 0.2
}

ok() {
	if eval "$2"; then
		PASS=$((PASS + 1))
		echo "PASS: $1"
	else
		FAIL=$((FAIL + 1))
		echo "FAIL: $1"
		sed 's/^/    calls: /' "$STATE/calls"
		sed 's/^/    log:   /' "$STATE/log"
		sed 's/^/    sleep: /' "$STATE/sleeps"
	fi
}

count() {
	grep -c "$1" "$2" 2>/dev/null || true
}

echo "== shell: $SH"

# 1. No share configured: nothing happens.
reset
: >"$CONFIG_FILE"
"$T/mount_nfs"
ok "no share: exit 0 without mounting" '[ "$(count "^mount " "$STATE/calls")" = 0 ] && [ ! -f "$NFS_RETRY_PID" ]'

# 2. First attempt succeeds: no retry loop.
reset
"$T/mount_nfs"
wait_loop
ok "mounted on first attempt" '[ -f "$STATE/mounted" ]'
ok "no retry loop after success" '[ "$(count setsid "$STATE/calls")" = 0 ] && [ ! -s "$STATE/sleeps" ]'
ok "hard mount options kept" 'grep -q "mount -o nolock,hard,timeo=30,retrans=2 srv:/x $NFS_MOUNT" "$STATE/calls"'

# 3. Already mounted: no new mount.
reset
mkdir -p "$NFS_MOUNT"
touch "$STATE/mounted"
"$T/mount_nfs"
ok "already mounted: no mount call" '[ "$(count "^mount " "$STATE/calls")" = 0 ]'

# 4. Server not routable: hook does nothing (secondary link case).
reset
touch "$STATE/noroute"
"$T/mount_nfs"
ok "no route: no mount, no retry" '[ "$(count "^mount " "$STATE/calls")" = 0 ] && [ "$(count setsid "$STATE/calls")" = 0 ]'

# 5. Fails 3 times, then the background loop mounts it with backoff.
reset
echo 3 >"$STATE/fails"
start=$(date +%s)
"$T/mount_nfs"
end=$(date +%s)
ok "hook returns at once (does not block ifup)" '[ $((end - start)) -le 1 ]'
wait_loop
ok "retry loop mounted the share" '[ -f "$STATE/mounted" ]'
ok "4 mount attempts in total" '[ "$(count "^mount " "$STATE/calls")" = 4 ]'
ok "backoff 10 20 40" '[ "$(tr "\n" " " <"$STATE/sleeps")" = "10 20 40 " ]'
ok "mount stderr is logged" 'grep -q "Failed to mount srv:/x on $NFS_MOUNT: mount: .*Connection refused" "$STATE/log"'
ok "success is logged" 'grep -q "Mounted srv:/x on $NFS_MOUNT after 3 retries" "$STATE/log"'
ok "pid file cleaned up" '[ ! -f "$NFS_RETRY_PID" ]'

# 6. Backoff is capped, and nfs_retry_count limits the attempts.
reset
echo 100 >"$STATE/fails"
printf 'nfs_share=srv:/x\nnfs_retry_delay=5\nnfs_retry_max_delay=30\nnfs_retry_count=6\n' >"$CONFIG_FILE"
"$T/mount_nfs"
wait_loop
ok "capped backoff 5 10 20 30 30 30" '[ "$(tr "\n" " " <"$STATE/sleeps")" = "5 10 20 30 30 30 " ]'
ok "gives up after nfs_retry_count" 'grep -q "Giving up on $NFS_MOUNT after 6 retries" "$STATE/log" && [ ! -f "$STATE/mounted" ]'

# 7. Bad knob values fall back to the defaults.
reset
echo 2 >"$STATE/fails"
printf 'nfs_share=srv:/x\nnfs_retry_delay=abc\nnfs_retry_count=-3\n' >"$CONFIG_FILE"
"$T/mount_nfs"
wait_loop
ok "invalid knobs use defaults" '[ "$(tr "\n" " " <"$STATE/sleeps")" = "10 20 " ] && [ -f "$STATE/mounted" ]'

# 8. Clearing nfs_share stops the loop.
reset
echo 100 >"$STATE/fails"
"$T/mount_nfs"
: >"$CONFIG_FILE"
wait_loop
ok "cleared share ends the loop" '[ ! -f "$NFS_RETRY_PID" ] && [ "$(count "^mount " "$STATE/calls")" = 1 ]'

# 9. A second interface coming up does not start a second loop,
#    and if-post-down stops the loop.
reset
echo 100 >"$STATE/fails"
touch "$STATE/slowsleep"
"$T/mount_nfs"
/bin/sleep 0.3
"$T/mount_nfs"
ok "single retry loop" '[ "$(count setsid "$STATE/calls")" = 1 ]'
pid=$(cat "$NFS_RETRY_PID" 2>/dev/null)
"$T/umount_nfs"
/bin/sleep 0.5
ok "if-post-down stops the retry loop" '[ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null && [ ! -f "$NFS_RETRY_PID" ]'

# 10. if-post-down still unmounts a mounted share.
reset
touch "$STATE/mounted"
"$T/umount_nfs"
ok "if-post-down unmounts" 'grep -q "umount -l $NFS_MOUNT" "$STATE/calls"'

# 11. An old loop that exits late must not delete a newer loop's pid file.
reset
echo 100 >"$STATE/fails"
touch "$STATE/slowsleep"
"$T/mount_nfs" --retry &
old=$!
/bin/sleep 0.3
echo 99999 >"$NFS_RETRY_PID"
kill "$old"
/bin/sleep 0.5
ok "old loop exits on TERM" '! kill -0 "$old" 2>/dev/null'
ok "newer pid file is kept" '[ "$(cat "$NFS_RETRY_PID" 2>/dev/null)" = 99999 ]'

echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
