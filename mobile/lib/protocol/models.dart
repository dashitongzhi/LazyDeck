class ActionItemModel {
  final String id;
  final String label;
  final String icon;
  final String accent;

  const ActionItemModel({
    required this.id,
    required this.label,
    required this.icon,
    required this.accent,
  });

  factory ActionItemModel.fromJson(Map<String, dynamic> json) {
    return ActionItemModel(
      id: json['id'] as String? ?? '',
      label: json['label'] as String? ?? '',
      icon: json['icon'] as String? ?? 'zap',
      accent: json['accent'] as String? ?? 'cyan',
    );
  }
}

class ActionGroupModel {
  final String id;
  final String name;
  final List<ActionItemModel> items;

  const ActionGroupModel({
    required this.id,
    required this.name,
    required this.items,
  });

  factory ActionGroupModel.fromJson(Map<String, dynamic> json) {
    final rawItems = (json['items'] as List<dynamic>? ?? const []);
    return ActionGroupModel(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      items: rawItems
          .whereType<Map<String, dynamic>>()
          .map(ActionItemModel.fromJson)
          .toList(growable: false),
    );
  }
}

class AudioInputDeviceModel {
  final String id;
  final String name;
  final bool isDefault;
  final bool available;
  final String state;

  const AudioInputDeviceModel({
    required this.id,
    required this.name,
    this.isDefault = false,
    this.available = false,
    this.state = 'unknown',
  });

  factory AudioInputDeviceModel.fromJson(Map<String, dynamic> json) {
    return AudioInputDeviceModel(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      isDefault: json['is_default'] as bool? ?? false,
      available: json['available'] as bool? ?? false,
      state: json['state'] as String? ?? 'unknown',
    );
  }
}

class ConfigSyncModel {
  final int version;
  final double defaultSensitivity;
  final bool naturalScroll;
  final List<ActionGroupModel> groups;
  final List<String> audioInputs;
  final List<AudioInputDeviceModel> audioInputDevices;

  const ConfigSyncModel({
    required this.version,
    required this.defaultSensitivity,
    required this.naturalScroll,
    required this.groups,
    this.audioInputs = const [],
    this.audioInputDevices = const [],
  });

  factory ConfigSyncModel.fromJson(Map<String, dynamic> json) {
    final rawGroups = (json['groups'] as List<dynamic>? ?? const []);
    final rawAudio = (json['audio_inputs'] as List<dynamic>? ?? const []);
    final rawAudioDevices =
        (json['audio_input_devices'] as List<dynamic>? ?? const []);
    return ConfigSyncModel(
      version: (json['version'] as num?)?.toInt() ?? 1,
      defaultSensitivity:
          (json['default_sensitivity'] as num?)?.toDouble() ?? 1.4,
      naturalScroll: json['natural_scroll'] as bool? ?? true,
      audioInputs: rawAudio.whereType<String>().toList(growable: false),
      audioInputDevices: rawAudioDevices
          .whereType<Map<String, dynamic>>()
          .map(AudioInputDeviceModel.fromJson)
          .toList(growable: false),
      groups: rawGroups
          .whereType<Map<String, dynamic>>()
          .map(ActionGroupModel.fromJson)
          .toList(growable: false),
    );
  }
}

class PairingInfo {
  final String host;
  final int port;
  final int usbPort;
  final String token;
  final String name;
  final String os;

  const PairingInfo({
    required this.host,
    required this.port,
    required this.usbPort,
    required this.token,
    this.name = '',
    this.os = 'macos',
  });

  factory PairingInfo.fromJson(Map<String, dynamic> json) {
    return PairingInfo(
      host: (json['host'] as String? ?? '').trim(),
      port: (json['port'] as num?)?.toInt() ?? 19420,
      usbPort: (json['usbPort'] as num?)?.toInt() ?? 19421,
      token: (json['token'] as String? ?? '').trim(),
      name: (json['name'] as String? ?? '').trim(),
      os: (json['os'] as String? ?? 'macos').trim(),
    );
  }

  String? validationError({bool requireHost = false}) {
    if (port < 1 || port > 65535 || usbPort < 1 || usbPort > 65535) {
      return '端口号需在 1 到 65535 之间';
    }
    if (port == usbPort) return '局域网端口和 USB 端口不能相同';
    if (!RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(token.trim())) {
      return '配对 Token 应为 64 位十六进制字符';
    }
    final addresses = host.trim().split(',');
    if (host.trim().isEmpty) {
      if (requireHost) return '请填写电脑地址';
    } else if (addresses.length > 2 ||
        addresses.any(
          (s) => s.trim().isEmpty || s.trim().contains(RegExp(r'\s')),
        )) {
      return '请填写电脑地址，可用逗号添加一个备用地址';
    }
    return null;
  }

  factory PairingInfo.fromQr(Map<String, dynamic> json) {
    if ((json.containsKey('port') && json['port'] is! int) ||
        (json.containsKey('usbPort') && json['usbPort'] is! int)) {
      throw const FormatException('配对端口必须是整数');
    }
    final info = PairingInfo.fromJson(json);
    final error = info.validationError(requireHost: true);
    if (error != null) throw FormatException(error);
    return info;
  }

  Map<String, dynamic> toJson() => {
    'host': host,
    'port': port,
    'usbPort': usbPort,
    'token': token,
    'name': name,
    'os': os,
  };
}
