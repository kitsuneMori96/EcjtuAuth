# 手动脚本版（Windows / PowerShell）

可选的命令行版本：不依赖 Flutter 桌面端，纯 PowerShell 5.1 实现同一套 Dr.COM eportal 认证协议，
双击 bat 即可登录。适合想在 Windows 上快速登录、跑计划任务、或者排查协议问题的场景。

> 主程序（托盘常驻 + 自动重连）仍是仓库根的 Flutter 应用；本目录是**另一个可选的入口**，
> 两者共用同一个账号体系，互不依赖。脚本的配置独立存放，见下文「配置文件」。

## 文件

| 文件 | 作用 |
|---|---|
| `Login-ECJTU.ps1` | 登录主脚本（`-Setup` 配置账号、`-Force` 强制重认证、`-Suffix` 指定后缀等） |
| `Eportal.Common.ps1` | 协议与配置公共函数（被两个入口脚本点引入） |
| `Collect-Diagnostics.ps1` | 离线现场采集（门户页 / 请求响应 / 网络信息，密码自动打码） |
| `Install.ps1` | 安装到 `%LOCALAPPDATA%\EcjtuAuthScript` 并建桌面快捷方式 |
| `登录校园网.bat` | 双击认证（参数会透传给 ps1） |
| `设置账号.bat` | 配置学号 / 密码 / 运营商 |
| `收集诊断数据.bat` | 采集离线现场到桌面 `ECJTU诊断_<时间>` |
| `试探服务类型.bat` | 依次试探账号后缀，找到能通过的那个 |

## 安装

```powershell
# 不需要管理员：装到 %LOCALAPPDATA%\EcjtuAuthScript
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1

# 想装到 Program Files（需管理员 PowerShell）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -Dest "C:\Program Files\EcjtuAuthScript"

# 不要桌面快捷方式
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install.ps1 -NoShortcut
```

也可以不安装：整个目录随便放，直接双击里面的 bat 即可（bat 用 `%~dp0` 定位同目录脚本）。

## 使用

1. 连接 `ECJTU-Stu` 或 `EcjtuLib_Free`
2. 双击「设置账号」（首次必需），填写学号、密码、运营商
3. 双击「登录校园网」

脚本的步骤是「先认证、后检查」：读配置 → 立刻用本机地址发认证请求 → 看结果。
只有认证没通过时才去抓门户页做诊断，所以正常情况下一条 `POST`（加一次跳转页）就结束，
连上之后整条命令通常 1 秒内返回，不会在终端里刷一堆协议细节。

- 图书馆 `EcjtuLib_Free` 自动按免费网络处理（不加后缀）
- 失败时只给一行原因和一条下一步建议（例如「运行「试探服务类型.bat」」）
- 想看协议细节（门户页面长度、实际使用的 IP/MAC、服务类型、服务器消息）时加 `-Diagnose`

退出码：`0` 成功或已在线、`1` 认证失败、`2` 门户不可达 / 网络错误。

### 参数

| 参数 | 说明 |
|---|---|
| `-Suffix <值>` | 临时指定账号后缀：`telecom` / `xyw` / `dx` / `lt` / `none`（无后缀）。**bat 里不要写 `@`**，PowerShell 会把 `@xxx` 当 splat 报错，脚本会自动补 `@` |
| `-ProbeSuffixes` | 依次试 `@telecom → 无后缀 → @xyw → @dx → @lt`，每次间隔 3 秒，命中即停 |
| `-Operator campus\|cmcc\|telecom\|unicom` | 临时改运营商（进而决定默认后缀） |
| `-Diagnose` | 输出协议细节（页面长度、IP/MAC、服务类型、服务器消息），排障时用 |
| `-Force` | 保留兼容：现在每次都会先发认证请求，不再预先判断是否在线 |
| `-SkipInternetCheck` | 跳过外网连通性辅助判定（离线时 204 探测会被门户劫持） |
| `-PortalHost` / `-PortalPort` / `-OfflineLength` | 覆盖门户地址 / 登录端口 / 离线页基准长度 |

例：

```powershell
.\Login-ECJTU.ps1 -Suffix telecom
.\Login-ECJTU.ps1 -ProbeSuffixes -NoPause
.\Login-ECJTU.ps1 -Diagnose          # 想知道这次到底发了什么、服务器回了什么
```

