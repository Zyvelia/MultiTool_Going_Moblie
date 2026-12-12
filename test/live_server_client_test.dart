import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import '../lib/services/live_server_client.dart';

void main() {
  test('accepts only explicit Tailscale IPv4 HTTP or HTTPS endpoints', () {
    expect(LiveServerClient.parseAddress('http://100.64.1.23:8790').host, '100.64.1.23');
    expect(LiveServerClient.parseAddress('https://100.64.1.23:8790').scheme, 'https');
    expect(LiveServerClient.validTrackId(List.filled(64, 'a').join()), isTrue);
    expect(LiveServerClient.validTrackId('../secret'), isFalse);
    for (final url in [
      'http://127.0.0.1:8790', 'http://192.168.1.2:8790',
      'http://100.128.0.1:8790', 'http://100.63.1.2:8790',
      'http://example.com:8790', 'http://100.64.1.23:8790/api',
      'http://user@100.64.1.23:8790', 'http://100.64.1.23:8790?token=x',
      'http://100.64.1.23:8790/#x', 'https://example.com:8790',
      'http://100.64.1.23', 'http://100.64.1.23:80',
    ]) {
      expect(() => LiveServerClient.parseAddress(url), throwsFormatException, reason: url);
    }
  });
  test('native QR round trip, strict destination checks and pinned credentials', () {
    final code = List.filled(64, 'a').join();
    const url = 'http://device.tailnet.ts.net:8790';
    final qr = jsonEncode({'protocol':1,'url':url,'code':code});
    final data = LiveServerClient.parsePairingQr(qr);
    expect(data, {'url':url,'code':code});
    final link = Uri(scheme:'zmtremote',host:'pair',queryParameters:{'payload':qr});
    expect(LiveServerClient.parsePairingQr(link.toString()),data);
    for (final invalid in [
      'zmtremote://other?payload=x',
      'zmtremote://pair?payload=x&payload=y',
      'zmtremote://pair?payload=x#fragment',
      'zmtremote://pair?payload=x&other=y',
    ]) {
      expect(() => LiveServerClient.parsePairingQr(invalid), throwsFormatException);
    }
    final endpoint = LiveServerClient.parseEndpoint(url);
    final pin = LiveServerClient.pinEndpoint(endpoint,[InternetAddress('100.64.1.23')]);
    final client = LiveServerClient.restore({'url':url,'pin':pin.toString(),'token':code});
    expect(client.address.toString(),url);
    expect(client.base.host,'100.64.1.23');
    expect(client.withToken(code).address.toString(),url);
    expect(client.musicCacheKey(code),client.withToken(code).musicCacheKey(code));
    expect(client.musicCacheKey(code),isNot(client.withToken(List.filled(64,'b').join()).musicCacheKey(code)));
    expect(client.musicArtworkUri(code).path,'/api/v1/music/artwork');
    expect(client.musicArtworkUri(code).host,'100.64.1.23');
    expect(LiveServerClient.restore({'url':pin.toString(),'token':code}).base,pin);
    for (final answers in <List<InternetAddress>>[
      [], [InternetAddress('8.8.8.8')], [InternetAddress('127.0.0.1')],
      [InternetAddress('100.64.1.23'),InternetAddress('100.64.1.24')],
    ]) {
      expect(() => LiveServerClient.pinEndpoint(endpoint,answers),throwsFormatException);
    }
    for (final bad in ['http://example.com:8790','http://device.tailnet.ts.net:8790/api',
      'http://127.0.0.1:8790','http://user@device.tailnet.ts.net:8790']) {
      expect(() => LiveServerClient.parsePairingQr(jsonEncode({'protocol':1,'url':bad,'code':code})),throwsFormatException);
    }
    expect(() => LiveServerClient.parsePairingQr('http://device.tailnet.ts.net:8785/#browser'),throwsFormatException);
    expect(() => LiveServerClient.parsePairingQr(jsonEncode({'protocol':2,'url':url,'code':code})),throwsFormatException);
    expect(() => LiveServerClient.restore({'url':url,'pin':'http://100.64.1.23:8785','token':code}),throwsFormatException);
  });
  test('rejects malformed session codes', () {
    expect(() => LiveServerClient('http://100.64.1.23:8790', 'abc'), throwsFormatException);
    expect(() => LiveServerClient('http://100.64.1.23:8790', List.filled(64, 'a').join()), returnsNormally);
  });
}
