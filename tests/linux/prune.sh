#!/usr/bin/env bash
# Tests for pgfs `pgfsctl prune` (stage C-3)
#
# **Cleaning up what an abnormal exit left behind.** Three kinds (stale rows in `{prefix}mounts` / orphan
# data rows / `.fuse_hidden*`) are deleted **behind a different safety valve each** (docs/Pgfsctl.md, the prune section).
#
# The contracts checked here:
#   - **the default is a dry run** - it only counts and nothing is deleted
#   - **the gravestones (the rows that recorded a loss) are not deleted** - they are kept to tell the operator (B-2)
#   - **the live gate** - with even one live mount around, **the data side is left alone**
#   - stale mounts rows are deleted / orphan data is deleted
#   - **`.fuse_hidden<16 hex digits>` is not deleted** - the name alone cannot tell it from a user's file (v0.2.3)
#
# ⚠ **"the gravestones survive" and "the live gate" break silently, so they get the most attention.**
#   The first looks like nobody would mind if it went, but **the record of the loss goes with it** = the
#   evidence of an accident disappears.
#   The second **deletes a body that is in use**, so it does the most damage when it breaks.
#
# Usage:
#   PGFS_PSQL=/usr/local/pgsql/bin/psql bash tests/linux/prune.sh
#
# Environment variables: PGFS_SETTING_FILE / MOUNT_ROOT / PGFS_BIN / PGFS_PSQL (**required**) / TEST_FILTER
# Exit codes: 0 = everything passed / 1 = something failed / 2 = a prerequisite is missing

set -u

SETTING_FILE="${PGFS_SETTING_FILE:-$HOME/pgfs_test.toml}"
MNT="${MOUNT_ROOT:-$HOME/mnt/pgfs}"
BIN="${PGFS_BIN:-./bin/Debug}"
PSQL_BIN="${PGFS_PSQL:-${PSQL:-psql}}"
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

