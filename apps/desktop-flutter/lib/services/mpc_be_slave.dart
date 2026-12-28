/// MPC-BE slave API 宿主：给「固定倍速」用。
///
/// MPC-BE 没有倍速命令行开关（1.9.3 源码 `AppSettings.cpp` 开关表核过：
/// 只有 `/play`、`/close`、`/volume` 等，没有 rate/speed）。官方留的
/// 控制通道是 slave API（`mpcapi.h`）：以 `/slave <宿主窗口句柄>` 启动，
/// MPC-BE 用 `WM_COPYDATA` 回报连接与加载状态，宿主再发
/// `CMD_SETSPEED`（0xA0004008，参数为倍速字符串）。
///
/// 时机（真机实测「大多时候生效、有时候 1x」的竞态，源码核过）：
/// `CMD_STATE=MLS_LOADED(2)` 在 `OnFilePostOpenMedia` 一开头就发，
/// 那时直播判定（时长为 0 → `m_bIsLiveOnline`）、自动播放都还没做；
/// 这时同步发 `CMD_SETSPEED`，`SetPlayingRate` 可能因图还没跑起来
/// `SetRate` 失败，或随后 `OnPlayPlay` 因直播判定把倍速重置回 1。
/// 旧版发一次就置位不再重发，于是偶发 1x。
/// 现在由 [MpcBeSpeedScheduler] 调度：`CMD_NOWPLAYING`（post-open
/// 末尾才发，直播判定与播放命令都已完成）到达时发，并延迟重发两次
/// 盖住瞬时失败；`CMD_STATE` 只排一次延迟发送；事件全漏时有盲发
/// 兜底定时。宿主常驻到 `CMD_DISCONNECT`（或被新一集的宿主替换），
/// 同一 MPC-BE 实例内切集（单实例转发/播放列表连播）时
/// `CMD_NOWPLAYING` 再来会再发。重复发同一倍速只是多闪一次 OSD。
///
/// 本文件只在 Windows 上真正建窗口；其他平台 [MpcBeSlaveHost.create]
/// 返回 null，调用方回落普通启动（倍速不生效，播放不受影响）。
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// slave 宿主的最小契约，方便测试注入假宿主。
abstract interface class MpcBeSlaveHost {
  /// 宿主窗口句柄，传给 MPC-BE 的 `/slave` 参数。
  int get hostWindow;

  /// 释放窗口与定时器。倍速发完或进程退出后调用都安全，可重复调用。
  void dispose();
}

/// 倍速字符串：`1.50` → `1.5`，`2.0` → `2`（MPC-BE 用 `_wtof` 解析）。
String formatExternalSpeed(double speed) {
  var text = speed.toStringAsFixed(2);
  while (text.contains('.') && text.endsWith('0')) {
    text = text.substring(0, text.length - 1);
  }
  if (text.endsWith('.')) text = text.substring(0, text.length - 1);
  return text;
}

// mpcapi.h 常量（MPC-BE 1.9.3）。
const int _cmdConnect = 0x50000000;
const int _cmdState = 0x50000001;
const int _cmdPlayMode = 0x50000002;
const int _cmdNowPlaying = 0x50000003;
const int _cmdDisconnect = 0x5000000B;
const int _cmdSetSpeed = 0xA0004008;
const int _mlsLoaded = 2;
const int _psPlay = 0;

/// 倍速发送调度（纯逻辑，可测；Windows 宿主只负责收发消息）。
///
/// [send] 真正发一条 `CMD_SETSPEED`；[ready] 为假（还没收到
/// `CMD_CONNECT`、不知道 MPC-BE 窗口）时发送顺延重试。
/// [timerFactory] 供测试注入假时钟。
class MpcBeSpeedScheduler {
  MpcBeSpeedScheduler({
    required void Function() send,
    required bool Function() ready,
    Timer Function(Duration, void Function())? timerFactory,
    DateTime Function()? nowFactory,
  }) : _send = send,
       _ready = ready,
       _timerFactory = timerFactory ?? Timer.new,
       _now = nowFactory ?? DateTime.now;

  final void Function() _send;
  final bool Function() _ready;
  final Timer Function(Duration, void Function()) _timerFactory;
  final DateTime Function() _now;

  final List<Timer> _timers = [];
  bool _disposed = false;
  bool _eventSendDone = false;
  bool _playSendDone = false;
  int _sendCount = 0;
  DateTime? _lastSendAt;
  String? _lastNowPlaying;
  DateTime? _lastNowPlayingAt;

