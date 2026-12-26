namespace Pgfs.Ctl;

using System.Collections.Generic;
using Core.Config;

/// <summary>The connection resolution helper shared by the pgfsctl subcommands.</summary>
public static class CliUtil
{
	/// <summary>
	/// The connection options pgfsctl accepts (aliases included). **Taken from <c>CliOptions</c> in Schema** - a
	/// hand-made copy would not follow an alias added later. Each takes one value. Case is ignored, as in
	/// <see cref="ConfigLoader"/>.
	/// </summary>
	private static readonly HashSet<string> ConnectionFlags = BuildConnectionFlags();

	private static HashSet<string> BuildConnectionFlags() {
		var set = new HashSet<string>(System.StringComparer.OrdinalIgnoreCase);
		Field[] fields = [
			Schema.Database.Connection,
			Schema.Database.SchemaName,
			Schema.Database.Prefix,
			Schema.Setting.File,
			Schema.Setting.SearchPath,
		];
		foreach (var f in fields) {
			set.UnionWith(f.CliOptions);
		}
		return set;
	}

	/// <summary>
	/// Resolves the connection options (`-c`/`-s`/`-x`/`-f` and so on) with the same
	/// <see cref="ConfigLoader"/> (store=null) that mount.pgfs uses, and extracts whether `--json` was given.
	/// The Loader's warnings go to stderr.
	/// <para>
	/// **Anything left over besides the connection options and `--json` is a <see cref="CliUsageException"/>
	/// (exit 2)** (v0.2.3). <see cref="ConfigLoader"/> warns about an unknown option and carries on (the convention of
	/// mount.pgfs), and swallows the known mount flags (`--mount-point` and so on) and positionals without even a
	/// warning, so a typo in an administrative command used to look like a "success".
	/// </para>
	/// </summary>
	public static (bool Json, ConfigLoader Loader, string Conn, string Schema, string Prefix) Resolve(string[] opts) {
		var json = false;
		var loaderArgs = new List<string>();
		for (var i = 0; i < opts.Length; i++) {
			var o = opts[i];
			if (o == "--json") {
				json = true;
				continue;
			}
			// Up to v0.2.2 the first leftover positional was taken as the settings file (ConfigLoader's fstab
			// compatibility). Now it points to -f.
			if (!o.StartsWith('-')) {
				throw new CliUsageException($"extra argument '{o}'. Pass the settings file with -f <toml>.");
			}
			if (!ConnectionFlags.Contains(o)) {
				throw new CliUsageException($"unknown option '{o}'. See pgfsctl --help for the usage.");
			}
			if (i + 1 >= opts.Length) {
				throw new CliUsageException($"option '{o}' requires a value.");
			}
			loaderArgs.Add(o);
			loaderArgs.Add(opts[++i]);
		}
		var loader = new ConfigLoader(loaderArgs.ToArray(), Schema.AllFields, null);
		foreach (var w in loader.Warnings) {
			Console.Error.WriteLine($"warning: {w}");
		}
		var db = loader.BuildDatabaseConfig();
		return (json, loader, db.Connection.ConnectionString, db.SchemaName, db.GetPrefix());
	}
}
