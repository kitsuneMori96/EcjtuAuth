import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/app_config.dart';
import '../core/eportal_client.dart';
import '../core/network_checker.dart';
import '../core/portal_failure.dart';
import '../core/portal_length_repository.dart';
import '../models/net_state.dart';
import '../platform/nlm_service.dart';
import 'credential_store.dart';
import 'log_store.dart';
import 'retry_policy.dart';
import 'settings_store.dart';

/// 连接编排器：状态检测 → 认证 → 复验，支持指数退避自动重试。
///
/// 所有连接入口共享同一个 in-flight Future（single-flight），
/// 并发触发不会产生重复登录，也不会再把「正在连接」误当成「已在线」。
class AutoConnectService extends ChangeNotifier {
  AutoConnectService({
    required EportalClient eportal,
    required NetworkChecker checker,
    required CredentialStore credentials,
    required SettingsStore settings,
    NlmService? nlmService,
    Future<String?> Function()? currentSsid,
    Future<(int, String)?> Function()? fetchLength,
    LogStore? logStore,
  }) : _eportal = eportal,
       _checker = checker,
       _credentials = credentials,
       settingsStore = settings,
       _nlmService = nlmService,
       _currentSsid = currentSsid,
       _fetchLength = fetchLength ?? PortalLengthRepository.fetch,
       _logStore = logStore {
    _nlmSubscription = _nlmService?.onNetworkChanged.listen(_onNetworkEvent);
  }

  final EportalClient _eportal;
  final NetworkChecker _checker;
  final CredentialStore _credentials;
  final SettingsStore settingsStore;
  final NlmService? _nlmService;
  final Future<String?> Function()? _currentSsid;
  final Future<(int, String)?> Function() _fetchLength;
  final LogStore? _logStore;
  StreamSubscription<NlmNetworkEvent>? _nlmSubscription;

  NetState state = NetState.checking;

  /// 最近一次检测的补充说明（失败原因、未校准提示等）。
  String? statusDetail;

  final List<String> logLines = [];

  Timer? _retryTimer;
  Timer? _networkCheckTimer;
  bool _networkCheckPending = false;
  int _networkGeneration = 0;
  int _networkRevision = 0;
  int _attempt = 0;
  int _authFailStreak = 0;
  int _transportRetries = 0;
  bool _refreshing = false;
  bool _disposed = false;
  bool _initialized = false;
  String? _deferredCheckSource;
  bool _deferredNetworkChanged = false;
  String? _pendingCheckSource;
  DateTime? _lastWakeAt;

  Future<ConnectOutcome>? _inFlight;
  Future<int?>? _baselineFetch;

  String? _lastIp;
  int? _lastIpGeneration;
  String? _lastSsid;
  NetworkType? _lastNetworkType;
  int? _onlineGeneration;

  static const _overallTimeout = Duration(seconds: 20);

  EportalClient get eportal => _eportal;

  AppSettings get settings => _settingsLoaded;

  AppSettings _settingsLoaded = const AppSettings();

  bool get busy => _inFlight != null || _refreshing;

  @visibleForTesting
  int get authFailStreak => _authFailStreak;

  /// 每次原生网络事件递增；界面据此重新获取实际网络快照（含空 SSID / 有线）。
  int get networkRevision => _networkRevision;

  Future<void> loadSettings() async {
    _settingsLoaded = await settingsStore.load();
    _applyConfig();
    _checker.offlinePageLength = _settingsLoaded.offlinePageLength;
    _seedLogsFromDisk();
    _notify();
    _initialized = true;
    final deferred = _deferredCheckSource;
    final deferredNetworkChanged = _deferredNetworkChanged;
    _deferredCheckSource = null;
    _deferredNetworkChanged = false;
    if (deferred != null && !_disposed) {
      if (_inFlight != null) {
        _networkCheckPending = true;
        _pendingCheckSource = deferred;
      } else {
        _scheduleNetworkCheck(
          deferred,
          const Duration(milliseconds: 700),
          networkChange: deferredNetworkChanged,
          queueIfBusy: deferredNetworkChanged,
        );
      }
    }
  }

  /// 把上次运行留下的日志接回内存列表（[logLines] 是倒序）。
  void _seedLogsFromDisk() {
    final store = _logStore;
    if (store == null || logLines.isNotEmpty) return;
    logLines.addAll(store.recentLines(200).reversed);
  }

