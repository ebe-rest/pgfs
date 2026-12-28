namespace Pgfs.Core.Api;

using System.Collections.Generic;
using System.Linq;
using Logging;
using Utility;

/// <summary>
/// **Cleans up what an abnormal termination left behind** (docs/handle-context.md, stage C-3). The body of `pgfsctl prune`.
///
/// <para>
/// All three kinds of leftovers are **the same shape of problem** - nobody cleans up after a mount that
/// died abnormally:
/// </para>
/// <list type="number">
///   <item><b>Rows in <c>{prefix}mounts</c></b>: they are only removed on a clean exit, so every
///     <c>kill -9</c> leaves one behind (99 rows accumulated during testing). **The only harm is how
///     status looks.**</item>
///   <item><b>Orphaned data rows</b>: stage C-2 keeps the body alive while a handle is open, so **if the
///     daemon dies in the middle, a data row nobody references is left behind**. It does not appear in the
///     namespace, but it does count towards <c>df</c>.</item>
///   <item><b><c>.fuse_hidden*</c></b>: the trace left when libfuse with <c>hard_remove = 0</c> turned an
///     unlink-while-open into a rename. It is left behind, content and all, when the daemon is killed with
///     <c>kill -9</c> or when the unlink at the last close did not reach the database.
///     **The name alone cannot tell it from a user's file, so it is only shown and never deleted** (v0.2.3,
///     <see cref="ScanUnverifiedHidden"/>).</item>
/// </list>
///
/// <para>
/// <b>There is one shared danger</b>: **deleting something a currently live mount is still using breaks it**.
/// That is why **the liveness test differs per kind of leftover**:
/// </para>
/// <list type="bullet">
///   <item>A <c>mounts</c> row (**whose only harm is cosmetic**) is removed once its heartbeat is old enough.</item>
///   <item>**The side that deletes data** (orphaned data) requires that **no live mount exists at all**.
///     Judging by heartbeat age alone and deleting the rows first would make **a live mount that merely lost
///     its heartbeat to a database problem** invisible to the next run, cascading into deleting a body that
///     is still in use.</item>
/// </list>
///
/// <para>
/// <b>The same condition is what keeps pending inodes out of it.</b> A pending inode of metadata write-back
/// **exists only in the memory of a running mount**, so its data row looks unreferenced.
/// Requiring that **no live mount exists at all** avoids that structurally.
/// </para>
/// </summary>
public sealed class PruneAdmin
{
	// **The 90-second heartbeat threshold (StatusAdmin's live display) is not used here.**
	// prune's liveness test is "the pid on the same host, live until the grace period on another host" (review H-3).
	// Cutting at 90 seconds deletes the body of **a live mount that merely lost its heartbeat to a stalled database**.
	// Live for display (status) and live for "is it safe to delete data" (prune) are **different questions**.

	/// <summary>
	/// The default heartbeat age after which a <c>{prefix}mounts</c> row may be removed (one hour).
	/// **It is also the limit up to which a row from another host is treated as live** (<see cref="IsLive"/>).
	/// </summary>
	public const long DefaultMountsGraceSeconds = 3600;

	/// <summary>
	/// **The lower bound** of <c>--mounts-older-than</c> (10 minutes = 20 heartbeats of 30 seconds).
	/// <para>
	/// The grace doubles as **the limit up to which a row from another host is treated as live**
	/// (<see cref="IsLive"/>). Passing a small value, 0 or a negative one would **drop the row of a mount that is
	/// alive on another host as stale, take it out of the live check at the same time, and run the data-deleting
	/// side**. A row removed that way is not brought back by the heartbeat's UPDATE, so it would keep being
	/// invisible and keep being removed by every later prune.
	/// </para>
	/// </summary>
	public const long MinMountsGraceSeconds = 600;

	private readonly string connectionString;
	private readonly string schemaName;
	private readonly string tablePrefix;

	public PruneAdmin(string connectionString, string schemaName, string tablePrefix) {
		this.connectionString = connectionString;
		this.schemaName = schemaName;
		this.tablePrefix = tablePrefix;
	}

