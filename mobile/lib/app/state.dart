import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../protocol/frame.dart' show computeHmacHex;
import '../protocol/models.dart';
import '../transport/lazydeck_client.dart';
import '../utils/bento_grid.dart';
import 'theme.dart';

enum VoiceInputSource { macMic, phoneMic }

enum VoiceTriggerMode { tapToggle, holdToggle, holdKey }

enum AppIconChoice { silver, spaceBlack, classic }

class LazyDeckController extends ChangeNotifier {
  static const MethodChannel _speechMethod = MethodChannel(
    'com.kral.lazydeck/speech',
  );
  static const EventChannel _speechEvents = EventChannel(
    'com.kral.lazydeck/speech_events',
  );
  static const MethodChannel _appIconMethod = MethodChannel(
    'com.kral.lazydeck/app_icon',
  );

  static const _kHost = 'cp_host';
  static const _kLanPort = 'cp_lan_port';
  static const _kUsbPort = 'cp_usb_port';
  static const _kToken = 'cp_token';
  static const _kHostName = 'cp_host_name';
  static const _kTargetOs = 'cp_target_os';
  static const _kMode = 'cp_mode';
  static const _kSensitivity = 'cp_sensitivity';
  static const _kNaturalScroll = 'cp_natural_scroll';
  static const _kDeckSplitRatio = 'cp_deck_split_ratio';
  static const _kFinish = 'cp_finish_v1';
  static const _kAppIcon = 'cp_app_icon_v1';
  static const _kVoiceSource = 'cp_voice_source_v1';
  static const _kVoiceTriggerMode = 'cp_voice_trigger_mode_v1';
  static const _kMacAudioInput = 'cp_mac_audio_input_v1';
  static const _kDeckTiles = 'cp_deck_tiles_v4';
  static const _kDeckPreset = 'cp_deck_preset_v1';
  static const _kDeckTab = 'cp_selected_tab_v1';
  static const _kSavedDevices = 'cp_saved_devices_v1';
  static const _kImeHeight = 'cp_ime_height_v1';
  static const _kForgottenDevices = 'cp_forgotten_fingerprints';
  static const _kSkipCurrentToken = 'cp_skip_current_token';
  static const _kSecureToken = 'lazydeck.token.v1';
  static const _kSecureSavedDevices = 'lazydeck.saved_devices.v1';

  static final FlutterSecureStorage _secureStorage = FlutterSecureStorage();

  late final LazyDeckClient _client;

  String host = '';
  int lanPort = 19420;
  int usbPort = 19421;
  String token = '';
  String hostName = 'MacBook';
  String targetOs = 'macos'; // macos (active) | windows (reserved)
  ConnectionMode mode = ConnectionMode.auto;

  double sensitivity = 1.4;
  bool naturalScroll = true;
  bool _hasCustomSensitivity = false;
  bool _hasCustomNaturalScroll = false;
  ConfigSyncModel? _lastConfig;
  double deckSplitRatio =
      0.54; // 0.30..0.72 draggable split between keyboard & trackpad
  double measuredImeHeight = 346.0;
  LazyDeckFinish finish = LazyDeckFinish.spaceBlack;
  AppIconChoice appIcon = AppIconChoice.silver;
  VoiceInputSource voiceSource = VoiceInputSource.macMic;
  VoiceTriggerMode voiceTriggerMode = VoiceTriggerMode.tapToggle;
  DateTime? _voiceHoldStartedAt;
  String selectedMacAudioInput =
      'system'; // 'system' or exact desktop audio device label/id
  List<String> macAudioInputs = const [];
  List<AudioInputDeviceModel> audioInputDevices = const [];
  bool isPhoneVoiceRecording = false;
  bool isMacVoiceActive = false;
  bool get _phoneVoiceActive =>
      _phoneVoiceStarting || isPhoneVoiceRecording || _phoneVoiceStopping;
  bool get isVoiceActive => _phoneVoiceActive || isMacVoiceActive;
  String phoneVoicePreview = '';
  StreamSubscription<dynamic>? _speechSub;

  ConnectionStatus status = ConnectionStatus.disconnected;
  final _updateNotified = <String>{};
  String activeChannel = '';
  String get activeChannelLabel => statusDetail.contains('未加密')
      ? '旧版·未加密'
      : switch (activeChannel) {
          'USB' => 'USB',
          'AWDL' => 'AWDL 直连',
          'Bonjour' => 'Bonjour',
          'VPN' => '组网 IP',
          'LAN' => '局域网',
          'BLE' => '蓝牙',
          _ => activeChannel,
        };
  String statusDetail = '未配对';
  final ValueNotifier<int?> rttNotifier = ValueNotifier<int?>(null);
  int? get rttMs => rttNotifier.value;
  set rttMs(int? value) => rttNotifier.value = value;

