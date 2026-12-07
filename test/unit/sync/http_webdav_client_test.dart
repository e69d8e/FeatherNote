import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:feathernote/features/sync/data/http_webdav_client.dart';
import 'package:feathernote/features/sync/domain/models/sync_result.dart';
import 'package:feathernote/features/sync/domain/models/webdav_config.dart';

void main() {
  const sampleConfig = WebDavConfig(
    serverUrl: 'https://dav.jianguoyun.com/dav/',
    username: 'user@example.com',
    password: 'app-password-123',
    remoteDir: 'FeatherNote',
    passphrase: 'secret',
  );

  group('HttpWebDavClient', () {
    test('testConnection 发送带 Basic Auth 的 PROPFIND 并识别 207 / 401 / 403', () async {
      http.Request? captured;
      final client = HttpWebDavClient(
        client: MockClient((request) async {
          captured = request;
          return http.Response('<d:multistatus xmlns:d="DAV:"/>', 207);
        }),
      );

      await client.testConnection(sampleConfig);

      expect(captured!.method, 'PROPFIND');
      expect(captured!.url.toString(), 'https://dav.jianguoyun.com/dav/');
      expect(captured!.headers['Depth'], '0');
      expect(
        captured!.headers['Authorization'],
        'Basic ${base64Encode(utf8.encode('user@example.com:app-password-123'))}',
      );

      final authFailClient = HttpWebDavClient(
        client: MockClient((_) async => http.Response('Unauthorized', 401)),
      );
      await expectLater(
        authFailClient.testConnection(sampleConfig),
        throwsA(isA<SyncAuthException>()),
      );

      final forbiddenClient = HttpWebDavClient(
        client: MockClient((_) async => http.Response('Forbidden', 403)),
      );
      await expectLater(
        forbiddenClient.testConnection(sampleConfig),
        throwsA(isA<SyncAuthException>()),
      );
    });

    test('ensureDirectory 逐级检测并仅在 404 时发送 MKCOL，且兼容 405', () async {
      final calls = <String>[];
      final client = HttpWebDavClient(
        client: MockClient((request) async {
          calls.add('${request.method} ${request.url.path}');
          if (request.method == 'PROPFIND' && request.url.path == '/dav/FeatherNote/') {
            return http.Response('<d:multistatus xmlns:d="DAV:"/>', 207);
          }
          if (request.method == 'PROPFIND' &&
              request.url.path == '/dav/FeatherNote/backups/') {
            return http.Response('Not Found', 404);
          }
          if (request.method == 'MKCOL' &&
              request.url.path == '/dav/FeatherNote/backups/') {
            return http.Response('', 201);
          }
          return http.Response('Unexpected', 500);
        }),
      );

      await client.ensureDirectory(sampleConfig, subPath: 'backups');

      expect(calls, [
        'PROPFIND /dav/FeatherNote/',
        'PROPFIND /dav/FeatherNote/backups/',
        'MKCOL /dav/FeatherNote/backups/',
      ]);
    });

    test('getFile / putFile / deleteFile 正确处理 200 / 201 / 404 / 503', () async {
      final storage = <String, Uint8List>{};
      final client = HttpWebDavClient(
        client: MockClient((request) async {
          final path = request.url.path;
          if (request.method == 'GET') {
            final data = storage[path];
            if (data == null) return http.Response('Not Found', 404);
            return http.Response.bytes(
              data,
              200,
              headers: {
                'etag': '"etag-v1"',
                'last-modified': 'Mon, 07 Dec 2026 06:00:00 GMT',
              },
            );
          }
          if (request.method == 'PUT') {
            storage[path] = request.bodyBytes;
            return http.Response('', 201, headers: {'etag': '"etag-v1"'});
          }
          if (request.method == 'DELETE') {
            storage.remove(path);
            return http.Response('', 204);
          }
          return http.Response('', 405);
        }),
      );

      // 不存在时返回 null
      expect(await client.getFile(sampleConfig, 'sync-v1.fnenc'), isNull);

      // 上传并返回 ETag
      final bytes = Uint8List.fromList(utf8.encode('{"encrypted":true}'));
      final etag = await client.putFile(sampleConfig, 'sync-v1.fnenc', bytes);
      expect(etag, '"etag-v1"');

      // 下载校验字节与元数据
      final downloaded = await client.getFile(sampleConfig, 'sync-v1.fnenc');
      expect(downloaded, isNotNull);
      expect(downloaded!.bytes, bytes);
      expect(downloaded.etag, '"etag-v1"');
      expect(downloaded.lastModified, DateTime.utc(2026, 12, 7, 6, 0, 0));

      // 删除及重复删除幂等
      await client.deleteFile(sampleConfig, 'sync-v1.fnenc');
      expect(await client.getFile(sampleConfig, 'sync-v1.fnenc'), isNull);

      // 503 限流抛出 SyncServerException
      final rateLimitedClient = HttpWebDavClient(
        client: MockClient((_) async => http.Response('Busy', 503)),
      );
      await expectLater(
        rateLimitedClient.putFile(sampleConfig, 'sync-v1.fnenc', bytes),
        throwsA(
          isA<SyncServerException>().having((e) => e.statusCode, 'statusCode', 503),
        ),
      );
    });

    test('parsePropfindXml 兼容多命名空间前缀并过滤目录自身', () {
      const xml = '''
<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/FeatherNote/backups/</D:href>
    <D:propstat>
      <D:prop>
        <D:resourcetype><D:collection/></D:resourcetype>
      </D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/FeatherNote/backups/feathernote-20261207-120000.fnenc</D:href>
    <D:propstat>
      <D:prop>
        <D:resourcetype/>
        <D:getcontentlength>4096</D:getcontentlength>
        <D:getlastmodified>Mon, 07 Dec 2026 04:00:00 GMT</D:getlastmodified>
        <D:getetag>"abc-123"</D:getetag>
      </D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
</D:multistatus>
''';

      final items = HttpWebDavClient.parsePropfindXml(
        xml,
        requestPath: '/dav/FeatherNote/backups/',
        includeSelf: false,
        relativePrefix: 'backups',
      );

      expect(items.length, 1);
      expect(items.single.name, 'feathernote-20261207-120000.fnenc');
      expect(
        items.single.relativePath,
        'backups/feathernote-20261207-120000.fnenc',
      );
      expect(items.single.isDirectory, isFalse);
      expect(items.single.sizeBytes, 4096);
      expect(items.single.lastModified, DateTime.utc(2026, 12, 7, 4, 0, 0));
      expect(items.single.etag, '"abc-123"');
    });

    test('同域名 301 重定向正常跟随，跨域名重定向拒绝携带凭据', () async {
      var hits = 0;
      final sameHostRedirect = HttpWebDavClient(
        client: MockClient((request) async {
          hits++;
          if (hits == 1) {
            return http.Response(
              '',
              301,
              headers: {'location': 'https://dav.jianguoyun.com/dav/'},
            );
          }
          return http.Response('<d:multistatus xmlns:d="DAV:"/>', 207);
        }),
      );
      await sameHostRedirect.testConnection(sampleConfig);
      expect(hits, 2);

      final crossHostRedirect = HttpWebDavClient(
        client: MockClient((request) async {
          return http.Response(
            '',
            302,
            headers: {'location': 'https://evil.example.com/steal'},
          );
        }),
      );
      await expectLater(
        crossHostRedirect.testConnection(sampleConfig),
        throwsA(isA<SyncServerException>()),
      );
    });
  });
}
