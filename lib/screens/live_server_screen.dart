import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/live_server_client.dart';
import 'live_music_screen.dart';
import 'live_exchange_screen.dart';
import 'live_hardware_screen.dart';
import 'live_ai_screen.dart';
import 'live_gaming_screen.dart';
import 'live_game_servers_screen.dart';

class LiveServerScreen extends StatefulWidget {
  const LiveServerScreen({super.key, this.initialInvite});
  final Map<String, String>? initialInvite;
  @override
  State<LiveServerScreen> createState() => _LiveServerScreenState();
}

class _LiveServerScreenState extends State<LiveServerScreen> with WidgetsBindingObserver {
  final _url = TextEditingController();
  final _code = TextEditingController();
  LiveServerClient? _client;
  Map<String, dynamic>? _state;
  Map<String,dynamic> _caps = {};
  bool _childOpen = false;
  int _failures = 0;
  int? _latency;
  Timer? _timer;
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(migrateWithBackup: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );
  static const _pairKey = 'zmt_live_pair_v1';
  bool _paired = false;
  bool _ready = false;
  bool _busy = false;
  bool _foreground = true;
  bool _showCode = false;
  String? _error;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadAddress());
  }

  Future<void> _loadAddress() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted && _url.text.isEmpty) {
        _url.text = prefs.getString('live_server_url_v1') ?? '';
      }
    } catch (_) { /* Address persistence is optional. */ }
    try {
      final raw = await _storage.read(key: _pairKey);
      if (!mounted) return;
      if (raw != null) {
        final saved = jsonDecode(raw) as Map<String, dynamic>;
        final client = LiveServerClient.restore(saved);
        _url.text = client.address.toString();
        setState(() { _client = client; _paired = true; });
        _schedule(Duration.zero);
      }
    } catch (_) {
      if (mounted) setState(() { _paired = true; _error = 'Saved pairing could not be read. Forget pairing and pair again.'; });
    } finally {
      if (mounted) {
        setState(() {
          _ready = true;
          final invite = widget.initialInvite;
          if (invite != null) {
            if (_paired) {
              _error = 'This phone is already paired. To switch PCs, forget the current pairing and scan again.';
            } else {
              _url.text = invite['url']!;
              _code.text = invite['code']!;
              _showCode = false;
            }
          }
        });
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) {
      _timer?.cancel();
    } else if (_client != null) {
      _schedule(Duration.zero);
    }
  }

  void _schedule([Duration delay = const Duration(seconds: 3)]) {
    _timer?.cancel();
    if (mounted && _foreground && !_childOpen && _client != null) {
      _timer = Timer(delay, () => unawaited(_refresh()));
    }
  }

  String _message(Object e) {
    if (e is FormatException) return e.message;
    if (e is LiveServerException) return e.message;
    if (e is HandshakeException) return 'HTTPS certificate verification failed. Check the trusted IP-SAN certificate. No HTTP fallback.';
    if (e is TimeoutException) return 'Connection timed out. Check Tailscale, PC listener and Windows firewall.';
    return 'Cannot reach ZMT. Check Tailscale on both devices, the server URL, and Windows firewall permissions.';
  }

  Future<void> _scanPairingQr() async {
    if (_busy || _paired || _client != null) return;
    FocusScope.of(context).unfocus();
    setState(() { _busy = true; _error = null; });
    try {
      var returned = false;
      final raw = await Navigator.of(context).push<String>(MaterialPageRoute(
        builder: (scannerContext) => Scaffold(
          appBar: AppBar(title: const Text('Scan ZMT pairing QR')),
          body: Column(children: [
            const Padding(padding: EdgeInsets.all(16), child: Text(
              'Scan the one-time QR shown in desktop Mobile Link. Not the Remote Hub browser invitation.')),
            Expanded(child: MobileScanner(onDetect: (capture) {
              if (returned || !scannerContext.mounted ||
                  ModalRoute.of(scannerContext)?.isCurrent != true) return;
              for (final barcode in capture.barcodes) {
                final value = barcode.rawValue;
                if (barcode.format != BarcodeFormat.qrCode || value == null) continue;
                returned = true;
                Navigator.of(scannerContext).pop(value);
                return;
              }
            })),
            const Padding(padding: EdgeInsets.all(16), child: Text(
              'If camera access is denied, allow it in Settings or return and paste the URL and code manually.')),
          ]),
        ),
      ));
      if (!mounted || raw == null) return;
      final invite = LiveServerClient.parsePairingQr(raw);
      setState(() {
        _url.text = invite['url']!;
        _code.text = invite['code']!;
        _showCode = false;
      });
      // Explicitly confirm the destination before redeeming the single-use code.
    } catch (e) {
      if (mounted) setState(() => _error = _message(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connect({bool pair = false}) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final epoch = ++_epoch;
    setState(() { _busy = true; _error = null; _state = null; });
    try {
      var client = await LiveServerClient.fromAddress(_url.text, _code.text);
      if (!mounted || epoch != _epoch) return;
      if (pair) {
        final result = await client.pair();
        client = client.withToken(result['token'] as String);
        if (!mounted || epoch != _epoch) return;
        await _storage.write(key: _pairKey, value: jsonEncode({
          'url': client.address.toString(), 'pin': client.base.toString(), 'token': result['token'],
        }));
        if (!mounted || epoch != _epoch) return;
        setState(() { _paired = true; _client = client; });
      }
      final watch = Stopwatch()..start();
      final data = await client.connect();
      final caps = await client.capabilities();
      if (!mounted || epoch != _epoch) return;
      setState(() { _client = client; _state = data; _caps = caps; _failures = 0; _latency = watch.elapsedMilliseconds; _code.clear(); _showCode = false; });
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('live_server_url_v1', client.address.toString());
      } catch (_) { /* Never persist the session code. */ }
    } catch (e) {
      if (mounted && epoch == _epoch) setState(() => _error = _message(e));
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _busy = false);
        _schedule();
      }
    }
  }

  Future<void> _refresh() async {
    final client = _client;
    if (client == null || !_foreground || _childOpen) return;
    if (_busy) { _schedule(); return; }
    final epoch = _epoch;
    _busy = true;
    try {
      final watch = Stopwatch()..start();
      final data = await client.state();
      final caps = await client.capabilities();
      if (mounted && epoch == _epoch) {
        setState(() { _state = data; _caps = caps; _error = null; _failures = 0; _latency = watch.elapsedMilliseconds; });
      }
    } catch (e) {
      if (mounted && epoch == _epoch) {
        setState(() {
          _state = null; _caps = {}; _latency = null; _failures = (_failures + 1).clamp(0, 4).toInt();
          _error = _message(e);
          if (e is LiveServerException && e.message.startsWith('Access code')) {
            _client = null;
            // Keep the saved credential until the user explicitly forgets it.
          }
        });
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _busy = false);
        _schedule(_error == null ? const Duration(seconds: 3) : Duration(seconds: _error!.contains('throttled') ? 60 : 4 * (1 << _failures)));
      }
    }
  }

  Future<void> _forgetPairing() async {
    if (_busy) return;
    _disconnect();
    setState(() => _busy = true);
    try {
      await _storage.delete(key: _pairKey);
      if (mounted) setState(() { _paired = false; _error = 'Local pairing forgotten. Revoke the device on PC too.'; });
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not erase saved pairing.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reconnect() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final raw = await _storage.read(key: _pairKey);
      if (!mounted) return;
      if (raw == null) throw const FormatException('No saved pairing. Pair again.');
      final saved = jsonDecode(raw) as Map<String, dynamic>;
      final client = LiveServerClient.restore(saved);
      setState(() { _client = client; _url.text = client.address.toString(); _error = null; });
    } catch (e) {
      if (mounted) setState(() => _error = _message(e));
    } finally {
      if (mounted) { setState(() => _busy = false); _schedule(Duration.zero); }
    }
  }

  void _disconnect() {
    ++_epoch;
    _timer?.cancel();
    setState(() {
      _client = null; _state = null; _caps = {}; _latency = null; _failures = 0; _error = null; _busy = false;
      _code.clear(); _showCode = false;
    });
  }

  @override
  void dispose() {
    ++_epoch;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _url.dispose();
    _code.dispose();
    _client = null;
    super.dispose();
  }

  String _time(Object? value) {
    final s = value is num && value.isFinite && value >= 0 ? value.toInt() : 0;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  bool _has(String key) => _caps[key] == true;

  Future<void> _open(Widget page) async {
    if (_childOpen || !mounted) return;
    _childOpen = true; _timer?.cancel();
    try { await Navigator.of(context).push(MaterialPageRoute(builder: (_) => page)); }
    finally { _childOpen = false; if (mounted) _schedule(Duration.zero); }
  }

  Future<void> _copyDiagnostics() async {
    final text = 'Live Server protocol 1\n'
      'Desktop version: ${_state?['version'] ?? 'Unavailable'}\n'
      'Transport: ${_client?.base.scheme ?? 'Not connected'}\n'
      'Status: ${_state != null ? 'Connected' : 'Disconnected'}\n'
      'Last refresh: ${_latency == null ? 'Unavailable' : '$_latency ms'}\n'
      'Paired: $_paired\n'
      'Error: ${_error ?? 'None'}';
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Redacted diagnostics copied.')));
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) return Scaffold(appBar: AppBar(title: const Text('ZMT Mobile Link')), body: const Center(child: CircularProgressIndicator()));
    final data = _state;
    final modules = (data?['modules'] as List? ?? const []).whereType<Map>();
    final media = data?['media'] as Map?;
    final connected = _client != null;
    return Scaffold(
      appBar: AppBar(title: const Text('ZMT Mobile Link'), actions: [IconButton(tooltip: 'Copy connection diagnostics', onPressed: _copyDiagnostics, icon: const Icon(Icons.info_outline))]),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(data != null ? 'Connected' : connected ? 'Reconnecting' : 'Private connection',
                style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 8),
            const Text('Connect both devices to Tailscale. On PC open ZMT → Integrations → Mobile Link, select its Tailscale adapter, start the server and copy its URL. Create a pairing QR under Paired devices. Scan it below or paste the URL and one-time code manually.'),
            const SizedBox(height: 16),
            if (!connected && !_paired) ...[
              OutlinedButton.icon(onPressed: _busy ? null : _scanPairingQr,
                icon: const Icon(Icons.qr_code_scanner), label: const Text('Scan pairing QR')),
              const SizedBox(height: 12),
              TextField(controller: _url, enabled: !_busy,
                keyboardType: TextInputType.url, autocorrect: false,
                decoration: const InputDecoration(labelText: 'Live Server URL', hintText: 'http://device.tailnet.ts.net:8790', border: OutlineInputBorder())),
              const SizedBox(height: 12),
              TextField(controller: _code, enabled: !_busy, obscureText: !_showCode,
                autocorrect: false, enableSuggestions: false,
                decoration: InputDecoration(labelText: 'Pairing or session code', border: const OutlineInputBorder(),
                  suffixIcon: IconButton(tooltip: _showCode ? 'Hide code' : 'Show code',
                    icon: Icon(_showCode ? Icons.visibility_off : Icons.visibility),
                    onPressed: () => setState(() => _showCode = !_showCode)))),
              const SizedBox(height: 12),
              FilledButton.icon(onPressed: _busy ? null : () => _connect(pair: true),
                icon: const Icon(Icons.link), label: Text(_busy ? 'Connecting…' : 'Pair this phone')),
              TextButton(onPressed: _busy ? null : () => _connect(), child: const Text('Connect for this session only')),
            ] else if (connected) ...[
              Text(_client!.address.toString()),
              Text('Transport: ${_client!.base.scheme.toUpperCase()} · ${_latency == null ? 'Waiting for response' : '$_latency ms refresh'}'),
              const SizedBox(height: 8),
              OutlinedButton.icon(onPressed: _disconnect, icon: const Icon(Icons.link_off), label: const Text('Disconnect')),
            ],
            if (_paired) ...[
              const SizedBox(height: 8),
              const Text('Saved pairing · reconnects after PC restart'),
              if (!connected) FilledButton(onPressed: _busy ? null : _reconnect, child: const Text('Reconnect saved device')),
              TextButton(onPressed: _busy ? null : _forgetPairing, child: const Text('Forget pairing on phone')),
            ],
            if (_error != null) ...[const SizedBox(height: 12), Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error))],
          ],
        ))),
        if (data != null) ...[
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () async {
              final client = _client;
              if (client == null) return;
              _childOpen = true; _timer?.cancel();
              try { await LiveMusicScreen.open(context, client: client); }
              finally { _childOpen = false; if (mounted) _schedule(Duration.zero); }
            },
            icon: const Icon(Icons.library_music_outlined),
            label: const Text('Desktop music library & downloads'),
          ),
          if (_has('notes_read') || _has('notes_edit')) OutlinedButton.icon(
            onPressed: () async {
              final client = _client;
              if (client == null) return;
              await _open(LiveExchangeScreen(client: client, notes: true));
            }, icon: const Icon(Icons.note_alt_outlined), label: const Text('Open live notes')),
          if (_has('files_download') || _has('files_upload')) OutlinedButton.icon(
            onPressed: () async {
              final client = _client;
              if (client == null) return;
              await _open(LiveExchangeScreen(client: client, notes: false));
            }, icon: const Icon(Icons.swap_horiz), label: const Text('Open live Quick Send')),
          if (_has('hardware_read')) OutlinedButton.icon(
            onPressed: () async {
              final client = _client;
              if (client == null) return;
              await _open(LiveHardwareScreen(client: client));
            }, icon: const Icon(Icons.monitor_heart_outlined),
            label: const Text('Open live system monitor')),
          if (_has('ai_chat')) OutlinedButton.icon(
            onPressed: () async {
              final client = _client;
              if (client == null) return;
              await _open(LiveAiScreen(client: client));
            }, icon: const Icon(Icons.chat_bubble_outline), label: const Text('Open live AI chat')),
          if (_has('games_read') || _has('roms_read')) OutlinedButton.icon(
            onPressed: () async {
              final client = _client;
              if (client == null) return;
              await _open(LiveGamingScreen(client: client));
            }, icon: const Icon(Icons.sports_esports_outlined), label: const Text('Open live gaming')),
          if (_has('servers_read')) OutlinedButton.icon(
            onPressed: () async {
              final client = _client;
              if (client == null) return;
              await _open(LiveGameServersScreen(client: client));
            }, icon: const Icon(Icons.dns_outlined), label: const Text('Open live game servers')),
          if (!_caps.entries.any((entry) => const {'music_streaming','remote_actions','notes_read','notes_edit','files_download','files_upload','hardware_read','ai_chat','games_read','roms_read','servers_read'}.contains(entry.key) && entry.value == true))
            const Text('No remote tools enabled. Grant device permissions and enable sharing on the PC.'),
          Text('Desktop · v${data['version']}', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Card(child: ListTile(leading: const Icon(Icons.music_note),
            title: Text(media == null ? 'Music status not shared' : '${media['title'] ?? ''}'),
            subtitle: Text(media == null ? 'Enable music status on the PC Live Server page.' :
              '${media['detail'] ?? ''}\n${media['playing'] == true ? 'Playing' : 'Paused'} · ${_time(media['position'])} / ${_time(media['duration'])}'))),
          const SizedBox(height: 12),
          Text('Installed modules (${modules.length})', style: Theme.of(context).textTheme.titleLarge),
          for (final module in modules)
            Card(child: ListTile(
              leading: Icon(module['active'] == true ? Icons.radio_button_checked : Icons.extension_outlined),
              title: Text('${module['name'] ?? module['id'] ?? 'Module'}'),
              subtitle: Text('v${module['version'] ?? '?'}'),
              trailing: Text(module['active'] == true ? 'Active' : 'Installed'))),
          const SizedBox(height: 12),
          const Text('Protocol 1 · Music is available with a paired device and separate PC permissions. Notes and Quick Send require separate sharing permissions.'),
        ],
        const SizedBox(height: 12),
        const Text('Pairing credentials are saved in secure storage; session codes are not. Revoke devices on PC. Use only your private Tailscale network; never forward this port.'),
      ]),
    );
  }
}
