import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:webhtv_pc/services/external_player.dart';
import 'package:webhtv_pc/services/ui_preferences_store.dart';

void main() {
  late Directory temp;
  late String settingsPath;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('webhtv-phase9-external');
    settingsPath = '${temp.path}${Platform.pathSeparator}settings.json';
  });

  tearDown(() {
    try {
      temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Map<String, Object?> readRaw() {
    final file = File(settingsPath);
    if (!file.existsSync()) return const {};
    return jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  }

  group('探测（ExternalPlayers.detect）', () {
    test('非 Windows 一律返回空表', () {
      final found = ExternalPlayers.detect(
        registeredCommands: const {},
        operatingSystem: 'linux',
        environment: const {'ProgramFiles': r'C:\Program Files'},
        exists: (_) => true,
      );
      expect(found, isEmpty, reason: 'POSIX 发行版差异不做探测，交给手动指定');
    });

    test('按安装根目录找到播放器，顺序即优先级', () {
      const env = {
        'ProgramFiles': r'C:\Program Files',
        'ProgramFiles(x86)': r'C:\Program Files (x86)',
      };
      final found = ExternalPlayers.detect(
        registeredCommands: const {},
        operatingSystem: 'windows',
        environment: env,
        exists: (path) =>
            path == r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe' ||
            path == r'C:\Program Files\VideoLAN\VLC\vlc.exe',
      );
      expect(found.map((p) => p.name).toList(), ['PotPlayer', 'VLC']);
      expect(
        found.first.executable,
        r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe',
      );
    });

    test('32 位程序目录也是合法安装位置', () {
      final found = ExternalPlayers.detect(
        registeredCommands: const {},
        operatingSystem: 'windows',
        environment: const {
          'ProgramFiles': r'C:\Program Files',
          'ProgramFiles(x86)': r'C:\Program Files (x86)',
        },
        exists: (path) =>
            path == r'C:\Program Files (x86)\VideoLAN\VLC\vlc.exe',
      );
      expect(found.single.name, 'VLC');
    });

    test('用户级安装目录（%LOCALAPPDATA%\\Programs）也被覆盖', () {
      final found = ExternalPlayers.detect(
        registeredCommands: const {},
        operatingSystem: 'windows',
        environment: const {
          'ProgramFiles': r'C:\Program Files',
          'LOCALAPPDATA': r'C:\Users\someone\AppData\Local',
        },
        exists: (path) =>
            path == r'C:\Users\someone\AppData\Local\Programs\mpv\mpv.exe',
      );
      expect(found.single.name, 'mpv');
    });

    test('PotPlayer 64 位缺失时回落到 32 位可执行文件', () {
      final found = ExternalPlayers.detect(
        registeredCommands: const {},
        operatingSystem: 'windows',
        environment: const {'ProgramFiles': r'C:\Program Files'},
        exists: (path) =>
            path == r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini.exe',
      );
      expect(found.single.executable, endsWith('PotPlayerMini.exe'));
    });

    test('同一 exe 被多个相同根目录命中时只出现一次', () {
      final found = ExternalPlayers.detect(
        registeredCommands: const {},
        operatingSystem: 'windows',
        environment: const {
          'ProgramFiles': r'C:\Program Files',
          'ProgramW6432': r'C:\Program Files',
        },
        exists: (path) => path == r'C:\Program Files\VideoLAN\VLC\vlc.exe',
      );
      expect(found.length, 1);
    });

    test('三个根目录都缺席时返回空表而不是瞎猜', () {
      final found = ExternalPlayers.detect(
        registeredCommands: const {},
        operatingSystem: 'windows',
        environment: const {},
        exists: (_) => true,
      );
      expect(found, isEmpty);
    });
  });

  group('注册表检测回归', () {
    test('失效 App Paths 后继续查浏览器协议的带空格路径', () {
      final found = ExternalPlayers.detect(
        operatingSystem: 'windows',
        environment: const {'ProgramFiles': r'C:\Program Files'},
        registeredCommands: const {
          'PotPlayer': [
            '"G:\\PotPlayer\\PotPlayerMini64.exe" ',
            r'G:\Pure Codec\x64\PotPlayerMini64.exe "%1"',
          ],
        },
        exists: (path) => path == r'G:\Pure Codec\x64\PotPlayerMini64.exe',
      );
      expect(found.single.name, 'PotPlayer');
      expect(found.single.executable, r'G:\Pure Codec\x64\PotPlayerMini64.exe');
    });

    test('带引号的 App Paths 允许非默认安装盘', () {
      final found = ExternalPlayers.detect(
        operatingSystem: 'windows',
        environment: const {},
        registeredCommands: const {
          'PotPlayer': [r'"D:\Media Apps\PotPlayerMini64.exe"'],
        },
        exists: (path) => path == r'D:\Media Apps\PotPlayerMini64.exe',
      );
      expect(found.single.executable, r'D:\Media Apps\PotPlayerMini64.exe');
    });

    test('协议命令剥离参数并展开环境变量', () {
      final found = ExternalPlayers.detect(
        operatingSystem: 'windows',
        environment: const {'LOCALAPPDATA': r'D:\User Apps'},
        registeredCommands: const {
          'PotPlayer': [r'"%localappdata%\PotPlayer\Player.exe" "%1"'],
        },
        exists: (path) => path == r'D:\User Apps\PotPlayer\Player.exe',
      );
      expect(found.single.executable, r'D:\User Apps\PotPlayer\Player.exe');
    });

    test('注册路径和不同的默认安装路径全部保留', () {
      final found = ExternalPlayers.detect(
        operatingSystem: 'windows',
        environment: const {'ProgramFiles': r'C:\Program Files'},
        registeredCommands: const {
          'PotPlayer': [r'"D:\PotPlayer\PotPlayerMini64.exe" "%1"'],
        },
        exists: (path) =>
            path == r'D:\PotPlayer\PotPlayerMini64.exe' ||
            path == r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe',
      );
      expect(found.map((p) => p.executable).toList(), [
        r'D:\PotPlayer\PotPlayerMini64.exe',
        r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe',
      ]);
    });

    test('同族多登记、多目录及等价路径去重，基础名称不带编号', () {
      final found = ExternalPlayers.detect(
        operatingSystem: 'windows',
        environment: const {'ProgramFiles': r'C:\Program Files'},
        registeredCommands: const {
          'PotPlayer': [
            r'"D:\Portable\PotPlayerMini64.exe" "%1"',
            r'"d:/portable/POTPLAYERMINI64.EXE"',
            r'"D:\Portable\inner\..\PotPlayerMini64.exe"',
            r'"E:\Portable\PotPlayerMini.exe"',
          ],
        },
        exists: (_) => true,
      );
      expect(
        found.where((p) => p.name == 'PotPlayer').map((p) => p.executable),
        [
          r'D:\Portable\PotPlayerMini64.exe',
          r'E:\Portable\PotPlayerMini.exe',
          r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe',
          r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini.exe',
        ],
      );
      expect(found.map((p) => p.name).toSet(), {
        'PotPlayer',
        'VLC',
        'mpv',
        'MPC-BE',
        'MPC-HC',
      });
    });

    test('所有注册项失效时回落到默认目录', () {
      final found = ExternalPlayers.detect(
        operatingSystem: 'windows',
        environment: const {'ProgramFiles': r'C:\Program Files'},
        registeredCommands: const {
          'PotPlayer': [r'"D:\Removed\PotPlayerMini64.exe" "%1"'],
        },
        exists: (path) =>
            path == r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe',
      );
      expect(
        found.single.executable,
        r'C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe',
      );
    });

    test('没有可执行文件路径的协议命令不被当作播放器', () {
      final found = ExternalPlayers.detect(
        operatingSystem: 'windows',
        environment: const {},
        registeredCommands: const {
          'PotPlayer': ['potplayer://%1', '"D:\\Broken\\Player.exe'],
        },
        exists: (_) => true,
      );
      expect(found, isEmpty);
    });
  });

  group('启动（ExternalPlayers.launch）', () {
    test('未配置播放器时拒绝并说明原因', () async {
      final result = await ExternalPlayers.launch(
        executable: '  ',
        url: 'http://a/1.m3u8',
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('还没有选择外部播放器'));
    });

    test('独立程序路径之外的旧配置不允许启动脚本或带参数命令', () async {
      for (final path in [
        r'D:\Players\run.cmd',
        r'"D:\Players\player.exe" --arg',
        'player.exe',
      ]) {
        var started = false;
        final result = await ExternalPlayers.launch(
          executable: path,
          url: 'http://127.0.0.1:9/media',
          exists: (_) => true,
          starter: (_, _) async {
            started = true;
            return _FakeProcess();
          },
        );
        expect(result.ok, isFalse, reason: path);
        expect(started, isFalse);
      }
    });

    test('非 http(s)/本地路径的协议一律拒绝交给外部进程', () async {
      for (final target in [
        'ftp://media.example/a.mkv',
        'rtsp://media.example/live',
        'magnet:?xt=urn:btih:0000',
        'javascript:alert(1)',
        'movie.mkv',
      ]) {
        var started = false;
        final result = await ExternalPlayers.launch(
          executable: r'D:\PotPlayer\PotPlayerMini64.exe',
          url: target,
          exists: (_) => true,
          starter: (_, _) async {
            started = true;
            return _FakeProcess();
          },
        );
        expect(result.ok, isFalse, reason: target);
        expect(result.error, contains('http(s)'), reason: target);
        expect(started, isFalse, reason: target);
      }
    });

    test('可执行文件不存在时拒绝，且不启动进程', () async {
      var started = false;
      final result = await ExternalPlayers.launch(
        executable: r'D:\gone\Player.exe',
        url: 'http://127.0.0.1:9/p/token/abc',
        exists: (path) => false,
        starter: (_, _) async {
          started = true;
          throw UnimplementedError('不该被调用');
        },
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('播放器文件不存在'));
      expect(started, isFalse);
    });

    test('改成任意显示名的 PotPlayer 仍按文件名使用唯一协议参数', () async {
      const renamed = ExternalPlayer(
        name: '自定义名称 VLC',
        executable: r'D:\PotPlayer\PotPlayerMini64.exe',
      );
      String? usedExe;
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: renamed.executable,
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        starter: (executable, arguments) async {
          usedExe = executable;
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedExe, r'D:\PotPlayer\PotPlayerMini64.exe');
      expect(usedArgs, ['potplayer://http://127.0.0.1:51234/p/token/YWJj']);
    });

    test('32 位 PotPlayer 路径大小写不同仍使用协议调用', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\播放器\POTPLAYERMINI.EXE',
        url: 'http://media.example/p/token/1@16514?name=a%20b.mp4',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, [
        'potplayer://http://media.example/p/token/1@16514?name=a%20b.mp4',
      ]);
    });

    test('mpv 继续接收原始媒体 URL 而不是 PotPlayer 协议', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\mpv\mpv.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['http://127.0.0.1:51234/p/token/YWJj']);
    });

    test('启动抛错时把原因带回，不吞掉', () async {
      final result = await ExternalPlayers.launch(
        executable: r'D:\PotPlayer\PotPlayerMini64.exe',
        url: 'https://cdn.example.com/a.m3u8',
        exists: (_) => true,
        starter: (_, _) async => throw const ProcessException('x', ['y']),
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('启动播放器失败'));
    });

    test('地址前后空白不影响启动', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\VLC\vlc.exe',
        url: '  https://cdn.example.com/a.m3u8  ',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['https://cdn.example.com/a.m3u8']);
    });
  });

  group('固定倍速（ExternalPlayers.launch speed）', () {
    test('mpvnet 带 --speed，播完自关参数保留', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'C:\Program Files\mpv.net\mpvnet.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        closeWhenFinished: true,
        speed: 1.5,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, [
        '--idle=no',
        '--speed=1.5',
        'http://127.0.0.1:51234/p/token/YWJj',
      ]);
    });

    test('MPC-BE 走 slave：/slave 句柄在 /play /close 之前', () async {
      List<String>? usedArgs;
      double? hostSpeed;
      final host = _FakeSlaveHost(4242);
      final result = await ExternalPlayers.launch(
        executable: r'C:\Program Files\MPC-BE x64\mpc-be64.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        closeWhenFinished: true,
        speed: 1.25,
        slaveHostFactory: (speed) {
          hostSpeed = speed;
          return host;
        },
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(hostSpeed, 1.25);
      expect(usedArgs, [
        '/slave',
        '4242',
        '/play',
        '/close',
        'http://127.0.0.1:51234/p/token/YWJj',
      ]);
      expect(host.disposed, isFalse, reason: '宿主要活到加载完成后发倍速');
    });

    test('MPC-BE slave 宿主建不起来时回落普通启动', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'C:\Program Files\MPC-BE x64\mpc-be64.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        closeWhenFinished: true,
        speed: 2,
        slaveHostFactory: (_) => null,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, [
        '/play',
        '/close',
        'http://127.0.0.1:51234/p/token/YWJj',
      ]);
    });

    test('倍速 1（不固定）时不建 slave 宿主、argv 不变', () async {
      List<String>? usedArgs;
      var factoryCalled = false;
      final result = await ExternalPlayers.launch(
        executable: r'C:\Program Files\MPC-BE x64\mpc-be64.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        closeWhenFinished: true,
        speed: 1,
        slaveHostFactory: (_) {
          factoryCalled = true;
          return _FakeSlaveHost(1);
        },
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(factoryCalled, isFalse);
      expect(usedArgs, [
        '/play',
        '/close',
        'http://127.0.0.1:51234/p/token/YWJj',
      ]);
    });

    test('启动失败时释放 slave 宿主', () async {
      final host = _FakeSlaveHost(4242);
      final result = await ExternalPlayers.launch(
        executable: r'C:\Program Files\MPC-BE x64\mpc-be64.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        speed: 1.5,
        slaveHostFactory: (_) => host,
        starter: (_, _) async => throw const ProcessException('mpc', []),
      );
      expect(result.ok, isFalse);
      expect(host.disposed, isTrue);
    });

    test('其他播放器不吃倍速参数', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\VLC\vlc.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        speed: 1.5,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['http://127.0.0.1:51234/p/token/YWJj']);
    });

    test('倍速归一化：非法回落 1，超范围钳制', () {
      expect(ExternalPlayers.normalizeExternalSpeed(double.nan), 1);
      expect(ExternalPlayers.normalizeExternalSpeed(0), 1);
      expect(ExternalPlayers.normalizeExternalSpeed(-2), 1);
      expect(ExternalPlayers.normalizeExternalSpeed(0.1), 0.25);
      expect(ExternalPlayers.normalizeExternalSpeed(10), 4);
      expect(ExternalPlayers.normalizeExternalSpeed(1.5), 1.5);
      expect(formatExternalSpeed(1.5), '1.5');
      expect(formatExternalSpeed(2), '2');
      expect(formatExternalSpeed(1.25), '1.25');
    });

    test('倍速调度：NOWPLAYING 立即发并延迟重发，STATE 只排延迟', () {
      final clock = _FakeClock();
      var sends = 0;
      final scheduler = MpcBeSpeedScheduler(
        send: () => sends++,
        ready: () => true,
        timerFactory: clock.timer,
        nowFactory: () => clock.now,
      );
      scheduler.start();
      // STATE=loaded 在 post-open 开头到：不能立刻发（会被重置）。
      scheduler.onState(2);
      expect(sends, 0);
      clock.advance(const Duration(milliseconds: 800));
      expect(sends, 1);
      // NOWPLAYING 到达：发 + 1.5s/4s 重发盖瞬时失败
      // （与上次发送间隔不足 600ms 时先合并顺延）。
      scheduler.onNowPlaying('剧名|作者|||3600');
      clock.advance(const Duration(seconds: 5));
      expect(sends, 4);
      // 事件已触发，盲发兜底不再发。
      clock.advance(const Duration(seconds: 80));
      expect(sends, 4);
      scheduler.dispose();
    });

    test('倍速调度：同实例切下一集再发，相同 NOWPLAYING 不重复', () {
      final clock = _FakeClock();
      var sends = 0;
      final scheduler = MpcBeSpeedScheduler(
        send: () => sends++,
        ready: () => true,
        timerFactory: clock.timer,
        nowFactory: () => clock.now,
      );
      scheduler.start();
      scheduler.onNowPlaying('剧名|作者|||3600');
      scheduler.onNowPlaying('剧名|作者|||3600');
      clock.advance(const Duration(seconds: 5));
      expect(sends, 3);
      // 下一集（时长不同）：新一轮再发。
      scheduler.onNowPlaying('剧名|作者|||3540');
      clock.advance(const Duration(seconds: 5));
      expect(sends, 6);
      scheduler.dispose();
    });

    test('倍速调度：事件全漏时盲发兜底，未连接时顺延', () {
      final clock = _FakeClock();
      var sends = 0;
      var connected = false;
      final scheduler = MpcBeSpeedScheduler(
        send: () => sends++,
        ready: () => connected,
        timerFactory: clock.timer,
        nowFactory: () => clock.now,
      );
      scheduler.start();
      clock.advance(const Duration(seconds: 6));
      expect(sends, 0, reason: '还没 CONNECT 不发');
      connected = true;
      clock.advance(const Duration(seconds: 70));
      expect(sends, greaterThanOrEqualTo(3));
      scheduler.dispose();
      final before = sends;
      clock.advance(const Duration(seconds: 120));
      expect(sends, before, reason: 'dispose 后不再发');
    });

    test('固定倍速设置往返持久化，改回 1 也落盘', () async {
      final store = UiPreferencesStore(path: settingsPath);
      await store.load();
      expect(store.externalPlayerSpeed, 1);
      await store.rememberExternalPlayerSpeed(1.5);

      final reloaded = UiPreferencesStore(path: settingsPath);
      await reloaded.load();
      expect(reloaded.externalPlayerSpeed, 1.5);

      await reloaded.rememberExternalPlayerSpeed(1);
      final again = UiPreferencesStore(path: settingsPath);
      await again.load();
      expect(again.externalPlayerSpeed, 1);
      final ui = (readRaw()['ui'] as Map?) ?? const {};
      expect(ui['externalPlayerSpeed'], 1);
    });
  });

  group('播完自关与进程回交（ExternalPlayers.launch）', () {
    test('MPC-BE 播完自关：开关在目标之前，/play /close 齐全', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'C:\Program Files\MPC-BE x64\mpc-be64.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        closeWhenFinished: true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, [
        '/play',
        '/close',
        'http://127.0.0.1:51234/p/token/YWJj',
      ]);
    });

    test('32 位 mpc-be.exe 同样吃播完自关参数', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\MPC-BE\mpc-be.exe',
        url: 'https://cdn.example.com/a.m3u8',
        exists: (_) => true,
        closeWhenFinished: true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['/play', '/close', 'https://cdn.example.com/a.m3u8']);
    });

    test('MPC-BE 未要求播完自关时 argv 与原来逐字一致', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'C:\Program Files\MPC-BE x64\mpc-be64.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['http://127.0.0.1:51234/p/token/YWJj']);
    });

    test('MPV 播完自关：--idle=no 在目标之前', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\mpv\mpv.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        closeWhenFinished: true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['--idle=no', 'http://127.0.0.1:51234/p/token/YWJj']);
    });

    test('MPV 未要求播完自关时 argv 与原来逐字一致', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\mpv\mpv.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['http://127.0.0.1:51234/p/token/YWJj']);
    });

    test('其他播放器不吃播完自关：PotPlayer 仍只有协议参数', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\PotPlayer\PotPlayerMini64.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        closeWhenFinished: true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['potplayer://http://127.0.0.1:51234/p/token/YWJj']);
    });

    test('onStarted 把拉起的进程原样交回', () async {
      final fake = _FakeProcess();
      Process? handed;
      final result = await ExternalPlayers.launch(
        executable: r'D:\mpv\mpv.exe',
        url: 'http://127.0.0.1:51234/p/token/YWJj',
        exists: (_) => true,
        starter: (_, _) async => fake,
        onStarted: (process) => handed = process,
      );
      expect(result.ok, isTrue);
      expect(identical(handed, fake), isTrue);
    });

    test(
      '缺省普通模式拉起的进程可以等到退出（detached 等不到）',
      () async {
        Process? handed;
        final result = await ExternalPlayers.launch(
          executable: '/bin/true',
          url: 'http://127.0.0.1:9/a.m3u8',
          onStarted: (process) => handed = process,
        );
        expect(result.ok, isTrue);
        expect(handed, isNotNull);
        expect(await handed!.exitCode, 0);
      },
      skip: Platform.isWindows ? '需要 POSIX 的 /bin/true' : false,
    );

    test('isMpcBe 只认文件名，不认显示名与目录名', () {
      expect(ExternalPlayers.isMpcBe(r'C:\MPC-BE x64\mpc-be64.exe'), isTrue);
      expect(ExternalPlayers.isMpcBe(r'D:\players\MPC-BE.EXE'), isTrue);
      expect(ExternalPlayers.isMpcBe(r'D:\mpc-be\vlc.exe'), isFalse);
      expect(ExternalPlayers.isMpcBe(r'D:\players\mpc-be64.exe.bak'), isFalse);
      expect(ExternalPlayers.isMpcBe(''), isFalse);
    });

    test('isMpv 只认文件名，Windows 与裸名都认', () {
      expect(ExternalPlayers.isMpv(r'D:\mpv\mpv.exe'), isTrue);
      expect(ExternalPlayers.isMpv(r'D:\players\MPV.EXE'), isTrue);
      expect(ExternalPlayers.isMpv('/usr/bin/mpv'), isTrue);
      expect(ExternalPlayers.isMpv(r'C:\Program Files\mpv.net\mpvnet.exe'), isTrue);
      expect(ExternalPlayers.isMpv(r'D:\players\MPVNET.EXE'), isTrue);
      expect(ExternalPlayers.isMpv(r'D:\mpv\mpv64.exe'), isFalse);
      expect(ExternalPlayers.isMpv(r'D:\mpv\vlc.exe'), isFalse);
      expect(ExternalPlayers.isMpv(''), isFalse);
    });

    test('supportsCloseWhenFinished 只认 MPC-BE 与 MPV', () {
      expect(
        ExternalPlayers.supportsCloseWhenFinished(r'C:\MPC-BE\mpc-be64.exe'),
        isTrue,
      );
      expect(
        ExternalPlayers.supportsCloseWhenFinished(r'D:\mpv\mpv.exe'),
        isTrue,
      );
      expect(
        ExternalPlayers.supportsCloseWhenFinished(
          r'C:\Program Files\mpv.net\mpvnet.exe',
        ),
        isTrue,
      );
      expect(
        ExternalPlayers.supportsCloseWhenFinished(r'D:\VLC\vlc.exe'),
        isFalse,
      );
      expect(
        ExternalPlayers.supportsCloseWhenFinished(
          r'D:\PotPlayer\PotPlayerMini64.exe',
        ),
        isFalse,
      );
    });
  });

  group('本站包服务器同源（ExternalPlayers.isSiteServerTarget）', () {
    test('dou 网盘代理地址与本站 api 同源：命中', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'http://127.0.0.1:2333/proxy/quark/abc123',
          'http://127.0.0.1:2333/spider/dou/3',
        ),
        isTrue,
      );
    });

    test('api 的路径与尾斜杠不影响 origin 比较', () {
      for (final api in [
        'http://127.0.0.1:2333',
        'http://127.0.0.1:2333/',
        'http://127.0.0.1:2333/spider/quark/3',
      ]) {
        expect(
          ExternalPlayers.isSiteServerTarget(
            'http://127.0.0.1:2333/proxy/uc/xyz',
            api,
          ),
          isTrue,
          reason: api,
        );
      }
    });

    test('同为回环但端口不同：不命中（钥匙是本站 api 的 origin，不是回环）', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'http://127.0.0.1:2334/proxy/quark/abc',
          'http://127.0.0.1:2333/spider/dou/3',
        ),
        isFalse,
      );
      expect(
        ExternalPlayers.isSiteServerTarget(
          'http://127.0.0.1:9988/proxy/quark/abc',
          'http://127.0.0.1:2333/spider/dou/3',
        ),
        isFalse,
      );
    });

    test('host 字面不同不做别名归一：localhost 与 127.0.0.1 互不命中', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'http://localhost:2333/proxy/quark/abc',
          'http://127.0.0.1:2333/spider/dou/3',
        ),
        isFalse,
      );
    });

    test('带 Header 的公网直链与本站 api 不同源：不命中', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'https://cdn.example.com/media/a.m3u8',
          'http://127.0.0.1:2333/spider/dou/3',
        ),
        isFalse,
      );
    });

    test('公网同源同样命中：规则是 origin 相等，不是回环特判', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'https://api.example.com:8443/proxy/play/1',
          'https://api.example.com:8443/spider/x/3',
        ),
        isTrue,
      );
    });

    test('默认端口归一：显式 :80/:443 与省略视为同源', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'http://example.com:80/proxy/1',
          'http://example.com/spider/x/3',
        ),
        isTrue,
      );
      expect(
        ExternalPlayers.isSiteServerTarget(
          'https://example.com/proxy/1',
          'https://example.com:443/spider/x/3',
        ),
        isTrue,
      );
    });

    test('scheme 不同不命中', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'https://127.0.0.1:2333/proxy/quark/abc',
          'http://127.0.0.1:2333/spider/dou/3',
        ),
        isFalse,
      );
    });

    test('大小写差异由 Uri 规范化吸收', () {
      expect(
        ExternalPlayers.isSiteServerTarget(
          'HTTP://EXAMPLE.COM/proxy/1',
          'http://example.com/Spider/x/3',
        ),
        isTrue,
      );
    });

    test('api 不是 http(s) 或缺失：不命中', () {
      for (final api in [
        null,
        '',
        '   ',
        'csp_DouDou',
        r'D:\spiders\dou.js',
        'file:///opt/spiders/dou.js',
      ]) {
        expect(
          ExternalPlayers.isSiteServerTarget(
            'http://127.0.0.1:2333/proxy/quark/abc',
            api,
          ),
          isFalse,
          reason: '$api',
        );
      }
    });

    test('待播地址不是 http(s)：不命中', () {
      for (final url in ['', r'D:\media\a.mkv', 'ftp://127.0.0.1:2333/a']) {
        expect(
          ExternalPlayers.isSiteServerTarget(
            url,
            'http://127.0.0.1:2333/spider/dou/3',
          ),
          isFalse,
          reason: url,
        );
      }
    });
  });

  group('本地文件（ExternalPlayers.launch）', () {
    test('Windows 路径给裸路径，不套 potplayer:// 协议', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\PotPlayer\PotPlayerMini64.exe',
        url: r'D:\电影\阿凡达 2009.mkv',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(result.error, isNull);
      expect(usedArgs, [r'D:\电影\阿凡达 2009.mkv']);
    });

    test('POSIX 绝对路径同样给裸路径', () async {
      List<String>? usedArgs;
      // 播放器路径本身必须是平台合法的可执行文件（Windows 要求盘符 + .exe），
      // 本条要验的是**媒体路径**：POSIX 绝对路径不得被包装成 potplayer://
      // 或当成协议拒绝。
      final executable = Platform.isWindows
          ? r'C:\Tools\mpv\mpv.exe'
          : '/usr/bin/mpv';
      final result = await ExternalPlayers.launch(
        executable: executable,
        url: '/home/someone/videos/a b.mp4',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['/home/someone/videos/a b.mp4']);
    });

    test('file:// URI 也接受，且不打 PotPlayer 协议前缀', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\DAUM\PotPlayer\PotPlayerMini64.exe',
        url: 'file:///D:/media/a.mkv',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, ['file:///D:/media/a.mkv']);
    });

    test('路径前后空白被裁掉', () async {
      List<String>? usedArgs;
      final result = await ExternalPlayers.launch(
        executable: r'D:\VLC\vlc.exe',
        url: '  D:\\a.mkv  ',
        exists: (_) => true,
        starter: (_, arguments) async {
          usedArgs = arguments;
          return _FakeProcess();
        },
      );
      expect(result.ok, isTrue);
      expect(usedArgs, [r'D:\a.mkv']);
    });

    test('isPlayableTarget 只认 http(s)/file:///本地绝对路径', () {
      for (final accepted in [
        'http://127.0.0.1:9/p/token/a',
        'https://cdn.example.com/a.m3u8',
        'file:///D:/media/a.mkv',
        r'D:\media\a.mkv',
        'D:/media/a.mkv',
        r'\\nas\share\a.mkv',
        '/mnt/media/a.mkv',
      ]) {
        expect(
          ExternalPlayers.isPlayableTarget(accepted),
          isTrue,
          reason: accepted,
        );
      }
      for (final rejected in [
        'ftp://media.example/a.mkv',
        'rtsp://media.example/live',
        'magnet:?xt=urn:btih:0000',
        'javascript:alert(1)',
        'a.mkv',
        '   ',
      ]) {
        expect(
          ExternalPlayers.isPlayableTarget(rejected),
          isFalse,
          reason: rejected,
        );
      }
    });
  });

  group('持久化（ui 段）', () {
    test('从未设置过时缺席，不写盘', () async {
      final store = UiPreferencesStore(path: settingsPath);
      await store.load();
      expect(store.externalPlayerPath, isNull);
      await store.rememberSite('muou');
      final ui = (readRaw()['ui'] as Map?) ?? const {};
      expect(
        ui.containsKey('externalPlayerPath'),
        isFalse,
        reason: '缺席 = 未配置，不得固化进文件',
      );
    });

    test('写入后能原样读回', () async {
      final store = UiPreferencesStore(path: settingsPath);
      await store.load();
      await store.rememberExternalPlayerPath(
        r'D:\PotPlayer\PotPlayerMini64.exe',
      );

      final reloaded = UiPreferencesStore(path: settingsPath);
      await reloaded.load();
      expect(reloaded.externalPlayerPath, r'D:\PotPlayer\PotPlayerMini64.exe');
    });

    test('传空串等于清除配置', () async {
      final store = UiPreferencesStore(path: settingsPath);
      await store.load();
      await store.rememberExternalPlayerPath(r'D:\VLC\vlc.exe');
      await store.rememberExternalPlayerPath('   ');

      final reloaded = UiPreferencesStore(path: settingsPath);
      await reloaded.load();
      expect(reloaded.externalPlayerPath, isNull);
      final ui = (readRaw()['ui'] as Map?) ?? const {};
      expect(ui.containsKey('externalPlayerPath'), isFalse);
    });

    test('非字符串 / 空值不污染状态', () async {
      File(settingsPath).writeAsStringSync(
        jsonEncode({
          'ui': {'externalPlayerPath': 42},
        }),
      );
      final store = UiPreferencesStore(path: settingsPath);
      await store.load();
      expect(store.externalPlayerPath, isNull);
    });
  });
}

