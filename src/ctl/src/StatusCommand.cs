namespace Pgfs.Ctl;

using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Nodes;
using Core.Api;

/// <summary>
/// The CLI front end of the <c>status</c> subcommand. Takes Layer 1 (the cluster activity listing) and
/// Layer 2 (the filesystem statistics) from <see cref="StatusAdmin"/> (Core) and prints them as text
/// (in sections) or with <c>--json</c>.
/// The design of record is docs/design/runtime-control-plane.md, the status section.
/// </summary>
public static class StatusCommand
{
	public static int Run(string[] opts) {
		var (json, _, conn, schema, prefix) = CliUtil.Resolve(opts);
		var admin = new StatusAdmin(conn, schema, prefix);
		var mounts = admin.ListMounts();
		var fs = admin.GetFsStats();
		if (json) {
			Console.WriteLine(JsonSerializer.Serialize(ToJson(mounts, fs), JsonOpts));
			return 0;
		}
		PrintText(mounts, fs);
		return 0;
	}

	private static readonly JsonSerializerOptions JsonOpts = new() { WriteIndented = true };

	/// <summary>
	/// Lists in red the mounts that exited leaving a loss behind (the gravestones, B-2). **They never go away
	/// on their own**, so the operator deletes them once they have been seen. With the default way of starting
	/// up neither the log nor the exit code reaches anyone, so this is the main place it gets noticed.
	/// </summary>
	private static void PrintLossRows(MountsStatus mounts) {
		var lost = new List<MountInfo>();
		foreach (var m in mounts.Mounts) {
			if (m.UnflushedLoss > 0) { lost.Add(m); }
		}
		if (lost.Count == 0) { return; }
		Console.WriteLine();
		Console.WriteLine(Red($"  !! write-back UNFLUSHED LOSS ({lost.Count} mount(s))"));
		foreach (var m in lost) {
			Console.WriteLine($"     {m.Host} {m.Mountpoint}: {m.UnflushedLoss} item(s) were lost (endedAt {Pgfs.Core.Api.Api.FormatUtcStamp(m.EndedAt)} / mount_id {m.MountId})");
		}
		Console.WriteLine("     delete them once they have been seen: pgfsctl prune --forget-tombstone <mount_id> --apply (all for every one)");
	}

	/// <summary>
	/// Whether a row is **folded away** in the list and in Layer 3 (v0.2.2): a row whose heartbeat is older than
	/// <see cref="PruneAdmin.MinMountsGraceSeconds"/> (10 minutes) and that is not a tombstone = a row that is most likely
	/// no longer running. **Rows that stopped recently are not folded** - they are the clue for finding a live mount whose
	/// heartbeat has only stopped because of a database failure, so they are still shown with the red [stale].
	/// Every row used to be listed, so once the leftovers of `kill -9` piled up Layer 3 became unreadable.
	/// </summary>
	private static bool Folded(MountInfo m) {
		if (m.Live || m.UnflushedLoss > 0) { return false; }
		return m.HeartbeatAgeSeconds >= PruneAdmin.MinMountsGraceSeconds;
	}

	private static void PrintText(MountsStatus mounts, FsStats fs) {
		var liveCount = 0;
		var folded = 0;
		var notLive = 0;
		var tombstones = 0;
		foreach (var m in mounts.Mounts) {
			if (m.Live) {
				liveCount++;
			}
			if (Folded(m)) { folded++; }
			if (!m.Live && m.UnflushedLoss == 0) { notLive++; }
			if (m.UnflushedLoss > 0) { tombstones++; }
		}
		Console.WriteLine($"Mounts ({liveCount} live / {mounts.Mounts.Count} total):");
		PrintMountRows(mounts, folded, notLive, tombstones);
		PrintLayer3(mounts);
		Console.WriteLine();
		Console.WriteLine("Filesystem:");
		Console.WriteLine($"  target        : {fs.Target}");
		Console.WriteLine($"  schema/prefix : {fs.Schema} / {fs.Prefix}");
		Console.WriteLine($"  version       : {fs.Version}  (label: {fs.VolumeLabel})");
		Console.WriteLine($"  inodes        : {Count(fs.InodeCount)}");
		Console.WriteLine($"  files         : {Count(fs.FileCount)}");
		Console.WriteLine($"  chunks        : {Count(fs.ChunkCount)}");
		Console.WriteLine($"  used          : {StatusFormat.FormatBytes(fs.UsedBytes)} ({fs.UsedBytes} bytes)");
		Console.WriteLine($"  cluster_size  : {fs.ClusterSize}");
		Console.WriteLine($"  max_file_size : {StatusFormat.FormatBytes(fs.MaxFileSize)} ({fs.MaxFileSize} bytes)");
		Console.WriteLine($"  audit         : {StatusFormat.OnOff(fs.AuditEnabled)}");
		var citus = fs.Citus switch {
			true  => $"yes ({fs.CitusNodeCount} nodes: {string.Join(", ", fs.CitusNodes)})",
			false => "no",
		};
		Console.WriteLine($"  citus         : {citus}");
	}

