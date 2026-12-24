/// Validates a user-entered service endpoint before routing credentials to it.
/// Supports host:port shorthand and reverse-proxy path prefixes. Userinfo,
/// queries and fragments are not accepted: credentials belong in their own
/// masked field and must never accidentally enter logs or endpoint labels.
String normalizeServerEndpoint(String raw, {bool stripOpenAiSuffix = false}) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  final input = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(value)
      ? value
      : 'http://$value';
  final uri = Uri.tryParse(input);
  if (uri == null ||
      !const {'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      RegExp(r'\s').hasMatch(input) ||
      (uri.hasPort && (uri.port < 1 || uri.port > 65535))) {
    throw const FormatException(
      'Enter an HTTP(S) server URL without credentials, query or fragment.',
    );
  }
  var path = uri.path.replaceAll(RegExp(r'/+$'), '');
  if (stripOpenAiSuffix && path.endsWith('/v1')) {
    path = path.substring(0, path.length - 3);
  }
  return uri.replace(path: path).toString();
}
