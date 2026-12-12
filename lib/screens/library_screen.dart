import 'dart:async';
import 'dart:io';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'live_music_screen.dart';
import 'package:path_provider/path_provider.dart';
import '../models/now_playing.dart';
import '../models/server_profile.dart';
import '../models/song.dart';
import '../services/api_service.dart';
import '../services/audio_background.dart';
import '../services/connectivity_service.dart';
import '../services/library_index_service.dart';
import '../services/local_audio_source.dart';
import '../services/app_navigation.dart';
import '../services/music_auto_cache_service.dart';
import '../services/offline_cache_service.dart';
import '../services/phone_playback.dart';
import '../services/playback_order.dart';
import '../services/settings_service.dart';
import '../services/user_facing_error.dart';
import '../theme/app_colors.dart';
import '../widgets/mini_player.dart';
import '../widgets/now_playing_sheet.dart';
import '../widgets/pc_mini_player.dart';
import '../widgets/song_tile.dart';
import 'downloads_screen.dart';
import 'home_leading.dart';
import 'settings_screen.dart';

enum _PlaySource { phone, pc }

enum _BrowseTab { songs, artists, downloads }

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => LibraryScreenState();
}

class LibraryScreenState extends State<LibraryScreen>

    with SingleTickerProviderStateMixin {
  final _settings = SettingsService();
  ApiService? _api;
  ResolvedServer? _server;
  AudioPlayer? _audio;
  PhonePlayback? _playback;
  File? _androidFile;
  StreamSubscription<int?>? _indexSub;
  StreamSubscription<ProcessingState>? _processingSub;
  StreamSubscription<PlaybackEvent>? _eventSub;
  bool _pollingNowPlaying = false;
  StreamSubscription<NetworkType>? _connectivitySub;
  NetworkType _networkType = NetworkType.other;
  bool _reconnecting = false;
  final _searchController = TextEditingController();
  Timer? _debounce;

  final List<Song> _songs = [];
  int _offset = 0;
  int _total = 0;
  bool _hasMore = false;
  bool _loading = false;
  bool _fetching = false;
  String? _error;
  String _query = '';

  _PlaySource _source = _PlaySource.phone;
  Timer? _pollTimer;
  NowPlaying? _nowPlaying;
  bool _sendingControl = false;

  int _midStreamRetries = 0;

  final _cache = OfflineCacheService.instance;
  final _libraryIndex = LibraryIndexService.instance;
  StreamSubscription<CacheEvent>? _cacheSub;
  StreamSubscription<LibraryIndexState>? _libraryIndexSub;
  bool _indexSyncing = false;
  int _indexSyncDone = 0;
  int _indexSyncTotal = 0;
  final Map<int, double> _downloadProgress = {};
  bool _batchActive = false;
  int _batchDone = 0;
  int _batchTotal = 0;
  bool _fetchingBatchList = false;
  bool _offlineFallback = false;
  bool _needsPairing = false;

  ConcatenatingAudioSource? _playlist;
  int _playGen = 0;
  Directory? _remoteCacheDir;
  bool _shuffleEnabled = false;
  LoopMode _loopMode = LoopMode.off;

  /// Songs in the order they will actually play. This stays aligned with the
  /// player: just_audio shuffle is left off because its index does not match
  /// the audible item on iOS.
  final List<Song> _queue = [];
  int _queueIndex = -1;
  List<Song> _linearQueue = [];
  int _windowStart = 0;
  int _windowCount = 0;
  bool _followPlayerIndex = false;
  int? _expectedPlayerIndex;
  bool _skipping = false;
  final _nowPlayingSnapshot = ValueNotifier<NowPlayingSnapshot?>(null);

  // Browse tab state
  _BrowseTab _browseTab = _BrowseTab.songs;
  // Artist expand state — key is artist name
  final Set<String> _expandedArtists = {};
  // Artist list built from the cached songs (always available offline)
  Map<String, List<Song>> _artistMap = {};

  late final TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this)
      ..addListener(() {
        if (!_tabController.indexIsChanging) {
          setState(() {
            _browseTab = switch (_tabController.index) {
              0 => _BrowseTab.songs,
              1 => _BrowseTab.artists,
              _ => _BrowseTab.downloads,
            };
          });
          // When switching to Artists tab, always build from cache
          if (_browseTab == _BrowseTab.artists) _rebuildArtistMap();
        }
      });
    _init();
    _initConnectivity();
    _cacheSub = _cache.events.listen(_onCacheEvent);
    WidgetsBinding.instance.addPostFrameCallback((_) => _handleExternalOpen());
    _libraryIndexSub = _libraryIndex.events.listen(_onLibraryIndexEvent);
  }

  AudioPlayer get _player => _audio!;
  bool get _hasPlayer => _audio != null;

  Future<void>? _playerReady;

  Future<void> _ensurePlayer() {
    if (mobileLinkAudioActive) return Future<void>.error(StateError('Desktop library owns phone audio.'));
    final existing = _playerReady;
    if (existing != null) return existing;
    final created = _createPlayer();
    _playerReady = created;
    return created.catchError((Object e) {
      if (identical(_playerReady, created)) _playerReady = null;
      throw e;
    });
  }

  Future<void> _createPlayer() async {
    await ensureAudioBackground();
    if (!mounted || _audio != null || mobileLinkAudioActive) return;
    final player = AudioPlayer();
    _audio = player;
    final playback = PhonePlayback(player);
    playback.onAndroidEnded = _onAndroidFileEnded;
    playback.onAndroidError = _onAndroidFileError;
    _playback = playback;
    _indexSub = player.currentIndexStream.listen((index) {
      if (index == null || !_followPlayerIndex || _playlist == null) return;
      if (_expectedPlayerIndex != null && index != _expectedPlayerIndex) return;
      _expectedPlayerIndex = null;
      final queueIndex = _windowStart + index;
      if (queueIndex < 0 || queueIndex >= _queue.length) return;
      final expected = _queue[queueIndex];
      final tag = player.sequenceState?.currentSource?.tag;
      if (tag is MediaItem) {
        final id = int.tryParse(tag.id);
        if (id != null && id != expected.id) return;
      }
      _rememberQueueIndex(queueIndex);
    });
    _processingSub = player.processingStateStream.listen((state) {
      if (!mounted || _source != _PlaySource.phone || state != ProcessingState.completed || _skipping) return;
      if (_loopMode == LoopMode.one) return;
      if (_playback?.playingAndroidFile == true) return;
      if (_playlist != null) {
        final index = player.currentIndex ?? 0;
        if (index + 1 < _windowCount && player.hasNext) return;
        final mapped = _windowStart + index;
        if (mapped >= 0 && mapped < _queue.length) _queueIndex = mapped;
      }
      if (_queueIndex < 0 || _queue.isEmpty) return;
      final atEnd = _queueIndex + 1 >= _queue.length;
      if (atEnd && _loopMode == LoopMode.off) return;
      _playNext();
    });
    _eventSub = player.playbackEventStream.listen(
      (_) {},
      onError: (Object e, StackTrace st) {
        if (!mounted || _source != _PlaySource.phone || _playback?.playingAndroidFile == true) return;
        final song = _songForRecovery(player.currentIndex ?? -1);
        if (song == null) return;
        if (_cache.isCached(song.id)) {
          if (_api != null &&
              _playingLocal &&
              _streamRetriedFor != song.id &&
              _phoneCouldNotOpenFile(e)) {
            _streamRetriedFor = song.id;
            unawaited(_fallbackToStream(song));
            return;
          }
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(explainError(e, doing: 'play this song'))),
            );
          }
          return;
        }
        if (_midStreamRetries >= 2) {
          _midStreamRetries = 0;
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(explainError(e, doing: 'keep playing'))),
            );
          }
          return;
        }
        _midStreamRetries++;
        final resumeAt = player.position;
        final recoveryGen = _playGen;
        Future.delayed(Duration(milliseconds: 500 * _midStreamRetries), () async {
          if (!mounted || recoveryGen != _playGen || !_isCurrentSong(song) || _source != _PlaySource.phone) return;
          await _recoverTrack(song, resumeAt);
        });
      },
    );
  }

  // just_audio.play() completes on pause or completion, not when audio starts.
  // Never hold a queue-transition lock until the entire track has played.
  void _startAudio() {
    unawaited(_player.play().catchError((Object error, StackTrace stack) {
      debugPrint('Music playback: $error');
    }));
  }

  Future<void> _recoverTrack(Song song, Duration resumeAt) async {
    final gen = _playGen;
    if (!mounted || !_isCurrentSong(song)) return;
    if (_cache.isCached(song.id)) {
      try {
        await _player.setAudioSource(
          _sourceFor(song),
          initialPosition: resumeAt,
        );
        if (!mounted || gen != _playGen) return;
        await _applyPlaybackModes();
        if (!mounted || gen != _playGen) return;
        _startAudio();
        _midStreamRetries = 0;
        _detachPlaylist();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(explainError(e, doing: 'play this song'))),
          );
        }
      }
      return;
    }
    try {
      await _player.setAudioSource(
        _sourceFor(song),
        initialPosition: resumeAt,
      );
      if (!mounted || gen != _playGen) return;
      _startAudio();
      _midStreamRetries = 0;
      _detachPlaylist();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(explainError(e, doing: 'play this song'))),
        );
      }
    }
  }

  Future<void> _init() async {
    await _cache.ensureReady();
    await _libraryIndex.ensureReady();
    if (_libraryIndex.count > 0) _rebuildArtistMap();
    unawaited(_ensureRemoteCacheDir());
    releaseLegacyMusicForLink = _releaseForMobileLink;
    unawaited(_ensurePlayer());

    if (_cache.count > 0) {
      _paintCachedLibrary();
      _rebuildArtistMap();
      if (mounted) setState(() => _reconnecting = true);
      await Future<void>.delayed(Duration.zero);
    }

    final net = await ConnectivityService.instance.current();
    if (mounted) setState(() => _networkType = net);

    if (net == NetworkType.offline) {
      unawaited(_resolveServer(skipProbe: true));
      _paintCachedLibrary();
      return;
    }

    await _connectAndLoadLive();
  }

  Future<void> _ensureRemoteCacheDir() async {
    if (_remoteCacheDir != null) return;
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/just_audio_cache/remote');
    await dir.create(recursive: true);
    _remoteCacheDir = dir;
  }

  Future<void> _resolveServer({bool skipProbe = false}) async {
    final server = await _settings.resolveMusicServer(skipProbe: skipProbe);
    if (!mounted || server == null) return;
    setState(() {
      _server = server;
      _api = ApiService(server.baseUrl);
    });
  }

  Future<void> _connectAndLoadLive() async {
    await _resolveServer();
    if (!mounted || _api == null) return;
    _rebuildArtistMap();
    unawaited(_syncLibraryIndex());
    await _loadSongs(reset: true);
  }

  Future<void> _syncLibraryIndex() async {
    final api = _api;
    if (api == null) return;
    await _libraryIndex.sync(api);
  }

  void _onLibraryIndexEvent(LibraryIndexState state) {
    if (!mounted) return;
    switch (state.event) {
      case LibraryIndexEvent.syncStarted:
        setState(() {
          _indexSyncing = true;
          _indexSyncDone = 0;
          _indexSyncTotal = 0;
        });
        break;
      case LibraryIndexEvent.syncProgress:
        setState(() {
          _indexSyncing = true;
          _indexSyncDone = state.done;
          _indexSyncTotal = state.total;
        });
        break;
      case LibraryIndexEvent.syncFinished:
        setState(() {
          _indexSyncing = false;
          _indexSyncDone = state.done;
          _indexSyncTotal = state.total;
        });
        _rebuildArtistMap();
        break;
      case LibraryIndexEvent.syncFailed:
        setState(() => _indexSyncing = false);
        break;
    }
  }

  void _paintSongs(
    List<Song> songs, {
    required bool reset,
    int? total,
    bool hasMore = false,
    bool offlineFallback = false,
  }) {
    if (!mounted) return;
    setState(() {
      if (reset) {
        _songs
          ..clear()
          ..addAll(songs);
        _offset = songs.length;
      } else {
        _songs.addAll(songs);
        _offset += songs.length;
      }
      _total = total ?? _songs.length;
      _hasMore = hasMore;
      _loading = false;
      _offlineFallback = offlineFallback;
      if (!offlineFallback) _needsPairing = false;
      _error = null;
      _reconnecting = false;
    });
    _rebuildArtistMap();
  }

  void _paintCachedLibrary() {
    var list = _cache.downloadedSongs;
    final q = _query.trim().toLowerCase();
    if (q.isNotEmpty) {
      list = list
          .where((s) =>
              s.title.toLowerCase().contains(q) ||
              s.artist.toLowerCase().contains(q) ||
              s.album.toLowerCase().contains(q))
          .toList();
    }
    if (_cache.count == 0) {
      if (mounted) {
        setState(() {
          _offlineFallback = true;
          _loading = false;
          _reconnecting = false;
          _hasMore = false;
          if (_songs.isEmpty) {
            _error = 'Offline and nothing downloaded yet.';
          }
        });
      }
      return;
    }
    _paintSongs(list, reset: true, offlineFallback: true);
  }

  /// Artist browse uses the synced library index when available (full PC
  /// metadata). Falls back to the current song page or downloads only.
  void _rebuildArtistMap() {
    Map<String, List<Song>> sorted;
    if (_libraryIndex.count > 0) {
      sorted = _libraryIndex.artistMap();
    } else {
      final map = <String, List<Song>>{};
      final source =
          _offlineFallback ? _cache.downloadedSongs : _songs;
      for (final song in source) {
        final artist =
            song.artist.isNotEmpty ? song.artist : 'Unknown Artist';
        (map[artist] ??= []).add(song);
      }
      sorted = Map.fromEntries(
        map.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
      );
    }
    if (mounted) setState(() => _artistMap = sorted);
  }

  /// Artists tab: match artist **names** only; each hit shows their full catalog.
  Map<String, List<Song>> get _filteredArtistMap {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _artistMap;
    final result = <String, List<Song>>{};
    for (final entry in _artistMap.entries) {
      if (entry.key.toLowerCase().contains(q)) {
        result[entry.key] = entry.value;
      }
    }
    return result;
  }

  List<Song> _songsForLibraryPlayback({bool applyQuery = true}) {
    List<Song> list;
    if (_libraryIndex.count > 0) {
      list = List<Song>.from(_libraryIndex.songs);
    } else if (_offlineFallback) {
      list = List<Song>.from(_cache.downloadedSongs);
    } else {
      list = List<Song>.from(_songs);
    }
    if (applyQuery && _query.trim().isNotEmpty) {
      final q = _query.trim().toLowerCase();
      list = list
          .where((s) =>
              s.title.toLowerCase().contains(q) ||
              s.artist.toLowerCase().contains(q) ||
              s.album.toLowerCase().contains(q))
          .toList();
    }
    return list;
  }

  List<Song> _songsForArtist(String artist) {
    return List<Song>.from(
      _artistMap[artist] ?? _filteredArtistMap[artist] ?? const [],
    );
  }

  Future<void> _applyPlaybackModes() async {
    if (!_hasPlayer) return;
    // Shuffle stays off inside just_audio. On iOS its current index does not
    // match the item that is actually playing, so the queue is ordered here.
    if (_player.shuffleModeEnabled) {
      await _player.setShuffleModeEnabled(false);
    }
    final mode = _loopMode == LoopMode.one ? LoopMode.one : LoopMode.off;
    await _player.setLoopMode(mode);
  }

  void _toggleShuffle() {
    final enable = !_shuffleEnabled;
    setState(() => _shuffleEnabled = enable);
    _publishNowPlaying();
    if (_queue.length < 2 || _queueIndex < 0) return;
    unawaited(_applyShuffleOrder(enable));
  }

  Future<void> _applyShuffleOrder(bool enable) async {
    if (_queue.isEmpty || _queueIndex < 0 || _queueIndex >= _queue.length) return;
    final currentId = _queue[_queueIndex].id;
    if (enable) {
      final linear = _linearQueue.isNotEmpty
          ? List<Song>.from(_linearQueue)
          : List<Song>.from(_queue);
      _linearQueue = linear;
      final start = linear.indexWhere((s) => s.id == currentId);
      final arrangement = arrangePlayback(
        songs: linear,
        startIndex: start < 0 ? 0 : start,
        shuffleUpcoming: true,
      );
      _queue
        ..clear()
        ..addAll(arrangement.order);
      _queueIndex = arrangement.startIndex;
    } else {
      final linear = _linearQueue.isNotEmpty
          ? List<Song>.from(_linearQueue)
          : List<Song>.from(_queue);
      _linearQueue = [];
      _queue
        ..clear()
        ..addAll(linear);
      final idx = _queue.indexWhere((s) => s.id == currentId);
      _queueIndex = idx < 0 ? 0 : idx;
    }
    _rememberQueueIndex(_queueIndex);
    final android = _playback?.playingAndroidFile ?? false;
    if (!android && _playlist != null && _hasPlayer) {
      await _playQueue(
        const [],
        startIndex: _queueIndex,
        arrange: false,
        resumeAt: _playback!.position,
      );
    }
  }

  void _toggleRepeat() {
    setState(() {
      _loopMode = switch (_loopMode) {
        LoopMode.off => LoopMode.all,
        LoopMode.all => LoopMode.one,
        LoopMode.one => LoopMode.off,
      };
    });
    if (_hasPlayer) unawaited(_applyPlaybackModes());
    _publishNowPlaying();
  }

  Future<void> _applySongList(
    List<Song> songs, {
    required bool reset,
    int? total,
    bool hasMore = false,
    bool offlineFallback = false,
  }) async {
    _paintSongs(
      songs,
      reset: reset,
      total: total,
      hasMore: hasMore,
      offlineFallback: offlineFallback,
    );
    if (reset) _detachPlaylist();
    if (_api != null && !offlineFallback && songs.isNotEmpty) {
      unawaited(
        MusicAutoCacheService.instance.runIfAllowed(
          librarySongs: _songs,
          api: _api!,
        ),
      );
    }
  }

  Future<void> _showCachedLibrary() async {
    await _cache.ensureReady();
    _paintCachedLibrary();
    _detachPlaylist();
  }

  /// Up to 32 songs, starting at the one that should play now. Building the
  /// whole library as [LockCachingAudioSource]s before the first byte was
  /// the main tap delay. The chosen song is item 0 so iOS, which can ignore
  /// `initialIndex`, still starts on the right track.
  ConcatenatingAudioSource _playlistWindow(
    List<Song> songs,
    int focusIndex, {
    int maxItems = 32,
  }) {
    final start = playbackWindowStart(focusIndex, songs.length);
    final end = (start + maxItems).clamp(0, songs.length);
    _windowStart = start;
    _windowCount = end - start;
    final slice = songs.sublist(start, end);
    return ConcatenatingAudioSource(
      useLazyPreparation: true,
      children: [
        for (var i = 0; i < slice.length; i++)
          _sourceFor(slice[i], claim: i == 0),
      ],
    );
  }

  void _initConnectivity() {
    ConnectivityService.instance.current().then((t) {
      if (mounted) setState(() => _networkType = t);
    });
    _connectivitySub = ConnectivityService.instance.onChange.listen((type) async {
      final wasOffline = _networkType == NetworkType.offline;
      if (mounted) setState(() => _networkType = type);

      if (type == NetworkType.offline) {
        if (_source == _PlaySource.pc) _setSource(_PlaySource.phone);
        if (!_offlineFallback) await _showCachedLibrary();
        return;
      }
      if (!wasOffline) return;

      setState(() => _reconnecting = true);
      final server = await _settings.resolveMusicServer();
      if (!mounted) return;
      if (server != null && server.baseUrl != _server?.baseUrl) {
        setState(() {
          _server = server;
          _api = ApiService(server.baseUrl);
        });
      } else if (server != null && _api == null) {
        setState(() {
          _server = server;
          _api = ApiService(server.baseUrl);
        });
      }
      await _loadSongs(reset: true);
      if (_source == _PlaySource.pc) await _pollNowPlaying();
      if (mounted) setState(() => _reconnecting = false);
    });
  }

  Future<void> _releaseForMobileLink() async {
    ++_playGen;
    try { await _playerReady; } catch (_) {}
    await _indexSub?.cancel(); _indexSub = null;
    await _processingSub?.cancel(); _processingSub = null;
    await _eventSub?.cancel(); _eventSub = null;
    final playback = _playback;
    _playback = null; _audio = null; _playerReady = null;
    _detachPlaylist(); _queue.clear(); _queueIndex = -1;
    _nowPlayingSnapshot.value = null;
    if (playback != null) await playback.dispose();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (releaseLegacyMusicForLink == _releaseForMobileLink) releaseLegacyMusicForLink = null;
    _tabController.dispose();
    _debounce?.cancel();
    _pollTimer?.cancel();
    _connectivitySub?.cancel();
    _cacheSub?.cancel();
    _indexSub?.cancel();
    _processingSub?.cancel();
    _eventSub?.cancel();
    _playGen++;
    _libraryIndexSub?.cancel();
    _playback?.dispose();
    _nowPlayingSnapshot.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onCacheEvent(CacheEvent evt) {
    if (!mounted) return;
    setState(() {
      switch (evt.type) {
        case CacheEventType.progress:
          if (evt.songId != null) _downloadProgress[evt.songId!] = evt.progress ?? -1;
          break;
        case CacheEventType.started:
          if (evt.songId != null) _downloadProgress[evt.songId!] = -1;
          break;
        case CacheEventType.completed:
        case CacheEventType.removed:
          if (evt.songId != null) _downloadProgress.remove(evt.songId);
          break;
        case CacheEventType.error:
          if (evt.songId != null) _downloadProgress.remove(evt.songId);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(explainError(evt.error ?? 'download failed', doing: 'download that song'))),
          );
          break;
        case CacheEventType.cleared:
          _downloadProgress.clear();
          break;
        case CacheEventType.batchStarted:
          _batchActive = true;
          _batchDone = 0;
          _batchTotal = evt.batchTotal ?? 0;
          break;
        case CacheEventType.batchProgress:
          _batchDone = evt.batchDone ?? _batchDone;
          _batchTotal = evt.batchTotal ?? _batchTotal;
          break;
        case CacheEventType.batchFinished:
        case CacheEventType.batchCancelled:
          _batchActive = false;
          if (evt.type == CacheEventType.batchFinished && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Downloaded ${evt.batchDone ?? 0} songs')),
            );
          }
          break;
      }
    });
    // Keep artist map fresh when cache changes
    if (evt.type == CacheEventType.completed ||
        evt.type == CacheEventType.removed ||
        evt.type == CacheEventType.batchFinished ||
        evt.type == CacheEventType.cleared) {
      _rebuildArtistMap();
    }
  }

  Future<void> _downloadAllTapped() async {
    if (_batchActive) {
      _cache.cancelBatch();
      return;
    }
    if (_api == null || _fetchingBatchList) return;

    final wifiOnly = await _settings.getMusicWifiOnlyDownloads();
    final metered = ConnectivityService.instance.isLikelyMetered(_networkType);
    if (wifiOnly && metered) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Downloads are Wi-Fi only — connect to Wi-Fi, or turn that '
              'off in Settings, to download over this connection.',
            ),
          ),
        );
      }
      return;
    }

    setState(() => _fetchingBatchList = true);
    List<Song> all;
    try {
      all = await _fetchAllMatchingSongs();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(explainError(e, doing: 'load the full song list'))),
        );
      }
      setState(() => _fetchingBatchList = false);
      return;
    }
    setState(() => _fetchingBatchList = false);

    final pending = all.where((s) => !_cache.isCached(s.id)).toList();
    if (pending.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Everything matching is already downloaded')),
        );
      }
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.card,
        title: const Text('Download all songs?', style: TextStyle(color: Colors.white)),
        content: Text(
          _query.isEmpty
              ? 'This downloads all ${pending.length} songs not already '
                  'saved to this device.'
              : 'This downloads ${pending.length} songs matching '
                  '"$_query" that aren\'t already saved to this device.',
          style: const TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Download'),
          ),
        ],
      ),
    );
    if (confirmed != true || _api == null) return;
    _cache.downloadAll(pending, _api!);
  }

  Future<List<Song>> _fetchAllMatchingSongs() async {
    final all = <Song>[];
    var offset = 0;
    while (true) {
      final result =
          await _api!.fetchSongs(query: _query, offset: offset, limit: 200);
      all.addAll(result.songs);
      offset += result.songs.length;
      if (!result.hasMore || result.songs.isEmpty) break;
    }
    return all;
  }

  SongCacheState _cacheStateFor(int songId) {
    if (_downloadProgress.containsKey(songId)) return SongCacheState.downloading;
    if (_cache.isCached(songId)) return SongCacheState.cached;
    return SongCacheState.none;
  }

  Future<void> _onCacheIconTap(Song song) async {
    final state = _cacheStateFor(song.id);
    if (state == SongCacheState.cached) {
      await _cache.remove(song.id);
      return;
    }
    if (state == SongCacheState.downloading) {
      _cache.cancelDownload(song.id);
      return;
    }
    if (_api == null) return;

    final wifiOnly = await _settings.getMusicWifiOnlyDownloads();
    final metered = ConnectivityService.instance.isLikelyMetered(_networkType);
    if (wifiOnly && metered) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Downloads are Wi-Fi only — connect to Wi-Fi, or turn that '
              'off in Settings, to download over this connection.',
            ),
          ),
        );
      }
      return;
    }
    _cache.download(song, _api!);
  }

  bool _isPairingFailure(String message) {
    final lower = message.toLowerCase();
    return lower.contains('pair') ||
        lower.contains('revok') ||
        lower.contains('signature') ||
        lower.contains('unknown phone');
  }

  Future<void> _loadSongs({bool reset = false}) async {
    if (_api == null || _fetching) return;

    if (reset && _networkType == NetworkType.offline) {
      await _showCachedLibrary();
      return;
    }

    final hadSongs = _songs.isNotEmpty;
    _fetching = true;
    setState(() {
      _error = null;
      if (hadSongs && reset) {
        _reconnecting = true;
      } else if (!hadSongs) {
        _loading = true;
      }
    });

    try {
      final result = await _api!.fetchSongs(
        query: _query,
        offset: reset ? 0 : _offset,
        limit: 100,
        timeout: reset
            ? const Duration(seconds: 2)
            : const Duration(seconds: 10),
      );
      await _applySongList(
        result.songs,
        reset: reset,
        total: result.total,
        hasMore: result.hasMore,
        offlineFallback: false,
      );
    } catch (e) {
      if (reset) {
        await _showCachedLibrary();
        final message = explainError(e, doing: 'load the music library');
        if (mounted && _songs.isEmpty) {
          setState(() {
            _needsPairing = _isPairingFailure(message);
            _error = message;
            _loading = false;
            _reconnecting = false;
          });
        } else if (mounted) {
          setState(() => _needsPairing = _isPairingFailure(message));
        }
      } else if (mounted) {
        setState(() {
          _error = explainError(e, doing: 'load the music library');
          _loading = false;
        });
      }
    } finally {
      _fetching = false;
    }
  }

  void handleExternalOpen() => _handleExternalOpen();

  void _handleExternalOpen() {
    if (!AppNavigation.pendingOpenNowPlaying) return;
    if (!mounted) return;
    if (!_hasPlayer || _playingSong == null) return;
    AppNavigation.clearPendingOpenNowPlaying();
    _openNowPlaying();
  }

  MediaItem _tagFor(Song song) {
    return MediaItem(
      id: song.id.toString(),
      title: song.title,
      artist: song.artist,
      album: song.album,
      duration: song.duration > 0 ? Duration(seconds: song.duration) : null,
      artUri: _cache.artUriFor(song.id),
    );
  }

  AudioSource _streamSource(Song song, {bool transcode = false, bool force = false}) {
    final tag = _tagFor(song);
    final uri = Uri.parse(_api!.streamUrl(song.id, transcode: transcode, force: force));
    // Android plays the same HTTPS URL the phone browser uses. The local
    // proxy is what was failing on Android 11.
    if (!Platform.isIOS) {
      return AudioSource.uri(uri, tag: tag);
    }
    final dir = _remoteCacheDir;
    if (dir != null) {
      final name = force ? '${song.id}.phone.m4a' : '${song.id}';
      return LockCachingAudioSource(
        uri,
        cacheFile: File('${dir.path}/$name'),
        tag: tag,
      );
    }
    return LockCachingAudioSource(uri, tag: tag);
  }

  AudioSource _localSource(File file, Song song) {
    if (!Platform.isAndroid) {
      return AudioSource.file(file.path, tag: _tagFor(song));
    }
    final ext = file.path.contains('.') ? file.path.split('.').last : 'mp3';
    return LocalFileAudioSource(file, mimeForAudioExt(ext), tag: _tagFor(song));
  }

  AudioSource _sourceFor(Song song, {bool claim = true}) {
    File? androidFile;
    var playingLocal = false;
    AudioSource source;
    if (_cache.isCached(song.id)) {
      final local = _cache.localPlayable(song.id) ?? _cache.localFile(song.id);
      if (local != null && local.existsSync() && local.lengthSync() >= 64) {
        playingLocal = true;
        if (Platform.isAndroid) androidFile = local;
        source = _localSource(local, song);
      } else if (_api == null) {
        final raw = _cache.localFile(song.id);
        playingLocal = true;
        source = _localSource(raw ?? File(''), song);
      } else {
        source = _streamSource(song);
      }
    } else if (_api == null) {
      final raw = _cache.localFile(song.id);
      playingLocal = true;
      source = _localSource(raw ?? File(''), song);
    } else {
      source = _streamSource(song);
    }
    if (claim) {
      _androidFile = androidFile;
      _playingLocal = playingLocal;
    }
    return source;
  }

  void _onAndroidFileEnded() {
    unawaited(Future<void>(() async {
      if (!mounted || _playback?.playingAndroidFile != true || _skipping) return;
      if (_loopMode == LoopMode.one) {
        await _playback?.seek(Duration.zero);
        await _playback?.play();
        return;
      }
      if (_queueIndex < 0 || _queue.isEmpty) return;
      final atEnd = _queueIndex + 1 >= _queue.length;
      if (atEnd && _loopMode == LoopMode.off) return;
      _playNext();
    }));
  }

  void _onAndroidFileError(String message) {
    if (!mounted) return;
    final song = _playingSong;
    if (song == null) return;
    if (_api != null && _streamRetriedFor != song.id) {
      _streamRetriedFor = song.id;
      unawaited(_fallbackToStream(song));
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(explainError(Exception(message), doing: 'play this song'))),
    );
  }

  Future<void> _fallbackToStream(Song song) async {
    final gen = _playGen;
    final api = _api;
    if (api == null || !_isCurrentSong(song) || _source != _PlaySource.phone) return;
    try {
      _playingLocal = false;
      _androidFile = null;
      _detachPlaylist();
      await _playback?.stopAndroidFile();
      await _player.setAudioSource(_streamSource(song, transcode: true, force: true));
      await _applyPlaybackModes();
      if (!mounted || gen != _playGen) return;
      _startAudio();
      unawaited(_cache.replaceForPhone(song, api));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(explainError(e, doing: 'play this song'))),
        );
      }
    }
  }

  bool _playingLocal = false;
  int? _streamRetriedFor;

  bool _phoneCouldNotOpenFile(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('-11800') ||
        text.contains('operation could not be completed') ||
        text.contains('source error') ||
        text.contains('failed to load') ||
        text.contains('cleartext') ||
        text.contains('127.0.0.1') ||
        text.contains('extractor') ||
        text.contains('could not read') ||
        text.contains('androidaudioerror') ||
        text.contains('connection');
  }

  void _onSearchChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      setState(() {
        _query = value;
        if (_browseTab == _BrowseTab.artists) {
          final q = value.trim().toLowerCase();
          if (q.isEmpty) {
            _expandedArtists.clear();
          } else {
            for (final name in _artistMap.keys) {
              if (name.toLowerCase().contains(q)) {
                _expandedArtists.add(name);
              }
            }
          }
        }
      });
      if (_browseTab == _BrowseTab.artists) {
        return;
      }
      if (_offlineFallback || _networkType == NetworkType.offline) {
        _showCachedLibrary();
      } else {
        _loadSongs(reset: true);
      }
    });
  }

  void _setSource(_PlaySource source) {
    if (source == _source) return;
    setState(() => _source = source);
    if (source == _PlaySource.pc) {
      _playGen++;
      if (_hasPlayer) unawaited(_playback?.pause());
      _startPolling();
    } else {
      _stopPolling();
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollNowPlaying();
    _pollTimer =
        Timer.periodic(const Duration(seconds: 1), (_) => _pollNowPlaying());
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _pollNowPlaying() async {
    final api = _api;
    if (api == null || _pollingNowPlaying || _source != _PlaySource.pc) return;
    _pollingNowPlaying = true;
    try {
      final np = await api.nowPlaying();
      if (mounted && identical(api, _api) && _source == _PlaySource.pc) setState(() => _nowPlaying = np);
    } catch (_) {} finally {
      _pollingNowPlaying = false;
    }
  }

  Future<void> _sendControl(String action, {int? songId, double? value}) async {
    if (_api == null || _sendingControl) return;
    _sendingControl = true;
    try {
      await _api!.control(action, songId: songId, value: value);
      await _pollNowPlaying();
    } on ControlException catch (e) {
      await _pollNowPlaying();
      if (mounted && !e.transient) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(explainError(e, doing: 'control the PC player'))),
        );
      }
    } catch (e) {
      await _pollNowPlaying();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(explainError(e, doing: 'control the PC player'))),
        );
      }
    } finally {
      _sendingControl = false;
    }
  }

  Song? get _playingSong {
    if (_queueIndex < 0 || _queueIndex >= _queue.length) return null;
    return _queue[_queueIndex];
  }

  bool _isCurrentSong(Song song) => _playingSong?.id == song.id;

  void _detachPlaylist() {
    _playlist = null;
    _followPlayerIndex = false;
    _windowCount = 0;
    _expectedPlayerIndex = null;
  }

  void _rememberQueueIndex(int queueIndex) {
    if (queueIndex < 0 || queueIndex >= _queue.length) return;
    final changed = queueIndex != _queueIndex;
    _queueIndex = queueIndex;
    _publishNowPlaying();
    if (changed && mounted) setState(() {});
  }

  void _publishNowPlaying() {
    final song = _playingSong;
    if (song == null) {
      if (_nowPlayingSnapshot.value != null) _nowPlayingSnapshot.value = null;
      return;
    }
    final next = NowPlayingSnapshot(
      song: song,
      hasPrev: _queueIndex > 0 || _loopMode != LoopMode.off,
      hasNext: _queueIndex + 1 < _queue.length || _loopMode != LoopMode.off,
      shuffleOn: _shuffleEnabled,
      loopMode: _loopMode,
    );
    final prev = _nowPlayingSnapshot.value;
    if (prev != null &&
        prev.song.id == next.song.id &&
        prev.song.title == next.song.title &&
        prev.song.artist == next.song.artist &&
        prev.song.album == next.song.album &&
        prev.hasPrev == next.hasPrev &&
        prev.hasNext == next.hasNext &&
        prev.shuffleOn == next.shuffleOn &&
        prev.loopMode == next.loopMode) {
      return;
    }
    _nowPlayingSnapshot.value = next;
  }

  Song? _songForRecovery(int playerIndex) {
    if (_playlist != null && playerIndex >= 0) {
      final queueIndex = _windowStart + playerIndex;
      if (queueIndex >= 0 && queueIndex < _queue.length) {
        final expected = _queue[queueIndex];
        final tag = _hasPlayer ? _player.sequenceState?.currentSource?.tag : null;
        if (tag is MediaItem) {
          final id = int.tryParse(tag.id);
          if (id != null && id != expected.id) {
            for (final song in _queue) {
              if (song.id == id) return song;
            }
          }
        }
        return expected;
      }
    }
    return _playingSong;
  }

  Future<void> _playIndex(int index) async {
    if (index < 0 || index >= _songs.length) return;
    await _playQueue(List<Song>.from(_songs), startIndex: index);
  }

  Future<void> _playQueue(
    List<Song> queue, {
    int startIndex = 0,
    bool? shuffle,
    bool arrange = true,
    Duration resumeAt = Duration.zero,
  }) async {
    if (arrange) {
      if (queue.isEmpty || startIndex < 0 || startIndex >= queue.length) return;
      if (shuffle != null) _shuffleEnabled = shuffle;
      final shuffleAll = shuffle == true;
      final shuffleUpcoming =
          shuffle == null && _shuffleEnabled && queue.length > 1;
      if (shuffleAll || shuffleUpcoming) {
        _linearQueue = List<Song>.from(queue);
      } else if (shuffle == false) {
        _linearQueue = [];
      }
      final arrangement = arrangePlayback(
        songs: queue,
        startIndex: startIndex,
        shuffleAll: shuffleAll,
        shuffleUpcoming: shuffleUpcoming,
      );
      _queue
        ..clear()
        ..addAll(arrangement.order);
      _queueIndex = arrangement.startIndex;
    } else if (startIndex < 0 || startIndex >= _queue.length) {
      return;
    } else {
      _queueIndex = startIndex;
    }

    final gen = ++_playGen;
    final ordered = List<Song>.of(_queue);
    final begin = _queueIndex;
    if (begin < 0 || begin >= ordered.length) return;
    final song = ordered[begin];
    _rememberQueueIndex(begin);
    final local = _cache.isCached(song.id);
    _streamRetriedFor = null;
    final needsConvert =
        local && _cache.localPlayable(song.id) == null && _api != null;

    unawaited(_ensureRemoteCacheDir());
    try {
      await _ensurePlayer();
    } catch (e) {
      if (mounted && gen == _playGen) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(explainError(e, doing: 'start the music player'))));
      }
      return;
    }
    if (gen != _playGen || !mounted || !_hasPlayer) return;
    setState(() {});

    Future<void> playSingle() async {
      _followPlayerIndex = false;
      final source = _sourceFor(song);
      if (Platform.isAndroid && _androidFile != null) {
        await _playback!.playAndroidFile(_androidFile!);
        if (gen != _playGen || !mounted) return;
        if (resumeAt > Duration.zero) await _playback!.seek(resumeAt);
        _detachPlaylist();
        _midStreamRetries = 0;
        return;
      }
      await _playback?.stopAndroidFile();
      _detachPlaylist();
      await _player.setAudioSource(source, initialPosition: resumeAt);
      if (gen != _playGen) return;
      await _applyPlaybackModes();
      if (!mounted || gen != _playGen) return;
      _startAudio();
      _midStreamRetries = 0;
    }

    Future<void> playWindowed(int i) async {
      await _playback?.stopAndroidFile();
      _followPlayerIndex = false;
      final source = _playlistWindow(ordered, i);
      await _player.setAudioSource(
        source,
        initialIndex: 0,
        initialPosition: resumeAt,
      );
      if (gen != _playGen) return;
      _playlist = source;
      _expectedPlayerIndex = null;
      _followPlayerIndex = true;
      await _applyPlaybackModes();
      if (!mounted || gen != _playGen) return;
      _startAudio();
      _midStreamRetries = 0;
    }

    final useWindowedPlaylist =
        ordered.length > 1 && !(Platform.isAndroid && local);

    Future<void> startPlayback() async {
      if (useWindowedPlaylist) {
        await playWindowed(begin);
      } else {
        await playSingle();
      }
    }

    try {
      await startPlayback();
      if (needsConvert && _api != null) {
        unawaited(_cache.replaceForPhone(song, _api!));
      }
    } catch (e) {
      if (local && _api != null && (_androidFile != null || _phoneCouldNotOpenFile(e))) {
        try {
          _playingLocal = false;
          _androidFile = null;
          await _playback?.stopAndroidFile();
          _detachPlaylist();
          await _player.setAudioSource(
            _streamSource(song, transcode: true, force: true),
            initialPosition: resumeAt,
          );
          if (gen != _playGen) return;
          unawaited(_applyPlaybackModes());
          _startAudio();
          _midStreamRetries = 0;
          unawaited(_cache.replaceForPhone(song, _api!));
          return;
        } catch (e2) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(explainError(e2, doing: 'play this song'))),
            );
          }
          return;
        }
      }
      if (local || _api == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(explainError(e, doing: 'play this song'))),
          );
        }
        return;
      }
      for (var attempt = 1; attempt <= 3; attempt++) {
        if (gen != _playGen) return;
        try {
          await startPlayback();
          return;
        } catch (err) {
          if (attempt == 3) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(explainError(err, doing: 'play this song'))),
              );
            }
            return;
          }
          await Future.delayed(Duration(milliseconds: 400 * attempt));
        }
      }
    }
  }

  Future<void> _playLibrary({required bool shuffle}) async {
    if (_source == _PlaySource.pc && !_offlineFallback) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Queue play works on “This phone”')),
      );
      return;
    }
    final list = _songsForLibraryPlayback();
    if (list.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Nothing to play')),
      );
      return;
    }
    await _playQueue(list, startIndex: 0, shuffle: shuffle);
  }

  Future<void> _playArtistCatalog(String artist, {required bool shuffle}) async {
    final songs = _songsForArtist(artist);
    if (songs.isEmpty) return;
    if (_source == _PlaySource.pc && !_offlineFallback) {
      _sendControl('play_song', songId: songs.first.id);
      return;
    }
    await _playQueue(songs, startIndex: 0, shuffle: shuffle);
  }

  Future<void> _playArtistSong(Song song, {required String artist}) async {
    final pool = _songsForArtist(artist);
    final idx = pool.indexWhere((s) => s.id == song.id);
    if (pool.isNotEmpty && idx >= 0) {
      if (_source == _PlaySource.pc && !_offlineFallback) {
        _sendControl('play_song', songId: song.id);
        return;
      }
      await _playQueue(pool, startIndex: idx);
      return;
    }
    if (_source == _PlaySource.pc && !_offlineFallback) {
      _sendControl('play_song', songId: song.id);
      return;
    }
    await _playQueue([song], startIndex: 0);
  }

  void _playNext() => _advanceQueue(1);

  void _playPrev() => _advanceQueue(-1);

  void _advanceQueue(int delta) {
    if (_skipping || _queue.isEmpty || _queueIndex < 0) return;
    var next = _queueIndex + delta;
    if (next < 0 || next >= _queue.length) {
      if (_loopMode == LoopMode.all && _queue.isNotEmpty) {
        next %= _queue.length;
        if (next < 0) next += _queue.length;
      } else if (_loopMode == LoopMode.one && _playback != null) {
        unawaited(_playback!.seek(Duration.zero));
        unawaited(_playback!.play());
        return;
      } else {
        return;
      }
    }
    final playerIndex = next - _windowStart;
    final inWindow = _playlist != null &&
        _hasPlayer &&
        playerIndex >= 0 &&
        playerIndex < _windowCount &&
        !(_playback?.playingAndroidFile ?? false);
    if (inWindow) {
      _expectedPlayerIndex = playerIndex;
      _rememberQueueIndex(next);
      _skipping = true;
      _player.seek(Duration.zero, index: playerIndex).whenComplete(() {
        if (!mounted) {
          _skipping = false;
          return;
        }
        if (_hasPlayer && _player.currentIndex == playerIndex) {
          _expectedPlayerIndex = null;
        }
        _skipping = false;
      });
      return;
    }
    _skipping = true;
    _playQueue(
      const [],
      startIndex: next,
      arrange: false,
    ).whenComplete(() => _skipping = false);
  }

  void _onSongTap(int index) {
    if (_source == _PlaySource.phone || _offlineFallback) {
      _playIndex(index);
    } else {
      _sendControl('play_song', songId: _songs[index].id);
    }
  }

  void _openNowPlaying() {
    final song = _playingSong;
    if (!_hasPlayer || song == null) return;
    _publishNowPlaying();
    NowPlayingSheet.show(
      context,
      player: _playback!,
      snapshot: _nowPlayingSnapshot,
      onPrev: _playPrev,
      onNext: _playNext,
      onToggleShuffle: _toggleShuffle,
      onToggleRepeat: _toggleRepeat,
      onPlayAll: () {
        Navigator.pop(context);
        _playLibrary(shuffle: false);
      },
      onShuffleAll: () {
        Navigator.pop(context);
        _playLibrary(shuffle: true);
      },
    );
  }

  // ─── Build ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    if (_api == null && _songs.isEmpty && !_offlineFallback) {
      return Scaffold(
        appBar: AppBar(
          leading: homeBackLeading(context),
          title: const Text('Library'),
          actions: [IconButton(tooltip: 'Desktop library and offline downloads', icon: const Icon(Icons.computer), onPressed: () => LiveMusicScreen.open(context)),],
        ),
        body: const Center(
          child: Text(
            'Tap the computer icon for Mobile Link music. For the legacy music server, configure Settings.',
            style: TextStyle(color: Colors.white54),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    final activeSongId =
        _source == _PlaySource.pc ? _nowPlaying?.songId : null;
    final offline = _offlineFallback || _networkType == NetworkType.offline;

    return Scaffold(
      appBar: AppBar(
        leading: homeBackLeading(context),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Music', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 21)),
            Text(_total > 0 ? '$_total tracks in library' : 'Your library',
                style: const TextStyle(color: AppColors.muted, fontSize: 11)),
          ],
        ),
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: AppColors.accent,
          labelColor: AppColors.accent,
          unselectedLabelColor: AppColors.muted,
          tabs: const [
            Tab(icon: Icon(Icons.queue_music), text: 'Songs'),
            Tab(icon: Icon(Icons.person), text: 'Artists'),
            Tab(icon: Icon(Icons.download_for_offline), text: 'Downloads'),
          ],
        ),
        actions: [
          IconButton(tooltip: 'Desktop library and offline downloads', icon: const Icon(Icons.computer), onPressed: () => LiveMusicScreen.open(context)),
          if (!_offlineFallback)
            IconButton(
              icon: _fetchingBatchList
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(_batchActive
                      ? Icons.cancel_outlined
                      : Icons.download_for_offline_outlined),
              tooltip: _batchActive ? 'Cancel downloading all' : 'Download all songs',
              onPressed: _fetchingBatchList ? null : _downloadAllTapped,
            ),
          IconButton(
            icon: const Icon(Icons.offline_pin),
            tooltip: 'Downloads',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const DownloadsScreen()),
            ),
          ),
        ],
      ),
      body: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: RadialGradient(
            center: Alignment.topRight, radius: 1.4,
            colors: [Color(0xFF21102D), AppColors.bg],
          ),
        ),
        child: Column(
        children: [
          // ── Status banners ──────────────────────────────────────────────
          if (_reconnecting)
            _StatusBanner(
              message: 'Checking connection… downloaded songs are ready',
              color: Colors.amber,
            )
          else if (_offlineFallback)
            _StatusBanner(
              message: _needsPairing
                  ? 'This phone is not paired — open Settings and pair it to load the PC library'
                  : _networkType == NetworkType.offline
                      ? 'Offline — playing downloaded songs'
                      : 'Desktop unreachable — showing downloaded songs only',
              color: Colors.amber,
            )
          else if (_networkType == NetworkType.offline)
            _StatusBanner(
              message: 'Offline — showing cached data',
              color: Colors.redAccent,
            )
          else if (_indexSyncing)
            _StatusBanner(
              message: _indexSyncTotal > 0
                  ? 'Syncing library metadata $_indexSyncDone / $_indexSyncTotal…'
                  : 'Syncing library metadata for Artists…',
              color: AppColors.accent,
            )
          else if (_server != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                _libraryIndex.lastSynced != null && _libraryIndex.count > 0
                    ? 'Connected: ${_server!.label} · ${_libraryIndex.count} tracks indexed'
                    : 'Connected: ${_server!.label}',
                style: const TextStyle(color: Colors.white24, fontSize: 11),
              ),
            ),

          // ── Batch download progress ──────────────────────────────────────
          if (_batchActive)
            Container(
              width: double.infinity,
              color: const Color(0xFFB03A2E).withValues(alpha: 0.12),
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Downloading $_batchDone/$_batchTotal…',
                          style: const TextStyle(color: Colors.white70, fontSize: 12.5),
                        ),
                        const SizedBox(height: 4),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: _batchTotal > 0 ? _batchDone / _batchTotal : null,
                            minHeight: 4,
                            backgroundColor: Colors.white12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: () => _cache.cancelBatch(),
                    child: const Text('Cancel', style: TextStyle(color: Colors.redAccent)),
                  ),
                ],
              ),
            ),

          // ── Play source toggle ───────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: SegmentedButton<_PlaySource>(
              segments: const [
                ButtonSegment(
                  value: _PlaySource.phone,
                  icon: Icon(Icons.phone_android),
                  label: Text('This phone'),
                ),
                ButtonSegment(
                  value: _PlaySource.pc,
                  icon: Icon(Icons.desktop_windows),
                  label: Text('PC speakers'),
                ),
              ],
              selected: {_source},
              showSelectedIcon: false,
              onSelectionChanged: (s) {
                if (offline && s.first == _PlaySource.pc) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('PC speakers need a connection to the desktop'),
                    ),
                  );
                  return;
                }
                _setSource(s.first);
              },
            ),
          ),

          // ── Search ───────────────────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
            child: TextField(
              controller: _searchController,
              onChanged: _onSearchChanged,
              decoration: InputDecoration(
                hintText: _browseTab == _BrowseTab.artists
                    ? 'Search artist names…'
                    : _offlineFallback
                        ? 'Search downloaded songs…'
                        : 'Search songs, artists, albums…',
                prefixIcon: const Icon(Icons.search, color: Colors.white38),
                suffixIcon: _query.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, color: Colors.white38, size: 18),
                        onPressed: () {
                          _searchController.clear();
                          _onSearchChanged('');
                        },
                      )
                    : null,
                filled: true,
                fillColor: AppColors.card,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: AppColors.border, width: 1),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: AppColors.accent, width: 1.5),
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
              ),
            ),
          ),

          // ── Tab content ──────────────────────────────────────────────────
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                _buildSongsTab(activeSongId),
                _buildArtistsTab(),
                _buildDownloadsTab(),
              ],
            ),
          ),

          // ── PC hint ─────────────────────────────────────────────────────
          if (_source == _PlaySource.pc && !(_nowPlaying?.attached ?? false))
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
              child: Text(
                'Open the Music Player page in the desktop app first — '
                'that\'s what actually drives the PC\'s speakers.',
                style: const TextStyle(color: Colors.white38, fontSize: 12.5),
                textAlign: TextAlign.center,
              ),
            ),

          // ── Mini players ─────────────────────────────────────────────────
          if (_source == _PlaySource.phone && _playingSong != null && _playback != null)
            MiniPlayer(
              player: _playback!,
              song: _playingSong!,
              onOpenExpanded: _openNowPlaying,
              onPrev: _playPrev,
              onNext: _playNext,
              hasPrev: _queueIndex > 0 || _loopMode != LoopMode.off,
              hasNext: _queueIndex + 1 < _queue.length || _loopMode != LoopMode.off,
            ),
          if (_source == _PlaySource.pc && (_nowPlaying?.attached ?? false))
            PcMiniPlayer(
              title: _nowPlaying!.title,
              artist: _nowPlaying!.artist,
              isPlaying: _nowPlaying!.isPlaying,
              position: _nowPlaying!.position,
              duration: _nowPlaying!.duration,
              hasPrev: _nowPlaying!.hasPrev,
              hasNext: _nowPlaying!.hasNext,
              onPlayPause: () =>
                  _sendControl(_nowPlaying!.isPlaying ? 'pause' : 'play'),
              onPrev: () => _sendControl('prev'),
              onNext: () => _sendControl('next'),
              onSeek: (v) => _sendControl('seek', value: v),
            ),
        ],
      ),
      ),
    );
  }

  // ─── Songs tab ────────────────────────────────────────────────────────────

  Widget _buildSongsTab(int? activeSongId) {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _error!,
                style: const TextStyle(color: Colors.redAccent),
                textAlign: TextAlign.center,
              ),
              if (_needsPairing) ...[
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const SettingsScreen()),
                    );
                    if (mounted) _loadSongs(reset: true);
                  },
                  child: const Text('Open Settings'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return NotificationListener<ScrollNotification>(
      onNotification: (notif) {
        if (_hasMore &&
            !_loading &&
            notif.metrics.pixels > notif.metrics.maxScrollExtent - 300) {
          _loadSongs();
        }
        return false;
      },
      child: ListView.builder(
        itemCount: _songs.length + (_loading ? 1 : 0),
        itemBuilder: (context, index) {
          if (index >= _songs.length) {
            return const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            );
          }
          final song = _songs[index];
          final active = _source == _PlaySource.phone
              ? _isCurrentSong(song)
              : song.id == activeSongId;
          return SongTile(
            song: song,
            active: active,
            onTap: () => _onSongTap(index),
            cacheState: _cacheStateFor(song.id),
            downloadProgress: _downloadProgress[song.id],
            onCacheTap: () => _onCacheIconTap(song),
          );
        },
      ),
    );
  }

  // ─── Artists tab ──────────────────────────────────────────────────────────

  Widget _buildArtistsTab() {
    final map = _filteredArtistMap;

    if (map.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.person_off_outlined, color: Colors.white24, size: 48),
              const SizedBox(height: 12),
              Text(
                _query.isNotEmpty
                    ? 'No artists match "$_query"'
                    : _indexSyncing
                        ? 'Syncing artist info from your PC…'
                        : 'No artist metadata yet.\nConnect to your desktop and open Library to sync.',
                style: const TextStyle(color: Colors.white38, fontSize: 14),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      itemCount: map.length,
      itemBuilder: (context, i) {
        final artist = map.keys.elementAt(i);
        final songs = map[artist]!;
        final isExpanded = _expandedArtists.contains(artist);
        final cachedCount = songs.where((s) => _cache.isCached(s.id)).length;

        return Column(
          children: [
            // Artist header row
            InkWell(
              onTap: () {
                setState(() {
                  if (isExpanded) {
                    _expandedArtists.remove(artist);
                  } else {
                    _expandedArtists.add(artist);
                  }
                });
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: isExpanded
                          ? AppColors.accent.withValues(alpha: 0.3)
                          : AppColors.border,
                      width: 0.5,
                    ),
                  ),
                  color: isExpanded
                      ? AppColors.accentMuted
                      : null,
                ),
                child: Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: AppColors.wine,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: const Icon(Icons.person, color: AppColors.accent, size: 18),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            artist,
                            style: TextStyle(
                              color: isExpanded ? AppColors.accent : Colors.white,
                              fontWeight: isExpanded
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                              fontSize: 15,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Text(
                                '${songs.length} song${songs.length == 1 ? '' : 's'}',
                                style: const TextStyle(
                                    color: Colors.white38, fontSize: 12),
                              ),
                              if (cachedCount > 0) ...[
                                const SizedBox(width: 6),
                                const Icon(Icons.offline_pin,
                                    size: 11, color: AppColors.accent),
                                const SizedBox(width: 2),
                                Text(
                                  '$cachedCount',
                                  style: const TextStyle(
                                      color: AppColors.accent, fontSize: 12),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    FutureBuilder<bool>(
                      future: MusicAutoCacheService.instance.isArtistEnabled(artist),
                      builder: (context, snap) {
                        final on = snap.data ?? false;
                        return IconButton(
                          tooltip: on
                              ? 'Auto-download on Wi‑Fi (on)'
                              : 'Auto-download on Wi‑Fi (off)',
                          icon: Icon(
                            on ? Icons.wifi : Icons.wifi_off,
                            color: on ? AppColors.accent : Colors.white38,
                            size: 22,
                          ),
                          onPressed: () async {
                            await MusicAutoCacheService.instance
                                .toggleArtist(artist, !on);
                            if (_api != null) {
                              unawaited(
                                MusicAutoCacheService.instance.runIfAllowed(
                                  librarySongs: _songs,
                                  api: _api!,
                                ),
                              );
                            }
                            if (mounted) setState(() {});
                          },
                        );
                      },
                    ),
                    IconButton(
                      tooltip: 'Play artist',
                      icon: const Icon(Icons.play_circle_outline,
                          color: AppColors.accent),
                      onPressed: () =>
                          _playArtistCatalog(artist, shuffle: false),
                    ),
                    IconButton(
                      tooltip: 'Shuffle artist',
                      icon: const Icon(Icons.shuffle,
                          color: AppColors.accentGlow),
                      onPressed: () =>
                          _playArtistCatalog(artist, shuffle: true),
                    ),
                    Icon(
                      isExpanded
                          ? Icons.keyboard_arrow_up
                          : Icons.keyboard_arrow_down,
                      color: Colors.white24,
                    ),
                  ],
                ),
              ),
            ),

            // Expanded songs
            if (isExpanded)
              ...songs.map((song) {
                final active = _source == _PlaySource.phone && _isCurrentSong(song);
                return Container(
                  decoration: const BoxDecoration(
                    color: AppColors.accentMuted,
                    border: Border(
                      bottom: BorderSide(color: AppColors.border, width: 0.5),
                    ),
                  ),
                  child: SongTile(
                    song: song,
                    active: active,
                    onTap: () {
                      if (_source == _PlaySource.pc && !_offlineFallback) {
                        _sendControl('play_song', songId: song.id);
                      } else {
                        _playArtistSong(song, artist: artist);
                      }
                    },
                    cacheState: _cacheStateFor(song.id),
                    downloadProgress: _downloadProgress[song.id],
                    onCacheTap: _api != null || _cache.isCached(song.id)
                        ? () => _onCacheIconTap(song)
                        : null,
                  ),
                );
              }),
          ],
        );
      },
    );
  }

  Widget _buildDownloadsTab() {
    final songs = _cache.downloadedSongs;
    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          decoration: const BoxDecoration(
            border: Border(bottom: BorderSide(color: AppColors.border)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '${songs.length} song${songs.length == 1 ? '' : 's'} · '
                '${formatBytes(_cache.totalBytes)}',
                style: const TextStyle(color: Colors.white70),
              ),
              if (songs.isNotEmpty)
                TextButton(
                  onPressed: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('Clear all downloads?'),
                        content: const Text(
                          'Removes cached audio from this device. '
                          'Your PC library is unchanged.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: const Text('Cancel'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: const Text(
                              'Clear',
                              style: TextStyle(color: Colors.redAccent),
                            ),
                          ),
                        ],
                      ),
                    );
                    if (ok == true) await _cache.clearAll();
                  },
                  child: const Text(
                    'Clear all',
                    style: TextStyle(color: Colors.redAccent),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: songs.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(32),
                    child: Text(
                      'Nothing downloaded yet.\nUse the download icon on a song '
                      'or pin an artist for Wi‑Fi auto-cache.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white38),
                    ),
                  ),
                )
              : ListView.builder(
                  itemCount: songs.length,
                  itemBuilder: (context, index) {
                    final song = songs[index];
                    return SongTile(
                      song: song,
                      active: _source == _PlaySource.phone && _isCurrentSong(song),
                      onTap: () {
                        if (_source == _PlaySource.pc && !_offlineFallback) {
                          _sendControl('play_song', songId: song.id);
                        } else {
                          _playQueue(List<Song>.from(songs), startIndex: index);
                        }
                      },
                      cacheState: SongCacheState.cached,
                      onCacheTap: () => _cache.remove(song.id),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

class _StatusBanner extends StatelessWidget {
  final String message;
  final Color color;

  const _StatusBanner({required this.message, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: color.withValues(alpha: 0.15),
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12, color: color),
      ),
    );
  }
}
