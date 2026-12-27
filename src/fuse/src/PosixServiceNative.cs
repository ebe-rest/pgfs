namespace Pgfs.Fuse;

using System.Runtime.InteropServices;
using Core.Utility;

/// <summary>
/// Converts a service name to a port number with <c>getservbyname</c> of <c>libc</c> on Linux/macOS.
/// </summary>
public sealed class PosixServiceNative : IServiceNative
{
	/// <inheritdoc />
	public int GetPortByServiceName(string serviceName, string? protocol) {
		var result = getservbyname(serviceName, protocol);

		if (result == nint.Zero) {
			return -1;
		}

		var entry = Marshal.PtrToStructure<servent>(result);

		// Convert from network byte order to host byte order.
		return ntohs(entry.s_port);
	}

#pragma warning disable CA2101
#pragma warning disable SYSLIB1054
#pragma warning disable CS8981 // The type name contains only lowercase ASCII characters. Such names may be reserved for the language.
	[StructLayout(LayoutKind.Sequential)]
	private struct /*ReSharper disable once InconsistentNaming*/servent
	{
		public nint s_name; // Service name.
		public nint s_aliases; // List of aliases.
		public ushort s_port; // Port number (network byte order).
		public nint s_proto; // Protocol name.
	}

	[DllImport("libc", CharSet = CharSet.Ansi)]
	private static extern nint /*ReSharper disable once IdentifierTypo*/ getservbyname(string name, string? proto);

	[DllImport("libc")]
	private static extern ushort /*ReSharper disable once IdentifierTypo*/ ntohs(ushort /*ReSharper disable once IdentifierTypo*/ netshort);
#pragma warning restore CS8981
#pragma warning restore SYSLIB1054
#pragma warning restore CA2101
}
