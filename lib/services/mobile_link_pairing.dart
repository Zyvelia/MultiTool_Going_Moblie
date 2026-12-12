import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'live_server_client.dart';

/// Read the existing native pairing without probing legacy servers.
class MobileLinkPairing {
  static const _storage=FlutterSecureStorage(
    aOptions:AndroidOptions(migrateWithBackup:true),
    iOptions:IOSOptions(accessibility:KeychainAccessibility.first_unlock),
  );
  static Future<LiveServerClient?> load() async {
    final raw=await _storage.read(key:'zmt_live_pair_v1');
    if(raw==null)return null;
    return LiveServerClient.restore(jsonDecode(raw) as Map<String,dynamic>);
  }
}
