/// 外部本地播放器（PotPlayer / VLC / mpv 等）。
///
/// 职责只有两件：**探测**本机装着哪些常见播放器，**启动**其中一个去打开一个
/// 已经解析好的媒体地址。
///
/// 不在这里做的事：
/// - 不解析站点、不碰 Header。地址由调用方给——播放器页交的是**本地代理地址**，
///   Header 注入已经在代理层完成（`proxy_server.dart`）。外部播放器拿不到
///   Cookie/Referer，所以也不能直接把站点原始地址给它；
/// - 不管代理会话生命周期。会话活多久由 `AppState` 决定，本层只负责拉起进程；
/// - 不读设置。选哪个播放器、路径存哪，都是调用方的事。
///
/// 平台：只探测 Windows。Linux/macOS 返回空表，由「手动指定」兜底——探测路径
/// 写死一整套 POSIX 发行版差异（`/usr/bin` vs `/usr/local/bin` vs `.app` 包）
/// 收益远小于成本，而手动指定一条路径就够了。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'mpc_be_slave.dart';

export 'mpc_be_slave.dart'
    show MpcBeSlaveHost, MpcBeSpeedScheduler, formatExternalSpeed;

/// 一个可用的外部播放器。
class ExternalPlayer {
  const ExternalPlayer({required this.name, required this.executable});

  /// 显示名，用于菜单与设置页。
  final String name;

  /// 可执行文件的绝对路径。
  final String executable;

  @override
  String toString() => 'ExternalPlayer($name, $executable)';

  @override
  bool operator ==(Object other) =>
      other is ExternalPlayer &&
      other.name == name &&
      other.executable == executable;

  @override
  int get hashCode => Object.hash(name, executable);
}

/// 启动结果。
///
/// 失败必须带回原因：静默返回 `false` 会让用户点完不知道发生了什么，
/// 而这条路径的失败原因（路径失效、地址不是 http、进程起不来）各不相同，
/// 提示文案也不同。
class ExternalPlayerLaunchResult {
  const ExternalPlayerLaunchResult.success() : ok = true, error = null;

  const ExternalPlayerLaunchResult.failure(this.error) : ok = false;

  final bool ok;
  final String? error;
}

/// 外部播放器探测与启动。
abstract final class ExternalPlayers {
  /// 已知播放器：显示名 → 相对安装根目录的候选路径。
  ///
  /// 登记路径先列出，再列出默认目录；顺序即列表优先级。
  static const Map<String, List<String>> _knownPlayerPaths = {
    'PotPlayer': [
      r'DAUM\PotPlayer\PotPlayerMini64.exe',
      r'DAUM\PotPlayer\PotPlayerMini.exe',
    ],
    'VLC': [r'VideoLAN\VLC\vlc.exe'],
    'mpv': [r'mpv\mpv.exe'],
    'MPC-BE': [r'MPC-BE x64\mpc-be64.exe', r'MPC-BE\mpc-be.exe'],
    'MPC-HC': [r'MPC-HC\mpc-hc64.exe', r'MPC-HC\mpc-hc.exe'],
  };

  /// 探测本机已安装的播放器。
  ///
  /// [registeredCommands] 可注入注册表读出的命令，避免测试依赖宿主安装情况。
  static List<ExternalPlayer> detect({
    bool Function(String path)? exists,
    Map<String, String>? environment,
    String? operatingSystem,
    Map<String, List<String>>? registeredCommands,
  }) {
    final os = operatingSystem ?? Platform.operatingSystem;
    if (os != 'windows') return const [];

    final env = environment ?? Platform.environment;
    final fileExists = exists ?? _fileExists;
    final commands = registeredCommands ?? _readRegisteredCommands();
    final roots = <String>[
      ?_nonEmpty(env['ProgramFiles']),
      ?_nonEmpty(env['ProgramFiles(x86)']),
      ?_nonEmpty(env['ProgramW6432']),
      if (_nonEmpty(env['LOCALAPPDATA']) case final local?) '$local\\Programs',
    ];

    final found = <ExternalPlayer>[];
    final seen = <String>{};
    void add(String name, String? candidate) {
      if (candidate == null || !fileExists(candidate)) return;
      if (seen.add(normalizeExecutablePath(candidate))) {
        found.add(ExternalPlayer(name: name, executable: candidate));
      }
    }

    for (final entry in _knownPlayerPaths.entries) {
      for (final command in commands[entry.key] ?? const <String>[]) {
        add(entry.key, _executableFromCommand(command, env));
      }
      for (final relative in entry.value) {
        for (final root in roots) {
          add(entry.key, '$root\\$relative');
        }
      }
    }
    return found;
  }

