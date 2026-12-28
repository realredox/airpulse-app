import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:in_app_update/in_app_update.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:file_picker/file_picker.dart';

final FlutterLocalNotificationsPlugin _localNotifications =
    FlutterLocalNotificationsPlugin();

const AndroidNotificationChannel _channelSound = AndroidNotificationChannel(
  'airpulse_sound',
  'AirPulse 알림 (소리+진동)',
  description: 'MY JOB 편명 상태 변경 알림 (소리+진동)',
  importance: Importance.high,
  playSound: true,
  enableVibration: true,
);

const AndroidNotificationChannel _channelVibrate = AndroidNotificationChannel(
  'airpulse_vibrate',
  'AirPulse 알림 (진동만)',
  description: 'MY JOB 편명 상태 변경 알림 (진동만)',
  importance: Importance.high,
  playSound: false,
  enableVibration: true,
);

const AndroidNotificationChannel _channelSilent = AndroidNotificationChannel(
  'airpulse_silent',
  'AirPulse 알림 (무음)',
  description: 'MY JOB 편명 상태 변경 알림 (배너만 표시)',
  importance: Importance.defaultImportance,
  playSound: false,
  enableVibration: false,
);

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  if (!kIsWeb && Platform.isAndroid) {
    try {
      await Firebase.initializeApp();
    } catch (_) {}
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 비트맵/이미지 메모리 캐시 상한 최적화 (저사양 단말 메모리 과다 점유 방지)
  PaintingBinding.instance.imageCache.maximumSize = 100;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 << 20; // 32 MB

  if (!kIsWeb && Platform.isAndroid) {
    try {
      await Firebase.initializeApp();
      FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
    } catch (_) {}
  }

  runApp(const AirPulseApp());
}

class AirPulseApp extends StatelessWidget {
  const AirPulseApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AirPulse',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF00205B)),
        scaffoldBackgroundColor: const Color(0xFFF1F5F9),
      ),
      home: const MainHomeScreen(),
    );
  }
}

class _EffectiveDT {
  final String ymd;
  final String hhmm;
  final String dh;
  final String sortKey;
  const _EffectiveDT(this.ymd, this.hhmm, this.dh, this.sortKey);
}

enum _TaskStage { ready, active, waiting, closed, cancelled }

class _PinPoint {
  final int order;
  final String stand;
  final double xRatio;
  final double yRatio;
  final double rawX;
  final double rawY;
  final Color color;
  const _PinPoint(
    this.order,
    this.stand,
    this.xRatio,
    this.yRatio,
    this.rawX,
    this.rawY,
    this.color,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _PinPoint &&
          order == other.order &&
          stand == other.stand &&
          xRatio == other.xRatio &&
          yRatio == other.yRatio &&
          rawX == other.rawX &&
          rawY == other.rawY &&
          color == other.color;

  @override
  int get hashCode =>
      Object.hash(order, stand, xRatio, yRatio, rawX, rawY, color);
}

class MainHomeScreen extends StatefulWidget {
  const MainHomeScreen({super.key});

