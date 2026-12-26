#!/usr/bin/env bash
# A test dedicated to the re-LISTEN of pgfs (NotifyChannel)
#
# The contract: when the LISTEN connection is cut and several attempts to re-establish it fail, LISTEN comes back
# without a remount once the database can be reached again (v0.2.3). Up to v0.2.2 a single failed attempt quietly
# ended the receive loop, and no notification arrived until a remount.
#
# To make the attempts fail, it **creates a database of its own** and has it refuse connections
# (`ALTER DATABASE ... ALLOW_CONNECTIONS false`). It does not touch a shared database.
#
# Usage:
#   PGFS_PSQL=/usr/local/pgsql/bin/psql bash tests/linux/notify.sh
#
# Environment variables:
#   PGFS_SETTING_FILE   The settings file to read the connection from (default $HOME/pgfs_test.toml). Only Host / Port /
#                       Username are used; Database is replaced with this script's own name (NOTIFY_DB)
#   NOTIFY_DB           The name of the dedicated database (default pgfs_notify_test). **It is DROPped at the start and
#                       at the end**, so do not give a name used for anything else
#   MOUNT_ROOT          Where to mount (default $HOME/mnt/pgfs_notify)
#   PGFS_BIN            The directory of the binaries (default ./bin/Debug)
#   PGFS_PSQL / PSQL    The actual path of psql (**required**. A non-interactive shell may not find the psql that is on
#                       the PATH of an interactive one)
#   TEST_FILTER         Run only the tests whose name contains this string
#
# Prerequisites: the connecting role can CREATE DATABASE, ALTER DATABASE and pg_terminate_backend (a superuser is assumed),
#       without a password (trust or ~/.pgpass). mkfs uses its default superuser connection (postgres / template1, with
#       Host and Port inherited from the connection string).
#
# Exit codes: 0 = all passed / 1 = some failed / 2 = a prerequisite is missing

set -u

SETTING_FILE="${PGFS_SETTING_FILE:-$HOME/pgfs_test.toml}"
NOTIFY_DB="${NOTIFY_DB:-pgfs_notify_test}"
MOUNT_ROOT="${MOUNT_ROOT:-$HOME/mnt/pgfs_notify}"
BIN="${PGFS_BIN:-./bin/Debug}"
PSQL_BIN="${PGFS_PSQL:-${PSQL:-psql}}"
FILTER="${TEST_FILTER:-}"
SCHEMA="pgfs_test"