CONN=$(grep -E '^connection' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^connection *= *//; s/^"//; s/"$//')
SCHEMA=$(grep -E '^schema' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^schema *= *//; s/^"//; s/"$//')
PREFIX=$(grep -E '^prefix' "$SETTING_FILE" 2>/dev/null | head -1 | sed 's/^prefix *= *//; s/^"//; s/"$//')
[ -n "$SCHEMA" ] || SCHEMA="public"
[ -n "$PREFIX" ] || PREFIX="pgfs_"
kv() { echo "$CONN" | tr ';' '\n' | grep -iE "^$1=" | head -1 | cut -d= -f2-; }
DB_HOST=$(kv Host); DB_PORT=$(kv Port); DB_NAME=$(kv Database); DB_USER=$(kv Username)
[ -n "$DB_HOST" ] || DB_HOST=localhost
[ -n "$DB_PORT" ] || DB_PORT=5432
q() { "$PSQL_BIN" -U "$DB_USER" -h "$DB_HOST" -p "$DB_PORT" -d "$DB_NAME" -At -c "$1" 2>/dev/null; }

prune() { "$BIN/pgfsctl" prune --json "$@" -c "$CONN" -s "$SCHEMA" 2>/dev/null; }
# $1 = a jq-style key (nesting separated by .). Read with python3 so that it does not depend on jq.
jval() { python3 -c "
import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1].split('.'):
    d = d.get(k) if isinstance(d, dict) else None
    if d is None: break
print('' if d is None else d)
" "$1"; }

umount_all() {
	# **A fusermount3 -u right after mounting can fail with EBUSY** (as in startup.sh). A single shot would wait 60
	# seconds with the mount still up and then move on, and a test that assumes "nobody is running" would run with a
	# live mount. Fire it again.
	local i=0
	while [ $i -lt 600 ]; do
		if [ $((i % 10)) -eq 0 ] && mountpoint -q "$MNT" 2>/dev/null; then fusermount3 -u "$MNT" 2>/dev/null; fi
		pgrep -u "$(id -u)" -x mount.pgfs >/dev/null 2>&1 || return 0
		sleep 0.1; i=$((i+1))
	done
	return 1
}
mount_fs() {
	mkdir -p "$MNT" 2>/dev/null
	"$BIN/mount.pgfs" --setting-file "$SETTING_FILE" --mount-point "$MNT" >/dev/null 2>&1 || return 1
	local i=0
	while [ $i -lt 100 ]; do mountpoint -q "$MNT" 2>/dev/null && return 0; sleep 0.1; i=$((i+1)); done
	return 1
}

# Make artificial leftovers. **It copies a real row and puts an old heartbeat in**, so it does not break when a column is added.
MARK_PLAIN="PRUNETEST-PLAIN"
MARK_TOMB="PRUNETEST-TOMB"
make_stale_rows() {
	q "delete from ${SCHEMA}.${PREFIX}mounts where mount_id in ('$MARK_PLAIN','$MARK_TOMB')" >/dev/null
	# a plain stale row (should be deleted)
	q "insert into ${SCHEMA}.${PREFIX}mounts (mount_id, host, pid, mountpoint, mode, started_at, heartbeat_at, config, stats)
	   values ('$MARK_PLAIN', 'prunetest', 999001, '/tmp/prunetest', 'fuse',
	           (now() at time zone 'UTC') - interval '2 days',
	           (now() at time zone 'UTC') - interval '2 days', '{}'::jsonb, '{}'::jsonb)" >/dev/null
	# a gravestone (should survive)
	q "insert into ${SCHEMA}.${PREFIX}mounts (mount_id, host, pid, mountpoint, mode, started_at, heartbeat_at, config, stats)
	   values ('$MARK_TOMB', 'prunetest', 999002, '/tmp/prunetest', 'fuse',
	           (now() at time zone 'UTC') - interval '2 days',
	           (now() at time zone 'UTC') - interval '2 days', '{}'::jsonb,
	           '{\"unflushedLoss\": 3}'::jsonb)" >/dev/null
}
row_exists() { [ "$(q "select count(*) from ${SCHEMA}.${PREFIX}mounts where mount_id = '$1'")" = "1" ]; }

# The registration row of a daemon that was `kill -9`ed survives **with a heartbeat from a few seconds ago**,
# so prune sees it as live.
# In the tests that want to look at the cleanup itself, the rows are dropped first to create a "nobody is running" state.
# (Waiting for the grace period would take the default 3600 seconds, so the tests drop the rows directly.)
drop_dead_rows() {
	q "delete from ${SCHEMA}.${PREFIX}mounts
	   where (stats->>'unflushedLoss') is null or (stats->>'unflushedLoss')::int = 0" >/dev/null
}

# **Make orphan data artificially.**
# It cannot arise naturally on Linux - with `hard_remove = 0` libfuse **turns** the unlink of an open file
# into a rename, so `Api.DeleteInode` is only called **when nobody has it open**.
# Orphan data really appears on **Dokan's delete-on-close path** (stage C-2).
# What is wanted here is **prune's detection and deletion**, so a row is inserted directly as a stand-in.
ORPHAN_ID=""
make_orphan_data() {
	# **The `head -1` is needed**: even with `-At` the `INSERT 0 1` command tag comes along at the end, and
	# using it as-is makes the following `where id = ...` a syntax error, so **it is misjudged as "there is
	# no row" and the test returns a false result** (this was actually hit).
	ORPHAN_ID=$(q "insert into ${SCHEMA}.${PREFIX}data (chunk_size, total_size, created_by, updated_by)
	               values (1048576, 4096, 'prunetest', 'prunetest') returning id" | head -1)
	case "$ORPHAN_ID" in
		''|*[!0-9]*) ORPHAN_ID=""; return 1 ;;
	esac
	return 0
}
orphan_row_exists() { [ "$(q "select count(*) from ${SCHEMA}.${PREFIX}data where id = ${ORPHAN_ID:-0}" | head -1)" = "1" ]; }
cleanup_rows() { q "delete from ${SCHEMA}.${PREFIX}mounts where mount_id in ('$MARK_PLAIN','$MARK_TOMB')" >/dev/null; }

run() {
	local name="$1"
	if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then return 0; fi
	TOTAL=$((TOTAL+1)); CURRENT="$name"; "$name"
}

# ===== tests =====

# ----- v0.2.2: the cleanup at startup / --check / folding in status -----

# Take this host's name **as the mount wrote it into the registry** (Dns.GetHostName() can be an FQDN and differ from hostname).
this_host() {
	mount_fs || return 1
	local pid; pid=$(pgrep -u "$(id -u)" -x mount.pgfs | head -1)
	q "select host from ${SCHEMA}.${PREFIX}mounts where pid = ${pid:-0} limit 1"
}
MARK_DEAD="PRUNETEST-DEADHERE"
MARK_DEADTOMB="PRUNETEST-DEADHERE-TOMB"
MARK_OTHER="PRUNETEST-OTHERHOST"
cleanup_here_rows() { q "delete from ${SCHEMA}.${PREFIX}mounts where mount_id in ('$MARK_DEAD','$MARK_DEADTOMB','$MARK_OTHER')" >/dev/null; }
# $1 = mount_id, $2 = host, $3 = pid, $4 = stats json
insert_fresh_row() {
	q "insert into ${SCHEMA}.${PREFIX}mounts (mount_id, host, pid, mountpoint, mode, started_at, heartbeat_at, config, stats)
	   values ('$1', '$2', $3, '/tmp/prunetest-here', 'fuse',
	           (now() at time zone 'UTC'), (now() at time zone 'UTC'), '{}'::jsonb, '$4'::jsonb)" >/dev/null
}

test_mount_start_reaps_same_host_dead_rows() {
	# ★ **At mount startup, the dead rows of the same host are removed** (v0.2.2). Even with a fresh heartbeat,
	#   a row whose pid is gone is dead. **Tombstones and rows of other hosts are kept** (a tombstone is the record
	#   of a loss / the pid of another host cannot be checked).
	#   Before the fix nothing happens at startup, so the dead row stays.
	umount_all
	local host; host=$(this_host)
	umount_all
	if [ -z "$host" ]; then fail "cannot get the name this host registers with (broken premise)"; return; fi
	cleanup_here_rows
	insert_fresh_row "$MARK_DEAD" "$host" 999101 '{}'
	insert_fresh_row "$MARK_DEADTOMB" "$host" 999102 '{"unflushedLoss": 2}'
	insert_fresh_row "$MARK_OTHER" "prunetest-other" 999103 '{}'
	mount_fs || { fail "mount"; cleanup_here_rows; return; }
	sleep 1
	local dead tomb other
	dead=$(row_exists "$MARK_DEAD" && echo 1 || echo 0)
	tomb=$(row_exists "$MARK_DEADTOMB" && echo 1 || echo 0)
	other=$(row_exists "$MARK_OTHER" && echo 1 || echo 0)
	umount_all
	cleanup_here_rows
	if [ "$dead" != "0" ]; then fail "the dead row of the same host was not removed at startup"; return; fi
	if [ "$tomb" != "1" ]; then fail "the tombstone of the same host was removed too"; return; fi
	if [ "$other" != "1" ]; then fail "the row of another host was removed too (its pid cannot be checked)"; return; fi
	pass
}

test_prune_treats_same_host_dead_row_as_stale() {
	# ★ **A row of the same host whose pid is gone is an "old row" for prune even with a fresh heartbeat** (v0.2.2).
	#   Before the fix only rows whose heartbeat was older than the grace (3600 seconds) were removed, so the old row
	#   of a mount that had just been brought up again stayed for an hour.
	umount_all
	local host; host=$(this_host)
	umount_all
	if [ -z "$host" ]; then fail "cannot get the name this host registers with (broken premise)"; return; fi
	cleanup_here_rows
	insert_fresh_row "$MARK_DEAD" "$host" 999101 '{}'
	"$BIN/pgfsctl" prune --apply -c "$CONN" -s "$SCHEMA" >/dev/null 2>&1
	local left; left=$(row_exists "$MARK_DEAD" && echo 1 || echo 0)
	cleanup_here_rows
	if [ "$left" != "0" ]; then fail "prune does not remove the dead row of the same host (with a fresh heartbeat)"; return; fi
	pass
}

test_prune_check_exit_code() {
	# ★ **`--check` exits 1 when there is something to clean up** (v0.2.2). **Tombstones count too.**
	#   `--check --apply` exits 2 and removes nothing. An argument error (`--mounts-older-than` below the lower bound)
	#   also exits 2 (it used to be 1 and could not be told apart from --check's "found").
	umount_all
	drop_dead_rows
	make_stale_rows
	local rc
	"$BIN/pgfsctl" prune --check -c "$CONN" -s "$SCHEMA" >/dev/null 2>&1; rc=$?
	if [ "$rc" != "1" ]; then fail "--check exits $rc with an old row and a tombstone present (expected 1)"; cleanup_rows; return; fi
	"$BIN/pgfsctl" prune --check --apply -c "$CONN" -s "$SCHEMA" >/dev/null 2>&1; rc=$?
	if [ "$rc" != "2" ]; then fail "--check --apply exits $rc (expected 2)"; cleanup_rows; return; fi
	if ! row_exists "$MARK_PLAIN"; then fail "--check --apply removed a row"; cleanup_rows; return; fi
	cleanup_rows
	pass
}

test_prune_rejects_unknown_options() {
	# ★ **An unknown option, an extra argument and an option without its value exit 2 and remove nothing** (v0.2.3).
	#   Up to v0.2.2 `--bogus x --apply` was swallowed with just a warning, **ran the ordinary `prune --apply` and
	#   exited 0** (the same road by which an old pgfsctl given `--forget-tombstone` removed old rows, not tombstones).
	umount_all
	drop_dead_rows
	make_stale_rows
	local rc args
	for args in "--bogus x --apply" "--apply /etc/pgfs.toml" "--apply --mount-point /x" "--apply --mounts-older-than"; do
		# shellcheck disable=SC2086
		"$BIN/pgfsctl" prune -c "$CONN" -s "$SCHEMA" $args >/dev/null 2>&1; rc=$?
		if [ "$rc" != "2" ]; then fail "prune $args exits $rc (expected 2)"; cleanup_rows; return; fi
		if ! row_exists "$MARK_PLAIN"; then fail "prune $args was rejected, yet the old row is gone"; cleanup_rows; return; fi
	done
	cleanup_rows
	pass
}

test_ctl_exit1_when_db_unreachable() {
	# ★ **When the database cannot be reached, status / config list / config get exit 1** (v0.2.3).
	#   Up to v0.2.2 status read it as "the mounts table does not exist yet" and config as "the defaults", and exited 0
	#   (monitoring could not tell whether it was alive).
	#   An FS that merely lacks the table or the schema still exits 0 (status has table_present=false).
	local bad="Host=127.0.0.1;Port=1;Database=x;Username=x;Timeout=2" rc args
	for args in "status" "status --json" "config list" "config get logging.level"; do
		# shellcheck disable=SC2086
		"$BIN/pgfsctl" $args -c "$bad" >/dev/null 2>&1; rc=$?
		if [ "$rc" != "1" ]; then fail "pgfsctl $args (an unreachable target) exits $rc (expected 1)"; return; fi
		# shellcheck disable=SC2086
		"$BIN/pgfsctl" $args -c "$CONN" -s "pgfs_no_such_schema" >/dev/null 2>&1; rc=$?
		if [ "$rc" != "0" ]; then fail "pgfsctl $args (no such schema) exits $rc (expected 0)"; return; fi
	done
	if ! "$BIN/pgfsctl" status --json -c "$CONN" -s "pgfs_no_such_schema" 2>/dev/null | grep -q '"table_present": false'; then
		fail "status --json without the schema has no table_present: false"; return
	fi
	pass
}

test_ctl_does_not_echo_connection_argument() {
	# ★ **A leftover argument that looks like a connection string is not echoed in the error message** (v0.2.3).
	#   Up to v0.2.2 `pgfsctl status postgresql://…` worked, taking the argument as the connection string. The first
	#   implementation that rejected it printed `extra argument '<URL>'` with the value as it was, so a password could
	#   end up in the log of a cron job.
	local out rc arg secret="CTLSECRETpw"
	for arg in "postgresql://u:$secret@127.0.0.1:1/x" "Host=127.0.0.1;Port=1;Username=u;Password=$secret;Database=x"; do
		out=$("$BIN/pgfsctl" status "$arg" 2>&1); rc=$?
		if [ "$rc" != "2" ]; then fail "a connection string as a leftover argument exited $rc (expected 2)"; return; fi
		if echo "$out" | grep -q "$secret"; then fail "the password shows in the error message"; return; fi
		if ! echo "$out" | grep -q -- "-c"; then fail "the error message does not point to -c: $out"; return; fi
	done
	# The name of a settings file is still shown (so that it is clear what to fix).
	out=$("$BIN/pgfsctl" status "ctl-no-such.toml" 2>&1); rc=$?
	if [ "$rc" != "2" ]; then fail "a leftover argument (a file name) exited $rc (expected 2)"; return; fi
	if ! echo "$out" | grep -q "ctl-no-such.toml"; then fail "the file name of the leftover argument is not in the error message: $out"; return; fi
	pass
}

test_config_set_live_exit1_when_db_unreachable() {
	# ★ **When the database cannot be reached, `config set` of a field applied by notification alone exits 1 as well**
	#   (v0.2.3). For a field that is not saved to the database (logging.level and the like) the result of a
	#   notification that could not be sent was dropped, and it said "set fired" and exited 0.
	local bad="Host=127.0.0.1;Port=1;Database=x;Username=x;Timeout=2" out rc
	out=$("$BIN/pgfsctl" config set logging.level info -c "$bad" 2>&1); rc=$?
	if [ "$rc" != "1" ]; then fail "config set logging.level (unreachable destination) exited $rc (expected 1)"; return; fi
	if echo "$out" | grep -q "set fired"; then fail "it says set fired although nothing was sent: $out"; return; fi
	# It still succeeds when the database can be reached.
	"$BIN/pgfsctl" config set logging.level info -c "$CONN" -s "$SCHEMA" >/dev/null 2>&1; rc=$?
	if [ "$rc" != "0" ]; then fail "config set logging.level (reachable destination) exited $rc (expected 0)"; return; fi
	pass
}

test_ctl_rejects_missing_setting_file() {
	# ★ **When a settings file given explicitly cannot be found, pgfsctl stops with exit 2 before touching the database**
	#   (v0.2.4). It used to go on silently to the default destination (localhost). Forgetting the value, as in
	#   `prune --apply -f --json`, made `--json` the file name, and --apply ran against the default destination.
	local out rc secret="CTLFILESECRETpw"
	out=$("$BIN/pgfsctl" status -f "/no/such/dir/ctl-missing.toml" 2>&1); rc=$?
	if [ "$rc" != "2" ]; then fail "-f with a file that does not exist exited $rc (expected 2)"; return; fi
	if ! echo "$out" | grep -q "ctl-missing.toml"; then fail "the file name is not in the error message: $out"; return; fi
	out=$("$BIN/pgfsctl" prune --apply -f --json 2>&1); rc=$?
	if [ "$rc" != "2" ]; then fail "-f without a value (an option follows it) exited $rc (expected 2)"; return; fi
	# Tell it apart from the exit 2 of "file not found": had it been read as the value, the message would be about
	# looking for a file named `--json`.
	if echo "$out" | grep -q -e "'--json' was not found"; then fail "the next option was read as the value of -f: $out"; return; fi
	# An empty value (`-f ""`) means "read no settings file" and does not count as not found (the destination is
	# unreachable, so the exit code is 1).
	out=$("$BIN/pgfsctl" status -f "" -c "Host=127.0.0.1;Port=1;Database=x;Username=x;Timeout=2" 2>&1); rc=$?
	if [ "$rc" != "1" ]; then fail "-f \"\" exited $rc (expected 1 = it goes on to connect without a settings file)"; return; fi
	out=$("$BIN/pgfsctl" status -f "postgresql://u:$secret@127.0.0.1:1/x" 2>&1); rc=$?
	if [ "$rc" != "2" ]; then fail "-f given a connection URL exited $rc (expected 2)"; return; fi
	if echo "$out" | grep -q "$secret"; then fail "the password is in the error message"; return; fi
	pass
}

test_status_folds_old_rows() {
	# ★ **status folds rows whose heartbeat is at least 10 minutes old (except tombstones) out of the list and
	#   Layer 3** (v0.2.2). Tombstones are shown. When there is something to clean up, a one-line summary
	#   (`can be cleaned up:`) is printed. `--json` has every row.
	umount_all
	drop_dead_rows
	make_stale_rows
	local out json
	out=$("$BIN/pgfsctl" status -c "$CONN" -s "$SCHEMA" 2>/dev/null)
	json=$("$BIN/pgfsctl" status --json -c "$CONN" -s "$SCHEMA" 2>/dev/null)
	cleanup_rows
	if echo "$out" | grep -q ' 999001 '; then fail "the 2-day-old row (pid 999001) is in the list"; return; fi
	if ! echo "$out" | grep -q ' 999002 '; then fail "the tombstone (pid 999002) is not in the list"; return; fi
	if ! echo "$out" | grep -q 'old row(s)'; then fail "there is no line with the number of folded rows"; return; fi
	if ! echo "$out" | grep -q 'can be cleaned up:'; then fail "there is no summary of what can be cleaned up"; return; fi
	if ! echo "$json" | grep -q '999001'; then fail "the old row disappeared from --json (it should have every row)"; return; fi
	pass
}

test_forget_tombstone_by_id() {
	# ★ **`--forget-tombstone <mount_id>` removes only gravestones, by name** (v0.2.2). The default is a dry run;
	#   `--apply` removes. It is not mixed with the ordinary cleanup (old rows are not removed in the same run).
	#   Before the fix they could only be removed with SQL (an unknown option is silently ignored, so it is just a dry run).
	umount_all
	drop_dead_rows
	make_stale_rows
	local out rc
	out=$(prune --forget-tombstone "$MARK_TOMB"); rc=$?
	if [ "$rc" != "0" ]; then fail "the dry run exits $rc"; cleanup_rows; return; fi
	if ! echo "$out" | grep -q "$MARK_TOMB"; then fail "the gravestone is not in the dry run's list"; cleanup_rows; return; fi
	if ! row_exists "$MARK_TOMB"; then fail "the gravestone was removed by a dry run"; cleanup_rows; return; fi
	out=$(prune --forget-tombstone "$MARK_TOMB" --apply); rc=$?
	local tomb plain
	tomb=$(row_exists "$MARK_TOMB" && echo 1 || echo 0)
	plain=$(row_exists "$MARK_PLAIN" && echo 1 || echo 0)
	cleanup_rows
	if [ "$rc" != "0" ]; then fail "--apply exits $rc"; return; fi
	if [ "$tomb" != "0" ]; then fail "--apply did not remove the gravestone"; return; fi
	if [ "$plain" != "1" ]; then fail "removing a gravestone by name also removed an ordinary old row"; return; fi
	pass
}

test_forget_tombstone_refuses_non_tombstone() {
	# ★ **When an id that is not a gravestone is among the names, nothing is removed and it exits 1** (v0.2.2).
	#   Live rows and ordinary rows cannot be removed this way. Together with `--check` it exits 2.
	#   `all` removes every gravestone and only gravestones (ordinary old rows are kept).
	umount_all
	drop_dead_rows
	make_stale_rows
	local rc
	prune --forget-tombstone "$MARK_TOMB" --forget-tombstone "$MARK_PLAIN" --apply >/dev/null; rc=$?
	if [ "$rc" != "1" ]; then fail "exits $rc although an id that is not a gravestone was given (expected 1)"; cleanup_rows; return; fi
	if ! row_exists "$MARK_TOMB" || ! row_exists "$MARK_PLAIN"; then fail "a row was removed although the run was refused"; cleanup_rows; return; fi
	"$BIN/pgfsctl" prune --forget-tombstone "$MARK_TOMB" --check -c "$CONN" -s "$SCHEMA" >/dev/null 2>&1; rc=$?
	if [ "$rc" != "2" ]; then fail "--forget-tombstone --check exits $rc (expected 2)"; cleanup_rows; return; fi
	prune --forget-tombstone all --apply >/dev/null; rc=$?
	local tomb plain
	tomb=$(row_exists "$MARK_TOMB" && echo 1 || echo 0)
	plain=$(row_exists "$MARK_PLAIN" && echo 1 || echo 0)
	cleanup_rows
	if [ "$rc" != "0" ]; then fail "all --apply exits $rc"; return; fi
	if [ "$tomb" != "0" ]; then fail "all did not remove the gravestone"; return; fi
	if [ "$plain" != "1" ]; then fail "all also removed an ordinary old row"; return; fi
	pass
}

test_prune_dry_run_changes_nothing() {
	# **The default is a dry run.** It counts and shows, and not a single row is deleted.
	umount_all
	make_stale_rows
	local before_m before_d
	before_m=$(q "select count(*) from ${SCHEMA}.${PREFIX}mounts")
	before_d=$(q "select count(*) from ${SCHEMA}.${PREFIX}data")
	local out; out=$(prune)
	local dry; dry=$(echo "$out" | jval dry_run)
	if [ "$dry" != "True" ] && [ "$dry" != "true" ]; then
		fail "the default is not a dry run (dry_run=$dry)"; cleanup_rows; return
	fi
	local after_m after_d
	after_m=$(q "select count(*) from ${SCHEMA}.${PREFIX}mounts")
	after_d=$(q "select count(*) from ${SCHEMA}.${PREFIX}data")
	if [ "$before_m" != "$after_m" ] || [ "$before_d" != "$after_d" ]; then
		fail "rows went down although it was a dry run (mounts $before_m->$after_m / data $before_d->$after_d)"
		cleanup_rows; return
	fi
	cleanup_rows
	pass
}

test_prune_removes_stale_mount_rows() {
	# Stale mounts rows must be deleted (a row an order of magnitude older than the default grace of 3600 seconds is inserted).
	umount_all
	make_stale_rows
	prune --apply >/dev/null
	if row_exists "$MARK_PLAIN"; then
		fail "the row with a heartbeat from two days ago was not deleted"
		cleanup_rows; return
	fi
	cleanup_rows
	pass
}

test_prune_keeps_tombstones() {
	# * **A gravestone (unflushedLoss > 0) must not be deleted.**
	#   Losing it looks harmless at first glance, but **the evidence of how much could not be written back
	#   goes with it** (B-2).
	#   It breaks silently, so this is always checked.
	umount_all
	make_stale_rows
	prune --apply >/dev/null
	if ! row_exists "$MARK_TOMB"; then
		fail "the gravestone (unflushedLoss > 0) was deleted as well = the evidence of the loss is gone"
		cleanup_rows; return
	fi
	cleanup_rows
	pass
}

test_prune_live_gate_blocks_data() {
	# * **With even one live mount around, the data side must be left alone.**
	#   When this breaks it **deletes a body that is in use**, which does the most damage.
	#   (The stale mounts rows may be deleted = **the live decision differs per kind** by design.)
	umount_all
	drop_dead_rows
	make_orphan_data || { fail "cannot make artificial orphan data"; return; }
	make_stale_rows

	mount_fs || { fail "the mount used to have something live"; cleanup_rows; return; }
	prune --apply >/dev/null
	local still_there=1
	orphan_row_exists || still_there=0
	# The stale mounts rows may be deleted (their live decision is a separate one)
	local stale_gone=1
	row_exists "$MARK_PLAIN" && stale_gone=0
	umount_all

	if [ "$still_there" != "1" ]; then
		fail "orphan data was deleted although a live mount is around = it can delete a body that is in use"
		cleanup_rows; return
	fi
	if [ "$stale_gone" != "1" ]; then
		fail "the stale mounts rows survived as well because something is live (the design is to keep the live decision separate per kind)"
		cleanup_rows; return
	fi
	cleanup_rows
	pass
}

test_prune_live_gate_survives_stale_heartbeat() {
	# * **A live mount that merely dropped its heartbeat must not be treated as dead.**
	#
	#   Even when the database is congested and the heartbeat cannot be written for a few minutes, the
	#   process is alive and has files open. Deciding live on the 90-second heartbeat threshold alone leaves
	#   **the band from 90 seconds to the grace period (3600 seconds) as "neither live nor stale"**, and
	#   firing in there **deletes a body that is open right now** (review H-3). On the same host,
	#   **the pid being alive is the answer**.
	umount_all
	drop_dead_rows
	make_orphan_data || { fail "cannot make artificial orphan data"; return; }
	mount_fs || { fail "the mount used to have something live"; return; }

	# Push only our own registration row's heartbeat back by 10 minutes (90 seconds < 10 minutes < 3600 seconds = the middle of the band).
	# * **The daemon rewrites its heartbeat every 30 seconds**, so fire as soon as it has been pushed back.
	q "update ${SCHEMA}.${PREFIX}mounts
	   set heartbeat_at = (now() at time zone 'UTC') - interval '10 minutes'
	   where mountpoint = '$MNT'" >/dev/null
	local aged; aged=$(q "select count(*) from ${SCHEMA}.${PREFIX}mounts
	                      where mountpoint = '$MNT'
	                        and extract(epoch from ((now() at time zone 'UTC') - heartbeat_at)) > 90" | head -1)
	if [ "$aged" != "1" ]; then
		umount_all
		skip "could not make the heartbeat stale ($aged matching row(s) = the test's premise no longer holds)"
		return
	fi

	local skipped; skipped=$(prune --apply --json | jval applied.skipped_because_live)
	local still_there=1
	orphan_row_exists || still_there=0
	umount_all

	if [ "$skipped" != "True" ] && [ "$skipped" != "true" ]; then
		fail "a live mount whose heartbeat is merely stale was not treated as live (skipped_because_live=$skipped)"
		return
	fi
	if [ "$still_there" != "1" ]; then
		fail "orphan data was deleted although a live mount is around = it can delete a body that is in use"
		return
	fi
	pass
}

test_prune_rejects_small_grace() {
	# ★ **`--mounts-older-than` has a lower bound (600 seconds).**
	#   The grace doubles as "the limit up to which a row from another host is treated as live", so a small
	#   value **treats a mount alive on another host as dead and removes the data side**. **The kind of failure
	#   is checked too** - it exits 2 with a reason (argument errors exit 2 from v0.2.2), and **nothing was removed**
	#   (removing the mounts rows before rejecting would be an accident of its own).
	umount_all
	drop_dead_rows
	make_stale_rows
	local out rc
	out=$("$BIN/pgfsctl" prune --apply --mounts-older-than 10 -c "$CONN" -s "$SCHEMA" 2>&1); rc=$?
	if [ "$rc" != "2" ]; then
		fail "--mounts-older-than 10 was not rejected (rc=$rc; argument errors exit 2 from v0.2.2)"
		cleanup_rows; return
	fi
	case "$out" in
		*"at least 600 seconds"*) ;;
		*) fail "the reason for the rejection (the lower bound) is not given: $out"; cleanup_rows; return ;;
	esac
	if ! row_exists "$MARK_PLAIN"; then
		fail "the stale mounts row was deleted although the run was rejected"
		cleanup_rows; return
	fi
	cleanup_rows
	pass
}

test_prune_refuses_data_without_mounts_table() {
	# ★ **When the registry cannot be read, the data side is left alone even with `--force`.**
	#   An unreadable table = **nobody knows who is alive**. Before, `LiveMounts` stayed empty and the run went on,
	#   so firing it **while a v0.1.0 filesystem was mounted by v0.2.0 without the migration** removed the bodies
	#   running mounts were using. Here the table is renamed temporarily to make that state (**always put back**).
	umount_all
	drop_dead_rows
	mount_fs || { fail "mount"; return; }
	new_hidden_dir || { fail "cannot create the dedicated directory"; return; }
	local d="$NEW_DIR"; printf 'NOTABLE' > "$d/$HID_A"; sleep 0.5
	umount_all || { fail "cannot unmount"; return; }
	make_orphan_data || { fail "could not create the artificial orphan data"; return; }
	local moved="${PREFIX}mounts_prunetest"
	q "alter table ${SCHEMA}.${PREFIX}mounts rename to ${moved}" >/dev/null
	if [ "$(q "select to_regclass('${SCHEMA}.${PREFIX}mounts') is null" | head -1)" != "t" ]; then
		skip "could not rename the mounts table temporarily (the test's premise no longer holds)"
		return
	fi
	local json skipped unverified; json=$(prune --apply --force)
	skipped=$(echo "$json" | jval applied.skipped_because_unknown); unverified=$(echo "$json" | jval fuse_hidden_unverified)
	local still_there=1
	orphan_row_exists || still_there=0
	q "alter table ${SCHEMA}.${moved} rename to ${PREFIX}mounts" >/dev/null
	if [ "$(q "select to_regclass('${SCHEMA}.${PREFIX}mounts') is not null" | head -1)" != "t" ]; then
		fail "could not rename the mounts table back (put it back by hand: ALTER TABLE ${SCHEMA}.${moved} RENAME TO ${PREFIX}mounts)"
		return
	fi
	if [ "$still_there" != "1" ]; then
		fail "orphan data was deleted with --force although the registry could not be read = it can delete bodies running mounts use"
		return
	fi
	if [ "$skipped" != "True" ] && [ "$skipped" != "true" ]; then
		fail "the reason for skipping the data side is not returned (skipped_because_unknown=$skipped)"
		return
	fi
	# Even without the registry, a name of unknown origin is shown and is not deleted (v0.2.3).
	if [ -z "$unverified" ] || [ "$unverified" -lt 1 ]; then fail "without the registry the names of unknown origin are not shown ('$unverified')"; return; fi
	mount_fs || { fail "remount"; return; }
	if [ "$(cat "$d/$HID_A" 2>/dev/null)" != "NOTABLE" ]; then fail "--force without the registry damaged a user's file"; return; fi
	clean_hidden || { fail "cannot clean up"; return; }
	pass
}

test_heartbeat_reregisters_after_row_loss() {
	# ★ **When this mount's registry row disappears, the heartbeat registers it again.**
	#   This reproduces "removed by prune as stale after this host could not reach the database for a long time".
	#   Before, the heartbeat only fired an UPDATE that touched 0 rows, so the mount **stayed invisible to prune and
	#   status from then on** and did not count towards prune's "leave the data alone while any mount is alive".
	#   The heartbeat runs every 30 seconds, so it waits up to 45 seconds.
	umount_all
	drop_dead_rows
	mount_fs || { fail "mount"; return; }
	q "delete from ${SCHEMA}.${PREFIX}mounts where mountpoint = '$MNT'" >/dev/null
	if [ "$(q "select count(*) from ${SCHEMA}.${PREFIX}mounts where mountpoint = '$MNT'" | head -1)" != "0" ]; then
		umount_all
		skip "could not delete the registry row (the test's premise no longer holds)"
		return
	fi
	local i=0 back=0
	while [ $i -lt 45 ]; do
		if [ "$(q "select count(*) from ${SCHEMA}.${PREFIX}mounts where mountpoint = '$MNT'" | head -1)" = "1" ]; then
			back=1
			break
		fi
		sleep 1
		i=$((i+1))
	done
	umount_all
	if [ "$back" != "1" ]; then
		fail "the registry row did not come back within 45 seconds = this mount becomes invisible to prune's live gate"
		return
	fi
	pass
}

test_prune_removes_orphan_data_when_idle() {
	# With nothing live, orphan data must be deleted (this is where what the test above left behind gets cleaned up).
	umount_all
	drop_dead_rows
	if [ -z "$ORPHAN_ID" ] || ! orphan_row_exists; then
		make_orphan_data || { fail "cannot make artificial orphan data"; return; }
	fi
	prune --apply >/dev/null
	if orphan_row_exists; then
		fail "orphan data survived although nothing is live (id=$ORPHAN_ID)"
		return
	fi
	pass
}

test_prune_keeps_user_named_fuse_hidden() {
	# **prune must not delete a file the user created themselves that happens to be named `.fuse_hidden...`.**
	#
	# The enumerating side (`Api.MayBeLibfuseHidden`) checks "the prefix plus **16 hex digits**" strictly, so all
	# three below **show up perfectly normally in `ls`**. If the deleting side only matches the prefix,
	# **something visible disappears along with its contents** (inode -> orphan data -> chunk. Not even an audit row is left).
	umount_all
	local base; base=$(prune | jval fuse_hidden_unverified)
	mount_fs || { fail "mount"; return; }
	local d="$MNT/prunetest"
	rm -rf "$d" 2>/dev/null; mkdir -p "$d"
	# (1) a different digit count (2) the right digit count but not hex (3) **the `_` of a LIKE acting as a wildcard and matching**
	printf 'USERBODY1' > "$d/.fuse_hidden_notes.txt"
	printf 'USERBODY2' > "$d/.fuse_hiddenZZZZZZZZZZZZZZZZ"
	printf 'USERBODY3' > "$d/.fuseAhidden0123456789abcdef"
	sleep 0.5
	umount_all

	# A name of a different format is **not counted as of unknown origin either** (`fuse_hidden` is always 0 from v0.2.3 on,
	# so this is the one to look at).
	local listed; listed=$(prune | jval fuse_hidden_unverified)
	if [ -z "$base" ] || [ "$listed" != "$base" ]; then
		fail "a user's file of a different format was counted as of unknown origin ('$base' -> '$listed')"
		return
	fi
	# * **Check explicitly that `--apply` was not skipped by the live gate.**
	#   prune **skips the whole data-deleting side when even one live mount is around**, so measuring while
	#   still mounted would make **even a pre-fix build report "the files survived" = green** (zero detection power).
	#   The count of unknown origin above is the first detector, and to make the "the contents survived"
	#   below mean something, this confirms it was not skipped.
	local skipped; skipped=$(prune --apply --json | jval applied.skipped_because_live)
	if [ "$skipped" != "False" ] && [ "$skipped" != "false" ]; then
		fail "--apply was skipped by the live gate (skipped_because_live=$skipped) = surviving means nothing"
		return
	fi

	mount_fs || { fail "remount" ; return; }
	local n=0 name body
	for name in ".fuse_hidden_notes.txt" ".fuse_hiddenZZZZZZZZZZZZZZZZ" ".fuseAhidden0123456789abcdef"; do
		body=$(cat "$d/$name" 2>/dev/null)
		case "$body" in
			USERBODY?) n=$((n+1)) ;;
			*) fail "a user's file was corrupted or deleted by prune: $name (body='$body')"; return ;;
		esac
	done
	if [ "$n" != "3" ]; then
		fail "$n survived (expected 3)"
		return
	fi
	rm -f "$d/.fuse_hidden_notes.txt" "$d/.fuse_hiddenZZZZZZZZZZZZZZZZ" "$d/.fuseAhidden0123456789abcdef" 2>/dev/null
	pass
}