  /// 每集最多发这么多次，防事件风暴刷 OSD。
  static const int maxSendsPerCycle = 10;

  /// 两次发送的最小间隔，事件扎堆时合并。
  static const Duration minInterval = Duration(milliseconds: 600);

  /// 启动盲发兜底：事件全漏（或加载极慢）时按这个节奏试发，
  /// 一旦事件触发的发送发生就全部取消。
  void start() {
    for (final seconds in const [5, 10, 20, 40, 70]) {
      _schedule(Duration(seconds: seconds), () {
        if (!_eventSendDone) _trySend();
      });
    }
  }

  /// `CMD_STATE`：loaded 只排延迟发送——它在 post-open 开头就到，
  /// 立刻发会被随后的直播判定/播放命令重置（见文件头注释）。
  void onState(int state) {
    if (state != _mlsLoaded) return;
    _schedule(const Duration(milliseconds: 800), _trySend);
  }

  /// `CMD_NOWPLAYING`：post-open 末尾才发，是最可靠的发送点；
  /// 立即发一次，再延迟重发两次盖瞬时 `SetRate` 失败。
  /// 同一实例切下一集时文本变化，视为新一轮重新发；
  /// 相同文本短时间内重复到达只算一次。
  void onNowPlaying(String text) {
    final now = _now();
    if (text == _lastNowPlaying &&
        _lastNowPlayingAt != null &&
        now.difference(_lastNowPlayingAt!) < const Duration(seconds: 10)) {
      return;
    }
    _lastNowPlaying = text;
    _lastNowPlayingAt = now;
    _eventSendDone = true;
    _playSendDone = false;
    _sendCount = 0;
    _trySend();
    _schedule(const Duration(milliseconds: 1500), _trySend);
    _schedule(const Duration(seconds: 4), _trySend);
  }

  /// `CMD_PLAYMODE=PS_PLAY`：每轮第一次播放时补发一次
  /// （暂停后恢复不补，免得覆盖用户手动改的倍速）。
  void onPlayMode(int mode) {
    if (mode != _psPlay || _playSendDone) return;
    _playSendDone = true;
    _eventSendDone = true;
    _schedule(minInterval, _trySend);
  }

  void _trySend() {
    if (_disposed || _sendCount >= maxSendsPerCycle) return;
    if (!_ready()) {
      _schedule(const Duration(seconds: 2), _trySend);
      return;
    }
    final now = _now();
    final last = _lastSendAt;
    if (last != null && now.difference(last) < minInterval) {
      _schedule(minInterval - now.difference(last), _trySend);
      return;
    }
    _lastSendAt = now;
    _sendCount++;
    _send();
  }

  void _schedule(Duration delay, void Function() action) {
    if (_disposed) return;
    _timers.add(
      _timerFactory(delay, () {
        if (!_disposed) action();
      }),
    );
  }

  void dispose() {
    _disposed = true;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
  }
}

const int _wmCopyData = 0x004A;
const int _wmDestroy = 0x0002;

final class _CopyDataStruct extends Struct {
  @UintPtr()
  external int dwData;

  @Uint32()
  external int cbData;

  external Pointer<Void> lpData;
}

final class _WndClassExW extends Struct {
  @Uint32()
  external int cbSize;

  @Uint32()
  external int style;

  external Pointer<NativeFunction<_WndProcNative>> lpfnWndProc;

  @Int32()
  external int cbClsExtra;

  @Int32()
  external int cbWndExtra;

  external Pointer<Void> hInstance;

  external Pointer<Void> hIcon;

  external Pointer<Void> hCursor;

  external Pointer<Void> hbrBackground;

  external Pointer<Utf16> lpszMenuName;

  external Pointer<Utf16> lpszClassName;

  external Pointer<Void> hIconSm;
}

typedef _WndProcNative =
    IntPtr Function(IntPtr hwnd, Uint32 msg, IntPtr wParam, IntPtr lParam);

typedef _RegisterClassExWNative = Uint16 Function(Pointer<_WndClassExW>);
typedef _RegisterClassExW = int Function(Pointer<_WndClassExW>);
typedef _CreateWindowExWNative =
    IntPtr Function(
      Uint32 exStyle,
      Pointer<Utf16> className,
      Pointer<Utf16> windowName,
      Uint32 style,
      Int32 x,
      Int32 y,
      Int32 width,
      Int32 height,
      IntPtr parent,
      IntPtr menu,
      Pointer<Void> instance,
      Pointer<Void> param,
    );
