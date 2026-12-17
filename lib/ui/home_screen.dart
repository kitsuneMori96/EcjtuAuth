import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../models/net_state.dart';
import '../platform/nlm_service.dart';
import '../services/auto_connect.dart';
import 'widgets/log_view.dart';
import 'widgets/status_card.dart';

/// 主页：状态卡片 + 操作按钮 + 运行日志。
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.service});

  final AutoConnectService service;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  CurrentNetwork? _network;
  String? _ssid;

  /// 上一次真正渲染过的字段快照，用来判断需不需要重建。
  NetState? _seenState;
  String? _seenSsid;
  bool? _seenBusy;
  String? _seenDetail;
  String? _seenLog;
  int _seenRevision = 0;

  /// 网络探测单飞：service 每次 notify 都可能触发探测，
  /// 不合并的话一次认证会同时打出好几条 netsh。
  bool _probing = false;
  bool _refreshPending = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _seenRevision = widget.service.networkRevision;
    widget.service.addListener(_onServiceChanged);
    _requestPermissionAndInit();
  }

  Future<void> _requestPermissionAndInit() async {
    if (Platform.isAndroid) {
      await Permission.location.request();
    }
    await _refreshNetwork();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshNetwork();
      if (Platform.isAndroid && widget.service.settings.autoConnectOnResume) {
        widget.service.checkAndConnect(source: 'resume');
      }
    }
  }

  /// 网络快照能区分「没有 WiFi」和「有 WiFi 但读不到名字」，SSID 单查做不到。
  Future<void> _refreshNetwork() async {
    if (!mounted) return;
    if (_probing) {
      _refreshPending = true;
      return;
    }
    _probing = true;
    try {
      do {
        _refreshPending = false;
        final net = await widget.service.probeNetwork();
        if (!mounted) return;
        if (net != null) {
          final same =
              _network?.type == net.type &&
              _network?.ssid == net.ssid &&
              _network?.ssidVisible == net.ssidVisible;
          if (!same) {
            setState(() {
              _network = net;
              if (net.hasSsid) _ssid = net.ssid;
            });
          }
          continue;
        }
        final ssid = await widget.service.probeSsid();
        if (!mounted) return;
        if (_network != null || _ssid != ssid) {
          setState(() {
            _network = null;
            _ssid = ssid;
          });
        }
      } while (_refreshPending && mounted);
    } finally {
      _probing = false;
      if (_refreshPending && mounted) {
        _refreshPending = false;
        unawaited(_refreshNetwork());
      }
    }
  }

  /// 在线却什么都读不到 → 有线连接（Windows 的 WLAN 查询给不出以太网）；
  /// 有 WiFi 但名字不可见 → 权限/ROM 限制，要和「未检测到 WiFi」分开说。
  String? get _displaySsid {
    final net = _network;
    if (net != null) {
      switch (net.type) {
        case NetworkType.wifi:
          return net.hasSsid ? net.ssid : '已连 WiFi，名称不可见';
        case NetworkType.ethernet:
          return '以太网';
        case NetworkType.cellular:
          return null;
        case NetworkType.none:
          return widget.service.state == NetState.online ? '以太网' : null;
        case NetworkType.unknown:
          break;
      }
    }
    if ((_ssid == null || _ssid!.isEmpty) &&
        widget.service.state == NetState.online) {
      return '以太网';
    }
    return _ssid;
  }

  void _onServiceChanged() {
    if (!mounted) return;
    final service = widget.service;
    // 网络事件本身带回 SSID；networkRevision 覆盖空 SSID / 有线等快照变化。
    final eventSsid = service.lastSsid;
    final revision = service.networkRevision;
    final revisionChanged = revision != _seenRevision;
    _seenRevision = revision;
    final firstLog = service.logLines.isEmpty ? null : service.logLines.first;

    // service 每写一行日志都会 notify；先比对界面上真正可见的字段，
    // 只有它们变了才重建，避免日志刷屏时整页反复重排。
    final changed =
        service.state != _seenState ||
        service.busy != _seenBusy ||
        service.statusDetail != _seenDetail ||
        eventSsid != _seenSsid ||
        firstLog != _seenLog;
    if (!changed) {
      if (revisionChanged) unawaited(_refreshNetwork());
      return;
    }

    _seenState = service.state;
    _seenBusy = service.busy;
    _seenDetail = service.statusDetail;
    _seenSsid = eventSsid;
    _seenLog = firstLog;

    final ssidChanged =
        eventSsid != null && eventSsid.isNotEmpty && eventSsid != _ssid;
    setState(() {
      if (ssidChanged) _ssid = eventSsid;
    });
    // 事件带 SSID 或网络代次变化时都重新拉取实际快照（含空 SSID / 有线）。
    if (ssidChanged || revisionChanged) unawaited(_refreshNetwork());
  }

  Future<void> _refreshAll() async {
    await widget.service.refreshState();
    await _refreshNetwork();
  }

  Future<void> _connect() async {
    final outcome = await widget.service.connectNow();
    if (!mounted) return;
    final hint = outcome.hint;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(hint == null ? outcome.label : '${outcome.label}\n$hint'),
        behavior: SnackBarBehavior.floating,
        backgroundColor: outcome.isGood
            ? Colors.green.shade700
            : Theme.of(context).colorScheme.error,
      ),
    );
    if (outcome == ConnectOutcome.notOnCampus) return;
    await _refreshAll();
  }

  Future<void> _copyLogs() async {
    final text = await widget.service.exportLogs();
    if (!mounted) return;
    if (text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('暂无日志'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('日志已复制到剪贴板'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.service.removeListener(_onServiceChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final service = widget.service;
    return RefreshIndicator(
      onRefresh: _refreshAll,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(20),
        children: [
          StatusCard(
            state: service.busy ? NetState.checking : service.state,
            ssid: _displaySsid,
            busy: service.busy,
            detail: service.statusDetail,
            onConnect: _connect,
            onRefresh: _refreshAll,
          ),
          const SizedBox(height: 16),
          Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
                  child: Row(
                    children: [
                      Icon(
                        Icons.terminal_rounded,
                        size: 17,
                        color: Theme.of(context).colorScheme.outline,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '运行日志',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.copy_all_outlined, size: 18),
                        tooltip: '复制日志',
                        visualDensity: VisualDensity.compact,
                        onPressed: _copyLogs,
                      ),
                    ],
                  ),
                ),
                LogView(lines: service.logLines.take(30).toList()),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
