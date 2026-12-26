/*
 * torrent_napi.cpp —— 磁力引擎 Native 层（独立编写，BSD-3 / BSL-1.0 / Apache-2.0 依赖）
 *
 * 职责：
 *   1. libtorrent 2.0.11 会话单例、DHT + 公共 tracker bootstrap、沙箱监听自愈；
 *   2. NAPI 同步接口（init / addMagnet / addTorrentBuffer / listFiles / poll / netCheck ...）；
 *   3. 127.0.0.1 随机端口本地 HTTP Range 服务，供系统 AVPlayer 边下边播；
 *   4. 告警环形缓冲与诊断导出（不记录完整磁力 URI，只记 info_hash）。
 *
 * OHOS 沙箱适配要点：
 *   - enable_ip_notifier=false：避免 netlink bind() EACCES 触发 session_error_alert；
 *   - listen_interfaces 使用本机 IPv4（UDP connect + getsockname 探测）；
 *   - session_error_alert 且 !is_listening() 时 resume + apply_settings 补建监听；
 *   - add_torrent_params 清除 paused 标志并置 auto_managed。
 */
#include "napi/native_api.h"
#include <hilog/log.h>

#include <libtorrent/alert.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/file_storage.hpp>
#include <libtorrent/hex.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <algorithm>
#include <arpa/inet.h>
#include <atomic>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <dirent.h>
#include <execinfo.h>
#include <fcntl.h>
#include <map>
#include <memory>
#include <mutex>
#include <netdb.h>
#include <netinet/in.h>
#include <random>
#include <signal.h>
#include <sstream>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <thread>
#include <ucontext.h>
#include <unistd.h>
#include <vector>

namespace {

constexpr int MAG_LOG_DOMAIN = 0x4D47;
constexpr const char* MAG_LOG_TAG = "MagnetNapi";

#define LOGI(...) ((void)OH_LOG_Print(LOG_APP, LOG_INFO, MAG_LOG_DOMAIN, MAG_LOG_TAG, __VA_ARGS__))
#define LOGW(...) ((void)OH_LOG_Print(LOG_APP, LOG_WARN, MAG_LOG_DOMAIN, MAG_LOG_TAG, __VA_ARGS__))
#define LOGE(...) ((void)OH_LOG_Print(LOG_APP, LOG_ERROR, MAG_LOG_DOMAIN, MAG_LOG_TAG, __VA_ARGS__))

// 仅用于定位 native 崩溃：记录 fault 地址、PC/LR 与 backtrace PC 列表到 hilog
std::atomic<bool> g_crashLogged{false};

void logMapsFor(const char* needle) {
  int fd = ::open("/proc/self/maps", O_RDONLY);
  if (fd < 0) return;
  char line[512];
  size_t used = 0;
  ssize_t n;
  while ((n = ::read(fd, line + used, sizeof(line) - 1 - used)) > 0) {
    used += static_cast<size_t>(n);
    line[used] = '\0';
    char* nl = std::strchr(line, '\n');
    if (nl == nullptr) {
      if (used >= sizeof(line) - 1) { used = 0; continue; }
      break;
    }
    *nl = '\0';
    if (std::strstr(line, needle) != nullptr) {
      // 只打印路径与基址，避免超长 hilog 行
      OH_LOG_Print(LOG_APP, LOG_ERROR, MAG_LOG_DOMAIN, MAG_LOG_TAG,
                   "MAG_MAP %{public}s", line);
    }
    size_t rem = used - static_cast<size_t>(nl - line) - 1;
    std::memmove(line, nl + 1, rem);
    used = rem;
  }
  ::close(fd);
}

/** 打印包含指定地址的映射行：用于识别崩溃 PC/LR 实际落在哪个库（不一定是本 so） */
void logMapContaining(const char* label, uintptr_t addr) {
  if (addr == 0) return;
  int fd = ::open("/proc/self/maps", O_RDONLY);
  if (fd < 0) return;
  char line[512];
  size_t used = 0;
  ssize_t n;
  while ((n = ::read(fd, line + used, sizeof(line) - 1 - used)) > 0) {
    used += static_cast<size_t>(n);
    line[used] = '\0';
    char* nl = std::strchr(line, '\n');
    if (nl == nullptr) {
      if (used >= sizeof(line) - 1) used = 0;
      continue;
    }
    *nl = '\0';
    unsigned long long start = 0, end = 0;
    if (std::sscanf(line, "%llx-%llx", &start, &end) == 2 &&
        addr >= static_cast<uintptr_t>(start) && addr < static_cast<uintptr_t>(end)) {
      OH_LOG_Print(LOG_APP, LOG_ERROR, MAG_LOG_DOMAIN, MAG_LOG_TAG,
                   "MAG_MAP_%{public}s %{public}s", label, line);
    }
    size_t rem = used - static_cast<size_t>(nl - line) - 1;
    std::memmove(line, nl + 1, rem);
    used = rem;
  }
  ::close(fd);
}

void magnetCrashHandler(int sig, siginfo_t* info, void* uctx) {
  if (g_crashLogged.exchange(true)) {
    // 信号处理链若发生递归，立即终止以免刷屏掩盖首次崩溃现场
    ::_exit(128 + sig);
  }
  uintptr_t fault = info ? reinterpret_cast<uintptr_t>(info->si_addr) : 0;
  uintptr_t pc = 0, lr = 0, sp = 0;
  auto* uc = static_cast<ucontext_t*>(uctx);
  if (uc != nullptr) {
#if defined(__aarch64__)
    pc = static_cast<uintptr_t>(uc->uc_mcontext.pc);
    lr = static_cast<uintptr_t>(uc->uc_mcontext.regs[30]);
    sp = static_cast<uintptr_t>(uc->uc_mcontext.sp);
#endif
  }
  OH_LOG_Print(LOG_APP, LOG_ERROR, MAG_LOG_DOMAIN, MAG_LOG_TAG,
      "MAG_CRASH sig=%{public}d code=%{public}d fault=0x%{public}llx pc=0x%{public}llx "
      "lr=0x%{public}llx sp=0x%{public}llx",
      sig, info ? info->si_code : 0,
      static_cast<unsigned long long>(fault), static_cast<unsigned long long>(pc),
      static_cast<unsigned long long>(lr), static_cast<unsigned long long>(sp));
  logMapsFor("libtorrent_napi.so");
  logMapsFor("libc.so");
  logMapContaining("PC", pc);
  logMapContaining("LR", lr);
  void* bt[32];
  int n = backtrace(bt, 32);
  for (int i = 0; i < n; ++i) {
    OH_LOG_Print(LOG_APP, LOG_ERROR, MAG_LOG_DOMAIN, MAG_LOG_TAG,
        "MAG_BT #%{public}d pc=0x%{public}llx", i,
        static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(bt[i])));
  }
}

void installMagnetCrashTracer() {
  struct sigaction sa{};
  sa.sa_sigaction = &magnetCrashHandler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_SIGINFO;
  sigaction(SIGSEGV, &sa, nullptr);
  sigaction(SIGABRT, &sa, nullptr);
}

const int MAX_ALERTS = 40;
const int MAX_SESSION_LOGS = 300;
const int PIECE_WAIT_TIMEOUT_MS = 30000;

std::mutex g_mutex;
std::condition_variable g_pieceCv;
std::unique_ptr<lt::session> g_session;
std::string g_saveDir;
std::string g_localIp;
int g_httpPort = 0;
int g_httpFd = -1;
int g_nextTaskId = 1;
int g_nextStreamId = 1;
bool g_running = false;
bool g_httpRunning = false;
bool g_sandboxHealed = false;
std::thread g_alertThread;
std::vector<std::thread> g_httpThreads;

std::deque<std::string> g_alerts;
std::deque<std::string> g_sessionLogs;

// 用户态动态 tracker 列表（每日从公开列表更新，由 JS 通过 setTrackers 下发）
std::vector<std::string> g_customTrackers;

// 网络检测在后台线程执行，避免阻塞 JS 主线程（探测包含多个 1~3 秒超时的 connect）
std::mutex g_netMutex;
std::atomic<bool> g_netProbing{false};
std::string g_netCache;
std::chrono::steady_clock::time_point g_netProbeAt;

struct TaskInfo {
  int id = 0;
  lt::torrent_handle handle;
  std::string infoHash;
  std::string savePath;
  std::string name;
  bool hasMeta = false;
  int64_t total = 0;
  int64_t done = 0;
  int downRate = 0;
  int peers = 0;
  int seeds = 0;
  bool trkOk = false;
  std::string trkErr;
  std::string lastErr;
  int pieceLength = 0;
  int numPieces = 0;
  std::chrono::steady_clock::time_point lastForceReannounce;
  std::chrono::steady_clock::time_point lastResumeSaveReq;
  std::string torrentFile;
  std::string resumeFile;
  std::vector<int64_t> fileOffsets;  // 每个文件在种子全局字节流中的偏移
};
std::map<int, std::shared_ptr<TaskInfo>> g_tasks;
std::map<std::string, int> g_hashToTask;

struct StreamInfo {
  int id = 0;
  int taskId = 0;
  int fileIdx = 0;
  std::string token;
  int64_t length = 0;
  int64_t fileGlobalOffset = 0;
  bool active = true;
};
std::map<int, std::shared_ptr<StreamInfo>> g_streams;
std::map<std::string, int> g_tokenToStream;

// ---------------- 通用工具 ----------------

std::string jsonEscape(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (unsigned char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", c);
          out += buf;
        } else {
          out += static_cast<char>(c);
        }
    }
  }
  return out;
}