# ----- v0.2.3: do not delete a `.fuse_hidden<16 hex digits>` whose origin the name alone does not tell -----

# **Narrow down to the one pid of the mount this script brought up** (a mount.pgfs of our own uid with $MNT among its
# arguments). Settling for "the first pid" could `kill -9` an unrelated process on another mount point. When it cannot be
# narrowed down to one, return nothing (the caller then stops without killing).
own_mount_pid() {
	local p found="" n=0
	for p in $(pgrep -u "$(id -u)" -x mount.pgfs); do
		if tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | grep -qxF -- "$MNT"; then found="$p"; n=$((n+1)); fi
	done
	if [ "$n" = "1" ]; then echo "$found"; fi
}
check_rc() { "$BIN/pgfsctl" prune --check --json -c "$CONN" -s "$SCHEMA" >/dev/null 2>&1; echo $?; }

# **Clean up only what this script newly made.** Names of this format do not show up in a listing on Linux, so deciding
# that a fixed name is "left over from last time" and deleting it could take a user's file nobody saw. The dedicated
# directory is made with mktemp every time, and the one file directly under the root gets a random name created
# exclusively (when it already exists, fail without touching it).
HID_A=".fuse_hidden0000000500000001"
HID_B=".fuse_hidden0123456789abcdef"
HID_C=".fuse_hidden00000005000000ff"
HID_DIR=".fuse_hidden0000000600000001"
HID_LINK=".fuse_hidden0000000600000002"
HID_DANGLING=".fuse_hidden0000000600000003"
declare -a MY_DIRS=() MY_ROOT_FILES=()
NEW_DIR=""
new_hidden_dir() {
	NEW_DIR=$(mktemp -d "$MNT/prunetest087.XXXXXXXX") || return 1
	MY_DIRS+=("${NEW_DIR#"$MNT"/}")
}
ROOT_NAME=""
new_hidden_root_file() {
	ROOT_NAME=".fuse_hidden$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
	if [ -e "$MNT/$ROOT_NAME" ] || [ -L "$MNT/$ROOT_NAME" ]; then return 1; fi
	( set -C; printf '%s' "$1" > "$MNT/$ROOT_NAME" ) 2>/dev/null || return 1
	MY_ROOT_FILES+=("$ROOT_NAME")
}
# A recursive removal goes through the listing and leaves the hidden names behind. **Remove them by their exact path
# first**, then the parent. Every path to remove is written with `${variable:?}` so that an empty variable never points at
# the root (it stops before rm).
clean_hidden() {
	local rel d
	mountpoint -q "$MNT" 2>/dev/null || return 1
	for rel in ${MY_ROOT_FILES[@]+"${MY_ROOT_FILES[@]}"}; do rm -f -- "${MNT:?}/${rel:?}"; done
	for rel in ${MY_DIRS[@]+"${MY_DIRS[@]}"}; do
		d="${MNT:?}/${rel:?}"
		[ -d "$d" ] || continue
		rm -f -- "${d:?}/${HID_A:?}" "${d:?}/${HID_B:?}" "${d:?}/${HID_C:?}" "${d:?}/données/été/${HID_A:?}" 2>/dev/null
		rm -f -- "${d:?}/"$'a\nb'"/${HID_A:?}" "${d:?}/"'a\u000ab'"/${HID_A:?}" 2>/dev/null
		rm -rf -- "${MNT:?}/${rel:?}" 2>/dev/null
		if [ -e "$d" ]; then return 1; fi
	done
	MY_DIRS=(); MY_ROOT_FILES=()
}

