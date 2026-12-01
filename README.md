<div align="center">

# EcjtuAuth

**ECJTU 校园网自动认证工具 · Windows + Android**

</div>

> [!WARNING]
> **Beta 预发布版本** — 项目仍在积极开发中，功能与稳定性尚在实机验证，可能存在未知问题。
> 欢迎试用并[提交 Issue](https://github.com/kitsuneMori96/EcjtuAuth/issues) 反馈。

## 在线检测原理

本工具通过对比 Dr.COM eportal 认证服务器返回的 portal 页面长度来判断在线状态：

| 状态 | portal 页面特征 |
|---|---|
| 离线（未认证） | 登录页，固定长度（如 3661 chars） |
| 在线（已认证） | 页面内容变化，长度不同（如 3440 chars） |

检测流程：
1. GET `http://172.16.2.100/` 获取 portal 页面
2. 对比响应长度与预存的离线页面长度
3. 长度不同 → 在线；长度相同 → 离线

离线页面长度会持久化保存，启动时无需重新校准；基准缺失时状态显示为「无法判断」而不是误报离线。

> 服务器对所有 HTTP 请求返回相同的登录页（captive portal 劫持），登录成功后页面内容会变化。
> 这个变化是判断在线状态的唯一可靠依据。

## 使用

### 首次使用

1. 连接校园网 WiFi（`ECJTU-Stu` 或 `EcjtuLib_Free`）
2. 在「账号」页填写学号、密码与运营商并保存
3. 进入「设置」页，点击「从仓库获取最新长度」获取离线页面长度
4. 回到「连接」页，软件会自动检测并认证

### 日常使用

- 启动时自动检测并认证
- Android 回到前台时自动检测
- Windows 托盘常驻，支持开机自启
- 失败后按指数退避间隔自动重试（连续 3 次认证失败后自动停止，避免反复试错锁号）

### 如果认证状态判断有误

进入「设置」页，点击「从仓库获取最新长度」更新离线页面长度。

> 服务器页面可能更新导致长度变化，此时需要重新获取。

### 反馈问题

主页日志区右上角可复制完整日志（含历史轮转文件），日志同时落盘到：

- Windows：`%APPDATA%\cn.kitsunemori\EcjtuAuth\logs\app.log`
- Android：应用私有目录 `logs/app.log`

### 可选：手动脚本版（Windows / PowerShell）

不想装桌面端、或者想跑计划任务时，可以用仓库里的纯 PowerShell 版本——协议与判定逻辑相同，
双击 bat 即登录，也可用于离线排查：

```powershell
cd scripts\windows-powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1   # 装到 %LOCALAPPDATA% 并建桌面快捷方式
```

详见 [scripts/windows-powershell/README.md](scripts/windows-powershell/README.md)。

> 该版本遇到 `RetCode=Authentication fail` 时，可先用「试探服务类型.bat」确认账号后缀
> （门户页展示的服务类型不一定等于 RADIUS 实际接受的账号后缀）。

## 功能

- 一键认证 ECJTU 校园网与图书馆免费网络
- 支持移动 / 电信 / 联通运营商后缀
- Windows 托盘常驻、最小化到托盘、开机自启
- Windows / Android 网络变化自动重连（换网、休眠唤醒）
- Android 回到前台自动连接
- 明暗主题自适应 Material 3 界面
- 在线状态实时检测（portal 页面长度对比）
- 运行日志落盘，主页可一键复制用于反馈

## 技术细节

### 认证协议

```
GET  http://172.16.2.100/          → 获取 portal 页面 + 提取本机 IP
POST http://172.16.2.100:801/eportal/?c=ACSetting&a=Login&...  → 登录
     响应 302 Moved Temporarily    → 请求成功（不代表登录成功）
GET  http://172.16.2.100/          → 对比页面长度判断是否登录成功
```

### 关键发现

- 登录 POST 无论账密正确与否都返回 302
- 离线页面固定 3661 chars，在线页面 3440 chars
- 页面长度变化是判断登录成功的唯一可靠依据

### 项目结构

```
lib/
├── core/
│   ├── app_config.dart             # 全局配置（服务器地址、超时等）
│   ├── eportal_client.dart         # Dr.COM eportal 协议客户端
│   ├── network_checker.dart        # 网络状态检测（页面长度对比）
│   ├── portal_failure.dart         # 门户请求失败分类
│   └── portal_length_repository.dart # 离线页面长度拉取（Gitee → GitHub）
├── models/
│   ├── campus_account.dart         # 校园网账号模型
│   ├── net_state.dart              # 网络状态枚举与连接结果
│   └── operator.dart               # 运营商枚举
├── platform/
│   ├── desktop_service.dart        # Windows 托盘、开机自启
│   ├── nlm_service.dart            # Windows 网络事件（NLM）+ 电源唤醒
│   └── wifi_probe.dart             # WiFi 名称获取
├── services/
│   ├── auto_connect.dart           # 连接编排器（核心流程）
│   ├── credential_store.dart       # 凭据存储（加密）
│   ├── retry_policy.dart           # 重试退避与认证失败上限
│   └── settings_store.dart         # 设置持久化
└── ui/
    ├── home_screen.dart            # 主页（状态卡片 + 日志）
    ├── account_screen.dart         # 账号设置
    ├── settings_screen.dart        # 系统设置 + 在线检测校准
    └── widgets/                    # 可复用组件

scripts/
├── windows-powershell/             # 可选的手动脚本版（PowerShell 5.1，双击 bat 登录）
├── generate-android-keystore.sh
├── publish-release.sh
└── release.sh
```

## 开发

```bash
flutter pub get
flutter analyze
flutter test              # 核心逻辑单元测试
flutter test --coverage   # 生成覆盖率（lcov）
flutter run               # 或 -d windows / -d android
```

PR 会触发 CI：`analyze --fatal-infos` + `test --coverage`，并预构建 Windows / Android release，原生编译错误在合并前就会暴露。

## 构建

打 tag 推送后由 GitHub Actions 自动构建：

```bash
git tag v1.3.0 && git push origin v1.3.0
# → Releases 页产出 EcjtuAuth-android.apk 与 EcjtuAuth-windows-x64.zip
```

Android 正式签名需要先生成 keystore 并配置仓库 Secrets：

```bash
./scripts/generate-android-keystore.sh
# 按脚本输出配置 ANDROID_KEYSTORE_BASE64 / ANDROID_KEYSTORE_PASSWORD
#                ANDROID_KEY_ALIAS / ANDROID_KEY_PASSWORD
```

未配置 Secrets 时本地与前几轮 PR 构建会回退 debug 签名；正式签名与 debug 签名不兼容，首次升级正式版需先卸载旧版。

## 许可

MIT License。