std::string randomHex(int bytes) {
  static thread_local std::mt19937_64 rng(std::random_device{}());
  static const char* hex = "0123456789abcdef";
  std::string out;
  out.reserve(bytes * 2);
  for (int i = 0; i < bytes; ++i) {
    uint8_t v = static_cast<uint8_t>(rng() & 0xff);
    out += hex[v >> 4];
    out += hex[v & 0x0f];
  }
  return out;
}

std::string detectLocalIp() {
  int fd = ::socket(AF_INET, SOCK_DGRAM, 0);
  if (fd < 0) return "";
  sockaddr_in dst{};
  dst.sin_family = AF_INET;
  dst.sin_port = htons(53);
  inet_pton(AF_INET, "8.8.8.8", &dst.sin_addr);
  if (::connect(fd, reinterpret_cast<sockaddr*>(&dst), sizeof(dst)) == 0) {
    sockaddr_in local{};
    socklen_t len = sizeof(local);
    if (::getsockname(fd, reinterpret_cast<sockaddr*>(&local), &len) == 0) {
      char buf[INET_ADDRSTRLEN] = {0};
      inet_ntop(AF_INET, &local.sin_addr, buf, sizeof(buf));
      ::close(fd);
      return std::string(buf);
    }
  }
  ::close(fd);
  return "";
}

int probeTcpPort(const char* host, uint16_t port, int timeoutSec) {
  addrinfo hints{};
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  addrinfo* res = nullptr;
  if (::getaddrinfo(host, nullptr, &hints, &res) != 0 || res == nullptr) return 0;
  int ok = 0;
  for (addrinfo* ai = res; ai != nullptr; ai = ai->ai_next) {
    int fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) continue;
    timeval tv{timeoutSec, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    sockaddr_in dst{};
    dst.sin_family = AF_INET;
    dst.sin_port = htons(port);
    dst.sin_addr = reinterpret_cast<sockaddr_in*>(ai->ai_addr)->sin_addr;
    int r = ::connect(fd, reinterpret_cast<sockaddr*>(&dst), sizeof(dst));
    ::close(fd);
    if (r == 0) { ok = 1; break; }
  }
  freeaddrinfo(res);
  return ok;
}

int probeTcp443() {
  int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 0;
  timeval tv{1, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
  sockaddr_in dst{};
  dst.sin_family = AF_INET;
  dst.sin_port = htons(443);
  inet_pton(AF_INET, "223.5.5.5", &dst.sin_addr);
  int r = ::connect(fd, reinterpret_cast<sockaddr*>(&dst), sizeof(dst));
  ::close(fd);
  return r == 0 ? 1 : 0;
}

int probeBind() {
  int fd = ::socket(AF_INET, SOCK_DGRAM, 0);
  if (fd < 0) return 0;
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  int r = ::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr));
  ::close(fd);
  return r == 0 ? 1 : 0;
}

int probeDns() {
  addrinfo hints{};
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_DGRAM;
  addrinfo* res = nullptr;
  int r = ::getaddrinfo("router.bittorrent.com", "6881", &hints, &res);
  if (r == 0) freeaddrinfo(res);
  return r == 0 ? 1 : 0;
}

std::string toHexHash(const lt::sha1_hash& h) {
  char buf[64] = {0};
  return lt::aux::to_hex(h.to_string());
}