typedef _CreateWindowExW =
    int Function(
      int exStyle,
      Pointer<Utf16> className,
      Pointer<Utf16> windowName,
      int style,
      int x,
      int y,
      int width,
      int height,
      int parent,
      int menu,
      Pointer<Void> instance,
      Pointer<Void> param,
    );
typedef _DestroyWindowNative = Int32 Function(IntPtr hwnd);
typedef _DestroyWindow = int Function(int hwnd);
typedef _DefWindowProcWNative =
    IntPtr Function(IntPtr hwnd, Uint32 msg, IntPtr wParam, IntPtr lParam);
typedef _DefWindowProcW =
    int Function(int hwnd, int msg, int wParam, int lParam);
typedef _SendMessageWNative =
    IntPtr Function(IntPtr hwnd, Uint32 msg, IntPtr wParam, IntPtr lParam);
typedef _SendMessageW = int Function(int hwnd, int msg, int wParam, int lParam);
typedef _GetModuleHandleWNative = Pointer<Void> Function(Pointer<Utf16>);
typedef _GetModuleHandleW = Pointer<Void> Function(Pointer<Utf16>);

class _User32 {
  _User32._()
    : registerClassExW = _lib.lookupFunction<
        _RegisterClassExWNative,
        _RegisterClassExW
      >('RegisterClassExW'),
      createWindowExW = _lib.lookupFunction<
        _CreateWindowExWNative,
        _CreateWindowExW
      >('CreateWindowExW'),
      destroyWindow = _lib.lookupFunction<_DestroyWindowNative, _DestroyWindow>(
        'DestroyWindow',
      ),
      defWindowProcW = _lib.lookupFunction<
        _DefWindowProcWNative,
        _DefWindowProcW
      >('DefWindowProcW'),
      sendMessageW = _lib.lookupFunction<_SendMessageWNative, _SendMessageW>(
        'SendMessageW',
      );

  static final DynamicLibrary _lib = DynamicLibrary.open('user32.dll');
  static final _User32 instance = _User32._();

  final _RegisterClassExW registerClassExW;
  final _CreateWindowExW createWindowExW;
  final _DestroyWindow destroyWindow;
  final _DefWindowProcW defWindowProcW;
  final _SendMessageW sendMessageW;
}

Pointer<Void> _moduleHandle() {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final getModuleHandleW = kernel32.lookupFunction<
    _GetModuleHandleWNative,
    _GetModuleHandleW
  >('GetModuleHandleW');
  return getModuleHandleW(nullptr);
}

/// Windows 实现：一个隐藏窗口 + WM_COPYDATA 收发。
///
/// 窗口建在调用线程（Flutter UI 线程）上，消息由 Flutter 的 Windows
/// 消息泵分发；`WM_COPYDATA` 是同步 SendMessage，窗口过程在同一线程
/// 被调用，所以可以用 `Pointer.fromFunction` 的静态回调。
class _WindowsMpcBeSlaveHost implements MpcBeSlaveHost {
  _WindowsMpcBeSlaveHost._(this._speedText);

  static final Map<int, _WindowsMpcBeSlaveHost> _hosts = {};
  static bool _classRegistered = false;
  static const String _className = 'WebHTVMpcBeSlaveHost';

  final String _speedText;
  int _hwnd = 0;
  int _mpcWindow = 0;
  bool _disposed = false;
  late final MpcBeSpeedScheduler _scheduler = MpcBeSpeedScheduler(
    send: _sendSpeed,
    ready: () => !_disposed && _mpcWindow != 0,
  );
  Timer? _capTimer;

  @override
  int get hostWindow => _hwnd;

  static _WindowsMpcBeSlaveHost? create(double speed) {
    // 新一集的宿主替换旧宿主：MPC-BE 的 hMasterWnd 只指向最新一个，
    // 旧宿主留着也收不到事件，只会堆隐藏窗口。
    for (final old in _hosts.values.toList()) {
      old.dispose();
    }
    final host = _WindowsMpcBeSlaveHost._(formatExternalSpeed(speed));
    try {
      host._createWindow();
    } catch (_) {
      host.dispose();
      return null;
    }
    if (host._hwnd == 0) return null;
    _hosts[host._hwnd] = host;
    host._scheduler.start();
    // 常驻到 CMD_DISCONNECT / 被新宿主替换；上限只是防泄漏兜底，
    // 要够覆盖同一实例内连播多集。
    host._capTimer = Timer(const Duration(hours: 6), host.dispose);
    return host;
  }

