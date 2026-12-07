import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:feathernote/features/notes/domain/models/note.dart';
import 'package:feathernote/features/sync/domain/models/sync_payload.dart';
import 'package:feathernote/features/sync/domain/models/sync_result.dart';
import 'package:feathernote/features/sync/domain/services/sync_crypto_service.dart';
import 'package:feathernote/features/tags/domain/models/tag.dart';

void main() {
  SyncPayload buildSamplePayload() {
    final now = DateTime.utc(2026, 12, 7, 6, 0, 0);
    return SyncPayload(
      deviceId: 'device-a',
      syncedAt: now,
      notes: [
        Note(
          id: 'note-1',
          title: '机密日记 🪶',
          content: '# 今日复盘\n- [x] 完成 WebDAV 加密同步\n- [ ] 换机测试',
          colorId: 'sakura',
          isPinned: true,
          tags: ['随笔', '隐私'],
          createdAt: now.subtract(const Duration(hours: 2)),
          updatedAt: now,
        ),
        Note(
          id: 'note-2',
          title: '已删笔记',
          content: '在废纸篓中',
          isDeleted: true,
          deletedAt: now,
          createdAt: now.subtract(const Duration(days: 1)),
          updatedAt: now,
        ),
      ],
      tags: [
        Tag(id: '随笔', name: '随笔', color: 'sakura', createdAt: now),
        Tag(id: '隐私', name: '隐私', color: 'lavender', createdAt: now),
      ],
      deletedNotes: {'note-old': now.subtract(const Duration(days: 2))},
      deletedTags: {'旧标签': now.subtract(const Duration(days: 3))},
    );
  }

  group('SyncCryptoService (PBKDF2-HMAC-SHA256 + AES-256-GCM + Gzip)', () {
    const fastCrypto = SyncCryptoService(
      pbkdf2Iterations: 1000,
      useIsolate: false,
    );

    test('加解密完整往返还原笔记、标签与墓碑且密文不泄露明文', () async {
      final payload = buildSamplePayload();

      final encrypted = await fastCrypto.encryptPayload(
        payload,
        passphrase: 'MyStrongPassphrase#2026',
      );

      final envelopeText = utf8.decode(encrypted);
      expect(envelopeText, contains(SyncCryptoService.envelopeFormat));
      expect(envelopeText, isNot(contains('机密日记')));
      expect(envelopeText, isNot(contains('今日复盘')));
      expect(envelopeText, isNot(contains('隐私')));

      final decrypted = await fastCrypto.decryptPayload(
        encrypted,
        passphrase: 'MyStrongPassphrase#2026',
      );

      expect(decrypted.deviceId, 'device-a');
      expect(decrypted.notes.length, 2);
      expect(decrypted.notes.first.title, '机密日记 🪶');
      expect(decrypted.notes.first.isPinned, isTrue);
      expect(decrypted.notes.first.tags, ['随笔', '隐私']);
      expect(decrypted.notes.last.isDeleted, isTrue);
      expect(decrypted.tags.length, 2);
      expect(decrypted.deletedNotes.keys, contains('note-old'));
      expect(decrypted.deletedTags.keys, contains('旧标签'));
    });

    test('每次加密使用独立随机盐与 Nonce，相同明文产出不同密文', () async {
      final payload = buildSamplePayload();
      final enc1 = await fastCrypto.encryptPayload(payload, passphrase: 'secret');
      final enc2 = await fastCrypto.encryptPayload(payload, passphrase: 'secret');

      final map1 = jsonDecode(utf8.decode(enc1)) as Map<String, dynamic>;
      final map2 = jsonDecode(utf8.decode(enc2)) as Map<String, dynamic>;

      expect(map1['salt'], isNot(equals(map2['salt'])));
      expect(map1['nonce'], isNot(equals(map2['nonce'])));
      expect(map1['ciphertext'], isNot(equals(map2['ciphertext'])));
    });

    test('错误口令解密抛出 SyncCryptoException', () async {
      final encrypted = await fastCrypto.encryptPayload(
        buildSamplePayload(),
        passphrase: 'correct-password',
      );

      await expectLater(
        fastCrypto.decryptPayload(encrypted, passphrase: 'wrong-password'),
        throwsA(isA<SyncCryptoException>()),
      );
    });

    test('篡改密文或信封头 AAD 字段均会触发完整性校验失败', () async {
      final encrypted = await fastCrypto.encryptPayload(
        buildSamplePayload(),
        passphrase: 'secret-key',
      );
      final envelope =
          jsonDecode(utf8.decode(encrypted)) as Map<String, dynamic>;

      // 1. 篡改密文任意字节
      final cipherBytes = base64Decode(envelope['ciphertext'] as String);
      cipherBytes[0] ^= 0xFF;
      final tamperedCipher = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            ...envelope,
            'ciphertext': base64Encode(cipherBytes),
          }),
        ),
      );
      await expectLater(
        fastCrypto.decryptPayload(tamperedCipher, passphrase: 'secret-key'),
        throwsA(isA<SyncCryptoException>()),
      );

      // 2. 篡改信封头 iterations (AAD 绑定保护)
      final tamperedHeader = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            ...envelope,
            'iterations': 2000,
          }),
        ),
      );
      await expectLater(
        fastCrypto.decryptPayload(tamperedHeader, passphrase: 'secret-key'),
        throwsA(isA<SyncCryptoException>()),
      );
    });

    test('非法格式、未知版本与异常迭代次数抛出 SyncFormatException', () async {
      await expectLater(
        fastCrypto.decryptPayload(
          Uint8List.fromList(utf8.encode('not json')),
          passphrase: 'p',
        ),
        throwsA(isA<SyncFormatException>()),
      );

      final badVersion = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'format': SyncCryptoService.envelopeFormat,
            'version': 99,
          }),
        ),
      );
      await expectLater(
        fastCrypto.decryptPayload(badVersion, passphrase: 'p'),
        throwsA(isA<SyncFormatException>()),
      );

      final hugeIter = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'format': SyncCryptoService.envelopeFormat,
            'version': 1,
            'kdf': SyncCryptoService.kdfName,
            'cipher': SyncCryptoService.cipherName,
            'compression': SyncCryptoService.compressionGzip,
            'iterations': 99999999,
            'salt': base64Encode(List.filled(16, 1)),
            'nonce': base64Encode(List.filled(12, 2)),
            'ciphertext': base64Encode([1, 2, 3]),
            'mac': base64Encode(List.filled(16, 3)),
          }),
        ),
      );
      await expectLater(
        fastCrypto.decryptPayload(hugeIter, passphrase: 'p'),
        throwsA(isA<SyncFormatException>()),
      );
    });

    test('默认 100000 次迭代 + Isolate 加密解密端到端正常工作', () async {
      const prodCrypto = SyncCryptoService(
        pbkdf2Iterations: SyncCryptoService.defaultIterations,
        useIsolate: true,
      );
      final payload = buildSamplePayload();

      final encrypted = await prodCrypto.encryptPayload(
        payload,
        passphrase: 'prod-passphrase',
      );
      final decrypted = await prodCrypto.decryptPayload(
        encrypted,
        passphrase: 'prod-passphrase',
      );
      expect(decrypted.notes.length, payload.notes.length);
      expect(decrypted.notes.first.content, payload.notes.first.content);
    });
  });
}
