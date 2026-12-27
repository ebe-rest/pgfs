namespace Pgfs.Gui.ViewModels;

using System.Text;
using System.Text.Json.Nodes;
using Pgfs.Core.Api;

/// <summary>
/// The wrapper used to display one row of the Mounts list plus the Process detail (Layer 3).
/// It formats the raw values of <see cref="MountInfo"/> and turns the stats/config JSON snapshots into readable text.
/// </summary>
public sealed class MountViewModel
{
	private readonly MountInfo info;

	public MountViewModel(MountInfo info) {
		this.info = info;
	}

	public string MountId => this.info.MountId;
	public string Host => this.info.Host;
	public long Pid => this.info.Pid;
	public string Mode => this.info.Mode;
	public string Mountpoint => this.info.Mountpoint;
	public string Uptime => StatusFormat.FormatDuration(this.info.UptimeSeconds);
	public string HeartbeatAge => StatusFormat.FormatDuration(this.info.HeartbeatAgeSeconds);
	public string Live => StatusFormat.YesNo(this.info.Live);

	/// <summary>The Layer 3 text shown in the Process detail panel on selection (the cache statistics plus the effective config).</summary>
	public string Detail => this.BuildDetail();

	private string BuildDetail() {
		var sb = new StringBuilder();
		sb.Append(this.Host).Append("  pid ").Append(this.Pid).Append("  (").Append(this.Mode).Append(')');
		if (!this.info.Live) {
			sb.Append("  [stale]");
		}
		sb.Append('\n').Append(this.Mountpoint).Append('\n');
		sb.Append("uptime ").Append(this.Uptime).Append("   heartbeat ").Append(this.HeartbeatAge).Append(" ago\n\n");

		var stats = StatusFormat.SafeParse(this.info.StatsJson) as JsonObject;
		if (stats == null) {
			sb.Append("(no stats snapshot — press Refresh to ping)\n");
			return sb.ToString();
		}
		AppendCache(sb, "inode cache  ", stats["inode"] as JsonObject, false);
		AppendNegative(sb, stats["inode"] as JsonObject);
		AppendCache(sb, "content cache", stats["content"] as JsonObject, true);
		var notify = stats["notify"] as JsonObject;
		if (notify != null) {
			sb.Append("notify        : listen=").Append(StatusFormat.OnOff(StatusFormat.NodeBool(notify["control_listen"])))
			  .Append(" data=").Append(StatusFormat.OnOff(StatusFormat.NodeBool(notify["data_enabled"])))
			  .Append(" connected=").Append(StatusFormat.YesNo(StatusFormat.NodeBool(notify["connected"]))).Append('\n');
		}

		var cfg = StatusFormat.SafeParse(this.info.ConfigJson) as JsonObject;
		if (cfg != null && cfg.Count > 0) {
			sb.Append("\neffective config:\n");
			foreach (var kv in cfg) {
				sb.Append("  ").Append(kv.Key).Append(" = ").Append(StatusFormat.ConfigVal(kv.Value)).Append('\n');
			}
		}
		return sb.ToString();
	}

	/// <summary>The negative lookup cache line. Not shown for an older snapshot, or when it is disabled (TTL 0) and has no activity.</summary>
	private static void AppendNegative(StringBuilder sb, JsonObject? inode) {
		if (inode == null) { return; }
		var negHits = inode["negativeHits"];
		if (negHits == null) { return; }
		var entries = StatusFormat.NodeLong(inode["negativeEntries"]);
		var hits = StatusFormat.NodeLong(negHits);
		if (entries == 0 && hits == 0) { return; }
		sb.Append("negative      : ").Append(entries).Append(" entries / ").Append(hits).Append(" hit\n");
	}

	private static void AppendCache(StringBuilder sb, string label, JsonObject? c, bool isContent) {
		if (c == null) {
			return;
		}
		var hits = StatusFormat.NodeLong(c["hits"]);
		var misses = StatusFormat.NodeLong(c["misses"]);
		sb.Append(label).Append(" : ");
		AppendCacheSize(sb, c, isContent);
		sb.Append(" / hit ").Append(StatusFormat.HitRatio(hits, misses))
		  .Append(" (").Append(hits).Append(" hit, ").Append(misses).Append(" miss, ")
		  .Append(StatusFormat.NodeLong(c["evictions"])).Append(" evict)\n");
	}

	/// <summary>The cache usage and its limit. content is shown as a chunk count and bytes, inode as an entry count.</summary>
	private static void AppendCacheSize(StringBuilder sb, JsonObject c, bool isContent) {
		if (isContent) {
			sb.Append(StatusFormat.NodeLong(c["entries"])).Append(" chunks / ").Append(StatusFormat.FormatBytes(StatusFormat.NodeLong(c["bytes"])))
			  .Append(" / max ").Append(StatusFormat.FormatBytes(StatusFormat.NodeLong(c["maxBytes"])));
			return;
		}
		sb.Append(StatusFormat.NodeLong(c["entries"])).Append(" entries / cap ").Append(StatusFormat.NodeLong(c["capacity"]));
	}
}