  List<ActionGroupModel> groups = const [];
  List<DeckTile> deckTiles = const [];
  DeckPreset activePreset = DeckPreset.daily;
  int selectedDeckTab = 0;
  List<PairingInfo> savedDevices = const [];

  String? lastToastMessage;
  bool lastToastIsError = false;
  int toastSeq = 0;

  LazyDeckController() {
    _client = LazyDeckClient(
      onStatusChanged: (s, ch, detail) {
        if (activeChannel != ch) rttMs = null;
        status = s;
        activeChannel = ch;
        statusDetail = detail ?? '';
        if (s == ConnectionStatus.connected &&
            statusDetail.contains('未加密') &&
            _updateNotified.add(token)) {
          _emitToast('已连接 $hostName，建议更新电脑端以启用加密');
        }
        if (s != ConnectionStatus.connected) {
          rttMs = null;
          isMacVoiceActive = false;
        }
        notifyListeners();
      },
      onConfigSync: (cfg) {
        groups = cfg.groups;
        macAudioInputs = cfg.audioInputs;
        audioInputDevices = cfg.audioInputDevices;
        final previous = _lastConfig;
        _lastConfig = cfg;
        // A shortcut edit also bumps the version. Only clear the phone's
        // override for a setting that was actually changed on the desktop.
        if (previous != null && cfg.version > previous.version) {
          if (_hasCustomSensitivity &&
              previous.defaultSensitivity != cfg.defaultSensitivity) {
            _hasCustomSensitivity = false;
            SharedPreferences.getInstance().then(
              (p) => p.remove(_kSensitivity),
            );
          }
          if (_hasCustomNaturalScroll &&
              previous.naturalScroll != cfg.naturalScroll) {
            _hasCustomNaturalScroll = false;
            SharedPreferences.getInstance().then(
              (p) => p.remove(_kNaturalScroll),
            );
          }
        }
        if (!_hasCustomSensitivity) {
          sensitivity = cfg.defaultSensitivity.clamp(0.5, 3.0);
        }
        if (!_hasCustomNaturalScroll) naturalScroll = cfg.naturalScroll;
        deckTiles = BentoGridEngine.reconcile(
          deckTiles,
          allActions.map((a) => a.id).toList(growable: false),
          preset: activePreset,
        );
        notifyListeners();
      },
      onRttUpdated: (rtt) {
        if (rttNotifier.value != rtt) {
          rttNotifier.value = rtt;
        }
      },
      onActionResult: (ok, msg) {
        if (msg.isNotEmpty) {
          _emitToast(msg, isError: !ok);
        }
      },
      onResolved: (addresses, port) async {
        final paired = token;
        host = addresses;
        lanPort = port;
        notifyListeners();
        final prefs = await SharedPreferences.getInstance();
        if (paired != token || host != addresses) return;
        await Future.wait([
          prefs.setString(_kHost, host),
          prefs.setInt(_kLanPort, lanPort),
        ]);
        if (paired == token) await _upsertCurrentDevice();
      },
      onHostIdentified: (detectedHost, detectedOs) {
        // Only fill hostName automatically if the user has not set a custom name
        if (hostName.trim().isEmpty || hostName == 'MacBook') {
          hostName = detectedHost.replaceAll('.local', '');
        }
        if (detectedOs.isNotEmpty) {
          targetOs = detectedOs;
        }
        _upsertCurrentDevice();
        notifyListeners();
      },
    );
  }

  bool get isConnected => status == ConnectionStatus.connected;
  bool get isMac => targetOs.toLowerCase().contains('mac');

  List<ActionItemModel> get allActions =>
      groups.expand((g) => g.items).toList(growable: false);

  Map<String, ActionItemModel> get actionById => {
    for (final a in allActions) a.id: a,
  };