std::string contentTypeFor(const std::string& path) {
  std::string lower = path;
  std::transform(lower.begin(), lower.end(), lower.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  auto ends = [&](const char* suf) {
    size_t n = std::strlen(suf);
    return lower.size() >= n && lower.compare(lower.size() - n, n, suf) == 0;
  };
  if (ends(".mp4") || ends(".m4v")) return "video/mp4";
  if (ends(".mkv")) return "video/x-matroska";
  if (ends(".avi")) return "video/x-msvideo";
  if (ends(".ts")) return "video/mp2t";
  if (ends(".webm")) return "video/webm";
  if (ends(".mov")) return "video/quicktime";
  if (ends(".flv")) return "video/x-flv";
  if (ends(".mp3")) return "audio/mpeg";
  if (ends(".m4a")) return "audio/mp4";
  if (ends(".flac")) return "audio/flac";
  if (ends(".srt") || ends(".vtt") || ends(".txt")) return "text/plain; charset=utf-8";
  return "application/octet-stream";
}

void pushAlert(const std::string& s) {
  g_alerts.push_back(s);
  while (g_alerts.size() > MAX_ALERTS) g_alerts.pop_front();
}

void pushSessionLog(const std::string& s) {
  g_sessionLogs.push_back(s);
  while (g_sessionLogs.size() > MAX_SESSION_LOGS) g_sessionLogs.pop_front();
}

bool writeFileAll(const std::string& path, const std::vector<char>& bytes) {
  int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return false;
  size_t off = 0;
  while (off < bytes.size()) {
    ssize_t n = ::write(fd, bytes.data() + off, bytes.size() - off);
    if (n <= 0) { ::close(fd); return false; }
    off += static_cast<size_t>(n);
  }
  ::close(fd);
  return true;
}

bool readFileAll(const std::string& path, std::vector<char>& bytes) {
  int fd = ::open(path.c_str(), O_RDONLY);
  if (fd < 0) return false;
  struct stat st{};
  if (::fstat(fd, &st) != 0 || st.st_size <= 0 || st.st_size > 16 * 1024 * 1024) {
    ::close(fd);
    return false;
  }
  bytes.resize(static_cast<size_t>(st.st_size));
  size_t off = 0;
  while (off < bytes.size()) {
    ssize_t n = ::read(fd, bytes.data() + off, bytes.size() - off);
    if (n <= 0) { ::close(fd); return false; }
    off += static_cast<size_t>(n);
  }
  ::close(fd);
  return true;
}

void persistResumeDataLocked(const lt::add_torrent_params& params) {
  if (g_saveDir.empty()) return;
  try {
    std::string hash = toHexHash(params.info_hash);
    std::string resumeDir = g_saveDir + "/resume";
    std::string metaDir = g_saveDir + "/meta";
    ::mkdir(resumeDir.c_str(), 0755);
    ::mkdir(metaDir.c_str(), 0755);
    std::vector<char> resumeBuf = lt::write_resume_data_buf(params);
    if (!resumeBuf.empty()) {
      writeFileAll(resumeDir + "/" + hash + ".resume", resumeBuf);
    }
    try {
      std::vector<char> torrentBuf = lt::write_torrent_file_buf(
          params, lt::write_flags::allow_missing_piece_layer);
      if (!torrentBuf.empty()) {
        writeFileAll(metaDir + "/" + hash + ".torrent", torrentBuf);
      }
    } catch (...) {
      // v2 分片层不完整时 write_torrent_file 可能失败，resume 数据已落盘
    }
  } catch (...) {}
}

/** 持久化磁力任务来源：写入 meta/<hash>.magnet，供元数据未就绪或重启后恢复任务 */
void persistMagnetSourceLocked(const std::string& hash, const std::string& uri) {
  if (g_saveDir.empty() || hash.size() != 40 || uri.empty()) return;
  try {
    std::string metaDir = g_saveDir + "/meta";
    ::mkdir(metaDir.c_str(), 0755);
    std::string path = metaDir + "/" + hash + ".magnet";
    if (::access(path.c_str(), F_OK) == 0) return;
    std::vector<char> bytes(uri.begin(), uri.end());
    writeFileAll(path, bytes);
  } catch (...) {}
}

/** 节流请求 fastresume 落盘（真正写盘在告警线程处理 save_resume_data_alert 时） */
void requestSaveResumeLocked(TaskInfo* t) {
  if (!t) return;
  auto now = std::chrono::steady_clock::now();
  if (now - t->lastResumeSaveReq < std::chrono::seconds(2)) return;
  t->lastResumeSaveReq = now;
  try { t->handle.save_resume_data(lt::torrent_handle::save_info_dict); } catch (...) {}
}

const char* trackerList() {
  // 公共 tracker：保留 UDP 主力的同时补充 HTTP(S) 入口。
  // 真机实测部分移动网络会丢弃/限速 UDP tracker 响应（全部 udp tracker 超时），
  // HTTP(S) tracker 走 TCP 仍可用，可显著改善仅靠 DHT 找 peer 的元数据获取。
  return
    "udp://open.stealth.si:80/announce,"
    "udp://tracker.opentrackr.org:1337/announce,"
    "http://tracker.opentrackr.org:1337/announce,"
    "udp://tracker.torrent.eu.org:451/announce,"
    "https://tracker.torrent.eu.org:443/announce,"
    "udp://open.demonii.com:1337/announce,"
    "udp://open.tracker.cl:1337/announce,"
    "http://open.tracker.cl:1337/announce,"
    "udp://exodus.desync.com:6969/announce,"
    "udp://tracker.qu.ax:6969/announce,"
    "udp://tracker-udp.gbitt.info:80/announce,"
    "udp://tracker.theoks.net:6969/announce,"
    "http://tracker.dler.com:6969/announce,"
    "https://tracker.aburaya.live:443/announce,"
    "https://track3r.site:443/announce,"
    "https://t1.hloli.org:443/announce,"
    "udp://tracker1.bt.moack.co.kr:80/announce,"
    "udp://tracker.bt4g.com:25/announce";
}

const char* dhtBootstrap() {
  return
    "router.bittorrent.com:6881,"
    "router.utorrent.com:6881,"
    "dht.transmissionbt.com:6881,"
    "dht.libtorrent.org:25401,"
    "dht.aelitis.com:6881,"
    "dht.btseeders.com:6881,"
    "82.221.103.244:6881,"
    "67.215.242.196:6881,"
    "130.239.18.172:6881,"
    "194.109.206.212:6881";
}

// ---------------- 本地 HTTP Range 服务 ----------------

bool sendAll(int fd, const void* buf, size_t len) {
  const char* p = static_cast<const char*>(buf);
  while (len > 0) {
    ssize_t n = ::send(fd, p, len, MSG_NOSIGNAL);
    if (n <= 0) return false;
    p += n;
    len -= static_cast<size_t>(n);
  }
  return true;
}

void sendStatus(int fd, int code, const char* reason, const std::string& headers) {
  char line[256];
  std::snprintf(line, sizeof(line), "HTTP/1.1 %d %s\r\n", code, reason);
  std::string resp = line + headers + "Content-Length: 0\r\nConnection: close\r\n\r\n";
  sendAll(fd, resp.data(), resp.size());
}

std::string trimStr(const std::string& s) {
  size_t a = s.find_first_not_of(" \t\r\n");
  if (a == std::string::npos) return "";
  size_t b = s.find_last_not_of(" \t\r\n");
  return s.substr(a, b - a + 1);
}

bool parseRange(const std::string& header, int64_t length, int64_t& start, int64_t& end) {
  start = 0;
  end = length - 1;
  if (header.empty()) return true;
  if (header.compare(0, 6, "bytes=") != 0) return false;
  std::string spec = header.substr(6);
  size_t dash = spec.find('-');
  if (dash == std::string::npos) return false;
  std::string a = trimStr(spec.substr(0, dash));
  std::string b = trimStr(spec.substr(dash + 1));
  if (a.empty()) {
    // bytes=-suffix
    if (b.empty()) return false;
    int64_t suffix = std::atoll(b.c_str());
    if (suffix <= 0) return false;
    start = std::max<int64_t>(0, length - suffix);
    end = length - 1;
    return true;
  }
  start = std::atoll(a.c_str());
  end = b.empty() ? (length - 1) : std::atoll(b.c_str());
  if (start < 0 || start >= length) return false;
  if (end < start) return false;
  end = std::min(end, length - 1);
  return true;
}

// 单条 HTTP 连接的时间关键分片窗口：按连接独立维护，避免多个并发 Range 请求互相清除对方窗口
struct SeekWindow {
  int first = -1;
  int last = -1;
};

void scheduleWindow(TaskInfo* t, SeekWindow* w, int64_t globalByteOffset) {
  if (!t || !t->hasMeta || t->pieceLength <= 0 || t->numPieces <= 0) return;
  try {
    int p = static_cast<int>(globalByteOffset / t->pieceLength);
    if (p < 0) p = 0;
    if (p >= t->numPieces) p = t->numPieces - 1;
    int k = std::max(8, static_cast<int>((16 * 1024 * 1024) / t->pieceLength));
    int limit = std::min(t->numPieces, p + k);
    if (w != nullptr) {
      if (w->first >= 0) {
        for (int i = w->first; i < w->last; ++i) {
          if (i < p || i >= limit) t->handle.reset_piece_deadline(lt::piece_index_t(i));
        }
      }
      w->first = p;
      w->last = limit;
    }
    for (int i = p; i < limit; ++i) {
      t->handle.set_piece_deadline(lt::piece_index_t(i), 100 * (i - p));
    }
    static int lastLoggedP = -1;
    if (lastLoggedP != p) {
      lastLoggedP = p;
      LOGI("seek window id=%{public}d off=%{public}lld p=%{public}d..%{public}d plen=%{public}d",
           t->id, static_cast<long long>(globalByteOffset), p, limit - 1, t->pieceLength);
    }
  } catch (...) {}
}

void resetWindow(TaskInfo* t, SeekWindow* w) {
  if (!t || !w || w->first < 0) return;
  try {
    for (int i = w->first; i < w->last; ++i) {
      t->handle.reset_piece_deadline(lt::piece_index_t(i));
    }
  } catch (...) {}
  w->first = -1;
  w->last = -1;
}

void logWaitTimeoutLocked(TaskInfo* t, int64_t fileBase, int64_t start, int64_t len, int first, int last) {
  try {
    lt::torrent_status st = t->handle.status();
    std::string detail;
    int from = std::max(0, first - 2);
    int to = std::min(t->numPieces - 1, std::max(last + 2, first + 4));
    for (int p = from; p <= to; ++p) {
      bool have = false;
      int prio = -1;
      try {
        have = t->handle.have_piece(lt::piece_index_t(p));
        prio = static_cast<int>(static_cast<unsigned char>(t->handle.piece_priority(lt::piece_index_t(p))));
      } catch (...) {}
      detail += " p" + std::to_string(p) + ":" + (have ? "H" : "-") + "/" + std::to_string(prio);
    }
    std::string dq;
    try {
      std::vector<lt::partial_piece_info> q;
      t->handle.get_download_queue(q);
      for (const auto& pi : q) {
        dq += " q" + std::to_string(static_cast<int>(pi.piece_index)) + "("
            + std::to_string(pi.finished) + "/" + std::to_string(pi.requested) + "/"
            + std::to_string(pi.writing) + ")";
      }
    } catch (...) {}
    LOGW("HTTP wait timeout detail id=%{public}d base=%{public}lld fileOff=%{public}lld len=%{public}lld first=%{public}d last=%{public}d "
         "plen=%{public}d nPieces=%{public}d peers=%{public}d seeds=%{public}d rate=%{public}d "
         "done=%{public}lld wanted=%{public}lld seq=%{public}d paused=%{public}d%{public}s%{public}s",
         t->id, static_cast<long long>(fileBase), static_cast<long long>(start), static_cast<long long>(len), first, last,
         t->pieceLength, t->numPieces, t->peers, t->seeds, static_cast<int>(st.download_payload_rate),
         static_cast<long long>(st.total_done), static_cast<long long>(st.total_wanted_done),
         static_cast<int>((st.flags & lt::torrent_flags::sequential_download) != 0),
         static_cast<int>(st.paused), detail.c_str(), dq.c_str());
  } catch (...) {}
}

bool waitPiecesReady(TaskInfo* t, SeekWindow* win, int64_t fileBase, int64_t fileOff, int64_t len, int timeoutMs) {
  if (!t || !t->hasMeta || t->pieceLength <= 0 || t->numPieces <= 0 || len <= 0) return false;
  int64_t globalStart = fileBase + fileOff;
  int first = static_cast<int>(globalStart / t->pieceLength);
  int last = static_cast<int>((globalStart + len - 1) / t->pieceLength);
  if (first < 0 || last >= t->numPieces) return false;

  auto now = std::chrono::steady_clock::now();
  auto deadline = now + std::chrono::milliseconds(timeoutMs);
  std::unique_lock<std::mutex> lk(g_mutex);
  // 等待期间持续重设时间关键窗口，避免顺序下载游标不在当前请求区间时一直等不到分片
  auto rearm = now;
  while (g_running) {
    bool ready = true;
    for (int p = first; p <= last; ++p) {
      try {
        if (!t->handle.have_piece(lt::piece_index_t(p))) { ready = false; break; }
      } catch (...) { return false; }
    }
    if (ready) return true;
    auto tick = std::chrono::steady_clock::now();
    if (tick >= rearm) {
      scheduleWindow(t, win, globalStart);
      rearm = tick + std::chrono::milliseconds(1000);
    }
    if (g_pieceCv.wait_until(lk, std::min(deadline, rearm)) == std::cv_status::timeout) {
      if (std::chrono::steady_clock::now() >= deadline) {
        logWaitTimeoutLocked(t, fileBase, fileOff, len, first, last);
        return false;
      }
    }
  }
  return false;
}

void handleHttpConn(int fd) {
  timeval tv{20, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
  char buf[8192];
  SeekWindow connWin;
  std::shared_ptr<TaskInfo> winTask;
  for (int req = 0; req < 64 && g_httpRunning; ++req) {
    size_t used = 0;
    bool got = false;
    while (used < sizeof(buf) - 1) {
      ssize_t n = ::recv(fd, buf + used, sizeof(buf) - 1 - used, 0);
      if (n <= 0) break;
      used += static_cast<size_t>(n);
      buf[used] = '\0';
      if (std::strstr(buf, "\r\n\r\n") != nullptr) { got = true; break; }
    }
    if (!got) break;
    std::string raw(buf, used);
    size_t headEnd = raw.find("\r\n\r\n");
    std::string head = raw.substr(0, headEnd);
    std::istringstream ss(head);
    std::string method, path, version, line;
    ss >> method >> path >> version;
    std::string rangeHeader;
    while (std::getline(ss, line)) {
      if (!line.empty() && line.back() == '\r') line.pop_back();
      size_t colon = line.find(':');
      if (colon == std::string::npos) continue;
      std::string key = line.substr(0, colon);
      std::transform(key.begin(), key.end(), key.begin(),
                     [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
      if (key == "range") rangeHeader = trimStr(line.substr(colon + 1));
    }
    if (method != "GET" && method != "HEAD") {
      sendStatus(fd, 405, "Method Not Allowed", "Allow: GET, HEAD\r\n");
      break;
    }
    LOGI("HTTP %{public}s %{public}s range=%{public}s", method.c_str(), path.c_str(),
         rangeHeader.empty() ? "-" : rangeHeader.c_str());
    // 路径格式：/s/<token>/<taskId>/<fileIdx>
    std::vector<std::string> parts;
    size_t pos = 0;
    while (pos < path.size()) {
      size_t slash = path.find('/', pos);
      if (slash == std::string::npos) slash = path.size();
      std::string seg = path.substr(pos, slash - pos);
      if (!seg.empty()) parts.push_back(seg);
      pos = slash + 1;
    }
    std::shared_ptr<StreamInfo> stream;
    if (parts.size() >= 4 && parts[0] == "s") {
      int sid = -1;
      {
        std::lock_guard<std::mutex> lk(g_mutex);
        auto it = g_tokenToStream.find(parts[1]);
        if (it != g_tokenToStream.end()) sid = it->second;
        if (sid >= 0) {
          auto sit = g_streams.find(sid);
          if (sit != g_streams.end() && sit->second->active) stream = sit->second;
        }
      }
      if (stream && std::to_string(stream->taskId) == parts[2] &&
          std::to_string(stream->fileIdx) == parts[3]) {
        // ok
      } else {
        stream.reset();
      }
    }
    if (!stream) {
      sendStatus(fd, 403, "Forbidden", "Cache-Control: no-store\r\n");
      break;
    }
    std::shared_ptr<TaskInfo> task;
    std::string relPath;
    {
      std::lock_guard<std::mutex> lk(g_mutex);
      auto tit = g_tasks.find(stream->taskId);
      if (tit != g_tasks.end()) task = tit->second;
    }
    if (!task || !task->hasMeta) {
      sendStatus(fd, 503, "Service Unavailable", "Retry-After: 1\r\nCache-Control: no-store\r\n");
      break;
    }
    try {
      std::shared_ptr<const lt::torrent_info> ti = task->handle.torrent_file();
      if (!ti || stream->fileIdx < 0 || stream->fileIdx >= ti->files().num_files()) {
        sendStatus(fd, 404, "Not Found", "Cache-Control: no-store\r\n");
        break;
      }
      relPath = ti->files().file_path(lt::file_index_t(stream->fileIdx));
    } catch (...) {
      sendStatus(fd, 503, "Service Unavailable", "Retry-After: 1\r\n");
      break;
    }
    int64_t length = stream->length;
    int64_t start = 0, end = length - 1;
    if (length <= 0) {
      sendStatus(fd, 416, "Range Not Satisfiable", "Content-Range: bytes */0\r\n");
      break;
    }
    if (!parseRange(rangeHeader, length, start, end)) {
      char cr[128];
      std::snprintf(cr, sizeof(cr), "Content-Range: bytes */%lld\r\n", static_cast<long long>(length));
      sendStatus(fd, 416, "Range Not Satisfiable", std::string(cr) + "Cache-Control: no-store\r\n");
      break;
    }
    bool hasRange = !rangeHeader.empty();
    // 必须按客户端请求的区间返回完整长度：ffmpeg/mpv 用开放式 Range（bytes=N-）探测
    // 文件尾部（moov/cues）或顺序读取时，若把响应截断为固定 512KB，会被判为流提前结束
    // （Stream ends prematurely）导致 mpv 失败；这里在首段就绪先发响应头，其余分片
    // 就绪后持续续发，客户端断开或超时即结束连接。
    int64_t chunk = end - start + 1;
    char hdr[512];
    int hn = std::snprintf(hdr, sizeof(hdr),
      "HTTP/1.1 %d %s\r\n"
      "Content-Type: %s\r\n"
      "Content-Length: %lld\r\n"
      "Accept-Ranges: bytes\r\n"
      "Cache-Control: no-store\r\n"
      "Connection: keep-alive\r\n",
      hasRange ? 206 : 200, hasRange ? "Partial Content" : "OK",
      contentTypeFor(relPath).c_str(), static_cast<long long>(hasRange ? chunk : length));
    std::string resp(hdr, static_cast<size_t>(hn));
    if (hasRange) {
      std::snprintf(hdr, sizeof(hdr), "Content-Range: bytes %lld-%lld/%lld\r\n",
        static_cast<long long>(start), static_cast<long long>(end), static_cast<long long>(length));
      resp += hdr;
    }
    resp += "\r\n";
    if (method == "HEAD") {
      sendAll(fd, resp.data(), resp.size());
      continue;
    }
    std::string fullPath = task->savePath + "/" + relPath;
    int dataFd = ::open(fullPath.c_str(), O_RDONLY);
    if (dataFd < 0) {
      sendStatus(fd, 503, "Service Unavailable", "Retry-After: 1\r\n");
      break;
    }
    const int64_t MAX_SEND = 128 * 1024;
    // 注意：文件在种子全局字节流中的偏移必须取 stream->fileGlobalOffset（StreamInfo），
    // 不能取 TaskInfo（多文件种子中非 0 文件否则会错误地等待全局 0 号分片）
    const int64_t fileBase = stream->fileGlobalOffset;
    winTask = task;
    // 先给当前请求区间设置时间关键窗口，再等待首段就绪
    scheduleWindow(task.get(), &connWin, fileBase + start);
    LOGI("HTTP first-chunk wait id=%{public}d file=%{public}d base=%{public}lld start=%{public}lld end=%{public}lld total=%{public}lld",
         task->id, stream->fileIdx, static_cast<long long>(fileBase), static_cast<long long>(start),
         static_cast<long long>(end), static_cast<long long>(length));
    // 首段就绪后再发响应头，否则返回 503 + Retry-After 让客户端稍后重试
    if (!waitPiecesReady(task.get(), &connWin, fileBase, start, std::min(MAX_SEND, end - start + 1), PIECE_WAIT_TIMEOUT_MS)) {
      LOGW("HTTP first-chunk wait timeout start=%{public}lld len=%{public}lld",
           static_cast<long long>(start), static_cast<long long>(std::min(MAX_SEND, end - start + 1)));
      sendStatus(fd, 503, "Service Unavailable", "Retry-After: 1\r\nCache-Control: no-store\r\n");
      break;
    }
    LOGI("HTTP first-chunk ready id=%{public}d start=%{public}lld", task->id, static_cast<long long>(start));
    if (!sendAll(fd, resp.data(), resp.size())) { ::close(dataFd); break; }
    int64_t cur = start;
    bool ok = true;
    // 无 Range 时按总长度逐步等待分片并发送；有 Range 时仅发送受限区间
    while (cur <= end && ok) {
      int64_t want = std::min(MAX_SEND, end - cur + 1);
      if (!waitPiecesReady(task.get(), &connWin, fileBase, cur, want, PIECE_WAIT_TIMEOUT_MS)) {
        LOGW("HTTP wait timeout start=%{public}lld len=%{public}lld",
             static_cast<long long>(cur), static_cast<long long>(want));
        // 响应头已发出，不能再插入第二份 HTTP 状态行，直接断开让客户端重连
        ok = false;
        break;
      }
      scheduleWindow(task.get(), &connWin, fileBase + cur);
      std::vector<char> outBuf(static_cast<size_t>(want));
      int64_t done = 0;
      while (done < want && ok) {
        ssize_t got = ::pread(dataFd, outBuf.data() + done, static_cast<size_t>(want - done),
                              static_cast<off_t>(cur + done));
        if (got <= 0) { ok = false; break; }
        ok = sendAll(fd, outBuf.data() + done, static_cast<size_t>(got));
        done += got;
      }
      cur += done;
    }
    ::close(dataFd);
    if (!ok) break;
  }
  if (winTask && connWin.first >= 0) {
    std::lock_guard<std::mutex> lk(g_mutex);
    resetWindow(winTask.get(), &connWin);
  }
  ::close(fd);
}

void httpAcceptLoop() {
  while (g_httpRunning) {
    int fd = ::accept(g_httpFd, nullptr, nullptr);
    if (fd < 0) {
      if (!g_httpRunning) break;
      continue;
    }
    try {
      std::thread(handleHttpConn, fd).detach();
    } catch (...) {
      ::close(fd);
    }
  }
}

bool startHttpServer() {
  if (g_httpFd >= 0) return true;
  int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return false;
  int yes = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
    ::close(fd);
    return false;
  }
  sockaddr_in bound{};
  socklen_t len = sizeof(bound);
  if (::getsockname(fd, reinterpret_cast<sockaddr*>(&bound), &len) != 0) {
    ::close(fd);
    return false;
  }
  if (::listen(fd, 16) != 0) {
    ::close(fd);
    return false;
  }
  g_httpFd = fd;
  g_httpPort = ntohs(bound.sin_port);
  g_httpRunning = true;
  for (int i = 0; i < 4; ++i) g_httpThreads.emplace_back(httpAcceptLoop);
  LOGI("HTTP Range server listening 127.0.0.1:%{public}d", g_httpPort);
  return true;
}

// ---------------- 会话与告警 ----------------

int pickListenPort() {
  static const int ports[] = {6881, 51413, 16881, 40000};
  for (int p : ports) {
    int fd = ::socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) continue;
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(static_cast<uint16_t>(p));
    int r = ::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr));
    ::close(fd);
    if (r == 0) return p;
  }
  return 0;  // 临时端口
}

