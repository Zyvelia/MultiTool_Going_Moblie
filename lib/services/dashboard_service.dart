import 'package:flutter/foundation.dart';

import 'connectivity_service.dart';
import 'offline_cache_service.dart';
import 'live_music_cache.dart';
import 'mobile_link_pairing.dart';
import 'live_server_client.dart';

enum DashboardReachability { notConfigured, offline, reachable, denied, unavailable, unknown }

@immutable
class DashboardSnapshot {
  const DashboardSnapshot({
    required this.reachability,
    required this.checkedAt,
    this.network,
    this.paired,
    this.indexed,
    this.downloaded,
    this.downloadBytes,
    this.latencyMs,
  });

  final DashboardReachability reachability;
  final DateTime checkedAt;
  final NetworkType? network;
  final bool? paired;
  final int? indexed, downloaded, downloadBytes, latencyMs;

  String get connectionLabel => switch (reachability) {
    DashboardReachability.notConfigured => 'Music server not configured',
    DashboardReachability.offline => 'Phone network offline',
    DashboardReachability.reachable => 'PC music endpoint reachable',
    DashboardReachability.denied => 'Music endpoint denied access',
    DashboardReachability.unavailable => 'Music endpoint unavailable',
    DashboardReachability.unknown => 'Connection not verified',
  };

  String get networkLabel => switch (network) {
    NetworkType.wifi => 'Wi-Fi',
    NetworkType.cellular => 'Cellular',
    NetworkType.ethernet => 'Ethernet',
    NetworkType.other => 'Other network',
    NetworkType.offline => 'Offline',
    null => 'Network unknown',
  };
}

class DashboardService {
  Future<DashboardSnapshot> load() async {
    final cache = OfflineCacheService.instance;
    NetworkType? network;
    bool? paired;
    int? downloaded, bytes, latency;
    var reachability = DashboardReachability.unknown;

    Future<void> getNetwork() async {
      try {
        network = await ConnectivityService.instance.current().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }

    LiveServerClient? client;
    Future<void> getPairing() async {
      try {
        client = await MobileLinkPairing.load().timeout(const Duration(seconds:3));
        paired = client != null;
      } catch (_) {}
    }
    Future<void> getCache() async {
      try {
        await cache.ensureReady().timeout(const Duration(seconds:4));
        downloaded = cache.count;
        bytes = cache.totalBytes;
      } catch (_) {}
      try {
        final saved = await LiveMusicCache().list().timeout(const Duration(seconds:4));
        downloaded = (downloaded ?? 0) + saved.length;
        bytes = (bytes ?? 0) + saved.fold<int>(0,(sum,x)=>sum+(x['bytes'] as int));
      } catch (_) {}
    }
    await Future.wait([getNetwork(),getPairing(),getCache()]);
    final endpoint=client;
    if(network==NetworkType.offline){
      reachability=DashboardReachability.offline;
    }else if(endpoint==null){
      reachability=paired==false?DashboardReachability.notConfigured:DashboardReachability.unknown;
    }else{
      try{
        final watch=Stopwatch()..start();
        final caps=await endpoint.capabilities();
        latency=watch.elapsedMilliseconds;
        reachability=caps['music_streaming']==true
            ?DashboardReachability.reachable:DashboardReachability.denied;
      }on LiveServerException catch(e){
        reachability=e.message.startsWith('Access code')||e.message.startsWith('Permission denied')
          ?DashboardReachability.denied:DashboardReachability.unavailable;
      }catch(_){reachability=DashboardReachability.unavailable;}
    }
    return DashboardSnapshot(
      reachability: reachability, checkedAt: DateTime.now(), network: network,
      paired: paired, downloaded: downloaded, downloadBytes: bytes,
      latencyMs: latency,
    );
  }
}
