import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

/// 模拟服务端，按实际发送的 Cookie 返回各账号的取流权限和播放进度
class _PlaybackAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  late Map<String, dynamic> Function(RequestOptions) reply;

  /// 截获经过账号拦截器的请求，不访问真实账号或网络
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    // 匿名账号初始化会请求设备标识，该请求不属于播放流程
    if (options.path == '/x/frontend/finger/spi') {
      return ResponseBody.fromString(
        '{"code":0,"data":{"b_3":"test-buvid3","b_4":"test-buvid4"}}',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    requests.add(options);
    final body = reply(options);
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        HttpHeaders.setCookieHeader: [
          'progress-response=received; Domain=.bilibili.com; Path=/',
        ],
      },
    );
  }

  /// 此适配器不持有网络连接
  @override
  void close({bool force = false}) {}
}

/// 创建带独立 Cookie 的测试账号，避免使用本机登录数据
LoginAccount _account(int mid) => LoginAccount(
  BiliCookieJar.fromJson({
    'DedeUserID': '$mid',
    'bili_jct': 'csrf-$mid',
  }),
  'access-$mid',
  null,
  {},
  'test-buvid',
);

/// 用最小合法响应区分视频源与续播账号，模拟番剧账号没有会员的情况
Map<String, dynamic> _reply(RequestOptions options) {
  final cookie = options.headers[HttpHeaders.cookieHeader] as String;
  final isVideo = cookie.contains('DedeUserID=100');
  if (options.path == Api.ugcUrl) {
    return {
      'code': 0,
      'data': {
        'quality': isVideo ? 120 : 64,
        'last_play_time': isVideo ? 90000 : 12000,
        'last_play_cid': isVideo ? 900 : 120,
      },
    };
  }
  return {
    'code': 0,
    'data': {
      if (isVideo)
        'video_info': {'quality': 120, 'last_play_time': 90000}
      else
        'not_playable_reason': {'code': 10003, 'message': 'VIP required'},
      'watch_progress': {'current_watch_progress': isVideo ? 90000 : 12000},
    },
  };
}

/// 从播放器实际调用的公共入口请求测试视频
Future<PlayUrlModel> _play(VideoType type) async {
  final result = await VideoHttp.videoUrl(
    avid: 1,
    cid: 120,
    qn: 120,
    epid: 123,
    seasonId: 456,
    tryLook: false,
    videoType: type,
  );
  expect(result.isSuccess, isTrue, reason: result.toString());
  return result.data;
}