  /// 导出落盘日志（含轮转文件），供「复制日志」使用。
  Future<String> exportLogs() async {
    final store = _logStore;
    if (store == null) return logLines.reversed.join('\n');
    final text = await store.exportText();
    if (text.isNotEmpty) return text;
    return logLines.reversed.join('\n');
  }

  /// 从仓库获取最新的离线页面长度（Gitee 优先，GitHub 兜底）并持久化。
  Future<void> fetchLengthFromRepo() async {
    final length = await _ensureBaseline(force: true);
    if (length == null) {
      log('从仓库获取长度失败: Gitee/GitHub 均不可用');
    }
  }

  Future<void> saveSettings(AppSettings s) async {
    final previous = _settingsLoaded;
    _settingsLoaded = s;
    _applyConfig();
    _checker.offlinePageLength = s.offlinePageLength;
    await settingsStore.save(s);
    if (s.autoRetry != previous.autoRetry) {
      if (s.autoRetry) {
        startAutoRetry();
      } else {
        cancelAutoRetry();
      }
    }
    _notify();
  }

  /// 当前 SSID；不可用时返回 null（UI 用）。
  Future<String?> probeSsid() async {
    final ssid = await _readSsid();
    return ssid.isEmpty ? null : ssid;
  }

  /// 当前网络快照（类型 + SSID 可见性）。
  ///
  /// 返回 null 表示平台通道不可用（老原生实现），调用方需回退旧判定。
  Future<CurrentNetwork?> probeNetwork() async {
    final nlm = _nlmService;
    if (nlm == null) return null;
    try {
      return await nlm.currentNetwork();
    } catch (_) {
      return null;
    }
  }

  /// 最近一次网络事件里的 SSID，供 UI 在换网后即时更新。
  String? get lastSsid => _lastSsid;

  void log(String message) {
    if (_disposed) return;
    final ts = DateTime.now().toIso8601String().substring(11, 19);
    final line = '[$ts] $message';
    logLines.insert(0, line);
    if (logLines.length > 200) logLines.removeLast();
    _logStore?.write(line);
    _notify();
  }

  // ─── 统一登录逻辑 ───────────────────────────────────

  bool _wifiLike(NetworkType? type) =>
      type == null || type == NetworkType.wifi || type == NetworkType.unknown;

  bool _isStale(int generation) => generation != _networkGeneration;

  ConnectOutcome _discardStale(int generation) {
    log('检查期间网络已变化，跳过旧网络登录');
    return ConnectOutcome.portalUnreachable;
  }

  String? _ipForGeneration(int generation) =>
      _lastIpGeneration == generation ? _lastIp : null;

  void _setLastIp(String ip, int generation) {
    if (_isStale(generation)) return;
    _lastIp = ip;
    _lastIpGeneration = generation;
  }

  void _applySnapshot(CurrentNetwork? network, String ssid, int generation) {
    if (_isStale(generation)) return;
    var changed = false;
    if (network != null && network.type != _lastNetworkType) {
      _lastNetworkType = network.type;
      changed = true;
    }
    if (_lastSsid != ssid) {
      _lastSsid = ssid;
      changed = true;
    }
    if (changed) _networkRevision++;
  }

  bool get _failureProtected =>
      _authFailStreak >= _policy.maxAuthFailures ||
      _transportRetries >= _policy.maxTransportRetries;

  void _recordSuccess() {
    _attempt = 0;
    _authFailStreak = 0;
    _transportRetries = 0;
  }

  bool _effectiveOnCampus(String ssid) {
    // 有线 / none / 蜂窝没有可信的 WiFi SSID；热点仍连着时不能拿热点 SSID
    // 覆盖实际出口链路（例如插上网线后出口已是有线）。
    if (!_wifiLike(_lastNetworkType)) return true;
    return _isCampusSsid(ssid);
  }