## 关于账号后缀（容易踩坑）

门户页首的 `carrier` JSON 里列出的「服务类型」（如 `校园用户@xyw` / `校园电信@dx` / `校园联通@lt`）
**不一定等于 RADIUS 实际接受的账号后缀**。本机实测中，按门户列表选 `@dx` 会直接被 AC 拒
（`RetCode=Authentication fail`，响应 41ms），而实际能通过的是 `@telecom`——在线时门户页的
`uid='<学号>@telecom'` 就是证据。

因此脚本默认使用**内置后缀**（`campus` 无后缀 / `telecom` → `@telecom` / `unicom` → `@unicom` / `cmcc` → `@cmcc`），
不再按门户中文名模糊匹配；要按门户推导请加 `-UsePortal`。不确定时跑一次 `试探服务类型.bat`。

另外「`Authentication fail`」也可能来自另一种情况：**账号已在别的设备/浏览器在线**。
每次尝试前先确认门户首页标题是「登录页」（离线），否则会拿到重复登录类的错误码（如 `code[062]`）。

## 判定登录成功

先看认证响应本身：`Location` 里带 `RetCode` 就是失败；302 跳到 `Dr.COMWebLoginID_3`
成功页就是成功——这一步就能结束，不用再抓页面。

拿不到明确成功页时，才取一次门户首页复核：

- 标题含「注销」→ 在线
- 标题含「登录」→ 离线
- 标题为空 → 比较页面长度（离线基准默认 3661 字节）

外网 `generate_204` 只作最后兜底：离线时该请求会被门户劫持成 302，不能单独作为判断依据。

## 速度

本机地址用「到门户的路由出口地址」直接取（UDP `connect`，不发包），不抓页面、不调 `netsh`；
MAC 第一次算好后写进配置（`lastIp` / `lastMac`），之后直接复用。所以从第二次起，
脚本干的活就是「一条 POST + 一条跳转页」，实测整条命令（含 PowerShell 启动）约 0.7 秒。

有些 AC 会把「没有门户会话 Cookie 的第一次 POST」挂住不回，最坏要等满超时才返回。
脚本会在一次回退成功后把「这台机器直接认证不通过」记进配置（`noFastPost` + `noFastPostIp`），
之后直接走「取页面 → 带会话认证」，不再浪费那一次超时；换 IP 后会自动重新尝试快路径。

排障时加 `-Diagnose`，每一步都会带上累计毫秒数：

```
    [  216 ms] 本机地址 10.32.18.6，MAC 40-ec-99-ed-17-0f
    [  383 ms] 第一次认证：133 ms → HTTP 302
    [  421 ms] 取门户页 32 ms
    [  763 ms] 第二次认证：18 ms → HTTP 302
```

## 诊断

双击「收集诊断数据」会把门户页原文、登录请求（`upass` 已打码）、响应 302 与跳转页、
外网探测结果、网卡信息落到桌面 `ECJTU诊断_<时间>\`。看 `00_summary.txt` 里的
「服务器返回 / 解读 / 本机 MAC / 门户会话账号 / 使用后缀」几行。

## 配置文件与安全

- 配置：`%APPDATA%\EcjtuAuthScript\config.json`（可用环境变量 `ECJTU_CONFIG` 指向别处）
- 密码用 Windows DPAPI 加密（`ConvertFrom-SecureString`），**只有当前 Windows 用户能解密**；
  换机或换用户后旧配置无法解密，需重新运行「设置账号」
- 诊断包包含学号、IP、MAC 等个人信息，外发前自行删减
- 不要在脚本、日志、诊断包里写明文密码

## 注意

- 所有 `.ps1` 必须保存为 **UTF-8 带 BOM**，否则 Windows PowerShell 5.1 会把中文按 GBK 解析导致乱码或语法错误
- bat 里统一 `set "PSModulePath="`：从 PowerShell 7 的终端里启动 bat 时，子进程会继承 PS7 的模块路径，
  5.1 会因加载不到 `Microsoft.PowerShell.Security` 而让 `ConvertTo-SecureString` 直接报 CommandNotFound
- 脚本用 `HttpWebRequest` 且 `Proxy = $null`，会绕过系统代理 / Clash 类工具，避免门户请求被劫持