	// The same quoting rule as the other entry points (Api / StatusAdmin / mkfs). This one used to quote **always**, so with
	// a schema name or a prefix that has an upper-case letter (which PostgreSQL folded to lower case when creating it) the
	// tables were not found and prune failed with exit 1.
	private string QualifiedTable(string name) => $"{Pg.QuoteIdentifier(this.schemaName)}.{Pg.QuoteIdentifier(this.tablePrefix + name)}";

	/// <summary>Counts the leftovers (**read-only**).</summary>
	public PruneReport Scan(long mountsGraceSeconds) {
		if (mountsGraceSeconds < MinMountsGraceSeconds) {
			throw new System.ArgumentOutOfRangeException(
				nameof(mountsGraceSeconds),
				mountsGraceSeconds,
				$"The grace must be at least {MinMountsGraceSeconds} seconds (so that a mount alive on another host is not treated as dead)");
		}
		var report = new PruneReport { MountsGraceSeconds = mountsGraceSeconds };
		this.ScanMounts(report);
		this.ScanOrphanData(report);
		this.ScanUnverifiedHidden(report);
		return report;
	}

	private void ScanMounts(PruneReport report) {
		var sql = $@"SELECT mount_id, host, pid, mountpoint,
				EXTRACT(EPOCH FROM ((now() AT TIME ZONE 'UTC') - heartbeat_at))::bigint AS hb_age,
				heartbeat_at::text AS hb_seen,
				COALESCE((stats->>'unflushedLoss')::int, 0) AS loss
			FROM {this.QualifiedTable("mounts")} ORDER BY host, mountpoint";
		List<dynamic> rows;
		try {
			rows = Pg.Query<dynamic>(this.connectionString, sql).ToList();
		} catch (System.Exception ex) {
			Logger.Warning("prune: cannot read the mounts registry (the table may not exist yet): ", ex.Message);
			report.MountsTablePresent = false;
			return;
		}
		foreach (var row in rows) {
			var entry = new PruneMount {
				MountId = (string)row.mount_id,
				Host = (string)row.host,
				Pid = (long)row.pid,
				Mountpoint = (string)row.mountpoint,
				HeartbeatAgeSeconds = (long)row.hb_age,
				HeartbeatSeen = (string)row.hb_seen,
				UnflushedLoss = (int)row.loss,
			};
			// The liveness test **depends on the host** (see IsLive below).
			var live = this.IsLive(entry, report.MountsGraceSeconds);
			if (live) { report.LiveMounts.Add(entry); }
			// **Tombstones (B-2) are never removed.** They drive the warning on the next mount, so an operator
			// reviews them and deletes them by hand.
			if (entry.UnflushedLoss > 0) {
				report.Tombstones.Add(entry);
				continue;
			}
			// **An old row that may be removed = a row that is not alive** (v0.2.2). On the same host, a dead pid is
			// enough and the heartbeat is not waited for - only "the heartbeat is older than the grace (3600 seconds by
			// default)" used to be checked, so the old row of a mount brought up again on the same host stayed for an
			// hour. Rows of other hosts are decided by IsLive with the grace, as before (older than the grace = old row).
			if (live) { continue; }
			report.StaleMounts.Add(entry);
		}
	}