  Future<ConnectOutcome> _doLogin(
    Stopwatch totalSw, {
    bool force = false,
    required int networkGeneration,
    CurrentNetwork? knownNetwork,
    String? knownSsid,
  }) async {
    final network = knownSsid != null ? knownNetwork : await probeNetwork();
    if (_isStale(networkGeneration)) return _discardStale(networkGeneration);
    final ssid = knownSsid ?? await _readSsid();
    if (_isStale(networkGeneration)) return _discardStale(networkGeneration);
    _applySnapshot(network, ssid, networkGeneration);

    final account = await _credentials.read();
    if (_isStale(networkGeneration)) return _discardStale(networkGeneration);
    if (account == null || !account.isValid) {
      // 账号缺失不是认证失败：重试再多次也没用，只会刷出误导性的「请检查账号信息」。
      final onCampus = _effectiveOnCampus(ssid);
      log('未配置账号，无法认证');
      _updateStatus(
        onCampus ? NetState.campusBlocked : NetState.noCampusWifi,
        detail: '未配置账号，请到「账号」页填写',
      );
      return ConnectOutcome.noAccount;
    }

    // 只有明确是蜂窝才跳过认证。
    // none 不可信：连上校园 WiFi 但未认证时，系统报告的连通性本来就是 None，
    // 拿它当「没网」跳过会死循环（不认证 → 没外网 → 报 none → 不认证）。
    // unknown 是老原生包/通道异常，ethernet 是有线校园网，同样走原流程。
    if (!force && network != null && network.type == NetworkType.cellular) {
      log('网络类型 ${network.type.name}，不发起认证');
      _updateStatus(NetState.noCampusWifi, detail: '当前为移动数据，未连接校园网');
      return ConnectOutcome.notOnCampus;
    }

    final wifiLike = _wifiLike(_lastNetworkType);
    final onCampus = _effectiveOnCampus(ssid);
    _checker.offlinePageLength = _settingsLoaded.offlinePageLength;

    // 1. 获取 portal 页面（提取 IP + 判断状态）
    final portalSw = Stopwatch()..start();
    String? portalBody;
    PortalException? fetchError;
    try {
      portalBody = await _eportal.fetchPortalPage();
      if (_isStale(networkGeneration)) {
        return _discardStale(networkGeneration);
      }
      final ip = _eportal.extractIp(portalBody);
      if (ip != null && ip.isNotEmpty) {
        _setLastIp(ip, networkGeneration);
      }
      log(
        '${portalSw.elapsedMilliseconds}ms | portal 获取成功 '
        '(${portalBody.length} chars, ip=${_ipForGeneration(networkGeneration) ?? '未知'})',
      );
    } on PortalException catch (e) {
      if (_isStale(networkGeneration)) {
        return _discardStale(networkGeneration);
      }
      fetchError = e;
      log(
        '${portalSw.elapsedMilliseconds}ms | portal 不可达: '
        '${e.failure.label} (${e.message})',
      );
    } catch (e) {
      if (_isStale(networkGeneration)) {
        return _discardStale(networkGeneration);
      }
      fetchError = PortalException(PortalFailure.unknown, '$e');
      log('${portalSw.elapsedMilliseconds}ms | portal 异常: $e');
    }

    if (fetchError != null) {
      final cachedIp = _ipForGeneration(networkGeneration);
      _updateStatus(
        onCampus ? NetState.campusBlocked : NetState.noCampusWifi,
        detail: '${fetchError.failure.label}｜${fetchError.failure.hint}',
      );
      if (!onCampus) return ConnectOutcome.notOnCampus;
      if (cachedIp == null) {
        log('没有可用的校园网 IP，无法尝试登录');
        return ConnectOutcome.portalUnreachable;
      }
      log('portal 不可达，使用上次 IP $cachedIp 尝试登录');
    } else {
      final body = portalBody!;
      final baseline = await _ensureBaseline();
      if (_isStale(networkGeneration)) {
        return _discardStale(networkGeneration);
      }
      if (baseline != null && body.length != baseline) {
        _recordSuccess();
        _updateStatus(NetState.online);
        log('已在线（页面长度 ${body.length} ≠ 基准 $baseline），跳过登录');
        return ConnectOutcome.alreadyOnline;
      }
      if (baseline == null) {
        log('未校准离线页面长度，登录后可能无法验证结果');
      }
    }

    // 网络已切换时，当前 portal 响应属于旧链路，不提交凭据。
    if (_isStale(networkGeneration)) {
      return _discardStale(networkGeneration);
    }

    // 2. 登录
    final ip = _ipForGeneration(networkGeneration);
    if (ip == null) {
      log('无法解析本机 IP');
      return ConnectOutcome.authFailed;
    }

    final loginSw = Stopwatch()..start();
    final freeAccess = wifiLike && _isFreeSsid(ssid);
    try {
      final (_, detail) = await _eportal.postLogin(
        ip: ip,
        username: account.username,
        password: account.password,
        operator: account.operator,
        freeAccess: freeAccess,
      );
      if (_isStale(networkGeneration)) {
        return _discardStale(networkGeneration);
      }
      log('${loginSw.elapsedMilliseconds}ms | POST 登录 → $detail');
    } on PortalException catch (e) {
      if (_isStale(networkGeneration)) {
        return _discardStale(networkGeneration);
      }
      log(
        '${loginSw.elapsedMilliseconds}ms | POST 登录失败: '
        '${e.failure.label} (${e.message})',
      );
      _updateStatus(
        onCampus ? NetState.campusBlocked : NetState.noCampusWifi,
        detail: '${e.failure.label}｜${e.failure.hint}',
      );
      return ConnectOutcome.portalUnreachable;
    }

    // 3. 等待服务器生效后复验
    await Future.delayed(const Duration(milliseconds: 300));
    if (_isStale(networkGeneration)) {
      return _discardStale(networkGeneration);
    }
    return _verify(totalSw, networkGeneration: networkGeneration);
  }