/// 验证独立取流和进度账号的可见行为及 Cookie 隔离
void main() {
  late Directory tempDir;
  late _PlaybackAdapter adapter;
  late LoginAccount video;
  late LoginAccount progress;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-playback-test-');
    Hive.init(tempDir.path);
    GStorage.regAdapter();
    GStorage.setting = await Hive.openBox('setting');
    GStorage.video = await Hive.openBox('video');
    GStorage.localCache = await Hive.openBox('localCache');
    Accounts.account = await Hive.openBox<LoginAccount>('account');
    await GStorage.setting.put(SettingBoxKey.retryCount, 0);
    await GStorage.localCache.putAll({
      LocalCacheKey.timeStamp: DateTime.now().millisecondsSinceEpoch,
      LocalCacheKey.mixinKey: 'test-mixin-key',
    });
    Request();
    Request.dio.interceptors
      ..clear()
      ..add(AccountManager());
    Request.dio.httpClientAdapter.close(force: true);
    adapter = _PlaybackAdapter();
    Request.dio.httpClientAdapter = adapter;
  });

  setUp(() async {
    await Accounts.account.clear();
    video = _account(100);
    progress = _account(200);
    Accounts.accountMode[AccountType.video.index] = video;
    Accounts.accountMode[AccountType.progress.index] = progress;
    adapter.requests.clear();
    adapter.reply = _reply;
  });

  tearDownAll(() async {
    Request.dio.close(force: true);
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  for (final type in VideoType.values) {
    test(
      '${type.name} uses VIP streams and the other account progress',
      () async {
        final result = await _play(type);
        expect(result.quality, 120);
        expect(result.lastPlayTime, 12000);
        if (type == .ugc) expect(result.lastPlayCid, 120);
        expect(adapter.requests, hasLength(2));
      },
    );

    test('${type.name} reuses one request for the same account', () async {
      Accounts.accountMode[AccountType.progress.index] = video;
      final result = await _play(type);
      expect(result.quality, 120);
      expect(result.lastPlayTime, 90000);
      expect(adapter.requests, hasLength(1));
    });

    test('${type.name} still plays when the progress request fails', () async {
      adapter.reply = (options) {
        final cookie = options.headers[HttpHeaders.cookieHeader] as String;
        return cookie.contains('DedeUserID=200')
            ? {'code': -101, 'message': 'Login expired'}
            : _reply(options);
      };
      final result = await _play(type);
      expect(result.quality, 120);
      expect(result.lastPlayTime, 0);
    });
  }

  test(
    'OGV progress can use current_progress without stream permission',
    () async {
      adapter.reply = (options) {
        final response = _reply(options);
        if (options.headers[HttpHeaders.cookieHeader].contains(
          'DedeUserID=200',
        )) {
          response['data']['watch_progress'] = {'current_progress': 23000};
        }
        return response;
      };
      expect((await _play(.pgc)).lastPlayTime, 23000);
    },
  );

  test(
    'an account with no history cannot inherit the stream account progress',
    () async {
      adapter.reply = (options) {
        final response = _reply(options);
        if (options.headers[HttpHeaders.cookieHeader].contains(
          'DedeUserID=200',
        )) {
          response['data'].remove('watch_progress');
        }
        return response;
      };
      expect((await _play(.pgc)).lastPlayTime, 0);
    },
  );

  test(
    'anonymous progress does not use the stream account history',
    () async {
      Accounts.accountMode[AccountType.progress.index] = AnonymousAccount();
      adapter.reply = (options) {
        final cookie = options.headers[HttpHeaders.cookieHeader] as String;
        if (!cookie.contains('DedeUserID=100')) {
          return {'code': -101, 'message': 'Not logged in'};
        }
        return _reply(options);
      };
      final result = await _play(.pgc);
      expect(result.quality, 120);
      expect(result.lastPlayTime, 0);
    },
  );

  for (final type in [VideoType.pgc, VideoType.pugv]) {
    test('${type.name} keeps separate progress on legacy fallback', () async {
      adapter.reply = (options) {
        if (options.path == Api.ogvUrl) {
          return {
            'code': 0,
            'data': {
              'arc': {'is_drm': true},
            },
          };
        }
        expect(options.path, type.fallbackApi);
        final cookie = options.headers[HttpHeaders.cookieHeader] as String;
        final isVideo = cookie.contains('DedeUserID=100');
        final videoInfo = {'quality': isVideo ? 120 : 64};
        return {
          'code': 0,
          (type == .pgc ? 'result' : 'data'): {
            if (type == .pgc) 'video_info': videoInfo else ...videoInfo,
            'play_view_business_info': {
              'user_status': {
                'watch_progress': {
                  'current_watch_progress': isVideo ? 90000 : 12000,
                },
              },
            },
          },
        };
      };
      final result = await _play(type);
      expect(result.quality, 120);
      expect(result.lastPlayTime, 12000);
    });
  }

  test(
    'progress response cookies stay with the account that sent it',
    () async {
      adapter.reply = (options) => {'code': 0};
      await Request().get('${Api.ogvUrl}#progress#');
      expect(progress.cookieJar.toJson()['progress-response'], 'received');
      expect(video.cookieJar.toJson()['progress-response'], isNull);
      expect(Accounts.account.containsKey('200'), isTrue);
    },
  );
}