	/// <summary>
	/// **Whether the mount behind this row is alive.** This decides whether the data-deleting side may run.
	/// <para>
	/// <b>On the same host the answer is whether the pid is alive; the heartbeat is not consulted.</b>
	/// There are two directions to get wrong, and **neither one alone is enough**:
	/// </para>
	/// <list type="bullet">
	///   <item><b>Demotion</b>: a row killed with <c>kill -9</c> keeps a fresh heartbeat, so **for the
	///     90 seconds right after it died it still looks live**. Cleanup of the data side stalls for that
	///     window, which means **it cannot clean up exactly when there is most to clean up** (measured).</item>
	///   <item><b>Promotion</b>: **a live mount that merely lost its heartbeat to a database problem or a
	///     stall** is treated as dead when only the heartbeat is consulted. Running against it **deletes a
	///     body that is still open**. The two used to be ANDed together, so **promotion had no effect and
	///     the span from 90 seconds to the grace period was a blind zone that was neither live nor stale**
	///     (review H-3).</item>
	/// </list>
	/// <para>
	/// <b>A row from another host offers no pid to check</b>, so it is **treated as live until the grace
	/// period (<c>--mounts-older-than</c>, 3600 seconds by default) has passed**. Cutting here at the
	/// 90-second heartbeat would **delete the body of a mount on another host that merely hit a temporary
	/// database stall**. A row past the grace period is also a <c>StaleMounts</c> deletion candidate in the
	/// same run, so by then the basis for the question is gone anyway.
	/// </para>
	/// </summary>
	private bool IsLive(PruneMount entry, long mountsGraceSeconds) {
		// **Compare with the same API the registration side used.** `{prefix}mounts.host` is written by `Api`
		// using `Dns.GetHostName()`, and **on Linux that is the FQDN while `Environment.MachineName` is the
		// short name**, so comparing against the latter **decides "another host" for what is in fact the same
		// host, errs on the safe side, and stalls the data-side cleanup forever**
		// (measured on Linux: `host.example.internal` versus `host`).
		// **Comparing only the first label** is not done, because it **would treat same-named hosts in
		// different domains as identical**.
		if (!string.Equals(entry.Host, System.Net.Dns.GetHostName(), System.StringComparison.OrdinalIgnoreCase)) {
			return entry.HeartbeatAgeSeconds < mountsGraceSeconds;
		}
		return this.PidLooksAlive(entry);
	}

	/// <summary>
	/// **For a row on the same host, whether the pid still belongs to its owner.**
	/// A pid can be reused, so **the process name is checked for being one of ours** as well.
	/// </summary>
	private bool PidLooksAlive(PruneMount entry) {
		try {
			var process = System.Diagnostics.Process.GetProcessById((int)entry.Pid);
			var name = process.ProcessName;
			if (name.StartsWith("assign.pgfs", System.StringComparison.OrdinalIgnoreCase)) { return true; }
			if (name.StartsWith("mount.pgfs", System.StringComparison.OrdinalIgnoreCase)) { return true; }
			// The pid is alive but belongs to a different process = it was reused. The owner of this row is dead.
			Logger.Debug("prune: pid ", entry.Pid, " is a different process (", name, "), so the row is treated as dead");
			return false;
		} catch (System.ArgumentException) {
			// No such pid = dead.
			return false;
		} catch (System.Exception ex) {
			// When it cannot be decided, err **on the safe side** (assume it is alive).
			Logger.Warning("prune: cannot determine whether pid ", entry.Pid, " is alive: ", ex.Message);
			return true;
		}
	}

	/// <summary>
	/// **Removes the dead rows of this host** (called at mount / assign startup, v0.2.2). <paramref name="ownMountId"/>
	/// (our own row) and tombstones are kept. The test is the same as prune's (<see cref="IsLive"/> - on the same host
	/// the pid decides and the heartbeat is not looked at). **Rows of other hosts are left alone** - their pid cannot be
	/// checked, and a mount that has only stalled could be taken for dead (<c>pgfsctl prune</c> handles those with the
	/// grace). Returns the number of rows removed; 0 when the registry cannot be read.
	/// </summary>
	public int ReapDeadRowsOfThisHost(string ownMountId) {
		var report = new PruneReport { MountsGraceSeconds = DefaultMountsGraceSeconds };
		this.ScanMounts(report);
		var host = System.Net.Dns.GetHostName();
		var deleted = 0;
		foreach (var mount in report.StaleMounts) {
			if (mount.MountId == ownMountId) { continue; }
			if (!string.Equals(mount.Host, host, System.StringComparison.OrdinalIgnoreCase)) { continue; }
			deleted += Pg.Execute(
				this.connectionString,
				this.DeleteStaleMountSql(),
				new { id = mount.MountId, seen = mount.HeartbeatSeen });
		}
		return deleted;
	}

	/// <summary>
	/// **Removes one gravestone** (<c>pgfsctl prune --forget-tombstone</c>, v0.2.2), for an operator who has reviewed
	/// the loss to clear it away explicitly. **The condition includes "loss &gt; 0"**, so a mistaken id never removes a
	/// live row or an ordinary old row (removing registry rows by name is not made possible). Returns the number of
	/// rows removed (0 or 1).
	/// </summary>
	public int ForgetTombstone(string mountId) {
		return Pg.Execute(
			this.connectionString,
			$"DELETE FROM {this.QualifiedTable("mounts")} WHERE mount_id = @id AND COALESCE((stats->>'unflushedLoss')::int, 0) > 0",
			new { id = mountId });
	}

