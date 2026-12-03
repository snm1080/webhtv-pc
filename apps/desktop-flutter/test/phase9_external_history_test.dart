/// 自动外挂的历史补写：分流成功要落一条起播记录。
///
/// 外挂路径下 `PlayerPage._persistProgress` 全程空转（`_progressReady`
/// 恒为 false、引擎从未打开媒体），历史只能靠分流成功时按起播意图
/// 显式补写（`_recordExternalProgress`）。这里锁两条：
/// 1. 分流成功 → 历史多一条起播记录，字段口径与内置一致（episodeId
///    存站点入口目标而不是解析后的播放地址，未知时长记 0、未完成）；
/// 2. 分流启动失败回退内置 → 不写（回退路径与未开启外挂时行为一致）。
///
/// 夹具沿用 phase9_external_player_picker_test：真实 AppState（临时
/// 目录）+ 真实存在的假播放器文件 + 注入假启动器。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webhtv_pc/core/playback_request.dart';
import 'package:webhtv_pc/services/app_paths.dart';
import 'package:webhtv_pc/services/log_service.dart';
import 'package:webhtv_pc/state/app_state.dart';
import 'package:webhtv_pc/ui/player_page.dart';
import 'package:webhtv_pc/ui/theme.dart';

import 'support/player_page_harness.dart';

/// `launch` 只关心「有没有成功拉起」；退出监视拿不到 exitCode 时会
/// 自行降级（见 PlayerPage._armExternalWatch），替身不必真的能等退出。
class _FakeProcess implements Process {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  late AppState app;
  late String playerExe;
  late List<String> launches;
  late bool launchFails;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('webhtv-ext-history-');
    playerExe = (File(
      '${directory.path}${Platform.pathSeparator}player.exe',
    )..createSync()).path;
    launches = [];
    launchFails = false;
  });

  tearDown(() {
    try {
      directory.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<void> pump(WidgetTester tester) async {
    final paths = AppPaths.resolve(
      overrides: {
        'config': '${directory.path}/webhtv-pc',
        'data': '${directory.path}/webhtv-pc',
        'cache': '${directory.path}/webhtv-pc/cache',
        'state': '${directory.path}/webhtv-pc/logs',
      },
    );
    app = AppState(paths: paths, log: LogService());
    addTearDown(app.dispose);
    // 配置写入走真实 zone 的落盘队列，必须包进 runAsync（同脚手架注释）。
    await tester.runAsync(() async {
      await app.bootstrap();
      await app.setExternalPlayerPath(playerExe);
      await app.setAutoExternalPlayer(true);
    });
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    installMediaKitMocks(tester);
    installWindowManagerMocks(tester);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.dark),
        home: Scaffold(
          body: PlayerPage(
            state: app,
            request: const PlaybackRequest(
              url: 'http://127.0.0.1:9/never.m3u8',
              title: '示例剧集',
              siteKey: 'fixture',
              vodId: 'demo-1',
              vodName: '示例剧集',
              episodeName: 'E3',
              flag: '线路一',
              // 入口目标与解析后地址刻意不同：起播记录必须存这个值。
              episodeTarget: 'fixture-entry-target',
            ),
            externalPlayerStarter: (executable, args) async {
              launches.add(executable);
              if (launchFails) throw StateError('fixture launch failed');
              return _FakeProcess();
            },
          ),
        ),
      ),
    );
    await settlePlayerPage(tester);
  }

  testWidgets('自动分流成功：历史落一条起播记录，episodeId 存站点入口目标', (tester) async {
    await pump(tester);
    expect(launches, [playerExe]);
    final history = app.recentHistory(sourceKey: '');
    expect(history, hasLength(1));
    final entry = history.single;
    expect(entry.vodId, 'demo-1');
    expect(entry.siteKey, 'fixture');
    expect(entry.flag, '线路一');
    expect(entry.episodeName, 'E3');
    expect(entry.episodeId, 'fixture-entry-target');
    expect(entry.positionMs, 0);
    expect(entry.durationMs, 0, reason: '无预载时长时记 0（未知），不编造');
    expect(entry.completed, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('自动分流启动失败回退内置：不写起播记录', (tester) async {
    launchFails = true;
    await pump(tester);
    expect(launches, [playerExe], reason: '分流确实尝试过、只是启动失败');
    expect(app.recentHistory(sourceKey: ''), isEmpty);
    expect(tester.takeException(), isNull);
  });
}
