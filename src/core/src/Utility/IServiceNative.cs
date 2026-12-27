namespace Pgfs.Core.Utility;

/// <summary>
/// The way to ask the native OS API (<c>getservbyname</c>) for service name → port number.
/// <para>
/// To keep Core independent of the OS, the implementations live in the mechanism layers (Linux/macOS =
/// <c>Pgfs.Fuse.PosixServiceNative</c> / Windows = <c>Pgfs.Dokan.WindowsServiceNative</c>) and are plugged into
/// <see cref="ServiceResolver.Native"/>.
/// </para>
/// </summary>
public interface IServiceNative
{
	/// <summary>
	/// Gets the port number for a service name through the native API. The caller (<see cref="ServiceResolver"/>) has already ruled out empty strings and numbers.
	/// </summary>
	/// <returns>The port number, or -1 if not found. A failure of the native call may be thrown as the exception it is.</returns>
	int GetPortByServiceName(string serviceName, string? protocol);
}