bool initSession(const std::string& saveDir) {
  std::lock_guard<std::mutex> lk(g_mutex);
  if (g_session) return true;
  g_saveDir = saveDir;
  g_localIp = detectLocalIp();
  int port = pickListenPort();
  std::string ifaces = g_localIp.empty()
    ? ("0.0.0.0:" + std::to_string(port))
    : (g_localIp + ":" + std::to_string(port));

  lt::settings_pack pack;
  pack.set_bool(lt::settings_pack::enable_ip_notifier, false);
  pack.set_bool(lt::settings_pack::enable_dht, true);
  pack.set_bool(lt::settings_pack::enable_lsd, false);
  pack.set_bool(lt::settings_pack::enable_upnp, false);
  pack.set_bool(lt::settings_pack::enable_natpmp, false);
  pack.set_bool(lt::settings_pack::announce_to_all_trackers, true);
  pack.set_bool(lt::settings_pack::announce_to_all_tiers, true);
  pack.set_int(lt::settings_pack::active_downloads, 4);
  pack.set_int(lt::settings_pack::alert_queue_size, 2000);
  pack.set_int(lt::settings_pack::peer_connect_timeout, 5);
  pack.set_int(lt::settings_pack::connection_speed, 40);
  pack.set_bool(lt::settings_pack::enable_outgoing_utp, true);
  pack.set_bool(lt::settings_pack::enable_incoming_utp, true);
  pack.set_str(lt::settings_pack::listen_interfaces, ifaces);
  // 不强绑 outgoing_interfaces： cellular 网络下由系统默认路由选择出口，
  // 强制绑定单一本地 IP 会降低 uTP/TCP 到 peer 的建连成功率。
  pack.set_str(lt::settings_pack::dht_bootstrap_nodes, dhtBootstrap());
  pack.set_int(lt::settings_pack::alert_mask, static_cast<int>(static_cast<unsigned int>(
      lt::alert_category::error | lt::alert_category::status |
      lt::alert_category::storage | lt::alert_category::tracker |
      lt::alert_category::connect | lt::alert_category::dht |
      lt::alert_category::session_log |
      lt::alert_category::piece_progress)));

  try {
    g_session = std::make_unique<lt::session>(pack);
    g_sandboxHealed = false;
    g_running = true;
    g_alertThread = std::thread([]() {
      auto nextAutoSave = std::chrono::steady_clock::now() + std::chrono::seconds(8);
      while (g_running) {
        std::vector<lt::alert*> alerts;
        if (g_session) g_session->pop_alerts(&alerts);
        bool woke = false;
        for (lt::alert* a : alerts) {
          if (!a) continue;
          std::string msg = a->message();
          if (msg.size() > 400) msg = msg.substr(0, 400);
          if (auto* sa = lt::alert_cast<lt::session_error_alert>(a)) {
            LOGW("session_error_alert: %{public}s", msg.c_str());
            std::lock_guard<std::mutex> lk(g_mutex);
            pushAlert("session_error: " + msg);
            if (g_session && !g_session->is_listening() && !g_sandboxHealed) {
              g_sandboxHealed = true;
              try {
                g_session->resume();
                lt::settings_pack sp;
                sp.set_bool(lt::settings_pack::proxy_peer_connections, true);
                g_session->apply_settings(sp);
                LOGI("sandbox self-heal applied");
                pushAlert("sandbox self-heal applied");
              } catch (...) {}
            }
          } else if (lt::alert_cast<lt::log_alert>(a) != nullptr) {
            std::lock_guard<std::mutex> lk(g_mutex);
            pushSessionLog(msg);
          } else if (auto* pa = lt::alert_cast<lt::piece_finished_alert>(a)) {
            woke = true;
          } else if (auto* ta = lt::alert_cast<lt::tracker_error_alert>(a)) {
            std::lock_guard<std::mutex> lk(g_mutex);
            pushAlert("tracker_error: " + msg);
            for (auto& kv : g_tasks) {
              if (kv.second->handle == ta->handle) kv.second->trkErr = msg;
            }
          } else if (auto* tra = lt::alert_cast<lt::tracker_reply_alert>(a)) {
            std::lock_guard<std::mutex> lk(g_mutex);
            for (auto& kv : g_tasks) {
              if (kv.second->handle == tra->handle) {
                kv.second->trkOk = true;
                kv.second->trkErr.clear();
              }
            }
          } else if (auto* sra = lt::alert_cast<lt::save_resume_data_alert>(a)) {
            std::lock_guard<std::mutex> lk(g_mutex);
            persistResumeDataLocked(sra->params);
          } else if (auto* mra = lt::alert_cast<lt::metadata_received_alert>(a)) {
            std::lock_guard<std::mutex> lk(g_mutex);
            pushAlert(msg);
            for (auto& kv : g_tasks) {
              if (kv.second->handle == mra->handle) {
                kv.second->lastResumeSaveReq = std::chrono::steady_clock::time_point();
                requestSaveResumeLocked(kv.second.get());
                break;
              }
            }
          } else if (lt::alert_cast<lt::listen_succeeded_alert>(a) != nullptr ||
                     lt::alert_cast<lt::listen_failed_alert>(a) != nullptr ||
                     lt::alert_cast<lt::session_stats_alert>(a) != nullptr) {
            std::lock_guard<std::mutex> lk(g_mutex);
            pushAlert(msg);
          }
        }
        if (woke) g_pieceCv.notify_all();
        auto now = std::chrono::steady_clock::now();
        if (now >= nextAutoSave) {
          nextAutoSave = now + std::chrono::seconds(8);
          std::lock_guard<std::mutex> lk(g_mutex);
          for (auto& kv : g_tasks) {
            if (kv.second && kv.second->hasMeta) requestSaveResumeLocked(kv.second.get());
          }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
      }
    });
    LOGI("session init ok, ip=%{public}s, port=%{public}d, ifaces=%{public}s",
         g_localIp.c_str(), port, ifaces.c_str());
    return true;
  } catch (const std::exception& e) {
    LOGE("session init failed: %{public}s", e.what());
    g_session.reset();
    return false;
  }
}

void refreshTaskStatusLocked(TaskInfo* t) {
  static int traceCount = 0;
  const bool trace = traceCount < 2;
  if (trace) ++traceCount;
  try {
    if (trace) LOGI("refreshTaskStatusLocked: status() id=%{public}d", t->id);
    lt::torrent_status st = t->handle.status();
    if (trace) LOGI("refreshTaskStatusLocked: status ok hasMeta=%{public}d", st.has_metadata ? 1 : 0);
    t->name = st.name;
    t->hasMeta = st.has_metadata;
    t->total = st.total_wanted > 0 ? st.total_wanted : st.total;
    t->done = st.total_wanted_done > 0 ? st.total_wanted_done : st.total_done;
    t->downRate = st.download_payload_rate;
    t->peers = st.num_peers;
    t->seeds = st.num_seeds;
    if (st.errc) t->lastErr = st.errc.message();
    if (st.has_metadata) {
      std::shared_ptr<const lt::torrent_info> ti = t->handle.torrent_file();
      if (ti) {
        t->pieceLength = ti->piece_length();
        t->numPieces = ti->num_pieces();
        t->fileOffsets.clear();
        int64_t off = 0;
        for (int i = 0; i < ti->files().num_files(); ++i) {
          t->fileOffsets.push_back(off);
          off += ti->files().file_size(lt::file_index_t(i));
        }
      }
    }
    // 元数据未就绪或当前 0 个对端（如边下边播中途掉线）时，每 15 秒强制重新宣告以重新发现 Peers
    const bool needPeers = !t->hasMeta || t->peers == 0;
    if (!static_cast<bool>(st.flags & lt::torrent_flags::paused) && needPeers) {
      auto now = std::chrono::steady_clock::now();
      if (now - t->lastForceReannounce >= std::chrono::seconds(15)) {
        t->lastForceReannounce = now;
        if (trace) LOGI("refreshTaskStatusLocked: force_reannounce id=%{public}d", t->id);
        t->handle.force_reannounce(0, -1);
        if (trace) LOGI("refreshTaskStatusLocked: force_dht_announce id=%{public}d", t->id);
        t->handle.force_dht_announce();
        if (trace) LOGI("refreshTaskStatusLocked: reannounce done id=%{public}d", t->id);
      }
    }
  } catch (...) {}
  if (trace) LOGI("refreshTaskStatusLocked: done id=%{public}d", t->id);
}

// ---------------- NAPI 辅助 ----------------

bool argString(napi_env env, napi_callback_info info, size_t idx, std::string& out) {
  size_t argc = 8;
  napi_value argv[8] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok) return false;
  if (idx >= argc) return false;
  size_t len = 0;
  if (napi_get_value_string_utf8(env, argv[idx], nullptr, 0, &len) != napi_ok) return false;
  out.resize(len + 1);
  if (len > 0) {
    if (napi_get_value_string_utf8(env, argv[idx], &out[0], len + 1, &len) != napi_ok) return false;
    out.resize(len);
  } else {
    out.clear();
  }
  return true;
}

