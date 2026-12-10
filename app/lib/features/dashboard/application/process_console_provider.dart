import 'dart:async';

import 'package:flutter/foundation.dart' show Uint8List, listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:mofox_android/core/platform/platform_gateway.dart';
import 'package:mofox_android/core/platform/screen_wake_lock.dart';
import 'package:mofox_android/core/runtime/runtime_bridge.dart';
import 'package:mofox_android/core/utils/app_logger.dart';
import 'package:mofox_android/core/utils/log_redaction.dart';
import 'package:mofox_android/features/chat/application/chat_history_store.dart';
import 'package:mofox_android/features/chat/domain/chat_ports.dart';
import 'package:mofox_android/features/instance/domain/instance.dart';
import 'package:mofox_android/features/settings/application/app_settings_provider.dart';
import 'package:mofox_android/features/troubleshooting/application/error_report_provider.dart';

class ProcessConsoleState {
  const ProcessConsoleState({
    required this.status,
    required this.botLogs,
    required this.snowlumaLogs,
    this.activeInstanceId,
    this.busyAction,
    this.errorMessage,
    this.snowlumaQrPayload,
    this.snowlumaWebuiUrl,
    this.snowlumaManualPanel = false,
    this.snowlumaManualPayload,
    this.botReady = false,
  });

  factory ProcessConsoleState.initial() => const ProcessConsoleState(
        status: <String, String>{'bot': 'stopped', 'snowluma': 'stopped'},
        botLogs: <String>[],
        snowlumaLogs: <String>[],
      );

  final Map<String, String> status;
  final List<String> botLogs;
  final List<String> snowlumaLogs;

  /// 当前占用原生单实例进程槽位的实例。
  ///
  /// Bot 与 SnowLuma 的原生托管器都是全局唯一的，因此裸的 [botStatus] / [snowlumaStatus]
  /// 不能直接用于任意实例卡片。界面应通过 [botStatusFor] / [snowlumaStatusFor]
  /// 读取实例作用域内的状态。
  final String? activeInstanceId;
  final String? busyAction;
  final String? errorMessage;
  final String? snowlumaQrPayload;

  /// SnowLuma WebUI 地址（含 token），从 snowluma 日志解析。
  /// 形如 `http://127.0.0.1:5099/?token=xxx`。
  final String? snowlumaWebuiUrl;

  /// 手动打开的登录面板（SnowLuma 运行中点击「SnowLuma」按钮触发）。
  /// 用于已登录后重新扫码 / 切换 QQ 账号；与自动弹出的扫码流程互不影响。
  final bool snowlumaManualPanel;

  /// 手动面板的实时虚拟屏幕截图（file:hostPath#version）。
  final String? snowlumaManualPayload;

  /// Bot 是否已完全启动，以日志里的「Neo-MoFox Bot 启动成功」为准。
  ///
  /// 进程在跑不等于可用：从进程启动到完全就绪有几十秒，这段时间交给 Bot 的
  /// 消息会丢。
  final bool botReady;

  bool get isBusy => busyAction != null;
  String get botStatus => status['bot'] ?? 'stopped';
  String get snowlumaStatus => status['snowluma'] ?? 'stopped';

  bool get hasRunningProcess =>
      botStatus == 'running' || snowlumaStatus == 'running';

  bool isActiveInstance(String instanceId) =>
      activeInstanceId != null && activeInstanceId == instanceId;

  String botStatusFor(String instanceId) =>
      isActiveInstance(instanceId) ? botStatus : 'stopped';

  String snowlumaStatusFor(String instanceId) =>
      isActiveInstance(instanceId) ? snowlumaStatus : 'stopped';

