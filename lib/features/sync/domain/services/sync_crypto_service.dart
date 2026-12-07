import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../models/sync_payload.dart';
import '../models/sync_result.dart';

/// 端到端加密服务 (PBKDF2-HMAC-SHA256 + AES-256-GCM + Gzip)
///
/// 加密在本地完成后才上传至 WebDAV，服务端仅存储密文信封：
/// - 密钥派生：PBKDF2-HMAC-SHA256，每次加密生成 16 字节随机盐
/// - 认证加密：AES-256-GCM，每次加密生成 12 字节随机 Nonce
/// - 完整性保护：将算法/版本/迭代次数/压缩方式/盐/Nonce 绑定为 AAD，防止信封头被篡改
class SyncCryptoService {
  static const envelopeFormat = 'feathernote-encrypted-sync';
  static const envelopeVersion = 1;
  static const kdfName = 'PBKDF2-HMAC-SHA256';
  static const cipherName = 'AES-256-GCM';
  static const compressionGzip = 'gzip';
  static const compressionNone = 'none';

  /// 生产默认 PBKDF2 迭代次数 (在 Isolate 中执行，不阻塞 UI)
  static const defaultIterations = 100000;

  /// 解密允许的迭代次数上下界，防止畸形文件触发拒绝服务
  static const minAllowedIterations = 1000;
  static const maxAllowedIterations = 2000000;

  static const _saltLength = 16;
  static const _nonceLength = 12;
  static const _macLength = 16;

  final int pbkdf2Iterations;
  final bool useIsolate;

  const SyncCryptoService({
    this.pbkdf2Iterations = defaultIterations,
    this.useIsolate = !kIsWeb,
  });

  /// 加密同步载荷，返回可直接上传到 WebDAV 的 UTF-8 信文字节
  Future<Uint8List> encryptPayload(
    SyncPayload payload, {
    required String passphrase,
  }) async {
    if (passphrase.isEmpty) {
      throw const SyncConfigException('加密口令不能为空');
    }

    final jsonText = jsonEncode(payload.toJson());
    final rawBytes = Uint8List.fromList(utf8.encode(jsonText));
    final iterations = pbkdf2Iterations;

    if (useIsolate) {
      return Isolate.run(
        () => _encryptBytes(rawBytes, passphrase, iterations),
      );
    }
    return _encryptBytes(rawBytes, passphrase, iterations);
  }

  /// 解密 WebDAV 密文信封并还原 [SyncPayload]
  Future<SyncPayload> decryptPayload(
    Uint8List encryptedBytes, {
    required String passphrase,
  }) async {
    if (passphrase.isEmpty) {
      throw const SyncConfigException('请输入加密口令');
    }
    if (encryptedBytes.isEmpty) {
      throw const SyncFormatException('云端文件为空，无法解析');
    }

    final Uint8List plainBytes;
    if (useIsolate) {
      plainBytes = await Isolate.run(
        () => _decryptBytes(encryptedBytes, passphrase),
      );
    } else {
      plainBytes = await _decryptBytes(encryptedBytes, passphrase);
    }

    try {
      final decoded = jsonDecode(utf8.decode(plainBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const SyncFormatException('解密后的同步数据结构无效');
      }
      return SyncPayload.fromJson(decoded);
    } on SyncException {
      rethrow;
    } catch (e) {
      throw SyncFormatException('同步载荷解析失败：$e');
    }
  }

  /// 在独立函数内执行压缩 + PBKDF2 + AES-256-GCM 加密，便于安全传入 Isolate
  static Future<Uint8List> _encryptBytes(
    Uint8List rawBytes,
    String passphrase,
    int iterations,
  ) async {
    final compressed = Uint8List.fromList(GZipEncoder().encode(rawBytes));
    final salt = _randomBytes(_saltLength);
    final nonce = _randomBytes(_nonceLength);

    final saltB64 = base64Encode(salt);
    final nonceB64 = base64Encode(nonce);
    final aad = _buildAad(
      version: envelopeVersion,
      kdf: kdfName,
      iterations: iterations,
      cipher: cipherName,
      compression: compressionGzip,
      saltB64: saltB64,
      nonceB64: nonceB64,
    );

    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: 256,
    );
    final secretKey = await pbkdf2.deriveKeyFromPassword(
      password: passphrase,
      nonce: salt,
    );

    final aesGcm = AesGcm.with256bits();
    final secretBox = await aesGcm.encrypt(
      compressed,
      secretKey: secretKey,
      nonce: nonce,
      aad: aad,
    );

    final envelope = <String, dynamic>{
      'format': envelopeFormat,
      'version': envelopeVersion,
      'kdf': kdfName,
      'iterations': iterations,
      'cipher': cipherName,
      'compression': compressionGzip,
      'salt': saltB64,
      'nonce': nonceB64,
      'ciphertext': base64Encode(secretBox.cipherText),
      'mac': base64Encode(secretBox.mac.bytes),
    };

    return Uint8List.fromList(utf8.encode(jsonEncode(envelope)));
  }