  Future<void> updateDeckTiles(List<DeckTile> nextTiles) async {
    deckTiles = List<DeckTile>.unmodifiable(nextTiles);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kDeckTiles,
      jsonEncode(deckTiles.map((e) => e.toJson()).toList()),
    );
  }

  Future<bool> addTileToDeck(String actionId) async {
    if (deckTiles.any((t) => t.actionId == actionId)) return false;
    final slot = BentoGridEngine.findFirstFreeSlot(deckTiles, w: 1, h: 1);
    if (slot == null) {
      _emitToast('4×3 格子已满（最多 12 格），请先缩小或移除其他键帽', isError: true);
      return false;
    }
    final next = [
      ...deckTiles,
      DeckTile(actionId: actionId, x: slot.$1, y: slot.$2, w: 1, h: 1),
    ];
    await updateDeckTiles(next);
    return true;
  }

  Future<void> removeTileFromDeck(String actionId) async {
    final next = deckTiles
        .where((t) => t.actionId != actionId)
        .toList(growable: false);
    await updateDeckTiles(next);
  }

  Future<void> applyPreset(DeckPreset preset) async {
    activePreset = preset;
    final next = BentoGridEngine.buildPresetLayout(
      preset,
      allActions.map((a) => a.id).toList(growable: false),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDeckPreset, preset.name);
    await updateDeckTiles(next);
    _emitToast('已切换「${preset.label}」标准模板');
  }

  /// Replace a single key slot in the standard template (smartly swaps if `newActionId` is already placed).
  Future<void> replaceDeckTileAction(
    String oldActionId,
    String newActionId,
  ) async {
    if (oldActionId == newActionId) return;
    final oldIdx = deckTiles.indexWhere((t) => t.actionId == oldActionId);
    if (oldIdx < 0) return;
    final existingIdx = deckTiles.indexWhere((t) => t.actionId == newActionId);
    final next = List<DeckTile>.from(deckTiles);
    final targetTile = next[oldIdx];
    if (existingIdx >= 0) {
      final otherTile = next[existingIdx];
      next[oldIdx] = DeckTile(
        actionId: newActionId,
        x: targetTile.x,
        y: targetTile.y,
        w: targetTile.w,
        h: targetTile.h,
      );
      next[existingIdx] = DeckTile(
        actionId: oldActionId,
        x: otherTile.x,
        y: otherTile.y,
        w: otherTile.w,
        h: otherTile.h,
      );
    } else {
      next[oldIdx] = DeckTile(
        actionId: newActionId,
        x: targetTile.x,
        y: targetTile.y,
        w: targetTile.w,
        h: targetTile.h,
      );
    }
    await updateDeckTiles(next);
  }

  Future<void> resetDeckToDefault() async {
    await applyPreset(DeckPreset.daily);
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    host = prefs.getString(_kHost) ?? '';
    lanPort = prefs.getInt(_kLanPort) ?? 19420;
    usbPort = prefs.getInt(_kUsbPort) ?? 19421;
    final forgotten = prefs.getStringList(_kForgottenDevices) ?? const [];
    if (prefs.getBool(_kSkipCurrentToken) != true) {
      token =
          await _readSecure(_kSecureToken) ?? prefs.getString(_kToken) ?? '';
      if (forgotten.contains(_deviceId(token))) token = '';
    } else {
      // Retry an interrupted removal after protected storage is available.
      await prefs.remove(_kToken);
      if (await _deleteSecure(_kSecureToken)) {
        await prefs.remove(_kSkipCurrentToken);
      }
    }
    if (token.isNotEmpty && prefs.containsKey(_kToken)) {
      if (await _writeSecure(_kSecureToken, token)) {
        await prefs.remove(_kToken);
      }
    }
    hostName = prefs.getString(_kHostName) ?? 'MacBook';
    targetOs = prefs.getString(_kTargetOs) ?? 'macos';
    final modeIdx = prefs.getInt(_kMode) ?? 0;
    mode = ConnectionMode
        .values[modeIdx.clamp(0, ConnectionMode.values.length - 1)];
    _hasCustomSensitivity = prefs.containsKey(_kSensitivity);
    _hasCustomNaturalScroll = prefs.containsKey(_kNaturalScroll);
    sensitivity = prefs.getDouble(_kSensitivity) ?? 1.4;
    naturalScroll = prefs.getBool(_kNaturalScroll) ?? true;
    deckSplitRatio = (prefs.getDouble(_kDeckSplitRatio) ?? 0.54).clamp(
      0.30,
      0.72,
    );
    measuredImeHeight = (prefs.getDouble(_kImeHeight) ?? 346.0).clamp(
      240.0,
      460.0,
    );
    final finishName = prefs.getString(_kFinish) ?? 'system';
    finish = switch (finishName) {
      'silver' => LazyDeckFinish.silver,
      'spaceBlack' => LazyDeckFinish.spaceBlack,
      _ => LazyDeckFinish.system,
    };
    LazyDeckColors.applyFinish(finish);
    final iconName = prefs.getString(_kAppIcon) ?? 'silver';
    appIcon = _parseAppIcon(iconName);
    final vs = prefs.getString(_kVoiceSource) ?? 'macMic';
    voiceSource = vs == 'phoneMic'
        ? VoiceInputSource.phoneMic
        : VoiceInputSource.macMic;
    final vtm = prefs.getString(_kVoiceTriggerMode) ?? 'tapToggle';
    voiceTriggerMode = switch (vtm) {
      'holdToggle' => VoiceTriggerMode.holdToggle,
      'holdKey' || 'holdToSpeak' => VoiceTriggerMode.holdKey,
      _ => VoiceTriggerMode.tapToggle,
    };
    selectedMacAudioInput = prefs.getString(_kMacAudioInput) ?? 'system';

    if (defaultTargetPlatform == TargetPlatform.iOS) {
      unawaited(_syncAppIconFromPlatform());
      _speechSub = _speechEvents.receiveBroadcastStream().listen((dynamic ev) {
        if (ev is! Map) return;
        final type = ev['type'] as String? ?? '';
        if (type == 'partial' && isPhoneVoiceRecording) {
          phoneVoicePreview = ev['text'] as String? ?? '';
          notifyListeners();
        } else if (type == 'stopped' && isPhoneVoiceRecording) {
          // Manual stops use the method result. Only automatic stops deliver
          // text through the event channel.
          final cancelled = ev['cancelled'] == true;
          final finalText = ((ev['text'] as String?) ?? phoneVoicePreview)
              .trim();
          isPhoneVoiceRecording = false;
          phoneVoicePreview = '';
          notifyListeners();
          // Preserve spoken text when iOS finishes an utterance automatically
          if (!cancelled && finalText.isNotEmpty) {
            _deliverVoiceText(finalText);
          }
        }
      }, onError: (_) {});
    }

    selectedDeckTab = (prefs.getInt(_kDeckTab) ?? 0).clamp(0, 64);
    final presetName = prefs.getString(_kDeckPreset);
    if (presetName != null) {
      for (final p in DeckPreset.values) {
        if (p.name == presetName) {
          activePreset = p;
          break;
        }
      }
    }

    final rawTiles = prefs.getString(_kDeckTiles);
    if (rawTiles != null && rawTiles.isNotEmpty) {
      try {
        deckTiles = (jsonDecode(rawTiles) as List<dynamic>)
            .whereType<Map<String, dynamic>>()
            .map(DeckTile.fromJson)
            .where((t) => t.actionId.isNotEmpty)
            .toList(growable: false);
      } catch (_) {}
    }

    String? rawDevices;
    try {
      rawDevices = await _secureStorage.read(key: _kSecureSavedDevices);
    } catch (_) {
      _devicesReadFailed = true;
    }
    rawDevices ??= prefs.getString(_kSavedDevices);
    if (rawDevices != null && rawDevices.isNotEmpty) {
      try {
        savedDevices = _decodeDevices(rawDevices, forgotten);
        if (prefs.containsKey(_kSavedDevices) || forgotten.isNotEmpty) {
          await _persistDevices(prefs);
        }
      } catch (_) {}
    }

    notifyListeners();

    await _client.configureAndStart(
      host: host,
      hostName: hostName,
      targetOs: targetOs,
      lanPort: lanPort,
      usbPort: usbPort,
      token: token,
      mode: mode,
    );
  }

  // Only a non-secret identifier is needed to suppress a forgotten device
  // when the Keychain is temporarily unavailable during deletion.
  static String _deviceId(String token) => computeHmacHex(token, 'device-id');

  static List<PairingInfo> _decodeDevices(String raw, List<String> forgotten) {
    final entries = jsonDecode(raw) as List;
    final devices = <PairingInfo>[];
    for (final entry in entries.whereType<Map<String, dynamic>>()) {
      PairingInfo device;
      try {
        device = PairingInfo.fromJson(entry);
      } catch (_) {
        // A damaged entry must not hide the rest of the list on the next save.
        continue;
      }
      if (device.token.isNotEmpty &&
          !forgotten.contains(_deviceId(device.token))) {
        devices.add(device);
      }
    }
    return devices;
  }

  bool _devicesReadFailed = false;
  Future<bool> _persistDevices(SharedPreferences prefs) async {
    if (_devicesReadFailed) {
      // Do not overwrite a list that could not be loaded while the phone was locked.
      try {
        final raw = await _secureStorage.read(key: _kSecureSavedDevices);
        if (raw != null) {
          final forgotten = prefs.getStringList(_kForgottenDevices) ?? const [];
          final known = savedDevices.map((d) => d.token).toSet();
          final restored = _decodeDevices(
            raw,
            forgotten,
          ).where((device) => known.add(device.token));
          savedDevices = [...savedDevices, ...restored];
        }
        _devicesReadFailed = false;
      } catch (_) {
        return false;
      }
    }
    final encoded = jsonEncode(savedDevices.map((e) => e.toJson()).toList());
    if (!await _writeSecure(_kSecureSavedDevices, encoded)) return false;
    await prefs.remove(_kSavedDevices);
    await prefs.remove(_kForgottenDevices);
    return true;
  }

  Future<bool> _upsertCurrentDevice() async {
    if (token.isEmpty) return false;
    final entry = PairingInfo(
      host: host,
      port: lanPort,
      usbPort: usbPort,
      token: token,
      name: hostName.isEmpty ? 'MacBook' : hostName,
      os: targetOs,
    );
    final updated = <PairingInfo>[
      entry,
      ...savedDevices.where((d) => d.token != token),
    ];
    savedDevices = updated;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kHostName, hostName);
    await prefs.setString(_kTargetOs, targetOs);
    return _persistDevices(prefs);
  }

  Future<void> selectSavedDevice(PairingInfo device) async {
    hostName = device.name.isEmpty ? 'MacBook' : device.name;
    targetOs = device.os;
    final saved = await updateConnectionSettings(
      host: device.host,
      lanPort: device.port,
      usbPort: device.usbPort,
      token: device.token,
      mode: mode,
    );
    if (saved) _emitToast('已切换到 $hostName');
  }

  void _clearSessionState() {
    _discardVoice();
    activeChannel = '';
    statusDetail = '';
    rttMs = null;
    groups = const [];
    macAudioInputs = const [];
    audioInputDevices = const [];
    _lastConfig = null;
  }

  Future<void> removeSavedDevice(String targetToken) async {
    savedDevices = savedDevices
        .where((d) => d.token != targetToken)
        .toList(growable: false);
    final current = token == targetToken;
    Future<void>? stopping;
    if (current) {
      _clearSessionState();
      stopping = _client.stop();
      token = '';
      host = '';
      hostName = '';
      status = ConnectionStatus.disconnected;
      statusDetail = '请先扫码配对';
    }
    final prefs = await SharedPreferences.getInstance();
    final forgotten = {
      ...?prefs.getStringList(_kForgottenDevices),
      _deviceId(targetToken),
    };
    await prefs.setStringList(_kForgottenDevices, forgotten.toList());
    if (current) {
      await stopping;
      await prefs.setBool(_kSkipCurrentToken, true);
      for (final key in [_kHost, _kHostName, _kToken]) {
        await prefs.remove(key);
      }
      if (await _deleteSecure(_kSecureToken)) {
        await prefs.remove(_kSkipCurrentToken);
      }
    }
    if (!await _persistDevices(prefs) && prefs.containsKey(_kSavedDevices)) {
      // Remove only existing legacy entries. Never add a new plaintext credential.
      final raw = prefs.getString(_kSavedDevices);
      Object? old;
      try {
        if (raw != null) old = jsonDecode(raw);
      } on FormatException {
        // Clear corrupt legacy data so it cannot block a removal.
      }
      if (old is List) {
        old.removeWhere((d) => d is Map && d['token'] == targetToken);
        await prefs.setString(_kSavedDevices, jsonEncode(old));
      } else {
        await prefs.remove(_kSavedDevices);
      }
    }
    notifyListeners();
  }

  Future<void> setTargetOs(String os) async {
    targetOs = os;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kTargetOs, os);
    await _upsertCurrentDevice();
    notifyListeners();
  }

  Future<void> applyPairing(PairingInfo info) async {
    if (info.name.isNotEmpty) {
      hostName = info.name.replaceAll('.local', '');
    }
    if (info.os.isNotEmpty) {
      targetOs = info.os;
    }
    final saved = await updateConnectionSettings(
      host: info.host,
      lanPort: info.port,
      usbPort: info.usbPort,
      token: info.token,
      mode: mode,
    );
    if (saved) _emitToast('已记住 $hostName，后续自动直连');
  }

  Future<void> setConnectionMode(ConnectionMode next) async {
    if (mode == next) return;
    mode = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kMode, mode.index);
    notifyListeners();
    if (token.isNotEmpty) {
      await _client.configureAndStart(
        host: host,
        hostName: hostName,
        targetOs: targetOs,
        lanPort: lanPort,
        usbPort: usbPort,
        token: token,
        mode: mode,
      );
    }
  }

  Future<bool> updateConnectionSettings({
    String? customName,
    required String host,
    required int lanPort,
    required int usbPort,
    required String token,
    required ConnectionMode mode,
  }) async {
    if (customName != null && customName.trim().isNotEmpty) {
      hostName = customName.trim();
    }
    if (this.token != token.trim()) {
      _clearSessionState();
      status = ConnectionStatus.connecting;
      await _client.stop();
    }
    this.host = host.trim();
    this.lanPort = lanPort;
    this.usbPort = usbPort;
    this.token = token.trim();
    this.mode = mode;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kHost, this.host);
    await prefs.setInt(_kLanPort, this.lanPort);
    await prefs.setInt(_kUsbPort, this.usbPort);
    final tokenSaved = await _writeSecure(_kSecureToken, this.token);
    await prefs.remove(_kToken);
    await prefs.setBool(_kSkipCurrentToken, !tokenSaved);
    await prefs.setInt(_kMode, this.mode.index);
    final devicesSaved = await _upsertCurrentDevice();
    notifyListeners();

    await _client.configureAndStart(
      host: this.host,
      hostName: hostName,
      targetOs: targetOs,
      lanPort: this.lanPort,
      usbPort: this.usbPort,
      token: this.token,
      mode: this.mode,
    );
    if (!tokenSaved || !devicesSaved) {
      _emitToast('安全存储不可用，配对信息未完整保存，请稍后重试', isError: true);
      return false;
    }
    return true;
  }

  static Future<String?> _readSecure(String key) async {
    try {
      return await _secureStorage.read(key: key);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _writeSecure(String key, String value) async {
    try {
      await _secureStorage.write(key: key, value: value);
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _deleteSecure(String key) async {
    try {
      await _secureStorage.delete(key: key);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> updateTouchpadSettings({
    double? sensitivity,
    bool? naturalScroll,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (sensitivity != null) {
      _hasCustomSensitivity = true;
      this.sensitivity = sensitivity;
      await prefs.setDouble(_kSensitivity, sensitivity);
    }
    if (naturalScroll != null) {
      _hasCustomNaturalScroll = true;
      this.naturalScroll = naturalScroll;
      await prefs.setBool(_kNaturalScroll, naturalScroll);
    }
    notifyListeners();
  }

  Future<void> setFinish(LazyDeckFinish next) async {
    if (finish == next) return;
    finish = next;
    LazyDeckColors.applyFinish(next);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    final raw = switch (next) {
      LazyDeckFinish.system => 'system',
      LazyDeckFinish.silver => 'silver',
      LazyDeckFinish.spaceBlack => 'spaceBlack',
    };
    await prefs.setString(_kFinish, raw);
  }

  static AppIconChoice _parseAppIcon(String? raw) => switch (raw) {
        'spaceBlack' => AppIconChoice.spaceBlack,
        'classic' => AppIconChoice.classic,
        _ => AppIconChoice.silver,
      };

  static String _appIconKey(AppIconChoice choice) => switch (choice) {
        AppIconChoice.silver => 'silver',
        AppIconChoice.spaceBlack => 'spaceBlack',
        AppIconChoice.classic => 'classic',
      };

  Future<void> _syncAppIconFromPlatform() async {
    try {
      final raw = await _appIconMethod.invokeMethod<String>('getCurrentIcon');
      final resolved = _parseAppIcon(raw);
      if (resolved != appIcon) {
        appIcon = resolved;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_kAppIcon, _appIconKey(resolved));
        notifyListeners();
      }
    } on MissingPluginException {
      // Non-iOS or test environment without native channel registration.
    } on PlatformException {
      // Keep locally saved choice if the system cannot be queried.
    }
  }

  Future<bool> setAppIcon(AppIconChoice next) async {
    if (appIcon == next) return true;
    final previous = appIcon;
    appIcon = next;
    notifyListeners();
    try {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        await _appIconMethod.invokeMethod<bool>('setIcon', _appIconKey(next));
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAppIcon, _appIconKey(next));
      return true;
    } on MissingPluginException {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAppIcon, _appIconKey(next));
      return true;
    } on PlatformException catch (e) {
      appIcon = previous;
      _emitToast(e.message ?? '切换应用图标失败', isError: true);
      notifyListeners();
      return false;
    }
  }

  void onPlatformBrightnessChanged() {
    if (finish == LazyDeckFinish.system) {
      LazyDeckColors.applyFinish(LazyDeckFinish.system);
      notifyListeners();
    }
  }

  Future<void> updateMeasuredImeHeight(double height) async {
    final clamped = height.clamp(240.0, 460.0);
    if ((clamped - measuredImeHeight).abs() < 1.0) return;
    measuredImeHeight = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kImeHeight, clamped);
  }

  Future<void> setSelectedDeckTab(int index) async {
    final next = index.clamp(0, 64);
    if (selectedDeckTab == next) return;
    selectedDeckTab = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kDeckTab, next);
  }

  Future<void> saveDeckSplitRatio(double ratio) async {
    deckSplitRatio = ratio.clamp(0.30, 0.72);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kDeckSplitRatio, deckSplitRatio);
  }

  void setDeckSplitRatioLive(double ratio) {
    final next = ratio.clamp(0.30, 0.72);
    if ((next - deckSplitRatio).abs() > 0.001) {
      deckSplitRatio = next;
      notifyListeners();
    }
  }

  Future<void> onAppResumed() async {
    await _client.reconnectNow();
  }

  void sendMouseMove(int dx, int dy) => _client.sendMouseMove(dx, dy);
  void sendMouseScroll(int dx, int dy) => _client.sendMouseScroll(dx, dy);
  void sendMouseButton(int button, int action) =>
      _client.sendMouseButton(button, action);
  Future<void> setVoiceSettings({
    VoiceInputSource? source,
    VoiceTriggerMode? triggerMode,
    String? macAudioInput,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if ((source != null && source != voiceSource) ||
        (triggerMode != null && triggerMode != voiceTriggerMode)) {
      if (isMacVoiceActive) endVoiceHold();
      _discardVoice();
    }
    if (source != null) {
      voiceSource = source;
      isMacVoiceActive = false;
      await prefs.setString(
        _kVoiceSource,
        source == VoiceInputSource.phoneMic ? 'phoneMic' : 'macMic',
      );
    }
    if (triggerMode != null) {
      voiceTriggerMode = triggerMode;
      isMacVoiceActive = false;
      final rawMode = switch (triggerMode) {
        VoiceTriggerMode.tapToggle => 'tapToggle',
        VoiceTriggerMode.holdToggle => 'holdToggle',
        VoiceTriggerMode.holdKey => 'holdKey',
      };
      await prefs.setString(_kVoiceTriggerMode, rawMode);
    }
    if (macAudioInput != null) {
      selectedMacAudioInput = macAudioInput;
      await prefs.setString(_kMacAudioInput, macAudioInput);
      if (isConnected && macAudioInput != 'system') {
        _client.triggerAction('__set_audio_input:$macAudioInput');
      }
    }
    notifyListeners();
  }

  int _voiceGeneration = 0;
  bool _phoneVoiceStarting = false;
  bool _phoneVoicePendingStop = false;
  bool _phoneVoiceStopping = false;

  Future<void> _togglePhoneMicVoice() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      _emitToast('手机麦克风原生转写当前支持 iOS', isError: true);
      return;
    }
    if (_phoneVoiceStopping) return;
    if (_phoneVoiceStarting) {
      _phoneVoicePendingStop = true;
      return;
    }
    final generation = ++_voiceGeneration;
    try {
      if (!isPhoneVoiceRecording) {
        _phoneVoiceStarting = true;
        _phoneVoicePendingStop = false;
        final ok =
            await _speechMethod.invokeMethod<bool>('start', 'zh-CN') ?? false;
        if (generation != _voiceGeneration) return;
        _phoneVoiceStarting = false;
        if (!ok) {
          _phoneVoicePendingStop = false;
          _emitToast('请在 iOS 设置中授予麦克风与语音识别权限', isError: true);
          return;
        }
        if (!_phoneVoicePendingStop) {
          isPhoneVoiceRecording = true;
          phoneVoicePreview = '正在聆听…再点一次发送';
          notifyListeners();
          return;
        }
      }
      isPhoneVoiceRecording = false;
      _phoneVoicePendingStop = false;
      // iOS can still be finalizing the utterance when the app is paused.
      _phoneVoiceStopping = true;
      final previewFallback = phoneVoicePreview;
      phoneVoicePreview = '';
      notifyListeners();
      final text = await _speechMethod.invokeMethod<String>('stop') ?? '';
      if (generation != _voiceGeneration) return;
      _phoneVoiceStopping = false;
      final trimmed = (text.trim().isNotEmpty ? text : previewFallback).trim();
      if (trimmed.isNotEmpty && trimmed != '正在聆听…再点一次发送') {
        _deliverVoiceText(trimmed);
      } else {
        notifyListeners();
      }
    } on Exception {
      if (generation != _voiceGeneration) return;
      _discardVoice();
      _emitToast('语音输入不可用，请重试', isError: true);
    }
  }

  void beginVoiceHold() {
    _voiceHoldStartedAt = DateTime.now();
    if (voiceSource == VoiceInputSource.phoneMic) {
      _phoneVoicePendingStop = false;
      if (!isPhoneVoiceRecording && !_phoneVoiceStarting) {
        _togglePhoneMicVoice();
      }
      return;
    }
    if (selectedMacAudioInput.isNotEmpty && selectedMacAudioInput != 'system') {
      _client.triggerAction('__set_audio_input:$selectedMacAudioInput');
    }
    if (voiceTriggerMode == VoiceTriggerMode.holdToggle) {
      _client.triggerAction('voice_input');
    } else {
      _client.triggerAction('__voice_hold_down');
    }
    isMacVoiceActive = true;
    notifyListeners();
  }

  void endVoiceHold() {
    if (_voiceHoldStartedAt == null) return;
    final heldMs = DateTime.now()
        .difference(_voiceHoldStartedAt!)
        .inMilliseconds;
    _voiceHoldStartedAt = null;
    if (voiceSource == VoiceInputSource.phoneMic) {
      if (isPhoneVoiceRecording) {
        _togglePhoneMicVoice();
      } else if (_phoneVoiceStarting) {
        _phoneVoicePendingStop = true;
      }
      return;
    }
    if (voiceTriggerMode == VoiceTriggerMode.holdToggle) {
      // Only send the stop tap if user actually held to speak (>=200ms); avoids double-firing on accidental tap
      if (heldMs >= 200) {
        _client.triggerAction('voice_input');
      }
    } else {
      _client.triggerAction('__voice_hold_up');
    }
    if (isMacVoiceActive) {
      isMacVoiceActive = false;
      notifyListeners();
    }
  }

  void triggerAction(String id) {
    if (id == 'voice_input') {
      if (voiceSource == VoiceInputSource.phoneMic) {
        _togglePhoneMicVoice();
        return;
      }
      // Mac mic tap-toggle mode: desktop dictation is controlled by a stateless OS/IME
      // hotkey and can auto-stop on silence, Esc/Return, or host changes, so never keep
      // a guessed local toggle boolean that can invert against the real desktop state.
      if (selectedMacAudioInput.isNotEmpty &&
          selectedMacAudioInput != 'system') {
        _client.triggerAction('__set_audio_input:$selectedMacAudioInput');
      }
      _client.triggerAction(id);
      if (isMacVoiceActive) {
        isMacVoiceActive = false;
        notifyListeners();
      }
      return;
    }
    _client.triggerAction(id);
  }

  void _discardVoice() {
    _voiceGeneration++;
    _voiceHoldStartedAt = null;
    isMacVoiceActive = false;
    if (defaultTargetPlatform == TargetPlatform.iOS && _phoneVoiceActive) {
      unawaited(
        _speechMethod.invokeMethod<String>('cancel').catchError((_) => ''),
      );
    }
    _phoneVoiceStarting = false;
    _phoneVoicePendingStop = false;
    _phoneVoiceStopping = false;
    isPhoneVoiceRecording = false;
    phoneVoicePreview = '';
  }

  Future<void> cancelPhoneMicVoice() async {
    if (!_phoneVoiceActive) return;
    _discardVoice();
    _emitToast('已取消语音输入');
  }

  Future<void> sendClipboardToMac() async {
    final target = token;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (target != token) return;
    final text = data?.text ?? '';
    if (text.isEmpty) {
      _emitToast('iPhone 剪贴板为空', isError: true);
      return;
    }
    if (!isConnected) {
      _emitToast('尚未连接 Mac', isError: true);
      return;
    }
    sendText(text);
    final preview = text.length > 18 ? '${text.substring(0, 18)}…' : text;
    _emitToast('已粘贴到 Mac：$preview');
  }

  void _deliverVoiceText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (!isConnected) {
      _emitToast('连接已断开，语音结果未发送', isError: true);
      return;
    }
    sendText(trimmed);
    _emitToast('已发送：$trimmed');
  }

  void sendText(String text, {bool submitReturn = false}) {
    _client.sendText(text);
    // The client already queues writes in order on the current connection.
    if (submitReturn) _client.triggerAction('__key_return');
  }

  void _emitToast(String msg, {bool isError = false}) {
    lastToastMessage = msg;
    lastToastIsError = isError;
    toastSeq += 1;
    notifyListeners();
  }

  @override
  void dispose() {
    _discardVoice();
    _speechSub?.cancel();
    rttNotifier.dispose();
    _client.dispose();
    super.dispose();
  }
}
