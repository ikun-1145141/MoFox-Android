import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 与原生层的非 runtime 平台能力对话：SAF 导出 / 聊天图片 / 厂商保活引导 / 前台服务开关。
class PlatformGateway {
  PlatformGateway._();

  static const MethodChannel _channel = MethodChannel('mofox/platform');

  /// 通过 SAF 让用户选目录后落 zip。返回 content URI；用户取消返回 `null`。
  Future<String?> exportToSaf({
    required String suggestedName,
    required List<int> bytes,
  }) {
    return _channel.invokeMethod<String>('exportToSaf', <String, Object>{
      'suggestedName': suggestedName,
      'bytes': Uint8List.fromList(bytes),
    });
  }

  /// 通过 SAF 让用户选文件后流式写入应用缓存，返回缓存文件绝对路径；
  /// 用户取消返回 `null`。大文件不再整体进入内存，调用方处理完负责删除该文件。
  Future<String?> importFromSaf() async {
    return _channel.invokeMethod<String>('importFromSaf');
  }

  /// 用系统的选图界面选图片，选中的拷进聊天图片目录 [dir]，最多 [limit] 张。
  ///
  /// 返回拷进去的文件名，和选了却没能加入的张数（太大、不是图片、读不出来，
  /// 或者超出了张数）。打不开选图界面时抛 [PlatformException]。
  Future<PickedImages> pickImages({
    required String dir,
    required int limit,
  }) async {
    final result = await _channel.invokeMapMethod<String, Object?>(
      'pickImages',
      <String, Object>{'dir': dir, 'limit': limit},
    );
    return PickedImages(
      names: (result?['names'] as List<Object?>? ?? const <Object?>[])
          .whereType<String>()
          .toList(growable: false),
      failed: result?['failed'] as int? ?? 0,
    );
  }

  /// 把一张图片存进相册。[path] 是它在应用自己目录里的绝对路径。
  Future<SavedImage> saveImageToGallery(String path) async {
    final result = await _channel.invokeMapMethod<String, Object?>(
      'saveImageToGallery',
      <String, Object>{'path': path},
    );
    final error = result?['error'];
    if (error is String && error.isNotEmpty) {
      return SavedImage(error: error);
    }
    return SavedImage(
      inGallery: result?['location'] == 'gallery',
      path: result?['path'] as String?,
    );
  }

  /// 跳系统设置页（自启动 / 耗电管理 / 后台锁定），按厂商分发。
  Future<void> openVendorAutostart() =>
      _channel.invokeMethod<void>('openVendorAutostart');

  /// 请求加入系统电池优化白名单；已授权时返回 true。
  Future<bool> requestIgnoreBatteryOptimizations() async {
    return await _channel.invokeMethod<bool>(
          'requestIgnoreBatteryOptimizations',
        ) ??
        false;
  }

  Future<KeepaliveStatus> getKeepaliveStatus() async {
    final result = await _channel.invokeMapMethod<String, Object?>(
      'getKeepaliveStatus',
    );
    return KeepaliveStatus.fromMap(result ?? const <String, Object?>{});
  }

  Future<void> startForegroundService() =>
      _channel.invokeMethod<void>('startForegroundService');

  Future<void> stopForegroundService() =>
      _channel.invokeMethod<void>('stopForegroundService');

  Future<void> setKeepScreenOn({required bool enabled}) =>
      _channel.invokeMethod<void>('setKeepScreenOn', <String, Object>{
        'enabled': enabled,
      });

  /// CPU partial wake lock（锁屏保活）：持有期间锁屏不进深度休眠，
  /// 实例进程持续运行。由「锁屏保活」设置 + 实例运行状态驱动。
  Future<void> setCpuWakeLock({required bool enabled}) =>
      _channel.invokeMethod<void>('setCpuWakeLock', <String, Object>{
        'enabled': enabled,
      });

}

final platformGatewayProvider =
    Provider<PlatformGateway>((_) => PlatformGateway._());

/// 选图的结果：拷进聊天图片目录的文件名，和没能加入的张数。
class PickedImages {
  const PickedImages({required this.names, required this.failed});

  final List<String> names;
  final int failed;
}

/// 保存到相册的结果。
///
/// Android 10 起进系统相册（`Pictures/MoFox`）。更老的系统没有存储权限，存进了
/// 应用自己的图片目录，[path] 是它的位置。
class SavedImage {
  const SavedImage({this.inGallery = false, this.path, this.error});

  final bool inGallery;
  final String? path;

  /// 没存成时的原因；存成了时为 null。
  final String? error;
}

class KeepaliveStatus {
  const KeepaliveStatus({
    required this.notificationsGranted,
    required this.ignoringBatteryOptimizations,
    required this.foregroundServiceEnabled,
    required this.bootReceiverDeclared,
    required this.vendorAutostartInspectable,
  });

  factory KeepaliveStatus.fromMap(Map<String, Object?> map) {
    return KeepaliveStatus(
      notificationsGranted: map['notificationsGranted'] == true,
      ignoringBatteryOptimizations: map['ignoringBatteryOptimizations'] == true,
      foregroundServiceEnabled: map['foregroundServiceEnabled'] == true,
      bootReceiverDeclared: map['bootReceiverDeclared'] == true,
      vendorAutostartInspectable: map['vendorAutostartInspectable'] == true,
    );
  }

  final bool notificationsGranted;
  final bool ignoringBatteryOptimizations;
  final bool foregroundServiceEnabled;
  final bool bootReceiverDeclared;
  final bool vendorAutostartInspectable;
}