	/// <summary>The body of the mount list. With the table missing, or nothing registered, it prints only the one line that says so.</summary>
	private static void PrintMountRows(MountsStatus mounts, int folded, int notLive, int tombstones) {
		if (!mounts.TablePresent) {
			Console.WriteLine("  ({prefix}mounts table not present — re-run mkfs to enable the registry)");
			return;
		}
		if (mounts.Mounts.Count == 0) {
			Console.WriteLine("  (no mounts registered)");
			return;
		}
		Console.WriteLine($"  {"HOST",-16} {"PID",-7} {"MODE",-6} {"MOUNTPOINT",-20} {"UPTIME",-9} {"HB-AGE",-8} LIVE");
		foreach (var m in mounts.Mounts) {
			if (Folded(m)) { continue; }
			var live = StatusFormat.YesNo(m.Live);
			// A gravestone (a row left by an exit with a loss) cannot be told apart by live/hb-age, so it is stated explicitly.
			if (m.UnflushedLoss > 0) { live = "ENDED"; }
			Console.WriteLine($"  {m.Host,-16} {m.Pid,-7} {m.Mode,-6} {m.Mountpoint,-20} {StatusFormat.FormatDuration(m.UptimeSeconds),-9} {StatusFormat.FormatDuration(m.HeartbeatAgeSeconds),-8} {live}");
		}
		if (folded > 0) {
			Console.WriteLine($"  +{folded} old row(s) (heartbeat at least {PruneAdmin.MinMountsGraceSeconds / 60} minutes ago; left out of the list and the detail - --json has them all)");
		}
		PrintLossRows(mounts);
		// **Say it in one line only when there is something to clean up** (v0.2.2). Only the cheap things are
		// counted (the registry rows). Orphaned data needs data / inode matching, which is heavy, so status does
		// not count it (the GUI calls status every 3 seconds).
		if (notLive + tombstones > 0) {
			Console.WriteLine();
			Console.WriteLine($"  can be cleaned up: rows not alive {notLive} / tombstones {tombstones} -> check with `pgfsctl prune` (it also counts orphaned data)");
		}
	}

	/// <summary>
	/// Layer 3 (the details of the running processes). Prints each mount's last heartbeat snapshot (the cache
	/// statistics plus the effective settings) as a section. With the table missing, or nothing registered, it prints nothing.
	/// </summary>
	private static void PrintLayer3(MountsStatus mounts) {
		if (!mounts.TablePresent || mounts.Mounts.Count == 0) {
			return;
		}
		Console.WriteLine();
		Console.WriteLine("Process detail (Layer 3 — last heartbeat snapshot):");
		foreach (var m in mounts.Mounts) {
			if (Folded(m)) { continue; }
			// The heartbeat has stopped = **every number below is as of that moment**.
			// On a failure that cannot write to the database even the error state does not reach here, so the staleness is made to stand out in red.
			var stale = "";
			if (!m.Live) { stale = Red($" [stale: heartbeat {StatusFormat.FormatDuration(m.HeartbeatAgeSeconds)} ago]"); }
			Console.WriteLine($"  {m.Host} pid {m.Pid} ({m.Mode}){stale}:");
			PrintCacheStats(m.StatsJson, m.HeartbeatAgeSeconds);
			PrintEffectiveConfig(m.ConfigJson);
		}
	}

