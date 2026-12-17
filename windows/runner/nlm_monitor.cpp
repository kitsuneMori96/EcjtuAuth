#include <winsock2.h>
#include <ws2tcpip.h>

#include "nlm_monitor.h"

#include <iphlpapi.h>
#include <iptypes.h>
#include <netioapi.h>

#include <flutter/encodable_value.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <iostream>
#include <map>
#include <memory>
#include <sstream>
#include <string>
#include <vector>

namespace {

constexpr char kEventChannelName[] = "ecjtu_auth/network_events";
constexpr char kMethodChannelName[] = "ecjtu_auth/network_methods";
// 稳定时降低轮询频率（避免每 2 秒 spawn 一次 cmd.exe/netsh），
// 检测到变化后短时间内回到快速轮询，避免漏掉紧接的二次变化。
constexpr int kPollFastMs = 2000;
constexpr int kPollSlowMs = 8000;
constexpr int kFastPollsAfterChange = 5;
constexpr UINT kDispatchMessage = WM_APP + 42;
constexpr wchar_t kDispatchWindowClass[] =
    L"EcjtuAuth_NlmMonitorDispatchWindow";

std::string RunCommand(const std::wstring& cmd) {
  STARTUPINFOW si = {};
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESHOWWINDOW | STARTF_USESTDHANDLES;
  si.wShowWindow = SW_HIDE;

  HANDLE hRead = nullptr, hWrite = nullptr;
  SECURITY_ATTRIBUTES sa = {};
  sa.nLength = sizeof(sa);
  sa.bInheritHandle = TRUE;
  if (!CreatePipe(&hRead, &hWrite, &sa, 0)) return "";

  si.hStdOutput = hWrite;
  si.hStdError = hWrite;

  PROCESS_INFORMATION pi = {};
  BOOL ok = CreateProcessW(nullptr, const_cast<wchar_t*>(cmd.c_str()),
                           nullptr, nullptr, TRUE, CREATE_NO_WINDOW,
                           nullptr, nullptr, &si, &pi);
  CloseHandle(hWrite);
  if (!ok) {
    CloseHandle(hRead);
    return "";
  }

  WaitForSingleObject(pi.hProcess, 5000);
  CloseHandle(pi.hProcess);
  CloseHandle(pi.hThread);

  std::string output;
  char buf[4096];
  DWORD read_bytes = 0;
  while (ReadFile(hRead, buf, sizeof(buf), &read_bytes, nullptr) &&
         read_bytes > 0) {
    output.append(buf, read_bytes);
  }
  CloseHandle(hRead);
  return output;
}

std::string ParseSsid(const std::string& output) {
  for (size_t pos = 0; pos < output.size();) {
    size_t eol = output.find('\n', pos);
    if (eol == std::string::npos) eol = output.size();
    std::string line = output.substr(pos, eol - pos);
    pos = eol + 1;

    if (line.find("SSID") != std::string::npos &&
        line.find("BSSID") == std::string::npos) {
      size_t colon = line.find(':');
      if (colon != std::string::npos && colon + 1 < line.size()) {
        std::string ssid = line.substr(colon + 1);
        while (!ssid.empty() && ssid.back() == '\r') ssid.pop_back();
        size_t start = ssid.find_first_not_of(' ');
        if (start != std::string::npos) ssid = ssid.substr(start);
        return ssid;
      }
    }
  }
  return "";
}

bool ParseConnected(const std::string& output) {
  // netsh 输出随系统语言变化：英文 connected / 中文 已连接 / 繁体 已連線。
  // 注意中文的「已断开连接」「已中斷連線」不包含上述子串；
  // 但英文 disconnected 含 "connected"，必须先排除，否则断网会被当成联网。
  if (output.find("disconnected") != std::string::npos ||
      output.find("Disconnected") != std::string::npos ||
      output.find("not connected") != std::string::npos) {
    return false;
  }
  return output.find("connected") != std::string::npos ||
         output.find("Connected") != std::string::npos ||
         output.find("已连接") != std::string::npos ||
         output.find("已連線") != std::string::npos;
}

std::string HexBytes(const unsigned char* bytes, size_t length) {
  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(length * 2);
  for (size_t i = 0; i < length; ++i) {
    out.push_back(kHex[bytes[i] >> 4]);
    out.push_back(kHex[bytes[i] & 0x0f]);
  }
  return out;
}

std::string EncodeSockaddr(const SOCKADDR* address) {
  if (address == nullptr) return "";
  std::ostringstream out;
  out << address->sa_family << '/';
  if (address->sa_family == AF_INET) {
    const auto* in = reinterpret_cast<const SOCKADDR_IN*>(address);
    out << HexBytes(reinterpret_cast<const unsigned char*>(&in->sin_addr),
                    sizeof(in->sin_addr));
  } else if (address->sa_family == AF_INET6) {
    const auto* in6 = reinterpret_cast<const SOCKADDR_IN6*>(address);
    out << HexBytes(reinterpret_cast<const unsigned char*>(&in6->sin6_addr),
                    sizeof(in6->sin6_addr));
    out << '/' << in6->sin6_scope_id;
  } else {
    out << "other";
  }
  return out.str();
}

std::string EncodeSockaddrInet(const SOCKADDR_INET& address) {
  std::ostringstream out;
  out << address.si_family << '/';
  if (address.si_family == AF_INET) {
    out << HexBytes(
        reinterpret_cast<const unsigned char*>(&address.Ipv4.sin_addr),
        sizeof(address.Ipv4.sin_addr));
  } else if (address.si_family == AF_INET6) {
    out << HexBytes(
               reinterpret_cast<const unsigned char*>(&address.Ipv6.sin6_addr),
               sizeof(address.Ipv6.sin6_addr))
        << '/' << address.Ipv6.sin6_scope_id;
  } else {
    out << "other";
  }
  return out.str();
}

std::string NormalizeSsid(const std::string& ssid) {
  size_t start = ssid.find_first_not_of(" \t\r\n");
  if (start == std::string::npos) return "";
  size_t end = ssid.find_last_not_of(" \t\r\n");
  return ssid.substr(start, end - start + 1);
}

struct AdapterNetworkInfo {
  std::string type;
  ULONG ipv4_metric = 0;
  ULONG ipv6_metric = 0;
};

}  // namespace

