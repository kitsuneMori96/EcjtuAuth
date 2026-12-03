import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/campus_account.dart';
import '../models/operator.dart';

/// 基于 flutter_secure_storage 的凭据存储。
///
/// Android 走 Keystore，Windows 走 DPAPI，都要跨平台通道。
/// 认证失败重试会反复读取凭证，每次三趟平台通道纯属浪费，
/// 所以进程内缓存一份；[save]/[clear]/[invalidate] 负责让缓存与存储一致。
class CredentialStore {
  CredentialStore([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const _kUsername = 'username';
  static const _kPassword = 'password';
  static const _kOperator = 'operator';

  CampusAccount? _cached;
  bool _loaded = false;
  Future<CampusAccount?>? _inFlight;

  /// 每次 [save]/[clear]/[invalidate] 递增。在途 [_load] 完成时若代次已变，
  /// 说明期间的写入才是权威值，读取结果直接丢弃，避免旧值覆盖新缓存。
  int _generation = 0;

  /// 读取已保存的账号；未保存或内容无效时返回 null。
  ///
  /// 并发调用只会打一次平台通道。
  Future<CampusAccount?> read() {
    if (_loaded) return Future.value(_cached);
    return _inFlight ??= _load();
  }

  Future<CampusAccount?> _load() async {
    try {
      while (true) {
        final generation = _generation;
        final username = await _storage.read(key: _kUsername);
        final password = await _storage.read(key: _kPassword);
        final operator = await _storage.read(key: _kOperator);
        if (generation != _generation) {
          // save/clear 已落地权威值；invalidate 则要求重读一遍。
          if (_loaded) return _cached;
          continue;
        }
        final valid = username != null &&
            password != null &&
            username.isNotEmpty &&
            password.isNotEmpty;
        final account = valid
            ? CampusAccount(
                username: username,
                password: password,
                operator: Operator.fromSuffix(operator ?? ''),
              )
            : null;
        _cached = account;
        _loaded = true;
        return account;
      }
    } finally {
      _inFlight = null;
    }
  }

  Future<void> save(CampusAccount account) async {
    await _storage.write(key: _kUsername, value: account.username);
    await _storage.write(key: _kPassword, value: account.password);
    await _storage.write(key: _kOperator, value: account.operator.suffix);
    _cached = account;
    _loaded = true;
    _generation++;
  }

  Future<void> clear() async {
    await _storage.delete(key: _kUsername);
    await _storage.delete(key: _kPassword);
    await _storage.delete(key: _kOperator);
    _cached = null;
    _loaded = true;
    _generation++;
  }

  /// 丢弃缓存，下次 [read] 重新从平台通道读取。
  void invalidate() {
    _cached = null;
    _loaded = false;
    _generation++;
  }
}