  ProcessConsoleState copyWith({
    Map<String, String>? status,
    List<String>? botLogs,
    List<String>? snowlumaLogs,
    Object? activeInstanceId = _sentinel,
    Object? busyAction = _sentinel,
    Object? errorMessage = _sentinel,
    Object? snowlumaQrPayload = _sentinel,
    Object? snowlumaWebuiUrl = _sentinel,
    bool? snowlumaManualPanel,
    Object? snowlumaManualPayload = _sentinel,
    bool? botReady,
  }) =>
      ProcessConsoleState(
        status: status ?? this.status,
        botLogs: botLogs ?? this.botLogs,
        snowlumaLogs: snowlumaLogs ?? this.snowlumaLogs,
        activeInstanceId: identical(activeInstanceId, _sentinel)
            ? this.activeInstanceId
            : activeInstanceId as String?,
        busyAction: identical(busyAction, _sentinel)
            ? this.busyAction
            : busyAction as String?,
        errorMessage: identical(errorMessage, _sentinel)
            ? this.errorMessage
            : errorMessage as String?,
        snowlumaQrPayload: identical(snowlumaQrPayload, _sentinel)
            ? this.snowlumaQrPayload
            : snowlumaQrPayload as String?,
        snowlumaWebuiUrl: identical(snowlumaWebuiUrl, _sentinel)
            ? this.snowlumaWebuiUrl
            : snowlumaWebuiUrl as String?,
        snowlumaManualPanel: snowlumaManualPanel ?? this.snowlumaManualPanel,
        snowlumaManualPayload: identical(snowlumaManualPayload, _sentinel)
            ? this.snowlumaManualPayload
            : snowlumaManualPayload as String?,
        botReady: botReady ?? this.botReady,
      );
}

const Object _sentinel = Object();

class ProcessConsoleNotifier extends Notifier<ProcessConsoleState> {
  /// SnowLuma 监控循环与补拍共用的虚拟屏幕截图（rootfs 内路径）。
  /// 手动面板的常规刷新直接读这个文件，不再自起 ffmpeg 管线。
  static const String _snowlumaScreenGuestPath =
      '/root/snowluma/cache/screen.png';

  /// 上次刷新面板时的画面内容，用于廉价轮询的变更检测。
  Uint8List? _lastManualScreenBytes;

  /// screen.png 的宿主侧路径，由首次抓拍的任务结果建立。
  String? _manualScreenHostPath;
  StreamSubscription<ProcessEvent>? _events;
  Timer? _statusTimer;

  /// 同步忙标志：防止快速点击在 Riverpod 状态传播前绕过 isBusy 守卫。
  bool _actionInProgress = false;

  /// 锁屏保活当前是否已持有（本地缓存，避免每 3 秒重复走平台通道）。
  bool _cpuWakeLockHeld = false;

