import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerosene/core/config/app_config.dart';
import 'package:kerosene/core/network/encrypted_etag_cache_interceptor.dart';
import 'package:kerosene/core/network/isolate_data_decoder.dart';
import 'package:kerosene/features/financial_accounts/data/entities/wallet_dto.dart';
import 'package:kerosene/features/movement/data/entities/transaction_dto.dart';

class _MockETagAdapter implements HttpClientAdapter {
  int callCount = 0;
  String? lastIfNoneMatch;
  final String etag = '"v1-etag-hash"';
  final Map<String, dynamic> payload = {
    'wallets': [
      {'id': 'w_1', 'name': 'Main Vault', 'availableSats': 150000}
    ],
    'recentTransactions': [
      {
        'id': 'tx_1',
        'walletId': 'w_1',
        'type': 'DEPOSIT',
        'status': 'COMPLETED',
        'amountSatoshis': 150000,
        'feeSatoshis': 0,
        'confirmations': 6,
        'timestamp': '2026-11-10T12:00:00Z'
      }
    ]
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    callCount++;
    lastIfNoneMatch = options.headers['If-None-Match']?.toString();

    if (lastIfNoneMatch == etag) {
      return ResponseBody.fromString(
        '',
        304,
        headers: {
          'etag': [etag],
        },
      );
    }

    return ResponseBody.fromString(
      jsonEncode(payload),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
        'etag': [etag],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  setUp(() {
    EncryptedETagCacheInterceptor.clear();
  });

  group('EncryptedETagCacheInterceptor', () {
    test('stores ETag on 200 and resolves 304 Not Modified from local cache',
        () async {
      final dio = Dio(BaseOptions(baseUrl: 'https://api.kerosene.test'));
      final adapter = _MockETagAdapter();
      dio.httpClientAdapter = adapter;
      dio.interceptors.add(EncryptedETagCacheInterceptor());

      // First request: 200 OK with ETag
      final res1 = await dio.get(AppConfig.kfeDashboard);
      expect(res1.statusCode, 200);
      expect(adapter.lastIfNoneMatch, isNull);
      expect(res1.data['wallets'][0]['id'], 'w_1');

      // Second request: sends If-None-Match, server returns 304, interceptor resolves data
      final res2 = await dio.get(AppConfig.kfeDashboard);
      expect(res2.statusCode, 304);
      expect(adapter.lastIfNoneMatch, '"v1-etag-hash"');
      expect(res2.extra['isFromCache'], isTrue);
      expect(res2.extra['isNotModified304'], isTrue);
      expect(res2.data['wallets'][0]['id'], 'w_1');
    });
  });

  group('IsolateDataDecoder & Dart 3.13 Extension Types', () {
    test('decodes UTF-8 bytes zero-copy in background isolate', () async {
      final rawMap = {
        'id': 'tx_99',
        'walletId': 'w_main',
        'type': 'WITHDRAWAL',
        'status': 'CONFIRMED',
        'amountSatoshis': 21000000,
        'feeSatoshis': 150,
        'confirmations': 3,
        'timestamp': '2026-11-10T15:00:00Z',
      };
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode([rawMap])));

      final dtos = await IsolateDataDecoder.parseList<TransactionDto>(
        bytes,
        TransactionDto.fromJson,
      );

      expect(dtos.length, 1);
      final tx = dtos.first;
      expect(tx.id, const TxId('tx_99'));
      expect(tx.amountSatoshis.value, 21000000);
      expect(tx.amountSatoshis.toBtc(), closeTo(0.21, 1e-9));
      expect(tx.confirmations, 3);
    });

    test('parses WalletDto with zero-cost WalletId and Satoshis extension types',
        () {
      final json = {
        'id': 'wallet_cold_01',
        'name': 'Cold Storage',
        'type': 'WATCH_ONLY',
        'balanceSatoshis': 500000000,
      };

      final dto = WalletDto.fromJson(json);
      expect(dto.id, const WalletId('wallet_cold_01'));
      expect(dto.name, 'Cold Storage');
      expect(dto.type, 'WATCH_ONLY');
      expect(dto.balanceSatoshis.toBtc(), closeTo(5.0, 1e-9));
    });
  });
}