bool argInt(napi_env env, napi_callback_info info, size_t idx, int& out) {
  size_t argc = 8;
  napi_value argv[8] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok) return false;
  if (idx >= argc) return false;
  int32_t v = 0;
  if (napi_get_value_int32(env, argv[idx], &v) != napi_ok) return false;
  out = static_cast<int>(v);
  return true;
}

bool argBool(napi_env env, napi_callback_info info, size_t idx, bool& out) {
  size_t argc = 8;
  napi_value argv[8] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok) return false;
  if (idx >= argc) return false;
  bool v = false;
  if (napi_get_value_bool(env, argv[idx], &v) != napi_ok) return false;
  out = v;
  return true;
}

napi_value retBool(napi_env env, bool v) {
  napi_value out = nullptr;
  napi_get_boolean(env, v, &out);
  return out;
}

napi_value retInt(napi_env env, int v) {
  napi_value out = nullptr;
  napi_create_int32(env, v, &out);
  return out;
}

napi_value retStr(napi_env env, const std::string& s) {
  napi_value out = nullptr;
  napi_create_string_utf8(env, s.c_str(), s.size(), &out);
  return out;
}

bool argIntArray(napi_env env, napi_callback_info info, size_t idx, std::vector<int>& out) {
  size_t argc = 8;
  napi_value argv[8] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok) return false;
  if (idx >= argc) return false;
  uint32_t len = 0;
  if (napi_get_array_length(env, argv[idx], &len) != napi_ok) return false;
  out.clear();
  for (uint32_t i = 0; i < len; ++i) {
    napi_value el = nullptr;
    int32_t v = 0;
    if (napi_get_element(env, argv[idx], i, &el) != napi_ok) return false;
    if (napi_get_value_int32(env, el, &v) != napi_ok) return false;
    out.push_back(static_cast<int>(v));
  }
  return true;
}

