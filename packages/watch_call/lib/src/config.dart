import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The signalling server and the key it asks for.
class WatchCallConfig {
  const WatchCallConfig({required this.server, required this.accessKey});

  /// `https://…` (or `http://` for a local server).
  final Uri server;
  final String accessKey;

  /// Set at build time with `--dart-define=WATCH_CALL_SERVER=…` and
  /// `--dart-define=WATCH_CALL_KEY=…`. Null without both, and calls are then
  /// hidden altogether.
  static WatchCallConfig? fromEnvironment() =>
      parse(const String.fromEnvironment('WATCH_CALL_SERVER'), const String.fromEnvironment('WATCH_CALL_KEY'));

  static WatchCallConfig? parse(String server, String accessKey) {
    final uri = Uri.tryParse(server.trim());
    if (uri == null || uri.host.isEmpty || (uri.scheme != 'https' && uri.scheme != 'http')) return null;
    if (accessKey.trim().isEmpty) return null;
    return WatchCallConfig(server: uri, accessKey: accessKey.trim());
  }

  /// The room's address. Its id is derived from the Watch Together code and
  /// the key, so the server never learns the code.
  Uri roomUri(String roomKey, String peerId) {
    final id = Hmac(sha256, utf8.encode(accessKey)).convert(utf8.encode('watch-call:$roomKey')).bytes;
    return server.replace(
      scheme: server.scheme == 'https' ? 'wss' : 'ws',
      pathSegments: [
        ...server.pathSegments.where((s) => s.isNotEmpty),
        'v1',
        'rooms',
        base64Url.encode(id).replaceAll('=', ''),
      ],
      queryParameters: {'peer': peerId},
    );
  }
}
