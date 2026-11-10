import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart';
import 'package:kerosene/core/config/app_config.dart';
import 'package:kerosene/core/logging/app_log.dart';
import 'package:kerosene/core/providers/network_status_provider.dart';
import 'package:dio_smart_retry/dio_smart_retry.dart';
import 'package:dio_cache_interceptor/dio_cache_interceptor.dart';
import 'package:kerosene/core/errors/exceptions.dart';
import 'package:kerosene/core/network/api_response_interceptor.dart';
import 'package:kerosene/core/network/api_client_route_policy.dart';
import 'package:kerosene/core/network/api_client_platform.dart' as platform;
import 'package:kerosene/core/providers/tor_providers.dart';
import 'package:kerosene/core/utils/snackbar_helper.dart';
import 'api_transport.dart';
import 'request_coalescer.dart';
import 'encrypted_etag_cache_interceptor.dart';
import 'package:kerosene/core/security/secure_storage_service.dart';

/// Cliente HTTP configurado com Dio
class ApiClient implements ApiTransport {
  static const int _paranoidMaxPayloadBytes = 2048;
  static const int _psbtMaxPayloadBytes = 64 * 1024;
  static const Set<String> _challengeConsumingAuthPaths = {
    // PoW is single-use: retrying signup after a transport 5xx would replay
    // the nonce/challenge pair and turn a transient error into a false auth
    // failure.
    AppConfig.authSignup,
    AppConfig.authPasskeyOnboardingFinish,
    AppConfig.authPasskeyVerify,
    AppConfig.authPasskeyRegister,
    AppConfig.authDeviceKeyOnboardingFinish,
    AppConfig.authDeviceKeyVerify,
    AppConfig.authDeviceKeyRegisterFinish,
    AppConfig.authEmergencyRecoveryStart,
    AppConfig.authEmergencyRecoveryFinish,
    AppConfig.authEmergencyRecoveryDeviceKeyChallenge,
    AppConfig.authBackupCodesRegenerate,
    AppConfig.authTotpSetup,
    AppConfig.authTotpVerify,
    AppConfig.authTotpDisable,
    // Verification mutates the failed-attempt counter. A lost response must
    // not consume another attempt without an explicit user action.
    AppConfig.authAppPinVerify,
    // Recovery consumes a one-use assertion and replaces the PIN atomically.
    '${AppConfig.authAppPin}/recover',
  };
  late final Dio _dio;
  Dio get dio => _dio; // Added for TokenInterceptor retry logic
  final Ref ref; // Add Ref to access providers

  final ApiClientRoutePolicy routePolicy;

