import 'dart:io';

/// IPv4 addresses of this device's network interfaces (Wi-Fi/LAN, Tailscale,
/// USB tethering, …), loopback excluded.
Future<List<String>> localIpv4Addresses() async {
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    return interfaces
        .expand((interface) => interface.addresses)
        .where((address) => !address.isLoopback)
        .map((address) => address.address)
        .toList();
  } catch (_) {
    return const [];
  }
}