  void _createWindow() {
    final user32 = _User32.instance;
    final instance = _moduleHandle();
    final className = _className.toNativeUtf16();
    try {
      if (!_classRegistered) {
        final wndClass = calloc<_WndClassExW>();
        try {
          wndClass.ref
            ..cbSize = sizeOf<_WndClassExW>()
            ..style = 0
            ..lpfnWndProc = Pointer.fromFunction<_WndProcNative>(
              _windowProc,
              0,
            )
            ..cbClsExtra = 0
            ..cbWndExtra = 0
            ..hInstance = instance
            ..hIcon = nullptr
            ..hCursor = nullptr
            ..hbrBackground = nullptr
            ..lpszMenuName = nullptr
            ..lpszClassName = className
            ..hIconSm = nullptr;
          // 类已注册时 RegisterClassExW 返回 0 且错误为已存在，不算失败：
          // 后面的 CreateWindowExW 能建出来才算数。
          user32.registerClassExW(wndClass);
          _classRegistered = true;
        } finally {
          calloc.free(wndClass);
        }
      }
      _hwnd = user32.createWindowExW(
        0,
        className,
        nullptr,
        0, // WS_OVERLAPPED，不可见（不带 WS_VISIBLE）
        0,
        0,
        0,
        0,
        0,
        0,
        instance,
        nullptr,
      );
    } finally {
      malloc.free(className);
    }
  }

  static int _windowProc(int hwnd, int msg, int wParam, int lParam) {
    final host = _hosts[hwnd];
    if (msg == _wmCopyData && host != null && lParam != 0) {
      host._onCopyData(Pointer<_CopyDataStruct>.fromAddress(lParam));
      return 1;
    }
    if (msg == _wmDestroy) {
      _hosts.remove(hwnd);
      return 0;
    }
    return _User32.instance.defWindowProcW(hwnd, msg, wParam, lParam);
  }

  void _onCopyData(Pointer<_CopyDataStruct> data) {
    final command = data.ref.dwData;
    final text = _readUtf16(data.ref.lpData, data.ref.cbData);
    switch (command) {
      case _cmdConnect:
        _mpcWindow = int.tryParse(text.trim()) ?? 0;
      case _cmdState:
        _scheduler.onState(int.tryParse(text.trim()) ?? -1);
      case _cmdPlayMode:
        _scheduler.onPlayMode(int.tryParse(text.trim()) ?? -1);
      case _cmdNowPlaying:
        _scheduler.onNowPlaying(text);
      case _cmdDisconnect:
        dispose();
    }
  }

  String _readUtf16(Pointer<Void> data, int byteCount) {
    if (data == nullptr || byteCount <= 0) return '';
    final units = data.cast<Uint16>().asTypedList(byteCount ~/ 2);
    final end = units.indexOf(0);
    return String.fromCharCodes(end < 0 ? units : units.sublist(0, end));
  }

  void _sendSpeed() {
    if (_disposed || _mpcWindow == 0) return;
    final text = _speedText.toNativeUtf16();
    final copyData = calloc<_CopyDataStruct>();
    try {
      copyData.ref
        ..dwData = _cmdSetSpeed
        ..cbData = (_speedText.length + 1) * 2
        ..lpData = text.cast<Void>();
      _User32.instance.sendMessageW(
        _mpcWindow,
        _wmCopyData,
        _hwnd,
        copyData.address,
      );
    } catch (_) {
      // 发送失败不影响播放本身；调度器的重发还会再试。
    } finally {
      calloc.free(copyData);
      malloc.free(text);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _scheduler.dispose();
    _capTimer?.cancel();
    _capTimer = null;
    if (_hwnd != 0) {
      _hosts.remove(_hwnd);
      try {
        _User32.instance.destroyWindow(_hwnd);
      } catch (_) {}
      _hwnd = 0;
    }
  }
}

/// 创建 MPC-BE slave 宿主；非 Windows 或建窗失败返回 null。
MpcBeSlaveHost? createMpcBeSlaveHost(double speed) {
  if (!Platform.isWindows) return null;
  return _WindowsMpcBeSlaveHost.create(speed);
}