  ApiClient({
    required String baseUrl,
    required this.ref,
    this.routePolicy = ApiClientRoutePolicy.auto,
    int connectTimeout = 60000,
    int receiveTimeout = 60000,
  }) {
    final normalizedBaseUrl = AppConfig.normalizeUrl(baseUrl);
    _dio = Dio(
      BaseOptions(
        baseUrl: normalizedBaseUrl,
        connectTimeout: Duration(milliseconds: connectTimeout),
        receiveTimeout: Duration(milliseconds: receiveTimeout),
        headers: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
      ),
    );

    _configureProxyRouting();

    // Adicionar interceptors
    // Auth and recovery payloads contain one-time credentials on every platform.
    _dio.interceptors.add(_LogInterceptor());
    _dio.interceptors.add(ApiResponseInterceptor());

    final retryEvaluator = DefaultRetryEvaluator({
      408, // RequestTimeout
      // 500 e 502 removidos — erros 500/502 não se recuperam com retry imediato e congestionam o circuito Tor
      503, // ServiceUnavailable
      504, // GatewayTimeout
      440, // LoginTimeout
      522, // ConnectionTimedOut
      524, // ATimeoutOccurred
      598, // NetworkReadTimeoutError
      599, // NetworkConnectTimeoutError
    });

    // Retry Interceptor for Network Resilience (Phase 5)
    _dio.interceptors.add(
      RetryInterceptor(
        dio: _dio,
        logPrint: (msg) {
          // Print only the first line of retry messages to avoid multi-line noise
          final firstLine = msg.split('\n').first;
          appLog('[Retry] $firstLine');
        },
        retries: 2,
        retryDelays: const [
          Duration(seconds: 2),
          Duration(seconds: 4),
        ],
        retryEvaluator: (error, attempt) {
          if (!shouldRetryRequest(
            method: error.requestOptions.method,
            path: error.requestOptions.path,
            data: error.requestOptions.data,
          )) {
            return false;
          }
          return retryEvaluator.evaluate(error, attempt);
        },
      ),
    );

    // Cache Interceptor for Network Caching (Phase 5)
    _dio.interceptors.add(
      DioCacheInterceptor(
        options: CacheOptions(
          store: MemCacheStore(),
          policy: CachePolicy.request,
          hitCacheOnErrorExcept: [401, 403],
          maxStale: const Duration(minutes: 5),
          priority: CachePriority.normal,
          cipher: null,
          keyBuilder: CacheOptions.defaultCacheKeyBuilder,
          allowPostMethod: false,
        ),
      ),
    );

    // Encrypted ETag Interceptor for 240 FPS (HTTP 304 Zero-Copy / Zero-Network)
    _dio.interceptors.add(
      EncryptedETagCacheInterceptor(
        secureStorage: SecureStorageService(),
      ),
    );

    _initCookieManager();
  }

  Future<void> _initCookieManager() async {
    await platform.initializeCookieSupport(_dio);
  }

  final RequestCoalescer _requestCoalescer = RequestCoalescer(
    coalesceWindow: const Duration(seconds: 2),
  );

  /// Adicionar um interceptor customizado
  void addInterceptor(Interceptor interceptor) {
    _dio.interceptors.insert(
      0,
      interceptor,
    ); // Insert at beginning to run before others
  }

