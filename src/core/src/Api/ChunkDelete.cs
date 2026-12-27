namespace Pgfs.Core.Api;

using System;
using System.Collections.Generic;
using Dapper;
using Npgsql;

/// <summary>
/// Removes the rows of <c>{prefix}data_chunk</c> in ranges of <c>chunk_index</c>.
/// <para>
/// A single <c>DELETE ... WHERE data_id = $1</c> used to remove everything, so the time of the statement grew with the size
/// of the file, and on a slow disk it passed the command timeout of Npgsql (30 seconds by default) and was cancelled. The
/// unlink became an I/O error and the file was left behind (reproduced with 1 GiB; v0.2.3). In ranges, the time of a
/// statement levels off at <see cref="Batch"/> chunks' worth.
/// </para>
/// <para>
/// Unlink and truncate run it inside the caller's transaction, so a failure half way rolls everything back (a
/// half-removed file is never seen). The time of the whole transaction still grows with the size of the file (and the
/// locks are held that long). Only the orphan-data cleanup of <c>pgfsctl prune</c> calls it without a transaction (if it
/// stops half way the data is still an orphan, and running it again removes it).
/// </para>
/// </summary>
internal static class ChunkDelete
{
	/// <summary>The number of chunks removed per statement (32 MiB with the default chunk of 1 MiB).</summary>
	public const int Batch = 32;

	/// <summary>
	/// Removes the chunks of <paramref name="dataId"/> with <c>chunk_index &gt; <paramref name="after"/></c> and returns the
	/// lengths of the removed payloads. To remove everything, pass -1 as <paramref name="after"/>. The condition includes the
	/// distribution key (<c>data_id</c>), so on Citus it stays on one shard.
	/// </summary>
	public static List<long> DeleteAfter(NpgsqlConnection conn, NpgsqlTransaction? tx, string qualifiedTable, long dataId, long after) {
		var lengths = new List<long>();
		var max = conn.ExecuteScalar<long?>(
			$"SELECT max(chunk_index)::bigint FROM {qualifiedTable} WHERE data_id = @data_id",
			new { data_id = dataId },
			tx
		);
		if (max == null) {
			return lengths;
		}
		var lo = Math.Max(after + 1, 0);
		while (lo <= max.Value) {
			var deleted = conn.Query<long>(
				$@"DELETE FROM {qualifiedTable}
				   WHERE data_id = @data_id AND chunk_index >= @lo AND chunk_index < @hi
				   RETURNING length(payload)::bigint",
				new { data_id = dataId, lo, hi = lo + Batch },
				tx
			).AsList();
			lengths.AddRange(deleted);
			lo += Batch;
			if (deleted.Count > 0) { continue; }
			// Nothing was removed = this range is a hole. Jump to the next chunk that exists. Without the jump the
			// number of statements follows the position of the last chunk, not the number of chunks that exist, and
			// a file with a single chunk at the 1 TiB position takes more than 30,000 DELETEs.
			var next = conn.ExecuteScalar<long?>(
				$"SELECT min(chunk_index)::bigint FROM {qualifiedTable} WHERE data_id = @data_id AND chunk_index >= @lo",
				new { data_id = dataId, lo },
				tx
			);
			if (next == null) { break; }
			lo = next.Value;
		}
		return lengths;
	}
}
