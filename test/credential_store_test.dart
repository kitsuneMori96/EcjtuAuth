import 'dart:async';

import 'package:ecjtu_auth/models/campus_account.dart';
import 'package:ecjtu_auth/models/operator.dart';
import 'package:ecjtu_auth/services/credential_store.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// 统计平台通道调用的次数：认证重试读凭证不该每次都打通道。
class _CountingStorage extends TestFlutterSecureStoragePlatform {
  _CountingStorage([Map<String, String>? data]) : super(data ?? {});

  int reads = 0;
  int writes = 0;
  int deletes = 0;

  /// 非空时所有读取挂起到 [Completer.complete]，用于模拟慢速平台通道。
  Completer<void>? gate;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    reads++;
    final pending = gate;
    if (pending != null) await pending.future;
    return super.read(key: key, options: options);
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) {
    writes++;
    return super.write(key: key, value: value, options: options);
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) {
    deletes++;
    return super.delete(key: key, options: options);
  }
}

const _account = CampusAccount(
  username: '20230001',
  password: 'secret',
  operator: Operator.cmcc,
);

Map<String, String> _seed() => {
  'username': _account.username,
  'password': _account.password,
  'operator': _account.operator.suffix,
};

void main() {
  group('CredentialStore 缓存', () {
    late _CountingStorage storage;

    setUp(() {
      storage = _CountingStorage(_seed());
      FlutterSecureStoragePlatform.instance = storage;
    });

    test('C1: 首次读取三趟通道，之后命中缓存', () async {
      final store = CredentialStore();
      expect(storage.reads, 0);

      final first = await store.read();
      expect(first?.username, _account.username);
      expect(storage.reads, 3);

      final second = await store.read();
      expect(second?.password, _account.password);
      expect(storage.reads, 3, reason: '第二次读取应命中缓存');
    });

    test('C2: 并发读取只打一次通道', () async {
      final store = CredentialStore();
      final results = await Future.wait([
        store.read(),
        store.read(),
        store.read(),
      ]);

      expect(results, everyElement(isNotNull));
      expect(storage.reads, 3);
    });

    test('C3: 保存后缓存立即生效，不再回读', () async {
      final store = CredentialStore();
      await store.read();
      final readsAfterLoad = storage.reads;

      const updated = CampusAccount(
        username: '20230002',
        password: 'newpass',
        operator: Operator.telecom,
      );
      await store.save(updated);

      final cached = await store.read();
      expect(cached?.username, '20230002');
      expect(cached?.operator, Operator.telecom);
      expect(storage.reads, readsAfterLoad);
    });

    test('C4: 清除后返回 null 且平台数据被删', () async {
      final store = CredentialStore();
      await store.read();

      await store.clear();

      expect(await store.read(), isNull);
      expect(storage.data, isEmpty);
      expect(storage.deletes, 3);
    });

    test('C5: invalidate 后重新读取平台', () async {
      final store = CredentialStore();
      await store.read();
      expect(storage.reads, 3);

      store.invalidate();
      await store.read();

      expect(storage.reads, 6);
    });

    test('C6: 不完整数据按未保存处理并缓存结果', () async {
      storage = _CountingStorage({'username': '20230001'});
      FlutterSecureStoragePlatform.instance = storage;

      final store = CredentialStore();
      expect(await store.read(), isNull);
      expect(await store.read(), isNull);
      expect(storage.reads, 3);
    });

    test('C7: 读取途中保存，旧读取结果不覆盖新缓存', () async {
      final store = CredentialStore();
      storage.gate = Completer<void>();

      final pending = store.read();
      expect(storage.reads, 1, reason: '加载应停在平台通道上');

      const updated = CampusAccount(
        username: '20230002',
        password: 'newpass',
        operator: Operator.telecom,
      );
      await store.save(updated);

      storage.gate!.complete();
      storage.gate = null;

      final result = await pending;
      expect(result?.username, '20230002', reason: '在途加载不得返回旧值');
      expect((await store.read())?.username, '20230002');
      expect(storage.reads, 3, reason: '只有一次加载，之后都命中缓存');
    });

    test('C8: 读取途中 invalidate，重新读取平台', () async {
      final store = CredentialStore();
      storage.gate = Completer<void>();

      final pending = store.read();
      store.invalidate();
      storage.gate!.complete();
      storage.gate = null;

      final result = await pending;
      expect(result?.username, _account.username);
      expect(storage.reads, 6, reason: '过期加载丢弃后应重读三趟');
    });
  });
}
