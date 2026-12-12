import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';

/// Protocol 1: private Tailscale IPv4 transport with optional MagicDNS alias.
/// Resolve the alias once and pin the endpoint before sending credentials.
class LiveServerClient {
  final Uri base;
  final Uri address;
  final String _code;

  LiveServerClient(String url, String code)
      : this._(parseAddress(url), parseAddress(url), code);

  LiveServerClient._(this.address, this.base, String code)
      : _code = code.trim() {
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(_code)) {
      throw const FormatException('Paste the 64-character pairing or session code.');
    }
  }

  static Uri parseEndpoint(String input) {
    final uri = Uri.tryParse(input.trim());
    if (uri == null || !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') || !uri.hasPort ||
        uri.port < 1024 || uri.port > 65535) {
      throw const FormatException('Use the exact Live Server URL and port shown on the PC.');
    }
    if (InternetAddress.tryParse(uri.host) != null) return parseAddress(input);
    final labels = uri.host.split('.');
    final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
    if (uri.host.length > 253 || !uri.host.endsWith('.ts.net') ||
        labels.length < 4 || !labels.every(label.hasMatch)) {
      throw const FormatException('Use a full MagicDNS name (device.tailnet.ts.net) or Tailscale IPv4.');
    }
    return Uri(scheme: uri.scheme, host: uri.host, port: uri.port);
  }

  static Uri pinEndpoint(Uri address, List<InternetAddress> answers) {
    final endpoint = parseEndpoint(address.toString());
    final distinct = answers.map((a) => a.address).toSet();
    if (distinct.length != 1) {
      throw const FormatException('MagicDNS must resolve to one Tailscale IPv4 address.');
    }
    final pin = parseAddress(endpoint.replace(host: distinct.single).toString());
    if (InternetAddress.tryParse(endpoint.host) != null && endpoint.host != pin.host) {
      throw const FormatException('Address does not match the saved endpoint.');
    }
    return pin;
  }

  static Future<LiveServerClient> fromAddress(String input, String code) async {
    final address = parseEndpoint(input);
    if (InternetAddress.tryParse(address.host) != null) {
      return LiveServerClient(address.toString(), code);
    }
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(code.trim())) {
      throw const FormatException('Paste the 64-character pairing or session code.');
    }
    final ips = await InternetAddress.lookup(address.host, type: InternetAddressType.IPv4)
        .timeout(const Duration(seconds: 5));
    return LiveServerClient._(address, pinEndpoint(address, ips), code);
  }

  static LiveServerClient restore(Map<String, dynamic> saved) {
    final address = parseEndpoint(saved['url'] as String);
    final pin = parseAddress((saved['pin'] ?? saved['url']) as String);
    if (pin.scheme != address.scheme || pin.port != address.port ||
        (InternetAddress.tryParse(address.host) != null && address.host != pin.host)) {
      throw const FormatException('Saved endpoint changed. Revoke the device and pair again.');
    }
    return LiveServerClient._(address, pin, saved['token'] as String);
  }

  LiveServerClient withToken(String token) => LiveServerClient._(address, base, token);

  static Map<String, String> parsePairingQr(String raw) {
    if (raw.length > 2048) throw const FormatException('Invalid ZMT pairing QR.');
    if (raw.startsWith('zmtremote:')) {
      final uri = Uri.tryParse(raw);
      if (uri == null || uri.scheme != 'zmtremote' || uri.host != 'pair' ||
          uri.userInfo.isNotEmpty || uri.hasPort || uri.hasFragment ||
          (uri.path.isNotEmpty && uri.path != '/') ||
          uri.queryParametersAll.length != 1 ||
          uri.queryParametersAll['payload']?.length != 1) {
        throw const FormatException('Invalid native pairing link.');
      }
      raw = uri.queryParameters['payload']!;
    }
    if (raw.length > 1024) throw const FormatException('Invalid ZMT pairing QR.');
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      throw const FormatException('Not a native ZMT pairing QR. Use Live Server, not a browser invitation.');
    }
    if (decoded is! Map<String, dynamic> || decoded.length != 3 ||
        decoded['protocol'] != 1 || decoded['url'] is! String ||
        decoded['code'] is! String ||
        !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(decoded['code'] as String)) {
      throw const FormatException('Invalid or unsupported ZMT pairing QR.');
    }
    final url = parseEndpoint(decoded['url'] as String);
    return {'url': url.toString(), 'code': decoded['code'] as String};
  }

  static Uri parseAddress(String input) {
    final value = input.trim();
    final uri = Uri.tryParse(value);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || !uri.hasAuthority ||
        uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') || !uri.hasPort ||
        uri.port < 1024 || uri.port > 65535) {
      throw const FormatException('Use the exact HTTP or HTTPS Tailscale URL and port shown by ZMT.');
    }
    final ip = InternetAddress.tryParse(uri.host);
    final bytes = ip?.rawAddress;
    if (bytes == null || bytes.length != 4 || bytes[0] != 100 ||
        bytes[1] < 64 || bytes[1] > 127 || ip!.address != uri.host) {
      throw const FormatException('Only literal Tailscale IPv4 addresses (100.64.0.0/10) are supported.');
    }
    return Uri(scheme: uri.scheme, host: uri.host, port: uri.port);
  }

  Future<Map<String, dynamic>> _get(String path, {bool authenticated = true, bool pairing = false, bool post = false, Map<String, String>? query, List<int>? payload, String? contentType, Duration? responseTimeout}) async {
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 5)
      ..autoUncompress = false;
    try {
      final request = await client.openUrl(pairing || post ? 'POST' : 'GET', base.replace(path: path, queryParameters: query))
          .timeout(const Duration(seconds: 6));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (post) {
        request.contentLength = payload?.length ?? 0;
        if (contentType != null) request.headers.set(HttpHeaders.contentTypeHeader, contentType);
      }
      if (pairing) {
        request.contentLength = 0;
        request.headers.set('X-Pairing-Code', _code);
      } else if (authenticated) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_code');
      }
      if (payload != null) request.add(payload);
      final response = await request.close().timeout(responseTimeout ?? (payload == null ? const Duration(seconds: 6) : const Duration(minutes: 2)));
      if (response.statusCode == 401) {
        throw const LiveServerException('Access code expired, revoked or incorrect. Pair again from ZMT.');
      }
      if (response.statusCode == 429) {
        throw const LiveServerException('Server busy or authentication throttled. Wait one minute before retrying.');
      }
      if (response.statusCode == 403) {
        throw const LiveServerException('Permission denied. Check the device and session sharing switches on PC.');
      }
      if (response.statusCode == 409) {
        throw const LiveServerException('Request conflicts with desktop state or the downloader is busy. Refresh and retry.');
      }
      if (response.statusCode != 200) {
        throw LiveServerException('Live Server returned HTTP ${response.statusCode}.');
      }
      final bytes = <int>[];
      await response.forEach((chunk) {
        if (bytes.length + chunk.length > 1024 * 1024) {
          throw const LiveServerException('Server response exceeded the size limit.');
        }
        bytes.addAll(chunk);
      }).timeout(const Duration(seconds: 8));
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic>) {
        throw const LiveServerException('Unexpected Live Server response.');
      }
      return json;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> pair() async {
    final status = await diagnosticStatus();
    if (status['protocol'] != 1 || status['auth_required'] != true) {
      throw const LiveServerException('This is not a compatible ZMT Live Server.');
    }
    final data = await _get('/api/v1/pair', authenticated: false, pairing: true);
    if (data['token'] is! String || data['device_id'] is! String) {
      throw const LiveServerException('Invalid pairing response.');
    }
    // Validate before passing the credential to the secure store.
    LiveServerClient(base.toString(), data['token'] as String);
    return data;
  }

  Future<Map<String, dynamic>> connect() async {
    final status = await diagnosticStatus();
    if (status['protocol'] != 1 || status['status'] != 'ok' || status['auth_required'] != true) {
      throw const LiveServerException('This is not a compatible ZMT Live Server.');
    }
    final capabilities = await this.capabilities();
    if (capabilities['protocol'] != 1) {
      throw const LiveServerException('Unsupported protocol version.');
    }
    return state();
  }

  Future<Map<String, dynamic>> capabilities() async {
    final data = await _get('/api/v1/capabilities');
    if (data['protocol'] != 1) throw const LiveServerException('Unsupported Live Server protocol. Update ZMT and mobile together.');
    return data;
  }

  Future<Map<String, dynamic>> diagnosticStatus() async {
    final data = await _get('/api/v1/status', authenticated: false);
    if (data['protocol'] != 1 || data['status'] != 'ok' || data['auth_required'] != true) {
      throw const LiveServerException('Incompatible Live Server protocol.');
    }
    if (data['transport'] != null && data['transport'] != base.scheme) {
      throw const LiveServerException('Transport mismatch.');
    }
    return data;
  }

  Future<Map<String, dynamic>> musicLibrary({String query='',int offset=0,
      String view='songs',String? group,String sort='title'}) =>
    _get('/api/v1/music/library',query:{'q':query,'offset':'$offset','limit':'50',
      'view':view,'sort':sort,if(group!=null)'group':group});

  Future<Map<String,dynamic>> playlists()=>_get('/api/v1/music/playlists');
  Future<Map<String,dynamic>> playlistTracks(String id,{String? revision,int offset=0})=>
      _get('/api/v1/music/playlists/tracks',query:{'id':id,'offset':'$offset','limit':'50',if(revision!=null)'revision':revision});
  Future<void> editPlaylist(String operation,{String? id,String? revision,String? name,String? track,int? direction})async{
    await _get('/api/v1/music/playlists/edit',post:true,query:{'op':operation,
      if(id!=null)'id':id,if(revision!=null)'revision':revision,if(name!=null)'name':name,
      if(track!=null)'track':track,if(direction!=null)'direction':'$direction'});
  }

  Future<Map<String,dynamic>> watchers()=>_get('/api/v1/watchers/list');
  Future<Map<String,dynamic>> watcherReview(String id,String revision,int page)=>
    _get('/api/v1/watchers/review',post:true,responseTimeout:const Duration(seconds:55),
      query:{'id':id,'revision':revision,'page':'$page'});
  Future<Map<String,dynamic>> watcherEdit(String op,{String? id,String? revision,String? name,String? url,String? video})=>
    _get('/api/v1/watchers/edit',post:true,query:{'op':op,if(id!=null)'id':id,
      if(revision!=null)'revision':revision,if(name!=null)'name':name,if(url!=null)'url':url,if(video!=null)'video':video});

  static bool validTrackId(String id) => RegExp(r'^[0-9a-f]{64}$').hasMatch(id);
  Uri musicUri(String id) {
    if (!validTrackId(id)) throw const FormatException('Invalid track ID.');
    return base.replace(path: '/api/v1/music/stream', queryParameters: {'id': id});
  }
  Map<String, String> get musicHeaders => {'Authorization': 'Bearer $_code'};
  String musicCacheKey(String id) {
    if (!validTrackId(id)) throw const FormatException('Invalid track ID.');
    return sha256.convert(utf8.encode('zmt-music-v1:$_code:$id')).toString();
  }
  Uri musicArtworkUri(String id) {
    if (!validTrackId(id)) throw const FormatException('Invalid track ID.');
    return base.replace(path:'/api/v1/music/artwork',queryParameters:{'id':id});
  }

  Future<void> musicControl(String action, {String? id, double? value}) async {
    if (!const {'play','pause','next','previous','seek','play_track'}.contains(action)) {
      throw const FormatException('Unknown music action.');
    }
    if (id != null && !validTrackId(id)) throw const FormatException('Invalid track ID.');
    await _get('/api/v1/music/control', post: true, query: {
      'action': action,
      if (id != null) 'id': id,
      if (value != null) 'value': '$value',
    });
  }

  static const maxTransfer = 20 * 1024 * 1024;
  Future<Map<String,dynamic>> notes({int offset = 0}) =>
      _get('/api/v1/notes/list', query: {'offset': '$offset'});
  Future<Map<String,dynamic>> note(String id) =>
      _get('/api/v1/notes/get', query: {'id': id});
  Future<Map<String,dynamic>> saveNote(String title, String body, {String? id, String? revision}) =>
      _get('/api/v1/notes/save', post: true, contentType: 'application/json',
        payload: utf8.encode(jsonEncode({'id':id,'title':title,'body':body,'revision':revision})));
  Future<Map<String,dynamic>> files() => _get('/api/v1/files/list');
  Future<void> upload(String name, List<int> bytes) async {
    if (bytes.length > maxTransfer) throw const FormatException('Maximum file size is 20 MiB.');
    await _get('/api/v1/files/upload', post: true, query: {'name':name},
      payload: bytes, contentType: 'application/octet-stream');
  }
  Future<List<int>> download(String id) async {
    if (!validTrackId(id)) throw const FormatException('Invalid file ID.');
    final client = HttpClient()..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 5)..autoUncompress = false;
    try {
      final req = await client.getUrl(base.replace(path:'/api/v1/files/download', queryParameters:{'id':id}))
          .timeout(const Duration(seconds: 10));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_code');
      final res = await req.close().timeout(const Duration(seconds: 15));
      if (res.statusCode != 200 || res.contentLength < 0 || res.contentLength > maxTransfer) {
        throw const LiveServerException('File unavailable or download permission denied.');
      }
      final bytes = <int>[];
      await res.forEach((chunk) {
        if (bytes.length + chunk.length > maxTransfer) throw const LiveServerException('File too large.');
        bytes.addAll(chunk);
      }).timeout(const Duration(minutes: 2));
      if (bytes.length != res.contentLength) throw const LiveServerException('Incomplete transfer.');
      return bytes;
    } finally { client.close(force:true); }
  }

  Future<Map<String,dynamic>> aiModels() => _get('/api/v1/ai/models');
  Future<String> aiStart(String model, List<Map<String,String>> messages) async {
    final result = await _get('/api/v1/ai/start', post: true,
      contentType: 'application/json',
      payload: utf8.encode(jsonEncode({'model':model,'messages':messages})));
    final id = result['id'];
    if (id is! String || !RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
      throw const LiveServerException('Invalid generation ID.');
    }
    return id;
  }
  Future<Map<String,dynamic>> aiResult(String id) =>
    _get('/api/v1/ai/result', query:{'id':id});
  Future<void> aiCancel(String id) async {
    await _get('/api/v1/ai/cancel', post:true,query:{'id':id});
  }

  Future<Map<String,dynamic>> games(String kind,{String query='',int offset=0}) {
    if (!const {'games','roms'}.contains(kind)) throw const FormatException('Invalid library.');
    return _get('/api/v1/gaming/library',query:{'kind':kind,'q':query,'offset':'$offset'});
  }
  Future<void> requestGame(String kind,String id) async {
    if (!const {'games','roms'}.contains(kind) || !validTrackId(id)) {
      throw const FormatException('Invalid game.');
    }
    await _get('/api/v1/gaming/request',post:true,query:{'kind':kind,'id':id});
  }

  Future<Map<String,dynamic>> gameServers() => _get('/api/v1/servers/list');
  Future<void> requestServerAction(String id,String action) async {
    if (!validTrackId(id) || !const {'start','stop'}.contains(action)) {
      throw const FormatException('Invalid server action.');
    }
    await _get('/api/v1/servers/request',post:true,query:{'id':id,'action':action});
  }

  Future<Map<String, dynamic>> hardware() => _get('/api/v1/hardware');

  Future<Map<String, dynamic>> state() async {
    final data = await _get('/api/v1/state');
    if (data['version'] is! String || data['modules'] is! List ||
        (data['media'] != null && data['media'] is! Map)) {
      throw const LiveServerException('Invalid Live Server state.');
    }
    return data;
  }
}

class LiveServerException implements Exception {
  const LiveServerException(this.message);
  final String message;
  @override
  String toString() => message;
}
