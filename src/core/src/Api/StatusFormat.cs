namespace Pgfs.Core.Api;

using System.Globalization;
using System.Text.Json.Nodes;

/// <summary>
/// Formatting for the status display. Shared parts so that pgfsctl (<c>status</c>) and the GUI show the values
/// <see cref="StatusAdmin"/> returns and the stats / config JSON snapshots in **the same notation** (both used to
/// carry the same implementation).
/// Assembling the lines and coloring them differ per output, so they stay with the caller.
/// </summary>
public static class StatusFormat
{
	/// <summary>Turns a raw JSON string into a JsonNode. Empty or malformed gives null (= treated as "no snapshot yet").</summary>
	public static JsonNode? SafeParse(string? raw) {
		if (string.IsNullOrWhiteSpace(raw)) {
			return null;
		}
		try {
			return JsonNode.Parse(raw);
		} catch {
			return null;
		}
	}

	/// <summary>Reads an integer value. -1 (= unknown) when the key is missing or the value is not an integer.</summary>
	public static long NodeLong(JsonNode? n) {
		if (n is JsonValue v && v.TryGetValue<long>(out var l)) {
			return l;
		}
		return -1;
	}

	/// <summary>Reads a boolean value. false when the key is missing or the value is not a boolean.</summary>
	public static bool NodeBool(JsonNode? n) {
		return n is JsonValue v && v.TryGetValue<bool>(out var b) && b;
	}

	/// <summary>A string value is printed without quotes; a number or a bool is printed in JSON notation as-is.</summary>
	public static string ConfigVal(JsonNode? v) {
		if (v is JsonValue jv && jv.TryGetValue<string>(out var s)) {
			return s;
		}
		return v?.ToJsonString() ?? "null";
	}

	/// <summary>The hit ratio of a cache (a percentage with 1 decimal). "n/a" when there has not been a single lookup.</summary>
	public static string HitRatio(long hits, long misses) {
		var total = hits + misses;
		if (total <= 0) {
			return "n/a";
		}
		return (100.0 * hits / total).ToString("0.0", CultureInfo.InvariantCulture) + "%";
	}

	/// <summary>The on / off notation.</summary>
	public static string OnOff(bool b) {
		return b switch {
			true  => "on",
			false => "off",
		};
	}

	/// <summary>The yes / no notation.</summary>
	public static string YesNo(bool b) {
		return b switch {
			true  => "yes",
			false => "no",
		};
	}

	/// <summary>Shows seconds in the top 2 units (<c>1h5m</c> and so on). Negative (= unknown) is "?".</summary>
	public static string FormatDuration(long seconds) {
		if (seconds < 0) {
			return "?";
		}
		if (seconds < 60) {
			return $"{seconds}s";
		}
		if (seconds < 3600) {
			return $"{seconds / 60}m{seconds % 60}s";
		}
		if (seconds < 86400) {
			return $"{seconds / 3600}h{(seconds % 3600) / 60}m";
		}
		return $"{seconds / 86400}d{(seconds % 86400) / 3600}h";
	}

	/// <summary>Shows bytes in 1024-based units (<c>1.5 MiB</c> and so on). Negative (= unknown) is "?".</summary>
	public static string FormatBytes(long bytes) {
		if (bytes < 0) {
			return "?";
		}
		string[] units = { "B", "KiB", "MiB", "GiB", "TiB", "PiB" };
		double v = bytes;
		var u = 0;
		while (v >= 1024 && u < units.Length - 1) {
			v /= 1024;
			u++;
		}
		if (u == 0) {
			return $"{bytes} B";
		}
		return $"{v.ToString("0.0", CultureInfo.InvariantCulture)} {units[u]}";
	}
}
