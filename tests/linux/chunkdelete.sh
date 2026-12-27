#!/usr/bin/env bash
# A test dedicated to removing and truncating large files in pgfs
#
# The contract: the statements that remove chunks (unlink, truncation to length 0, truncation to something smaller) do not
# grow with the size of the file. A statement never runs past the command timeout of Npgsql, gets cancelled and leaves the
# file behind with an I/O error (v0.2.3). Up to v0.2.2 a single DELETE removed everything.
#
# To reproduce a slow disk, a trigger that "waits 0.1 seconds per removed row" is put on data_chunk **for the duration of
# the test only**, and the mount uses a connection string with a Command Timeout of 5 seconds. Removing a 64-chunk file in
# one statement takes 6.4 seconds and is cancelled; in ranges of 32 chunks each statement takes 3.2 seconds and fits.
#
# Usage:
#   PGFS_PSQL=/usr/local/pgsql/bin/psql bash tests/linux/chunkdelete.sh
#
# Environment variables:
#   PGFS_SETTING_FILE   The settings file (default $HOME/pgfs_test.toml). The mount uses a copy with Command Timeout added
#                       to the connection string
#   MOUNT_ROOT          Where to mount (default $HOME/mnt/pgfs)
#   PGFS_BIN            The directory of the binaries (default ./bin/Debug)
#   PGFS_PSQL / PSQL    The actual path of psql (**required**)
#   TEST_FILTER         Run only the tests whose name contains this string
#
# Prerequisites: the FS the settings file points to has been through mkfs and may be damaged (only what is under
#       MOUNT_ROOT/chunkdel is touched). While the test runs, DELETE on the data_chunk of that FS is slow (do not have
#       another mount on the same FS). The role can put a trigger on data_chunk (the owner of the table or a superuser).
#
# Exit codes: 0 = all passed / 1 = some failed / 2 = a prerequisite is missing

set -u

SETTING_FILE="${PGFS_SETTING_FILE:-$HOME/pgfs_test.toml}"
MOUNT_ROOT="${MOUNT_ROOT:-$HOME/mnt/pgfs}"
BIN="${PGFS_BIN:-./bin/Debug}"
PSQL_BIN="${PGFS_PSQL:-${PSQL:-psql}}"
FILTER="${TEST_FILTER:-}"
TEST_ROOT="$MOUNT_ROOT/chunkdel"
# The timeout of one statement and the wait per row (seconds). 64 chunks x 0.1 = 6.4 s > 5 s > 32 x 0.1 = 3.2 s.
CMD_TIMEOUT=5
ROW_SLEEP=0.1
FILE_MIB=64
# The position (MiB) of the end of the file with a hole. 1 MiB written at the 8 GiB position = a single chunk, number 8192.
SPARSE_SEEK_MIB=8192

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