// ---------------------------------------------------------------------------
// StreamHandler.
// ---------------------------------------------------------------------------

class NlmMonitor::NlmStreamHandler
    : public flutter::StreamHandler<flutter::EncodableValue> {
 public:
  explicit NlmStreamHandler(NlmMonitor* monitor) : monitor_(monitor) {}

 protected:
  std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>>
  OnListenInternal(
      const flutter::EncodableValue* arguments,
      std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&&
          events) override {
    {
      std::lock_guard lock(monitor_->mutex_);
      monitor_->event_sink_ = std::move(events);
    }
    // OnListen 在平台线程上执行；把启动阶段积压的事件同步投递出去。
    monitor_->DispatchQueuedEvents();
    return nullptr;
  }

  std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>>
  OnCancelInternal(const flutter::EncodableValue* arguments) override {
    std::lock_guard lock(monitor_->mutex_);
    monitor_->event_sink_ = nullptr;
    monitor_->queued_events_.clear();
    return nullptr;
  }

 private:
  NlmMonitor* monitor_;
};

// ---------------------------------------------------------------------------
// NlmMonitor implementation.
// ---------------------------------------------------------------------------

NlmMonitor::NlmMonitor(flutter::BinaryMessenger* messenger)
    : messenger_(messenger) {
  CreateDispatchWindow();

  event_channel_ =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          messenger_, kEventChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  auto handler = std::make_unique<NlmStreamHandler>(this);
  event_channel_->SetStreamHandler(std::move(handler));

  method_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger_, kMethodChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  method_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "getCurrentSsid") {
          flutter::EncodableMap map;
          map[flutter::EncodableValue("ssid")] =
              flutter::EncodableValue(GetCurrentSsid());
          result->Success(flutter::EncodableValue(map));
        } else if (call.method_name() == "getCurrentNetwork") {
          auto [connected, ssid] = GetWifiStatus();
          const auto network = GetNetworkStatus(connected);
          const auto& type = network.second;
          flutter::EncodableMap map;
          map[flutter::EncodableValue("type")] = flutter::EncodableValue(type);
          map[flutter::EncodableValue("ssid")] =
              flutter::EncodableValue(NormalizeSsid(ssid));
          // 已连上 WLAN 但 netsh 读不出名字（极少见）时 true/false 才有区别。
          map[flutter::EncodableValue("ssidVisible")] =
              flutter::EncodableValue(connected && !ssid.empty());
          result->Success(flutter::EncodableValue(map));
        } else {
          result->NotImplemented();
        }
      });
}

