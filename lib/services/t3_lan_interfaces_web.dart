/// Web builds cannot inspect network interfaces, so LAN discovery has no
/// subnet to scan; the saved URL and loopback are still probed.
Future<List<String>> localIpv4Addresses() async => const [];