# **Did the side that deletes data really run in this `--apply`?** If it was skipped, "it survived" means nothing (zero
# detection power). A missing registry shows in a different flag from a live mount, so look at both. An independent orphan
# is prepared as well, and its disappearance is checked too.
APPLY_ERR=""
apply_really_ran() {
	local json rc pair key want got
	APPLY_ERR=""
	make_orphan_data || { APPLY_ERR="cannot create the orphan data (a precondition)"; return 1; }
	json=$(prune "$@"); rc=$?
	if [ "$rc" != "0" ]; then APPLY_ERR="prune $* exits $rc"; return 1; fi
	for pair in dry_run=False applied.skipped_because_live=False applied.skipped_because_unknown=False fuse_hidden=0 applied.fuse_hidden_deleted=0; do
		key="${pair%%=*}"; want="${pair#*=}"; got=$(echo "$json" | jval "$key")
		if [ "$got" != "$want" ]; then APPLY_ERR="prune $*: $key = '$got' (expected $want)"; return 1; fi
	done
	if orphan_row_exists; then APPLY_ERR="prune $*: the orphan data is still there (the data side did not run)"; return 1; fi
}

test_prune_never_deletes_unverified_hidden_names() {
	# ★ **prune must not delete a user's file even when its name matches the format of libfuse exactly.**
	#   Up to v0.2.2 the name alone made it a leftover, so it **disappeared, contents and all**. For a directory only the
	#   inode row went, and **the subtree in it could no longer be reached by path**. `--force` only lifts the protection
	#   of live mounts and has no effect here.
	umount_all || { fail "precondition: cannot unmount"; return; }
	drop_dead_rows
	prune --apply >/dev/null
	local base; base=$(prune | jval fuse_hidden_unverified)

	mount_fs || { fail "mount"; return; }
	new_hidden_dir || { fail "cannot create the dedicated directory"; return; }
	local d="$NEW_DIR" rel="${NEW_DIR#"$MNT"/}"
	printf 'DIRECT' > "$d/$HID_A"                                           # created directly
	printf 'RENAMED' > "$d/tmp.x" && mv "$d/tmp.x" "$d/$HID_B"              # renamed from a temporary name (as rsync does)
	printf 'LINKED' > "$d/plain.txt" && ln "$d/plain.txt" "$d/$HID_C"       # a hard link with an ordinary name
	mkdir -p "$d/$HID_DIR/sub"                                              # a directory (with contents)
	printf 'CHILD' > "$d/$HID_DIR/child.txt"; printf 'DEEP' > "$d/$HID_DIR/sub/deep.txt"
	ln -s plain.txt "$d/$HID_LINK"                                          # a symlink (with a target)
	ln -s no/such/target "$d/$HID_DANGLING"                                 # a symlink (dangling)
	mkdir -p "$d/données/été"; printf 'DEEPJA' > "$d/données/été/$HID_A"        # the same name under another parent (several levels, non-ASCII)
	new_hidden_root_file ATROOT || { fail "cannot create a new name directly under the root"; return; }
	sleep 0.5
	umount_all || { fail "cannot unmount"; return; }

	apply_really_ran --apply || { fail "$APPLY_ERR"; return; }
	apply_really_ran --apply --force || { fail "$APPLY_ERR"; return; }
	local unverified; unverified=$(prune | jval fuse_hidden_unverified)

	mount_fs || { fail "remount"; return; }
	local pair name want got
	for pair in "$HID_A=DIRECT" "$HID_B=RENAMED" "$HID_C=LINKED" "plain.txt=LINKED" "$HID_DIR/child.txt=CHILD" "$HID_DIR/sub/deep.txt=DEEP" "$HID_LINK=LINKED" "données/été/$HID_A=DEEPJA" "../$ROOT_NAME=ATROOT"; do
		name="${pair%%=*}"; want="${pair#*=}"; got=$(cat "$d/$name" 2>/dev/null)
		if [ "$got" != "$want" ]; then fail "prune deleted or damaged something of the user's: $name ('$got' / expected '$want')"; return; fi
	done
	if [ "$(readlink "$d/$HID_DANGLING")" != "no/such/target" ]; then fail "the dangling symlink disappeared or changed"; return; fi
	local nlink; nlink=$(stat -c %h "$d/plain.txt")
	if [ "$nlink" != "2" ]; then fail "the number of hard links changed ($nlink / expected 2)"; return; fi
	# Only the 5 regular files count as of unknown origin. A directory and a symlink cannot be something libfuse deflected.
	if [ -z "$base" ] || [ "$unverified" != "$((base+5))" ]; then fail "'$unverified' of unknown origin (expected '$base' + 5)"; return; fi
	# Without the location the user cannot get to it (it does not show up in a listing on Linux).
	# **With `pgfs:` in front** - a plain `/dir/name` pasted into rm points at the root of the OS, not at the mount.
	local text path; text=$("$BIN/pgfsctl" prune -c "$CONN" -s "$SCHEMA" 2>/dev/null)
	for path in "/$rel/$HID_A" "/$rel/données/été/$HID_A" "/$ROOT_NAME"; do
		if ! echo "$text" | grep -qF " pgfs:$path (inode "; then fail "the path is not in the output: pgfs:$path"; return; fi
	done
	# **An ordinary rm on the exact path removes it** (it is not hidden from path resolution).
	rm -- "${d:?}/${HID_C:?}" || { fail "rm on the exact path cannot remove it"; return; }
	if [ "$(stat -c %h "$d/plain.txt")" != "1" ]; then fail "the number of hard links does not go back to 1 after rm"; return; fi
	clean_hidden || { fail "cannot clean up (a hidden name is left)"; return; }
	pass
}

