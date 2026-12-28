#!/usr/bin/env bash
# The test dedicated to the idempotence of mkfs.pgfs with names that contain upper-case letters
#
# The contract: even with an upper-case letter in the schema name or the prefix, mkfs without `--clean` succeeds
# however many times it is run and recreates nothing (v0.2.4). Up to v0.2.3 the second run failed (exit 1): mkfs
# issues the names without quoting them, so PostgreSQL folds them to lower case when creating, but the "is it
# already there" check looked for the name as it was passed (with its upper case), saw "missing", and tried to
# create it once more.
#
# **This script creates three dedicated schemas (an upper-case schema name, an upper-case prefix and a lower-case control) inside the database the settings file points at** (without `--clean`).
# The schemas are **left in place and reused by the next run** (so that no DROP is issued on a shared database).
# The first run also goes through "mkfs from nothing"; from the second run on it is "already there" from the start.
# Either way mkfs is run twice inside this script, so what is to be seen (mkfs when it is already there) is always exercised.
#
# Usage:
#   PGFS_PSQL=/usr/local/pgsql/bin/psql bash tests/linux/mkfscase.sh
#
# Environment variables:
#   PGFS_SETTING_FILE   the settings file the connection is read from (default $HOME/pgfs_test.toml). Only connection is used
#   MOUNT_ROOT          the mount target (default $HOME/mnt/pgfs_case)
#   PGFS_BIN            the directory holding the binaries (default ./bin/Debug)
#   PGFS_PSQL / PSQL    the psql command (**required**)
#   PGFS_MKFS_OPTS      options to add to mkfs (for example --citus)
#   TEST_FILTER         run only the tests whose name contains this string
#
# Exit codes: 0 = everything passed / 1 = something failed / 2 = a prerequisite is missing

set -u

SETTING_FILE="${PGFS_SETTING_FILE:-$HOME/pgfs_test.toml}"
MNT="${MOUNT_ROOT:-$HOME/mnt/pgfs_case}"
BIN="${PGFS_BIN:-./bin/Debug}"
PSQL_BIN="${PGFS_PSQL:-${PSQL:-psql}}"
MKFS_OPTS="${PGFS_MKFS_OPTS:-}"
FILTER="${TEST_FILTER:-}"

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
pg_field() { echo "$CONN" | tr ';' '\n' | grep -i "^$1=" | head -1 | cut -d= -f2-; }
export PGPASSWORD="$(pg_field Password)"
q() { "$PSQL_BIN" -h "$(pg_field Host)" -p "$(pg_field Port)" -U "$(pg_field Username)" -d "$(pg_field Database)" -qtA -c "$1" 2>/dev/null; }
if [ "$(q 'select 1')" != "1" ]; then echo "${RED}ERROR${NC}: cannot reach the database with psql (check PGFS_PSQL)"; exit 2; fi
for b in mount.pgfs mkfs.pgfs; do
	if [ ! -x "$BIN/$b" ]; then echo "${RED}ERROR${NC}: $BIN/$b is missing (check PGFS_BIN)"; exit 2; fi
done

TMP_DIR="$(mktemp -d)"
umount_fs() {
	local i=0
	while mountpoint -q "$MNT" 2>/dev/null && [ $i -lt 60 ]; do fusermount3 -u "$MNT" 2>/dev/null; sleep 0.5; i=$((i+1)); done
}
cleanup() { umount_fs; rm -rf "$TMP_DIR"; }
trap cleanup EXIT

# $1 = schema / $2 = prefix. **Neither `--clean` nor `--purge` is given.** The output is kept in $TMP_DIR/mkfs.log.
mkfs_once() {
	# shellcheck disable=SC2086
	"$BIN/mkfs.pgfs" -f "$TMP_DIR/pgfs.toml" --connection "$CONN" --schema "$1" --prefix "$2" --notify $MKFS_OPTS >"$TMP_DIR/mkfs.log" 2>&1
}
lower() { echo "$1" | tr 'A-Z' 'a-z'; }
# The number of tables, in the actual schema (the name folded to lower case), that start with the actual prefix (lower case as well).
table_count() { q "select count(*) from pg_tables where schemaname = '$(lower "$1")' and tablename like '$(lower "$2")%'" | head -1; }