  @override
  ProcessConsoleState build() {
    ref.onDispose(() {
      unawaited(_events?.cancel());
      _statusTimer?.cancel();
    });
    final runtime = ref.read(runtimeBridgeProvider);
    _events = runtime.processEvents().listen(_onProcessEvent);
    _statusTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(refreshStatus()),
    );
    unawaited(refreshStatus());
    return ProcessConsoleState.initial();
  }

  Future<void> startBot(Instance instance) {
    if (!_canActivate(instance.id)) return Future<void>.value();
    return _runBotAction(
      action: 'start',
      busyLabel: '启动中',
      instance: instance,
      run: (runtime) async =>
          runtime.startProcess('bot', args: await _botArgs(instance)),
    );
  }

  Future<void> stopBot() => _runBotAction(
        action: 'stop',
        busyLabel: '停止中',
        run: (runtime) => runtime.stopProcess('bot'),
      );

  Future<void> restartBot(Instance instance) {
    if (!_canActivate(instance.id)) return Future<void>.value();
    return _runBotAction(
      action: 'restart',
      busyLabel: '重启中',
      instance: instance,
      run: (runtime) async =>
          runtime.restartProcess('bot', args: await _botArgs(instance)),
    );
  }

  Future<void> startSnowluma(Instance instance) {
    if (!_canActivate(instance.id)) return Future<void>.value();
    appLogger.i(
      'process: startSnowluma instance=${instance.id}',
    );
    return ref.read(screenWakeLockProvider).keepAwakeWhile(
          () => _runSnowlumaAction(
            action: 'start-snowluma',
            busyLabel: 'SnowLuma 启动中',
            instance: instance,
            run: (runtime) async {
              final args = _snowlumaArgs(instance);
              appLogger.i('process: starting snowluma process');
              await runtime.startProcess('snowluma', args: args);
              // 给 snowluma 进程 2 秒稳定时间，避免 refreshStatus 读到刚启动还未就绪的状态
              await Future<void>.delayed(const Duration(seconds: 2));
            },
          ),
        );
  }

  Future<void> stopSnowluma() => _runSnowlumaAction(
        action: 'stop-snowluma',
        busyLabel: 'SnowLuma 停止中',
        run: (runtime) => runtime.stopProcess('snowluma'),
      );

  /// 取消正在进行的 SnowLuma 扫码登录。
  /// 新流程中 SnowLuma 进程直接启动，取消登录 = 停止 snowluma 进程。
  /// 不在这里清 snowlumaQrPayload——由调用方在 pop sheet 后清，
  /// 避免此处 setState 触发 listener 在 sheet 关闭动画中二次 pop 导致崩溃。
  Future<void> cancelSnowlumaLogin() async {
    appLogger.i('process: cancelSnowlumaLogin (stop snowluma process)');
    final runtime = ref.read(runtimeBridgeProvider);
    try {
      await runtime.stopProcess('snowluma');
      final status = <String, String>{
        ...state.status,
        'snowluma': 'stopped',
      };
      state = state.copyWith(
        status: status,
        activeInstanceId:
            status['bot'] == 'running' ? state.activeInstanceId : null,
      );
      await refreshStatus();
    } catch (error) {
      appLogger.e('process: cancelSnowlumaLogin failed', error: error);
    }
  }

  Future<void> restartSnowluma(Instance instance) {
    if (!_canActivate(instance.id)) return Future<void>.value();
    return ref.read(screenWakeLockProvider).keepAwakeWhile(
          () => _runSnowlumaAction(
            action: 'restart-snowluma',
            busyLabel: 'SnowLuma 重启中',
            instance: instance,
            run: (runtime) async {
              await runtime.restartProcess(
                'snowluma',
                args: _snowlumaArgs(instance),
              );
            },
          ),
        );
  }

  /// 删除活动实例前停止它占用的全部原生进程。
  ///
  /// 与普通按钮动作不同，这个方法会把失败继续抛给删除事务，确保停止失败时不会
  /// 继续删除目录或本地记录。
  Future<void> stopActiveInstance(String instanceId) async {
    if (!state.isActiveInstance(instanceId)) return;
    if (_actionInProgress || state.isBusy) {
      throw StateError('另一个进程操作尚未完成');
    }
    _actionInProgress = true;
    final runtime = ref.read(runtimeBridgeProvider);
    state = state.copyWith(busyAction: 'delete-stop', errorMessage: null);
    try {
      if (state.botStatus != 'stopped') {
        await runtime.stopProcess('bot');
      }
      if (state.snowlumaStatus != 'stopped') {
        await runtime.stopProcess('snowluma');
      }
      state = state.copyWith(
        status: <String, String>{
          ...state.status,
          'bot': 'stopped',
          'snowluma': 'stopped',
        },
        activeInstanceId: null,
        snowlumaQrPayload: null,
        snowlumaWebuiUrl: null,
      );
      await refreshStatus();
      if (state.hasRunningProcess && state.isActiveInstance(instanceId)) {
        throw StateError('进程仍在运行');
      }
    } catch (error) {
      appLogger.e('process: stop active instance failed', error: error);
      state = state.copyWith(errorMessage: '停止实例进程失败：$error');
      rethrow;
    } finally {
      state = state.copyWith(busyAction: null);
      _actionInProgress = false;
    }
  }

  /// 锁屏保活同步：设置开启 + 任一实例运行 → 持有 CPU partial wake lock，
  /// 否则释放。refreshStatus 每 3 秒跑一次，天然覆盖开关切换、进程启停
  /// 和 app 被杀拉活后的状态恢复；本地标志保证平台调用只在边沿触发。
  Future<void> _syncCpuWakeLock() async {
    final enabled =
        ref.read(appSettingsProvider).valueOrNull?.lockScreenKeepAlive ?? false;
    final shouldHold = enabled && state.hasRunningProcess;
    if (shouldHold == _cpuWakeLockHeld) return;
    _cpuWakeLockHeld = shouldHold;
    try {
      await ref
          .read(platformGatewayProvider)
          .setCpuWakeLock(enabled: shouldHold);
    } on Object catch (error) {
      _cpuWakeLockHeld = false;
      appLogger.w('cpu-wake-lock: set enabled=$shouldHold failed: $error');
    }
  }

  Future<void> refreshStatus() async {
    try {
      final snapshot = await ref.read(runtimeBridgeProvider).processStatus();
      final status = <String, String>{
        ...state.status,
        if (snapshot['bot'] != null) 'bot': snapshot['bot']!,
        if (snapshot['snowluma'] != null) 'snowluma': snapshot['snowluma']!,
      };
      final rawActiveInstanceId = snapshot['activeInstanceId'];
      final hasRunningProcess =
          status['bot'] == 'running' || status['snowluma'] == 'running';
      final activeInstanceId = !hasRunningProcess
          ? null
          : rawActiveInstanceId != null && rawActiveInstanceId.isNotEmpty
              ? rawActiveInstanceId
              : state.activeInstanceId;
      state = state.copyWith(
        status: status,
        activeInstanceId: activeInstanceId,
        errorMessage: null,
        botReady: status['bot'] == 'running' && state.botReady,
      );
      await _syncCpuWakeLock();
    } catch (error) {
      appLogger.w('process: refreshStatus failed: $error');
      state = state.copyWith(errorMessage: '刷新进程状态失败：$error');
    }
  }

  Future<void> _runBotAction({
    required String action,
    required String busyLabel,
    required Future<void> Function(RuntimeBridge runtime) run,
    Instance? instance,
  }) async {
    // 同步守卫：快速点击时 state.isBusy 还没传播，用本地标志挡住。
    if (_actionInProgress || state.isBusy) return;
    _actionInProgress = true;
    appLogger.i(
      'process: bot $action'
      '${instance == null ? '' : ' instance=${instance.id}'}',
    );
    final runtime = ref.read(runtimeBridgeProvider);
    // 启动、重启、停止都要把"已就绪"清掉：下一次就绪以新一轮日志为准。
    state = state.copyWith(
      busyAction: action,
      errorMessage: null,
      botReady: false,
    );
    _appendBotLog(
      '[control] $busyLabel'
      '${instance == null ? '' : '：${instance.name}'}',
    );
    try {
      await run(runtime);
      final status = <String, String>{
        ...state.status,
        'bot': action == 'stop' ? 'stopped' : 'running',
      };
      state = state.copyWith(
        status: status,
        activeInstanceId: action == 'stop'
            ? status['snowluma'] == 'running'
                ? state.activeInstanceId
                : null
            : instance!.id,
      );
      await refreshStatus();
    } catch (error) {
      appLogger.e('process: bot $action failed', error: error);
      state = state.copyWith(errorMessage: '$busyLabel失败：$error');
      _appendBotLog('[control] $busyLabel失败：$error');
    } finally {
      state = state.copyWith(busyAction: null);
      _actionInProgress = false;
    }
  }

  Future<void> _runSnowlumaAction({
    required String action,
    required String busyLabel,
    required Future<void> Function(RuntimeBridge runtime) run,
    Instance? instance,
  }) async {
    if (_actionInProgress || state.isBusy) return;
    _actionInProgress = true;
    appLogger.i('process: snowluma $action');
    final runtime = ref.read(runtimeBridgeProvider);
    state = state.copyWith(
      busyAction: action,
      errorMessage: null,
      snowlumaQrPayload: null,
    );
    _appendSnowlumaLog('[control] $busyLabel');
    try {
      await run(runtime);
      final status = <String, String>{
        ...state.status,
        'snowluma': action == 'stop-snowluma' ? 'stopped' : 'running',
      };
      state = state.copyWith(
        status: status,
        activeInstanceId: action == 'stop-snowluma'
            ? status['bot'] == 'running'
                ? state.activeInstanceId
                : null
            : instance!.id,
        snowlumaWebuiUrl:
            action == 'stop-snowluma' ? null : state.snowlumaWebuiUrl,
      );
      await refreshStatus();
    } catch (error) {
      appLogger.e('process: snowluma $action failed', error: error);
      state = state.copyWith(
        errorMessage: '$busyLabel失败：$error',
        snowlumaQrPayload: null,
      );
      _appendSnowlumaLog('[control] $busyLabel失败：$error');
    } finally {
      state = state.copyWith(busyAction: null);
      _actionInProgress = false;
    }
  }

  /// 把 UI 侧的弹窗决策写进 SnowLuma 日志 Tab。
  /// 真机上没有 adb 时，这是唯一能看到"弹窗为什么开/关"的窗口。
  void appendSnowlumaNote(String message) {
    _appendSnowlumaLog('[ui] $message');
  }

  /// 快捷登录：向虚拟屏幕里的 QQ 窗口发送回车，触发 QQ 的"登录"默认按钮。
  /// QQ 记住账号时启动显示的是快捷登录窗口而非二维码，需要这一步。
  Future<void> quickLoginQq() async {
    final runtime = ref.read(runtimeBridgeProvider);
    _appendSnowlumaLog('[control] 发送快捷登录指令…');
    try {
      final result = await runtime.runInstallTask('qqQuickLogin');
      for (final line in result.logs) {
        _appendSnowlumaLog(line);
      }
      if (!result.success) {
        _appendSnowlumaLog('[control] 快捷登录指令失败: ${result.error}');
      }
    } on Object catch (error) {
      _appendSnowlumaLog('[control] 快捷登录指令异常: $error');
    }
    // 回车后 QQ 界面即将切换：立即补拍一帧，不等周期轮询。
    if (state.snowlumaManualPanel) {
      unawaited(refreshManualScreen());
    }
    unawaited(refreshStatus());
  }

  /// 触屏操控虚拟屏幕：把截图上的点按换算为 Xvfb 800x600 坐标并执行左键单击。
  /// [dx]/[dy] 为点按处在"去除上下留边后的 4:3 画面"内的像素偏移，
  /// [boxWidth] 为该画面的渲染宽度（用于等比换算）。
  Future<void> touchVirtualScreen({
    required double dx,
    required double dy,
    required double boxWidth,
  }) async {
    final x = (dx * 800 / boxWidth).round().clamp(0, 799);
    final y = (dy * 800 / boxWidth).round().clamp(0, 599);
    final runtime = ref.read(runtimeBridgeProvider);
    _appendSnowlumaLog('[touch] 点击虚拟屏幕 ($x, $y)…');
    try {
      final result = await runtime.virtualTouch(x, y);
      for (final line in result.logs) {
        _appendSnowlumaLog(line);
      }
      if (!result.success) {
        _appendSnowlumaLog('[touch] 点击失败: ${result.error}');
      }
    } on Object catch (error) {
      _appendSnowlumaLog('[touch] 点击异常: $error');
    }
    // 触屏后画面即将变化：立即补拍一帧，不等周期轮询。
    if (state.snowlumaManualPanel) {
      unawaited(refreshManualScreen());
    }
    unawaited(refreshStatus());
  }

  /// 手动打开登录面板（SnowLuma 运行中）：抓取一张虚拟屏幕截图用于展示。
  Future<void> openManualLoginPanel() async {
    state = state.copyWith(snowlumaManualPanel: true);
    await refreshManualScreen();
  }

  /// 关闭手动登录面板。
  void closeManualLoginPanel() {
    state = state.copyWith(
      snowlumaManualPanel: false,
      snowlumaManualPayload: null,
    );
  }

  /// 抓取一张虚拟屏幕截图并更新手动面板画面。
  /// 面板常规刷新已改走 [pollManualScreen] 的文件读取；本方法只在
  /// 首次打开、触屏/快捷登录后补拍、screen.png 缺失时按需起 ffmpeg。
  Future<void> refreshManualScreen() async {
    final runtime = ref.read(runtimeBridgeProvider);
    try {
      final result = await runtime.runInstallTask('snowlumaScreenshot');
      final payload = result.qrPayload;
      if (result.success && payload != null && payload.isNotEmpty) {
        final version = DateTime.now().microsecondsSinceEpoch;
        state = state.copyWith(
          snowlumaManualPayload: '$payload#$version',
        );
        if (payload.startsWith('file:')) {
          _manualScreenHostPath = payload.substring('file:'.length);
        }
        // 同步变更检测基线，避免下一条轮询把同一帧再发一次。
        _lastManualScreenBytes =
            await runtime.readFileBytes(_snowlumaScreenGuestPath);
      } else {
        _appendSnowlumaLog('[control] 截屏失败: ${result.error}');
      }
    } on Object catch (error) {
      _appendSnowlumaLog('[control] 截屏异常: $error');
    }
  }

  /// 廉价刷新：直接读 screen.png（宿主侧普通文件，走 readFileBytes 通道，
  /// 不起 proot）。画面未变不触发 UI 重建；文件还没产出时退回主动抓拍。
  Future<void> pollManualScreen() async {
    if (!state.snowlumaManualPanel) return;
    final hostPath = _manualScreenHostPath;
    if (hostPath == null) {
      await refreshManualScreen();
      return;
    }
    final runtime = ref.read(runtimeBridgeProvider);
    try {
      final bytes = await runtime.readFileBytes(_snowlumaScreenGuestPath);
      if (bytes.isEmpty || listEquals(bytes, _lastManualScreenBytes)) return;
      _lastManualScreenBytes = bytes;
      final version = DateTime.now().microsecondsSinceEpoch;
      state = state.copyWith(
        snowlumaManualPayload: 'file:$hostPath#$version',
      );
    } on Object catch (error) {
      _appendSnowlumaLog('[control] 面板画面刷新失败: $error');
    }
  }

  void _onProcessEvent(ProcessEvent event) {
    if (event.name == 'bot') {
      _appendBotLog(event.line);
      if (!state.botReady && _isBotReadyLine(event.line)) {
        state = state.copyWith(botReady: true);
      }
    } else if (event.name == 'snowluma') {
      // 检测 QR 码标记行：进程脚本后台监控 QR 文件并输出 MOFOX_QR_IMAGE=<path>
      if (event.line.startsWith('MOFOX_QR_IMAGE=')) {
        final hostPath = event.line.substring('MOFOX_QR_IMAGE='.length);
        // SnowLuma 刷新二维码时会覆盖同一个 screen.png。附加只用于 UI 缓存键的
        // 版本号，让 Riverpod listener 能识别同路径的新图片并触发弹窗刷新。
        final version = DateTime.now().microsecondsSinceEpoch;
        final payload = 'file:$hostPath#$version';
        appLogger.i(
          'process: snowluma QR from process stream (len=${payload.length})',
        );
        // 先更新 payload 再写日志：日志触发的 listener 重入要能看到新 payload，
        // 否则会按"payload 已清除"的错误理由把刚要打开的弹窗又收起。
        state = state.copyWith(snowlumaQrPayload: payload);
        _appendSnowlumaLog('[control] 检测到二维码截图更新 (v$version)');
        return;
      }
      // 登录成功标记：旧版靠日志里的「配置加载」，新版原生直接给 MOFOX_LOGIN_OK=
      if (event.line.contains('配置加载') ||
          event.line.startsWith('MOFOX_LOGIN_OK=')) {
        appLogger.i('process: snowluma login success detected');
        state = state.copyWith(snowlumaQrPayload: null);
      }
      // 解析 SnowLuma WebUI 地址（含 token）
      // 新版原生直接输出 MOFOX_WEBUI_URL=<url>；旧版日志形如：
      // [WebUi] WebUi User Panel Url: http://127.0.0.1:5099/?token=xxx
      final mofoxWebuiMatch = RegExp(
        r'MOFOX_WEBUI_URL=(https?://\S+)',
      ).firstMatch(event.line);
      final webuiMatch = mofoxWebuiMatch ??
          RegExp(
            r'WebUi User Panel Url:\s*(https?://[^\s]+)',
          ).firstMatch(event.line);
      if (webuiMatch != null) {
        final url = webuiMatch.group(1)!;
        appLogger.i('process: snowluma webui url detected');
        state = state.copyWith(snowlumaWebuiUrl: url);
      }
      _appendSnowlumaLog(event.line);
    }
    if (event.line.contains('exited with')) {
      // 进程退出时清理对应的 WebUI 地址与二维码 payload，
      // 避免下次启动后弹窗直接展示上一轮的过期二维码。
      if (event.name == 'snowluma') {
        state = state.copyWith(
          snowlumaWebuiUrl: null,
          snowlumaQrPayload: null,
        );
      } else if (event.name == 'bot') {
        state = state.copyWith(botReady: false);
      }
      unawaited(refreshStatus());
    }
  }

  void _appendBotLog(String line) {
    final safeLine = redactSensitiveLogLine(line);
    errorReportNotifier.addProcessLine(source: 'Bot', line: safeLine);
    state = state.copyWith(
      botLogs: _tail(<String>[...state.botLogs, safeLine]),
    );
  }

  void _appendSnowlumaLog(String line) {
    final safeLine = redactSensitiveLogLine(line);
    errorReportNotifier.addProcessLine(source: 'SnowLuma', line: safeLine);
    state = state.copyWith(
      snowlumaLogs: _tail(<String>[...state.snowlumaLogs, safeLine]),
    );
  }

  Future<Map<String, String>> _botArgs(Instance instance) async {
    // 设置还没读到时按默认值（开启）处理。
    final chatBridge = ref
            .read(appSettingsProvider)
            .valueOrNull
            ?.chatBridgeEnabled ??
        true;
    final chatImageDir = chatBridge
        ? await _chatImageDirectoryOf(instance.id)
        : null;
    return <String, String>{
      'instanceId': instance.id,
      'repoPath': instance.repoPath,
      // bot 进程脚本用这些写适配器 config.toml（自愈块）并把核心
      // 分支对齐到实例的 channel（修复 channel 被克隆忽略的历史 bug）。
      'botQq': instance.botQq,
      'botNickname': instance.botNickname,
      'wsPort': instance.wsPort.toString(),
      'channel': instance.channel,
      // 聊天桥：开启时适配器改监听内部端口，原 WS 端口让给启动器内的代理。
      // 关闭时不传，原生层让适配器继续监听 WS 端口，链路与从前一致。
      if (chatBridge) ...<String, String>{
        'chatBridge': '1',
        'onebotPort': chatBridgePortFor(instance.wsPort).toString(),
        'ownerQq': instance.ownerQq,
        // 窗口发图片要经过的目录：代理在这里开一个只听回环地址的取图服务。
        if (chatImageDir != null) 'chatImageDir': chatImageDir,
      },
    };
  }

  /// 找不到图片目录就当没有：Bot 照常启动，只是聊天窗口发不了图。
  Future<String?> _chatImageDirectoryOf(String instanceId) async {
    try {
      return await ref.read(chatImageDirectoryProvider)(instanceId);
    } catch (error) {
      appLogger.w('process: 找不到聊天图片目录 instance=$instanceId: $error');
      return null;
    }
  }

  Map<String, String> _snowlumaArgs(Instance instance) => <String, String>{
        'instanceId': instance.id,
        'botQq': instance.botQq,
        // wsPort 供原生脚本在 onebot.json 丢失时按当前实例端口自愈重建。
        'wsPort': instance.wsPort.toString(),
      };

  bool _canActivate(String instanceId) {
    final activeInstanceId = state.activeInstanceId;
    if (!state.hasRunningProcess || activeInstanceId == instanceId) {
      return true;
    }
    state = state.copyWith(
      errorMessage: activeInstanceId == null
          ? '已有身份未知的进程正在运行，请先停止后再切换实例'
          : '另一个实例正在运行，请先停止后再切换实例',
    );
    return false;
  }
}

/// Bot 完全启动时打出的那一行。
///
/// 控制台输出会保留颜色转义码，比对前先去掉，免得文案被转义码切开。
bool _isBotReadyLine(String line) => line
    .replaceAll(_ansiEscapePattern, '')
    .contains('Neo-MoFox Bot 启动成功');

final RegExp _ansiEscapePattern =
    RegExp(r'\x1B(?:[@-Z\\-_]|\[[0-9;?]*[ -/]*[@-~])');

List<String> _tail(List<String> logs) {
  final start = logs.length > _maxLogs ? logs.length - _maxLogs : 0;
  return logs.sublist(start);
}

const int _maxLogs = 400;

final processConsoleProvider =
    NotifierProvider<ProcessConsoleNotifier, ProcessConsoleState>(
  ProcessConsoleNotifier.new,
);