	/// <summary>
	/// Collects **data rows that no inode references**.
	/// <para>
	/// **Two queries are issued and the difference is taken on the client.** `data` and `inode` have
	/// **different distribution keys**, so on Citus an anti-join turns into a repartition join and is
	/// rejected (measured: even a join between inodes produced
	/// <c>the query contains a join that requires repartitioning</c>). prune is an administrative command,
	/// so two round trips plus a local set operation are good enough.
	/// </para>
	/// </summary>
	private void ScanOrphanData(PruneReport report) {
		var dataIds = Pg.Query<long>(this.connectionString, $"SELECT id FROM {this.QualifiedTable("data")}").ToList();
		if (dataIds.Count == 0) { return; }
		var used = new HashSet<long>(Pg.Query<long>(
			this.connectionString,
			$"SELECT DISTINCT data_id FROM {this.QualifiedTable("inode")} WHERE data_id IS NOT NULL"));
		var orphans = dataIds.Where(id => !used.Contains(id)).ToList();
		if (orphans.Count == 0) { return; }
		report.OrphanDataIds = orphans;
		report.OrphanDataBytes = Pg.Query<long?>(
			this.connectionString,
			$"SELECT COALESCE(sum(total_size), 0) FROM {this.QualifiedTable("data")} WHERE id = ANY(@ids)",
			new { ids = orphans }).FirstOrDefault() ?? 0;
	}

	/// <summary>
	/// Collects the rows for which **the name alone cannot decide whether libfuse deflected them or a user made
	/// them** (**they are not deleted**; v0.2.3).
	/// <para>
	/// Up to v0.2.2 the name <c>.fuse_hidden</c> plus 16 hex digits was enough to call it a leftover and delete it.
	/// A file a user had given such a name **disappeared, content and all**, and for a directory only the inode row
	/// went, so **the subtree in it could no longer be reached**. As long as the database holds nothing that proves
	/// it is a leftover, the location is shown and the decision is left to a person (an ordinary <c>rm</c> on the
	/// exact path removes it).
	/// </para>
	/// <para>
	/// <b>The SQL only does a coarse pre-filter; the accept/reject decision is funnelled through
	/// <see cref="Api.MayBeLibfuseHidden"/></b> (the same function as the listing side).
	/// <c>_</c> is a LIKE wildcard, so an <c>ESCAPE</c> is added.
	/// </para>
	/// </summary>
	private void ScanUnverifiedHidden(PruneReport report) {
		var sql = $"SELECT id, parent_id, name, st_mode, st_size FROM {this.QualifiedTable("inode")} WHERE name LIKE @pattern ESCAPE '\\' ORDER BY id";
		var rows = Pg.Query<dynamic>(this.connectionString, sql, new { pattern = @".fuse\_hidden%" }).ToList();
		// Many rows can share a parent, so the path of a parent is reused within one scan.
		var parentPaths = new Dictionary<long, string?>();
		foreach (var row in rows) {
			if (!Api.MayBeLibfuseHidden((string)row.name, (int)row.st_mode)) { continue; }
			var parentId = (long)row.parent_id;
			if (!parentPaths.TryGetValue(parentId, out string? parentPath)) {
				parentPath = this.ResolveDirectoryPath(parentId);
				parentPaths[parentId] = parentPath;
			}
			report.UnverifiedHidden.Add(new PruneInode {
				Id = (long)row.id,
				ParentId = parentId,
				Name = (string)row.name,
				Size = (long)row.st_size,
				ParentPath = parentPath,
			});
		}
	}

	/// <summary>
	/// Builds the path of a directory within the filesystem by following the parents up to the root (always ends in
	/// <c>/</c>). **null when a parent is missing or there is a cycle** - a fragment known only half way is not made to
	/// look like a complete path.
	/// </summary>
	private string? ResolveDirectoryPath(long directoryId) {
		var names = new List<string>();
		var visited = new HashSet<long>();
		var current = directoryId;
		// For the root both id and parent_id are 0. It ends here, **before the cycle test**.
		while (current != 0) {
			if (!visited.Add(current)) { return null; }
			var row = Pg.Query<dynamic>(
				this.connectionString,
				$"SELECT parent_id, name FROM {this.QualifiedTable("inode")} WHERE id = @id",
				new { id = current }).FirstOrDefault();
			if (row == null) { return null; }
			names.Add((string)row.name);
			current = (long)row.parent_id;
		}
		names.Reverse();
		return "/" + string.Concat(names.Select(name => name + "/"));
	}