int addParamsLocked(lt::add_torrent_params atp, const std::string& savePath, bool startPaused = false) {
  atp.save_path = savePath;
  if (startPaused) {
    // 恢复的历史任务强制暂停：清除 auto_managed 并置 paused，避免队列管理器自动开跑
    atp.flags &= ~lt::torrent_flags::auto_managed;
    atp.flags |= lt::torrent_flags::paused;
    atp.flags |= lt::torrent_flags::override_resume_data;
  } else {
    atp.flags |= lt::torrent_flags::auto_managed;
    atp.flags &= ~lt::torrent_flags::paused;
  }
  // 合并且去重：优先使用每日更新的活跃 tracker，再补内置公共 tracker；
  // 磁力自带 tracker 往往已失效或全是 UDP，这里始终并入可用入口。
  {
    auto appendTracker = [&atp](const std::string& url) {
      if (!url.empty() && std::find(atp.trackers.begin(), atp.trackers.end(), url) == atp.trackers.end()) {
        atp.trackers.push_back(url);
      }
    };
    for (const auto& url : g_customTrackers) {
      appendTracker(url);
    }
    std::string t = trackerList();
    size_t p = 0;
    while (p < t.size()) {
      size_t comma = t.find(',', p);
      if (comma == std::string::npos) comma = t.size();
      appendTracker(t.substr(p, comma - p));
      p = comma + 1;
    }
  }
  lt::error_code ec;
  LOGI("addParamsLocked: calling add_torrent savePath=%{public}s", savePath.c_str());
  lt::torrent_handle h = g_session->add_torrent(atp, ec);
  if (ec || !h.is_valid()) {
    LOGE("add_torrent failed: %{public}s", ec.message().c_str());
    return -1;
  }
  LOGI("addParamsLocked: add_torrent ok, computing hash");
  std::string hash = toHexHash(h.info_hash());
  auto existing = g_hashToTask.find(hash);
  if (existing != g_hashToTask.end()) {
    LOGI("duplicate task info_hash=%{public}s", hash.c_str());
    return existing->second;
  }
  int id = g_nextTaskId++;
  auto t = std::make_unique<TaskInfo>();
  t->id = id;
  t->handle = h;
  t->infoHash = hash;
  t->savePath = savePath;
  t->lastForceReannounce = std::chrono::steady_clock::now() - std::chrono::seconds(15);
  g_tasks[id] = std::move(t);
  g_hashToTask[hash] = id;
  LOGI("add task id=%{public}d info_hash=%{public}s", id, hash.c_str());
  pushAlert("add task id=" + std::to_string(id) + " hash=" + hash);
  LOGI("addParamsLocked: done id=%{public}d", id);
  return id;
}

// ---------------- NAPI 导出函数 ----------------

napi_value NapiInit(napi_env env, napi_callback_info info) {
  std::string saveDir;
  if (!argString(env, info, 0, saveDir) || saveDir.empty()) return retBool(env, false);
  if (!initSession(saveDir)) return retBool(env, false);
  std::lock_guard<std::mutex> lk(g_mutex);
  if (!startHttpServer()) {
    LOGW("HTTP server start failed");
  }
  return retBool(env, true);
}

napi_value NapiAddMagnet(napi_env env, napi_callback_info info) {
  std::string uri;
  if (!argString(env, info, 0, uri) || uri.empty()) return retInt(env, -1);
  // 日志只记 info_hash，不记录完整磁力 URI（防 tracker passkey 泄露）
  lt::error_code ec;
  lt::add_torrent_params atp = lt::parse_magnet_uri(uri, ec);
  if (ec) {
    LOGW("parse_magnet_uri failed: %{public}s", ec.message().c_str());
    return retInt(env, -1);
  }
  std::lock_guard<std::mutex> lk(g_mutex);
  if (!g_session) return retInt(env, -1);
  const int id = addParamsLocked(atp, g_saveDir);
  if (id > 0) {
    const std::string hash = toHexHash(atp.info_hashes.get_best());
    persistMagnetSourceLocked(hash, uri);
  }
  return retInt(env, id);
}

napi_value NapiAddTorrentBuffer(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 1) {
    return retInt(env, -1);
  }
  void* data = nullptr;
  size_t len = 0;
  napi_typedarray_type type;
  if (napi_get_typedarray_info(env, argv[0], &type, &len, &data, nullptr, nullptr) != napi_ok ||
      !data || len == 0) {
    return retInt(env, -1);
  }
  lt::error_code ec;
  lt::add_torrent_params atp;
  try {
    atp = lt::load_torrent_buffer(
        std::vector<char>(static_cast<char*>(data), static_cast<char*>(data) + len));
  } catch (...) {
    return retInt(env, -1);
  }
  std::lock_guard<std::mutex> lk(g_mutex);
  if (!g_session) return retInt(env, -1);
  const int id = addParamsLocked(atp, g_saveDir);
  if (id > 0 && !g_saveDir.empty()) {
    try {
      const std::string hash = toHexHash(atp.info_hashes.get_best());
      if (hash.size() == 40) {
        std::string metaDir = g_saveDir + "/meta";
        ::mkdir(metaDir.c_str(), 0755);
        std::string path = metaDir + "/" + hash + ".torrent";
        if (::access(path.c_str(), F_OK) != 0) {
          writeFileAll(path, std::vector<char>(static_cast<char*>(data), static_cast<char*>(data) + len));
        }
      }
    } catch (...) {}
  }
  return retInt(env, id);
}

napi_value NapiListFiles(napi_env env, napi_callback_info info) {
  int taskId = -1;
  argInt(env, info, 0, taskId);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retStr(env, "{\"ok\":false,\"hasMeta\":false,\"count\":0,\"files\":[]}");
  TaskInfo* t = it->second.get();
  refreshTaskStatusLocked(t);
  std::string out = "{\"ok\":true,\"hasMeta\":";
  out += t->hasMeta ? "true" : "false";
  out += ",\"count\":0,\"files\":[";
  if (t->hasMeta) {
    try {
      std::shared_ptr<const lt::torrent_info> ti = t->handle.torrent_file();
      if (ti) {
        int n = ti->files().num_files();
        out = "{\"ok\":true,\"hasMeta\":true,\"count\":" + std::to_string(n) + ",\"files\":[";
        int64_t off = 0;
        for (int i = 0; i < n; ++i) {
          std::string path = ti->files().file_path(lt::file_index_t(i));
          int64_t size = ti->files().file_size(lt::file_index_t(i));
          if (i > 0) out += ",";
          out += "{\"index\":" + std::to_string(i) +
                 ",\"path\":\"" + jsonEscape(path) + "\"" +
                 ",\"size\":" + std::to_string(size) +
                 ",\"offset\":" + std::to_string(off) + "}";
          off += size;
        }
      }
    } catch (...) {}
  }
  out += "]}";
  return retStr(env, out);
}

napi_value NapiSetFilePriority(napi_env env, napi_callback_info info) {
  int taskId = -1, prio = 1;
  std::vector<int> idxs;
  if (!argInt(env, info, 0, taskId) || !argIntArray(env, info, 1, idxs) ||
      !argInt(env, info, 2, prio)) {
    return retBool(env, false);
  }
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end() || !it->second->hasMeta) return retBool(env, false);
  try {
    std::shared_ptr<const lt::torrent_info> ti = it->second->handle.torrent_file();
    if (!ti) return retBool(env, false);
    lt::download_priority_t dp = static_cast<lt::download_priority_t>(std::max(0, std::min(7, prio)));
    std::vector<lt::download_priority_t> all(ti->files().num_files(), lt::download_priority_t(0));
    if (prio > 0) {
      for (int idx : idxs) {
        if (idx >= 0 && idx < static_cast<int>(all.size())) all[idx] = dp;
      }
    }
    for (int i = 0; i < static_cast<int>(all.size()); ++i) {
      it->second->handle.file_priority(lt::file_index_t(i), all[i]);
    }
    LOGI("setFilePriority id=%{public}d prio=%{public}d nFiles=%{public}d idx0=%{public}d",
         taskId, prio, static_cast<int>(all.size()), idxs.empty() ? -1 : idxs[0]);
    requestSaveResumeLocked(it->second.get());
    return retBool(env, true);
  } catch (...) { return retBool(env, false); }
}

napi_value NapiSetSequential(napi_env env, napi_callback_info info) {
  int taskId = -1;
  bool on = true;
  if (!argInt(env, info, 0, taskId) || !argBool(env, info, 1, on)) return retBool(env, false);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retBool(env, false);
  try {
    if (on) it->second->handle.set_flags(lt::torrent_flags::sequential_download);
    else it->second->handle.unset_flags(lt::torrent_flags::sequential_download);
    requestSaveResumeLocked(it->second.get());
    return retBool(env, true);
  } catch (...) { return retBool(env, false); }
}