NlmMonitor::~NlmMonitor() {
  Stop();
  DestroyDispatchWindow();
}

bool NlmMonitor::CreateDispatchWindow() {
  WNDCLASSEXW window_class = {};
  window_class.cbSize = sizeof(window_class);
  window_class.lpfnWndProc = &NlmMonitor::DispatchWndProc;
  window_class.hInstance = ::GetModuleHandleW(nullptr);
  window_class.lpszClassName = kDispatchWindowClass;

  if (!::RegisterClassExW(&window_class) &&
      ::GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return false;
  }

  dispatch_window_ = ::CreateWindowExW(
      0, kDispatchWindowClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
      window_class.hInstance, this);
  return dispatch_window_ != nullptr;
}

void NlmMonitor::DestroyDispatchWindow() {
  if (dispatch_window_ != nullptr) {
    ::DestroyWindow(dispatch_window_);
    dispatch_window_ = nullptr;
  }
}

LRESULT CALLBACK NlmMonitor::DispatchWndProc(HWND hwnd, UINT message,
                                             WPARAM wparam, LPARAM lparam) {
  if (message == WM_NCCREATE) {
    auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
    ::SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(create->lpCreateParams));
  } else if (message == kDispatchMessage) {
    auto* monitor = reinterpret_cast<NlmMonitor*>(
        ::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (monitor != nullptr) {
      monitor->DispatchQueuedEvents();
    }
    return 0;
  }
  return ::DefWindowProcW(hwnd, message, wparam, lparam);
}

void NlmMonitor::DispatchQueuedEvents() {
  std::deque<QueuedEvent> pending;
  flutter::EventSink<flutter::EncodableValue>* sink = nullptr;
  {
    std::lock_guard lock(mutex_);
    if (!event_sink_) return;
    pending.swap(queued_events_);
    sink = event_sink_.get();
  }

  while (!pending.empty() && sink != nullptr) {
    QueuedEvent queued = std::move(pending.front());
    pending.pop_front();

    // type 与 Android 侧（MainActivity）保持同一套取值。
    flutter::EncodableMap map;
    map[flutter::EncodableValue("event")] =
        flutter::EncodableValue(queued.event);
    map[flutter::EncodableValue("ssid")] =
        flutter::EncodableValue(queued.ssid);
    map[flutter::EncodableValue("type")] =
        flutter::EncodableValue(queued.type);
    sink->Success(flutter::EncodableValue(map));
  }
}

void NlmMonitor::Start() {
  if (running_.exchange(true)) return;

  auto [wifiConnected, wifiSsid] = GetWifiStatus();
  auto [networkSignature, networkType] = GetNetworkStatus(wifiConnected);
  const std::string normalizedSsid =
      wifiConnected ? NormalizeSsid(wifiSsid) : std::string();
  {
    std::lock_guard lock(mutex_);
    last_connected_ = wifiConnected;
    last_ssid_ = normalizedSsid;
    last_network_signature_ = networkSignature;
    last_network_type_ = networkType;
  }
  if (networkType != "none") {
    SendEvent("connected", normalizedSsid, networkType);
  }

  poll_thread_ = std::thread(&NlmMonitor::PollLoop, this);
}