	/// <summary>
	/// **The statement that deletes a registry row the scan judged "not alive"** (v0.2.4). **At the moment of deletion
	/// it checks that the row is still the one the scan saw.**
	/// <para>
	/// There are two conditions: <c>heartbeat_at</c> still has the value the scan saw (= not one heartbeat since then),
	/// and the row carries no loss (it is not a tombstone). A row whose heartbeat came back between the scan and the
	/// deletion belongs to a live mount, so it is kept. Up to v0.2.3 the row was deleted by <c>mount_id</c> alone, so
	/// such a row went too (the mount registers itself again on its next heartbeat, but until then <c>status</c> does
	/// not see it, and **a <c>prune</c> in that window could decide "nobody is running" and delete the data side**).
	/// </para>
	/// <para>
	/// <c>heartbeat_at</c> makes the round trip as a string. As a <c>DateTime</c> parameter Npgsql would send it as
	/// <c>timestamptz</c> and it would shift by the session time zone (docs/design/database.md).
	/// </para>
	/// </summary>
	private string DeleteStaleMountSql() {
		return $"DELETE FROM {this.QualifiedTable("mounts")} WHERE mount_id = @id AND heartbeat_at = @seen::timestamp AND COALESCE((stats->>'unflushedLoss')::int, 0) = 0";
	}

	/// <summary>Whether some inode references that data right now (the recheck just before deleting orphan data).</summary>
	private bool IsReferenced(long dataId) {
		return Pg.Query<int>(
			this.connectionString,
			$"SELECT 1 FROM {this.QualifiedTable("inode")} WHERE data_id = @id LIMIT 1",
			new { id = dataId }).Any();
	}

	/// <summary>
	/// Performs the cleanup. **Pass the result of <see cref="Scan"/> unchanged** (= only delete what was shown).
	/// <para>
	/// **The data-deleting side is skipped whenever even one live mount exists** (<paramref name="force"/>
	/// overrides this). `force` is meant to be used **after stopping every mount**.
	/// </para>
	/// <para>
	/// **Just before deleting, it checks again that nothing has changed since the scan** (v0.2.4). A registry row whose
	/// heartbeat moved after the scan, and data that an inode started to reference after the scan, are not deleted but
	/// counted in <see cref="PruneResult.MountsKept"/> / <see cref="PruneResult.OrphanDataKept"/>.
	/// </para>
	/// </summary>
	public PruneResult Apply(PruneReport report, bool force) {
		var result = new PruneResult();
		foreach (var mount in report.StaleMounts) {
			// **Check once more at the moment of deletion** (v0.2.4). A row whose heartbeat moved after the scan is alive, so it is not deleted.
			var deleted = Pg.Execute(
				this.connectionString,
				this.DeleteStaleMountSql(),
				new { id = mount.MountId, seen = mount.HeartbeatSeen });
			result.MountsDeleted += deleted;
			if (deleted == 0) { result.MountsKept++; }
		}
		// **When the registry cannot be read, nobody knows who is alive.** An empty `LiveMounts` means "cannot be
		// seen", not "there are none", so **the data-deleting side is left alone even with `force`**. The typical
		// case is a v0.1.0 filesystem mounted by v0.2.0 without migrating `{prefix}mounts`; firing there would
		// **remove the bodies that running mounts have open**.
		if (!report.MountsTablePresent) {
			result.SkippedBecauseUnknown = true;
			return result;
		}
		if (report.LiveMounts.Count > 0 && !force) {
			result.SkippedBecauseLive = true;
			return result;
		}
		// **The names of unknown origin (UnverifiedHidden) are left alone** (even with force). All that force lifts is
		// the protection of live mounts.
		foreach (var dataId in report.OrphanDataIds) {
			// **Check once more just before deleting** (v0.2.4). Data that an inode started to reference after the scan is no longer an orphan.
			// This comes before the chunks are deleted - deleting them first would leave a file that has a name but no content.
			// The recheck and the deletion are separate statements, so the window only shrinks from "scan to deletion" to
			// "the round trips for this one entry"; it does not disappear.
			if (this.IsReferenced(dataId)) {
				result.OrphanDataKept++;
				Logger.Information("prune: data ", dataId, " was referenced after the scan, so it is not deleted");
				continue;
			}
			// Removed range by range (so that a statement does not pass the command timeout on a large orphan; v0.2.3).
			using (var conn = Pg.OpenConnection(this.connectionString)) {
				ChunkDelete.DeleteAfter(conn, null, this.QualifiedTable("data_chunk"), dataId, -1);
			}
			result.OrphanDataDeleted += Pg.Execute(this.connectionString, $"DELETE FROM {this.QualifiedTable("data")} WHERE id = @id", new { id = dataId });
		}
		return result;
	}
}