  /// 只接受独立的绝对程序路径，不能包含命令参数或脚本。
  static bool isExecutablePath(String path) {
    final value = path.trim();
    if (value.isEmpty || value.contains(RegExp(r'["\x00-\x1f<>|?*]'))) {
      return false;
    }
    final windows =
        RegExp(r'^[a-zA-Z]:[/\\]').hasMatch(value) || value.startsWith(r'\\');
    if (windows || Platform.isWindows) {
      return windows &&
          value.toLowerCase().endsWith('.exe') &&
          !value.substring(2).contains(':');
    }
    return value.startsWith('/') &&
        !RegExp(r'\.(bat|cmd|ps1|sh)$', caseSensitive: false).hasMatch(value);
  }

  /// Windows 路径身份只用于比较，不改变显示或启动路径。
  static String normalizeExecutablePath(String path) {
    final value = path.trim();
    if (Platform.isWindows || p.windows.isAbsolute(value)) {
      return p.windows.normalize(value).replaceAll('\\', '/').toLowerCase();
    }
    return p.posix.normalize(value);
  }

  static String? _executableFromCommand(
    String command,
    Map<String, String> environment,
  ) {
    final expanded = command.trim().replaceAllMapped(RegExp(r'%([^%]+)%'), (
      match,
    ) {
      final key = match[1]!.toLowerCase();
      for (final entry in environment.entries) {
        if (entry.key.toLowerCase() == key) return entry.value;
      }
      return match[0]!;
    });
    final match = RegExp(
      r'^(?:"([^"]+\.exe)"|([^"\r\n]+?\.exe))(?=\s|$)',
      caseSensitive: false,
    ).firstMatch(expanded);
    return match?.group(1) ?? match?.group(2);
  }