  /// 在独立函数内执行信封校验 + PBKDF2 + AES-256-GCM 解密 + 解压
  static Future<Uint8List> _decryptBytes(
    Uint8List encryptedBytes,
    String passphrase,
  ) async {
    final Map<String, dynamic> envelope;
    try {
      final decoded = jsonDecode(utf8.decode(encryptedBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const SyncFormatException('云端加密文件格式无效');
      }
      envelope = decoded;
    } on SyncException {
      rethrow;
    } catch (_) {
      throw const SyncFormatException('云端文件不是有效的羽记加密同步文件');
    }

    final format = envelope['format'] as String?;
    if (format != envelopeFormat) {
      throw SyncFormatException('无法识别的文件格式：${format ?? '未知'}');
    }

    final version = (envelope['version'] as num?)?.toInt();
    if (version != envelopeVersion) {
      throw SyncFormatException('不支持的加密文件版本：v${version ?? '?'}，请升级羽记后重试');
    }

    final kdf = (envelope['kdf'] as String?) ?? '';
    final cipher = (envelope['cipher'] as String?) ?? '';
    final compression = (envelope['compression'] as String?) ?? compressionNone;
    final iterations = (envelope['iterations'] as num?)?.toInt() ?? 0;

    if (kdf != kdfName || cipher != cipherName) {
      throw SyncFormatException('不支持的加密套件：$kdf / $cipher');
    }
    if (compression != compressionGzip && compression != compressionNone) {
      throw SyncFormatException('不支持的压缩格式：$compression');
    }
    if (iterations < minAllowedIterations ||
        iterations > maxAllowedIterations) {
      throw const SyncFormatException('加密参数异常，拒绝解密');
    }

    final saltB64 = envelope['salt'] as String?;
    final nonceB64 = envelope['nonce'] as String?;
    final cipherTextB64 = envelope['ciphertext'] as String?;
    final macB64 = envelope['mac'] as String?;
    if (saltB64 == null ||
        nonceB64 == null ||
        cipherTextB64 == null ||
        macB64 == null) {
      throw const SyncFormatException('加密文件缺少必要字段，可能已损坏');
    }

    final Uint8List salt;
    final Uint8List nonce;
    final Uint8List cipherText;
    final Uint8List macBytes;
    try {
      salt = base64Decode(saltB64);
      nonce = base64Decode(nonceB64);
      cipherText = base64Decode(cipherTextB64);
      macBytes = base64Decode(macB64);
    } catch (_) {
      throw const SyncFormatException('加密文件编码已损坏');
    }

    if (salt.length != _saltLength ||
        nonce.length != _nonceLength ||
        macBytes.length != _macLength) {
      throw const SyncFormatException('加密文件头长度异常，可能已损坏');
    }

    final aad = _buildAad(
      version: version!,
      kdf: kdf,
      iterations: iterations,
      cipher: cipher,
      compression: compression,
      saltB64: saltB64,
      nonceB64: nonceB64,
    );

    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: 256,
    );
    final secretKey = await pbkdf2.deriveKeyFromPassword(
      password: passphrase,
      nonce: salt,
    );

    final aesGcm = AesGcm.with256bits();
    final List<int> decrypted;
    try {
      decrypted = await aesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
        secretKey: secretKey,
        aad: aad,
      );
    } on SecretBoxAuthenticationError {
      throw const SyncCryptoException('加密口令不正确或云端文件已被篡改，请核对口令后重试');
    } catch (_) {
      throw const SyncCryptoException('解密失败，请核对加密口令是否正确');
    }

    if (compression == compressionGzip) {
      try {
        return GZipDecoder().decodeBytes(decrypted);
      } catch (_) {
        throw const SyncFormatException('云端压缩数据已损坏，无法解压');
      }
    }
    return Uint8List.fromList(decrypted);
  }

  static List<int> _buildAad({
    required int version,
    required String kdf,
    required int iterations,
    required String cipher,
    required String compression,
    required String saltB64,
    required String nonceB64,
  }) {
    return utf8.encode(
      '$envelopeFormat|v$version|$kdf|$iterations|$cipher|$compression|$saltB64|$nonceB64',
    );
  }

  static Uint8List _randomBytes(int length) {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(length, (_) => random.nextInt(256)),
    );
  }
}