  @override
  State<MainHomeScreen> createState() => _MainHomeScreenState();
}

class _MainHomeScreenState extends State<MainHomeScreen>
    with WidgetsBindingObserver {
  static const String dbUrl =
      'https://storage.googleapis.com/airpulse-icn-data-2026/flight_db.json';
  static const String _appVersionName = '1.1.0';
  static const int _appBuildNumber = 12; // pubspec.yaml의 +12와 일치

  int _tabIndex = 0;
  bool _loading = true;
  String _updatedAt = '-';
  List<Map<String, dynamic>> _allRecords = [];

  // 전체 운항 필터
  String _ioFilter = '전체';
  String _termFilter = '전체';
  String _standFilter = '';
  String _searchKw = '';
  bool _includeCs = false;
  late DateTime _fromDate;
  late int _fromHour;
  late DateTime _toDate;
  late int _toHour;

  // MY JOB & 타임라인 & 주기장 & 설정 상태
  String _jobTermFilter = '전체';
  String _timelineStageFilter = '전체'; // 전체, 지금작업, 대기, 마감
  String _selectedApronStand = '';
  List<String> _todoKeys = [];
  List<String> _doneKeys = [];
  String _fixedAirlines = '';
  bool _useFixedAirlines = true;
  Timer? _timer;
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _fixedAlCtrl = TextEditingController();

  // Google Play 인앱 업데이트 상태
  int? _remoteMinBuild;
  bool _updateCheckStarted = false;
  bool _forcedByRemoteTriggered = false;
  bool _flexibleDownloaded = false;
  bool _updateInProgress = false;
  StreamSubscription<InstallStatus>? _installStatusSub;

  // MY JOB 상태 알림 설정 (기본값 OFF, 방식 3: 세분화 Topic + OS 직통 푸시)
  bool _alarmEnabled = false;
  String _alarmMode = 's'; // s: 소리+진동, v: 진동만, m: 무음
  Set<String> _alarmInEvents = {'ldg', 'arr', 'gate', 'abn'};
  Set<String> _alarmOutEvents = {'prep', 'brd', 'gate', 'abn'};
  Set<String> _subscribedTopics = {};
  bool _fcmSyncInProgress = false;
  bool _fcmSyncQueued = false;
  bool _localNotifReady = false;
  StreamSubscription<RemoteMessage>? _fcmForegroundSub;
  StreamSubscription<RemoteMessage>? _fcmOpenedSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _setDefault6Hours();
    _initNotifications();
    _loadPrefs();
    _fetchData();
    _timer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _fetchData(silent: true),
    );
    _initInAppUpdateListener();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkForInAppUpdate();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _installStatusSub?.cancel();
    _fcmForegroundSub?.cancel();
    _fcmOpenedSub?.cancel();
    _timer?.cancel();
    _searchCtrl.dispose();
    _fixedAlCtrl.dispose();
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resumePendingUpdateIfNeeded();
    } else if (state == AppLifecycleState.paused) {
      PaintingBinding.instance.imageCache.clearLiveImages();
    }
  }

  // ===== 알림 채널 · FCM 리스너 · Topic 동기화 =====
  Future<void> _initNotifications() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      const initSettings = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      );
      await _localNotifications.initialize(
        settings: initSettings,
        onDidReceiveNotificationResponse: (_) {
          if (mounted) setState(() => _tabIndex = 1);
        },
      );

      final androidPlugin = _localNotifications
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(_channelSound);
      await androidPlugin?.createNotificationChannel(_channelVibrate);
      await androidPlugin?.createNotificationChannel(_channelSilent);

      final launchDetails =
          await _localNotifications.getNotificationAppLaunchDetails();
      if (launchDetails?.didNotificationLaunchApp == true && mounted) {
        setState(() => _tabIndex = 1);
      }

      _localNotifReady = true;

      _fcmForegroundSub = FirebaseMessaging.onMessage.listen((message) {
        _showForegroundNotification(message);
      });

      _fcmOpenedSub = FirebaseMessaging.onMessageOpenedApp.listen((_) {
        if (mounted) setState(() => _tabIndex = 1);
      });

      final initialMsg = await FirebaseMessaging.instance.getInitialMessage();
      if (initialMsg != null && mounted) {
        setState(() => _tabIndex = 1);
      }
    } catch (_) {}
  }

  Future<bool> _ensureNotificationPermission() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final androidPlugin = _localNotifications
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      final granted = await androidPlugin?.requestNotificationsPermission();
      if (granted != null) return granted;
      final settings = await FirebaseMessaging.instance.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
      return settings.authorizationStatus == AuthorizationStatus.authorized ||
          settings.authorizationStatus == AuthorizationStatus.provisional;
    } catch (_) {
      return false;
    }
  }

  Future<void> _showForegroundNotification(RemoteMessage message) async {
    if (!_localNotifReady || !_alarmEnabled) return;
    final title =
        message.notification?.title ?? message.data['title']?.toString() ?? '';
    final body =
        message.notification?.body ?? message.data['body']?.toString() ?? '';
    if (title.isEmpty && body.isEmpty) return;

    final channel = switch (_alarmMode) {
      'v' => _channelVibrate,
      'm' => _channelSilent,
      _ => _channelSound,
    };

    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        channel.id,
        channel.name,
        channelDescription: channel.description,
        importance: channel.importance,
        priority: _alarmMode == 'm' ? Priority.defaultPriority : Priority.high,
        playSound: channel.playSound,
        enableVibration: channel.enableVibration,
        icon: '@mipmap/ic_launcher',
      ),
    );

    final notifId = DateTime.now().millisecondsSinceEpoch & 0x7fffffff;
    await _localNotifications.show(
      id: notifId,
      title: title,
      body: body,
      notificationDetails: details,
      payload: 'my_job',
    );
  }

  Set<String> _computeDesiredTopics() {
    if (!_alarmEnabled) return <String>{};
    final idx = _buildKeyIndexes();
    final now = DateTime.now();
    final minAllowedDt = DateTime(now.year, now.month, now.day)
        .subtract(const Duration(days: 1));
    final minYmd =
        '${minAllowedDt.year}${minAllowedDt.month.toString().padLeft(2, '0')}${minAllowedDt.day.toString().padLeft(2, '0')}';

    final desired = <String>{};
    for (final k in _todoKeys) {
      final r = _findRecordForKey(k, idx);
      String ymd = '';
      String gubun = '';
      String rawFlt = '';

      if (r != null) {
        ymd = (r['일자코드'] ?? '').toString().trim();
        gubun = _rowGubun(r);
        rawFlt = (r['편명'] ?? '').toString().trim();
      } else {
        final parts = k.split(':');
        if (parts.length == 3 && parts[0].length == 8) {
          ymd = parts[0];
          gubun = parts[1].toUpperCase();
          rawFlt = parts[2];
        }
      }

      if (ymd.length != 8 || ymd.compareTo(minYmd) < 0) continue;
      if (gubun != 'INBOUND' && gubun != 'OUTBOUND') continue;

      final normFlt =
          _normalizeFlt(rawFlt).replaceAll(RegExp(r'[^A-Z0-9]'), '');
      if (normFlt.isEmpty) continue;

      final ioShort = gubun == 'INBOUND' ? 'IN' : 'OUT';
      final events = gubun == 'INBOUND' ? _alarmInEvents : _alarmOutEvents;
      for (final ev in events) {
        desired.add('ap_${ymd}_${ioShort}_${normFlt}_${ev}_$_alarmMode');
      }
    }
    return desired;
  }

  Future<void> _syncFcmTopics() async {
    if (kIsWeb || !Platform.isAndroid) return;
    if (_fcmSyncInProgress) {
      _fcmSyncQueued = true;
      return;
    }
    _fcmSyncInProgress = true;

    try {
      do {
        _fcmSyncQueued = false;
        final desired = _computeDesiredTopics();
        final toUnsub = _subscribedTopics.difference(desired).toList();
        final toSub = desired.difference(_subscribedTopics).toList();

        for (final topic in toUnsub) {
          try {
            await FirebaseMessaging.instance.unsubscribeFromTopic(topic);
            _subscribedTopics.remove(topic);
          } catch (_) {}
        }

        for (final topic in toSub) {
          try {
            await FirebaseMessaging.instance.subscribeToTopic(topic);
            _subscribedTopics.add(topic);
          } catch (_) {}
        }

        final p = await SharedPreferences.getInstance();
        await p.setStringList(
          'subscribed_fcm_topics',
          _subscribedTopics.toList(),
        );
      } while (_fcmSyncQueued);
    } catch (_) {
    } finally {
      _fcmSyncInProgress = false;
    }
  }

  // ===== Google Play 공식 인앱 업데이트 (Flexible / Immediate) =====
  void _initInAppUpdateListener() {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      _installStatusSub = InAppUpdate.installUpdateListener.listen(
        (status) {
          if (status == InstallStatus.downloaded) {
            if (mounted) {
              setState(() {
                _flexibleDownloaded = true;
                _updateInProgress = false;
              });
              _showCompleteFlexibleUpdateSnack();
            }
          } else if (status == InstallStatus.installed ||
              status == InstallStatus.canceled ||
              status == InstallStatus.failed) {
            _updateInProgress = false;
          }
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  Future<void> _resumePendingUpdateIfNeeded() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final info = await InAppUpdate.checkForUpdate();
      if (info.installStatus == InstallStatus.downloaded) {
        if (mounted) {
          setState(() => _flexibleDownloaded = true);
          _showCompleteFlexibleUpdateSnack();
        }
      } else if (info.updateAvailability ==
          UpdateAvailability.developerTriggeredUpdateInProgress) {
        _updateInProgress = true;
        await InAppUpdate.performImmediateUpdate();
        _updateInProgress = false;
      }
    } catch (_) {}
  }

  Future<void> _checkForInAppUpdate({bool manual = false}) async {
    if (kIsWeb || !Platform.isAndroid) {
      if (manual && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Google Play 인앱 업데이트는 Android 기기에서만 지원됩니다.'),
          ),
        );
      }
      return;
    }
    if (!manual && _updateCheckStarted) return;
    if (_updateInProgress) return;
    _updateCheckStarted = true;

    try {
      final info = await InAppUpdate.checkForUpdate();

      if (info.installStatus == InstallStatus.downloaded) {
        if (mounted) {
          setState(() => _flexibleDownloaded = true);
          _showCompleteFlexibleUpdateSnack();
        }
        return;
      }

      if (info.updateAvailability ==
          UpdateAvailability.developerTriggeredUpdateInProgress) {
        _updateInProgress = true;
        await InAppUpdate.performImmediateUpdate();
        _updateInProgress = false;
        return;
      }

      if (info.updateAvailability != UpdateAvailability.updateAvailable) {
        if (manual && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('현재 최신 버전($_appVersionName)을 사용 중입니다.'),
            ),
          );
        }
        return;
      }

      final forceByRemote =
          _remoteMinBuild != null && _appBuildNumber < _remoteMinBuild!;
      final highPriority = info.updatePriority >= 4;
      final staleTooLong = (info.clientVersionStalenessDays ?? 0) >= 7;
      final shouldImmediate =
          info.immediateUpdateAllowed &&
          (highPriority || forceByRemote || staleTooLong);

      if (shouldImmediate) {
        _updateInProgress = true;
        final res = await InAppUpdate.performImmediateUpdate();
        _updateInProgress = false;
        if (res == AppUpdateResult.userDeniedUpdate &&
            forceByRemote &&
            mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('원활한 현장 데이터 연동을 위해 최신 버전 업데이트가 필요합니다.'),
            ),
          );
        }
        return;
      }

      if (info.flexibleUpdateAllowed) {
        if (!mounted) return;
        final startNow = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('새 버전 업데이트 안내'),
            content: const Text(
              'Google Play 스토어에 AirPulse 새 버전이 있습니다.\n'
              '앱을 사용하면서 바로 백그라운드 업데이트를 진행할까요?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('나중에'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx, true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF00205B),
                  foregroundColor: Colors.white,
                ),
                child: const Text('업데이트'),
              ),
            ],
          ),
        );

        if (startNow == true) {
          _updateInProgress = true;
          final res = await InAppUpdate.startFlexibleUpdate();
          _updateInProgress = false;
          if (res == AppUpdateResult.success && mounted) {
            setState(() => _flexibleDownloaded = true);
            _showCompleteFlexibleUpdateSnack();
          }
        }
      } else if (info.immediateUpdateAllowed) {
        _updateInProgress = true;
        await InAppUpdate.performImmediateUpdate();
        _updateInProgress = false;
      }
    } catch (_) {
      _updateInProgress = false;
      if (manual && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Google Play 스토어에서 설치된 앱에서만 업데이트 확인이 가능합니다.'),
          ),
        );
      }
    }
  }

  void _showCompleteFlexibleUpdateSnack() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 15),
        content: const Text('새 버전 다운로드가 완료되었습니다. 재시작하여 적용할까요?'),
        action: SnackBarAction(
          label: '재시작',
          textColor: Colors.amberAccent,
          onPressed: () async {
            try {
              await InAppUpdate.completeFlexibleUpdate();
            } catch (_) {}
          },
        ),
      ),
    );
  }

  // 비트맵/이미지 다운샘플링 공통 헬퍼
  static ImageProvider downsampledAssetImage(
    String assetPath,
    BuildContext context, {
    required double logicalWidth,
    double? logicalHeight,
  }) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cacheW = math.max(1, (logicalWidth * dpr).round());
    final cacheH = logicalHeight == null
        ? null
        : math.max(1, (logicalHeight * dpr).round());
    return ResizeImage(
      AssetImage(assetPath),
      width: cacheW,
      height: cacheH,
      policy: ResizeImagePolicy.fit,
    );
  }

  void _setDefault6Hours() {
    final now = DateTime.now();
    _fromDate = DateTime(now.year, now.month, now.day);
    _fromHour = 0; // 오늘 00시부터
    _toDate = DateTime(now.year, now.month, now.day);
    _toHour = 23; // 오늘 23시까지
  }

    // 안드로이드 하단 '<' 버튼 눌렀을 때 띄울 팝업
  Future<bool> _showExitConfirmDialog() async {
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false, // 팝업 바깥 터치로 안 꺼지게 방지
          builder: (BuildContext dialogContext) {
            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              title: const Row(
                children: [
                  Icon(Icons.exit_to_app, color: Color(0xFF002B49)), // AirPulse 테마 색상
                  SizedBox(width: 8),
                  Text(
                    '앱 종료',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                  ),
                ],
              ),
              content: const Text(
                'AirPulse 앱을 종료하시겠습니까?',
                style: TextStyle(fontSize: 15),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false), // '아니오' -> 앱 유지
                  child: const Text(
                    '취소',
                    style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold),
                  ),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF002B49),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  onPressed: () => Navigator.of(dialogContext).pop(true), // '예' -> 종료 진행
                  child: const Text('종료'),
                ),
              ],
            );
          },
        ) ??
        false;
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    setState(() {
      _todoKeys = p.getStringList('todo_keys') ?? [];
      _doneKeys = p.getStringList('done_keys') ?? [];
      _fixedAirlines = p.getString('fixed_airlines') ?? '';
      _useFixedAirlines = p.getBool('use_fixed_airlines') ?? true;
      _includeCs = p.getBool('include_cs') ?? false;
      _fixedAlCtrl.text = _fixedAirlines;

      _alarmEnabled = p.getBool('alarm_enabled') ?? false;
      _alarmMode = p.getString('alarm_mode') ?? 's';
      final savedIn = p.getStringList('alarm_in_events');
      if (savedIn != null) _alarmInEvents = savedIn.toSet();
      final savedOut = p.getStringList('alarm_out_events');
      if (savedOut != null) _alarmOutEvents = savedOut.toSet();
      _subscribedTopics =
          (p.getStringList('subscribed_fcm_topics') ?? []).toSet();
    });
    _syncFcmTopics();
  }

  Future<void> _savePrefs({bool syncTopics = true}) async {
    final p = await SharedPreferences.getInstance();
    await p.setStringList('todo_keys', _todoKeys);
    await p.setStringList('done_keys', _doneKeys);
    await p.setString('fixed_airlines', _fixedAirlines);
    await p.setBool('use_fixed_airlines', _useFixedAirlines);
    await p.setBool('include_cs', _includeCs);

    await p.setBool('alarm_enabled', _alarmEnabled);
    await p.setString('alarm_mode', _alarmMode);
    await p.setStringList('alarm_in_events', _alarmInEvents.toList());
    await p.setStringList('alarm_out_events', _alarmOutEvents.toList());
    if (syncTopics) {
      _syncFcmTopics();
    }
  }

  String _fmtHHMM(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    return s.length >= 5 ? s.substring(0, 5) : (s.isEmpty ? '-' : s);
  }

  int _parseMins(String hhmm) {
    if (!hhmm.contains(':')) return -1;
    final parts = hhmm.split(':');
    if (parts.length < 2) return -1;
    final h = int.tryParse(parts[0]) ?? -1;
    final m = int.tryParse(parts[1]) ?? -1;
    return (h < 0 || m < 0) ? -1 : h * 60 + m;
  }

  DateTime? _toEffDateTimeObj(_EffectiveDT eff) {
    if (eff.ymd.length != 8) return null;
    final mins = _parseMins(eff.hhmm);
    if (mins < 0) return null;
    final y = int.tryParse(eff.ymd.substring(0, 4));
    final m = int.tryParse(eff.ymd.substring(4, 6));
    final d = int.tryParse(eff.ymd.substring(6, 8));
    if (y == null || m == null || d == null) return null;
    return DateTime(y, m, d, mins ~/ 60, mins % 60);
  }

  String _shiftYmd(String ymd, int days) {
    if (ymd.length != 8 || days == 0) return ymd;
    final y = int.tryParse(ymd.substring(0, 4)) ?? 2026;
    final m = int.tryParse(ymd.substring(4, 6)) ?? 1;
    final d = int.tryParse(ymd.substring(6, 8)) ?? 1;
    final dt = DateTime(y, m, d + days);
    return '${dt.year}${dt.month.toString().padLeft(2, '0')}${dt.day.toString().padLeft(2, '0')}';
  }

  // 실제 조업 기준 시각: ATD/A > ETD/A > STD/A (자정 넘김 보정 포함)
  _EffectiveDT _getEffectiveDateTime(Map<String, dynamic> r) {
    final baseYmd = (r['일자코드'] ?? '').toString().trim();
    final std = _fmtHHMM(r['STD/A']);
    final etd = _fmtHHMM(r['ETD/A']);
    final atd = _fmtHHMM(r['ATD/A']);

    final eff = atd != '-' ? atd : (etd != '-' ? etd : std);
    var effYmd = baseYmd;

    if (baseYmd.length == 8 && std != '-' && eff != '-') {
      final stdMins = _parseMins(std);
      final effMins = _parseMins(eff);
      if (stdMins >= 0 && effMins >= 0) {
        final diff = effMins - stdMins;
        if (diff < -360) {
          effYmd = _shiftYmd(baseYmd, 1);
        } else if (diff > 1080) {
          effYmd = _shiftYmd(baseYmd, -1);
        }
      }
    }

    final hh = eff != '-' && eff.length >= 2 ? eff.substring(0, 2) : '';
    final dh = (effYmd.length == 8 && hh.isNotEmpty) ? '$effYmd $hh' : '';
    final sortKey = '${effYmd.isEmpty ? '99999999' : effYmd} ${eff == '-' ? '99:99' : eff}';
    return _EffectiveDT(effYmd, eff, dh, sortKey);
  }

  String _fmtDayMon(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString();
    if (ymd.length == 8) {
      const mons = ['', 'JAN', 'FEB', 'MAR', 'APR', 'MAY', 'JUN', 'JUL', 'AUG', 'SEP', 'OCT', 'NOV', 'DEC'];
      final m = int.tryParse(ymd.substring(4, 6)) ?? 0;
      final d = ymd.substring(6, 8);
      if (m >= 1 && m <= 12) return '$d/${mons[m]}';
    }
    return (r['일자'] ?? '-').toString();
  }

  String _fmtDayMonFromKey(String k) {
    final prefix = k.split(':').first;
    if (prefix.length == 8) {
      const mons = ['', 'JAN', 'FEB', 'MAR', 'APR', 'MAY', 'JUN', 'JUL', 'AUG', 'SEP', 'OCT', 'NOV', 'DEC'];
      final m = int.tryParse(prefix.substring(4, 6)) ?? 0;
      final d = prefix.substring(6, 8);
      if (m >= 1 && m <= 12) return '$d/${mons[m]}';
    }
    return prefix;
  }

  String _extractDd(Map<String, dynamic>? r, String k) {
    if (r != null) {
      final ymd = (r['일자코드'] ?? '').toString().trim();
      if (ymd.length >= 8) return ymd.substring(6, 8);
    }
    final prefix = k.split(':').first;
    if (prefix.length == 8) return prefix.substring(6, 8);
    return prefix.padLeft(2, '0');
  }

  String _normalizeFlt(String f) {
    final s = f.trim().toUpperCase();
    final m = RegExp(r'^([A-Z0-9]{2})0+(\d+[A-Z]?)$').firstMatch(s);
    return m != null ? '${m.group(1)}${m.group(2)}' : s;
  }

  String _getStandZone(Map<String, dynamic> r) {
    final digits = (r['주기장'] ?? '').toString().replaceAll(RegExp(r'[^0-9]'), '');
    final n = int.tryParse(digits) ?? 0;
    if (n >= 600 && n < 700) return '화물';
    if ((n >= 300 && n < 600) || n >= 700) return '원격';
    if (n >= 200 && n < 300) return 'T2';
    if (n >= 100 && n < 200) return '탑승동';
    if (n >= 1 && n < 100) return 'T1';
    final tm = (r['터미널'] ?? '').toString();
    if (tm == '화물터미널') return '화물';
    if (tm == 'T2') return 'T2';
    if (tm == 'T1') return 'T1';
    return '미배정';
  }

  String _getSubWingLabel(Map<String, dynamic> r) {
    final zone = _getStandZone(r);
    final digits = (r['주기장'] ?? '').toString().replaceAll(RegExp(r'[^0-9]'), '');
    final n = int.tryParse(digits) ?? 0;
    if (n == 0) return zone;
    if (zone == 'T1') {
      if (n <= 11) return 'T1 동편';
      if (n <= 24) return 'T1 동편 핑거';
      if (n <= 29) return 'T1 중앙';
      if (n <= 40) return 'T1 서편 핑거';
      return 'T1 서편';
    }
    if (zone == '탑승동') {
      if (n <= 114) return '탑승동 동편';
      if (n <= 120) return '탑승동 중앙';
      return '탑승동 서편';
    }
    if (zone == 'T2') {
      if (n <= 247) return 'T2 서편';
      if (n <= 253) return 'T2 중앙';
      return 'T2 동편';
    }
    if (zone == '원격') {
      return n < 500 ? '원격 300' : '원격 500';
    }
    if (zone == '화물') {
      return n <= 636 ? '화물 1지구(동)' : '화물 2지구(서)';
    }
    return zone;
  }

  bool _matchKw(Map<String, dynamic> r, String kw) {
    if (kw.isEmpty) return true;
    final tokens = kw.split(RegExp(r'[\s,]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (tokens.isEmpty) return true;

    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    final dep = (r['출발지'] ?? '').toString().trim().toUpperCase();
    final arr = (r['도착지'] ?? '').toString().trim().toUpperCase();

    return tokens.any((tok) {
      if (RegExp(r'^[A-Z]{3}$').hasMatch(tok)) {
        return dep == tok || arr == tok;
      }
      if (RegExp(r'^\d+$').hasMatch(tok)) {
        final numPart = flt.length > 2 ? flt.substring(2) : flt;
        return numPart.contains(tok);
      }
      if (RegExp(r'[A-Z]').hasMatch(tok)) {
        if (tok.length == 1) {
          return flt.startsWith(tok) || dep.startsWith(tok) || arr.startsWith(tok);
        }
        return flt.startsWith(tok) || (tok.length >= 3 && _normalizeFlt(flt) == _normalizeFlt(tok));
      }
      return flt.startsWith(tok);
    });
  }

  (DateTime, DateTime) _getAvailableDateRange() {
    final dates = <DateTime>[];
    for (final r in _allRecords) {
      final ymd = (r['일자코드'] ?? '').toString().trim();
      if (ymd.length == 8) {
        final y = int.tryParse(ymd.substring(0, 4));
        final m = int.tryParse(ymd.substring(4, 6));
        final d = int.tryParse(ymd.substring(6, 8));
        if (y != null && m != null && d != null) {
          dates.add(DateTime(y, m, d));
        }
      }
    }
    if (dates.isEmpty) {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      return (today.subtract(const Duration(days: 1)), today.add(const Duration(days: 2)));
    }
    dates.sort();
    return (dates.first, dates.last);
  }

  // ===== INBOUND / OUTBOUND 구분 포함 고유 키 =====
  String _rowGubun(Map<String, dynamic> r) {
    final g = (r['구분'] ?? '').toString().trim().toUpperCase();
    return (g == 'INBOUND' || g == 'OUTBOUND') ? g : 'INBOUND';
  }

  String _rowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final gubun = _rowGubun(r);
    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    if (ymd.length == 8) return '$ymd:$gubun:$flt';
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$gubun:$flt';
  }

  String _ddRowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final gubun = _rowGubun(r);
    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$gubun:$flt';
  }

  String _normRowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final gubun = _rowGubun(r);
    final flt = _normalizeFlt((r['편명'] ?? '').toString());
    if (ymd.length == 8) return '$ymd:$gubun:$flt';
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$gubun:$flt';
  }

  String _normDdRowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final gubun = _rowGubun(r);
    final flt = _normalizeFlt((r['편명'] ?? '').toString());
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$gubun:$flt';
  }

  String _legacyRowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    if (ymd.length == 8) return '$ymd:$flt';
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$flt';
  }

  String _legacyDdKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final flt = (r['편명'] ?? '').toString().trim().toUpperCase();
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$flt';
  }

  String _normLegacyRowKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final flt = _normalizeFlt((r['편명'] ?? '').toString());
    if (ymd.length == 8) return '$ymd:$flt';
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$flt';
  }

  String _normLegacyDdKey(Map<String, dynamic> r) {
    final ymd = (r['일자코드'] ?? '').toString().trim();
    final flt = _normalizeFlt((r['편명'] ?? '').toString());
    final dd = ymd.length >= 8 ? ymd.substring(6, 8) : '00';
    return '$dd:$flt';
  }

  bool _isInMyJob(Map<String, dynamic> r) {
    final candidates = {
      _rowKey(r),
      _ddRowKey(r),
      _normRowKey(r),
      _normDdRowKey(r),
      _legacyRowKey(r),
      _legacyDdKey(r),
      _normLegacyRowKey(r),
      _normLegacyDdKey(r),
    };
    return candidates.any((c) => _todoKeys.contains(c) || _doneKeys.contains(c));
  }

  void _removeFromMyJob(Map<String, dynamic> r) {
    final candidates = {
      _rowKey(r),
      _ddRowKey(r),
      _normRowKey(r),
      _normDdRowKey(r),
      _legacyRowKey(r),
      _legacyDdKey(r),
      _normLegacyRowKey(r),
      _normLegacyDdKey(r),
    };
    _todoKeys.removeWhere(candidates.contains);
    _doneKeys.removeWhere(candidates.contains);
  }

  _TaskStage _getTaskStage(Map<String, dynamic>? r) {
    if (r == null) return _TaskStage.waiting;
    final st = (r['현황'] ?? '').toString().trim();
    final isIn = r['구분'] == 'INBOUND';
    if (st.contains('결항')) return _TaskStage.cancelled;
    if (isIn) {
      if (st.contains('도착')) return _TaskStage.ready;
      return _TaskStage.waiting;
    } else {
      if (st.contains('출발')) return _TaskStage.closed;
      if (st.contains('탑승')) return _TaskStage.active;
      return _TaskStage.waiting;
    }
  }

  Future<void> _fetchData({bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    try {
      final res = await http.get(Uri.parse('$dbUrl?t=${DateTime.now().millisecondsSinceEpoch}'));
      if (res.statusCode == 200) {
        final data = jsonDecode(utf8.decode(res.bodyBytes));
        final List rawList = data['records'] ?? [];
        final parsed = rawList.map((e) => Map<String, dynamic>.from(e)).toList();
        parsed.sort((a, b) => _getEffectiveDateTime(a).sortKey.compareTo(_getEffectiveDateTime(b).sortKey));

        final minBuildRaw = data['min_build'] ?? data['force_update_below'];
        final parsedMinBuild = minBuildRaw is int
            ? minBuildRaw
            : int.tryParse((minBuildRaw ?? '').toString());

        if (!mounted) return;
        setState(() {
          _allRecords = parsed;
          final parts = (data['updated_at'] ?? '-').toString().split(' ');
          _updatedAt = _fmtHHMM(parts.isNotEmpty ? parts.last : '-');
          _remoteMinBuild = parsedMinBuild;
          _loading = false;
        });

        _syncFcmTopics();

        if (parsedMinBuild != null &&
            _appBuildNumber < parsedMinBuild &&
            !_forcedByRemoteTriggered) {
          _forcedByRemoteTriggered = true;
          _checkForInAppUpdate(manual: true);
        }
      }
    } catch (_) {
      if (!silent && mounted) setState(() => _loading = false);
    }
  }

  String _resolveYmdFromCsvDate(String rawDate, String flt) {
    final cleaned = rawDate.replaceAll('"', '').trim();
    if (cleaned.isEmpty) return '';
    final normFlt = flt.isNotEmpty ? _normalizeFlt(flt) : '';

    final digitsOnly = cleaned.replaceAll(RegExp(r'[^0-9]'), '');
    if (digitsOnly.length == 8) return digitsOnly;

    final ymdMatch = RegExp(r'(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(cleaned);
    if (ymdMatch != null) {
      final y = ymdMatch.group(1)!;
      final m = ymdMatch.group(2)!.padLeft(2, '0');
      final d = ymdMatch.group(3)!.padLeft(2, '0');
      return '$y$m$d';
    }

    final mdMatch = RegExp(r'(\d{1,2})[-/.](\d{1,2})').firstMatch(cleaned);
    if (mdMatch != null) {
      final m = int.tryParse(mdMatch.group(1)!) ?? 0;
      final d = int.tryParse(mdMatch.group(2)!) ?? 0;
      if (m < 1 || m > 12 || d < 1 || d > 31) return '';
      final mm = m.toString().padLeft(2, '0');
      final dd = d.toString().padLeft(2, '0');

      if (flt.isNotEmpty) {
        for (final r in _allRecords) {
          final rYmd = (r['일자코드'] ?? '').toString();
          final rFlt = (r['편명'] ?? '').toString().trim().toUpperCase();
          if (rYmd.length == 8 && rYmd.endsWith('$mm$dd') && (rFlt == flt || _normalizeFlt(rFlt) == normFlt)) {
            return rYmd;
          }
        }
      }

      final now = DateTime.now();
      int year = now.year;
      if (now.month == 12 && m == 1) year += 1;
      if (now.month == 1 && m == 12) year -= 1;
      return '$year$mm$dd';
    }

    if (digitsOnly.length == 1 || digitsOnly.length == 2) {
      final dd = digitsOnly.padLeft(2, '0');
      if (flt.isNotEmpty) {
        for (final r in _allRecords) {
          final rYmd = (r['일자코드'] ?? '').toString();
          final rFlt = (r['편명'] ?? '').toString().trim().toUpperCase();
          if (rYmd.length == 8 && rYmd.endsWith(dd) && (rFlt == flt || _normalizeFlt(rFlt) == normFlt)) {
            return rYmd;
          }
        }
      }
      return dd;
    }

    return '';
  }

  String _parseCsvGubun(String raw) {
    final v = raw.replaceAll('"', '').trim().toUpperCase();
    if (v.isEmpty) return '';
    if (['IN', 'IN/B', 'INB', 'INBOUND', 'I', 'ARR', 'ARRIVAL', '도착'].contains(v)) {
      return 'INBOUND';
    }
    if (['OUT', 'OUT/B', 'OUTB', 'OUTBOUND', 'O', 'DEP', 'DEPARTURE', '출발'].contains(v)) {
      return 'OUTBOUND';
    }
    return '';
  }

  Future<void> _importCsvFile() async {
    final res = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['csv']);
    if (res == null || res.files.single.path == null) return;
    final rawBytes = await File(res.files.single.path!).readAsBytes();
    final rawText = utf8.decode(rawBytes, allowMalformed: true).replaceAll('\uFEFF', '');
    final lines = const LineSplitter().convert(rawText).where((l) => l.trim().isNotEmpty).toList();
    if (lines.isEmpty) return;

    final fltRegex = RegExp(r'^(?:[A-Z]{2}|[A-Z]\d|\d[A-Z])\d{1,4}[A-Z]?$');
    final firstCols = lines.first.split(',').map((e) => e.replaceAll('"', '').trim()).toList();
    int dateIdx = firstCols.indexWhere((h) => ['날짜', '일자코드', '일자', 'DATE'].contains(h.toUpperCase()));
    int fltIdx = firstCols.indexWhere((h) => ['편명', 'FLIGHT', 'FLT'].contains(h.toUpperCase()));
    int ioIdx = firstCols.indexWhere((h) => ['구분', '방향', 'IN/OUT', 'IO', 'BOUND', 'TYPE'].contains(h.toUpperCase()));
    int ymdCodeIdx = firstCols.indexOf('일자코드');

    final bool hasHeader = dateIdx >= 0 && fltIdx >= 0;
    bool skipFirstRow = hasHeader;

    if (!hasHeader) {
      final sampleLine = lines.length > 1 ? lines[1] : lines.first;
      final sampleCols = sampleLine.split(',').map((e) => e.replaceAll('"', '').trim()).toList();
      for (int c = 0; c < sampleCols.length; c++) {
        final v = sampleCols[c].toUpperCase();
        if (fltIdx < 0 && fltRegex.hasMatch(v)) fltIdx = c;
        if (dateIdx < 0 && _resolveYmdFromCsvDate(sampleCols[c], '').isNotEmpty) dateIdx = c;
        if (ioIdx < 0 && _parseCsvGubun(sampleCols[c]).isNotEmpty) ioIdx = c;
      }
      if (dateIdx < 0 || fltIdx < 0) return;

      final firstHasFlt = firstCols.length > fltIdx && fltRegex.hasMatch(firstCols[fltIdx].toUpperCase());
      skipFirstRow = !firstHasFlt;
    }

    int added = 0;
    setState(() {
      final dataLines = skipFirstRow ? lines.skip(1) : lines;
      for (final line in dataLines) {
        final cols = line.split(',').map((e) => e.replaceAll('"', '').trim()).toList();
        if (cols.length <= dateIdx || cols.length <= fltIdx) continue;

        final rawDate = (ymdCodeIdx >= 0 && cols.length > ymdCodeIdx && cols[ymdCodeIdx].isNotEmpty)
            ? cols[ymdCodeIdx]
            : cols[dateIdx];
        final flt = cols[fltIdx].toUpperCase();
        if (flt.isEmpty) continue;

        final ymd = _resolveYmdFromCsvDate(rawDate, flt);
        if (ymd.isEmpty) continue;

        final normFlt = _normalizeFlt(flt);
        final explicitGubun = (ioIdx >= 0 && cols.length > ioIdx) ? _parseCsvGubun(cols[ioIdx]) : '';

        final targets = <(String, String)>[];
        if (explicitGubun.isNotEmpty) {
          targets.add((ymd, explicitGubun));
        } else {
          final seenGubuns = <String>{};
          for (final r in _allRecords) {
            final rYmd = (r['일자코드'] ?? '').toString().trim();
            final rFlt = (r['편명'] ?? '').toString().trim().toUpperCase();
            final dateMatch = ymd.length == 8 ? rYmd == ymd : (rYmd.length == 8 && rYmd.endsWith(ymd));
            if (dateMatch && (rFlt == flt || _normalizeFlt(rFlt) == normFlt)) {
              final g = _rowGubun(r);
              if (seenGubuns.add(g)) {
                targets.add((rYmd.length == 8 ? rYmd : ymd, g));
              }
            }
          }
          if (targets.isEmpty) {
            targets.add((ymd, ''));
          }
        }

        for (final (tYmd, g) in targets) {
          final dd = tYmd.length == 8 ? tYmd.substring(6, 8) : tYmd;
          final fullKey = g.isNotEmpty ? '$tYmd:$g:$flt' : '$tYmd:$flt';
          final candidates = g.isNotEmpty
              ? {
                  '$tYmd:$g:$flt',
                  '$tYmd:$g:$normFlt',
                  '$dd:$g:$flt',
                  '$dd:$g:$normFlt',
                  '$tYmd:$flt',
                  '$tYmd:$normFlt',
                  '$dd:$flt',
                  '$dd:$normFlt',
                }
              : {
                  '$tYmd:$flt',
                  '$tYmd:$normFlt',
                  '$dd:$flt',
                  '$dd:$normFlt',
                };

          final alreadyExists = candidates.any((c) => _todoKeys.contains(c) || _doneKeys.contains(c));
          if (!alreadyExists) {
            _todoKeys.add(fullKey);
            added++;
          }
        }
      }
    });
    await _savePrefs();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('CSV에서 $added편을 [해야 할 일]에 등록했습니다.')),
      );
    }
  }

  // ===== 알림 세부 설정 하단 시트 =====
  Future<void> _showAlarmSettingsSheet({bool turningOn = false}) async {
    String tempMode = _alarmMode;
    final tempIn = Set<String>.from(_alarmInEvents);
    final tempOut = Set<String>.from(_alarmOutEvents);

    const modeOptions = [
      ('s', '소리+진동'),
      ('v', '진동만'),
      ('m', '무음'),
    ];
    const inOptions = [
      ('ldg', '착륙'),
      ('arr', '도착'),
      ('gate', '주기장 변경'),
      ('abn', '지연·결항'),
    ];
    const outOptions = [
      ('prep', '탑승준비'),
      ('brd', '탑승중'),
      ('cls', '탑승마감'),
      ('dep', '출발'),
      ('gate', '주기장 변경'),
      ('abn', '지연·결항'),
    ];

    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final maxH = MediaQuery.of(ctx).size.height * 0.78;
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxH),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    18,
                    14,
                    18,
                    MediaQuery.of(ctx).viewPadding.bottom + 24,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'MY JOB 상태 알림 설정',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.bold,
                                color: Color(0xFF00205B),
                              ),
                            ),
                          ),
                          if (_alarmEnabled)
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, 'off'),
                              child: const Text(
                                '알림 끄기',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.red,
                                ),
                              ),
                            ),
                          IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () => Navigator.pop(ctx, null),
                          ),
                        ],
                      ),
                      const Text(
                        '해야 할 일에 등록된 편명만 알림이 울립니다.',
                        style: TextStyle(fontSize: 12, color: Colors.black54),
                      ),
                      const Divider(height: 18),
                      Flexible(
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                '알림 방식',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF0F172A),
                                ),
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: modeOptions.map((item) {
                                  final (code, label) = item;
                                  final selected = tempMode == code;
                                  return Expanded(
                                    child: Padding(
                                      padding: EdgeInsets.only(
                                        right: code == 'm' ? 0 : 6,
                                      ),
                                      child: ChoiceChip(
                                        label: SizedBox(
                                          width: double.infinity,
                                          child: Text(
                                            label,
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.bold,
                                              color: selected
                                                  ? Colors.white
                                                  : const Color(0xFF00205B),
                                            ),
                                          ),
                                        ),
                                        selected: selected,
                                        selectedColor: const Color(0xFF00205B),
                                        backgroundColor: const Color(0xFFF1F5F9),
                                        side: BorderSide(
                                          color: selected
                                              ? const Color(0xFF00205B)
                                              : const Color(0xFFCBD5E1),
                                        ),
                                        showCheckmark: false,
                                        onSelected: (_) =>
                                            setSheetState(() => tempMode = code),
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                              const SizedBox(height: 14),
                              const Text(
                                'IN/B (도착편)',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF1D4ED8),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 7,
                                runSpacing: 6,
                                children: inOptions.map((item) {
                                  final (code, label) = item;
                                  final selected = tempIn.contains(code);
                                  return FilterChip(
                                    label: Text(
                                      label,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                        color: selected
                                            ? Colors.white
                                            : const Color(0xFF1E3A8A),
                                      ),
                                    ),
                                    selected: selected,
                                    selectedColor: const Color(0xFF2563EB),
                                    checkmarkColor: Colors.white,
                                    backgroundColor: const Color(0xFFEFF6FF),
                                    side: BorderSide(
                                      color: selected
                                          ? const Color(0xFF2563EB)
                                          : const Color(0xFFBFDBFE),
                                    ),
                                    onSelected: (v) {
                                      setSheetState(() {
                                        if (v) {
                                          tempIn.add(code);
                                        } else {
                                          tempIn.remove(code);
                                        }
                                      });
                                    },
                                  );
                                }).toList(),
                              ),
                              const SizedBox(height: 14),
                              const Text(
                                'OUT/B (출발편)',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFFC2410C),
                                ),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 7,
                                runSpacing: 6,
                                children: outOptions.map((item) {
                                  final (code, label) = item;
                                  final selected = tempOut.contains(code);
                                  return FilterChip(
                                    label: Text(
                                      label,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                        color: selected
                                            ? Colors.white
                                            : const Color(0xFF9A3412),
                                      ),
                                    ),
                                    selected: selected,
                                    selectedColor: const Color(0xFFEA580C),
                                    checkmarkColor: Colors.white,
                                    backgroundColor: const Color(0xFFFFF7ED),
                                    side: BorderSide(
                                      color: selected
                                          ? const Color(0xFFEA580C)
                                          : const Color(0xFFFED7AA),
                                    ),
                                    onSelected: (v) {
                                      setSheetState(() {
                                        if (v) {
                                          tempOut.add(code);
                                        } else {
                                          tempOut.remove(code);
                                        }
                                      });
                                    },
                                  );
                                }).toList(),
                              ),
                              const SizedBox(height: 12),
                              const Text(
                                '화면이 꺼진 상태에서 알림이 지연되면 휴대폰 설정 → AirPulse → 배터리에서 "제한 없음"으로 변경해 주세요.',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.black54,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton(
                              onPressed: () => Navigator.pop(ctx, null),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(vertical: 12),
                              ),
                              child: const Text(
                                '취소',
                                style: TextStyle(fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            flex: 2,
                            child: ElevatedButton(
                              onPressed: () {
                                if (tempIn.isEmpty && tempOut.isEmpty) {
                                  ScaffoldMessenger.of(ctx).showSnackBar(
                                    const SnackBar(
                                      content: Text('IN/B 또는 OUT/B 항목을 1개 이상 선택해 주세요.'),
                                      duration: Duration(seconds: 2),
                                    ),
                                  );
                                  return;
                                }
                                Navigator.pop(ctx, 'save');
                              },
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF00205B),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(vertical: 12),
                              ),
                              child: const Text(
                                '저장',
                                style: TextStyle(fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );

    if (action == 'off') {
      setState(() => _alarmEnabled = false);
      await _savePrefs();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('MY JOB 상태 알림이 꺼졌습니다.'),
            duration: Duration(seconds: 1),
          ),
        );
      }
      return;
    }

    if (action != 'save') return;

    final granted = await _ensureNotificationPermission();
    setState(() {
      _alarmEnabled = true;
      _alarmMode = tempMode;
      _alarmInEvents = tempIn;
      _alarmOutEvents = tempOut;
    });
    await _savePrefs();

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            granted || kIsWeb
                ? (turningOn
                    ? 'MY JOB 상태 알림이 켜졌습니다.'
                    : 'MY JOB 알림 설정이 저장되었습니다.')
                : '설정은 저장되었지만, 휴대폰 설정에서 AirPulse 알림 권한을 허용해 주세요.',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  String _alarmSummaryText() {
    if (!_alarmEnabled) return '꺼짐 · 켜면 알림 조건을 선택합니다';
    final modeLabel = switch (_alarmMode) {
      'v' => '진동만',
      'm' => '무음',
      _ => '소리+진동',
    };
    return '$modeLabel · IN/B ${_alarmInEvents.length}개 · OUT/B ${_alarmOutEvents.length}개 · 터치하여 변경';
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false, // 안드로이드 하단 '<' 버튼 눌렀을 때 즉시 꺼지는 것을 차단
      onPopInvokedWithResult: (bool didPop, dynamic result) async {
        if (didPop) return;

        // 종료 확인 팝업 표시
        final bool shouldExit = await _showExitConfirmDialog();
        if (shouldExit) {
          // 사용자가 '종료'를 누른 경우에만 앱 닫기
          SystemNavigator.pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: const Color(0xFF00205B),
          foregroundColor: Colors.white,
          title: Row(
            children: [
              const Text('✈ AirPulse', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(color: Colors.green, borderRadius: BorderRadius.circular(10)),
                child: Text('LIVE $_updatedAt', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
              ),
            ],
          ),
          actions: [
            IconButton(icon: const Icon(Icons.refresh), onPressed: () => _fetchData()),
          ],
        ),
        body: _loading && _allRecords.isEmpty
            ? const Center(child: CircularProgressIndicator())
            : IndexedStack(
                index: _tabIndex,
                children: [
                  _buildAllFlightsTab(),
                  _buildMyJobTab(),
                  _buildTimelineTab(),
                  _buildApronTab(),
                  _buildSettingsTab(),
                ],
              ),
        bottomNavigationBar: NavigationBarTheme(
          data: NavigationBarThemeData(
            labelTextStyle: WidgetStateProperty.resolveWith((states) {
              final selected = states.contains(WidgetState.selected);
              return TextStyle(
                fontSize: 11,
                fontWeight: selected ? FontWeight.bold : FontWeight.w600,
              );
            }),
          ),
          child: NavigationBar(
            selectedIndex: _tabIndex,
            labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
            onDestinationSelected: (i) => setState(() => _tabIndex = i),
            destinations: [
              const NavigationDestination(icon: Icon(Icons.flight_takeoff), label: '전체 운항'),
              NavigationDestination(
                icon: Badge(label: Text('${_todoKeys.length}'), child: const Icon(Icons.assignment_turned_in)),
                label: 'MY JOB',
              ),
              const NavigationDestination(icon: Icon(Icons.timeline), label: '타임라인'),
              const NavigationDestination(icon: Icon(Icons.grid_view_rounded), label: '주기장'),
              const NavigationDestination(icon: Icon(Icons.settings), label: '설정'),
            ],
          ),
        ),
      ),
    );
  }

  String _fmtDateShort(DateTime d) => '${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')}';

  Future<void> _pickDateTime(bool isFrom) async {
    final (minDate, maxDate) = _getAvailableDateRange();
    DateTime initDate = isFrom ? _fromDate : _toDate;
    if (initDate.isBefore(minDate)) initDate = minDate;
    if (initDate.isAfter(maxDate)) initDate = maxDate;

    final pickedDate = await showDatePicker(
      context: context,
      initialDate: initDate,
      firstDate: minDate,
      lastDate: maxDate,
    );
    if (pickedDate == null || !mounted) return;
    final pickedHour = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(isFrom ? 'From 시작 시각 선택' : 'To 종료 시각 선택'),
        children: [
          SizedBox(
            width: 260,
            height: 260,
            child: GridView.count(
              crossAxisCount: 4,
              children: List.generate(24, (h) => TextButton(
                onPressed: () => Navigator.pop(ctx, h),
                child: Text('${h.toString().padLeft(2, '0')}시'),
              )),
            ),
          ),
        ],
      ),
    );
    if (pickedHour != null) {
      setState(() {
        if (isFrom) {
          _fromDate = pickedDate;
          _fromHour = pickedHour;
        } else {
          _toDate = pickedDate;
          _toHour = pickedHour;
        }
      });
    }
  }

  void _applyStandTimeWindow(Map<String, dynamic> r, String stand) {
    final eff = _getEffectiveDateTime(r);
    DateTime baseDt = DateTime.now();
    if (eff.ymd.length == 8 && eff.hhmm.contains(':')) {
      final y = int.tryParse(eff.ymd.substring(0, 4)) ?? baseDt.year;
      final m = int.tryParse(eff.ymd.substring(4, 6)) ?? baseDt.month;
      final d = int.tryParse(eff.ymd.substring(6, 8)) ?? baseDt.day;
      final parts = eff.hhmm.split(':');
      final hh = int.tryParse(parts[0]) ?? 0;
      final mm = int.tryParse(parts[1]) ?? 0;
      baseDt = DateTime(y, m, d, hh, mm);
    }
    final fromDt = baseDt.subtract(const Duration(hours: 6));
    final toDt = baseDt.add(const Duration(hours: 6));

    setState(() {
      _tabIndex = 0;
      _standFilter = stand;
      _ioFilter = '전체';
      _termFilter = '전체';
      _searchCtrl.clear();
      _searchKw = '';
      _fromDate = DateTime(fromDt.year, fromDt.month, fromDt.day);
      _fromHour = fromDt.hour;
      _toDate = DateTime(toDt.year, toDt.month, toDt.day);
      _toHour = toDt.hour;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('주기장 $stand 기준 -6시간 ~ +6시간 운항편을 표시합니다.'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  List<DropdownMenuItem<String>> _buildZoneDropdownItems(Map<String, int> counts, int total) {
    const zones = ['T1', '탑승동', 'T2', '원격', '화물'];
    return [
      DropdownMenuItem(
        value: '전체',
        child: Text('터미널: 전체 ($total편)', style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis),
      ),
      ...zones.map((z) => DropdownMenuItem(
            value: z,
            child: Text('$z (${counts[z] ?? 0}편)', style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis),
          )),
    ];
  }

  // 구역별 감성 파스텔 칩 (T1·T2·탑승동·화물·원격)
  Widget _buildZoneStandBadge(
    String zone,
    String stand, {
    double fontSize = 11.5,
    bool compact = false,
  }) {
    Color bg = const Color(0xFFF1F5F9);
    Color fg = const Color(0xFF64748B);
    Color border = const Color(0xFFE2E8F0);

    switch (zone) {
      case 'T1':
        bg = const Color(0xFFE8EDFA);
        fg = const Color(0xFF1E3A8A);
        border = const Color(0xFFC7D2FE);
        break;
      case 'T2':
        bg = const Color(0xFFDDF5F2);
        fg = const Color(0xFF0F766E);
        border = const Color(0xFF99F6E4);
        break;
      case '탑승동':
        bg = const Color(0xFFF3E8FF);
        fg = const Color(0xFF6B21A8);
        border = const Color(0xFFE9D5FF);
        break;
      case '화물':
        bg = const Color(0xFFF5EBE0);
        fg = const Color(0xFF78350F);
        border = const Color(0xFFE6CCB2);
        break;
      case '원격':
        bg = const Color(0xFFE8EEF5);
        fg = const Color(0xFF334155);
        border = const Color(0xFFCBD5E1);
        break;
    }

    final standTxt = stand.trim().isEmpty ? '-' : stand.trim();
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 5 : 7,
        vertical: compact ? 1.5 : 2,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: border, width: 0.9),
      ),
      child: Text(
        '$zone · $standTxt',
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.bold,
          color: fg,
        ),
      ),
    );
  }

  // ===== TAB 0: 전체 운항 =====
  Widget _buildAllFlightsTab() {
    final kw = _searchKw.trim().toUpperCase();
    final fixedList = _fixedAirlines.split(',').map((e) => e.trim().toUpperCase()).where((e) => e.isNotEmpty).toList();
    final minKey = '${_fromDate.year}${_fromDate.month.toString().padLeft(2, '0')}${_fromDate.day.toString().padLeft(2, '0')} ${_fromHour.toString().padLeft(2, '0')}';
    final maxKey = '${_toDate.year}${_toDate.month.toString().padLeft(2, '0')}${_toDate.day.toString().padLeft(2, '0')} ${_toHour.toString().padLeft(2, '0')}';

    final baseNoTerm = _allRecords.where((r) {
      if (!_includeCs && r['_is_cs'] == true) return false;
      if (_standFilter.isEmpty && _useFixedAirlines && fixedList.isNotEmpty &&
          !fixedList.contains((r['항공사코드'] ?? '').toString().toUpperCase())) {
        return false;
      }
      if (_standFilter.isNotEmpty &&
          (r['주기장'] ?? '').toString().trim().toUpperCase() != _standFilter.toUpperCase()) {
        return false;
      }
      if (_ioFilter != '전체' && r['구분'] != _ioFilter) return false;
      if (!_matchKw(r, kw)) return false;

      final eff = _getEffectiveDateTime(r);
      if (eff.dh.isNotEmpty) {
        if (eff.dh.compareTo(minKey) < 0 || eff.dh.compareTo(maxKey) > 0) return false;
      }
      return true;
    }).toList();

    final zoneCounts = <String, int>{'T1': 0, '탑승동': 0, 'T2': 0, '원격': 0, '화물': 0};
    for (final r in baseNoTerm) {
      final z = _getStandZone(r);
      if (zoneCounts.containsKey(z)) {
        zoneCounts[z] = zoneCounts[z]! + 1;
      }
    }

    final filtered = _termFilter == '전체'
        ? baseNoTerm
        : baseNoTerm.where((r) => _getStandZone(r) == _termFilter).toList();

    return Column(
      children: [
        Container(
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          child: Column(
            children: [
              TextField(
                controller: _searchCtrl,
                decoration: InputDecoration(
                  hintText: '편명, 공항 검색 (예: C8, 7C101, LAX)',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _searchKw.isNotEmpty
                      ? IconButton(icon: const Icon(Icons.clear, size: 18), onPressed: () { _searchCtrl.clear(); setState(() => _searchKw = ''); })
                      : null,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                ),
                onChanged: (v) => setState(() => _searchKw = v),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      value: _ioFilter,
                      isExpanded: true,
                      isDense: true,
                      decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 6), border: OutlineInputBorder()),
                      items: const [
                        DropdownMenuItem(value: '전체', child: Text('구분: 전체', style: TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                        DropdownMenuItem(value: 'INBOUND', child: Text('IN/B (도착)', style: TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                        DropdownMenuItem(value: 'OUTBOUND', child: Text('OUT/B (출발)', style: TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                      ],
                      onChanged: (v) => setState(() => _ioFilter = v ?? '전체'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      value: _termFilter,
                      isExpanded: true,
                      isDense: true,
                      decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 6), border: OutlineInputBorder()),
                      items: _buildZoneDropdownItems(zoneCounts, baseNoTerm.length),
                      onChanged: (v) => setState(() => _termFilter = v ?? '전체'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => _pickDateTime(true),
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                      child: Text('From ${_fmtDateShort(_fromDate)} ${_fromHour.toString().padLeft(2, '0')}시', style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                  const Padding(padding: EdgeInsets.symmetric(horizontal: 4), child: Text('~')),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => _pickDateTime(false),
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                      child: Text('To ${_fmtDateShort(_toDate)} ${_toHour.toString().padLeft(2, '0')}시', style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.restart_alt, color: Color(0xFF00205B)),
                    tooltip: '현재 시각 +6시간으로 초기화',
                    onPressed: () => setState(() {
                      _setDefault6Hours();
                      _ioFilter = '전체';
                      _termFilter = '전체';
                      _standFilter = '';
                      _searchCtrl.clear();
                      _searchKw = '';
                    }),
                  ),
                ],
              ),
              if (_standFilter.isNotEmpty) ...[
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEFF6FF),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFF93C5FD)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.location_on, size: 16, color: Color(0xFF00205B)),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '주기장 $_standFilter 필터 적용 중 (-6h ~ +6h)',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      InkWell(
                        onTap: () => setState(() => _standFilter = ''),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          child: Text('해제 ✕', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.red)),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: filtered.length,
            itemBuilder: (_, idx) => _flightTile(filtered[idx]),
          ),
        ),
      ],
    );
  }

  Widget _flightTile(Map<String, dynamic> r) {
    final isIn = r['구분'] == 'INBOUND';
    final statusStr = (r['현황'] ?? '').toString().trim();
    final isCancel = statusStr.contains('결항');
    final bgColor = isCancel
        ? const Color(0xFFFEF2F2)
        : (isIn ? const Color(0xFFF0F9FF) : const Color(0xFFFFFBEB));
    final key = _rowKey(r);
    final inMyJob = _isInMyJob(r);
    final eta = (r['ATD/A'] ?? '').toString().isNotEmpty ? '-' : _fmtHHMM(r['ETD/A']);
    final zone = _getStandZone(r);
    final regRaw = (r['등록기호'] ?? '').toString().trim();
    final reg = regRaw.isEmpty ? '-' : regRaw;
    final stand = (r['주기장'] ?? '').toString().trim();
    final schedLbl = isIn ? 'STA' : 'STD';
    final estLbl = isIn ? 'ETA' : 'ETD';
    final actLbl = isIn ? 'ATA' : 'ATD';

    return Card(
      color: bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: r['_changed'] == true ? const BorderSide(color: Colors.deepOrange, width: 1.5) : BorderSide.none,
      ),
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _showFlightDetailSheet(r),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text('${r['편명']}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                                  const SizedBox(width: 6),
                                  Text(
                                    isIn ? 'IN/B' : 'OUT/B',
                                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: isIn ? Colors.blue.shade800 : Colors.orange.shade900),
                                  ),
                                  if (r['_changed'] == true) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                      decoration: BoxDecoration(color: Colors.deepOrange, borderRadius: BorderRadius.circular(4)),
                                      child: const Text('변경', style: TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        _buildZoneStandBadge(zone, stand.isEmpty ? '-' : stand, fontSize: 11.5),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${r['일자']}  ${r['출발지']}-${r['도착지']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.black87),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          reg,
                          maxLines: 1,
                          softWrap: false,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.black87),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '$schedLbl ${_fmtHHMM(r['STD/A'])} · $estLbl $eta · $actLbl ${_fmtHHMM(r['ATD/A'])}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, color: Colors.black54),
                          ),
                        ),
                        if (statusStr.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          _buildStatusBadge(statusStr),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: Icon(inMyJob ? Icons.check_circle : Icons.add_circle_outline, color: inMyJob ? Colors.teal : const Color(0xFF00205B)),
                onPressed: () {
                  setState(() {
                    if (inMyJob) {
                      _removeFromMyJob(r);
                    } else {
                      _todoKeys.add(key);
                    }
                  });
                  _savePrefs();
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(inMyJob ? '${r['편명']} (${isIn ? 'IN/B' : 'OUT/B'}) MY JOB에서 제거됨' : '${r['편명']} (${isIn ? 'IN/B' : 'OUT/B'}) MY JOB에 추가됨'),
                      duration: const Duration(seconds: 1),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showFlightDetailSheet(Map<String, dynamic> r) {
    final isIn = r['구분'] == 'INBOUND';
    final eta = (r['ATD/A'] ?? '').toString().isNotEmpty ? '-' : _fmtHHMM(r['ETD/A']);
    final key = _rowKey(r);
    final inMyJob = _isInMyJob(r);
    final zone = _getStandZone(r);
    final standRaw = (r['주기장'] ?? '').toString().trim();
    final hasStand = standRaw.isNotEmpty && standRaw != '-';
    final timeTitle = isIn ? 'STA / ETA / ATA' : 'STD / ETD / ATD';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.of(ctx).viewPadding.bottom + 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${r['편명']} (${r['항공사명'] ?? r['항공사코드']})',
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                ],
              ),
              const Divider(),
              _detailRow('운항 일자', '${r['일자']}'),
              _detailRow('구분 / 유형', '${isIn ? 'IN/B (도착)' : 'OUT/B (출발)'} · ${r['여객/화물'] ?? '-'}'),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    const SizedBox(width: 115, child: Text('구역 / 주기장', style: TextStyle(color: Colors.black54, fontWeight: FontWeight.bold, fontSize: 13))),
                    Expanded(
                      child: Row(
                        children: [
                          Text('$zone · ', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                          if (hasStand)
                            InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: () {
                                Navigator.pop(ctx);
                                _applyStandTimeWindow(r, standRaw);
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF00205B),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text('주기장 $standRaw', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13)),
                                    const SizedBox(width: 4),
                                    const Icon(Icons.schedule, size: 14, color: Colors.lightBlueAccent),
                                  ],
                                ),
                              ),
                            )
                          else
                            const Text('주기장 -', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              _detailRow('노선', '${r['출발지']} → ${r['도착지']}'),
              _detailRow('등록기호 / 기종', '${r['등록기호'] ?? '-'} / ${r['기종'] ?? '-'}'),
              _detailRow(timeTitle, '${_fmtHHMM(r['STD/A'])}  /  $eta  /  ${_fmtHHMM(r['ATD/A'])}'),
              _detailRow('운항 현황', '${r['현황'] ?? '-'}'),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: () {
                    setState(() {
                      if (inMyJob) {
                        _removeFromMyJob(r);
                      } else {
                        _todoKeys.add(key);
                      }
                    });
                    _savePrefs();
                    Navigator.pop(ctx);
                  },
                  icon: Icon(inMyJob ? Icons.remove_circle_outline : Icons.add),
                  label: Text(inMyJob ? 'MY JOB에서 제거' : 'MY JOB 해야 할 일에 추가'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: inMyJob ? Colors.red.shade600 : const Color(0xFF00205B),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _detailRow(String label, String val) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(width: 115, child: Text(label, style: const TextStyle(color: Colors.black54, fontWeight: FontWeight.bold, fontSize: 13))),
          Expanded(child: Text(val, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14))),
        ],
      ),
    );
  }

  Future<bool> _showConfirmDeleteDialog(String label) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('MY JOB 항목 삭제'),
        content: Text('$label 편명을 목록에서 삭제할까요?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('취소')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('삭제', style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _confirmDeleteJobItem(String k, String label, bool isTodo) async {
    final ok = await _showConfirmDeleteDialog(label);
    if (ok) {
      setState(() {
        if (isTodo) {
          _todoKeys.remove(k);
        } else {
          _doneKeys.remove(k);
        }
      });
      await _savePrefs();
    }
  }

  Map<String, Map<String, Map<String, dynamic>>> _buildKeyIndexes() {
    final byFullKey = <String, Map<String, dynamic>>{};
    final byDdFullKey = <String, Map<String, dynamic>>{};
    final byNormFullKey = <String, Map<String, dynamic>>{};
    final byNormDdFullKey = <String, Map<String, dynamic>>{};

    final byLegacyKey = <String, Map<String, dynamic>>{};
    final byLegacyDdKey = <String, Map<String, dynamic>>{};
    final byNormLegacyKey = <String, Map<String, dynamic>>{};
    final byNormLegacyDdKey = <String, Map<String, dynamic>>{};

    for (final r in _allRecords) {
      byFullKey.putIfAbsent(_rowKey(r), () => r);
      byDdFullKey.putIfAbsent(_ddRowKey(r), () => r);
      byNormFullKey.putIfAbsent(_normRowKey(r), () => r);
      byNormDdFullKey.putIfAbsent(_normDdRowKey(r), () => r);

      byLegacyKey.putIfAbsent(_legacyRowKey(r), () => r);
      byLegacyDdKey.putIfAbsent(_legacyDdKey(r), () => r);
      byNormLegacyKey.putIfAbsent(_normLegacyRowKey(r), () => r);
      byNormLegacyDdKey.putIfAbsent(_normLegacyDdKey(r), () => r);
    }

    return {
      'full': byFullKey,
      'ddFull': byDdFullKey,
      'normFull': byNormFullKey,
      'normDdFull': byNormDdFullKey,
      'legacy': byLegacyKey,
      'legacyDd': byLegacyDdKey,
      'normLegacy': byNormLegacyKey,
      'normLegacyDd': byNormLegacyDdKey,
    };
  }

  Map<String, dynamic>? _findRecordForKey(
    String k,
    Map<String, Map<String, Map<String, dynamic>>> idx,
  ) {
    final parts = k.split(':');
    if (parts.length == 3) {
      final exact = idx['full']![k] ?? idx['ddFull']![k];
      if (exact != null) return exact;
      final normK = '${parts[0]}:${parts[1]}:${_normalizeFlt(parts[2])}';
      return idx['normFull']![normK] ?? idx['normDdFull']![normK];
    }

    final exact = idx['legacy']![k] ?? idx['legacyDd']![k];
    if (exact != null) return exact;
    if (parts.length == 2) {
      final normK = '${parts[0]}:${_normalizeFlt(parts[1])}';
      return idx['normLegacy']![normK] ?? idx['normLegacyDd']![normK];
    }
    return null;
  }

  int _compareKeysByDateTime(
    String a,
    String b,
    Map<String, Map<String, Map<String, dynamic>>> idx,
  ) {
    final ra = _findRecordForKey(a, idx);
    final rb = _findRecordForKey(b, idx);

    final prefixA = a.split(':').first;
    final prefixB = b.split(':').first;
    final keyA = ra != null
        ? _getEffectiveDateTime(ra).sortKey
        : '${prefixA.length == 8 ? prefixA : '999999$prefixA'} 99:99';
    final keyB = rb != null
        ? _getEffectiveDateTime(rb).sortKey
        : '${prefixB.length == 8 ? prefixB : '999999$prefixB'} 99:99';

    final cmp = keyA.compareTo(keyB);
    return cmp != 0 ? cmp : a.compareTo(b);
  }

  Widget _buildStatusBadge(String status, {bool compact = false}) {
    if (status.isEmpty || status == '-') return const SizedBox.shrink();
    Color bg = const Color(0xFFE0F2FE);
    Color fg = const Color(0xFF0369A1);
    Color border = const Color(0xFFBAE6FD);

    if (status.contains('결항')) {
      bg = const Color(0xFFDC2626);
      fg = Colors.white;
      border = const Color(0xFFB91C1C);
    } else if (status.contains('지연')) {
      bg = const Color(0xFFFEE2E2);
      fg = const Color(0xFFB91C1C);
      border = const Color(0xFFFCA5A5);
    } else if (status.contains('출발') || status.contains('도착')) {
      bg = const Color(0xFFDCFCE7);
      fg = const Color(0xFF166534);
      border = const Color(0xFF86EFAC);
    } else if (status.contains('탑승')) {
      bg = const Color(0xFFFFEDD5);
      fg = const Color(0xFFC2410C);
      border = const Color(0xFFFDBA74);
    }

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 5 : 6,
        vertical: compact ? 1.0 : 1.5,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: border, width: 0.8),
      ),
      child: Text(
        status,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontSize: compact ? 9.8 : 10.5,
          fontWeight: FontWeight.bold,
          color: fg,
        ),
      ),
    );
  }

  // ===== TAB 1: MY JOB (CSV + 터미널 필터 + 알림 종 아이콘) =====
  Widget _buildMyJobTab() {
    final idx = _buildKeyIndexes();

    final jobZoneCounts = <String, int>{'T1': 0, '탑승동': 0, 'T2': 0, '원격': 0, '화물': 0};
    final allJobKeys = [..._todoKeys, ..._doneKeys];
    for (final k in allJobKeys) {
      final r = _findRecordForKey(k, idx);
      if (r != null) {
        final z = _getStandZone(r);
        if (jobZoneCounts.containsKey(z)) {
          jobZoneCounts[z] = jobZoneCounts[z]! + 1;
        }
      }
    }

    bool matchTerm(String k) {
      if (_jobTermFilter == '전체') return true;
      final r = _findRecordForKey(k, idx);
      return r == null || _getStandZone(r) == _jobTermFilter;
    }

    final todos = _todoKeys.where(matchTerm).toList();
    final dones = _doneKeys.where(matchTerm).toList()
      ..sort((a, b) => _compareKeysByDateTime(a, b, idx));

    return Column(
      children: [
        Container(
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
          child: Row(
            children: [
              ElevatedButton.icon(
                onPressed: _importCsvFile,
                icon: const Icon(Icons.folder_open, size: 17),
                label: const Text('CSV', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF00205B),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  minimumSize: const Size(0, 40),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: DropdownButtonFormField<String>(
                  value: _jobTermFilter,
                  isExpanded: true,
                  isDense: true,
                  decoration: const InputDecoration(
                    contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    border: OutlineInputBorder(),
                  ),
                  items: _buildZoneDropdownItems(jobZoneCounts, allJobKeys.length),
                  onChanged: (v) => setState(() => _jobTermFilter = v ?? '전체'),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: _alarmEnabled ? '상태 알림 설정 (켜짐)' : '상태 알림 설정 (꺼짐)',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  _alarmEnabled
                      ? Icons.notifications_active
                      : Icons.notifications_off_outlined,
                  color: _alarmEnabled
                      ? const Color(0xFFEA580C)
                      : const Color(0xFF94A3B8),
                ),
                onPressed: () => _showAlarmSettingsSheet(turningOn: !_alarmEnabled),
              ),
            ],
          ),
        ),
        Expanded(
          child: Row(
            children: [
              Expanded(
                flex: 2,
                child: _kanbanColumn(
                  '해야 할 일 (${todos.length})',
                  Colors.blue.shade100,
                  todos,
                  idx,
                  true,
                  matchTerm: matchTerm,
                ),
              ),
              const VerticalDivider(width: 1),
              Expanded(
                flex: 1,
                child: _kanbanColumn(
                  '완료한 일 (${dones.length})',
                  Colors.green.shade100,
                  dones,
                  idx,
                  false,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildKanbanCard(
    String k,
    Map<String, Map<String, Map<String, dynamic>>> idx,
    bool isTodo,
  ) {
    final r = _findRecordForKey(k, idx);
    final keyParts = k.split(':');
    final flt = r != null ? '${r['편명']}' : keyParts.last;
    final dayMon = r != null ? _fmtDayMon(r) : _fmtDayMonFromKey(k);
    final dd = _extractDd(r, k);
    final zone = r != null ? _getStandZone(r) : '-';
    final stand = r != null ? '${r['주기장'] ?? '-'}' : '-';
    final regRaw = r != null ? (r['등록기호'] ?? '').toString().trim() : '';
    final reg = regRaw.isEmpty ? '-' : regRaw;
    final std = r != null ? _fmtHHMM(r['STD/A']) : '-';
    final atdRaw = r != null ? (r['ATD/A'] ?? '').toString().trim() : '';
    final hasActual = atdRaw.isNotEmpty;
    final eta = r != null ? (hasActual ? '-' : _fmtHHMM(r['ETD/A'])) : '-';
    final atd = r != null ? _fmtHHMM(atdRaw) : '-';
    final statusStr = r != null ? (r['현황'] ?? '').toString().trim() : '';
    final isIn = r != null
        ? (r['구분'] == 'INBOUND')
        : (keyParts.length == 3 && keyParts[1] == 'INBOUND');
    final isCancel = statusStr.contains('결항');
    final schedLbl = isIn ? 'STA' : 'STD';
    final estLbl = isIn ? 'ETA' : 'ETD';
    final actLbl = isIn ? 'ATA' : 'ATD';

    return Dismissible(
      key: ValueKey('${isTodo ? 'todo' : 'done'}_$k'),
      direction: isTodo ? DismissDirection.horizontal : DismissDirection.endToStart,
      confirmDismiss: (direction) async {
        if (isTodo && direction == DismissDirection.endToStart) {
          return await _showConfirmDeleteDialog(flt);
        }
        return true;
      },
      onDismissed: (direction) {
        if (isTodo) {
          if (direction == DismissDirection.startToEnd) {
            setState(() {
              _todoKeys.remove(k);
              if (!_doneKeys.contains(k)) _doneKeys.insert(0, k);
            });
            _savePrefs();
          } else {
            setState(() {
              _todoKeys.remove(k);
            });
            _savePrefs();
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('$flt MY JOB에서 삭제됨'),
                  duration: const Duration(seconds: 1),
                ),
              );
            }
          }
        } else {
          setState(() {
            _doneKeys.remove(k);
            if (!_todoKeys.contains(k)) _todoKeys.add(k);
          });
          _savePrefs();
        }
      },
      background: Container(
        color: isTodo ? Colors.teal : Colors.orange,
        alignment: isTodo ? Alignment.centerLeft : Alignment.centerRight,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: isTodo
            ? const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.check, color: Colors.white),
                  SizedBox(width: 4),
                  Text('완료', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                ],
              )
            : const Icon(Icons.undo, color: Colors.white),
      ),
      secondaryBackground: isTodo
          ? Container(
              color: Colors.red.shade600,
              alignment: Alignment.centerRight,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('삭제', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                  SizedBox(width: 4),
                  Icon(Icons.delete_outline, color: Colors.white),
                ],
              ),
            )
          : null,
      child: Card(
        color: isCancel
            ? const Color(0xFFFEF2F2)
            : (isIn ? const Color(0xFFF0F9FF) : const Color(0xFFFFFBEB)),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: r?['_changed'] == true ? const BorderSide(color: Colors.deepOrange, width: 1.5) : BorderSide.none,
        ),
        margin: EdgeInsets.symmetric(horizontal: 5, vertical: isTodo ? 3 : 2.5),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Container(
            width: double.infinity,
            decoration: isTodo
                ? BoxDecoration(
                    border: Border(
                      left: BorderSide(
                        color: isIn ? const Color(0xFF2563EB) : const Color(0xFFEA580C),
                        width: 4.5,
                      ),
                    ),
                  )
                : null,
            child: InkWell(
              onTap: r != null
                  ? () => _showFlightDetailSheet(r)
                  : () => _confirmDeleteJobItem(k, flt, isTodo),
              onLongPress: isTodo ? null : () => _confirmDeleteJobItem(k, flt, false),
              child: Padding(
                padding: isTodo
                    ? const EdgeInsets.all(8)
                    : const EdgeInsets.symmetric(horizontal: 7, vertical: 6.5),
                child: isTodo
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(flt, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                                        if (statusStr.isNotEmpty) ...[
                                          const SizedBox(width: 6),
                                          _buildStatusBadge(statusStr),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                dayMon,
                                maxLines: 1,
                                softWrap: false,
                                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.black54),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: _buildZoneStandBadge(zone, stand, fontSize: 11.5),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                reg,
                                maxLines: 1,
                                softWrap: false,
                                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.black87),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: isIn ? const Color(0xFFDBEAFE) : const Color(0xFFFFEDD5),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      isIn ? 'IN/B' : 'OUT/B',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                        color: isIn ? const Color(0xFF1D4ED8) : const Color(0xFFC2410C),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  if (hasActual) ...[
                                    Text(
                                      '$schedLbl $std',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: const TextStyle(fontSize: 11, color: Colors.black87),
                                    ),
                                    const SizedBox(width: 12),
                                    Text(
                                      '$actLbl $atd',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF0D9488)),
                                    ),
                                  ] else
                                    Text(
                                      '$schedLbl $std · $estLbl $eta',
                                      maxLines: 1,
                                      softWrap: false,
                                      style: const TextStyle(fontSize: 11, color: Colors.black87),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                '$flt / $dd',
                                maxLines: 1,
                                softWrap: false,
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                              ),
                            ),
                          ),
                          if (statusStr.isNotEmpty) ...[
                            const SizedBox(height: 2.5),
                            _buildStatusBadge(statusStr, compact: true),
                          ],
                          const SizedBox(height: 2.5),
                          Text(
                            hasActual ? '$actLbl $atd' : '$estLbl $eta',
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: hasActual ? FontWeight.bold : FontWeight.w600,
                              color: hasActual ? const Color(0xFF0D9488) : Colors.black54,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: _buildZoneStandBadge(zone, stand, fontSize: 10.5, compact: true),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _kanbanColumn(
    String title,
    Color headerBg,
    List<String> keys,
    Map<String, Map<String, Map<String, dynamic>>> idx,
    bool isTodo, {
    bool Function(String)? matchTerm,
  }) {
    return Column(
      children: [
        Container(
          width: double.infinity,
          color: headerBg,
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 8),
          child: isTodo
              ? Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: _todoKeys.length < 2
                          ? null
                          : () {
                              setState(() {
                                _todoKeys.sort((a, b) => _compareKeysByDateTime(a, b, idx));
                              });
                              _savePrefs();
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('해야 할 일을 시간순으로 정렬했습니다.'),
                                  duration: Duration(seconds: 1),
                                ),
                              );
                            },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xBFFFFFFF),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: const Color(0xFF93C5FD)),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.schedule, size: 12, color: Color(0xFF00205B)),
                            SizedBox(width: 3),
                            Text('시간순', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFF00205B))),
                          ],
                        ),
                      ),
                    ),
                  ],
                )
              : Text(title, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
        ),
        if (isTodo)
          Container(
            width: double.infinity,
            color: const Color(0xFFEFF6FF),
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
            child: const Column(
              children: [
                Text(
                  '↕ 길게 눌러서 위·아래 순서 변경',
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: Color(0xFF1E40AF)),
                ),
                SizedBox(height: 1),
                Text(
                  '← 밀어서 삭제   ·   → 밀어서 완료',
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: Color(0xFF1E40AF)),
                ),
              ],
            ),
          ),
        Expanded(
          child: isTodo
              ? ReorderableListView.builder(
                  itemCount: keys.length,
                  onReorder: (oldIndex, newIndex) {
                    setState(() {
                      if (newIndex > oldIndex) newIndex--;
                      final reordered = [...keys];
                      final moved = reordered.removeAt(oldIndex);
                      reordered.insert(newIndex, moved);
                      if (matchTerm == null || _jobTermFilter == '전체') {
                        _todoKeys = reordered;
                      } else {
                        int ri = 0;
                        for (int idxAll = 0; idxAll < _todoKeys.length; idxAll++) {
                          if (matchTerm(_todoKeys[idxAll])) {
                            _todoKeys[idxAll] = reordered[ri++];
                          }
                        }
                      }
                    });
                    _savePrefs();
                  },
                  proxyDecorator: (child, index, animation) {
                    return Material(
                      elevation: 6,
                      borderRadius: BorderRadius.circular(8),
                      color: Colors.transparent,
                      child: child,
                    );
                  },
                  itemBuilder: (_, i) => _buildKanbanCard(keys[i], idx, true),
                )
              : ListView.builder(
                  itemCount: keys.length,
                  itemBuilder: (_, i) => _buildKanbanCard(keys[i], idx, false),
                ),
        ),
      ],
    );
  }

  // ===== TAB 2: 타임라인 =====
  Color _stageColor(_TaskStage s) {
    switch (s) {
      case _TaskStage.ready:
        return const Color(0xFF16A34A);
      case _TaskStage.active:
        return const Color(0xFFEA580C);
      case _TaskStage.waiting:
        return const Color(0xFF00205B);
      case _TaskStage.closed:
        return const Color(0xFF64748B);
      case _TaskStage.cancelled:
        return const Color(0xFFDC2626);
    }
  }

  String _stageText(_TaskStage s, String rawStatus) {
    switch (s) {
      case _TaskStage.ready:
        return '도착 · 작업 시작';
      case _TaskStage.active:
        return '${rawStatus.isEmpty ? '탑승준비' : rawStatus} · 지금 작업';
      case _TaskStage.waiting:
        return rawStatus.isEmpty ? '대기 중' : '$rawStatus · 대기';
      case _TaskStage.closed:
        return '출발 · 작업 불가';
      case _TaskStage.cancelled:
        return '결항 · 취소';
    }
  }

  Offset _standPinPos(String zone, int n) {
    if (zone == 'T1') {
      final c = n.clamp(1, 50);
      const t1Pins = <int, Offset>{
        1: Offset(0.790, 0.715),
        2: Offset(0.815, 0.745),
        3: Offset(0.840, 0.775),
        4: Offset(0.865, 0.805),
        5: Offset(0.880, 0.830),
        6: Offset(0.895, 0.855),
        7: Offset(0.908, 0.830),
        8: Offset(0.915, 0.798),
        9: Offset(0.868, 0.745),
        10: Offset(0.835, 0.695),
        11: Offset(0.792, 0.640),
        12: Offset(0.752, 0.480),
        13: Offset(0.764, 0.438),
        14: Offset(0.774, 0.395),
        15: Offset(0.786, 0.350),
        16: Offset(0.805, 0.282),
        17: Offset(0.816, 0.232),
        18: Offset(0.814, 0.192),
        19: Offset(0.796, 0.156),
        20: Offset(0.772, 0.154),
        21: Offset(0.752, 0.184),
        22: Offset(0.742, 0.238),
        23: Offset(0.728, 0.315),
        24: Offset(0.708, 0.405),
        25: Offset(0.675, 0.512),
        26: Offset(0.590, 0.494),
        27: Offset(0.500, 0.484),
        28: Offset(0.410, 0.494),
        29: Offset(0.325, 0.512),
        30: Offset(0.295, 0.445),
        31: Offset(0.224, 0.415),
        32: Offset(0.275, 0.355),
        33: Offset(0.258, 0.265),
        34: Offset(0.248, 0.184),
        35: Offset(0.225, 0.154),
        36: Offset(0.200, 0.158),
        37: Offset(0.206, 0.335),
        38: Offset(0.184, 0.205),
        39: Offset(0.194, 0.260),
        40: Offset(0.246, 0.482),
        41: Offset(0.228, 0.595),
        42: Offset(0.208, 0.640),
        43: Offset(0.165, 0.695),
        44: Offset(0.145, 0.725),
        45: Offset(0.125, 0.750),
        46: Offset(0.105, 0.775),
        47: Offset(0.085, 0.802),
        48: Offset(0.095, 0.832),
        49: Offset(0.108, 0.858),
        50: Offset(0.150, 0.822),
      };
      return t1Pins[c] ?? const Offset(0.50, 0.50);
    }

    if (zone == '탑승동') {
      final c = n.clamp(101, 132);
      const concoursePins = <int, Offset>{
        101: Offset(0.920, 0.490),
        102: Offset(0.875, 0.320),
        103: Offset(0.835, 0.660),
        104: Offset(0.835, 0.320),
        105: Offset(0.790, 0.660),
        106: Offset(0.790, 0.320),
        107: Offset(0.745, 0.660),
        108: Offset(0.745, 0.320),
        109: Offset(0.700, 0.660),
        110: Offset(0.700, 0.320),
        111: Offset(0.655, 0.660),
        112: Offset(0.655, 0.320),
        113: Offset(0.610, 0.660),
        114: Offset(0.610, 0.320),
        115: Offset(0.545, 0.680),
        116: Offset(0.545, 0.300),
        117: Offset(0.500, 0.680),
        118: Offset(0.500, 0.300),
        119: Offset(0.455, 0.680),
        120: Offset(0.455, 0.300),
        121: Offset(0.390, 0.660),
        122: Offset(0.390, 0.320),
        123: Offset(0.335, 0.660),
        124: Offset(0.335, 0.320),
        125: Offset(0.280, 0.660),
        126: Offset(0.280, 0.320),
        127: Offset(0.225, 0.660),
        128: Offset(0.225, 0.320),
        129: Offset(0.170, 0.660),
        130: Offset(0.170, 0.320),
        131: Offset(0.125, 0.640),
        132: Offset(0.080, 0.490),
      };
      return concoursePins[c] ?? const Offset(0.50, 0.49);
    }

    if (zone == 'T2') {
      final c = n.clamp(208, 291);

      const westSouthHead = <int, Offset>{
        208: Offset(0.730, 0.790),
        209: Offset(0.745, 0.825),
        210: Offset(0.760, 0.850),
        211: Offset(0.775, 0.865),
        212: Offset(0.790, 0.875),
        213: Offset(0.805, 0.875),
        214: Offset(0.820, 0.875),
        215: Offset(0.835, 0.865),
        216: Offset(0.855, 0.845),
        217: Offset(0.870, 0.800),
      };
      if (westSouthHead.containsKey(c)) return westSouthHead[c]!;

      if (c >= 218 && c <= 224) {
        final t = (c - 218) / 6.0;
        return Offset(0.860, 0.740 - t * 0.160);
      }
      if (c == 225) return const Offset(0.820, 0.550);
      if (c >= 226 && c <= 231) {
        final t = (c - 226) / 5.0;
        return Offset(0.860, 0.540 - t * 0.080);
      }

      if (c >= 232 && c <= 237) {
        final t = (c - 232) / 5.0;
        return Offset(0.860, 0.410 - t * 0.170);
      }

      const westNorthHead = <int, Offset>{
        238: Offset(0.855, 0.180),
        239: Offset(0.835, 0.150),
        240: Offset(0.805, 0.145),
        241: Offset(0.775, 0.165),
      };
      if (westNorthHead.containsKey(c)) return westNorthHead[c]!;

      if (c >= 242 && c <= 247) {
        final t = (c - 242) / 5.0;
        return Offset(0.760, 0.210 + t * 0.190);
      }

      if (c >= 248 && c <= 253) {
        final t = (c - 248) / 5.0;
        return Offset(0.700 - t * 0.400, 0.430);
      }

      if (c >= 254 && c <= 257) {
        final t = (c - 254) / 3.0;
        return Offset(0.240, 0.400 - t * 0.170);
      }

      const eastNorthHead = <int, Offset>{
        258: Offset(0.240, 0.190),
        259: Offset(0.225, 0.160),
        260: Offset(0.200, 0.145),
        261: Offset(0.175, 0.150),
        262: Offset(0.155, 0.170),
        263: Offset(0.145, 0.195),
        264: Offset(0.140, 0.220),
      };
      if (eastNorthHead.containsKey(c)) return eastNorthHead[c]!;

      if (c >= 265 && c <= 269) {
        final t = (c - 265) / 4.0;
        return Offset(0.140, 0.270 + t * 0.200);
      }

      if (c >= 270 && c <= 272) {
        return Offset(0.140, 0.490 + (c - 270) * 0.015);
      }
      if (c == 273) return const Offset(0.180, 0.540);
      if (c >= 274 && c <= 281) {
        final t = (c - 274) / 7.0;
        return Offset(0.140, 0.550 + t * 0.200);
      }

      const eastSouthHead = <int, Offset>{
        282: Offset(0.140, 0.785),
        283: Offset(0.145, 0.825),
        284: Offset(0.160, 0.855),
        285: Offset(0.175, 0.870),
        286: Offset(0.190, 0.875),
        287: Offset(0.205, 0.875),
        288: Offset(0.220, 0.875),
        289: Offset(0.235, 0.865),
        290: Offset(0.250, 0.840),
        291: Offset(0.270, 0.800),
      };
      return eastSouthHead[c] ?? const Offset(0.190, 0.820);
    }

    if (zone == '원격') {
      if (n < 500) {
        final c = n.clamp(301, 376);
        if (c <= 339) {
          final t = (c - 301) / 38.0;
          return Offset(0.12 + t * 0.32, 0.38);
        }
        final t = (c - 340) / 36.0;
        return Offset(0.12 + t * 0.32, 0.64);
      }
      final c = n.clamp(501, 558);
      if (c <= 529) {
        final t = (c - 501) / 28.0;
        return Offset(0.56 + t * 0.32, 0.38);
      }
      final t = (c - 530) / 28.0;
      return Offset(0.56 + t * 0.32, 0.64);
    }

    if (zone == '화물') {
      final c = n.clamp(601, 699);
      if (c <= 620) {
        final t = ((c - 601) / 15.0).clamp(0.0, 1.0);
        return Offset(0.55 + t * 0.35, 0.75);
      }
      if (c <= 639) {
        final t = ((c - 621) / 15.0).clamp(0.0, 1.0);
        return Offset(0.55 + t * 0.35, 0.50);
      }
      if (c <= 665) {
        final t = ((c - 641) / 14.0).clamp(0.0, 1.0);
        return Offset(0.10 + t * 0.35, 0.47);
      }
      final t = ((c - 671) / 12.0).clamp(0.0, 1.0);
      return Offset(0.10 + t * 0.35, 0.22);
    }
    return const Offset(0.50, 0.50);
  }

  static List<Offset> _corridorWaypoints(String zone, Offset p1, Offset p2) {
    if (zone == 'T2') {
      String side(Offset p) {
        if (p.dx >= 0.72) return 'W';
        if (p.dx <= 0.28) return 'E';
        return 'C';
      }

      final s1 = side(p1);
      final s2 = side(p2);
      const westSpineX = 0.810;
      const eastSpineX = 0.190;
      const centerSpineY = 0.455;

      if (s1 == s2) {
        if (s1 == 'C') return [p1, p2];
        final spineX = s1 == 'W' ? westSpineX : eastSpineX;
        if ((p1.dy - p2.dy).abs() < 0.06) return [p1, p2];
        return [
          p1,
          Offset(spineX, p1.dy.clamp(0.17, 0.84)),
          Offset(spineX, p2.dy.clamp(0.17, 0.84)),
          p2,
        ];
      }

      final pts = <Offset>[p1];
      if (s1 == 'W') {
        final nearJunction = p1.dx <= 0.765 && p1.dy >= 0.38 && p1.dy <= 0.48;
        if (!nearJunction) {
          pts.add(Offset(westSpineX, p1.dy.clamp(0.17, 0.84)));
          pts.add(const Offset(westSpineX, centerSpineY));
        } else {
          pts.add(const Offset(0.765, centerSpineY));
        }
      } else if (s1 == 'E') {
        final nearJunction = p1.dx >= 0.235 && p1.dy >= 0.38 && p1.dy <= 0.48;
        if (!nearJunction) {
          pts.add(Offset(eastSpineX, p1.dy.clamp(0.17, 0.84)));
          pts.add(const Offset(eastSpineX, centerSpineY));
        } else {
          pts.add(const Offset(0.235, centerSpineY));
        }
      } else {
        pts.add(Offset(p1.dx, centerSpineY));
      }

      if (s2 == 'W') {
        final nearJunction = p2.dx <= 0.765 && p2.dy >= 0.38 && p2.dy <= 0.48;
        if (!nearJunction) {
          pts.add(const Offset(westSpineX, centerSpineY));
          pts.add(Offset(westSpineX, p2.dy.clamp(0.17, 0.84)));
        } else {
          pts.add(const Offset(0.765, centerSpineY));
        }
      } else if (s2 == 'E') {
        final nearJunction = p2.dx >= 0.235 && p2.dy >= 0.38 && p2.dy <= 0.48;
        if (!nearJunction) {
          pts.add(const Offset(eastSpineX, centerSpineY));
          pts.add(Offset(eastSpineX, p2.dy.clamp(0.17, 0.84)));
        } else {
          pts.add(const Offset(0.235, centerSpineY));
        }
      } else {
        pts.add(Offset(p2.dx, centerSpineY));
      }
      pts.add(p2);
      return pts;
    }

    if (zone == 'T1') {
      String part(Offset p) {
        if (p.dx <= 0.315 && p.dy < 0.505) return 'WP';
        if (p.dx <= 0.315) return 'WW';
        if (p.dx >= 0.685 && p.dy < 0.505) return 'EP';
        if (p.dx >= 0.685) return 'EW';
        return 'C';
      }

      final r1 = part(p1);
      final r2 = part(p2);
      if (r1 == r2) return [p1, p2];

      const westHub = Offset(0.275, 0.545);
      const centerHub = Offset(0.500, 0.530);
      const eastHub = Offset(0.725, 0.545);

      Offset projectPierSpine(Offset p, bool isWest) {
        final t = ((p.dy - 0.195) / 0.350).clamp(0.0, 1.0);
        return isWest
            ? Offset(0.225 + t * 0.050, 0.195 + t * 0.350)
            : Offset(0.775 - t * 0.050, 0.195 + t * 0.350);
      }

      final pts = <Offset>[p1];
      if (r1 == 'WP') {
        pts.add(projectPierSpine(p1, true));
        pts.add(westHub);
      } else if (r1 == 'WW') {
        pts.add(westHub);
      } else if (r1 == 'EP') {
        pts.add(projectPierSpine(p1, false));
        pts.add(eastHub);
      } else if (r1 == 'EW') {
        pts.add(eastHub);
      } else {
        pts.add(Offset(p1.dx, 0.530));
      }

      final leftSide1 = r1 == 'WP' || r1 == 'WW';
      final leftSide2 = r2 == 'WP' || r2 == 'WW';
      final rightSide1 = r1 == 'EP' || r1 == 'EW';
      final rightSide2 = r2 == 'EP' || r2 == 'EW';

      if ((leftSide1 && rightSide2) || (rightSide1 && leftSide2)) {
        pts.add(centerHub);
      }

      if (r2 == 'WP') {
        pts.add(westHub);
        pts.add(projectPierSpine(p2, true));
      } else if (r2 == 'WW') {
        pts.add(westHub);
      } else if (r2 == 'EP') {
        pts.add(eastHub);
        pts.add(projectPierSpine(p2, false));
      } else if (r2 == 'EW') {
        pts.add(eastHub);
      } else {
        pts.add(Offset(p2.dx, 0.530));
      }

      pts.add(p2);
      return pts;
    }

    if (zone == '탑승동') {
      const midY = 0.490;
      if ((p1.dy - p2.dy).abs() > 0.12 || (p1.dx - p2.dx).abs() > 0.15) {
        return [p1, Offset(p1.dx, midY), Offset(p2.dx, midY), p2];
      }
      return [p1, p2];
    }

    if (zone == '화물') {
      final isApron2A = p1.dx < 0.50;
      final isApron2B = p2.dx < 0.50;
      final ySpine1 = isApron2A ? 0.345 : 0.625;
      final ySpine2 = isApron2B ? 0.345 : 0.625;

      if (isApron2A == isApron2B) {
        if ((p1.dy - p2.dy).abs() < 0.08) return [p1, p2];
        return [p1, Offset(p1.dx, ySpine1), Offset(p2.dx, ySpine1), p2];
      }
      return [
        p1,
        Offset(p1.dx, ySpine1),
        Offset(0.50, ySpine1),
        Offset(0.50, ySpine2),
        Offset(p2.dx, ySpine2),
        p2,
      ];
    }

    return [p1, p2];
  }

  (int meters, int walkMins) _estimateWalkDistance(String zone, int n1, int n2) {
    if (n1 == 0 || n2 == 0) return (0, 0);
    if (n1 == n2) return (0, 0);
    final p1 = _standPinPos(zone, n1);
    final p2 = _standPinPos(zone, n2);
    final path = _corridorWaypoints(zone, p1, p2);

    double scaleX = 1000.0;
    double scaleY = 1000.0;
    if (zone == 'T2') {
      scaleX = 1260.0;
      scaleY = 1260.0;
    } else if (zone == 'T1') {
      scaleX = 1280.0;
      scaleY = 1050.0;
    } else if (zone == '탑승동') {
      scaleX = 1080.0;
      scaleY = 220.0;
    } else if (zone == '화물') {
      scaleX = 1650.0;
      scaleY = 850.0;
    } else if (zone == '원격') {
      scaleX = 1400.0;
      scaleY = 800.0;
    }

    double totalMeters = 0.0;
    for (int i = 0; i < path.length - 1; i++) {
      final dx = (path[i + 1].dx - path[i].dx) * scaleX;
      final dy = (path[i + 1].dy - path[i].dy) * scaleY;
      totalMeters += math.sqrt(dx * dx + dy * dy);
    }

    final roundedM = ((totalMeters / 10).round() * 10).clamp(30, 3500);
    final mins = (roundedM / 75.0).ceil().clamp(1, 60);
    return (roundedM, mins);
  }

  Widget _buildTerminalMiniMap(
    String mapZone,
    List<String> keys,
    Map<String, Map<String, Map<String, dynamic>>> idx,
  ) {
    final pins = <_PinPoint>[];
    for (int i = 0; i < keys.length; i++) {
      final r = _findRecordForKey(keys[i], idx);
      if (r == null) continue;
      if (_getStandZone(r) != mapZone) continue;
      final standStr = (r['주기장'] ?? '').toString().trim();
      final digits = standStr.replaceAll(RegExp(r'[^0-9]'), '');
      final n = int.tryParse(digits) ?? 0;
      if (n == 0) continue;

      final pos = _standPinPos(mapZone, n);
      double xr = pos.dx;
      double yr = pos.dy;

      for (final prev in pins) {
        if ((prev.xRatio - xr).abs() < 0.035 && (prev.yRatio - yr).abs() < 0.055) {
          if (mapZone == 'T2' && (xr <= 0.25 || xr >= 0.75)) {
            yr = (yr + (prev.yRatio < 0.50 ? 0.055 : -0.055)).clamp(0.14, 0.88);
          } else if (mapZone == '화물') {
            xr = (xr + (prev.xRatio < 0.50 ? 0.032 : -0.032)).clamp(0.08, 0.92);
          } else {
            yr = (yr + (prev.yRatio < 0.52 ? 0.08 : -0.08)).clamp(0.14, 0.86);
          }
        }
      }
      final stage = _getTaskStage(r);
      pins.add(_PinPoint(i + 1, standStr, xr, yr, pos.dx, pos.dy, _stageColor(stage)));
    }

    final routePreview = pins.isEmpty
        ? '이 구역에 배정된 주기장이 없습니다.'
        : pins.map((p) => '${p.order}) ${p.stand}번').join('  →  ');

    final double mapHeight = switch (mapZone) {
      'T2' => 195.0,
      'T1' => 190.0,
      '화물' => 170.0,
      _ => 136.0,
    };

    return Container(
      margin: const EdgeInsets.fromLTRB(10, 6, 10, 4),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '🗺 $mapZone 상세 배치도',
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
              ),
              const Spacer(),
              const Text('● 도착  ', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF16A34A))),
              const Text('● 탑승준비  ', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFFEA580C))),
              const Text('● 대기', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF00205B))),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            width: double.infinity,
            height: mapHeight,
            child: CustomPaint(
              painter: _TerminalMiniMapPainter(mapZone, pins),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '이동 순서: $routePreview',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF334155)),
          ),
        ],
      ),
    );
  }

  Widget _buildTimelineTab() {
    final idx = _buildKeyIndexes();

    final todoZoneCounts = <String, int>{'T1': 0, '탑승동': 0, 'T2': 0, '원격': 0, '화물': 0};
    for (final k in _todoKeys) {
      final r = _findRecordForKey(k, idx);
      if (r != null) {
        final z = _getStandZone(r);
        if (todoZoneCounts.containsKey(z)) {
          todoZoneCounts[z] = todoZoneCounts[z]! + 1;
        }
      }
    }

    final zoneFiltered = _todoKeys.where((k) {
      if (_jobTermFilter == '전체') return true;
      final r = _findRecordForKey(k, idx);
      return r == null || _getStandZone(r) == _jobTermFilter;
    }).toList();

    int nowCount = 0;
    int waitCount = 0;
    int closedCount = 0;
    for (final k in zoneFiltered) {
      final st = _getTaskStage(_findRecordForKey(k, idx));
      if (st == _TaskStage.ready || st == _TaskStage.active) {
        nowCount++;
      } else if (st == _TaskStage.waiting) {
        waitCount++;
      } else {
        closedCount++;
      }
    }

    final displayKeys = zoneFiltered.where((k) {
      if (_timelineStageFilter == '전체') return true;
      final st = _getTaskStage(_findRecordForKey(k, idx));
      if (_timelineStageFilter == '지금작업') return st == _TaskStage.ready || st == _TaskStage.active;
      if (_timelineStageFilter == '대기') return st == _TaskStage.waiting;
      if (_timelineStageFilter == '마감') return st == _TaskStage.closed || st == _TaskStage.cancelled;
      return true;
    }).toList();

    String mapZone = _jobTermFilter;
    if (mapZone == '전체') {
      String bestZone = 'T1';
      int bestCnt = -1;
      for (final entry in todoZoneCounts.entries) {
        if (entry.value > bestCnt) {
          bestCnt = entry.value;
          bestZone = entry.key;
        }
      }
      mapZone = bestZone;
    }

    return Column(
      children: [
        Container(
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      value: _jobTermFilter,
                      isExpanded: true,
                      isDense: true,
                      decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8), border: OutlineInputBorder()),
                      items: _buildZoneDropdownItems(todoZoneCounts, _todoKeys.length),
                      onChanged: (v) => setState(() => _jobTermFilter = v ?? '전체'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton.icon(
                    onPressed: () => setState(() => _tabIndex = 1),
                    icon: const Icon(Icons.view_column, size: 16),
                    label: const Text('MY JOB', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFE2E8F0),
                      foregroundColor: const Color(0xFF00205B),
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _stageChip('전체', '전체 (${zoneFiltered.length})', const Color(0xFF00205B)),
                    const SizedBox(width: 6),
                    _stageChip('지금작업', '🟢/🟠 지금 작업 ($nowCount)', const Color(0xFF16A34A)),
                    const SizedBox(width: 6),
                    _stageChip('대기', '⏳ 대기 ($waitCount)', const Color(0xFF0369A1)),
                    const SizedBox(width: 6),
                    _stageChip('마감', '⚫ 출발·결항 ($closedCount)', const Color(0xFF64748B)),
                  ],
                ),
              ),
            ],
          ),
        ),
        _buildTerminalMiniMap(mapZone, displayKeys, idx),
        Expanded(
          child: displayKeys.isEmpty
              ? const Center(
                  child: Text(
                    '남은 작업이 없습니다.\nMY JOB에서 편명을 추가하거나 CSV를 불러와 주세요.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.black54, fontSize: 13),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(10, 4, 10, 20),
                  itemCount: displayKeys.length,
                  itemBuilder: (_, i) {
                    final k = displayKeys[i];
                    final r = _findRecordForKey(k, idx);
                    final keyParts = k.split(':');
                    final flt = r != null ? '${r['편명']}' : keyParts.last;
                    final eff = r != null ? _getEffectiveDateTime(r) : const _EffectiveDT('', '-', '', '');
                    final dayMon = r != null ? _fmtDayMon(r) : _fmtDayMonFromKey(k);
                    final isIn = r != null
                        ? (r['구분'] == 'INBOUND')
                        : (keyParts.length == 3 && keyParts[1] == 'INBOUND');
                    final stand = r != null ? '${r['주기장'] ?? '-'}' : '-';
                    final subWing = r != null ? _getSubWingLabel(r) : '-';
                    final rawStatus = r != null ? (r['현황'] ?? '').toString().trim() : '';
                    final stage = _getTaskStage(r);
                    final stageCol = _stageColor(stage);
                    final regRaw = r != null ? (r['등록기호'] ?? '').toString().trim() : '';
                    final route = r != null ? '${r['출발지']}-${r['도착지']}' : '-';

                    String? transitionText;
                    Color transitionColor = const Color(0xFF475569);
                    if (i < displayKeys.length - 1) {
                      final nextR = _findRecordForKey(displayKeys[i + 1], idx);
                      if (r != null && nextR != null) {
                        final curZone = _getStandZone(r);
                        final nextZone = _getStandZone(nextR);
                        final curStand = (r['주기장'] ?? '').toString().trim();
                        final nextStand = (nextR['주기장'] ?? '').toString().trim();
                        final curNum = int.tryParse(curStand.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
                        final nextNum = int.tryParse(nextStand.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
                        final curWing = _getSubWingLabel(r);
                        final nextWing = _getSubWingLabel(nextR);

                        final curEff = _getEffectiveDateTime(r);
                        final nextEff = _getEffectiveDateTime(nextR);
                        String gapStr = '';
                        final dt1 = _toEffDateTimeObj(curEff);
                        final dt2 = _toEffDateTimeObj(nextEff);
                        if (dt1 != null && dt2 != null) {
                          final diff = dt2.difference(dt1).inMinutes;
                          if (diff == 0) {
                            gapStr = ' · ⚠️ 동시(0분)';
                            transitionColor = const Color(0xFFDC2626);
                          } else if (diff > 0) {
                            gapStr = ' · +$diff분';
                          } else {
                            gapStr = ' · $diff분';
                          }
                        }

                        if (curStand.isNotEmpty && curStand == nextStand) {
                          transitionText = '동일 주기장 ($curStand번)$gapStr';
                          if (transitionColor != const Color(0xFFDC2626)) {
                            transitionColor = const Color(0xFF0D9488);
                          }
                        } else if (curZone != nextZone) {
                          transitionText = '🚌 구역 이동: $curZone → $nextZone ($nextStand번)$gapStr';
                          transitionColor = const Color(0xFFEA580C);
                        } else {
                          final (meters, walkMins) = _estimateWalkDistance(curZone, curNum, nextNum);
                          final distStr = meters > 0
                              ? ((curZone == '원격' || curZone == '화물')
                                  ? ' · 약 ${meters}m'
                                  : ' · 약 ${meters}m (도보 $walkMins분)')
                              : '';
                          final moveIcon = (curZone == '원격' || curZone == '화물') ? '🚐' : '🚶';
                          if (curWing != nextWing) {
                            transitionText = '$moveIcon $curWing → $nextWing ($curStand → $nextStand번$distStr)$gapStr';
                            if (transitionColor != const Color(0xFFDC2626)) {
                              transitionColor = const Color(0xFF1D4ED8);
                            }
                          } else {
                            transitionText = '$moveIcon $curWing 내 이동 ($curStand → $nextStand번$distStr)$gapStr';
                          }
                        }
                      }
                    }

                    final dimmed = stage == _TaskStage.closed || stage == _TaskStage.cancelled;

                    return Column(
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: 30,
                              child: Column(
                                children: [
                                  Container(
                                    width: 26,
                                    height: 26,
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: stageCol,
                                      shape: BoxShape.circle,
                                    ),
                                    child: Text(
                                      '${i + 1}',
                                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Card(
                                color: dimmed
                                    ? const Color(0xFFF8FAFC)
                                    : (isIn ? const Color(0xFFF0F9FF) : const Color(0xFFFFFBEB)),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  side: BorderSide(
                                    color: (stage == _TaskStage.ready || stage == _TaskStage.active)
                                        ? stageCol
                                        : const Color(0xFFCBD5E1),
                                    width: (stage == _TaskStage.ready || stage == _TaskStage.active) ? 1.5 : 0.8,
                                  ),
                                ),
                                margin: const EdgeInsets.symmetric(vertical: 2),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(10),
                                  onTap: r != null
                                      ? () => _showFlightDetailSheet(r)
                                      : () => _confirmDeleteJobItem(k, flt, true),
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Text(
                                                    eff.hhmm,
                                                    style: TextStyle(
                                                      fontSize: 15,
                                                      fontWeight: FontWeight.bold,
                                                      color: dimmed ? Colors.black45 : const Color(0xFF00205B),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                                    decoration: BoxDecoration(
                                                      color: isIn ? const Color(0xFFDBEAFE) : const Color(0xFFFFEDD5),
                                                      borderRadius: BorderRadius.circular(4),
                                                    ),
                                                    child: Text(
                                                      isIn ? 'IN/B' : 'OUT/B',
                                                      style: TextStyle(
                                                        fontSize: 10,
                                                        fontWeight: FontWeight.bold,
                                                        color: isIn ? const Color(0xFF1D4ED8) : const Color(0xFFC2410C),
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Expanded(
                                                    child: Container(
                                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                      decoration: BoxDecoration(
                                                        color: stageCol,
                                                        borderRadius: BorderRadius.circular(5),
                                                      ),
                                                      child: Text(
                                                        _stageText(stage, rawStatus),
                                                        maxLines: 1,
                                                        overflow: TextOverflow.ellipsis,
                                                        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 4),
                                              Row(
                                                children: [
                                                  Text(
                                                    '$subWing · 주기장 $stand',
                                                    style: TextStyle(
                                                      fontSize: 13,
                                                      fontWeight: FontWeight.bold,
                                                      color: dimmed ? Colors.black54 : const Color(0xFF00205B),
                                                    ),
                                                  ),
                                                  const Spacer(),
                                                  Text(
                                                    dayMon,
                                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.black54),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                '$flt  ·  $route${regRaw.isNotEmpty ? '  ·  $regRaw' : ''}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w600,
                                                  color: dimmed ? Colors.black45 : Colors.black87,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        ElevatedButton(
                                          onPressed: () {
                                            setState(() {
                                              _todoKeys.remove(k);
                                              if (!_doneKeys.contains(k)) _doneKeys.insert(0, k);
                                            });
                                            _savePrefs();
                                          },
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor: dimmed ? const Color(0xFF64748B) : Colors.teal,
                                            foregroundColor: Colors.white,
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                            minimumSize: const Size(52, 34),
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                          ),
                                          child: const Text('완료', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (transitionText != null)
                          Padding(
                            padding: const EdgeInsets.only(left: 14, top: 2, bottom: 2),
                            child: Row(
                              children: [
                                const SizedBox(
                                  width: 24,
                                  child: Icon(Icons.arrow_downward, size: 16, color: Color(0xFF94A3B8)),
                                ),
                                Expanded(
                                  child: Text(
                                    transitionText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: transitionColor),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _stageChip(String value, String label, Color color) {
    final selected = _timelineStageFilter == value;
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.bold,
          color: selected ? Colors.white : color,
        ),
      ),
      selected: selected,
      selectedColor: color,
      backgroundColor: const Color(0xFFF8FAFC),
      side: BorderSide(color: selected ? color : const Color(0xFFCBD5E1)),
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      onSelected: (_) => setState(() => _timelineStageFilter = value),
    );
  }

  // ===== TAB 3: 주기장 =====
  int _compareStandNames(String a, String b) {
    final na = int.tryParse(a.replaceAll(RegExp(r'[^0-9]'), '')) ?? 99999;
    final nb = int.tryParse(b.replaceAll(RegExp(r'[^0-9]'), '')) ?? 99999;
    if (na != nb) return na.compareTo(nb);
    return a.compareTo(b);
  }

  Widget _buildApronTab() {
    final now = DateTime.now();
    final fromDt = now.subtract(const Duration(hours: 6));
    final toDt = now.add(const Duration(hours: 6));
    final minKey = '${fromDt.year}${fromDt.month.toString().padLeft(2, '0')}${fromDt.day.toString().padLeft(2, '0')} ${fromDt.hour.toString().padLeft(2, '0')}';
    final maxKey = '${toDt.year}${toDt.month.toString().padLeft(2, '0')}${toDt.day.toString().padLeft(2, '0')} ${toDt.hour.toString().padLeft(2, '0')}';

    const zoneOrder = ['T1', '탑승동', 'T2', '원격', '화물'];
    final standsByZone = <String, Set<String>>{
      for (final z in zoneOrder) z: <String>{},
    };
    final count6hByStand = <String, int>{};
    final selectedFlights = <Map<String, dynamic>>[];
    String selectedZone = '';

    for (final r in _allRecords) {
      if (!_includeCs && r['_is_cs'] == true) continue;
      final st = (r['주기장'] ?? '').toString().trim().toUpperCase();
      if (st.isEmpty || st == '-') continue;
      final zone = _getStandZone(r);
      if (standsByZone.containsKey(zone)) {
        standsByZone[zone]!.add(st);
      }

      final eff = _getEffectiveDateTime(r);
      final in6h = eff.dh.isNotEmpty && eff.dh.compareTo(minKey) >= 0 && eff.dh.compareTo(maxKey) <= 0;
      if (in6h) {
        count6hByStand[st] = (count6hByStand[st] ?? 0) + 1;
        if (_selectedApronStand.isNotEmpty && st == _selectedApronStand.toUpperCase()) {
          selectedFlights.add(r);
          if (selectedZone.isEmpty) selectedZone = zone;
        }
      } else if (_selectedApronStand.isNotEmpty && st == _selectedApronStand.toUpperCase() && selectedZone.isEmpty) {
        selectedZone = zone;
      }
    }

    selectedFlights.sort((a, b) => _getEffectiveDateTime(a).sortKey.compareTo(_getEffectiveDateTime(b).sortKey));

    final idx = _buildKeyIndexes();
    final myJobStands = <String>{};
    for (final k in _todoKeys) {
      final r = _findRecordForKey(k, idx);
      if (r != null) {
        final st = (r['주기장'] ?? '').toString().trim().toUpperCase();
        if (st.isNotEmpty && st != '-') myJobStands.add(st);
      }
    }

    return Column(
      children: [
        if (_selectedApronStand.isEmpty)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFFEFF6FF),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFF93C5FD)),
            ),
            child: const Text(
              '📍 아래 구역에서 주기장을 터치하면 현재 시각 기준 -6시간 ~ +6시간 출·도착 현황이 여기에 표시됩니다.',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
            ),
          )
        else
          Expanded(
            flex: 5,
            child: Container(
              margin: const EdgeInsets.fromLTRB(10, 8, 10, 4),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFF00205B), width: 1.5),
              ),
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
                    decoration: const BoxDecoration(
                      color: Color(0xFF00205B),
                      borderRadius: BorderRadius.vertical(top: Radius.circular(8)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '📍 ${selectedZone.isEmpty ? '' : '$selectedZone · '}주기장 $_selectedApronStand (-6h ~ +6h · ${selectedFlights.length}편)',
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        InkWell(
                          onTap: () => setState(() => _selectedApronStand = ''),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            child: Text('닫기 ✕', style: TextStyle(color: Color(0xFF93C5FD), fontWeight: FontWeight.bold, fontSize: 12)),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: selectedFlights.isEmpty
                        ? Center(
                            child: Text(
                              '주기장 $_selectedApronStand에 -6시간 ~ +6시간 운항편이 없습니다.',
                              style: const TextStyle(color: Colors.black54, fontSize: 12),
                            ),
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.all(6),
                            itemCount: selectedFlights.length,
                            itemBuilder: (_, i) {
                              final r = selectedFlights[i];
                              final isIn = r['구분'] == 'INBOUND';
                              final eff = _getEffectiveDateTime(r);
                              final statusStr = (r['현황'] ?? '').toString().trim();
                              final isCancel = statusStr.contains('결항');
                              final inMyJob = _isInMyJob(r);
                              final key = _rowKey(r);
                              final regRaw = (r['등록기호'] ?? '').toString().trim();
                              final std = _fmtHHMM(r['STD/A']);
                              final atdRaw = (r['ATD/A'] ?? '').toString().trim();
                              final eta = atdRaw.isNotEmpty ? '-' : _fmtHHMM(r['ETD/A']);
                              final actLbl = isIn ? 'ATA' : 'ATD';
                              final estLbl = isIn ? 'ETA' : 'ETD';
                              final schedLbl = isIn ? 'STA' : 'STD';

                              return Card(
                                color: isCancel
                                    ? const Color(0xFFFEF2F2)
                                    : (isIn ? const Color(0xFFF0F9FF) : const Color(0xFFFFFBEB)),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  side: inMyJob
                                      ? const BorderSide(color: Colors.teal, width: 1.5)
                                      : const BorderSide(color: Color(0xFFE2E8F0), width: 0.8),
                                ),
                                margin: const EdgeInsets.symmetric(vertical: 2.5),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () => _showFlightDetailSheet(r),
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Text(
                                                    eff.hhmm,
                                                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    isIn ? 'IN/B' : 'OUT/B',
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      fontWeight: FontWeight.bold,
                                                      color: isIn ? Colors.blue.shade800 : Colors.orange.shade900,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text('${r['편명']}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5)),
                                                  if (statusStr.isNotEmpty) ...[
                                                    const SizedBox(width: 6),
                                                    _buildStatusBadge(statusStr),
                                                  ],
                                                  if (inMyJob) ...[
                                                    const SizedBox(width: 5),
                                                    Container(
                                                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                                      decoration: BoxDecoration(color: Colors.teal, borderRadius: BorderRadius.circular(4)),
                                                      child: const Text('MY', style: TextStyle(color: Colors.white, fontSize: 9.5, fontWeight: FontWeight.bold)),
                                                    ),
                                                  ],
                                                ],
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                '${r['출발지']}-${r['도착지']}${regRaw.isNotEmpty ? ' · $regRaw' : ''}  |  '
                                                '$schedLbl $std · ${atdRaw.isNotEmpty ? '$actLbl ${_fmtHHMM(atdRaw)}' : '$estLbl $eta'}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(fontSize: 11, color: Colors.black87),
                                              ),
                                            ],
                                          ),
                                        ),
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          icon: Icon(
                                            inMyJob ? Icons.check_circle : Icons.add_circle_outline,
                                            size: 20,
                                            color: inMyJob ? Colors.teal : const Color(0xFF00205B),
                                          ),
                                          onPressed: () {
                                            setState(() {
                                              if (inMyJob) {
                                                _removeFromMyJob(r);
                                              } else {
                                                _todoKeys.add(key);
                                              }
                                            });
                                            _savePrefs();
                                          },
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          ),

        Expanded(
          flex: _selectedApronStand.isEmpty ? 1 : 6,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 16),
            children: zoneOrder.map((zone) {
              final stands = standsByZone[zone]!.toList()..sort(_compareStandNames);
              final activeTotal = stands.fold<int>(0, (sum, st) => sum + (count6hByStand[st] ?? 0));

              return Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFF00205B), width: 1.4),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF00205B),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            zone,
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '주기장 ${stands.length}개 · 6h 운항 $activeTotal편',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF475569)),
                        ),
                        const Spacer(),
                        if (myJobStands.any(stands.contains))
                          const Text('★ MY JOB 포함', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFFEA580C))),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (stands.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 6),
                        child: Text('배정된 주기장이 없습니다.', style: TextStyle(fontSize: 12, color: Colors.black45)),
                      )
                    else
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: stands.map((st) {
                          final cnt = count6hByStand[st] ?? 0;
                          final isSelected = _selectedApronStand.toUpperCase() == st;
                          final isMyJob = myJobStands.contains(st);

                          Color bg;
                          Color fg;
                          Color borderCol;
                          if (isSelected) {
                            bg = const Color(0xFF00205B);
                            fg = Colors.white;
                            borderCol = const Color(0xFF00205B);
                          } else if (cnt > 0) {
                            bg = const Color(0xFFEFF6FF);
                            fg = const Color(0xFF00205B);
                            borderCol = isMyJob ? const Color(0xFFEA580C) : const Color(0xFF93C5FD);
                          } else {
                            bg = const Color(0xFFF8FAFC);
                            fg = const Color(0xFF94A3B8);
                            borderCol = isMyJob ? const Color(0xFFEA580C) : const Color(0xFFE2E8F0);
                          }

                          return InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => setState(() {
                              _selectedApronStand = isSelected ? '' : st;
                            }),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                              decoration: BoxDecoration(
                                color: bg,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: borderCol, width: (isMyJob && !isSelected) ? 1.5 : 1.0),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (isMyJob) ...[
                                    Text(
                                      '★',
                                      style: TextStyle(
                                        fontSize: 10,
                                        color: isSelected ? Colors.amberAccent : const Color(0xFFEA580C),
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                  ],
                                  Text(
                                    st,
                                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: fg),
                                  ),
                                  if (cnt > 0) ...[
                                    const SizedBox(width: 3),
                                    Text(
                                      '($cnt)',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                        color: isSelected ? const Color(0xFFBFDBFE) : const Color(0xFF2563EB),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                  ],
                ),
              );
            }).toList(),
          ),
        ),
      ],
    );
  }

  // ===== TAB 4: 설정 =====
  Widget _buildSettingsTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('기본 고정 항공사 필터 (쉼표 구분)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _fixedAlCtrl,
                decoration: const InputDecoration(hintText: '예: KE, OZ (비워두면 전체 표시)', isDense: true, border: OutlineInputBorder()),
              ),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              onPressed: () {
                setState(() => _fixedAirlines = _fixedAlCtrl.text.trim().toUpperCase());
                _savePrefs();
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('기본 항공사 설정이 저장되었습니다.')));
              },
              child: const Text('저장'),
            ),
          ],
        ),
        SwitchListTile(
          title: const Text('전체 운항에서 고정 항공사 필터 적용'),
          value: _useFixedAirlines,
          onChanged: (v) {
            setState(() => _useFixedAirlines = v);
            _savePrefs();
          },
        ),
        SwitchListTile(
          title: const Text('전체 운항에서 코드쉐어 편명 포함'),
          value: _includeCs,
          onChanged: (v) {
            setState(() => _includeCs = v);
            _savePrefs();
          },
        ),
        ListTile(
          title: const Text('MY JOB 상태 알림'),
          subtitle: Text(
            _alarmSummaryText(),
            style: TextStyle(
              fontSize: 12,
              color: _alarmEnabled ? const Color(0xFF00205B) : Colors.black54,
            ),
          ),
          onTap: () => _showAlarmSettingsSheet(turningOn: !_alarmEnabled),
          trailing: Switch(
            value: _alarmEnabled,
            onChanged: (v) async {
              if (v) {
                await _showAlarmSettingsSheet(turningOn: true);
              } else {
                setState(() => _alarmEnabled = false);
                await _savePrefs();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('MY JOB 상태 알림이 꺼졌습니다.'),
                      duration: Duration(seconds: 1),
                    ),
                  );
                }
              }
            },
          ),
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.copy, color: Color(0xFF00205B)),
          title: const Text('MY JOB 작업 현황 카톡 공유용 복사'),
          subtitle: const Text('완료한 일과 남은 일 목록을 텍스트로 복사'),
          onTap: () {
            final idx = _buildKeyIndexes();
            String fmtJob(String k) {
              final r = _findRecordForKey(k, idx);
              if (r == null) return k;
              final eff = _getEffectiveDateTime(r);
              final ioTag = r['구분'] == 'INBOUND' ? 'IN' : 'OUT';
              return '${r['편명']}($ioTag ${_fmtDayMon(r)} ${eff.hhmm} ${_getStandZone(r)} ${r['주기장'] ?? '-'})';
            }
            final sortedDone = [..._doneKeys]..sort((a, b) => _compareKeysByDateTime(a, b, idx));
            final summary = '[AirPulse MY JOB 현황]\n'
                '✅ 완료 (${sortedDone.length}편): ${sortedDone.map(fmtJob).join(', ')}\n'
                '⏳ 남은 일 (${_todoKeys.length}편): ${_todoKeys.map(fmtJob).join(', ')}';
            Clipboard.setData(ClipboardData(text: summary));
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('작업 현황이 클립보드에 복사되었습니다.')));
          },
        ),
        ListTile(
          leading: const Icon(Icons.delete_sweep, color: Colors.red),
          title: const Text('MY JOB 완료한 일 모두 비우기'),
          onTap: () {
            setState(() => _doneKeys.clear());
            _savePrefs();
          },
        ),
        ListTile(
          leading: const Icon(Icons.restart_alt, color: Colors.red),
          title: const Text('MY JOB 전체 초기화 (해야 할 일 + 완료한 일)'),
          onTap: () {
            setState(() {
              _todoKeys.clear();
              _doneKeys.clear();
            });
            _savePrefs();
          },
        ),
        const Divider(),
        ListTile(
          leading: Icon(
            _flexibleDownloaded ? Icons.install_mobile : Icons.system_update,
            color: _flexibleDownloaded ? Colors.teal : const Color(0xFF00205B),
          ),
          title: Text(_flexibleDownloaded ? '다운로드된 업데이트 지금 설치' : '앱 업데이트 확인'),
          subtitle: const Text('현재 버전 v$_appVersionName (빌드 $_appBuildNumber) · Google Play'),
          onTap: () async {
            if (_flexibleDownloaded) {
              try {
                await InAppUpdate.completeFlexibleUpdate();
              } catch (_) {}
            } else {
              await _checkForInAppUpdate(manual: true);
            }
          },
        ),
        const Divider(),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFCBD5E1)),
          ),
          child: const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '데이터 출처 및 안내',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF00205B)),
              ),
              SizedBox(height: 4),
              Text(
                '• 데이터 출처: 공공데이터포털(www.data.go.kr) · 인천국제공항공사 운항정보\n'
                '• 본 앱은 인천국제공항공사 및 정부 기관을 대표하거나 제휴한 공식 앱이 아니며, 현장 업무 참고용 정보를 제공합니다.',
                style: TextStyle(fontSize: 11, color: Color(0xFF475569), height: 1.4),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _TerminalMiniMapPainter extends CustomPainter {
  final String zone;
  final List<_PinPoint> pins;

  _TerminalMiniMapPainter(this.zone, this.pins);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final bgPaint = Paint()..color = const Color(0xFFF1F5F9);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, w, h), const Radius.circular(8)),
      bgPaint,
    );

    final bldPaint = Paint()..color = const Color(0xFFCBD5E1);
    final linePaint = Paint()
      ..color = const Color(0xFF94A3B8)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;

    if (zone == 'T1') {
      final path = Path()
        ..moveTo(w * 0.115, h * 0.855)
        ..lineTo(w * 0.095, h * 0.800)
        ..lineTo(w * 0.240, h * 0.555)
        ..lineTo(w * 0.195, h * 0.210)
        ..lineTo(w * 0.205, h * 0.160)
        ..lineTo(w * 0.245, h * 0.165)
        ..lineTo(w * 0.305, h * 0.505)
        ..lineTo(w * 0.500, h * 0.475)
        ..lineTo(w * 0.695, h * 0.505)
        ..lineTo(w * 0.755, h * 0.165)
        ..lineTo(w * 0.795, h * 0.160)
        ..lineTo(w * 0.805, h * 0.210)
        ..lineTo(w * 0.760, h * 0.555)
        ..lineTo(w * 0.905, h * 0.800)
        ..lineTo(w * 0.885, h * 0.855)
        ..lineTo(w * 0.850, h * 0.865)
        ..lineTo(w * 0.715, h * 0.635)
        ..lineTo(w * 0.600, h * 0.605)
        ..lineTo(w * 0.580, h * 0.680)
        ..lineTo(w * 0.420, h * 0.680)
        ..lineTo(w * 0.400, h * 0.605)
        ..lineTo(w * 0.285, h * 0.635)
        ..lineTo(w * 0.150, h * 0.865)
        ..close();
      canvas.drawPath(path, bldPaint);
      canvas.drawPath(path, linePaint);

      final spineGuide = Paint()
        ..color = const Color(0x7394A3B8)
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke;
      canvas.drawLine(Offset(w * 0.225, h * 0.195), Offset(w * 0.275, h * 0.545), spineGuide);
      canvas.drawLine(Offset(w * 0.775, h * 0.195), Offset(w * 0.725, h * 0.545), spineGuide);
      canvas.drawLine(Offset(w * 0.275, h * 0.545), Offset(w * 0.500, h * 0.530), spineGuide);
      canvas.drawLine(Offset(w * 0.500, h * 0.530), Offset(w * 0.725, h * 0.545), spineGuide);
      canvas.drawLine(Offset(w * 0.275, h * 0.545), Offset(w * 0.120, h * 0.815), spineGuide);
      canvas.drawLine(Offset(w * 0.725, h * 0.545), Offset(w * 0.880, h * 0.815), spineGuide);

      _drawLabel(canvas, '서편핑거 (31~39)', Offset(w * 0.21, h * 0.04), const Color(0xFF475569), 9.0);
      _drawLabel(canvas, '중앙 (25~29)', Offset(w * 0.50, h * 0.04), const Color(0xFF475569), 9.0);
      _drawLabel(canvas, '동편핑거 (12~24)', Offset(w * 0.79, h * 0.04), const Color(0xFF475569), 9.0);
      _drawLabel(canvas, '서편 (42~49)', Offset(w * 0.16, h * 0.89), const Color(0xFF475569), 8.8);
      _drawLabel(canvas, '동편 (6~11)', Offset(w * 0.84, h * 0.89), const Color(0xFF475569), 8.8);
    } else if (zone == '탑승동') {
      final pier = RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.07, h * 0.39, w * 0.86, h * 0.20),
        const Radius.circular(10),
      );
      final core = RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.43, h * 0.33, w * 0.14, h * 0.32),
        const Radius.circular(5),
      );
      canvas.drawRRect(pier, bldPaint);
      canvas.drawRRect(core, bldPaint);
      canvas.drawRRect(pier, linePaint);
      canvas.drawRRect(core, linePaint);

      final spineGuide = Paint()
        ..color = const Color(0x7394A3B8)
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke;
      canvas.drawLine(Offset(w * 0.10, h * 0.49), Offset(w * 0.90, h * 0.49), spineGuide);

      _drawLabel(canvas, '서편 (121~132)', Offset(w * 0.17, h * 0.05), const Color(0xFF475569), 9.2);
      _drawLabel(canvas, '북측(짝수) / 남측(홀수)', Offset(w * 0.50, h * 0.05), const Color(0xFF00205B), 9.2);
      _drawLabel(canvas, '동편 (101~114)', Offset(w * 0.83, h * 0.05), const Color(0xFF475569), 9.2);
    } else if (zone == 'T2') {
      final path = Path()
        ..moveTo(w * 0.16, h * 0.16)
        ..lineTo(w * 0.22, h * 0.16)
        ..lineTo(w * 0.23, h * 0.41)
        ..lineTo(w * 0.77, h * 0.41)
        ..lineTo(w * 0.78, h * 0.16)
        ..lineTo(w * 0.84, h * 0.16)
        ..lineTo(w * 0.85, h * 0.78)
        ..lineTo(w * 0.86, h * 0.85)
        ..lineTo(w * 0.80, h * 0.87)
        ..lineTo(w * 0.74, h * 0.83)
        ..lineTo(w * 0.77, h * 0.74)
        ..lineTo(w * 0.77, h * 0.54)
        ..lineTo(w * 0.62, h * 0.54)
        ..lineTo(w * 0.59, h * 0.60)
        ..lineTo(w * 0.41, h * 0.60)
        ..lineTo(w * 0.38, h * 0.54)
        ..lineTo(w * 0.23, h * 0.54)
        ..lineTo(w * 0.23, h * 0.74)
        ..lineTo(w * 0.26, h * 0.83)
        ..lineTo(w * 0.20, h * 0.87)
        ..lineTo(w * 0.14, h * 0.85)
        ..lineTo(w * 0.15, h * 0.78)
        ..close();
      canvas.drawPath(path, bldPaint);
      canvas.drawPath(path, linePaint);

      final spineGuide = Paint()
        ..color = const Color(0x7394A3B8)
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke;
      canvas.drawLine(Offset(w * 0.19, h * 0.19), Offset(w * 0.19, h * 0.82), spineGuide);
      canvas.drawLine(Offset(w * 0.81, h * 0.19), Offset(w * 0.81, h * 0.82), spineGuide);
      canvas.drawLine(Offset(w * 0.19, h * 0.455), Offset(w * 0.81, h * 0.455), spineGuide);

      _drawLabel(canvas, '동편 (254~291)', Offset(w * 0.20, h * 0.04), const Color(0xFF475569), 9.2);
      _drawLabel(canvas, '중앙 (248~253)', Offset(w * 0.50, h * 0.04), const Color(0xFF475569), 9.2);
      _drawLabel(canvas, '서편 (208~247)', Offset(w * 0.80, h * 0.04), const Color(0xFF475569), 9.2);
    } else if (zone == '원격') {
      final r1 = RRect.fromRectAndRadius(Rect.fromLTWH(w * 0.08, h * 0.28, w * 0.38, h * 0.46), const Radius.circular(6));
      final r2 = RRect.fromRectAndRadius(Rect.fromLTWH(w * 0.54, h * 0.28, w * 0.38, h * 0.46), const Radius.circular(6));
      canvas.drawRRect(r1, bldPaint);
      canvas.drawRRect(r2, bldPaint);
      canvas.drawRRect(r1, linePaint);
      canvas.drawRRect(r2, linePaint);
      canvas.drawLine(Offset(w * 0.10, h * 0.51), Offset(w * 0.44, h * 0.51), linePaint);
      canvas.drawLine(Offset(w * 0.56, h * 0.51), Offset(w * 0.90, h * 0.51), linePaint);
      _drawLabel(canvas, '원격 300번대', Offset(w * 0.27, h * 0.08), const Color(0xFF475569), 9.5);
      _drawLabel(canvas, '원격 500번대', Offset(w * 0.73, h * 0.08), const Color(0xFF475569), 9.5);
    } else {
      final apron2 = RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.06, h * 0.16, w * 0.42, h * 0.38),
        const Radius.circular(6),
      );
      final apron1 = RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.52, h * 0.44, w * 0.42, h * 0.38),
        const Radius.circular(6),
      );
      final terminal1 = RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.54, h * 0.84, w * 0.38, h * 0.09),
        const Radius.circular(4),
      );
      canvas.drawRRect(apron2, bldPaint);
      canvas.drawRRect(apron1, bldPaint);
      canvas.drawRRect(apron2, linePaint);
      canvas.drawRRect(apron1, linePaint);
      canvas.drawRRect(terminal1, Paint()..color = const Color(0xFF94A3B8));

      final taxiGuide = Paint()
        ..color = const Color(0x9964748B)
        ..strokeWidth = 1.1
        ..style = PaintingStyle.stroke;
      canvas.drawLine(Offset(w * 0.08, h * 0.345), Offset(w * 0.50, h * 0.345), taxiGuide);
      canvas.drawLine(Offset(w * 0.50, h * 0.345), Offset(w * 0.50, h * 0.625), taxiGuide);
      canvas.drawLine(Offset(w * 0.50, h * 0.625), Offset(w * 0.92, h * 0.625), taxiGuide);

      _drawLabel(canvas, '화물 2지구 (641~655 / 671~683)', Offset(w * 0.27, h * 0.04), const Color(0xFF475569), 8.8);
      _drawLabel(canvas, '화물 1지구 (601~616 / 621~636)', Offset(w * 0.73, h * 0.32), const Color(0xFF475569), 8.8);
      _drawLabel(canvas, '화물터미널', Offset(w * 0.73, h * 0.845), Colors.white, 8.2, bold: true);
    }

    if (pins.isEmpty) {
      _drawLabel(canvas, '$zone 내 표시할 주기장 없음', Offset(w * 0.50, h * 0.84), const Color(0xFF64748B), 10);
      return;
    }

    final routePaint = Paint()
      ..color = const Color(0xFF2563EB)
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;

    for (int i = 0; i < pins.length - 1; i++) {
      final p1 = Offset(pins[i].xRatio, pins[i].yRatio);
      final p2 = Offset(pins[i + 1].xRatio, pins[i + 1].yRatio);
      final waypoints = _MainHomeScreenState._corridorWaypoints(zone, p1, p2);
      final routePath = Path()..moveTo(w * waypoints.first.dx, h * waypoints.first.dy);
      for (int j = 1; j < waypoints.length; j++) {
        routePath.lineTo(w * waypoints[j].dx, h * waypoints[j].dy);
      }
      canvas.drawPath(routePath, routePaint);
    }

    for (final p in pins) {
      final cx = w * p.xRatio;
      final cy = h * p.yRatio;
      final center = Offset(cx, cy);

      canvas.drawCircle(center, 10.5, Paint()..color = Colors.white);
      canvas.drawCircle(center, 9.0, Paint()..color = p.color);
      _drawLabel(canvas, '${p.order}', center, Colors.white, 9.5, bold: true, centerY: true);

      Offset labelPos;
      if (zone == 'T2') {
        if (p.xRatio <= 0.17) {
          labelPos = Offset(math.max(14.0, cx - 20.0), cy);
        } else if (p.xRatio >= 0.83) {
          labelPos = Offset(math.min(w - 14.0, cx + 20.0), cy);
        } else if (p.xRatio <= 0.28) {
          labelPos = Offset(cx + 19.0, cy);
        } else if (p.xRatio >= 0.72) {
          labelPos = Offset(cx - 19.0, cy);
        } else {
          final labelY = p.yRatio > 0.66 ? math.max(10.0, cy - 14.5) : math.min(h - 9.0, cy + 14.5);
          labelPos = Offset(cx, labelY);
        }
      } else if (zone == 'T1') {
        if (p.xRatio <= 0.20) {
          labelPos = Offset(math.max(14.0, cx - 18.0), cy);
        } else if (p.xRatio >= 0.80) {
          labelPos = Offset(math.min(w - 14.0, cx + 18.0), cy);
        } else if (p.yRatio <= 0.25) {
          labelPos = Offset(cx, math.max(10.0, cy - 14.5));
        } else if (p.yRatio >= 0.72) {
          labelPos = Offset(cx, math.min(h - 9.0, cy + 14.5));
        } else {
          final labelY = p.yRatio < 0.50 ? cy - 14.5 : cy + 14.5;
          labelPos = Offset(cx, labelY);
        }
      } else if (zone == '화물') {
        final isTopRow = (p.xRatio < 0.50 && p.yRatio < 0.345) ||
            (p.xRatio >= 0.50 && p.yRatio < 0.625);
        final labelY = isTopRow
            ? math.max(10.0, cy - 14.5)
            : math.min(h - 9.0, cy + 14.5);
        labelPos = Offset(cx, labelY);
      } else {
        final labelY = p.yRatio > 0.66 ? math.max(10.0, cy - 15.0) : math.min(h - 9.0, cy + 15.5);
        labelPos = Offset(cx, labelY);
      }
      _drawLabel(canvas, p.stand, labelPos, const Color(0xFF0F172A), 8.8, bold: true, centerY: true);
    }
  }

  void _drawLabel(
    Canvas canvas,
    String text,
    Offset pos,
    Color color,
    double fontSize, {
    bool bold = false,
    bool centerY = false,
  }) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: fontSize,
          fontWeight: bold ? FontWeight.bold : FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final dx = pos.dx - tp.width / 2;
    final dy = centerY ? pos.dy - tp.height / 2 : pos.dy;
    tp.paint(canvas, Offset(dx, dy));
  }

  @override
  bool shouldRepaint(covariant _TerminalMiniMapPainter oldDelegate) =>
      oldDelegate.zone != zone || !listEquals(oldDelegate.pins, pins);
}