  /// GET request com Single-Flight Coalescing
  @override
  Future<Response> get(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    Options? options,
  }) async {
    final key = _requestCoalescer.computeKey(
      method: 'GET',
      path: path,
      queryParameters: queryParameters,
    );

    return _requestCoalescer.run(key, () {
      return _executeGet(
        path,
        queryParameters: queryParameters,
        headers: headers,
        options: options,
      );
    });
  }

  Future<Response> _executeGet(
    String path, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    Options? options,
  }) async {
    try {
      await _prepareRequestRoute();
      final mergedOptions = _mergeOptions(options, headers);
      final response = await _dio.get(
        path,
        queryParameters: queryParameters,
        options: mergedOptions,
      );
      ref.read(networkStatusProvider.notifier).markOnline();
      return response;
    } catch (e) {
      throw _handleError(e);
    }
  }

  /// POST request
  @override
  Future<Response> post(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    Options? options,
  }) async {
    try {
      _validatePayloadSize(path, data);
      await _prepareRequestRoute();
      final mergedOptions = _mergeOptions(options, headers);
      final response = await _dio.post(
        path,
        data: data,
        queryParameters: queryParameters,
        options: mergedOptions,
      );
      ref.read(networkStatusProvider.notifier).markOnline();
      return response;
    } catch (e) {
      throw _handleError(e);
    }
  }

  /// PUT request
  Future<Response> put(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    Options? options,
  }) async {
    try {
      _validatePayloadSize(path, data);
      await _prepareRequestRoute();
      final mergedOptions = _mergeOptions(options, headers);
      final response = await _dio.put(
        path,
        data: data,
        queryParameters: queryParameters,
        options: mergedOptions,
      );
      ref.read(networkStatusProvider.notifier).markOnline();
      return response;
    } catch (e) {
      throw _handleError(e);
    }
  }

  /// PATCH request
  Future<Response> patch(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    Options? options,
  }) async {
    try {
      _validatePayloadSize(path, data);
      await _prepareRequestRoute();
      final mergedOptions = _mergeOptions(options, headers);
      final response = await _dio.patch(
        path,
        data: data,
        queryParameters: queryParameters,
        options: mergedOptions,
      );
      ref.read(networkStatusProvider.notifier).markOnline();
      return response;
    } catch (e) {
      throw _handleError(e);
    }
  }

  /// DELETE request
  Future<Response> delete(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    Options? options,
  }) async {
    try {
      _validatePayloadSize(path, data);
      await _prepareRequestRoute();
      final mergedOptions = _mergeOptions(options, headers);
      final response = await _dio.delete(
        path,
        data: data,
        queryParameters: queryParameters,
        options: mergedOptions,
      );
      ref.read(networkStatusProvider.notifier).markOnline();
      return response;
    } catch (e) {
      throw _handleError(e);
    }
  }

  Future<void> _prepareRequestRoute() async {
    if (routePolicy == ApiClientRoutePolicy.clearnet) {
      final host = Uri.tryParse(_dio.options.baseUrl)
              ?.host
              .toLowerCase()
              .replaceFirst(RegExp(r'\.$'), '') ??
          '';
      if (host.endsWith('.onion')) {
        throw const NetworkException(
            message: 'Onion endpoints require a Tor route.');
      }
      return;
    }
    await platform.ensureNetworkReady(
      ref: ref,
      routePolicy: routePolicy,
      baseUrl: _dio.options.baseUrl,
    );
    syncBaseUrlForResolvedRoute(ref.read(torApiUrlProvider));
    _configureProxyRouting();
  }

  /// Updates the private application's resolved relay without rebuilding the
  /// client or its authentication dependencies. Explicit direct routes stay fixed.
  void syncBaseUrlForResolvedRoute(String resolvedBaseUrl) {
    if (routePolicy == ApiClientRoutePolicy.clearnet) return;
    final normalized = AppConfig.normalizeUrl(resolvedBaseUrl);
    if (normalized.isEmpty || normalized == _dio.options.baseUrl) {
      return;
    }
    _dio.options.baseUrl = normalized;
  }

  /// Mesclar options com headers customizados
  Options _mergeOptions(Options? options, Map<String, String>? headers) {
    if (headers == null) return options ?? Options();

    final currentHeaders = Map<String, dynamic>.from(options?.headers ?? {});
    currentHeaders.addAll(headers);

    return (options ?? Options()).copyWith(headers: currentHeaders);
  }

  void _validatePayloadSize(String path, dynamic data) {
    if (data == null) {
      return;
    }

    List<int>? payloadBytes;

    if (data is String) {
      payloadBytes = utf8.encode(data);
    } else if (data is List<int>) {
      payloadBytes = data;
    } else if (data is Map || data is List) {
      payloadBytes = utf8.encode(jsonEncode(data));
    }

    if (payloadBytes == null ||
        payloadBytes.length <= _maxPayloadBytesForPath(path)) {
      return;
    }

    const message =
        'O conteúdo é grande demais para enviar com segurança. Reduza as informações e tente novamente.';
    SnackbarHelper.showWarning(message, title: 'Conteúdo muito grande');
    throw const ValidationException(
      message: message,
      errorCode: 'ERR_PAYLOAD_TOO_LARGE',
    );
  }

  int _maxPayloadBytesForPath(String path) {
    if (((path.startsWith('/api/admin/kfe/reserves/psbts/') ||
                path.startsWith('/kfe/cold-wallet/psbts/')) &&
            (path.endsWith('/signed') || path.endsWith('/broadcast'))) ||
        (path.startsWith('/kfe/wallets/') &&
            path.endsWith('/cold-wallet/psbt'))) {
      return _psbtMaxPayloadBytes;
    }
    return _paranoidMaxPayloadBytes;
  }

  @visibleForTesting
  static bool shouldRetryRequest({
    required String method,
    required String path,
    Object? data,
  }) {
    if (!_canConsumeOneTimeChallenge(method)) {
      return true;
    }

    final normalizedPath = _normalizeRequestPath(path);
    // Wallet creation and plan registration have no reusable idempotency key.
    // A lost POST response must be reconciled by reading inventory/history.
    if (method.toUpperCase() == 'POST' &&
        (normalizedPath == AppConfig.kfeWallets ||
            normalizedPath == AppConfig.adminCellPlans)) {
      return false;
    }
    if (_challengeConsumingAuthPaths.contains(normalizedPath)) {
      return false;
    }

    return !_containsOneTimeCredentialProof(data);
  }

  static bool _canConsumeOneTimeChallenge(String method) {
    switch (method.toUpperCase()) {
      case 'POST':
      case 'PUT':
      case 'PATCH':
      case 'DELETE':
        return true;
      default:
        return false;
    }
  }

  static String _normalizeRequestPath(String path) {
    final parsed = Uri.tryParse(path);
    final parsedPath = parsed?.path;
    if (parsedPath != null && parsedPath.isNotEmpty) {
      return parsedPath;
    }
    final queryIndex = path.indexOf('?');
    return queryIndex >= 0 ? path.substring(0, queryIndex) : path;
  }

  static bool _containsOneTimeCredentialProof(Object? data) {
    if (data is Map) {
      final keys = data.keys.map((key) => key.toString()).toSet();
      final hasWebAuthnProof = keys.contains('signature') &&
          keys.contains('authData') &&
          keys.contains('clientDataJSON');
      final hasPasskeyAssertion = keys.contains('passkeyAssertionJson') ||
          keys.contains('passkeyAssertionResponseJSON');
      if (hasWebAuthnProof || hasPasskeyAssertion) {
        return true;
      }
      return data.values.any(_containsOneTimeCredentialProof);
    }

    if (data is Iterable) {
      return data.any(_containsOneTimeCredentialProof);
    }

    if (data is String) {
      final trimmed = data.trim();
      if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) {
        return false;
      }
      try {
        return _containsOneTimeCredentialProof(jsonDecode(trimmed));
      } catch (_) {
        return false;
      }
    }

    return false;
  }

  @visibleForTesting
  static bool shouldUseSocksProxy({
    required String baseUrl,
    required ApiClientRoutePolicy routePolicy,
    required bool torRunning,
  }) {
    final normalizedBaseUrl = baseUrl.toLowerCase();
    final isLocalRelay = normalizedBaseUrl.contains('127.0.0.1') ||
        normalizedBaseUrl.contains('localhost');

    if (isLocalRelay || !torRunning) {
      return false;
    }

    switch (routePolicy) {
      case ApiClientRoutePolicy.tor:
        return true;
      case ApiClientRoutePolicy.clearnet:
        return false;
      case ApiClientRoutePolicy.auto:
        return normalizedBaseUrl.contains('.onion');
    }
  }

  // Headers are now managed exclusively by TokenInterceptor

  @visibleForTesting
  static AppException exceptionFromBadResponse(DioException error) {
    final statusCode = error.response?.statusCode;
    var message = 'Não conseguimos concluir a solicitação agora.';
    String? errorCode;
    String? traceId = ApiResponseInterceptor.extractTraceId(
      error.response,
      error.error,
    );
    Object? errorData;

    final data = error.response?.data;
    if (data is Map) {
      message = _optionalString(data['message']) ?? message;
      errorCode = _optionalString(data['errorCode']);
      traceId = _optionalString(data['traceId']) ?? traceId;
      if (data.containsKey('data')) errorData = data['data'];
    } else if (data is String) {
      try {
        final json = jsonDecode(data);
        if (json is Map) {
          message = _optionalString(json['message']) ?? message;
          errorCode = _optionalString(json['errorCode']);
          traceId = _optionalString(json['traceId']) ?? traceId;
          if (json.containsKey('data')) {
            errorData = json['data'];
          }
        } else {
          message = data.length > 100 ? data.substring(0, 100) : data;
        }
      } catch (_) {
        message = data.length > 100 ? data.substring(0, 100) : data;
      }
    } else if (error.error != null) {
      if (error.error is String) {
        message = error.error as String;
      } else if (error.error is Map) {
        final errMap = error.error as Map;
        message = _optionalString(errMap['message']) ?? message;
        errorCode = _optionalString(errMap['errorCode']) ?? errorCode;
        traceId = _optionalString(errMap['traceId']) ?? traceId;
        if (errMap.containsKey('data')) {
          errorData = errMap['data'];
        }
      }
    }

    if (statusCode == 401 || statusCode == 403) {
      return AuthException(
        message: message,
        statusCode: statusCode,
        errorCode: errorCode,
        traceId: traceId,
        data: errorData,
      );
    }

    if (statusCode != null && statusCode >= 500) {
      return ServerException(
        message: message,
        statusCode: statusCode,
        errorCode: errorCode,
        traceId: traceId,
        data: errorData,
      );
    }

    return ValidationException(
      message: message,
      statusCode: statusCode,
      errorCode: errorCode,
      traceId: traceId,
      data: errorData,
    );
  }

  static String? _optionalString(Object? value) {
    if (value is String && value.trim().isNotEmpty) {
      return value;
    }
    return null;
  }

  /// Tratamento de erros
  AppException _handleError(dynamic error) {
    if (error is AppException) {
      return error;
    }

    if (error is DioException) {
      if (error.response != null && ref.mounted) {
        ref.read(networkStatusProvider.notifier).markOnline();
      }
      if (error.error is AppException) return error.error as AppException;

      switch (error.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
          if (ref.mounted) {
            ref.read(networkStatusProvider.notifier).reportError(error);
          }
          return const NetworkException(message: 'Tempo de conexão esgotado');

        case DioExceptionType.connectionError:
          if (ref.mounted) {
            ref.read(networkStatusProvider.notifier).reportError(error);
          }
          return const NetworkException();

        case DioExceptionType.badResponse:
          return exceptionFromBadResponse(error);

        default:
          final statusCode = error.response?.statusCode;
          final errorStr = error.error?.toString();
          return AppException(
            message: error.message ??
                errorStr ??
                'Erro desconhecido (HTTP $statusCode)',
            statusCode: statusCode,
            traceId: ApiResponseInterceptor.extractTraceId(
              error.response,
              error.error,
            ),
          );
      }
    }

    return AppException(message: error.toString());
  }
}

/// Interceptor para logging — conciso e sem dados sensíveis
class _LogInterceptor extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    appLog('[${options.method}] ${options.uri.host}${options.uri.path}');
    super.onRequest(options, handler);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    appLog('[${response.statusCode}] ${response.requestOptions.uri.path}');
    super.onResponse(response, handler);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final code = err.response?.statusCode ?? '?';
    final path = err.requestOptions.uri.path;
    final rawCode =
        err.response?.data is Map ? err.response!.data['errorCode'] : null;
    final errCode =
        rawCode is String && RegExp(r'^[A-Z][A-Z0-9_]{0,80}$').hasMatch(rawCode)
            ? ' ($rawCode)'
            : '';
    appLog('[$code] $path$errCode');
    super.onError(err, handler);
  }
}

extension ApiClientProxy on ApiClient {
  void _configureProxyRouting() {
    platform.configureProxyRouting(
      dio: _dio,
      ref: ref,
      routePolicy: routePolicy,
      baseUrl: _dio.options.baseUrl,
      shouldUseSocksProxy: ApiClient.shouldUseSocksProxy,
    );
  }
}