napi_value NapiOpenStream(napi_env env, napi_callback_info info) {
  int taskId = -1, fileIdx = -1;
  if (!argInt(env, info, 0, taskId) || !argInt(env, info, 1, fileIdx)) {
    return retStr(env, "{\"ok\":false}");
  }
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end() || !g_session || g_httpPort <= 0) return retStr(env, "{\"ok\":false}");
  TaskInfo* t = it->second.get();
  refreshTaskStatusLocked(t);
  if (!t->hasMeta) return retStr(env, "{\"ok\":false,\"hasMeta\":false}");
  try {
    std::shared_ptr<const lt::torrent_info> ti = t->handle.torrent_file();
    if (!ti || fileIdx < 0 || fileIdx >= ti->files().num_files()) return retStr(env, "{\"ok\":false}");
    std::string token = randomHex(16);
    int sid = g_nextStreamId++;
    auto s = std::make_shared<StreamInfo>();
    s->id = sid;
    s->taskId = taskId;
    s->fileIdx = fileIdx;
    s->token = token;
    s->length = ti->files().file_size(lt::file_index_t(fileIdx));
    int64_t baseOff = 0;
    if (fileIdx < static_cast<int>(t->fileOffsets.size())) {
      baseOff = t->fileOffsets[fileIdx];
    } else {
      for (int i = 0; i < fileIdx; ++i) baseOff += ti->files().file_size(lt::file_index_t(i));
    }
    s->fileGlobalOffset = baseOff;
    g_streams[sid] = s;
    g_tokenToStream[token] = sid;
    t->handle.set_flags(lt::torrent_flags::sequential_download);
    scheduleWindow(t, nullptr, s->fileGlobalOffset);
    requestSaveResumeLocked(t);
    std::string url = "http://127.0.0.1:" + std::to_string(g_httpPort) +
        "/s/" + token + "/" + std::to_string(taskId) + "/" + std::to_string(fileIdx);
    LOGI("openStream id=%{public}d file=%{public}d size=%{public}lld globalOff=%{public}lld plen=%{public}d nPieces=%{public}d",
         taskId, fileIdx, static_cast<long long>(s->length), static_cast<long long>(s->fileGlobalOffset),
         t->pieceLength, t->numPieces);
    return retStr(env, "{\"ok\":true,\"streamId\":" + std::to_string(sid) +
        ",\"url\":\"" + url + "\",\"length\":" + std::to_string(s->length) + "}");
  } catch (...) {
    return retStr(env, "{\"ok\":false}");
  }
}

napi_value NapiCloseStream(napi_env env, napi_callback_info info) {
  int sid = -1;
  if (!argInt(env, info, 0, sid)) return retBool(env, false);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_streams.find(sid);
  if (it == g_streams.end()) return retBool(env, false);
  g_tokenToStream.erase(it->second->token);
  it->second->active = false;
  g_streams.erase(it);
  return retBool(env, true);
}

napi_value NapiSetSeekWindow(napi_env env, napi_callback_info info) {
  int taskId = -1, fileIdx = -1, byteOffset = 0;
  if (!argInt(env, info, 0, taskId) || !argInt(env, info, 1, fileIdx) ||
      !argInt(env, info, 2, byteOffset)) {
    return retBool(env, false);
  }
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retBool(env, false);
  int64_t base = (fileIdx >= 0 && fileIdx < static_cast<int>(it->second->fileOffsets.size()))
      ? it->second->fileOffsets[fileIdx] : 0;
  scheduleWindow(it->second.get(), nullptr, base + byteOffset);
  return retBool(env, true);
}

napi_value NapiPause(napi_env env, napi_callback_info info) {
  int taskId = -1;
  if (!argInt(env, info, 0, taskId)) return retBool(env, false);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retBool(env, false);
    try { it->second->handle.pause(); requestSaveResumeLocked(it->second.get()); return retBool(env, true); }
  catch (...) { return retBool(env, false); }
}

napi_value NapiResume(napi_env env, napi_callback_info info) {
  int taskId = -1;
  if (!argInt(env, info, 0, taskId)) return retBool(env, false);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retBool(env, false);
  try {
    // 恢复历史任务曾强制暂停（无 auto_managed），用户点击开始后恢复队列托管
    it->second->handle.set_flags(lt::torrent_flags::auto_managed);
    it->second->handle.resume();
    requestSaveResumeLocked(it->second.get());
    return retBool(env, true);
  } catch (...) { return retBool(env, false); }
}

napi_value NapiRemove(napi_env env, napi_callback_info info) {
  int taskId = -1;
  bool deleteFiles = false;
  argInt(env, info, 0, taskId);
  argBool(env, info, 1, deleteFiles);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retBool(env, false);
  try {
    lt::remove_flags_t f = deleteFiles ? lt::session_handle::delete_files : lt::remove_flags_t(0);
    std::string hash = it->second->infoHash;
    g_session->remove_torrent(it->second->handle, f);
    g_hashToTask.erase(hash);
    // 移除任务时清理持久化的元数据、来源标记与 fastresume，避免重启后“复活”
    if (!g_saveDir.empty() && hash.size() == 40) {
      ::unlink((g_saveDir + "/meta/" + hash + ".torrent").c_str());
      ::unlink((g_saveDir + "/meta/" + hash + ".magnet").c_str());
      ::unlink((g_saveDir + "/resume/" + hash + ".resume").c_str());
    }
    for (auto sit = g_streams.begin(); sit != g_streams.end();) {
      if (sit->second->taskId == taskId) {
        g_tokenToStream.erase(sit->second->token);
        sit->second->active = false;
        sit = g_streams.erase(sit);
      } else ++sit;
    }
    g_tasks.erase(it);
    return retBool(env, true);
  } catch (...) { return retBool(env, false); }
}

napi_value NapiSaveResume(napi_env env, napi_callback_info info) {
  int taskId = -1;
  if (!argInt(env, info, 0, taskId)) return retBool(env, false);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retBool(env, false);
  try {
    it->second->handle.save_resume_data(lt::torrent_handle::save_info_dict);
    return retBool(env, true);
  } catch (...) { return retBool(env, false); }
}

napi_value NapiRestoreTasks(napi_env env, napi_callback_info info) {
  (void)info;
  std::lock_guard<std::mutex> lk(g_mutex);
  if (!g_session) return retInt(env, 0);
  std::string metaDir = g_saveDir + "/meta";
  std::string resumeDir = g_saveDir + "/resume";
  DIR* dir = ::opendir(metaDir.c_str());
  if (dir == nullptr) return retInt(env, 0);
  // 每个 info_hash 优先使用 .torrent（元数据已就绪），否则退回 .magnet 来源重新拉取元数据
  std::map<std::string, std::pair<std::string, std::string>> sources;
  struct dirent* ent = nullptr;
  while ((ent = ::readdir(dir)) != nullptr) {
    std::string name = ent->d_name;
    std::string hash;
    bool isTorrent = false;
    if (name.size() >= 8 && name.compare(name.size() - 8, 8, ".torrent") == 0) {
      hash = name.substr(0, name.size() - 8);
      isTorrent = true;
    } else if (name.size() >= 7 && name.compare(name.size() - 7, 7, ".magnet") == 0) {
      hash = name.substr(0, name.size() - 7);
    } else {
      continue;
    }
    if (hash.size() != 40) continue;
    auto it = sources.find(hash);
    if (it == sources.end()) {
      it = sources.emplace(hash, std::make_pair(std::string(), std::string())).first;
    }
    if (isTorrent) it->second.first = name;
    else it->second.second = name;
  }
  ::closedir(dir);
  int restored = 0;
  for (auto& kv : sources) {
    const std::string& hash = kv.first;
    try {
      lt::add_torrent_params atp;
      bool have = false;
      if (!kv.second.first.empty()) {
        try {
          atp = lt::load_torrent_file(metaDir + "/" + kv.second.first);
          have = true;
        } catch (...) {
          have = false;
        }
      }
      if (!have && !kv.second.second.empty()) {
        std::vector<char> uriBuf;
        if (readFileAll(metaDir + "/" + kv.second.second, uriBuf) && !uriBuf.empty()) {
          lt::error_code mec;
          atp = lt::parse_magnet_uri(std::string(uriBuf.begin(), uriBuf.end()), mec);
          have = !mec;
        }
      }
      if (!have) continue;
      std::vector<char> resumeBuf;
      if (readFileAll(resumeDir + "/" + hash + ".resume", resumeBuf) && !resumeBuf.empty()) {
        atp.resume_data = resumeBuf;
      }
      // 启动恢复一律暂停：不自动下载，等用户进入磁力页点击播放/开始后再恢复传输
      const int id = addParamsLocked(atp, g_saveDir, true);
      if (id > 0) {
        try { g_tasks[id]->handle.unset_flags(lt::torrent_flags::auto_managed); } catch (...) {}
        try { g_tasks[id]->handle.pause(); } catch (...) {}
        restored++;
      }
    } catch (...) {}
  }
  if (restored > 0) pushAlert("restored tasks=" + std::to_string(restored));
  return retInt(env, restored);
}