test_prune_check_ignores_only_unverified() {
	# ★ **With only names of unknown origin, `--check` is 0. An old row, a tombstone and orphan data still give 1.**
	#   It is not enough that the value is the same before and after - when it is 1 to begin with, a bug that counts the
	#   unknown ones goes unnoticed. Add one kind at a time and check.
	umount_all || { fail "precondition: cannot unmount"; return; }
	drop_dead_rows
	prune --apply >/dev/null
	if [ "$(check_rc)" != "0" ]; then fail "precondition: this FS has something to clean up or a tombstone (existing tombstones are not removed on their own; check and clear them first)"; return; fi
	mount_fs || { fail "mount"; return; }
	new_hidden_dir || { fail "cannot create the dedicated directory"; return; }
	local d="$NEW_DIR"
	printf 'KEEP' > "$d/$HID_A"; sleep 0.5
	# The unknown ones are shown while a mount is live as well (the deleting side is skipped as before).
	local json n; json=$(prune --apply); n=$(echo "$json" | jval fuse_hidden_unverified)
	if [ "$(echo "$json" | jval applied.skipped_because_live)" != "True" ]; then fail "the data side was not skipped although a mount is live"; return; fi
	if [ -z "$n" ] || [ "$n" -lt 1 ]; then fail "the names of unknown origin are not shown while a mount is live ('$n')"; return; fi
	umount_all || { fail "cannot unmount"; return; }

	local rc
	rc=$(check_rc); if [ "$rc" != "0" ]; then fail "--check exits $rc with only names of unknown origin (expected 0)"; return; fi
	make_stale_rows; q "delete from ${SCHEMA}.${PREFIX}mounts where mount_id = '$MARK_TOMB'" >/dev/null
	rc=$(check_rc); if [ "$rc" != "1" ]; then fail "--check exits $rc with only an old row (expected 1)"; cleanup_rows; return; fi
	prune --apply >/dev/null
	rc=$(check_rc); if [ "$rc" != "0" ]; then fail "--check exits $rc after the old row was cleaned up (expected 0)"; cleanup_rows; return; fi
	make_stale_rows; q "delete from ${SCHEMA}.${PREFIX}mounts where mount_id = '$MARK_PLAIN'" >/dev/null
	rc=$(check_rc); if [ "$rc" != "1" ]; then fail "--check exits $rc with only a tombstone (expected 1)"; cleanup_rows; return; fi
	prune --apply >/dev/null
	rc=$(check_rc); if [ "$rc" != "1" ] || ! row_exists "$MARK_TOMB"; then fail "the tombstone is gone after the cleanup (--check = $rc)"; cleanup_rows; return; fi
	cleanup_rows
	make_orphan_data || { fail "cannot create the orphan data (a precondition)"; return; }
	rc=$(check_rc); if [ "$rc" != "1" ]; then fail "--check exits $rc with only orphan data (expected 1)"; return; fi
	prune --apply >/dev/null
	if orphan_row_exists; then fail "the orphan data is still there"; return; fi
	rc=$(check_rc); if [ "$rc" != "0" ]; then fail "--check exits $rc after the orphan data was cleaned up (expected 0)"; return; fi

	mount_fs || { fail "remount"; return; }
	local body; body=$(cat "$d/$HID_A" 2>/dev/null)
	if [ "$body" != "KEEP" ]; then fail "the cleanup damaged a user's file ('$body')"; return; fi
	clean_hidden || { fail "cannot clean up"; return; }
	pass
}