void NlmMonitor::Stop() {
  {
    std::lock_guard lock(poll_wait_mutex_);
    running_ = false;
  }
  poll_wait_cv_.notify_all();
  if (poll_thread_.joinable()) {
    if (poll_thread_.get_id() == std::this_thread::get_id()) {
      poll_thread_.detach();
    } else {
      poll_thread_.join();
    }
  }
}

// ---------------------------------------------------------------------------
// Get wifi status via netsh.
// ---------------------------------------------------------------------------

std::pair<bool, std::string> NlmMonitor::GetWifiStatus() {
  std::string output = RunCommand(
      L"cmd.exe /c \"chcp 65001 >nul & netsh wlan show interfaces\"");
  bool connected = ParseConnected(output);
  std::string ssid;
  if (connected) {
    ssid = ParseSsid(output);
  }
  return {connected, ssid};
}

std::pair<std::string, std::string> NlmMonitor::GetNetworkStatus(
    bool wifi_connected) {
  std::vector<ULONG64> buffer;
  ULONG size = 16 * 1024;
  PIP_ADAPTER_ADDRESSES adapters = nullptr;
  ULONG result = ERROR_BUFFER_OVERFLOW;
  for (int attempt = 0; attempt < 3; ++attempt) {
    buffer.resize((size + sizeof(ULONG64) - 1) / sizeof(ULONG64));
    adapters = reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data());
    result = GetAdaptersAddresses(
        AF_UNSPEC,
        GAA_FLAG_INCLUDE_GATEWAYS | GAA_FLAG_SKIP_ANYCAST |
            GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER,
        nullptr, adapters, &size);
    if (result != ERROR_BUFFER_OVERFLOW) break;
  }
  if (result != NO_ERROR || adapters == nullptr) {
    return {"", wifi_connected ? "wifi" : "none"};
  }

  std::vector<std::string> adapter_lines;
  std::map<ULONG, AdapterNetworkInfo> adapter_types;
  bool has_ethernet_address = false;
  bool has_wifi_address = false;
  bool has_cellular_address = false;

  for (auto* adapter = adapters; adapter != nullptr;
       adapter = adapter->Next) {
    if (adapter->OperStatus != IfOperStatusUp) continue;
    const bool ethernet = adapter->IfType == IF_TYPE_ETHERNET_CSMACD;
    const bool wifi = adapter->IfType == IF_TYPE_IEEE80211;
    const bool cellular = adapter->IfType == IF_TYPE_WWANPP ||
                          adapter->IfType == IF_TYPE_WWANPP2;
    if (!ethernet && !wifi && !cellular) continue;

    std::vector<std::string> unicast;
    for (auto* unicast_entry = adapter->FirstUnicastAddress;
         unicast_entry != nullptr; unicast_entry = unicast_entry->Next) {
      if (unicast_entry->Address.lpSockaddr == nullptr) continue;
      std::ostringstream entry;
      entry << EncodeSockaddr(unicast_entry->Address.lpSockaddr) << '/'
            << static_cast<unsigned>(unicast_entry->OnLinkPrefixLength);
      unicast.push_back(entry.str());
    }
    std::sort(unicast.begin(), unicast.end());

    std::vector<std::string> gateways;
    for (auto* gateway = adapter->FirstGatewayAddress; gateway != nullptr;
         gateway = gateway->Next) {
      if (gateway->Address.lpSockaddr == nullptr) continue;
      gateways.push_back(EncodeSockaddr(gateway->Address.lpSockaddr));
    }
    std::sort(gateways.begin(), gateways.end());

    std::ostringstream line;
    line << "adapter:" << adapter->IfIndex << ':'
         << (adapter->AdapterName != nullptr ? adapter->AdapterName : "")
         << ':' << adapter->IfType << ':';
    for (const auto& address : unicast) line << address << ',';
    line << ':';
    for (const auto& gateway : gateways) line << gateway << ',';
    line << ';';
    adapter_lines.push_back(line.str());

    const bool has_unicast = !unicast.empty();
    if (has_unicast) {
      if (ethernet) has_ethernet_address = true;
      if (wifi) has_wifi_address = true;
      if (cellular) has_cellular_address = true;
    }

    AdapterNetworkInfo info;
    info.type = ethernet ? "ethernet" : (wifi ? "wifi" : "cellular");
    info.ipv4_metric = adapter->Ipv4Metric;
    info.ipv6_metric = adapter->Ipv6Metric;
    if (has_unicast) adapter_types[adapter->IfIndex] = info;
  }
  std::sort(adapter_lines.begin(), adapter_lines.end());

  std::vector<std::string> default_route_lines;
  const ULONG64 kNoMetric = ~static_cast<ULONG64>(0);
  ULONG64 best_metric = kNoMetric;
  ULONG best_route_metric = ~static_cast<ULONG>(0);
  ULONG best_if_index = ~static_cast<ULONG>(0);
  std::string selected_type;
  ULONG64 best_ipv4_metric = kNoMetric;
  ULONG best_ipv4_route_metric = ~static_cast<ULONG>(0);
  ULONG best_ipv4_if_index = ~static_cast<ULONG>(0);
  std::string selected_ipv4_type;

  MIB_IPFORWARD_TABLE2* routes = nullptr;
  if (GetIpForwardTable2(AF_UNSPEC, &routes) == NO_ERROR &&
      routes != nullptr) {
    for (ULONG i = 0; i < routes->NumEntries; ++i) {
      const auto& route = routes->Table[i];
      if (route.DestinationPrefix.PrefixLength != 0) continue;

      std::ostringstream line;
      line << "default:" << route.InterfaceIndex << ':' << route.Metric << ':'
           << EncodeSockaddrInet(route.NextHop) << ';';
      default_route_lines.push_back(line.str());

      const auto adapter_it = adapter_types.find(route.InterfaceIndex);
      if (adapter_it == adapter_types.end()) continue;
      const bool ipv6 =
          route.DestinationPrefix.Prefix.si_family == AF_INET6;
      const ULONG adapter_metric = ipv6 ? adapter_it->second.ipv6_metric
                                        : adapter_it->second.ipv4_metric;
      const ULONG64 effective_metric =
          static_cast<ULONG64>(route.Metric) + adapter_metric;
      if (effective_metric < best_metric ||
          (effective_metric == best_metric &&
           (route.Metric < best_route_metric ||
            (route.Metric == best_route_metric &&
             route.InterfaceIndex < best_if_index)))) {
        best_metric = effective_metric;
        best_route_metric = route.Metric;
        best_if_index = route.InterfaceIndex;
        selected_type = adapter_it->second.type;
      }
      // 校园门户走 IPv4，判断实际出口时优先 IPv4 默认路由，避免被
      // 另一张网卡的 IPv6 默认路由（例如仅热点链路的 IPv6）误判类型。
      if (!ipv6 &&
          (effective_metric < best_ipv4_metric ||
           (effective_metric == best_ipv4_metric &&
            (route.Metric < best_ipv4_route_metric ||
             (route.Metric == best_ipv4_route_metric &&
              route.InterfaceIndex < best_ipv4_if_index))))) {
        best_ipv4_metric = effective_metric;
        best_ipv4_route_metric = route.Metric;
        best_ipv4_if_index = route.InterfaceIndex;
        selected_ipv4_type = adapter_it->second.type;
      }
    }
    FreeMibTable(routes);
  }
  std::sort(default_route_lines.begin(), default_route_lines.end());

  std::ostringstream signature;
  for (const auto& line : adapter_lines) signature << line;
  for (const auto& line : default_route_lines) signature << line;

  std::string network_type =
      selected_ipv4_type.empty() ? selected_type : selected_ipv4_type;
  if (network_type.empty()) {
    if (wifi_connected) {
      network_type = "wifi";
    } else if (has_ethernet_address) {
      network_type = "ethernet";
    } else if (has_wifi_address) {
      network_type = "wifi";
    } else if (has_cellular_address) {
      network_type = "cellular";
    } else {
      network_type = "none";
    }
  }
  return {signature.str(), network_type};
}

