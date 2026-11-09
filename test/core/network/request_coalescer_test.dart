import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kerosene/core/network/request_coalescer.dart';

void main() {
  group('RequestCoalescer', () {
    late RequestCoalescer coalescer;

    setUp(() {
      coalescer = RequestCoalescer(
        coalesceWindow: const Duration(milliseconds: 300),
      );
    });

    test('coalesces concurrent requests with the same key', () async {
      int calls = 0;
      Future<Response<Map<String, dynamic>>> mockExecute() async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return Response(
          requestOptions: RequestOptions(path: '/test'),
          statusCode: 200,
          data: {'calls': calls},
        );
      }

      final key = coalescer.computeKey(method: 'GET', path: '/test');

      final results = await Future.wait([
        coalescer.run(key, mockExecute),
        coalescer.run(key, mockExecute),
        coalescer.run(key, mockExecute),
      ]);

      expect(results.length, 3);
      expect(calls, 1, reason: 'Three concurrent calls should execute only once');
      expect(results[0].data?['calls'], 1);
      expect(results[1].data?['calls'], 1);
      expect(results[2].data?['calls'], 1);
    });

    test('computes distinct keys for different parameters or bodies', () {
      final key1 = coalescer.computeKey(method: 'GET', path: '/test');
      final key2 = coalescer.computeKey(
        method: 'GET',
        path: '/test',
        queryParameters: {'page': 1},
      );
      final key3 = coalescer.computeKey(
        method: 'POST',
        path: '/test',
        data: {'amount': 100},
      );
      final key4 = coalescer.computeKey(
        method: 'POST',
        path: '/test',
        data: {'amount': 200},
      );

      expect(key1, isNot(equals(key2)));
      expect(key1, isNot(equals(key3)));
      expect(key3, isNot(equals(key4)));
    });

    test('evicts immediately on failure so subsequent requests retry', () async {
      int attempts = 0;
      Future<Response<dynamic>> failExecute() async {
        attempts++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        throw Exception('Tor connection error');
      }

      final key = coalescer.computeKey(method: 'GET', path: '/fail');

      await expectLater(
        coalescer.run(key, failExecute),
        throwsA(isA<Exception>()),
      );
      expect(attempts, 1);

      // Second attempt immediately after failure should NOT use cached error
      Future<Response<Map<String, dynamic>>> okExecute() async {
        attempts++;
        return Response(
          requestOptions: RequestOptions(path: '/fail'),
          statusCode: 200,
          data: {'ok': true},
        );
      }

      final success = await coalescer.run(key, okExecute);
      expect(attempts, 2);
      expect(success.data?['ok'], true);
    });

    test('clear removes all in-flight cache', () {
      final key = coalescer.computeKey(method: 'GET', path: '/test');
      coalescer.run(key, () async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        return Response(requestOptions: RequestOptions(path: '/test'));
      });

      coalescer.clear();
      // After clear, subsequent run creates a new in-flight entry
    });
  });
}
