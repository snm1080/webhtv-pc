/// MPC-BE slave API 宿主：给「固定倍速」用。
///
/// MPC-BE 没有倍速命令行开关（1.9.3 源码 `AppSettings.cpp` 开关表核过：
/// 只有 `/play`、`/close`、`/volume` 等，没有 rate/speed）。官方留的
/// 控制通道是 slave API（`mpcapi.h`）：以 `/slave <宿主窗口句柄>` 启动，
/// MPC-BE 用 `WM_COPYDATA` 回报连接与加载状态，宿主再发
/// `CMD_SETSPEED`（0xA0004008，参数为倍速字符串）。
///
/// 时机：MPC-BE 的 `SetPlayingRate` 在媒体未加载完成
/// （`m_eMediaLoadState != MLS_LOADED`）时直接返回，所以不能一启动就发，
/// 要等 `CMD_STATE=MLS_LOADED(2)` / `CMD_PLAYMODE=PS_PLAY(0)` /
/// `CMD_NOWPLAYING` 任一事件后再发；另加两次定时兜底，防事件漏接。
/// 重复发同一倍速只是多闪一次 OSD，不改变结果。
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
  bool _speedSent = false;
  bool _disposed = false;
  final List<Timer> _timers = [];

  @override
  int get hostWindow => _hwnd;

  static _WindowsMpcBeSlaveHost? create(double speed) {
    final host = _WindowsMpcBeSlaveHost._(formatExternalSpeed(speed));
    try {
      host._createWindow();
    } catch (_) {
      host.dispose();
      return null;
    }
    if (host._hwnd == 0) return null;
    _hosts[host._hwnd] = host;
    // 事件漏接兜底：加载慢的网络流可能几秒后才 loaded。
    for (final seconds in const [2, 5, 10]) {
      host._timers.add(
        Timer(Duration(seconds: seconds), host._sendSpeedIfReady),
      );
    }
    // 最长保留 2 分钟：够等加载，又不留常驻窗口。
    host._timers.add(Timer(const Duration(minutes: 2), host.dispose));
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
        if (int.tryParse(text.trim()) == _mlsLoaded) _sendSpeedIfReady();
      case _cmdPlayMode:
        if (int.tryParse(text.trim()) == _psPlay) _sendSpeedIfReady();
      case _cmdNowPlaying:
        _sendSpeedIfReady();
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

  void _sendSpeedIfReady() {
    if (_disposed || _speedSent || _mpcWindow == 0) return;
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
      _speedSent = true;
      // 发完留几秒再拆窗口：MPC-BE 后续状态消息发到已销毁窗口无害，
      // 但立刻拆可能赶在它处理完连接握手之前。
      _timers.add(Timer(const Duration(seconds: 5), dispose));
    } catch (_) {
      // 发送失败不影响播放本身；定时兜底还会再试（_speedSent 未置位）。
    } finally {
      calloc.free(copyData);
      malloc.free(text);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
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