	private static void PrintCacheStats(string statsJson, long hbAgeSeconds) {
		var node = StatusFormat.SafeParse(statsJson);
		if (node is not JsonObject obj) {
			Console.WriteLine("    (no stats snapshot)");
			return;
		}
		var inode = obj["inode"];
		if (inode != null) {
			var h = StatusFormat.NodeLong(inode["hits"]);
			var mi = StatusFormat.NodeLong(inode["misses"]);
			Console.WriteLine($"    inode cache  : {StatusFormat.NodeLong(inode["entries"])} entries / cap {StatusFormat.NodeLong(inode["capacity"])} / hit {StatusFormat.HitRatio(h, mi)} ({h} hit, {mi} miss, {StatusFormat.NodeLong(inode["evictions"])} evict)");
			PrintNegativeStats(inode);
		}
		var content = obj["content"];
		if (content != null) {
			var h = StatusFormat.NodeLong(content["hits"]);
			var mi = StatusFormat.NodeLong(content["misses"]);
			Console.WriteLine($"    content cache: {StatusFormat.NodeLong(content["entries"])} chunks / {StatusFormat.FormatBytes(StatusFormat.NodeLong(content["bytes"]))} / max {StatusFormat.FormatBytes(StatusFormat.NodeLong(content["maxBytes"]))} / hit {StatusFormat.HitRatio(h, mi)} ({h} hit, {mi} miss, {StatusFormat.NodeLong(content["evictions"])} evict)");
		}
		PrintWriteBackStats(obj["writeBack"], hbAgeSeconds);
		PrintMetadataWriteBackStats(obj["writeBackMetadata"]);
		var handles = obj["handles"];
		if (handles != null) {
			// `open` / `peak` are the values of **FUSE's handle table** (Dokan does not use the table, so they are 0 on Windows).
			// `inodes` is **the number of open bodies** and **works on both operating systems** (docs/Pgfsctl.md).
			// **The two measure different things** - the point is to be able to tell whether it is only the handles
			// leaking or only the body count, so they are not folded into one.
			// **An older snapshot has no `inodes`** (a row written by a mount from before stage C-1).
			// `NodeLong` returns -1 for a missing value, so printing it as-is **looks like the value -1**.
			// When it is missing, the item is not printed at all.
			var inodes = "";
			if (handles["inodes"] != null) { inodes = $" / {StatusFormat.NodeLong(handles["inodes"])} inodes"; }
			Console.WriteLine($"    handles      : {StatusFormat.NodeLong(handles["open"])} open / peak {StatusFormat.NodeLong(handles["peak"])}{inodes}");
		}
		var notify = obj["notify"];
		if (notify != null) {
			Console.WriteLine($"    notify       : listen={StatusFormat.OnOff(StatusFormat.NodeBool(notify["control_listen"]))} data={StatusFormat.OnOff(StatusFormat.NodeBool(notify["data_enabled"]))} connected={StatusFormat.YesNo(StatusFormat.NodeBool(notify["connected"]))}");
		}
	}

	/// <summary>The statistics of the negative lookup cache. Not printed for an older snapshot, or when it is disabled (TTL 0).</summary>
	private static void PrintNegativeStats(JsonNode inode) {
		var negHits = inode["negativeHits"];
		if (negHits == null) { return; }
		var entries = StatusFormat.NodeLong(inode["negativeEntries"]);
		var hits = StatusFormat.NodeLong(negHits);
		if (entries == 0 && hits == 0) { return; }
		Console.WriteLine($"    negative     : {entries} entries / {hits} hit");
	}

	/// <summary>The dirty / flush statistics of write-back. An older snapshot does not have them, so they are nullable.</summary>
	private static void PrintWriteBackStats(JsonNode? writeBack, long hbAgeSeconds) {
		if (writeBack == null) { return; }
		var enabled = StatusFormat.NodeBool(writeBack["enabled"]);
		var dirtyBytes = StatusFormat.NodeLong(writeBack["dirtyBytes"]);
		var maxBytes = StatusFormat.NodeLong(writeBack["maxBytes"]);
		var flushes = StatusFormat.NodeLong(writeBack["flushes"]);
		var failures = StatusFormat.NodeLong(writeBack["flushFailures"]);
		// **The effective mode is printed alongside.** The first phase of the two-phase flip no longer accepts new
		// dirty data although the setting is still on, and while a drain continues the flush still runs although
		// the setting is off. Printing only `on` / `off` would be a lie in both cases.
		// An older snapshot has no such key, so it is treated as nullable.
		var mode = StatusFormat.OnOff(enabled);
		if (writeBack["intakeClosed"] is JsonNode ic && StatusFormat.NodeBool(ic)) { mode = StatusFormat.OnOff(enabled) + " (intake closed = effectively off)"; }
		if (writeBack["drainPending"] is JsonNode dp && StatusFormat.NodeBool(dp)) { mode = StatusFormat.OnOff(enabled) + " (drain continuing = something is unflushed)"; }
		Console.WriteLine($"    write-back   : {mode} / dirty {StatusFormat.FormatBytes(dirtyBytes)} of {StatusFormat.FormatBytes(maxBytes)} ({StatusFormat.NodeLong(writeBack["dirtyChunks"])} chunks, {StatusFormat.NodeLong(writeBack["dirtyFiles"])} files) / {flushes} flush, {failures} failed");
		PrintWriteBackErrorState(writeBack, hbAgeSeconds);
	}

	/// <summary>
	/// Prints **in red** the error state entered after consecutive flush failures (blocking new writes / creates).
	/// Prints nothing when things are normal, or for an older snapshot.
	/// </summary>
	private static void PrintWriteBackErrorState(JsonNode writeBack, long hbAgeSeconds) {
		if (writeBack["errorState"] is not JsonValue v || !v.TryGetValue<string>(out var reason)) { return; }
		if (string.IsNullOrEmpty(reason)) { return; }
		var since = "";
		if (writeBack["errorSince"] is JsonValue sv && sv.TryGetValue<string>(out var s) && !string.IsNullOrEmpty(s)) {
			since = $" (since {s})";
		}
		// **The freshness of this line is printed alongside.** The error state only arrives through the heartbeat,
		// so if the heartbeat is old this red is old too (and conversely, on a failure that cannot write to the
		// database the red never appears and everything looks green).
		Console.WriteLine(Red($"    !! write-back ERROR STATE{since} [information from a heartbeat {StatusFormat.FormatDuration(hbAgeSeconds)} ago]: blocking new writes / creates - {reason}"));
	}