test_prune_unverified_path_is_unambiguous() {
	# ★ **One entry fits on one line, and two different places never print the same.** A parent whose name contains a newline
	#   and a parent literally named `\u000a` are different, so `\` itself becomes `\\`. A row whose parents cannot be
	#   followed does not make a fragment look like a path.
	umount_all || { fail "precondition: cannot unmount"; return; }
	drop_dead_rows
	mount_fs || { fail "mount"; return; }
	new_hidden_dir || { fail "cannot create the dedicated directory"; return; }
	local d="$NEW_DIR" rel="${NEW_DIR#"$MNT"/}"
	mkdir "$d/"$'a\nb' "$d/"'a\u000ab' && printf 'NL' > "$d/"$'a\nb'"/$HID_A" && printf 'BS' > "$d/"'a\u000ab'"/$HID_A" || { fail "creating"; return; }
	sleep 0.5
	umount_all || { fail "cannot unmount"; return; }
	# Make one row without a parent (a negative parent_id does not exist). created_by marks it as ours.
	q "insert into ${SCHEMA}.${PREFIX}inode (parent_id, name, uname, gname, st_mode, created_by, updated_by)
	   values (-870087, '$HID_B', 'prunetest', 'prunetest', 33188, 'prunetest087', 'prunetest087')" >/dev/null
	local text ok=1 why=""
	text=$("$BIN/pgfsctl" prune -c "$CONN" -s "$SCHEMA" 2>/dev/null)
	if ! echo "$text" | grep -qF "pgfs:/$rel/"'a\u000ab'"/$HID_A "; then ok=0; why="a parent with a newline is not printed on one line"; fi
	if ! echo "$text" | grep -qF "pgfs:/$rel/"'a\\u000ab'"/$HID_A "; then ok=0; why="it cannot be told from a literal \\u000a"; fi
	if ! echo "$text" | grep -F "parent -870087" | grep -qF "path unknown"; then ok=0; why="the row without a parent gives no reason"; fi
	if echo "$text" | grep -F "parent -870087" | grep -qF "pgfs:"; then ok=0; why="the row without a parent is made to look like a path"; fi
	q "delete from ${SCHEMA}.${PREFIX}inode where parent_id = -870087 and created_by = 'prunetest087'" >/dev/null
	mount_fs || { fail "remount"; return; }
	clean_hidden || { fail "cannot clean up"; return; }
	if [ "$ok" != "1" ]; then fail "$why"; return; fi
	pass
}

