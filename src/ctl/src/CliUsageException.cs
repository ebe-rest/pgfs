namespace Pgfs.Ctl;

/// <summary>
/// **Wrong usage** of pgfsctl (an unknown option, a missing argument and so on). <see cref="Program.Main"/> catches it
/// and exits 2. A failure at run time (an unknown key, a failed connection and so on) still exits 1, so the two are
/// kept apart (v0.2.3).
/// </summary>
public sealed class CliUsageException(string message) : Exception(message);