	/// <summary>Wraps it in ANSI red on a terminal (no escapes are mixed in when it is redirected).</summary>
	private static string Red(string text) {
		if (Console.IsOutputRedirected) { return text; }
		return "\u001b[0;31m" + text + "\u001b[0m";
	}

	/// <summary>
	/// The pending / conflict / discard statistics of metadata write-back. An older snapshot does not have
	/// them, so they are nullable. When it is disabled and nothing has happened, no line is printed (it is off
	/// by default, so it does not clutter the existing output).
	/// </summary>
	private static void PrintMetadataWriteBackStats(JsonNode? meta) {
		if (meta == null) { return; }
		var enabled = StatusFormat.NodeBool(meta["enabled"]);
		var pending = StatusFormat.NodeLong(meta["pendingInodes"]);
		var flushes = StatusFormat.NodeLong(meta["flushes"]);
		if (!enabled && pending == 0 && flushes == 0) { return; }
		var failures = StatusFormat.NodeLong(meta["flushFailures"]);
		// **The effective mode is printed alongside** (B-9). In the first phase of the two-phase flip no new
		// pending entries are accepted although the setting is still on, so printing only `on` would be a lie.
		// An older snapshot has no such key, so it is treated as nullable.
		var mode = StatusFormat.OnOff(enabled);
		if (meta["intakeClosed"] is JsonNode ic && StatusFormat.NodeBool(ic)) { mode = StatusFormat.OnOff(enabled) + " (intake closed = effectively off)"; }
		Console.WriteLine($"    write-back(m): {mode} / pending {pending} of {StatusFormat.NodeLong(meta["maxInodes"])} inodes / {flushes} flush, {failures} failed / {StatusFormat.NodeLong(meta["conflicts"])} conflict, {StatusFormat.NodeLong(meta["cancels"])} cancel, {StatusFormat.NodeLong(meta["discards"])} discard");
	}

	private static void PrintEffectiveConfig(string configJson) {
		if (StatusFormat.SafeParse(configJson) is not JsonObject obj || obj.Count == 0) {
			return;
		}
		Console.WriteLine("    config       :");
		foreach (var kv in obj) {
			Console.WriteLine($"      {kv.Key} = {StatusFormat.ConfigVal(kv.Value)}");
		}
	}

	private static Dictionary<string, object?> ToJson(MountsStatus mounts, FsStats fs) {
		var rows = new List<Dictionary<string, object?>>();
		foreach (var m in mounts.Mounts) {
			rows.Add(new Dictionary<string, object?> {
				["mount_id"] = m.MountId,
				["host"] = m.Host,
				["pid"] = m.Pid,
				["mountpoint"] = m.Mountpoint,
				["mode"] = m.Mode,
				["uptime_seconds"] = m.UptimeSeconds,
				["heartbeat_age_seconds"] = m.HeartbeatAgeSeconds,
				["live"] = m.Live,
				["stats"] = StatusFormat.SafeParse(m.StatsJson),
				["config"] = StatusFormat.SafeParse(m.ConfigJson),
			});
		}
		return new Dictionary<string, object?> {
			["mounts"] = new Dictionary<string, object?> {
				["table_present"] = mounts.TablePresent,
				["rows"] = rows,
			},
			["fs"] = new Dictionary<string, object?> {
				["target"] = fs.Target,
				["schema"] = fs.Schema,
				["prefix"] = fs.Prefix,
				["version"] = fs.Version,
				["volume_label"] = fs.VolumeLabel,
				["inode_count"] = fs.InodeCount,
				["file_count"] = fs.FileCount,
				["chunk_count"] = fs.ChunkCount,
				["used_bytes"] = fs.UsedBytes,
				["cluster_size"] = fs.ClusterSize,
				["max_file_size"] = fs.MaxFileSize,
				["audit_enabled"] = fs.AuditEnabled,
				["citus"] = fs.Citus,
				["citus_node_count"] = fs.CitusNodeCount,
				["citus_nodes"] = fs.CitusNodes,
			},
		};
	}

	/// <summary>A failed aggregation (-1) is printed as "?".</summary>
	private static string Count(long n) {
		if (n < 0) {
			return "?";
		}
		return n.ToString(System.Globalization.CultureInfo.InvariantCulture);
	}
}