  Future<ConnectOutcome> _verify(
    Stopwatch totalSw, {
    required int networkGeneration,
  }) async {
    // 认证后网络通常可用，再尝试补一次基准
    await _ensureBaseline();
    if (_isStale(networkGeneration)) {
      return _discardStale(networkGeneration);
    }
    _checker.offlinePageLength = _settingsLoaded.offlinePageLength;

    final probeSw = Stopwatch()..start();
    var result = await _safeCheck();
    if (_isStale(networkGeneration)) {
      return _discardStale(networkGeneration);
    }
    log('${probeSw.elapsedMilliseconds}ms | 验证 → ${_describe(result)}');
    _applyCheck(result);

    if (result.state == NetState.online) {
      _recordSuccess();
      log('认证成功 (总耗时 ${totalSw.elapsedMilliseconds}ms)');
      return ConnectOutcome.success;
    }

    await Future.delayed(const Duration(milliseconds: 500));
    if (_isStale(networkGeneration)) {
      return _discardStale(networkGeneration);
    }
    probeSw.reset();
    probeSw.start();
    result = await _safeCheck();
    if (_isStale(networkGeneration)) {
      return _discardStale(networkGeneration);
    }
    log('${probeSw.elapsedMilliseconds}ms | 二次验证 → ${_describe(result)}');
    _applyCheck(result);

    if (result.state == NetState.online) {
      _recordSuccess();
      log('认证成功·延迟生效 (总耗时 ${totalSw.elapsedMilliseconds}ms)');
      return ConnectOutcome.success;
    }

    log('认证后仍无外网 (总耗时 ${totalSw.elapsedMilliseconds}ms)');
    if (result.failure != null) return ConnectOutcome.portalUnreachable;
    if (result.needsCalibration) return ConnectOutcome.unverified;
    return ConnectOutcome.authFailed;
  }

  // ─── 入口方法（single-flight）────────────────────────

  /// 快速连接：直接登录 → 验证。
  Future<ConnectOutcome> connectNow({String source = 'manual'}) =>
      _single(source, () => _connect(source));

  /// 对当前网络重新检查；不复用上一网络的在线状态。
  Future<ConnectOutcome> checkAndConnect({String source = 'auto'}) =>
      _single(source, () async {
        final generation = _networkGeneration;
        final network = await probeNetwork();
        if (_isStale(generation)) return _discardStale(generation);
        final ssid = network != null
            ? network.ssid.trim().replaceAll('"', '')
            : await _readSsid();
        if (_isStale(generation)) return _discardStale(generation);
        _applySnapshot(network, ssid, generation);
        final cellular = network?.type == NetworkType.cellular;
        final filteredBySsid =
            _wifiLike(network?.type) && ssid.isNotEmpty && !_isCampusSsid(ssid);
        if (cellular || filteredBySsid) {
          _updateStatus(
            NetState.noCampusWifi,
            detail: cellular ? '当前为移动数据，未连接校园网' : '当前网络不是校园网',
          );
          log(
            '网络复查：${cellular ? '当前为蜂窝网络' : '未检测到校园网'}，'
            '跳过凭据提交（来源: $source）',
          );
          return ConnectOutcome.notOnCampus;
        }
        return _connect(
          source,
          networkGeneration: generation,
          knownNetwork: network,
          knownSsid: ssid,
        );
      });

