import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/app_config.dart';
import 'core/eportal_client.dart';
import 'core/network_checker.dart';
import 'platform/desktop_service.dart';
import 'platform/nlm_service.dart';
import 'platform/wifi_probe.dart';
import 'services/auto_connect.dart';
import 'services/credential_store.dart';
import 'services/log_store.dart';
import 'services/settings_store.dart';
import 'ui/account_screen.dart';
import 'ui/app_theme.dart';
import 'ui/home_screen.dart';
import 'ui/settings_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final desktop = DesktopService.instance;
  if (desktop.isDesktop) await desktop.ensureWindow();

  final prefs = await SharedPreferences.getInstance();
  runApp(EcjtuAuthApp(desktop: desktop, prefs: prefs));
}

class EcjtuAuthApp extends StatefulWidget {
  const EcjtuAuthApp({super.key, required this.desktop, required this.prefs});

  final DesktopService desktop;
  final SharedPreferences prefs;

  @override
  State<EcjtuAuthApp> createState() => _EcjtuAuthAppState();
}

class _EcjtuAuthAppState extends State<EcjtuAuthApp> {
  late final AutoConnectService service;
  late final NlmService nlmService;

  /// 全应用共享一份凭据存储：账号页保存后，认证流程立刻能读到同一份缓存，
  /// 而不是两个实例各自跨平台通道读三次。
  final CredentialStore _credentials = CredentialStore();

  @override
  void initState() {
    super.initState();
    nlmService = NlmService();
    nlmService.startListening();

    final eportal = EportalClient(config: const AppConfig());
    final probe = WifiProbe(nlmService: nlmService);
    final logStore = LogStore();
    service = AutoConnectService(
      eportal: eportal,
      checker: NetworkChecker(eportal: eportal),
      credentials: _credentials,
      settings: SettingsStore(widget.prefs),
      nlmService: nlmService,
      currentSsid: probe.currentSsid,
      logStore: logStore,
    );
    logStore.init().then((_) {
      service.loadSettings().then((_) {
        service.log('应用启动（日志文件: ${logStore.filePath ?? '不可用'}）');
        _autoConnectOnStartup();
        if (service.settings.autoRetry) {
          service.startAutoRetry();
        }
      });
    });
    widget.desktop.initTray(onConnect: () => service.connectNow(source: 'tray'));
  }

  Future<void> _autoConnectOnStartup() async {
    // 检测 WiFi 名称，匹配校园网则直接登录
    final cleanSsid = await service.probeSsid() ?? '';
    if (cleanSsid.contains(service.settings.ssidCampus) ||
        cleanSsid.contains(service.settings.ssidFree)) {
      service.log('检测到校园 WiFi: $cleanSsid，尝试连接');
      service.connectNow(source: 'startup');
    } else if (cleanSsid.isEmpty) {
      // 无 SSID → 可能是有线连接，尝试 portal 检测
      service.log('未检测到校园 WiFi，尝试连接');
      service.connectNow(source: 'startup');
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'EcjtuAuth',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      themeMode: ThemeMode.system,
      home: HomeShell(service: service, credentialStore: _credentials),
    );
  }

  @override
  void dispose() {
    nlmService.dispose();
    service.dispose();
    super.dispose();
  }
}

/// 底部导航壳：主页 / 账号 / 设置。
class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.service,
    required this.credentialStore,
  });

  final AutoConnectService service;
  final CredentialStore credentialStore;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    final pages = [
      HomeScreen(service: widget.service),
      AccountScreen(
        credentialStore: widget.credentialStore,
        onSaved: () => widget.service.connectNow(source: 'account-saved'),
      ),
      SettingsScreen(service: widget.service),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'EcjtuAuth',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          IconButton(
            tooltip: '手动检测',
            icon: const Icon(Icons.wifi_find_rounded),
            onPressed: widget.service.busy
                ? null
                : () => widget.service.refreshState(),
          ),
        ],
      ),
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        height: 66,
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.wifi_rounded),
            selectedIcon: Icon(Icons.wifi_rounded),
            label: '连接',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline_rounded),
            selectedIcon: Icon(Icons.person_rounded),
            label: '账号',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings_rounded),
            label: '设置',
          ),
        ],
        onDestinationSelected: (i) => setState(() => _index = i),
      ),
    );
  }
}