if [ -t 1 ]; then
	RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'; NC=$'\033[0m'
else
	RED=''; GREEN=''; YELLOW=''; NC=''
fi

declare -i TOTAL=0 PASSED=0 FAILED=0 SKIPPED=0
declare -a FAILED_NAMES=()
CURRENT=""

pass() { PASSED=$((PASSED+1)); echo "${GREEN}PASS${NC}: $CURRENT"; }
fail() { FAILED=$((FAILED+1)); FAILED_NAMES+=("$CURRENT"); echo "${RED}FAIL${NC}: $CURRENT - $*"; }
skip() { SKIPPED=$((SKIPPED+1)); echo "${YELLOW}SKIP${NC}: $CURRENT - $*"; }

# ===== The connection =====

BASE_CONN=$(grep -E '^connection' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^connection *= *//; s/^"//; s/"$//')
pg_field() { echo "$BASE_CONN" | tr ';' '\n' | grep -i "^$1=" | head -1 | cut -d= -f2; }
PG_HOST="$(pg_field Host)"
PG_PORT="$(pg_field Port)"
PG_USER="$(pg_field Username)"
PG_MAINT_DB="$(pg_field Database)"
CONN="Host=$PG_HOST;Port=$PG_PORT;Username=$PG_USER;Database=$NOTIFY_DB"

# Operate from outside the dedicated database (from the one in the settings file): while ALLOW_CONNECTIONS is false the
# dedicated one cannot be entered.
sql() { "$PSQL_BIN" -h "$PG_HOST" -p "$PG_PORT" -U "$PG_USER" -d "$PG_MAINT_DB" -qtA -c "$1"; }

TMP_DIR="$(mktemp -d)"
TOML="$TMP_DIR/pgfs.toml"
LOG_DIR="$TMP_DIR/log"
mkdir -p "$LOG_DIR"

mount_pid() { pgrep -u "$(id -u)" -f "mount.pgfs --setting-file $TOML" | head -1; }

unmount_clean() {
	if mountpoint -q "$MOUNT_ROOT" 2>/dev/null; then
		fusermount3 -u "$MOUNT_ROOT" 2>/dev/null
	fi
	local i=0
	while [ $i -lt 50 ]; do
		[ -n "$(mount_pid)" ] || return 0
		sleep 0.1
		i=$((i+1))
	done
	return 0
}

drop_db() {
	sql "ALTER DATABASE \"$NOTIFY_DB\" WITH ALLOW_CONNECTIONS true" >/dev/null 2>&1
	sql "DROP DATABASE IF EXISTS \"$NOTIFY_DB\" WITH (FORCE)" >/dev/null 2>&1
}

cleanup() {
	unmount_clean
	drop_db
	rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# The number of sessions with a LISTEN (on the dedicated database).
listen_sessions() {
	sql "SELECT count(1) FROM pg_stat_activity WHERE datname = '$NOTIFY_DB' AND query LIKE 'LISTEN %'"
}

# Waits up to $1 seconds for a LISTEN session to appear. 0 when it does.
wait_listen() {
	local limit=$(( $1 * 10 )) i=0
	while [ $i -lt "$limit" ]; do
		[ "$(listen_sessions)" -ge 1 ] 2>/dev/null && return 0
		sleep 0.1
		i=$((i+1))
	done
	return 1
}

log_count() { cat "$LOG_DIR"/pgfs-*.log 2>/dev/null | grep -c -- "$1"; }

# ===== The tests =====

test_relisten_after_repeated_failures() {
	# ★ **LISTEN comes back once the database can be reached, even after 2 or more failed attempts** (v0.2.3).
	#   Refuse connections, then cut every session of the dedicated database, so that the attempts keep failing.
	#   The wait grows 2 -> 4 -> 8 seconds, so after 14 seconds 3 attempts have failed. Then allow connections again.
	#   On a build before the fix the receive loop ends at the first failure, so LISTEN does not come back and this fails.
	if ! wait_listen 10; then fail "there is no LISTEN session right after the mount"; return; fi
	sql "ALTER DATABASE \"$NOTIFY_DB\" WITH ALLOW_CONNECTIONS false" >/dev/null
	sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = '$NOTIFY_DB'" >/dev/null
	sleep 14
	if [ "$(listen_sessions)" != "0" ]; then fail "there is a LISTEN session although connections are refused (it was not cut)"; return; fi
	local failures
	failures=$(log_count "reconnect failed")
	if [ "$failures" -lt 2 ]; then fail "$failures failed attempts in the log (expected 2 or more; stopping at 1 is the behaviour before the fix)"; return; fi
	sql "ALTER DATABASE \"$NOTIFY_DB\" WITH ALLOW_CONNECTIONS true" >/dev/null
	# The next attempt is at most 16 seconds away (the 4th wait). Allow 40 seconds.
	if ! wait_listen 40; then fail "LISTEN did not come back within 40 seconds of allowing connections (the attempts have stopped)"; return; fi
	if [ "$(log_count "re-LISTEN")" -lt 1 ]; then fail "LISTEN came back but there is no re-LISTEN in the log"; return; fi
	pass
}

run() {
	local name="$1"
	if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then
		return
	fi
	CURRENT="$name"
	TOTAL=$((TOTAL+1))
	"$name"
}

# ===== Prerequisites and setup =====

if [ -z "$BASE_CONN" ]; then
	echo "${RED}Cannot read the connection string from the settings file${NC}: $SETTING_FILE" >&2
	exit 2
fi
if ! sql "SELECT 1" >/dev/null 2>&1; then
	echo "${RED}Cannot connect to the database with psql${NC} (pass the actual path of psql in PGFS_PSQL)" >&2
	exit 2
fi
if [ "$(sql "SELECT rolsuper FROM pg_roles WHERE rolname = current_user")" != "t" ]; then
	echo "${RED}The connecting role is not a superuser${NC} (needed to create the dedicated database and to refuse connections)" >&2
	exit 2
fi
if [ ! -x "$BIN/mount.pgfs" ] || [ ! -x "$BIN/mkfs.pgfs" ]; then
	echo "${RED}The binaries are missing${NC}: $BIN (run dotnet build pgfs.sln first)" >&2
	exit 2
fi

drop_db
mkdir -p "$MOUNT_ROOT"
if ! "$BIN/mkfs.pgfs" -f "$TOML" -c "$CONN" -s "$SCHEMA" -m "$MOUNT_ROOT" >"$TMP_DIR/mkfs.out" 2>&1; then
	echo "${RED}mkfs failed${NC} (output: $TMP_DIR/mkfs.out)" >&2
	tail -5 "$TMP_DIR/mkfs.out" >&2
	exit 2
fi
if ! "$BIN/mount.pgfs" --setting-file "$TOML" --log-output "daily:$LOG_DIR/pgfs-*.log" >/dev/null 2>&1; then
	echo "${RED}Could not mount${NC}" >&2
	exit 2
fi

echo "db      : $NOTIFY_DB (this script only; DROPped at the end)"
echo "mount   : $MOUNT_ROOT"
echo ""

run test_relisten_after_repeated_failures

echo ""
echo "==========================================="
echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped (out of $TOTAL)"
if [ $FAILED -gt 0 ]; then
	printf '%s\n' "${FAILED_NAMES[@]/#/  FAILED: }"
	exit 1
fi

# ===== Do not go green on zero tests =====
#
# See "Do not go green on zero tests" in tests/linux/README.md.
if [ $TOTAL -eq 0 ]; then
	echo "${RED}Not a single test ran${NC} (does TEST_FILTER='$FILTER' match nothing?)" >&2
	exit 1
fi
if [ $PASSED -eq 0 ]; then
	echo "${RED}Not a single test passed${NC} ($SKIPPED skipped = the environment is lacking, which is not a success)" >&2
	exit 1
fi
exit 0