# $1 = schema / $2 = prefix. Runs mkfs twice and checks that both succeed and that nothing was recreated or created twice.
check_idempotent() {
	local schema="$1" prefix="$2" rc first second
	mkfs_once "$schema" "$prefix"; rc=$?
	if [ "$rc" != "0" ]; then fail "the first mkfs exited $rc: $(grep -iE 'error|exception|Routine' "$TMP_DIR/mkfs.log" | head -2 | tr '\n' ' ')"; return 1; fi
	first=$(table_count "$schema" "$prefix")
	if [ "${first:-0}" -lt 7 ]; then fail "there are $first tables after mkfs (there should be 7 or more; the actual schema is $(lower "$schema"))"; return 1; fi
	# Put one marker row in. It disappears if the second run recreates the table.
	local inode="$(lower "$schema").$(lower "$prefix")inode"
	q "delete from $inode where parent_id = 0 and name = 'mkfscase_marker'" >/dev/null
	q "insert into $inode (parent_id, name, uname, gname, st_mode, created_by, updated_by) values (0, 'mkfscase_marker', 'mkfscase', 'mkfscase', 33188, 'mkfscase', 'mkfscase')" >/dev/null
	mkfs_once "$schema" "$prefix"; rc=$?
	if [ "$rc" != "0" ]; then
		fail "the second mkfs exited $rc (it took a name that already exists as missing and tried to create it): $(grep -iE 'error|exception|Routine' "$TMP_DIR/mkfs.log" | head -2 | tr '\n' ' ')"
		return 1
	fi
	second=$(table_count "$schema" "$prefix")
	if [ "$second" != "$first" ]; then fail "the number of tables changed on the second mkfs ($first -> $second)"; return 1; fi
	local marker; marker=$(q "select count(*) from $inode where parent_id = 0 and name = 'mkfscase_marker'" | head -1)
	q "delete from $inode where parent_id = 0 and name = 'mkfscase_marker'" >/dev/null
	if [ "$marker" != "1" ]; then fail "the inode table was recreated by the second mkfs ($marker marker rows)"; return 1; fi
	# No separate schema with the name still in upper case has been made (an implementation changed to quote the name when creating it gets 2 here).
	if [ "$(q "select count(*) from pg_namespace where lower(nspname) = '$(lower "$schema")'" | head -1)" != "1" ]; then
		fail "there is more than one schema of the same name differing only in case"; return 1
	fi
	# That file system can be mounted, read and written (the name mkfs looks at and the name mount looks at are the same).
	umount_fs; mkdir -p "$MNT"
	"$BIN/mount.pgfs" --connection "$CONN" --schema "$schema" --prefix "$prefix" --mount-point "$MNT" >/dev/null 2>&1
	local i=0; while [ $i -lt 100 ]; do mountpoint -q "$MNT" 2>/dev/null && break; sleep 0.1; i=$((i+1)); done
	if ! mountpoint -q "$MNT" 2>/dev/null; then fail "cannot mount the file system after mkfs was run twice"; return 1; fi
	printf 'body' > "$MNT/mkfscase.txt" 2>/dev/null
	local body; body=$(cat "$MNT/mkfscase.txt" 2>/dev/null); rm -f "$MNT/mkfscase.txt" 2>/dev/null
	umount_fs
	if [ "$body" != "body" ]; then fail "cannot read and write on the file system after mkfs was run twice ('$body')"; return 1; fi
	# The administrative command works with the same name too (as written, upper case included). For a while prune alone
	# quoted the names always, so with a name that has an upper-case letter the tables were not found and it failed with
	# exit 1. This is a dry run, so nothing is removed.
	"$BIN/pgfsctl" prune -c "$CONN" -s "$schema" -x "$prefix" > "$TMP_DIR/prune.log" 2>&1; rc=$?
	if [ "$rc" != "0" ]; then fail "pgfsctl prune (dry run) exited $rc: $(tail -1 "$TMP_DIR/prune.log")"; return 1; fi
	"$BIN/pgfsctl" status -c "$CONN" -s "$schema" -x "$prefix" > "$TMP_DIR/status.log" 2>&1; rc=$?
	if [ "$rc" != "0" ]; then fail "pgfsctl status exited $rc: $(tail -1 "$TMP_DIR/status.log")"; return 1; fi
	return 0
}

run() {
	local name="$1"
	if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then return; fi
	TOTAL=$((TOTAL+1)); CURRENT="$name"
	"$name"
}

# ===== tests =====

test_mkfs_twice_with_uppercase_schema() {
	# ★ **An upper-case letter in the schema name** (the schema actually made is the lower-case pgfscasetest).
	check_idempotent "PgfsCaseTest" "pgfs_" || return
	pass
}

test_mkfs_twice_with_uppercase_prefix() {
	# ★ **An upper-case letter in the prefix** (the tables actually made are the lower-case pgfs_inode and so on).
	check_idempotent "pgfs_casetest_prefix" "Pgfs_" || return
	pass
}

test_mkfs_twice_with_lowercase_names() {
	# The control: names in lower case only behave as before (the folding does not break a name that needs no folding).
	check_idempotent "pgfs_casetest_lower" "pgfs_" || return
	pass
}

# ===== run =====

echo "${BLUE}=== mkfs.pgfs identifier case tests ===${NC}"
echo ""

run test_mkfs_twice_with_uppercase_schema
run test_mkfs_twice_with_uppercase_prefix
run test_mkfs_twice_with_lowercase_names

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
