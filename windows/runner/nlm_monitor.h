#ifndef RUNNER_NLM_MONITOR_H_
#define RUNNER_NLM_MONITOR_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <atomic>
#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

class NlmMonitor {
 public:
  explicit NlmMonitor(flutter::BinaryMessenger* messenger);
  ~NlmMonitor();

  NlmMonitor(const NlmMonitor&) = delete;
  NlmMonitor& operator=(const NlmMonitor&) = delete;

  void Start();
  void Stop();

  std::string GetCurrentSsid();

  void SendWakeEvent();
  void SendSuspendEvent();

  /// 把后台轮询/电源事件队列投递到 Dart（必须在平台 UI 线程调用）。
  void DispatchQueuedEvents();

 private:
  class NlmStreamHandler;

  struct QueuedEvent {
    std::string event;
    std::string ssid;
    std::string type;
  };

  static LRESULT CALLBACK DispatchWndProc(HWND hwnd, UINT message,
                                          WPARAM wparam, LPARAM lparam);
  bool CreateDispatchWindow();
  void DestroyDispatchWindow();

  void PollLoop();
  std::pair<bool, std::string> GetWifiStatus();
  std::pair<std::string, std::string> GetNetworkStatus(bool wifi_connected);
  void SendEvent(const std::string& event_type, const std::string& ssid,
                 const std::string& type);
  void QueueEvent(const std::string& event_type, const std::string& ssid,
                  const std::string& type);

  flutter::BinaryMessenger* messenger_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> event_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_channel_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> event_sink_;

  std::thread poll_thread_;
  std::atomic<bool> running_{false};
  bool last_connected_ = false;
  std::string last_ssid_;
  std::string last_network_signature_;
  std::string last_network_type_ = "none";

  HWND dispatch_window_ = nullptr;
  std::deque<QueuedEvent> queued_events_;

  mutable std::mutex mutex_;
  std::mutex poll_wait_mutex_;
  std::condition_variable poll_wait_cv_;

  friend class NlmStreamHandler;
};

#endif  // RUNNER_NLM_MONITOR_H_
