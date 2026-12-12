import 'dart:async';

import 'package:flutter/material.dart';
import 'package:app_links/app_links.dart';
import 'screens/live_server_screen.dart';
import 'services/live_server_client.dart';
import 'package:flutter/services.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'services/audio_background.dart';
import 'screens/home_shell.dart';
import 'services/local_notification_service.dart';
import 'services/reminder_service.dart';
import 'services/alarm_service.dart';
import 'services/schedule_bootstrap.dart';
import 'services/ai_push_service.dart';
import 'theme/app_theme.dart';
import 'theme/appearance.dart';

/// App-wide navigator handle. Not used directly for the notification
/// deep-link (switching tabs happens through [homeShellKey] instead,
/// since HomeShell's tabs are a PageView, not routes) but kept available
/// for any future case — pushing a screen from a background callback,
/// deep links from outside the app, etc. — that needs a BuildContext
/// with no widget nearby to source one from.
final navigatorKey = GlobalKey<NavigatorState>();
final _mobileLinks = AppLinks();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Instantiate before startup awaits so cold-start links are retained.
  final links = _mobileLinks;

  // Firebase client files are project-specific and are intentionally not
  // included in source control. Until they are added under firebase/, the
  // app still starts normally; FCM-backed features simply remain off.
  try {
    await Firebase.initializeApp();
    FirebaseMessaging.onBackgroundMessage(aiFirebaseBackgroundHandler);
  } catch (e) {
    debugPrint('Firebase is not configured yet: $e');
  }
  // Initialized here (rather than left to lazily init on first use, as
  // before) so a cold start launched by tapping a notification is caught
  // reliably — that check happens inside init() and needs to run before
  // HomeShell claims it, regardless of which tab the user lands on first.
  // NOTE: this only does plugin registration + the cold-start launch
  // check now, not the runtime permission dialog — see
  // LocalNotificationService.requestPermission() for why that's
  // deliberately deferred to after the first frame.
  await LocalNotificationService.instance.init();
  runApp(MultiToolRemoteApp(links: links));
  // Both of these used to run pre-runApp and could hang cold start on
  // real devices (confirmed on a Galaxy A16 — logo screen never
  // cleared, while iOS was unaffected since it has no equivalent
  // restriction):
  //
  // - JustAudioBackground.init() with androidNotificationOngoing:true
  //   spins up a foreground media session. Android 12+ (and Samsung's
  //   One UI especially) can block/stall starting a foreground service
  //   while the app has no visible Activity yet, which is exactly the
  //   state pre-runApp() — so the init future could just never resolve.
  // - The Android 13+ notification permission prompt needs a resumed
  //   Activity to display and return a result; requesting it pre-runApp
  //   raced the native launch screen and could hang the same way.
  //
  // addPostFrameCallback guarantees the first frame is already on
  // screen (engine attached, Activity resumed) before either fires, so
  // cold start is never blocked on them. Wires the MediaItem tags set
  // on each track in LibraryScreen into the OS-level now-playing
  // session once it does run — this is what makes playback show up on
  // the lock screen / Control Center / notification, and what keeps it
  // registered as background audio so iOS doesn't suspend it when the
  // app isn't in the foreground.
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      await ensureAudioBackground();
    } catch (e, st) {
      debugPrint('Audio background init failed: $e\n$st');
    }
    LocalNotificationService.instance.requestPermission();
    await ReminderService.instance.init();
    await AlarmService.instance.init();
    LocalNotificationService.instance.onAlarmTapped =
        (id) => AlarmService.instance.ringFromNotification(id);
    AiPushService.instance.start();
  });
}

class MultiToolRemoteApp extends StatefulWidget {
  const MultiToolRemoteApp({super.key, this.links});
  final AppLinks? links;

  @override
  State<MultiToolRemoteApp> createState() => _MultiToolRemoteAppState();
}

class _MultiToolRemoteAppState extends State<MultiToolRemoteApp>
    with WidgetsBindingObserver {
  StreamSubscription<Uri>? _linkSubscription;
  bool _pairRouteOpen = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppearanceController.instance.addListener(_appearanceChanged);
    unawaited(AppearanceController.instance.load());
    _linkSubscription = widget.links?.uriLinkStream.listen((uri) {
      if (uri.scheme != 'zmtremote' || uri.host != 'pair') return;
      try {
        final invite = LiveServerClient.parsePairingQr(uri.toString());
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final nav = navigatorKey.currentState;
          if (!mounted || nav == null || _pairRouteOpen) return;
          _pairRouteOpen = true;
          unawaited(nav.push<void>(MaterialPageRoute(
            builder: (_) => LiveServerScreen(initialInvite: invite),
          )).whenComplete(() { _pairRouteOpen = false; }));
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      } on FormatException {
        // Invalid external links never trigger a connection or expose secrets.
      }
    }, onError: (Object _) {});
  }

  void _appearanceChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    unawaited(_linkSubscription?.cancel());
    AppearanceController.instance.removeListener(_appearanceChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ScheduleBootstrap.rescheduleAll());
    }
  }

  @override
  Widget build(BuildContext context) {
    final appearance = AppearanceController.instance.value;
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: "Zs Multi Tool Remote",
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark(appearance),
      themeAnimationDuration: appearance.animations ? const Duration(milliseconds: 180) : Duration.zero,
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        physics: const BouncingScrollPhysics(),
      ),
      builder: (context, child) {
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: Brightness.light,
            systemNavigationBarColor: appearance.surface,
            systemNavigationBarIconBrightness: Brightness.light,
          ),
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: MediaQuery.of(context).disableAnimations || !appearance.animations),
            child: child ?? const SizedBox.shrink(),
          ),
        );
      },
      home: HomeShell(key: homeShellKey),
    );
  }
}