// ---------------------------------------------------------------------------
// Background polling loop.
// ---------------------------------------------------------------------------

void NlmMonitor::PollLoop() {
  int fast_polls_left = 0;
  while (running_.load()) {
    {
      std::unique_lock lock(poll_wait_mutex_);
      const auto wait_time = std::chrono::milliseconds(
          fast_polls_left > 0 ? kPollFastMs : kPollSlowMs);
      if (poll_wait_cv_.wait_for(
              lock, wait_time, [this] { return !running_.load(); })) {
        break;
      }
    }
    if (!running_.load()) break;

    auto [wifiConnected, wifiSsid] = GetWifiStatus();
    auto [networkSignature, networkType] = GetNetworkStatus(wifiConnected);
    const std::string normalizedSsid =
        wifiConnected ? NormalizeSsid(wifiSsid) : std::string();

    bool connected_changed = false;
    bool ssid_changed = false;
    bool network_changed = false;
    {
      std::lock_guard lock(mutex_);
      connected_changed = wifiConnected != last_connected_;
      ssid_changed = wifiConnected && normalizedSsid != last_ssid_;
      network_changed = networkSignature != last_network_signature_ ||
                        networkType != last_network_type_;
      last_connected_ = wifiConnected;
      last_ssid_ = normalizedSsid;
      last_network_signature_ = networkSignature;
      last_network_type_ = networkType;
    }

    if (connected_changed || ssid_changed || network_changed) {
      fast_polls_left = kFastPollsAfterChange;
      if (networkType != "none") {
        SendEvent("connected", normalizedSsid, networkType);
      } else {
        SendEvent("disconnected", "", networkType);
      }
    } else if (fast_polls_left > 0) {
      --fast_polls_left;
    }
  }
}

