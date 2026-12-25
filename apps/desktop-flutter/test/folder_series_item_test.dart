/// 目录内整部剧条目判定（红果演员作品点开进详情选集，不直播第一集）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:webhtv_pc/core/protocol.dart';
import 'package:webhtv_pc/state/folder_playback_queue.dart';

void main() {
  test('演员作品（全X集备注）是整部剧', () {
    expect(
      isSeriesFolderItem(
        Vod(
          vodId: '7717',
          vodName: '超级雇佣兵荒岛求生第二季',
          vodRemarks: '第二季 · 全87集 · 4623万热度',
        ),
      ),
      isTrue,
    );
    expect(
      isSeriesFolderItem(
        Vod(vodId: '1', vodName: '某剧', vodRemarks: '更新至第12集'),
      ),
      isTrue,
    );
  });

  test('网盘文件与目录不是整部剧', () {
    expect(
      isSeriesFolderItem(
        Vod(vodId: 'f1', vodName: 'Movie.2024.mkv', vodRemarks: '全87集'),
      ),
      isFalse,
      reason: '带视频后缀是文件',
    );
    expect(
      isSeriesFolderItem(
        Vod(vodId: 'f2', vodName: '第01集', vodRemarks: '1.2 GB'),
      ),
      isFalse,
    );
    expect(
      isSeriesFolderItem(
        Vod(vodId: 'actor:1:x', vodName: '阿曼达', vodTag: 'folder'),
      ),
      isFalse,
    );
  });
}