  /// 完整「检测→认证→复验」流程；已在线时直接返回。
  /// 在线短路必须绑定同一网络代次，换网后旧的 online 不算数。
  Future<ConnectOutcome> connectOnce({String source = 'auto'}) {
    if (_inFlight == null &&
        state == NetState.online &&
        _onlineGeneration == _networkGeneration) {
      return Future.value(ConnectOutcome.alreadyOnline);
    }
    return _single(source, () => _connect(source));
  }

  Future<ConnectOutcome> _single(
    String source,
    Future<ConnectOutcome> Function() body,
  ) {
    final existing = _inFlight;
    if (existing != null) {
      log('已有检查进行中，合并来源: $source');
      return existing;
    }

    final future = _run(body);
    _inFlight = future;
    _notify();
    return future;
  }

  Future<ConnectOutcome> _run(Future<ConnectOutcome> Function() body) async {
    try {
      return await body();
    } finally {
      _inFlight = null;
      _notify();
      if (_networkCheckPending && !_disposed) {
        _networkCheckPending = false;
        final source = _pendingCheckSource ?? 'network-followup';
        _pendingCheckSource = null;
        _scheduleNetworkCheck(
          source,
          const Duration(milliseconds: 300),
          networkChange: true,
          queueIfBusy: true,
        );
      }
    }
  }

  Future<ConnectOutcome> _connect(
    String source, {
    int? networkGeneration,
    CurrentNetwork? knownNetwork,
    String? knownSsid,
  }) async {
    final generation = networkGeneration ?? _networkGeneration;
    log('开始检查（来源: $source）');
    if (state != NetState.online) {
      _updateStatus(NetState.checking, detail: '正在连接…');
    }
    final totalSw = Stopwatch()..start();
    try {
      // 手动「一键认证」强制覆盖网络类型判定（VPN 等场景下蜂窝也能访问 portal）。
      // 唤醒后系统网卡枚举滞后，常把真实 WiFi 误报为 none，认证必须照发。
      return await _doLogin(
        totalSw,
        networkGeneration: generation,
        force: source == 'manual' || source == 'wake',
        knownNetwork: knownNetwork,
        knownSsid: knownSsid,
      ).timeout(_overallTimeout);
    } on TimeoutException {
      if (_isStale(generation)) return _discardStale(generation);
      log('连接超时（${_overallTimeout.inSeconds}s），请重试');
      _updateStatus(
        NetState.unknown,
        detail: '连接超时（${_overallTimeout.inSeconds}s）',
      );
      return ConnectOutcome.portalUnreachable;
    } catch (e) {
      if (_isStale(generation)) return _discardStale(generation);
      log('连接异常: $e');
      _updateStatus(NetState.unknown, detail: '连接异常: $e');
      return ConnectOutcome.failed;
    }
  }

  // ─── 自动重试 ───────────────────────────────────────

  /// 启动指数退避重试循环：10s → 20s → 40s … 封顶 maxRetryDelay。
  ///
  /// 连续认证失败达到上限后自动停止，避免密码错误时无限登录。
  void startAutoRetry() {
    cancelAutoRetry();
    if (!_settingsLoaded.autoRetry) return;
    unawaited(_retryTick());
  }

  Future<void> _retryTick() async {
    if (_disposed) return;
    _retryTimer = null;
    final generation = _networkGeneration;
    final outcome = await checkAndConnect(source: 'retry');
    if (_disposed || _isStale(generation)) return;
    await _handleAutoOutcome(outcome, generation);
  }

