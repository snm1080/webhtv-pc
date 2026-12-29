/// 猫源进程运行中死亡的恢复重试（2026-12-29 Sam 实测）。
///
/// 场景：外部播放器连播期间猫源 Node 进程静默死亡，自动连播的
/// `/play` 撞上死连接报 `_ClientSocketException`，此前只能关掉重开。
/// 修复后连接层失败触发 recover 钩子（探活/重启），同一请求在新
/// origin 上重试一次；业务错误/非 2xx 不得触发恢复。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:webhtv_pc/core/cat_http.dart';
import 'package:webhtv_pc/core/ipc_protocol.dart';

void main() {
  CatHttpCall playCall() => CatHttpRequestBuilder(
    api: 'http://127.0.0.1:2333/spider/hongguo/3',
  ).build(CatHttpRoute.play, playId: 'ep-2', flag: '红果');

  test('连接失败 → recover 换新端口 → 同一请求重试成功', () async {
    final seen = <Uri>[];
    var attempts = 0;
    final client = CatHttpClient(
      client: MockClient((request) async {
        attempts++;
        seen.add(request.url);
        if (attempts == 1) {
          throw http.ClientException('Connection refused', request.url);
        }
        return http.Response(
          jsonEncode({
            'code': 0,
            'data': {'url': 'http://127.0.0.1:2444/proxy/ep2.mp4'},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
      recover: (failed) async {
        expect(failed.port, 2333);
        return Uri.parse('http://127.0.0.1:2444');
      },
    );
    addTearDown(client.close);

    final result = await client.call(playCall(), siteKey: 'nodejs_hongguo');
    expect(attempts, 2);
    expect(seen[1].port, 2444);
    expect(seen[1].path, '/spider/hongguo/3/play');
    expect(result.playUrl, contains('ep2.mp4'));
  });

  test('recover 返回 null（不恢复）→ 原错误照抛，只请求一次', () async {
    var attempts = 0;
    final client = CatHttpClient(
      client: MockClient((request) async {
        attempts++;
        throw http.ClientException('Connection refused', request.url);
      }),
      recover: (_) async => null,
    );
    addTearDown(client.close);

    await expectLater(
      client.call(playCall(), siteKey: 'nodejs_hongguo'),
      throwsA(
        isA<SpiderError>()
            .having((e) => e.code, 'code', SpiderErrorCode.httpError)
            .having((e) => e.details['connectionFailure'], '标记', isTrue),
      ),
    );
    expect(attempts, 1);
  });

  test('非 2xx 不触发 recover（站点问题不是进程死亡）', () async {
    var recoverCalls = 0;
    final client = CatHttpClient(
      client: MockClient((_) async => http.Response('boom', 500)),
      recover: (_) async {
        recoverCalls++;
        return Uri.parse('http://127.0.0.1:2444');
      },
    );
    addTearDown(client.close);

    await expectLater(
      client.call(playCall(), siteKey: 'nodejs_hongguo'),
      throwsA(isA<SpiderError>()),
    );
    expect(recoverCalls, 0);
  });

  test('重试仍连接失败 → 只重试一次，不循环', () async {
    var attempts = 0;
    final client = CatHttpClient(
      client: MockClient((request) async {
        attempts++;
        throw http.ClientException('Connection refused', request.url);
      }),
      recover: (_) async => Uri.parse('http://127.0.0.1:2444'),
    );
    addTearDown(client.close);

    await expectLater(
      client.call(playCall(), siteKey: 'nodejs_hongguo'),
      throwsA(isA<SpiderError>()),
    );
    expect(attempts, 2);
  });
}