CONN=$(grep -E '^connection' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^connection *= *//; s/^"//; s/"$//')
SCHEMA=$(grep -E '^schema' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^schema *= *//; s/^"//; s/"$//')
PREFIX=$(grep -E '^prefix' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^prefix *= *//; s/^"//; s/"$//')
SCHEMA="${SCHEMA:-public}"
PREFIX="${PREFIX:-pgfs_}"
pg_field() { echo "$CONN" | tr ';' '\n' | grep -i "^$1=" | head -1 | cut -d= -f2; }
sql() { "$PSQL_BIN" -h "$(pg_field Host)" -p "$(pg_field Port)" -U "$(pg_field Username)" -d "$(pg_field Database)" -qtA -c "$1"; }

CHUNK_TABLE="\"$SCHEMA\".\"${PREFIX}data_chunk\""
TRIGGER_FN="\"$SCHEMA\".pgfs_chunkdel_slow_delete"
# The table that counts the DELETE statements, and the per-statement trigger (for the test of a file with a hole).
STMT_TABLE="\"$SCHEMA\".pgfs_chunkdel_stmt"
STMT_FN="\"$SCHEMA\".pgfs_chunkdel_count_stmt"

TMP_DIR="$(mktemp -d)"
TOML="$TMP_DIR/pgfs.toml"

mount_pid() { pgrep -u "$(id -u)" -f "mount.pgfs --setting-file $TOML" | head -1; }

unmount_clean() {
	if mountpoint -q "$MOUNT_ROOT" 2>/dev/null; then
		fusermount3 -u "$MOUNT_ROOT" 2>/dev/null
	fi
	local i=0
	while [ $i -lt 100 ]; do
		[ -n "$(mount_pid)" ] || return 0
		sleep 0.1
		i=$((i+1))
	done
	return 0
}

remove_trigger() {
	sql "DROP TRIGGER IF EXISTS pgfs_chunkdel_slow_delete ON $CHUNK_TABLE" >/dev/null 2>&1
	sql "DROP FUNCTION IF EXISTS $TRIGGER_FN()" >/dev/null 2>&1
	sql "DROP TRIGGER IF EXISTS pgfs_chunkdel_count_stmt ON $CHUNK_TABLE" >/dev/null 2>&1
	sql "DROP FUNCTION IF EXISTS $STMT_FN()" >/dev/null 2>&1
	sql "DROP TABLE IF EXISTS $STMT_TABLE" >/dev/null 2>&1
}

cleanup() {
	remove_trigger
	rm -rf "$TEST_ROOT" 2>/dev/null
	unmount_clean
	rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# Writing is not affected by the trigger (it is on DELETE only), but remaking a file under the same name goes through the
# path that removes the old chunks and is slow. Each test uses a name of its own.
make_file() {
	dd if=/dev/urandom of="$1" bs=1M count="$FILE_MIB" conv=fsync status=none
}

chunks_of() {
	# The number of chunks of the data_id the file has. The st_ino of a file comes from the data_id, so look it up by the
	# parent directory (whose st_ino is the inode id) and the name.
	local dir_ino name
	dir_ino=$(stat -c %i "$(dirname "$1")" 2>/dev/null) || { echo -1; return; }
	name=$(basename "$1")
	sql "SELECT count(1) FROM $CHUNK_TABLE c JOIN \"$SCHEMA\".\"${PREFIX}inode\" i ON i.data_id = c.data_id WHERE i.parent_id = $dir_ino AND i.name = '$name'"
}

# ===== The tests =====

test_unlink_large_file() {
	# ★ **Unlinking a large file does not fail on the command timeout of a single statement** (v0.2.3).
	#   On a build before the fix, removing 64 chunks in one statement takes 6.4 seconds, is cancelled at 5, and rm gets
	#   an I/O error.
	local f="$TEST_ROOT/unlink.bin"
	make_file "$f" || { fail "the write failed"; return; }
	if ! rm "$f" 2>"$TMP_DIR/rm.err"; then fail "rm failed: $(cat "$TMP_DIR/rm.err")"; return; fi
	if [ -e "$f" ]; then fail "rm succeeded but the file is still there"; return; fi
	pass
}

test_truncate_to_zero_large_file() {
	# ★ **Truncating a large file to length 0 does not fail** (the same path as `: > file` / overwriting with O_TRUNC).
	local f="$TEST_ROOT/trunc0.bin"
	make_file "$f" || { fail "the write failed"; return; }
	if ! truncate -s 0 "$f" 2>"$TMP_DIR/tr.err"; then fail "truncate -s 0 failed: $(cat "$TMP_DIR/tr.err")"; return; fi
	local size
	size=$(stat -c %s "$f")
	if [ "$size" != "0" ]; then fail "the size after truncating is $size (expected 0)"; return; fi
	local n
	n=$(chunks_of "$f")
	if [ "$n" != "0" ]; then fail "$n chunk rows are left after truncating"; return; fi
	pass
}

test_truncate_shrink_large_file() {
	# ★ **Truncating a large file to something smaller does not fail** (the path that removes the tail chunks). Shrunk to
	#   1 MiB, exactly one chunk is left.
	local f="$TEST_ROOT/shrink.bin"
	make_file "$f" || { fail "the write failed"; return; }
	local head_before
	head_before=$(head -c 1048576 "$f" | md5sum | cut -d' ' -f1)
	if ! truncate -s 1M "$f" 2>"$TMP_DIR/tr.err"; then fail "truncate -s 1M failed: $(cat "$TMP_DIR/tr.err")"; return; fi
	local size
	size=$(stat -c %s "$f")
	if [ "$size" != "1048576" ]; then fail "the size after truncating is $size (expected 1048576)"; return; fi
	local n
	n=$(chunks_of "$f")
	if [ "$n" != "1" ]; then fail "$n chunk rows after truncating (expected 1)"; return; fi
	if [ "$(md5sum < "$f" | cut -d' ' -f1)" != "$head_before" ]; then fail "the remaining 1 MiB differs from the head before truncating"; return; fi
	pass
}

test_unlink_sparse_file_skips_holes() {
	# ★ **Unlinking a file with holes does not take a number of DELETEs that follows the position of its last chunk**
	#   (v0.2.3). The first implementation that split the removal into ranges sent a DELETE for every range of 32 from 0
	#   to the end, so a file with a single chunk at the 8 GiB position took 257 statements (more than 30,000 at 1 TiB).
	#   Now an empty range makes it jump to the next chunk that exists.
	local f="$TEST_ROOT/sparse.bin"
	if ! dd if=/dev/urandom of="$f" bs=1M count=1 seek="$SPARSE_SEEK_MIB" conv=fsync status=none 2>"$TMP_DIR/dd.err"; then
		fail "could not write the file with a hole: $(cat "$TMP_DIR/dd.err")"; return
	fi
	local n
	n=$(chunks_of "$f")
	if [ "$n" != "1" ]; then skip "the hole was materialized as chunks ($n rows); the premise of this test does not hold"; rm -f "$f"; return; fi
	sql "TRUNCATE $STMT_TABLE" >/dev/null
	if ! rm "$f" 2>"$TMP_DIR/rm.err"; then fail "rm failed: $(cat "$TMP_DIR/rm.err")"; return; fi
	local stmts
	stmts=$(sql "SELECT count(1) FROM $STMT_TABLE")
	if [ "$stmts" -lt 1 ]; then fail "no DELETE was counted at all (the counting is broken)"; return; fi
	if [ "$stmts" -gt 8 ]; then fail "removing a file of one chunk took $stmts DELETEs (expected 8 or fewer)"; return; fi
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

if [ -z "$CONN" ]; then
	echo "${RED}cannot read the connection string from the settings file${NC}: $SETTING_FILE" >&2
	exit 2
fi
if ! sql "SELECT 1" >/dev/null 2>&1; then
	echo "${RED}cannot connect to the database with psql${NC} (pass the actual path of psql in PGFS_PSQL)" >&2
	exit 2
fi
if mountpoint -q "$MOUNT_ROOT" 2>/dev/null; then
	echo "${RED}$MOUNT_ROOT is already mounted${NC} (this script mounts on its own; unmount it first)" >&2
	exit 2
fi

# Make a copy with Command Timeout added to the connection string (the settings file itself is not rewritten).
sed -E "s/^(connection *= *\"[^\"]*)\"/\1;Command Timeout=$CMD_TIMEOUT\"/" "$SETTING_FILE" > "$TOML"
if ! grep -q "Command Timeout=$CMD_TIMEOUT" "$TOML"; then
	echo "${RED}could not add Command Timeout to the connection string${NC} (the form connection = \"...\" is assumed)" >&2
	exit 2
fi

remove_trigger
if ! sql "CREATE FUNCTION $TRIGGER_FN() RETURNS trigger LANGUAGE plpgsql AS \$\$BEGIN PERFORM pg_sleep($ROW_SLEEP); RETURN OLD; END\$\$" >/dev/null \
	|| ! sql "CREATE TRIGGER pgfs_chunkdel_slow_delete BEFORE DELETE ON $CHUNK_TABLE FOR EACH ROW EXECUTE FUNCTION $TRIGGER_FN()" >/dev/null; then
	echo "${RED}cannot put a trigger on data_chunk${NC} ($CHUNK_TABLE)" >&2
	exit 2
fi
if ! sql "CREATE TABLE $STMT_TABLE (at timestamptz NOT NULL DEFAULT now())" >/dev/null \
	|| ! sql "CREATE FUNCTION $STMT_FN() RETURNS trigger LANGUAGE plpgsql AS \$\$BEGIN INSERT INTO $STMT_TABLE DEFAULT VALUES; RETURN NULL; END\$\$" >/dev/null \
	|| ! sql "CREATE TRIGGER pgfs_chunkdel_count_stmt BEFORE DELETE ON $CHUNK_TABLE FOR EACH STATEMENT EXECUTE FUNCTION $STMT_FN()" >/dev/null; then
	echo "${RED}Cannot attach the per-statement trigger to data_chunk${NC} ($CHUNK_TABLE)" >&2
	exit 2
fi

mkdir -p "$MOUNT_ROOT"
if ! "$BIN/mount.pgfs" --setting-file "$TOML" >/dev/null 2>&1; then
	echo "${RED}could not mount${NC}" >&2
	exit 2
fi
rm -rf "$TEST_ROOT" 2>/dev/null
mkdir -p "$TEST_ROOT"

echo "schema  : $SCHEMA (DELETE on data_chunk slowed down by ${ROW_SLEEP} seconds per row, Command Timeout=${CMD_TIMEOUT})"
echo "mount   : $MOUNT_ROOT"
echo ""

run test_unlink_large_file
run test_truncate_to_zero_large_file
run test_truncate_shrink_large_file
run test_unlink_sparse_file_skips_holes

echo ""
echo "==========================================="
echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped (out of $TOTAL)"
if [ $FAILED -gt 0 ]; then
	printf '%s\n' "${FAILED_NAMES[@]/#/  FAILED: }"
	exit 1
fi

# ===== do not go green on zero tests =====
#
# The details are in tests/linux/README.md, the section on not going green on zero tests.
if [ $TOTAL -eq 0 ]; then
	echo "${RED}not a single test ran${NC} (does TEST_FILTER='$FILTER' match nothing?)" >&2
	exit 1
fi
if [ $PASSED -eq 0 ]; then
	echo "${RED}not a single test passed${NC} ($SKIPPED skipped = a missing environment, not a passing test)" >&2
	exit 1
fi
exit 0