test_prune_keeps_real_leftover_after_kill() {
	# ★ **Even a real leftover of libfuse is not deleted automatically, because the name alone cannot tell it from a user's
	#   file** (v0.2.3). Checked up to it being shown as of unknown origin and rm on the exact path removing it.
	#   At the same time, **right after a `kill -9` the live gate must not catch it** (the pid test on the same host).
	umount_all || { fail "precondition: cannot unmount"; return; }
	if mountpoint -q "$MNT"; then fail "precondition: it is still mounted"; return; fi
	drop_dead_rows
	mount_fs || { fail "mount"; return; }
	new_hidden_dir || { fail "cannot create the dedicated directory"; return; }
	local d="$NEW_DIR" rel="${NEW_DIR#"$MNT"/}"
	printf 'HIDDENBODY' > "$d/h.txt"
	sleep 0.5
	local pid mount_id; pid=$(own_mount_pid)
	if [ -z "$pid" ]; then fail "cannot narrow our own mount down to one pid, so not killing anything (stopped)"; return; fi
	mount_id=$(q "select mount_id from ${SCHEMA}.${PREFIX}mounts where pid = $pid and mountpoint = '$MNT'")
	if [ -z "$mount_id" ] || [ "$(echo "$mount_id" | wc -l)" != "1" ]; then fail "cannot narrow the registry down to one row for pid $pid, so not killing anything (stopped)"; return; fi
	local base; base=$(prune | jval fuse_hidden_unverified)
	local dir_id file_id hidden
	dir_id=$(q "select id from ${SCHEMA}.${PREFIX}inode where parent_id = 0 and name = '$rel'" | head -1)
	file_id=$(q "select id from ${SCHEMA}.${PREFIX}inode where parent_id = ${dir_id:--1} and name = 'h.txt'" | head -1)
	if [ -z "$dir_id" ] || [ -z "$file_id" ]; then fail "precondition: the created file is not in the database"; return; fi
	exec 9< "$d/h.txt"
	rm -- "${d:?}/h.txt"
	# **First confirm that libfuse deflected it** (the same inode has been renamed). Skipping on 0 would look green without
	# having checked the protection at all.
	hidden=$(q "select name from ${SCHEMA}.${PREFIX}inode where parent_id = $dir_id and id = $file_id" | head -1)
	case "$hidden" in
		.fuse_hidden????????????????) ;;
		*) fail "an unlink of an open file was not deflected ('$hidden') (the precondition does not hold)"; exec 9<&-; return ;;
	esac
	kill -9 "$pid" 2>/dev/null
	exec 9<&-
	fusermount3 -u "$MNT" 2>/dev/null
	local i=0; while [ $i -lt 100 ]; do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; i=$((i+1)); done
	if mountpoint -q "$MNT"; then fail "cannot unmount after the kill"; return; fi

	# ★ **Fire it as is, without calling `drop_dead_rows` and without `--force`.**
	#   The row of a `kill -9` keeps **a heartbeat from a few seconds ago**, so deciding liveness by the heartbeat alone
	#   means **no cleanup for the 90 seconds after a crash** = **exactly when a cleanup is wanted most**.
	#   Now **the pid is checked too on the same host** (docs/Pgfsctl.md, the prune section).
	#   Firing `--force` first would delete the dead row and this decision could no longer be observed.
	#
	#   ⚠ **This decision breaks quietly when the host names are compared the wrong way.** The registering side writes
	#     `Dns.GetHostName()` (the **FQDN** on Linux), while `Environment.MachineName` returns **the short name**, so
	#     comparing with that **does not match and it is taken as "another host" = live, on the safe side**.
	#     **On Windows both return the same value, so it does not surface.**
	#     **When this fails, suspect the way the host names are compared first.**
	apply_really_ran --apply || { fail "the cleanup right after the kill did not run: $APPLY_ERR"; return; }
	if row_exists "$mount_id"; then fail "the registry row of the killed mount was not cleaned up"; return; fi
	apply_really_ran --apply --force || { fail "$APPLY_ERR"; return; }
	local n; n=$(prune | jval fuse_hidden_unverified)
	if [ -z "$base" ] || [ "$n" != "$((base+1))" ]; then fail "a real leftover is not shown as of unknown origin ('$n' / expected '$base' + 1)"; return; fi
	mount_fs || { fail "remount"; return; }
	local body; body=$(cat "$d/$hidden" 2>/dev/null)
	if [ "$body" != "HIDDENBODY" ]; then fail "the leftover was deleted or damaged ('$body')"; return; fi
	rm -- "${d:?}/${hidden:?}" || { fail "rm on the exact path cannot remove it"; return; }
	if ! rmdir "$d"; then fail "cannot remove the parent after rm"; return; fi
	pass
}

# ----- v0.2.4: right before deleting, check again that the state has not changed since the scan -----