/// `Process.start` 的替身：`launch` 只关心「有没有成功拉起」，不碰它的流。
class _FakeProcess implements Process {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 倍速调度假时钟：手动推进，定时器到期按序触发。
class _FakeClock {
  DateTime now = DateTime(2026, 12, 28, 21, 36);
  final List<_FakeTimer> timers = [];

  Timer timer(Duration delay, void Function() action) {
    final t = _FakeTimer(now.add(delay), action);
    timers.add(t);
    return t;
  }

  void advance(Duration step) {
    final target = now.add(step);
    while (true) {
      final due =
          timers
              .where((t) => t.active && !t.at.isAfter(target))
              .toList()
            ..sort((a, b) => a.at.compareTo(b.at));
      if (due.isEmpty) break;
      final t = due.first;
      now = t.at;
      t.active = false;
      t.action();
    }
    now = target;
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.at, this.action);

  final DateTime at;
  final void Function() action;
  bool active = true;

  @override
  void cancel() => active = false;

  @override
  bool get isActive => active;

  @override
  int get tick => 0;
}

/// MPC-BE slave 宿主替身：只记句柄与释放，不建真窗口。
class _FakeSlaveHost implements MpcBeSlaveHost {
  _FakeSlaveHost(this.hostWindow);

  @override
  final int hostWindow;

  bool disposed = false;

  @override
  void dispose() => disposed = true;
}