  /// 统一处理自动检查的失败保护与退避续约。
  /// [generation] 对应的网络已经变化时直接丢弃结果，交由换网后的补查处理。
  Future<void> _handleAutoOutcome(
    ConnectOutcome outcome,
    int generation,
  ) async {
    if (_disposed || _isStale(generation)) return;
    if (outcome.isGood) {
      _recordSuccess();
      return;
    }

    if (outcome == ConnectOutcome.noAccount) {
      log('已停止自动重试：本地没有账号');
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }

    if (outcome == ConnectOutcome.notOnCampus) {
      // 非校园链路没有可重试的目标，等下一轮网络变化事件再检查。
      _authFailStreak = 0;
      final network = await probeNetwork();
      if (_disposed || _isStale(generation)) return;
      if (network != null && network.type == NetworkType.cellular) {
        log('网络类型 ${network.type.name}，暂停自动重试，等待网络切换');
      }
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }

    if (outcome == ConnectOutcome.authFailed) {
      _authFailStreak += 1;
      if (_policy.authFailuresExceeded(_authFailStreak)) {
        log(
          '连续认证失败 $_authFailStreak 次，已停止自动重试；'
          '请检查学号、密码与运营商',
        );
        _updateStatus(NetState.campusBlocked, detail: '认证失败，请检查账号信息');
        _retryTimer?.cancel();
        _retryTimer = null;
        return;
      }
    } else if (outcome == ConnectOutcome.unverified) {
      log('缺少离线页面长度基准，已停止自动重试；请在设置中获取最新长度');
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    } else if (outcome == ConnectOutcome.portalUnreachable) {
      _authFailStreak = 0;
      // 蜂窝时重试毫无意义，等 NLM 事件把网络切回来再试，避免锁屏 doze 期间空转。
      // none 不在此列：门前未认证的校园 WiFi 系统本来就报 none。
      final network = await probeNetwork();
      if (_disposed || _isStale(generation)) return;
      if (network != null && network.type == NetworkType.cellular) {
        log('网络类型 ${network.type.name}，暂停自动重试，等待网络切换');
        return;
      }
      if (outcome == ConnectOutcome.portalUnreachable) {
        _transportRetries += 1;
        if (_transportRetries >= _policy.maxTransportRetries) {
          log('认证服务器连续 $_transportRetries 次不可达，已停止自动重试');
          _updateStatus(
            NetState.unknown,
            detail:
                '认证服务器连续 $_transportRetries 次不可达，已暂停自动重试；'
                '请检查是否开启代理或 VPN',
          );
          _retryTimer?.cancel();
          _retryTimer = null;
          return;
        }
      }
    } else {
      _authFailStreak = 0;
    }

    // 自动重试关闭时仍完成事件触发的单次检查，但不安排后续重试。
    if (!_settingsLoaded.autoRetry || _disposed) return;
    final delay = _policy.delayFor(_attempt);
    _attempt += 1;
    log('${outcome.label}，${delay.inSeconds}s 后重试（第 $_attempt 次）');
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(_retryTick());
    });
  }

  RetryPolicy get _policy => RetryPolicy(
    baseDelaySec: _settingsLoaded.baseRetryDelaySec,
    maxDelaySec: _settingsLoaded.maxRetryDelaySec,
  );

  void cancelAutoRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _attempt = 0;
  }

  // ─── 状态查询 ───────────────────────────────────────

  Future<NetState> refreshState({String source = 'manual'}) async {
    if (_inFlight != null || _refreshing) return state;
    _refreshing = true;
    _notify();
    final generation = _networkGeneration;
    final sw = Stopwatch()..start();
    try {
      final network = await probeNetwork();
      if (_isStale(generation)) return state;
      final ssid = network != null
          ? network.ssid.trim().replaceAll('"', '')
          : await _readSsid();
      if (_isStale(generation)) return state;
      _applySnapshot(network, ssid, generation);
      _checker.offlinePageLength = _settingsLoaded.offlinePageLength;
      final result = await _safeCheck().timeout(_overallTimeout);
      if (_isStale(generation)) {
        log('状态检测期间网络已变化，丢弃旧结果');
        return state;
      }
      _applyCheck(result);
      if (result.state == NetState.online) _recordSuccess();
      log(
        '${sw.elapsedMilliseconds}ms | 刷新状态（来源 $source）→ ${_describe(result)}',
      );
      return state;
    } on TimeoutException {
      if (_isStale(generation)) return state;
      log('状态检测超时（${_overallTimeout.inSeconds}s）');
      _updateStatus(
        NetState.unknown,
        detail: '状态检测超时（${_overallTimeout.inSeconds}s）',
      );
      return state;
    } finally {
      _refreshing = false;
      _notify();
    }
  }

  Future<CheckResult> _safeCheck() async {
    try {
      return await _checker.check();
    } on PortalException catch (e) {
      return CheckResult(NetState.unknown, failure: e.failure);
    } catch (_) {
      return const CheckResult(
        NetState.unknown,
        failure: PortalFailure.unknown,
      );
    }
  }

  // ─── 基准长度 ───────────────────────────────────────

  Future<int?> _ensureBaseline({bool force = false}) {
    final cached = _settingsLoaded.offlinePageLength;
    if (!force && cached != null) return Future.value(cached);

    final inflight = _baselineFetch;
    if (inflight != null) return inflight;

    final future = _fetchBaselineAndPersist();
    _baselineFetch = future;
    return future.whenComplete(() {
      if (identical(_baselineFetch, future)) _baselineFetch = null;
    });
  }

  Future<int?> _fetchBaselineAndPersist() async {
    try {
      final result = await _fetchLength();
      if (result == null) return null;
      final (length, source) = result;
      _settingsLoaded = _settingsLoaded.copyWith(offlinePageLength: length);
      _checker.offlinePageLength = length;
      await settingsStore.save(_settingsLoaded);
      log('已获取离线页面长度: $length chars (via $source)');
      return length;
    } catch (e) {
      log('拉取离线页面长度失败: $e');
      return null;
    }
  }

  // ─── SSID 辅助 ──────────────────────────────────────

  Future<String> _readSsid() async {
    try {
      final raw = await _currentSsid?.call();
      return raw?.trim().replaceAll('"', '') ?? '';
    } catch (_) {
      // 保留上一次已知 SSID
      return _lastSsid ?? '';
    }
  }

  bool _isCampusSsid(String ssid) {
    if (ssid.isEmpty) return true; // 有线/未知时仍尝试 portal 检测
    final value = ssid.toLowerCase();
    final campus = _settingsLoaded.ssidCampus.toLowerCase();
    final free = _settingsLoaded.ssidFree.toLowerCase();
    return (campus.isNotEmpty && value.contains(campus)) ||
        (free.isNotEmpty && value.contains(free));
  }

  bool _isFreeSsid(String ssid) {
    final free = _settingsLoaded.ssidFree.toLowerCase();
    return free.isNotEmpty && ssid.toLowerCase().contains(free);
  }

  // ─── 状态更新 ───────────────────────────────────────

  void _applyConfig() {
    _eportal.config = AppConfig(portalHost: _settingsLoaded.portalHost);
  }

  void _applyCheck(CheckResult result) {
    final onCampus = _effectiveOnCampus(_lastSsid ?? '');
    NetState visible;
    String? detail;
    if (result.failure != null) {
      visible = onCampus ? NetState.campusBlocked : NetState.noCampusWifi;
      detail = '${result.failure!.label}｜${result.failure!.hint}';
    } else if (result.needsCalibration) {
      visible = NetState.unknown;
      detail = '未校准离线页面长度，请在设置中获取最新长度';
    } else {
      visible = result.state;
    }
    _updateStatus(visible, detail: detail);
  }

  String _describe(CheckResult result) {
    final parts = <String>[result.state.label];
    if (result.pageLength != null) parts.add('${result.pageLength} chars');
    if (result.failure != null) parts.add(result.failure!.label);
    if (result.needsCalibration) parts.add('未校准');
    return parts.join(' | ');
  }

  void _updateStatus(NetState next, {String? detail}) {
    statusDetail = detail;
    state = next;
    _onlineGeneration = next == NetState.online ? _networkGeneration : null;
    _notify();
  }

  // ─── 网络事件 ───────────────────────────────────────

  void requestNetworkCheck(String source, {bool networkChanged = false}) {
    if (_disposed) return;
    if (networkChanged) {
      _markNetworkChanged('网络变化');
    }
    if (!_initialized) {
      _deferredCheckSource = source;
      _deferredNetworkChanged = _deferredNetworkChanged || networkChanged;
      return;
    }
    if (networkChanged) {
      if (_inFlight != null) {
        _networkCheckTimer?.cancel();
        _networkCheckTimer = null;
        _networkCheckPending = true;
        _pendingCheckSource = source;
      } else {
        _scheduleNetworkCheck(
          source,
          const Duration(milliseconds: 700),
          networkChange: true,
          queueIfBusy: true,
        );
      }
      return;
    }
    // 前台聚焦 / 启动等非换网触发：
    // - 已有请求在途或已排期时直接合并；
    // - 自动重试正在退避时不打断其节奏，也不绕过失败保护上限。
    if (_inFlight != null) return;
    if (_failureProtected) {
      log('处于失败保护中，跳过 $source 触发的检查');
      return;
    }
    if (_retryTimer != null || _networkCheckTimer != null) return;
    _scheduleNetworkCheck(
      source,
      const Duration(milliseconds: 700),
      networkChange: false,
      queueIfBusy: false,
    );
  }

  void _scheduleNetworkCheck(
    String source,
    Duration delay, {
    required bool networkChange,
    required bool queueIfBusy,
  }) {
    _networkCheckTimer?.cancel();
    final generation = _networkGeneration;
    _networkCheckTimer = Timer(delay, () {
      _networkCheckTimer = null;
      if (_disposed || _isStale(generation)) return;
      if (_inFlight != null) {
        if (queueIfBusy) {
          _networkCheckPending = true;
          _pendingCheckSource = source;
        }
        return;
      }
      unawaited(
        _runScheduledCheck(source, generation, networkChange: networkChange),
      );
    });
  }

  Future<void> _runScheduledCheck(
    String source,
    int generation, {
    required bool networkChange,
  }) async {
    if (_disposed || _isStale(generation)) return;
    if (!networkChange && (_failureProtected || _retryTimer != null)) return;
    final outcome = await checkAndConnect(source: source);
    if (_disposed || _isStale(generation)) return;
    await _handleAutoOutcome(outcome, generation);
  }

  void _markNetworkChanged(String reason) {
    _networkGeneration++;
    _lastIp = null;
    _lastIpGeneration = null;
    _resetFailures(reason);
  }

  /// 换网后旧的失败累计属于上一个网络，必须清零。
  ///
  /// 否则在蜂窝上攒满 3 次，一切回校园网就会被直接判定「连续失败」而停止重试。
  void _resetFailures(String reason) {
    _attempt = 0;
    _transportRetries = 0;
    _retryTimer?.cancel();
    _retryTimer = null;
    if (_authFailStreak == 0) return;
    log('$reason，重置连续失败计数（此前 $_authFailStreak 次）');
    _authFailStreak = 0;
  }

  void _onNetworkEvent(NlmNetworkEvent event) {
    if (_disposed) return;
    log('NLM 事件: ${event.event} (type=${event.type.name}, ssid=${event.ssid})');
    _networkRevision++;
    if (event.ssid.isNotEmpty) {
      _lastSsid = event.ssid.trim().replaceAll('"', '');
    }

    if (event.isWake) {
      final now = DateTime.now();
      if (_lastWakeAt != null &&
          now.difference(_lastWakeAt!) < const Duration(seconds: 5)) {
        log('唤醒事件去抖，忽略');
        return;
      }
      _lastWakeAt = now;
      _updateStatus(NetState.checking, detail: '检测到休眠唤醒');
      log('检测到休眠唤醒，2 秒后重新认证...');
      Timer(const Duration(seconds: 2), () {
        if (_disposed) return;
        if (state != NetState.online) unawaited(reconnectAfterWake());
      });
      return;
    }
    if (event.isSuspend) return;
    if (!event.isConnected && !event.isDisconnected) return;

    if (event.type != NetworkType.unknown) {
      _lastNetworkType = event.type;
    }

    if (event.isConnected && event.type == NetworkType.cellular) {
      _markNetworkChanged('切换到蜂窝网络');
      _networkCheckTimer?.cancel();
      _networkCheckTimer = null;
      _networkCheckPending = false;
      _pendingCheckSource = null;
      log('默认网络切换为 ${event.type.name}，跳过认证');
      _updateStatus(NetState.noCampusWifi, detail: '当前为移动数据，未连接校园网');
      return;
    }

    // WLAN / 默认路由快照变化：统一重新探测 portal，不复用旧在线状态。
    _updateStatus(NetState.unknown, detail: '网络已变化，重新检查…');
    requestNetworkCheck('event', networkChanged: true);
  }

  /// 休眠唤醒后强制重新认证：最多重试 3 次，间隔 5 秒。
  Future<void> reconnectAfterWake() async {
    _updateStatus(NetState.checking, detail: '唤醒后重新认证');
    for (var i = 0; i < 3; i++) {
      final outcome = await connectNow(source: 'wake');
      if (outcome.isGood) {
        log('唤醒后认证成功');
        return;
      }
      if (i < 2) {
        log('唤醒后认证失败，5 秒后重试 (${i + 1}/3)...');
        await Future.delayed(const Duration(seconds: 5));
        if (_disposed) return;
      }
    }
    log('唤醒后认证最终失败，请手动重试');
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _retryTimer?.cancel();
    _networkCheckTimer?.cancel();
    _nlmSubscription?.cancel();
    // 退出前把排队中的日志落盘，否则最后几条（往往正是失败原因）会丢。
    final store = _logStore;
    if (store != null) unawaited(store.flush());
    super.dispose();
  }
}