/// <summary>The leftovers `prune` found (a read-only result).</summary>
public sealed class PruneReport
{
	public bool MountsTablePresent { get; set; } = true;
	public long MountsGraceSeconds { get; set; } = PruneAdmin.DefaultMountsGraceSeconds;

	/// <summary>Mounts considered alive. **This is what decides whether the data-deleting side may run.**</summary>
	public List<PruneMount> LiveMounts { get; } = new();

	/// <summary>Rows whose heartbeat is old enough and that carry no loss (deletion candidates).</summary>
	public List<PruneMount> StaleMounts { get; } = new();

	/// <summary>Tombstones that carry a loss (**never deleted here** - an operator reviews them and deletes them).</summary>
	public List<PruneMount> Tombstones { get; } = new();

	public List<long> OrphanDataIds { get; set; } = new();
	public long OrphanDataBytes { get; set; }

	/// <summary>
	/// The rows for which the name alone cannot decide whether libfuse deflected them or a user made them (**not
	/// deleted**). Not counted in <see cref="IsEmpty"/> either - counting them would make <c>--check</c> ring forever
	/// over a single thing that cannot be deleted.
	/// </summary>
	public List<PruneInode> UnverifiedHidden { get; } = new();

	public bool IsEmpty => this.StaleMounts.Count == 0 && this.OrphanDataIds.Count == 0;
}

/// <summary>One <c>{prefix}mounts</c> row as seen by `prune`.</summary>
public sealed class PruneMount
{
	public string MountId { get; set; } = "";
	public string Host { get; set; } = "";
	public long Pid { get; set; }
	public string Mountpoint { get; set; } = "";
	public long HeartbeatAgeSeconds { get; set; }

	/// <summary>The value of <c>heartbeat_at</c> the scan saw (a string). Used at deletion to check that it has not moved since.</summary>
	public string HeartbeatSeen { get; set; } = "";
	public int UnflushedLoss { get; set; }
}

/// <summary>An inode row as seen by `prune` (a <c>.fuse_hidden*</c> of unknown origin).</summary>
public sealed class PruneInode
{
	public long Id { get; set; }
	public long ParentId { get; set; }
	public string Name { get; set; } = "";
	public long Size { get; set; }

	/// <summary>The path of the parent directory within the filesystem (ends in <c>/</c>). **null when the parents cannot be followed to the root.**</summary>
	public string? ParentPath { get; set; }
}

/// <summary>The result of `prune --apply`.</summary>
public sealed class PruneResult
{
	public int MountsDeleted { get; set; }
	public int OrphanDataDeleted { get; set; }

	/// <summary>The number of registry rows that were stale in the scan but were **kept because the heartbeat had moved before the deletion** (v0.2.4).</summary>
	public int MountsKept { get; set; }

	/// <summary>The number of data rows that were orphans in the scan but were **kept because an inode referenced them before the deletion** (v0.2.4).</summary>
	public int OrphanDataKept { get; set; }

	/// <summary>A live mount existed, so **the data-deleting side was skipped**.</summary>
	public bool SkippedBecauseLive { get; set; }

	/// <summary>
	/// The registry could not be read, so **whether any mount is alive could not be decided** and the
	/// data-deleting side was skipped (**even with `force`**).
	/// </summary>
	public bool SkippedBecauseUnknown { get; set; }
}
