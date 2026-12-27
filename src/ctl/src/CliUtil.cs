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
	/// Whether the argument looks like a connection string (the URL form <c>postgresql://…</c> or the key-value form
	/// <c>Host=…;Password=…</c>). One that does is kept out of the error message. A path to a settings file hardly ever
	/// contains <c>://</c>, <c>=</c> or <c>@</c>, so the net is cast wide.
	/// </summary>
	private static bool LooksLikeConnection(string arg) {
		return arg.Contains("://") || arg.Contains('=') || arg.Contains('@');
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
			// Up to v0.2.2 the first leftover positional was taken as the settings file, or as the connection string
			// when it began with `postgresql://` (ConfigLoader's fstab compatibility). Now it points to -f / -c.
			// **An argument that looks like a connection string is not echoed in the error message** (it may hold a
			// password, and the message ends up in the log of a cron job).
			if (!o.StartsWith('-') && LooksLikeConnection(o)) {
				throw new CliUsageException("extra argument (it looks like a connection string, so its value is not shown). Pass the connection string with -c <connection>.");
			}
			if (!o.StartsWith('-')) {
				throw new CliUsageException($"extra argument '{o}'. Pass the settings file with -f <toml>.");
			}
			if (!ConnectionFlags.Contains(o)) {
				throw new CliUsageException($"unknown option '{o}'. See pgfsctl --help for the usage.");
			}
			if (i + 1 >= opts.Length) {
				throw new CliUsageException($"option '{o}' requires a value.");
			}
			// Stop the next option from being read as a value when the value was forgotten (with `prune --apply -f --json`,
			// `--json` became the settings file name, was not found, and --apply ran against the default connection target).
			if (opts[i + 1].StartsWith('-')) {
				throw new CliUsageException($"option '{o}' requires a value ('{opts[i + 1]}' looks like an option).");
			}
			loaderArgs.Add(o);
			loaderArgs.Add(opts[++i]);
		}
		var loader = new ConfigLoader(loaderArgs.ToArray(), Schema.AllFields, null);
		// If the explicitly given settings file is missing, stop before touching the database. Silently going on to the default target would point an administrative command at another filesystem.
		if (loader.MissingSettingFile != null && LooksLikeConnection(loader.MissingSettingFile)) {
			throw new CliUsageException("the settings file was not found (it looks like a connection string, so its value is not shown). Pass the connection string with -c <connection>.");
		}
		if (loader.MissingSettingFile != null) {
			throw new CliUsageException($"settings file '{loader.MissingSettingFile}' was not found.");
		}
		foreach (var w in loader.Warnings) {
			Console.Error.WriteLine($"warning: {w}");
		}
		var db = loader.BuildDatabaseConfig();
		return (json, loader, db.Connection.ConnectionString, db.SchemaName, db.GetPrefix());
	}
}
