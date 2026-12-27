#!/usr/bin/env bash
# The test dedicated to upper and lower case in the name of the pgfs notification channel
#
# The contract: even with an upper-case letter in the schema name (or the prefix), change notifications from
# other mounts and control messages (the live application of `pgfsctl config set`) arrive (v0.2.4).
# Up to v0.2.3 the receiver wrote `LISTEN MyFS_pgfs_notify` without quoting the name, so PostgreSQL folded it to
# lower case, the destination no longer matched the sender's `pg_notify('MyFS_pgfs_notify', ...)`, and
# **not a single message arrived** (`pgfsctl status` kept showing `connected=yes`, leaving nothing to notice it by).
#
# **This script creates a dedicated schema inside the database the settings file points at** (mkfs when it is
# missing, without `--clean`). The schema is **left in place and reused by the next run** (so that no DROP is
# issued on a shared database). All the tests touch is the `casetest` directory of that file system.
#
# Usage:
#   PGFS_PSQL=/usr/local/pgsql/bin/psql bash tests/linux/notifycase.sh
#
# Environment variables:
#   PGFS_SETTING_FILE   the settings file the connection is read from (default $HOME/pgfs_test.toml). Only connection is used
#   CASE_SCHEMA         the name of the dedicated schema (default PgfsCaseTest). **It must contain an upper-case letter** (exit 2 otherwise)
#   MOUNT_ROOT          mount A (default $HOME/mnt/pgfs_case)
#   MOUNT_ROOT2         mount B (default $HOME/mnt/pgfs_case2)
#   PGFS_BIN            the directory holding the binaries (default ./bin/Debug)
#   PGFS_PSQL / PSQL    the psql command (**required**)
#   TEST_FILTER         run only the tests whose name contains this string
#
# Exit codes: 0 = everything passed / 1 = something failed / 2 = a prerequisite is missing

set -u

SETTING_FILE="${PGFS_SETTING_FILE:-$HOME/pgfs_test.toml}"
SCHEMA="${CASE_SCHEMA:-PgfsCaseTest}"
PREFIX="pgfs_"
MOUNT_A="${MOUNT_ROOT:-$HOME/mnt/pgfs_case}"
MOUNT_B="${MOUNT_ROOT2:-$HOME/mnt/pgfs_case2}"
BIN="${PGFS_BIN:-./bin/Debug}"
PSQL_BIN="${PGFS_PSQL:-${PSQL:-psql}}"
FILTER="${TEST_FILTER:-}"
A="$MOUNT_A/casetest"
B="$MOUNT_B/casetest"
WAIT_MAX="${PGFS_XC_WAIT:-10}"