napi_value NapiPoll(napi_env env, napi_callback_info info) {
  (void)env; (void)info;
  std::string out = "{\"tasks\":[";
  bool first = true;
  std::lock_guard<std::mutex> lk(g_mutex);
  for (auto& kv : g_tasks) {
    TaskInfo* t = kv.second.get();
    refreshTaskStatusLocked(t);
    if (!first) out += ",";
    first = false;
    try {
      lt::torrent_status st = t->handle.status();
      out += "{\"id\":" + std::to_string(t->id) +
        ",\"infoHash\":\"" + t->infoHash + "\"" +
        ",\"name\":\"" + jsonEscape(t->name) + "\"" +
        ",\"state\":" + std::to_string(static_cast<int>(st.state)) +
        ",\"paused\":" + (st.flags & lt::torrent_flags::paused ? "true" : "false") +
        ",\"hasMeta\":" + (t->hasMeta ? "true" : "false") +
        ",\"done\":" + std::to_string(t->done) +
        ",\"total\":" + std::to_string(t->total) +
        ",\"downRate\":" + std::to_string(t->downRate) +
        ",\"peers\":" + std::to_string(t->peers) +
        ",\"seeds\":" + std::to_string(t->seeds) +
        ",\"trkOk\":" + (t->trkOk ? "true" : "false") +
        ",\"trkErr\":\"" + jsonEscape(t->trkErr) + "\"" +
        ",\"lastErr\":\"" + jsonEscape(t->lastErr) + "\"}";
    } catch (...) {}
  }
  out += "]}";
  return retStr(env, out);
}

void runNetCheckProbe() {
  int lis = 0, paused = 0, healed = 0, port = 0;
  size_t taskCount = 0;
  std::string ip;
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    lis = (g_session && g_session->is_listening()) ? 1 : 0;
    paused = (g_session && g_session->is_paused()) ? 1 : 0;
    ip = g_localIp;
    healed = g_sandboxHealed ? 1 : 0;
    taskCount = g_tasks.size();
    port = g_httpPort;
  }
  if (ip.empty()) ip = detectLocalIp();
  int r443 = probeTcp443();
  int rBind = probeBind();
  int rDns = probeDns();
  int r80 = probeTcpPort("223.5.5.5", 80, 2);
  int r6969 = probeTcpPort("bttracker.debian.org", 6969, 3);
  int rIp = probeTcpPort("130.239.18.158", 6969, 3);
  int r1337 = probeTcpPort("tracker.opentrackr.org", 1337, 3);
  char buf[512];
  std::snprintf(buf, sizeof(buf),
    "tcp443=%d;bind=%d;dns=%d;p80=%d;trk6969=%d;trkip=%d;trk1337=%d;lis=%d;ip=%s;paused=%d;port=%d;healed=%d;tasks=%zu",
    r443, rBind, rDns, r80, r6969, rIp, r1337, lis, ip.c_str(), paused,
    port, healed, taskCount);
  {
    std::lock_guard<std::mutex> lk(g_netMutex);
    g_netCache = buf;
    g_netProbeAt = std::chrono::steady_clock::now();
  }
  g_netProbing.store(false);
}

napi_value NapiNetCheck(napi_env env, napi_callback_info info) {
  (void)info;
  std::string out = "pending";
  bool start = false;
  {
    std::lock_guard<std::mutex> lk(g_netMutex);
    if (g_netProbing.load()) {
      out = "pending";
    } else if (g_netCache.empty()
        || std::chrono::steady_clock::now() - g_netProbeAt > std::chrono::seconds(8)) {
      g_netProbing.store(true);
      start = true;
      out = "pending";
    } else {
      out = g_netCache;
    }
  }
  if (start) {
    try {
      std::thread(runNetCheckProbe).detach();
    } catch (...) {
      g_netProbing.store(false);
      out = "pending";
    }
  }
  return retStr(env, out);
}

napi_value NapiExportLog(napi_env env, napi_callback_info info) {
  std::string path;
  if (!argString(env, info, 0, path) || path.empty()) return retStr(env, "");
  std::string out;
  std::lock_guard<std::mutex> lk(g_mutex);
  out += "=== MagnetNapi diagnostics ===\n";
  out += "saveDir=" + g_saveDir + "\nip=" + g_localIp + "\nhttpPort=" +
         std::to_string(g_httpPort) + "\n";
  out += "=== Tasks ===\n";
  for (auto& kv : g_tasks) {
    TaskInfo* t = kv.second.get();
    out += "task=" + std::to_string(t->id) + " hash=" + t->infoHash +
           " name=" + t->name + " hasMeta=" + (t->hasMeta ? "1" : "0") +
           " total=" + std::to_string(t->total) + " done=" + std::to_string(t->done) +
           " peers=" + std::to_string(t->peers) + " err=" + t->lastErr + "\n";
  }
  out += "=== Alerts ===\n";
  for (const auto& s : g_alerts) out += s + "\n";
  out += "=== Session logs ===\n";
  for (const auto& s : g_sessionLogs) out += s + "\n";
  // 同步输出一份精简摘要到 hilog，便于真机排查（不记录磁力 URI）
  LOGI("DIAG alerts=%zu sessionLogs=%zu", g_alerts.size(), g_sessionLogs.size());
  int shown = 0;
  for (const auto& s : g_sessionLogs) {
    if (shown++ >= 40) break;
    LOGI("DIAG_LOG %{public}s", s.c_str());
  }
  shown = 0;
  for (const auto& s : g_alerts) {
    if (shown++ >= 12) break;
    LOGI("DIAG_ALERT %{public}s", s.c_str());
  }
  int fd = ::open(path.c_str(), O_CREAT | O_WRONLY | O_TRUNC, 0644);
  if (fd >= 0) {
    (void)::write(fd, out.data(), out.size());
    ::close(fd);
  }
  return retStr(env, out);
}

napi_value NapiSetTrackers(napi_env env, napi_callback_info info) {
  std::string raw;
  if (!argString(env, info, 0, raw)) return retInt(env, 0);
  std::vector<std::string> parsed;
  const size_t MAX_CUSTOM_TRACKERS = 200;
  size_t p = 0;
  while (p < raw.size() && parsed.size() < MAX_CUSTOM_TRACKERS) {
    size_t e = raw.find_first_of("\r\n, \t;", p);
    if (e == std::string::npos) e = raw.size();
    std::string url = raw.substr(p, e - p);
    p = e + 1;
    if (url.size() < 10 || url.size() > 512 || url[0] == '#') continue;
    // 只保留 libtorrent 支持且可校验的 udp/http/https tracker
    std::string low = url.substr(0, std::min<size_t>(url.size(), 8));
    for (char& c : low) c = static_cast<char>(::tolower(static_cast<unsigned char>(c)));
    const bool schemeOk = low.rfind("udp://", 0) == 0 || low.rfind("http://", 0) == 0 ||
        low.rfind("https://", 0) == 0;
    if (!schemeOk) continue;
    bool charsOk = true;
    for (char c : url) {
      unsigned char uc = static_cast<unsigned char>(c);
      if (uc <= 0x20 || uc >= 0x7f) { charsOk = false; break; }
    }
    if (!charsOk) continue;
    if (std::find(parsed.begin(), parsed.end(), url) == parsed.end()) {
      parsed.push_back(url);
    }
  }
  std::lock_guard<std::mutex> lk(g_mutex);
  g_customTrackers = parsed;
  size_t applied = 0;
  if (g_session) {
    for (auto& kv : g_tasks) {
      for (const auto& url : g_customTrackers) {
        try {
          kv.second->handle.add_tracker(lt::announce_entry(url));
          applied++;
        } catch (...) {}
      }
      try { kv.second->handle.force_reannounce(0, -1); } catch (...) {}
    }
  }
  LOGI("setTrackers custom=%{public}zu tasksApplied=%{public}zu", g_customTrackers.size(), applied);
  return retInt(env, static_cast<int>(g_customTrackers.size()));
}

napi_value NapiShutdown(napi_env env, napi_callback_info info) {
  (void)env; (void)info;
  // 先请求落盘 fastresume 并给告警线程一点时间处理，再销毁会话
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    for (auto& kv : g_tasks) {
      try { kv.second->handle.save_resume_data(lt::torrent_handle::save_info_dict); } catch (...) {}
    }
  }
  for (int i = 0; i < 15 && g_running; ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(40));
  }
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    g_running = false;
    g_httpRunning = false;
    if (g_httpFd >= 0) { ::shutdown(g_httpFd, SHUT_RDWR); ::close(g_httpFd); g_httpFd = -1; }
    g_tasks.clear();
    g_hashToTask.clear();
    g_streams.clear();
    g_tokenToStream.clear();
    g_session.reset();
  }
  g_pieceCv.notify_all();
  if (g_alertThread.joinable()) g_alertThread.join();
  for (auto& th : g_httpThreads) if (th.joinable()) th.join();
  g_httpThreads.clear();
  return retBool(env, true);
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"init", nullptr, NapiInit, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"addMagnet", nullptr, NapiAddMagnet, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"addTorrentBuffer", nullptr, NapiAddTorrentBuffer, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"listFiles", nullptr, NapiListFiles, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setFilePriority", nullptr, NapiSetFilePriority, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setSequential", nullptr, NapiSetSequential, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"openStream", nullptr, NapiOpenStream, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"closeStream", nullptr, NapiCloseStream, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setSeekWindow", nullptr, NapiSetSeekWindow, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"pause", nullptr, NapiPause, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"resume", nullptr, NapiResume, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"remove", nullptr, NapiRemove, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"saveResume", nullptr, NapiSaveResume, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"restoreTasks", nullptr, NapiRestoreTasks, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setTrackers", nullptr, NapiSetTrackers, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"poll", nullptr, NapiPoll, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"netCheck", nullptr, NapiNetCheck, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"exportLog", nullptr, NapiExportLog, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"shutdown", nullptr, NapiShutdown, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

napi_module g_torrentModule = {
  1, 0, "libtorrent_napi.so", Init, "libtorrent_napi.so", nullptr, {nullptr, nullptr, nullptr, nullptr}
};

}  // namespace

__attribute__((constructor)) static void RegisterTorrentModule(void) {
  installMagnetCrashTracer();
  napi_module_register(&g_torrentModule);
}