// ---------------------------------------------------------------------------
// Send event to Dart (thread-safe queue -> platform UI thread).
// ---------------------------------------------------------------------------

void NlmMonitor::QueueEvent(const std::string& event_type,
                            const std::string& ssid,
                            const std::string& type) {
  HWND window = nullptr;
  {
    std::lock_guard lock(mutex_);
    queued_events_.push_back(QueuedEvent{event_type, ssid, type});
    window = dispatch_window_;
  }
  if (window != nullptr) {
    ::PostMessageW(window, kDispatchMessage, 0, 0);
  }
}

void NlmMonitor::SendEvent(const std::string& event_type,
                           const std::string& ssid,
                           const std::string& type) {
  QueueEvent(event_type, ssid, type);
}

// ---------------------------------------------------------------------------
// Query current SSID (called from Dart).
// ---------------------------------------------------------------------------

std::string NlmMonitor::GetCurrentSsid() {
  auto [wifiConnected, wifiSsid] = GetWifiStatus();
  return wifiConnected ? NormalizeSsid(wifiSsid) : "";
}

// ---------------------------------------------------------------------------
// Send wake/suspend event to Dart (called from WM_POWERBROADCAST).
// ---------------------------------------------------------------------------

void NlmMonitor::SendWakeEvent() {
  QueueEvent("wake", "", "unknown");
}

void NlmMonitor::SendSuspendEvent() {
  QueueEvent("suspend", "", "unknown");
}