if [ -t 1 ]; then
	RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'; BLUE=$'\033[0;34m'; NC=$'\033[0m'
else
	RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
fi

declare -i TOTAL=0 PASSED=0 FAILED=0 SKIPPED=0
declare -a FAILED_NAMES=()
CURRENT=""

pass() { PASSED=$((PASSED+1)); echo "${GREEN}PASS${NC}: $CURRENT"; }
fail() { FAILED=$((FAILED+1)); FAILED_NAMES+=("$CURRENT"); echo "${RED}FAIL${NC}: $CURRENT - $*"; }
skip() { SKIPPED=$((SKIPPED+1)); echo "${YELLOW}SKIP${NC}: $CURRENT - $*"; }

# ===== prerequisites =====

CONN=$(grep -E '^connection' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^connection *= *//; s/^"//; s/"$//')
if [ -z "$CONN" ]; then echo "${RED}ERROR${NC}: cannot read connection from $SETTING_FILE"; exit 2; fi
case "$CONN" in
	postgres://*|postgresql://*) echo "${RED}ERROR${NC}: a connection in URL form cannot be read (write it as Host=...;Database=...)"; exit 2 ;;
esac
# With a name that has no upper-case letter it passes even before the fix (no detection power).
if [ "$SCHEMA" = "$(echo "$SCHEMA" | tr 'A-Z' 'a-z')" ]; then
	echo "${RED}ERROR${NC}: CASE_SCHEMA ($SCHEMA) has no upper-case letter"; exit 2
fi
pg_field() { echo "$CONN" | tr ';' '\n' | grep -i "^$1=" | head -1 | cut -d= -f2-; }
export PGPASSWORD="$(pg_field Password)"
q() { "$PSQL_BIN" -h "$(pg_field Host)" -p "$(pg_field Port)" -U "$(pg_field Username)" -d "$(pg_field Database)" -qtA -c "$1" 2>/dev/null; }
if [ "$(q 'select 1')" != "1" ]; then echo "${RED}ERROR${NC}: cannot reach the database with psql (check PGFS_PSQL)"; exit 2; fi
for b in mount.pgfs mkfs.pgfs pgfsctl; do
	if [ ! -x "$BIN/$b" ]; then echo "${RED}ERROR${NC}: $BIN/$b is missing (check PGFS_BIN)"; exit 2; fi
done

# ===== the dedicated schema (created when missing, never dropped) =====

# mkfs issues CREATE SCHEMA without quoting the name, so the schema actually made is in lower case. The name in the
# settings (with its upper-case letters) is used as it is, and the upper case stays in the channel name too. It is not
# created when it is already there (mkfs up to v0.2.3 failed the second time with a name in upper case).
SCHEMA_LOWER="$(echo "$SCHEMA" | tr 'A-Z' 'a-z')"
TMP_DIR="$(mktemp -d)"
if [ "$(q "select count(1) from pg_namespace where nspname in ('$SCHEMA', '$SCHEMA_LOWER')")" = "0" ]; then
	if ! "$BIN/mkfs.pgfs" -f "$TMP_DIR/pgfs.toml" --connection "$CONN" --schema "$SCHEMA" --prefix "$PREFIX" --notify >"$TMP_DIR/mkfs.log" 2>&1; then
		echo "${RED}ERROR${NC}: cannot mkfs the dedicated schema $SCHEMA:"; tail -5 "$TMP_DIR/mkfs.log"; rm -rf "$TMP_DIR"; exit 2
	fi
fi

# ===== mount operations =====

mount_pids() {
	local p
	for p in $(pgrep -u "$(id -u)" -x mount.pgfs); do
		if tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | grep -qxF -e "$MOUNT_A" -e "$MOUNT_B"; then echo "$p"; fi
	done
}
umount_all() {
	local i=0 m
	while [ $i -lt 300 ]; do
		if [ $((i % 10)) -eq 0 ]; then
			for m in "$MOUNT_A" "$MOUNT_B"; do mountpoint -q "$m" 2>/dev/null && fusermount3 -u "$m" 2>/dev/null; done
		fi
		[ -z "$(mount_pids)" ] && return 0
		sleep 0.1; i=$((i+1))
	done
	return 1
}
mount_one() {
	mkdir -p "$1" 2>/dev/null
	"$BIN/mount.pgfs" --connection "$CONN" --schema "$SCHEMA" --prefix "$PREFIX" --notify --mount-point "$1" >/dev/null 2>&1
	local i=0
	while [ $i -lt 100 ]; do mountpoint -q "$1" 2>/dev/null && return 0; sleep 0.1; i=$((i+1)); done
	return 1
}
cleanup() {
	if mountpoint -q "$MOUNT_A" 2>/dev/null; then rm -rf "$A" 2>/dev/null; fi
	umount_all
	rm -rf "$TMP_DIR"
}
trap cleanup EXIT

wait_until() {
	local deadline=$(( $(date +%s) + WAIT_MAX ))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		if eval "$1"; then return 0; fi
		sleep 0.1
	done
	return 1
}

# Prints, one per line, the value of a setting in the snapshots of the two live mounts (an empty line when the key is missing).
# A snapshot is only written on each heartbeat (30 seconds), so have one written with a ping before calling this.
live_config_values() {
	"$BIN/pgfsctl" status --json -c "$CONN" -s "$SCHEMA" -x "$PREFIX" 2>/dev/null | python3 -c "
import json, sys
key, pids = sys.argv[1], set(int(p) for p in sys.argv[2:])
def find(node):
    if isinstance(node, dict):
        if isinstance(node.get('config'), dict): return node['config']
        for v in node.values():
            r = find(v)
            if r is not None: return r
    if isinstance(node, list):
        for v in node:
            r = find(v)
            if r is not None: return r
    return None
for row in json.load(sys.stdin).get('mounts', {}).get('rows', []):
    if row.get('pid') not in pids: continue
    cfg = find(row) or {}
    print(cfg.get(key, ''))
" "$1" $(mount_pids)
}
# The ping of the control NOTIFY. **The name is passed with its upper case as it is, the same as the sender (pg_notify) does.**
ping_mounts() { q "select pg_notify('${SCHEMA}_${PREFIX}notify', '{\"s\":\"casetest0\",\"c\":\"ping\"}')" >/dev/null; }

run() {
	local name="$1"
	if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then return; fi
	TOTAL=$((TOTAL+1)); CURRENT="$name"
	"$name"
}

# ===== tests =====

test_case_change_notification_reaches_other_mount() {
	# ★ **An overwrite on A makes B drop its cache.** When the notification does not arrive, B keeps returning what it read.
	#   Seeing the creation is not enough (a name B does not know yet shows up by asking the database, notification or not).
	printf 'first' > "$A/f.txt" || { fail "create on A"; return; }
	wait_until '[ "$(cat "$B/f.txt" 2>/dev/null)" = "first" ]' || { fail "the created file is not visible from B (a precondition)"; return; }
	printf 'second-longer' > "$A/f.txt" || { fail "overwrite on A"; return; }
	if ! wait_until '[ "$(cat "$B/f.txt" 2>/dev/null)" = "second-longer" ]'; then
		fail "B still returns the old content after $WAIT_MAX seconds ('$(cat "$B/f.txt" 2>/dev/null)') = the change notification does not arrive"
		return
	fi
	# The other direction (B -> A) is checked too. It makes an implementation that fixed only one side fail.
	rm "$B/f.txt" || { fail "delete on B"; return; }
	wait_until '[ ! -e "$A/f.txt" ]' || { fail "it is still there on A after $WAIT_MAX seconds = the change notification from B to A does not arrive"; return; }
	pass
}

test_case_config_set_reaches_running_mounts() {
	# ★ **The live application of `pgfsctl config set` reaches both of the two running mounts.**
	#   `mount.negative_cache_ttl_ms` is a field applied by notification alone (it is not saved to the database), so the
	#   value does not change unless it arrives.
	local key="mount.negative_cache_ttl_ms" want="1234" before after
	ping_mounts; sleep 0.5
	before="$(live_config_values "$key" | sort -u | tr '\n' ' ')"
	if [ "$before" != "0 " ]; then fail "precondition: $key of the two mounts is not 0 ('$before' - the ping does not arrive, or the value of the previous run is left)"; return; fi
	"$BIN/pgfsctl" config set "$key" "$want" -c "$CONN" -s "$SCHEMA" -x "$PREFIX" >/dev/null 2>&1 || { fail "pgfsctl config set"; return; }
	sleep 0.5; ping_mounts; sleep 0.5
	after="$(live_config_values "$key" | tr '\n' ' ')"
	"$BIN/pgfsctl" config set "$key" 0 -c "$CONN" -s "$SCHEMA" -x "$PREFIX" >/dev/null 2>&1
	if [ "$after" != "$want $want " ]; then fail "config set does not reach the two mounts (the values in the snapshots: '$after' / expected '$want $want ')"; return; fi
	pass
}

# ===== run =====

echo "${BLUE}=== pgfs notify channel case tests ===${NC}"
echo "Schema:  $SCHEMA (channel ${SCHEMA}_${PREFIX}notify)"
echo "Mounts:  $MOUNT_A / $MOUNT_B"
echo ""

umount_all
mount_one "$MOUNT_A" || { echo "${RED}ERROR${NC}: cannot mount A"; exit 2; }
mount_one "$MOUNT_B" || { echo "${RED}ERROR${NC}: cannot mount B"; exit 2; }
if [ "$(mount_pids | wc -l)" != "2" ]; then echo "${RED}ERROR${NC}: the mounts of this script do not come to 2"; exit 2; fi
rm -rf "$A" 2>/dev/null; mkdir -p "$A" || { echo "${RED}ERROR${NC}: cannot create $A"; exit 2; }
wait_until '[ -d "$B" ]' || { echo "${RED}ERROR${NC}: $A is not visible from B"; exit 2; }

run test_case_change_notification_reaches_other_mount
run test_case_config_set_reaches_running_mounts

echo ""
echo "${BLUE}===========================================${NC}"
echo "Results: ${GREEN}$PASSED passed${NC}, ${RED}$FAILED failed${NC}, ${YELLOW}$SKIPPED skipped${NC} (out of $TOTAL)"
if [ $FAILED -gt 0 ]; then
	echo "${RED}Failed tests:${NC}"
	for name in "${FAILED_NAMES[@]}"; do echo "  - $name"; done
	exit 1
fi
if [ "$TOTAL" -eq 0 ]; then echo "${RED}ERROR${NC}: not a single test ran (check TEST_FILTER)"; exit 2; fi
exit 0