  static Map<String, List<String>> _readRegisteredCommands() {
    const appPathRoots = [
      r'HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths',
      r'HKLM:\Software\Microsoft\Windows\CurrentVersion\App Paths',
      r'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths',
    ];
    const protocols = {
      'PotPlayer': ['potplayer', 'potplayer64'],
      'VLC': ['vlc'],
      'mpv': ['mpv'],
    };
    final keys = <String, List<String>>{
      for (final entry in _knownPlayerPaths.entries)
        entry.key: [
          for (final name
              in entry.value.map((path) => path.split(r'\').last).toSet())
            for (final root in appPathRoots) '$root\\$name',
          for (final protocol in protocols[entry.key] ?? const <String>[])
            'Registry::HKEY_CLASSES_ROOT\\$protocol\\shell\\open\\command',
        ],
    };
    final script =
        '''
\$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new(\$false)
\$keys = ConvertFrom-Json '${jsonEncode(keys)}'
\$result = @{}
foreach (\$player in \$keys.PSObject.Properties) {
  \$values = @()
  foreach (\$key in \$player.Value) {
    if (Test-Path -LiteralPath \$key) {
      \$value = (Get-Item -LiteralPath \$key).GetValue('')
      if (\$value -is [string]) { \$values += \$value }
    }
  }
  \$result[\$player.Name] = \$values
}
ConvertTo-Json -InputObject \$result -Compress
''';
    final encoded = base64Encode([
      for (final unit in script.codeUnits) ...[unit & 0xff, unit >> 8],
    ]);
    try {
      final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
      final result = Process.runSync(
        '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
        [
          '-NoLogo',
          '-NoProfile',
          '-NonInteractive',
          '-EncodedCommand',
          encoded,
        ],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      if (result.exitCode != 0) return const {};
      final decoded = jsonDecode((result.stdout as String).trim());
      if (decoded is! Map) return const {};
      return {
        for (final entry in decoded.entries)
          if (entry.key is String && entry.value is List)
            entry.key as String: (entry.value as List)
                .whereType<String>()
                .toList(),
      };
    } catch (_) {
      return const {};
    }
  }

  /// 本地文件系统路径：Windows 盘符（`D:\` / `D:/`）、UNC
  /// （`\\server\share`）或 POSIX 绝对路径。
  ///
  /// 只判形状、不碰文件系统：这里回答的是「这个字符串该被当成路径还是地址」，
  /// 路径存不存在由播放器自己报错——探测一次磁盘并不会让启动更可靠，反而会
  /// 让网络盘/挂载点在探测与启动之间发生变化。
  static bool isLocalFilePath(String target) {
    final value = target.trim();
    if (value.isEmpty) return false;
    if (RegExp(r'^[a-zA-Z]:[/\\]').hasMatch(value)) return true;
    if (value.startsWith(r'\\')) return true;
    return value.startsWith('/');
  }

  /// 能交给原生播放器的目标：http(s) 地址、`file://` URI，或
  /// [isLocalFilePath] 认定的本地路径。
  ///
  /// 其它协议（`ftp://`、`rtsp://`、`magnet:`、`javascript:` …）一律拒绝：
  /// 外部播放器是我们拉起的**独立进程**，参数里出现「看起来像协议」的字符串
  /// 就该当场拒绝，而不是把它当路径交给对方自己解释。
  static bool isPlayableTarget(String target) {
    final value = target.trim();
    if (isLocalFilePath(value)) return true;
    final lower = value.toLowerCase();
    return lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('file://');
  }

  /// 待播地址是否正好由「本站自己的包服务器」提供：[url] 的 origin
  /// （scheme + host + 端口）与本站 `site.api` 的 origin **逐字相等**。
  ///
  /// 背景：dou 等包的网盘「代理」画质解析出的地址指向包自己的回环代理
  /// （如 `http://127.0.0.1:2333/proxy/quark/...`），并附带一份 Cookie
  /// header。包内代理在服务端自带凭据——手动外调只交 url 不带 header
  /// 也能播（真机实测），这份 header 对这类地址纯属冗余。因此自动分流
  /// 闸门对「同源于本站 api」的地址不再被 headers 挡下。
  ///
  /// 钥匙必须是**恰等于本站 api 的 origin**，不是「长得像回环/内网」：
  /// 同为 127.0.0.1 的别的端口、别的服务一律不算；公网地址同理，只认
  /// 与 api 同源。[siteApi] 带路径/尾斜杠先规范化再比；它不是 http(s)
  /// 或解析不出 host 时按不命中处理。默认端口按 scheme 归一
  /// （`http://example.com` 与 `http://example.com:80` 视为同源）。
  static bool isSiteServerTarget(String url, String? siteApi) {
    final apiOrigin = _httpOrigin(siteApi);
    if (apiOrigin == null) return false;
    final urlOrigin = _httpOrigin(url);
    return urlOrigin != null && urlOrigin == apiOrigin;
  }

  /// 取 http(s) 地址的规范化 origin；非 http(s)、无 host、解析失败
  /// 一律返回 null（调用方按不命中处理）。
  static String? _httpOrigin(String? value) {
    final text = value?.trim() ?? '';
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text);
    if (uri == null) return null;
    if (!uri.isScheme('http') && !uri.isScheme('https')) return null;
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return null;
    // Uri.port 在未显式写端口时返回 scheme 的默认端口，两边口径一致。
    return '${uri.scheme.toLowerCase()}://$host:${uri.port}';
  }

  /// 是不是 MPC-BE（按可执行文件名判断，与探测表的登记一致）。
  ///
  /// 显示名是用户可改的（选择框允许改名），只有文件名可靠——改名成
  /// 「VLC」的 PotPlayer 仍按文件名走 PotPlayer 协议，同理这里认文件名。
  static bool isMpcBe(String executable) {
    final fileName = executable
        .trim()
        .split(RegExp(r'[/\\]'))
        .last
        .toLowerCase();
    return fileName == 'mpc-be.exe' || fileName == 'mpc-be64.exe';
  }

  /// 是不是 MPV（按可执行文件名判断，口径与 [isMpcBe] 一致；
  /// 裸 `mpv` 是 Linux 探测表里的登记名；`mpvnet.exe` 是 mpv.net
  /// 前端的可执行名，它本质仍是 mpv，一并认）。
  static bool isMpv(String executable) {
    final fileName = executable
        .trim()
        .split(RegExp(r'[/\\]'))
        .last
        .toLowerCase();
    return fileName == 'mpv.exe' ||
        fileName == 'mpvnet.exe' ||
        fileName == 'mpv';
  }

  /// 有「播完自关」命令行契约的播放器：MPC-BE 靠 `/play /close`、
  /// MPV 靠 `--idle=no`（见 [launch]）。调用方靠这类播放器的进程
  /// 退出推断「这一集播完了」；其他播放器的退出无法区分播完与
  /// 手动关窗，不作数。
  static bool supportsCloseWhenFinished(String executable) =>
      isMpcBe(executable) || isMpv(executable);

  /// 启动播放器打开 [url]。
  ///
  /// 输入接受 http(s) 媒体地址、`file://` URI 与本地文件绝对路径
  /// （见 [isPlayableTarget]），其它协议一律拒绝。
  ///
  /// PotPlayer 的 `potplayer://` 只是**远程地址**的原生协议包装：本地路径必须
  /// 给裸路径，`potplayer://D:\a.mkv` 会被当成 URL 的 host，路径直接丢。
  ///
  /// [closeWhenFinished] 请求「播完自关」：MPC-BE（`/play /close`）与
  /// MPV（`--idle=no`）有对应的命令行契约（见实现处注释），其他播放器
  /// 传了也只当没传，argv 与未开启时逐字一致。
  ///
  /// [onStarted] 把拉起的进程交回给调用方（用来等它退出）。缺省的启动
  /// 方式随之分岔：没人等退出时仍用 detached（进程与应用脱钩）；有人等
  /// 时改用普通模式——detached 进程的 `exitCode` 永远不会完成。注入了
  /// [starter] 时一律用注入的，进程原样转交 [onStarted]。
  ///
  /// [speed] 是固定倍速（1 = 不固定，argv 与未开启时逐字一致）：
  /// - MPV/mpv.net：命令行 `--speed=<值>`，每集启动都带，连播不丢；
  /// - MPC-BE：没有倍速命令行开关，走 slave API——以
  ///   `/slave <宿主句柄>` 启动，加载完成后宿主发 `CMD_SETSPEED`
  ///   （见 `mpc_be_slave.dart`）。宿主建不起来时回落普通启动，
  ///   只是倍速不生效，不挡播放；
  /// - 其他播放器没有等价契约，传了也只当没传。
  /// [slaveHostFactory] 供测试注入假宿主。
  static Future<ExternalPlayerLaunchResult> launch({
    required String executable,
    required String url,
    bool Function(String path)? exists,
    Future<Process> Function(String executable, List<String> arguments)?
    starter,
    bool closeWhenFinished = false,
    void Function(Process process)? onStarted,
    double speed = 1,
    MpcBeSlaveHost? Function(double speed)? slaveHostFactory,
  }) async {
    final target = url.trim();
    final exe = executable.trim();
    if (exe.isEmpty) {
      return const ExternalPlayerLaunchResult.failure('还没有选择外部播放器');
    }
    if (!isExecutablePath(exe)) {
      return const ExternalPlayerLaunchResult.failure('播放器路径必须是独立程序文件路径');
    }
    if (!isPlayableTarget(target)) {
      return const ExternalPlayerLaunchResult.failure(
        '当前地址既不是 http(s) 地址，也不是本地文件路径，无法交给外部播放器',
      );
    }
    final fileExists = exists ?? _fileExists;
    if (!fileExists(exe)) {
      return ExternalPlayerLaunchResult.failure('播放器文件不存在：$exe');
    }
    final fileName = exe.split(RegExp(r'[/\\]')).last.toLowerCase();
    // 与 alist-tvbox 浏览器入口一致；本地路径与 `file://` 给裸目标，其他播放器
    // 仍接收普通媒体 URL。
    final remote =
        target.toLowerCase().startsWith('http://') ||
        target.toLowerCase().startsWith('https://');
    final argument =
        remote &&
            (fileName == 'potplayermini64.exe' ||
                fileName == 'potplayermini.exe')
        ? 'potplayer://$target'
        : target;
    // 「播完自关」的命令行契约有两家：MPC-BE 的 `/play` 保证加载后立即
    // 播放（否则它可能只把地址挂上不播），`/close` 让它在播完后自己
    // 退出；MPV 本来就播完即退，但用户配置可能开 idle/keep-open 把它
    // 留住，`--idle=no` 强制播完退出（命令行优先于配置文件）。调用方
    // 正是靠这个退出推断「这一集播完了」。开关写在目标之前，与两家
    // 各自的 `[开关] [文件]` 顺序一致；其他播放器没有等价开关，
    // argv 保持原样。
    final fixedSpeed = normalizeExternalSpeed(speed);
    MpcBeSlaveHost? slaveHost;
    if (fixedSpeed != 1 && isMpcBe(exe)) {
      slaveHost = (slaveHostFactory ?? createMpcBeSlaveHost)(fixedSpeed);
    }
    final arguments = isMpcBe(exe)
        ? <String>[
            if (slaveHost != null) ...['/slave', '${slaveHost.hostWindow}'],
            if (closeWhenFinished || slaveHost != null) '/play',
            if (closeWhenFinished) '/close',
            argument,
          ]
        : isMpv(exe)
        ? <String>[
            if (closeWhenFinished) '--idle=no',
            if (fixedSpeed != 1)
              '--speed=${formatExternalSpeed(fixedSpeed)}',
            argument,
          ]
        : <String>[argument];
    try {
      final process = await (starter ??
          (onStarted == null ? _startDetached : _startWatched))(
        exe,
        arguments,
      );
      onStarted?.call(process);
      return const ExternalPlayerLaunchResult.success();
    } catch (error) {
      slaveHost?.dispose();
      return ExternalPlayerLaunchResult.failure('启动播放器失败：$error');
    }
  }

  /// 固定倍速归一化：非法值（NaN/无穷/≤0）回落 1（不固定），
  /// 其余钳到 [0.25, 4]——MPC-BE `SetPlayingRate` 低于 0.125 会暂停，
  /// MPV `--speed` 也没必要给到离谱的值。
  static double normalizeExternalSpeed(double speed) {
    if (!speed.isFinite || speed <= 0) return 1;
    return speed.clamp(0.25, 4).toDouble();
  }

  static Future<Process> _startDetached(
    String executable,
    List<String> arguments,
  ) => Process.start(executable, arguments, mode: ProcessStartMode.detached);

  /// 普通模式拉起：进程与应用保持父子关系，`exitCode` 会在退出时完成。
  static Future<Process> _startWatched(
    String executable,
    List<String> arguments,
  ) async {
    final process = await Process.start(executable, arguments);
    // 普通模式下子进程的输出是管道：没人读，写满就会把子进程卡住。
    // GUI 播放器基本不输出，但排空兜底——监视退出不该反过来影响播放。
    process.stdout.listen((_) {}, onError: (_) {});
    process.stderr.listen((_) {}, onError: (_) {});
    return process;
  }

  static bool _fileExists(String path) {
    try {
      return File(path).existsSync();
    } catch (_) {
      return false;
    }
  }

  static String? _nonEmpty(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }
}
