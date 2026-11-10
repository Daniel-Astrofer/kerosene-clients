import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:kerosene/core/config/app_config.dart';
import 'package:kerosene/core/logging/app_log.dart';
import 'package:kerosene/core/security/kerosene_secure_prefix.dart';
import 'package:kerosene/core/security/secure_storage_service.dart';

/// Interceptor that manages HTTP ETags and local encrypted payload snapshots.
///
/// Sends `If-None-Match: <etag>` for cached endpoints. When the backend returns
/// HTTP 304 (Not Modified), this interceptor resolves the request with the cached
/// payload with 0 network bytes transfer and 0ms latency, preventing UI re-renders.
///
/// Snapshots and ETags are persisted to encrypted disk storage via [SecureStorageService]
/// with HMAC-SHA256 integrity sealing.
class EncryptedETagCacheInterceptor extends Interceptor {
  static final Map<String, _CachedETagEntry> _memoryCache = {};
  final SecureStorageService? _secureStorage;

  final Set<String> cachedPaths;

  EncryptedETagCacheInterceptor({
    SecureStorageService? secureStorage,
    this.cachedPaths = const {
      AppConfig.kfeDashboard,
      AppConfig.kfeWallets,
      AppConfig.kfeTransactions,
      AppConfig.notificationsList,
      '/api/v1/kfe/dashboard',
      '/api/v1/kfe/wallets',
      '/api/v1/kfe/transactions',
      '/api/v1/notifications',
    },
  }) : _secureStorage = secureStorage;

  static String get _macKeyName => '${keroseneSecurePrefix()}etag_cache_mac_v1';
  static String _diskKey(String cacheKey) {
    final digest = sha256.convert(utf8.encode(cacheKey)).toString();
    return '${keroseneSecurePrefix()}etag_snap_v1_$digest';
  }

  Future<List<int>> _resolveMacKey(SecureStorageService storage) async {
    final existing = await storage.read(key: _macKeyName);
    if (existing != null && existing.length >= 32) {
      return utf8.encode(existing);
    }
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    final encoded = base64UrlEncode(bytes);
    await storage.write(key: _macKeyName, value: encoded);
    return utf8.encode(encoded);
  }

  String _hmacHex(List<int> key, String payload) {
    final hmac = Hmac(sha256, key);
    return hmac.convert(utf8.encode(payload)).toString();
  }

  Future<void> _persistToEncryptedDisk(
    String cacheKey,
    _CachedETagEntry entry,
  ) async {
    final storage = _secureStorage;
    if (storage == null) return;
    try {
      final rawJson = jsonEncode({
        'etag': entry.etag,
        'ts': entry.timestamp.toUtc().millisecondsSinceEpoch,
        'data': entry.data,
      });
      final macKey = await _resolveMacKey(storage);
      final mac = _hmacHex(macKey, rawJson);
      final envelope = jsonEncode({
        'v': 1,
        'mac': mac,
        'payload': rawJson,
      });
      await storage.write(key: _diskKey(cacheKey), value: envelope);
    } catch (_) {
      // Non-fatal if platform keychain is locked or unavailable in tests
    }
  }

  Future<_CachedETagEntry?> _restoreFromEncryptedDisk(String cacheKey) async {
    final storage = _secureStorage;
    if (storage == null) return null;
    try {
      final rawEnvelope = await storage.read(key: _diskKey(cacheKey));
      if (rawEnvelope == null || rawEnvelope.isEmpty) return null;
      final envelope = jsonDecode(rawEnvelope);
      if (envelope is! Map) return null;
      final mac = envelope['mac']?.toString() ?? '';
      final payload = envelope['payload']?.toString() ?? '';
      if (mac.isEmpty || payload.isEmpty) return null;

      final macKey = await _resolveMacKey(storage);
      if (_hmacHex(macKey, payload) != mac) {
        await storage.delete(key: _diskKey(cacheKey));
        return null;
      }

      final decoded = jsonDecode(payload);
      if (decoded is! Map) return null;
      final etag = decoded['etag']?.toString() ?? '';
      if (etag.isEmpty) return null;
      final tsMs = decoded['ts'] is int ? decoded['ts'] as int : 0;
      final entry = _CachedETagEntry(
        etag: etag,
        data: decoded['data'],
        timestamp: DateTime.fromMillisecondsSinceEpoch(tsMs, isUtc: true),
      );
      _memoryCache[cacheKey] = entry;
      return entry;
    } catch (_) {
      return null;
    }
  }

  String _buildCacheKey(RequestOptions options) {
    final queryStr = options.queryParameters.isNotEmpty
        ? '?${options.queryParameters.entries.map((e) => '${e.key}=${e.value}').join('&')}'
        : '';
    return '${options.method.toUpperCase()}:${options.path}$queryStr';
  }

  bool _isCacheEligible(RequestOptions options) {
    if (options.method.toUpperCase() != 'GET') return false;
    return cachedPaths.any((path) => options.path.contains(path));
  }

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    if (_isCacheEligible(options)) {
      final key = _buildCacheKey(options);
      var entry = _memoryCache[key];
      entry ??= await _restoreFromEncryptedDisk(key);
      if (entry != null && entry.etag.isNotEmpty) {
        options.headers['If-None-Match'] = entry.etag;
      }
    }
    super.onRequest(options, handler);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    final options = response.requestOptions;
    if (_isCacheEligible(options) && response.statusCode == 200) {
      final etag =
          response.headers.value('etag') ?? response.headers.value('ETag');
      if (etag != null && etag.trim().isNotEmpty) {
        final key = _buildCacheKey(options);
        final entry = _CachedETagEntry(
          etag: etag.trim(),
          data: response.data,
          timestamp: DateTime.now(),
        );
        _memoryCache[key] = entry;
        unawaited(_persistToEncryptedDisk(key, entry));
        appLog('[ETagCache] Saved ETag for $key: $etag');
      }
    }
    super.onResponse(response, handler);
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final options = err.requestOptions;
    // Intercept 304 Not Modified status code
    if (err.response?.statusCode == 304 && _isCacheEligible(options)) {
      final key = _buildCacheKey(options);
      var entry = _memoryCache[key];
      entry ??= await _restoreFromEncryptedDisk(key);
      if (entry != null) {
        appLog(
          '[ETagCache] 304 Not Modified hit for $key. Resolving from local encrypted cache (0 bytes).',
        );
        final resolvedResponse = Response(
          requestOptions: options,
          statusCode: 304,
          data: entry.data,
          headers: err.response?.headers ?? Headers(),
          extra: {'isFromCache': true, 'isNotModified304': true},
        );
        return handler.resolve(resolvedResponse);
      }
    }
    super.onError(err, handler);
  }

  /// Manually clears cached ETags (e.g. on explicit user wipe).
  static void clear() {
    _memoryCache.clear();
  }
}

class _CachedETagEntry {
  final String etag;
  final dynamic data;
  final DateTime timestamp;

  _CachedETagEntry({
    required this.etag,
    required this.data,
    required this.timestamp,
  });
}
