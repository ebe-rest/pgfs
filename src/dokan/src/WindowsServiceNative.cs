namespace Pgfs.Dokan;

using System.Runtime.InteropServices;
using Core.Utility;

/// <summary>
/// Converts a service name to a port number with <c>getservbyname</c> of <c>ws2_32</c> on Windows.
/// </summary>
public sealed class WindowsServiceNative : IServiceNative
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
	// FIXME: on 64-bit Windows, servent has s_proto before s_port, so with this layout s_port gets a different value.
	// Also, getservbyname always fails when it is called before WSAStartup. Both behaved this way already while the code was in Core, and are not fixed yet.
	[StructLayout(LayoutKind.Sequential)]
	private struct /*ReSharper disable once InconsistentNaming*/servent
	{
		public nint s_name; // Service name.
		public nint s_aliases; // List of aliases.
		public short s_port; // Port number (network byte order).
		public nint s_proto; // Protocol name.
	}

	[DllImport("ws2_32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
	private static extern nint /*ReSharper disable once IdentifierTypo*/ getservbyname(string name, string? proto);

	[DllImport("ws2_32.dll")]
	private static extern short /*ReSharper disable once IdentifierTypo*/ ntohs( /*ReSharper disable once IdentifierTypo*/ short netshort);
#pragma warning restore CS8981
#pragma warning restore SYSLIB1054
#pragma warning restore CA2101
}