RECHECK_GONE="PRUNETEST-RECHECK-A"
RECHECK_BACK="PRUNETEST-RECHECK-B"
RECHECK_NAME="prunetest_recheck_revived"
RECHECK_FN="${SCHEMA}.pgfs_prunetest_slow_delete"
recheck_cleanup() {
	q "drop trigger if exists pgfs_prunetest_slow_delete on ${SCHEMA}.${PREFIX}mounts" >/dev/null
	q "drop function if exists ${RECHECK_FN}()" >/dev/null
	q "delete from ${SCHEMA}.${PREFIX}mounts where mount_id in ('$RECHECK_GONE','$RECHECK_BACK')" >/dev/null
	q "delete from ${SCHEMA}.${PREFIX}inode where parent_id = 0 and name = '$RECHECK_NAME'" >/dev/null
	if [ -n "${ORPHAN_ID:-}" ]; then
		q "delete from ${SCHEMA}.${PREFIX}data_chunk where data_id = $ORPHAN_ID" >/dev/null
		q "delete from ${SCHEMA}.${PREFIX}data where id = $ORPHAN_ID" >/dev/null
	fi
}

test_prune_rechecks_state_right_before_delete() {
	# ★ **Whatever changed state after the scan is not deleted** (v0.2.4).
	#   Up to v0.2.3 the list decided by the scan was deleted as it was. A registration row whose heartbeat came back
	#   after the scan was deleted, and so was data that an inode came to reference after the scan (the latter leaves
	#   a file that has a name but no content).
	#
	#   **To get in between the scan and the delete, a trigger that slows down the DELETE of the first row is attached.**
	#   The registration rows are deleted in host order, so while the DELETE of A (the first) is asleep, the heartbeat
	#   of B (the later one) is advanced and a reference is attached to the orphan data.
	#   If the interruption is too early (before the scan), B looks live and the data side is skipped; if it is too
	#   late, both B and the data are deleted. **It fails whichever way it misses**, so a drift in timing cannot turn
	#   it green.
	umount_all
	drop_dead_rows
	prune --apply >/dev/null
	recheck_cleanup
	local old="(now() at time zone 'UTC') - interval '2 days'" id
	for id in "$RECHECK_GONE:prunetest-a" "$RECHECK_BACK:prunetest-b"; do
		q "insert into ${SCHEMA}.${PREFIX}mounts (mount_id, host, pid, mountpoint, mode, started_at, heartbeat_at, config, stats)
		   values ('${id%%:*}', '${id##*:}', 999094, '/tmp/prunetest', 'fuse', $old, $old, '{}'::jsonb, '{}'::jsonb)" >/dev/null
	done
	make_orphan_data || { fail "cannot create the orphan data (a precondition)"; recheck_cleanup; return; }
	q "insert into ${SCHEMA}.${PREFIX}data_chunk (data_id, chunk_index, payload, created_by, updated_by)
	   values ($ORPHAN_ID, 0, 'RECHECKBODY'::bytea, 'prunetest', 'prunetest')" >/dev/null
	if ! q "create function ${RECHECK_FN}() returns trigger language plpgsql as \$\$begin if old.mount_id = '$RECHECK_GONE' then perform pg_sleep(4); end if; return old; end\$\$" >/dev/null \
		|| ! q "create trigger pgfs_prunetest_slow_delete before delete on ${SCHEMA}.${PREFIX}mounts for each row execute function ${RECHECK_FN}()" >/dev/null; then
		skip "cannot attach the trigger that slows the DELETE down (the privileges, or the kind of table)"; recheck_cleanup; return
	fi

	local out; out="$(mktemp)"
	prune --apply > "$out" &
	local bg=$!
	sleep 1.5
	# The DELETE of A should be asleep at this point. Advance the heartbeat of B and attach a reference to the data that was an orphan.
	q "update ${SCHEMA}.${PREFIX}mounts set heartbeat_at = (now() at time zone 'UTC') where mount_id = '$RECHECK_BACK'" >/dev/null
	q "insert into ${SCHEMA}.${PREFIX}inode (parent_id, name, uname, gname, st_mode, data_id, created_by, updated_by)
	   values (0, '$RECHECK_NAME', 'prunetest', 'prunetest', 33188, $ORPHAN_ID, 'prunetest', 'prunetest')" >/dev/null
	wait "$bg"
	local json; json="$(cat "$out")"; rm -f "$out"

	local failed=""
	if [ "$(echo "$json" | jval applied.skipped_because_live)" != "False" ]; then failed="the data side was skipped by the live gate (the interruption came before the scan)"; fi
	if [ -z "$failed" ] && row_exists "$RECHECK_GONE"; then failed="the row whose heartbeat stayed old (A) was not deleted"; fi
	if [ -z "$failed" ] && ! row_exists "$RECHECK_BACK"; then failed="the row whose heartbeat came back after the scan (B) was deleted"; fi
	if [ -z "$failed" ] && ! orphan_row_exists; then failed="the data that came to be referenced after the scan was deleted"; fi
	if [ -z "$failed" ] && [ "$(q "select count(*) from ${SCHEMA}.${PREFIX}data_chunk where data_id = $ORPHAN_ID" | head -1)" != "1" ]; then failed="the chunk of the data that came to be referenced after the scan was deleted"; fi
	if [ -z "$failed" ] && [ "$(echo "$json" | jval applied.mounts_kept)" != "1" ]; then failed="applied.mounts_kept is not 1 ($(echo "$json" | jval applied.mounts_kept))"; fi
	if [ -z "$failed" ] && [ "$(echo "$json" | jval applied.orphan_data_kept)" != "1" ]; then failed="applied.orphan_data_kept is not 1 ($(echo "$json" | jval applied.orphan_data_kept))"; fi
	recheck_cleanup
	if [ -n "$failed" ]; then fail "$failed"; return; fi
	pass
}

# ===== run =====

if ! command -v fusermount3 >/dev/null 2>&1; then
	echo "${RED}fusermount3 is missing${NC}" >&2; exit 2
fi
if [ -z "$DB_NAME" ] || ! command -v "$PSQL_BIN" >/dev/null 2>&1 || [ "$(q 'select 1')" != "1" ]; then
	echo "${RED}cannot connect to the database with psql${NC} (pass the real path of psql in PGFS_PSQL)" >&2
	exit 2
fi

echo "${BLUE}=== pgfs prune tests ===${NC}"
echo "setting : $SETTING_FILE"
echo "schema  : $SCHEMA"
echo ""

run test_prune_dry_run_changes_nothing
run test_prune_removes_stale_mount_rows
run test_prune_keeps_tombstones
run test_prune_live_gate_blocks_data
run test_prune_live_gate_survives_stale_heartbeat
run test_prune_rejects_small_grace
run test_prune_refuses_data_without_mounts_table
run test_heartbeat_reregisters_after_row_loss
run test_prune_removes_orphan_data_when_idle
run test_prune_keeps_user_named_fuse_hidden
run test_prune_never_deletes_unverified_hidden_names
run test_prune_check_ignores_only_unverified
run test_prune_unverified_path_is_unambiguous
run test_prune_keeps_real_leftover_after_kill
run test_prune_rechecks_state_right_before_delete
run test_mount_start_reaps_same_host_dead_rows
run test_prune_treats_same_host_dead_row_as_stale
run test_prune_check_exit_code
run test_prune_rejects_unknown_options
run test_ctl_exit1_when_db_unreachable
run test_ctl_does_not_echo_connection_argument
run test_config_set_live_exit1_when_db_unreachable
run test_ctl_rejects_missing_setting_file
run test_status_folds_old_rows
run test_forget_tombstone_by_id
run test_forget_tombstone_refuses_non_tombstone

cleanup_rows
# Cleaning up after a test that failed half way: again **only what this script made**.
if [ ${#MY_DIRS[@]} -gt 0 ] || [ ${#MY_ROOT_FILES[@]} -gt 0 ]; then
	mountpoint -q "$MNT" 2>/dev/null || mount_fs
	clean_hidden || echo "${YELLOW}not fully cleaned up${NC}: ${MY_DIRS[*]-} ${MY_ROOT_FILES[*]-}" >&2
fi
rm -rf -- "${MNT:?}/prunetest" 2>/dev/null
umount_all

echo ""
echo "${BLUE}===========================================${NC}"
echo "Results: ${GREEN}$PASSED passed${NC}, ${RED}$FAILED failed${NC}, ${YELLOW}$SKIPPED skipped${NC} (out of $TOTAL)"
if [ $FAILED -gt 0 ]; then
	echo "${RED}Failed tests:${NC}"
	for name in "${FAILED_NAMES[@]}"; do echo "  - $name"; done
	exit 1
fi

# ===== do not go green on zero tests =====
#
# "It did not fall over" and "it was checked" are different things. When a typo in TEST_FILTER or a missing
# prerequisite (psql not being resolvable, say) means not a single test ran, or every one was skipped,
# without this exit 0 would be treated as success.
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
