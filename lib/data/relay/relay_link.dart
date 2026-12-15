// Pairing a phone with a relay: the web app (which already talks to its
// relay) shows a QR code and a link, mygo-music://relay?url=<relay>&token=<device
// token>; the phone's camera or a tap opens the app, which keeps both. Pure.

/// A relay to use, and its device token (never logged: [toString] leaves it out).
class RelayPairing {
  const RelayPairing(this.url, this.token);

  /// Its address, ending in / (where the web app is served).
  final Uri url;
  final String token;

  @override
  String toString() => 'RelayPairing($url)';
}

/// The link the web app shows for [url] and [token].
String relayPairingLink(Uri url, String token) =>
    Uri(scheme: 'mygo-music', host: 'relay', queryParameters: {'url': normalizeRelayUrl(url.toString())?.toString() ?? url.toString(), 'token': token}).toString();

/// A relay address as typed: https:// assumed, query and fragment dropped,
/// ending in /. Null when it isn't one.
Uri? normalizeRelayUrl(String text) {
  var t = text.trim();
  if (t.isEmpty || t.contains(RegExp(r'\s'))) return null;
  if (!t.contains('://')) t = 'https://$t';
  final u = Uri.tryParse(t);
  if (u == null || (u.scheme != 'https' && u.scheme != 'http') || u.host.isEmpty || u.userInfo.isNotEmpty) return null;
  var path = u.path;
  if (!path.endsWith('/')) path = '$path/';
  return Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null, path: path);
}

bool validRelayToken(String t) => t.isNotEmpty && t.length <= 512 && !t.contains(RegExp(r'[\s\x00-\x1f]'));

/// Reads a pairing link (mygo-music://relay?url=…&token=…), as scanned,
/// tapped or pasted. Null for anything else.
RelayPairing? parseRelayLink(String text) {
  final u = Uri.tryParse(text.trim());
  if (u == null || u.scheme != 'mygo-music' || u.host != 'relay') return null;
  final url = normalizeRelayUrl(u.queryParameters['url'] ?? '');
  final token = (u.queryParameters['token'] ?? '').trim();
  if (url == null || !validRelayToken(token)) return null;
  return RelayPairing(url, token);
}
