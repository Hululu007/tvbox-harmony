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
#include <libtorrent/session_params.hpp>
#include <libtorrent/span.hpp>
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
#include <cerrno>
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
#include <poll.h>
#include <random>
#include <set>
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
// 单连接发送节奏（约 3MB/s），给解复用器留出消费窗口，避免瞬间灌满 HiStreamer 缓存；
// 注意：不能截断 Content-Length/Content-Range 的区间长度，否则 ffmpeg/mpv 对
// 开放式 Range（bytes=N-）会判 "Stream ends prematurely"，MKV 尾部 Cues 解析失败。
constexpr int64_t HTTP_PACE_BPS = 3 * 1024 * 1024;

std::mutex g_mutex;
std::condition_variable g_pieceCv;
std::unique_ptr<lt::session> g_session;
std::string g_saveDir;
std::string g_localIp;
int g_httpPort = 0;
int g_httpFd = -1;
int g_nextTaskId = 1;
int g_nextStreamId = 1;
std::atomic<bool> g_running{false};
std::atomic<bool> g_httpRunning{false};
bool g_sandboxHealed = false;
std::thread g_alertThread;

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
  /** 本任务所有哈希别名（含主键 infoHash 排第一），用于删除时清理所有对应持久化文件 */
  std::vector<std::string> aliasHashes;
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
  bool offsetsReady = false;       // 元数据分片信息只初始化一次，避免轮询期间被并发读取撕裂
  int lastLoggedPiece = -1;        // 按任务记录 seek window 日志位点，避免多 HTTP 线程竞争
  int reannounceStep = 0;          // 无 peer 重宣告指数退避步数
  int ltState = 0;                 // 缓存的 torrent_status.state，供 NapiPoll 直接输出
  bool pausedFlag = false;         // 缓存的 paused 标志，供 NapiPoll / 自动保存直接使用
  int globalWinFirst = -1;         // 全局（非连接级）分片 deadline 窗口，用于切换/seek 时清理旧窗口
  int globalWinLast = -1;
  std::vector<std::string> originalTrackers;  // 磁力/.torrent 自带 tracker，合并订阅列表时保留优先级
  std::atomic<bool> removed{false};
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
  std::atomic<bool> active{true};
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

/** 非阻塞 connect + poll 超时，避免丢包时阻塞在 SYN 重传上导致诊断卡死 */
int connectWithTimeout(int fd, const sockaddr* addr, socklen_t addrLen, int timeoutMs) {
  int flags = ::fcntl(fd, F_GETFL, 0);
  if (flags >= 0) ::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  int r = ::connect(fd, addr, addrLen);
  if (r == 0) {
    if (flags >= 0) ::fcntl(fd, F_SETFL, flags);
    return 1;
  }
  if (errno != EINPROGRESS) return 0;
  pollfd pfd{};
  pfd.fd = fd;
  pfd.events = POLLOUT;
  do {
    r = ::poll(&pfd, 1, timeoutMs);
  } while (r < 0 && errno == EINTR);
  if (r <= 0) return 0;
  int err = 0;
  socklen_t el = sizeof(err);
  if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) != 0 || err != 0) return 0;
  return 1;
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
    sockaddr_in dst{};
    dst.sin_family = AF_INET;
    dst.sin_port = htons(port);
    dst.sin_addr = reinterpret_cast<sockaddr_in*>(ai->ai_addr)->sin_addr;
    int r = connectWithTimeout(fd, reinterpret_cast<sockaddr*>(&dst), sizeof(dst), timeoutSec * 1000);
    ::close(fd);
    if (r == 1) { ok = 1; break; }
  }
  freeaddrinfo(res);
  return ok;
}

int probeTcp443() {
  int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 0;
  sockaddr_in dst{};
  dst.sin_family = AF_INET;
  dst.sin_port = htons(443);
  inet_pton(AF_INET, "223.5.5.5", &dst.sin_addr);
  int r = connectWithTimeout(fd, reinterpret_cast<sockaddr*>(&dst), sizeof(dst), 1000);
  ::close(fd);
  return r == 1 ? 1 : 0;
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
  // router.bittorrent.com 已下线，改用仍在服务的 router.utorrent.com 做域名解析探测
  int r = ::getaddrinfo("router.utorrent.com", "6881", &hints, &res);
  if (r == 0) freeaddrinfo(res);
  return r == 0 ? 1 : 0;
}

std::string toHexHash(const lt::sha1_hash& h) {
  return lt::aux::to_hex(h.to_string());
}

// 统一任务主键：优先 v1(btih) 40 位 hex，保证与 parseMagnet / urn:btih 一致；
// 纯 v2 取 v2 sha256 的前 20 字节（与 info_hashes.get(V2) 一致）。
// 避免混合种子使用 get_best() 返回截断 v2 哈希导致任务匹配/持久化文件名错位。
std::string canonicalHashHex(const lt::info_hash_t& ih) {
  if (ih.has_v1()) return toHexHash(ih.v1);
  if (ih.has_v2()) return toHexHash(ih.get(lt::protocol_version::V2));
  return std::string();
}

std::string canonicalHashParams(const lt::add_torrent_params& atp) {
  std::string h = canonicalHashHex(atp.info_hashes);
  if (!h.empty()) return h;
  if (!atp.info_hash.is_all_zeros()) return toHexHash(atp.info_hash);
  return std::string();
}

void appendUniqueHashKey(std::vector<std::string>& out, const std::string& k) {
  if (k.size() != 40) return;
  if (std::find(out.begin(), out.end(), k) == out.end()) out.push_back(k);
}

/** 收集同一内容的所有哈希别名（v1、v2 sha256 前 20 字节、get_best、旧 info_hash），供跨格式查重与清理 */
std::vector<std::string> collectHashAliasKeys(const lt::info_hash_t& ih, const lt::sha1_hash& legacy) {
  std::vector<std::string> out;
  if (ih.has_v1()) appendUniqueHashKey(out, toHexHash(ih.get(lt::protocol_version::V1)));
  if (ih.has_v2()) appendUniqueHashKey(out, toHexHash(ih.get(lt::protocol_version::V2)));
  if (ih.has_v1() || ih.has_v2()) appendUniqueHashKey(out, toHexHash(ih.get_best()));
  if (!legacy.is_all_zeros()) appendUniqueHashKey(out, toHexHash(legacy));
  appendUniqueHashKey(out, canonicalHashHex(ih));
  return out;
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

void removePathRecursive(const std::string& path) {
  struct stat st{};
  if (::lstat(path.c_str(), &st) != 0) return;
  if (S_ISDIR(st.st_mode)) {
    DIR* d = ::opendir(path.c_str());
    if (d != nullptr) {
      struct dirent* e = nullptr;
      while ((e = ::readdir(d)) != nullptr) {
        std::string n = e->d_name;
        if (n == "." || n == "..") continue;
        removePathRecursive(path + "/" + n);
      }
      ::closedir(d);
    }
    ::rmdir(path.c_str());
  } else {
    ::unlink(path.c_str());
  }
}

/** 原子落盘：写临时文件后 rename 覆盖，避免进程被杀/掉电留下半截或空文件 */
bool writeFileAll(const std::string& path, const std::vector<char>& bytes) {
  std::string tmp = path + ".tmp";
  int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return false;
  size_t off = 0;
  while (off < bytes.size()) {
    ssize_t n = ::write(fd, bytes.data() + off, bytes.size() - off);
    if (n <= 0) {
      if (n < 0 && errno == EINTR) continue;
      ::close(fd);
      ::unlink(tmp.c_str());
      return false;
    }
    off += static_cast<size_t>(n);
  }
  if (::close(fd) != 0) {
    ::unlink(tmp.c_str());
    return false;
  }
  if (::rename(tmp.c_str(), path.c_str()) != 0) {
    ::unlink(tmp.c_str());
    return false;
  }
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
    std::string hash = canonicalHashParams(params);
    if (hash.size() != 40) return;
    std::string resumeDir = g_saveDir + "/resume";
    std::string metaDir = g_saveDir + "/meta";
    ::mkdir(resumeDir.c_str(), 0755);
    ::mkdir(metaDir.c_str(), 0755);
    std::vector<char> resumeBuf = lt::write_resume_data_buf(params);
    if (!resumeBuf.empty()) {
      writeFileAll(resumeDir + "/" + hash + ".resume", resumeBuf);
    }
    // .torrent 内容在元数据就绪后不再变化，只在首次缺失时写入，避免每次保存都重写数十 KB
    std::string torrentPath = metaDir + "/" + hash + ".torrent";
    if (::access(torrentPath.c_str(), F_OK) != 0) {
      try {
        std::vector<char> torrentBuf = lt::write_torrent_file_buf(
            params, lt::write_flags::allow_missing_piece_layer);
        if (!torrentBuf.empty()) {
          writeFileAll(torrentPath, torrentBuf);
        }
      } catch (...) {
        // v2 分片层不完整时 write_torrent_file 可能失败，resume 数据已落盘
      }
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
  // 国内网络实测（qBittorrent #23928 / 社区反馈）：dht.libtorrent.org 与 router.bittorrent.com
  // 的 DNS 已被污染（解析到 facebook/twitter/ntt 等无关 IP），且 router.bittorrent.com:6881 已下线。
  // 因此这里只保留「DNS 仍正确」的域名，污染域名改由 JS 侧用国内 DoH 解析出真实 IP 后
  // 通过 addDhtNodes 运行时注入；裸 IP 引导节点不依赖 DNS，排在最前作为兜底。
  return
    "82.221.103.244:6881,"
    "67.215.242.196:6881,"
    "130.239.18.172:6881,"
    "194.109.206.212:6881,"
    "dht.transmissionbt.com:6881,"
    "router.utorrent.com:6881,"
    "dht.aelitis.com:6881,"
    "dht.btseeders.com:6881,"
    "router.bt.ouinet.work:6881";
}

// 合并并分层生成单个种子使用的 tracker 列表：
// - 磁力自带 tracker 优先（通常是该资源的源头 tracker），其后补内置精选与每日订阅活跃 tracker；
// - 总数封顶 40 个，每 2 个同层（tier 内按序容错，跨 tier 并发 1 个/层），避免 200+ tracker 同时轰炸。
void buildTrackerPlan(const std::vector<std::string>& originals,
                      std::vector<std::string>& outUrls,
                      std::vector<int>& outTiers) {
  outUrls.clear();
  outTiers.clear();
  std::set<std::string> seen;
  int tier = 0;
  int inGroup = 0;
  auto addUrl = [&](const std::string& raw, size_t groupLimit) {
    if (outUrls.size() >= groupLimit) return;
    size_t a = raw.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return;
    size_t b = raw.find_last_not_of(" \t\r\n");
    const std::string u = raw.substr(a, b - a + 1);
    if (u.size() < 10 || u.size() > 512 || seen.count(u) > 0) return;
    if (u.rfind("udp://", 0) != 0 && u.rfind("http://", 0) != 0 && u.rfind("https://", 0) != 0) return;
    seen.insert(u);
    outUrls.push_back(u);
    outTiers.push_back(tier);
    if (++inGroup >= 3) { tier++; inGroup = 0; }
  };
  // 1) 磁力/.torrent 自带 tracker：最多 14 条
  for (const auto& u : originals) {
    if (outUrls.size() >= 14) break;
    addUrl(u, 14);
  }
  // 2) 内置精选 tracker：最多再补 12 条（混合 http/https/udp）
  const size_t builtinLimit = std::min<size_t>(40, outUrls.size() + 12);
  std::string builtin = trackerList();
  size_t p = 0;
  while (p < builtin.size() && outUrls.size() < builtinLimit) {
    size_t comma = builtin.find(',', p);
    if (comma == std::string::npos) comma = builtin.size();
    addUrl(builtin.substr(p, comma - p), builtinLimit);
    p = comma + 1;
  }
  // 3) 每日订阅的活跃 tracker：优先 HTTPS，其次域名型 HTTP，再补其余（UDP / 裸 IP HTTP），避免全选到易失效裸 IP
  auto isHttp = [](const std::string& u) { return u.rfind("http://", 0) == 0; };
  auto isHttps = [](const std::string& u) { return u.rfind("https://", 0) == 0; };
  auto isRawIpHttp = [](const std::string& u) {
    if (u.rfind("http://", 0) != 0) return false;
    const char c = u.size() > 7 ? u[7] : 0;
    return c >= '0' && c <= '9';
  };
  for (const auto& u : g_customTrackers) {
    if (outUrls.size() >= 32) break;
    if (isHttps(u)) addUrl(u, 32);
  }
  for (const auto& u : g_customTrackers) {
    if (outUrls.size() >= 36) break;
    if (isHttp(u) && !isRawIpHttp(u)) addUrl(u, 36);
  }
  for (const auto& u : g_customTrackers) {
    if (outUrls.size() >= 40) break;
    addUrl(u, 40);
  }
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
    // 16MB 预取窗口（分片数 2~32）：兼顾 mpv 顺序读取/尾部索引拉取的吞吐与窗口收敛
    int k = static_cast<int>((16 * 1024 * 1024) / t->pieceLength);
    k = std::max(2, std::min(32, k));
    int limit = std::min(t->numPieces, p + k);
    // w == nullptr 表示全局（开流/seek）窗口：必须同步清理上一次全局窗口的 deadline，
    // 否则多次 seek 后旧位置分片残留 0ms deadline，持续抢占当前播放位置的带宽。
    SeekWindow localW{t->globalWinFirst, t->globalWinLast};
    SeekWindow* effW = (w != nullptr) ? w : &localW;
    if (effW->first >= 0) {
      for (int i = effW->first; i < effW->last; ++i) {
        if (i >= t->globalWinFirst && i < t->globalWinLast) continue;
        if (i < p || i >= limit) t->handle.reset_piece_deadline(lt::piece_index_t(i));
      }
    }
    effW->first = p;
    effW->last = limit;
    if (w == nullptr) {
      t->globalWinFirst = effW->first;
      t->globalWinLast = effW->last;
    }
    for (int i = p; i < limit; ++i) {
      t->handle.set_piece_deadline(lt::piece_index_t(i), 80 * (i - p));
    }
    if (t->lastLoggedPiece != p) {
      t->lastLoggedPiece = p;
      LOGI("seek window id=%{public}d off=%{public}lld p=%{public}d..%{public}d plen=%{public}d",
           t->id, static_cast<long long>(globalByteOffset), p, limit - 1, t->pieceLength);
    }
  } catch (...) {}
}

void resetWindow(TaskInfo* t, SeekWindow* w) {
  if (!t || !w || w->first < 0) return;
  try {
    for (int i = w->first; i < w->last; ++i) {
      // 不清理全局流窗口仍在使用的分片，避免多连接并发时互相清掉预取窗口
      if (i >= t->globalWinFirst && i < t->globalWinLast) continue;
      t->handle.reset_piece_deadline(lt::piece_index_t(i));
    }
  } catch (...) {}
  w->first = -1;
  w->last = -1;
}

// 流媒体头/尾小窗口提权：MP4 moov 或 MKV 头在文件起始、MKV Cues 索引常在尾部，
// 提权到 6 级优先拉取（不占 deadline 窗口），减少播放器初始化/打开时的索引等待。
void boostHeaderTailPiecesLocked(TaskInfo* t, int fileIdx) {
  if (!t || !t->hasMeta || t->pieceLength <= 0 || t->numPieces <= 0) return;
  try {
    std::shared_ptr<const lt::torrent_info> ti = t->handle.torrent_file();
    if (!ti || fileIdx < 0 || fileIdx >= ti->files().num_files()) return;
    int64_t base = (fileIdx < static_cast<int>(t->fileOffsets.size()))
        ? t->fileOffsets[fileIdx] : 0;
    int64_t fsize = ti->files().file_size(lt::file_index_t(fileIdx));
    if (fsize <= 0) return;
    int64_t plen = t->pieceLength;
    int pHeadFirst = static_cast<int>(base / plen);
    int pHeadEnd = static_cast<int>((base + std::min<int64_t>(fsize, 12 * 1024 * 1024)) / plen) + 1;
    int pTailFirst = static_cast<int>((base + std::max<int64_t>(0, fsize - 6 * 1024 * 1024)) / plen);
    int pTailEnd = static_cast<int>((base + fsize - 1) / plen) + 1;
    pHeadFirst = std::max(0, std::min(t->numPieces, pHeadFirst));
    pHeadEnd = std::max(pHeadFirst, std::min(t->numPieces, pHeadEnd));
    pTailFirst = std::max(0, std::min(t->numPieces, pTailFirst));
    pTailEnd = std::max(pTailFirst, std::min(t->numPieces, pTailEnd));
    const lt::download_priority_t prio = static_cast<lt::download_priority_t>(6);
    for (int i = pHeadFirst; i < pHeadEnd; ++i) {
      if (!t->handle.have_piece(lt::piece_index_t(i))) t->handle.piece_priority(lt::piece_index_t(i), prio);
    }
    for (int i = pTailFirst; i < pTailEnd; ++i) {
      if (!t->handle.have_piece(lt::piece_index_t(i))) t->handle.piece_priority(lt::piece_index_t(i), prio);
    }
  } catch (...) {}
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

/** 大分片种子（如 8~16MB piece）首段等待按分片体积动态放宽，避免低速网络下必然超时 */
int computeWaitTimeoutMs(const TaskInfo* t) {
  int64_t plen = (t != nullptr && t->pieceLength > 0) ? t->pieceLength : 0;
  if (plen <= 2 * 1024 * 1024) return PIECE_WAIT_TIMEOUT_MS;
  int64_t ms = PIECE_WAIT_TIMEOUT_MS + (plen / (2 * 1024 * 1024)) * PIECE_WAIT_TIMEOUT_MS;
  if (ms > 120000) ms = 120000;
  return static_cast<int>(ms);
}

#ifndef POLLRDHUP
#define POLLRDHUP 0x2000
#endif

/** 非阻塞探测 HTTP 客户端是否已断开（或已发来下一个请求）。
 *  播放器/页面退出时通常只关闭 socket，不会调用 closeStream；
 *  仅监听 g_pieceCv 会让连接线程多等到分片超时（30~120s）。
 */
bool isClientDisconnected(int fd) {
  if (fd < 0) return false;
  pollfd pfd{};
  pfd.fd = fd;
  pfd.events = POLLIN | POLLHUP | POLLERR | POLLRDHUP;
  int r = ::poll(&pfd, 1, 0);
  if (r <= 0) return false;
  if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL | POLLRDHUP)) return true;
  if (pfd.revents & POLLIN) {
    char peek = 0;
    ssize_t n = ::recv(fd, &peek, 1, MSG_PEEK | MSG_DONTWAIT);
    if (n <= 0) return true;  // EOF 或错误：客户端已关闭
  }
  return false;
}

/** 可中断的限速等待：按 20ms 分片检查引擎退出与客户端断开，避免退出时长时间滞留 */
bool paceSleep(int fd, int ms) {
  while (ms > 0 && g_httpRunning.load()) {
    if (isClientDisconnected(fd)) return false;
    int slice = std::min(ms, 20);
    std::this_thread::sleep_for(std::chrono::milliseconds(slice));
    ms -= slice;
  }
  return g_httpRunning.load() && !isClientDisconnected(fd);
}

// 返回值：1=分片就绪，0=超时，-1=已中止（流被关闭/任务被移除/客户端断开/引擎退出）
int waitPiecesReady(int clientFd, TaskInfo* t, StreamInfo* st, SeekWindow* win, int64_t fileBase, int64_t fileOff,
                    int64_t len, int timeoutMs) {
  if (!t || !t->hasMeta || t->pieceLength <= 0 || t->numPieces <= 0 || len <= 0) return -1;
  int64_t globalStart = fileBase + fileOff;
  int first = static_cast<int>(globalStart / t->pieceLength);
  int last = static_cast<int>((globalStart + len - 1) / t->pieceLength);
  if (first < 0 || last >= t->numPieces) return -1;

  auto now = std::chrono::steady_clock::now();
  auto deadline = now + std::chrono::milliseconds(timeoutMs);
  std::unique_lock<std::mutex> lk(g_mutex);
  // 等待期间持续重设时间关键窗口，避免顺序下载游标不在当前请求区间时一直等不到分片
  auto rearm = now;
  while (g_running.load()) {
    if (t->removed.load() || (st != nullptr && !st->active.load())) return -1;
    if (isClientDisconnected(clientFd)) return -1;
    bool ready = true;
    for (int p = first; p <= last; ++p) {
      try {
        if (!t->handle.have_piece(lt::piece_index_t(p))) { ready = false; break; }
      } catch (...) { return -1; }
    }
    if (ready) return 1;
    auto tick = std::chrono::steady_clock::now();
    if (tick >= deadline) {
      logWaitTimeoutLocked(t, fileBase, fileOff, len, first, last);
      return 0;
    }
    if (tick >= rearm) {
      scheduleWindow(t, win, globalStart);
      rearm = tick + std::chrono::milliseconds(1000);
    }
    // 分片通知与客户端断开任一发生即唤醒；分片通知用条件变量，
    // 断开检测以 200ms 为上限分片等待，避免持锁期间做阻塞式 socket 等待
    auto wake = std::min(deadline, rearm);
    auto slice = tick + std::chrono::milliseconds(200);
    g_pieceCv.wait_until(lk, std::min(wake, slice));
  }
  return -1;
}

void handleHttpConn(int fd) {
  timeval tv{20, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
  char buf[8192];
  SeekWindow connWin;
  std::shared_ptr<TaskInfo> winTask;
  for (int req = 0; req < 64 && g_httpRunning.load(); ++req) {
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
          if (sit != g_streams.end() && sit->second->active.load()) stream = sit->second;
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
    // 必须按客户端请求的完整区间返回 Content-Length / Content-Range：
    // ffmpeg/mpv 用开放式 Range（bytes=N-）探测文件尾部 Cues 或顺序流式读取时，
    // 若截断为固定 256KB 再挂起 keep-alive，约 20s 后关闭 socket 会被 ffmpeg 判为
    // "Stream ends prematurely"，直接破坏 MKV 头/索引解析。防缓存灌满靠发送限速，
    // 不靠截断响应长度。AVPlayer/HiStreamer 的 2s 首包超时则由「先发响应头再等分片」解决。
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
    const int waitMs = computeWaitTimeoutMs(task.get());
    // 先给当前请求区间设置时间关键窗口，并立即发出 206/200 响应头：
    // AVPlayer/HiStreamer 对随机 seek 后的响应头等待仅约 2s，若等首片就绪才发头，
    // 会频繁触发 curl 超时关闭 socket（HTTP Return error again / getRange_ failed -14）。
    // 响应头发出后再等待分片；若分片超时则直接断开，让客户端用 Range 自动重试。
    scheduleWindow(task.get(), &connWin, fileBase + start);
    LOGI("HTTP header send id=%{public}d file=%{public}d base=%{public}lld start=%{public}lld end=%{public}lld total=%{public}lld",
         task->id, stream->fileIdx, static_cast<long long>(fileBase), static_cast<long long>(start),
         static_cast<long long>(end), static_cast<long long>(length));
    if (!sendAll(fd, resp.data(), resp.size())) { ::close(dataFd); break; }
    // 复用同一块读取缓冲，避免每 128KB 堆分配一次
    std::vector<char> outBuf(static_cast<size_t>(MAX_SEND));
    int64_t cur = start;
    bool ok = true;
    auto nextDue = std::chrono::steady_clock::now();
    // 无 Range 时按总长度逐步等待分片并发送；有 Range 时仅发送受限区间
    while (cur <= end && ok) {
      // 流被关闭、任务被移除或客户端断开时立即中断连接，不再抢占分片窗口与带宽
      if (!stream->active.load() || task->removed.load() || isClientDisconnected(fd)) { ok = false; break; }
      int64_t want = std::min(MAX_SEND, end - cur + 1);
      // 发送限速：避免已下载分片瞬间灌满 HiStreamer 4MB 缓存
      auto now = std::chrono::steady_clock::now();
      if (nextDue > now) {
        int delayMs = static_cast<int>(std::chrono::duration_cast<std::chrono::milliseconds>(nextDue - now).count());
        if (!paceSleep(fd, delayMs)) { ok = false; break; }
      }
      const int wr = waitPiecesReady(fd, task.get(), stream.get(), &connWin, fileBase, cur, want, waitMs);
      if (wr != 1) {
        if (wr == 0) {
          LOGW("HTTP wait timeout start=%{public}lld len=%{public}lld",
               static_cast<long long>(cur), static_cast<long long>(want));
        }
        // 响应头已发出，不能再插入第二份 HTTP 状态行，直接断开让客户端重连
        ok = false;
        break;
      }
      if (!stream->active.load() || task->removed.load()) { ok = false; break; }
      scheduleWindow(task.get(), &connWin, fileBase + cur);
      int64_t done = 0;
      while (done < want && ok) {
        ssize_t got = ::pread(dataFd, outBuf.data() + done, static_cast<size_t>(want - done),
                              static_cast<off_t>(cur + done));
        if (got <= 0) { ok = false; break; }
        ok = sendAll(fd, outBuf.data() + done, static_cast<size_t>(got));
        done += got;
      }
      if (done > 0) {
        int64_t us = done * 1000000LL / HTTP_PACE_BPS;
        auto base = std::max(nextDue, std::chrono::steady_clock::now());
        nextDue = base + std::chrono::microseconds(us);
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
  while (g_httpRunning.load()) {
    int fd = ::accept(g_httpFd, nullptr, nullptr);
    if (fd < 0) {
      if (!g_httpRunning.load()) break;
      if (errno == EINTR || errno == ECONNABORTED) continue;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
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
  g_httpRunning.store(true);
  for (int i = 0; i < 4; ++i) {
    try {
      std::thread(httpAcceptLoop).detach();
    } catch (...) {}
  }
  LOGI("HTTP Range server listening 127.0.0.1:%{public}d", g_httpPort);
  return true;
}

// ---------------- 会话与告警 ----------------

bool canBindPort(int port, int sockType) {
  int fd = ::socket(AF_INET, sockType, 0);
  if (fd < 0) return false;
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_ANY);
  addr.sin_port = htons(static_cast<uint16_t>(port));
  int r = ::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr));
  ::close(fd);
  return r == 0;
}

// 监听端口选择：部分国内 ISP 会封 BT 默认端口 6881，因此首选 51413（Transmission 常用端口），
// 6881 降为回退，再退 16881 与 40000。libtorrent 同时监听 TCP 与 UDP，两者都可绑定才采用该端口。
int pickListenPort() {
  static const int ports[] = {51413, 6881, 16881, 40000};
  for (int p : ports) {
    if (canBindPort(p, SOCK_DGRAM) && canBindPort(p, SOCK_STREAM)) return p;
  }
  return 0;  // 临时端口
}

// 保存 DHT 路由表与节点 ID 到磁盘（下次冷启动直接复用，省去从零 bootstrap 的 20~90 秒）。
// 在 g_mutex 外执行 session_state 网络线程往返，避免与告警线程互相等待。
void saveDhtStateNow() {
  lt::session* ses = nullptr;
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    ses = g_session.get();
  }
  if (ses == nullptr || g_saveDir.empty()) return;
  try {
    lt::session_params st = ses->session_state(lt::session_handle::save_dht_state);
    std::vector<char> buf = lt::write_session_params_buf(st, lt::session_handle::save_dht_state);
    if (buf.empty()) return;
    static std::mutex s_dhtWriteMutex;
    std::lock_guard<std::mutex> wlk(s_dhtWriteMutex);
    if (writeFileAll(g_saveDir + "/session_state.dat", buf)) {
      LOGI("dht state saved bytes=%{public}zu nodes=%{public}zu", buf.size(), st.dht_state.nodes.size());
    }
  } catch (const std::exception& e) {
    LOGW("dht state save failed: %{public}s", e.what());
  } catch (...) {}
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
  // 开启局域网发现与路由器端口映射（UPnP/NAT-PMP），提高可入站连接数；失败由 libtorrent 内部降级
  pack.set_bool(lt::settings_pack::enable_lsd, true);
  pack.set_bool(lt::settings_pack::enable_upnp, true);
  pack.set_bool(lt::settings_pack::enable_natpmp, true);
  // 配合 addParamsLocked 的分层 tracker_tiers：每层选 1 个最优 tracker 并发宣告，
  // 不再对 200+ tracker 同时广播（避免触发公共 tracker 限流/封禁与连接抖动）。
  pack.set_bool(lt::settings_pack::announce_to_all_trackers, false);
  pack.set_bool(lt::settings_pack::announce_to_all_tiers, true);
  // 原 active_downloads=4 会把第 5 个磁力任务排进队列导致永远不拉元数据
  pack.set_int(lt::settings_pack::active_downloads, 12);
  pack.set_int(lt::settings_pack::active_limit, 100);
  pack.set_int(lt::settings_pack::active_dht_limit, 200);
  pack.set_int(lt::settings_pack::active_tracker_limit, 500);
  pack.set_int(lt::settings_pack::active_lsd_limit, 100);
  pack.set_int(lt::settings_pack::active_checking, 4);
  pack.set_int(lt::settings_pack::alert_queue_size, 2000);
  // 连接发现与淘汰参数：更快建连（120/s）、给跨境/弱网握手留出 8s（原 5s 过早放弃），
  // 16KiB 块 15s 未回即换 peer 重请求，空闲无兴趣连接 60s 回收腾出连接名额。
  pack.set_int(lt::settings_pack::peer_connect_timeout, 8);
  pack.set_int(lt::settings_pack::connection_speed, 120);
  pack.set_int(lt::settings_pack::connections_limit, 600);
  pack.set_int(lt::settings_pack::request_timeout, 15);
  pack.set_int(lt::settings_pack::piece_timeout, 30);
  pack.set_int(lt::settings_pack::peer_timeout, 90);
  pack.set_int(lt::settings_pack::inactivity_timeout, 60);
  pack.set_int(lt::settings_pack::min_reconnect_time, 15);
  pack.set_int(lt::settings_pack::max_peerlist_size, 5000);
  pack.set_int(lt::settings_pack::max_metadata_size, 4 * 1024 * 1024);
  pack.set_bool(lt::settings_pack::enable_outgoing_utp, true);
  pack.set_bool(lt::settings_pack::enable_incoming_utp, true);
  // ---- 国内网络适配（Tracker / DHT 弱网与污染环境）----
  // 公共 tracker 多为境外服务器，跨境链路抖动大：默认 10s/30s 收包超时会大量误判为 tracker 宕机，
  // 放宽后能多拿到几批 peer（配合分层宣告，不会造成宣告风暴）。
  pack.set_int(lt::settings_pack::tracker_receive_timeout, 20);
  pack.set_int(lt::settings_pack::tracker_completion_timeout, 45);
  // DHT 响应配额默认 8000 B/s 偏低：国内节点少、被限速时更容易被对端当作"小气节点"，
  // 提高上传配额并放宽封禁阈值/缩短封禁时长，避免误封正常节点导致路由表越用越空。
  pack.set_int(lt::settings_pack::dht_upload_rate_limit, 24000);
  pack.set_int(lt::settings_pack::dht_block_ratelimit, 12);
  pack.set_int(lt::settings_pack::dht_block_timeout, 120);
  // 国内大量节点集中在少数运营商网段，restrict_search_ips（禁止 CIDR 过近的节点入表）
  // 会明显减少可用节点；关闭后路由表更容易填满（restrict_routing_ips 仍保留以防节点 ID 欺骗）。
  pack.set_bool(lt::settings_pack::dht_restrict_search_ips, false);
  pack.set_bool(lt::settings_pack::dht_extended_routing_table, true);
  // 上传槽位 8 → 16：BT 是"以传换传"，多放几个 unchoke 槽位能换来更多对端给数据。
  pack.set_int(lt::settings_pack::unchoke_slots_limit, 16);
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
    lt::session_params sp(pack);
    int restoredDhtNodes = 0;
    std::vector<char> stateBuf;
    if (readFileAll(g_saveDir + "/session_state.dat", stateBuf) &&
        stateBuf.size() > 0 && stateBuf.size() < 4 * 1024 * 1024) {
      try {
        lt::session_params saved = lt::read_session_params(
            lt::span<char const>(stateBuf.data(), stateBuf.size()),
            lt::session_handle::save_dht_state);
        if (!saved.dht_state.nodes.empty() || !saved.dht_state.nids.empty()) {
          sp.dht_state = saved.dht_state;
          restoredDhtNodes = static_cast<int>(saved.dht_state.nodes.size());
        }
      } catch (const std::exception& e) {
        LOGW("dht state load failed: %{public}s", e.what());
      }
    }
    g_session = std::make_unique<lt::session>(std::move(sp));
    g_sandboxHealed = false;
    g_running.store(true);
    g_alertThread = std::thread([]() {
      auto nextAutoSave = std::chrono::steady_clock::now() + std::chrono::seconds(30);
      auto nextDhtSave = std::chrono::steady_clock::now() + std::chrono::seconds(60);
      while (g_running.load()) {
        std::vector<lt::alert*> alerts;
        lt::session* ses = g_session.get();
        if (ses != nullptr) {
          try {
            // 告警到达立即唤醒处理，无告警时最多等待 20ms，显著降低边下边播的唤醒延迟
            ses->wait_for_alert(std::chrono::milliseconds(20));
            ses->pop_alerts(&alerts);
          } catch (...) {}
        } else {
          std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
        bool woke = false;
        for (lt::alert* a : alerts) {
          if (!a) continue;
          if (auto* sa = lt::alert_cast<lt::session_error_alert>(a)) {
            std::string msg = sa->message();
            if (msg.size() > 400) msg.resize(400);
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
          } else if (auto* la = lt::alert_cast<lt::log_alert>(a)) {
            std::string msg = la->message();
            if (msg.size() > 400) msg.resize(400);
            std::lock_guard<std::mutex> lk(g_mutex);
            pushSessionLog(msg);
          } else if (lt::alert_cast<lt::piece_finished_alert>(a) != nullptr) {
            woke = true;
          } else if (auto* ta = lt::alert_cast<lt::tracker_error_alert>(a)) {
            std::string msg = ta->message();
            if (msg.size() > 300) msg.resize(300);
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
            std::string msg = mra->message();
            if (msg.size() > 300) msg.resize(300);
            std::lock_guard<std::mutex> lk(g_mutex);
            pushAlert(msg);
            for (auto& kv : g_tasks) {
              if (kv.second->handle == mra->handle) {
                kv.second->reannounceStep = 0;
                kv.second->lastResumeSaveReq = std::chrono::steady_clock::time_point();
                requestSaveResumeLocked(kv.second.get());
                break;
              }
            }
          } else if (lt::alert_cast<lt::listen_succeeded_alert>(a) != nullptr ||
                     lt::alert_cast<lt::listen_failed_alert>(a) != nullptr) {
            std::string msg = a->message();
            if (msg.size() > 300) msg.resize(300);
            std::lock_guard<std::mutex> lk(g_mutex);
            pushAlert(msg);
          }
        }
        if (woke) {
          // 与谓词检查共用同一把锁发出通知，避免丢失唤醒导致等待线程拖到 1s rearm / 超时
          std::lock_guard<std::mutex> lk(g_mutex);
          g_pieceCv.notify_all();
        }
        auto now = std::chrono::steady_clock::now();
        if (now >= nextAutoSave) {
          nextAutoSave = now + std::chrono::seconds(30);
          std::lock_guard<std::mutex> lk(g_mutex);
          for (auto& kv : g_tasks) {
            TaskInfo* t = kv.second.get();
            if (!t || !t->hasMeta) continue;
            // 暂停/已完成任务不重复保存，只对正在传输的任务做周期落盘
            if (t->pausedFlag) continue;
            if (t->total > 0 && t->done >= t->total) continue;
            requestSaveResumeLocked(t);
          }
        }
        if (now >= nextDhtSave) {
          nextDhtSave = now + std::chrono::seconds(60);
          saveDhtStateNow();
        }
      }
    });
    LOGI("session init ok, ip=%{public}s, port=%{public}d, ifaces=%{public}s, restoredDhtNodes=%{public}d",
         g_localIp.c_str(), port, ifaces.c_str(), restoredDhtNodes);
    return true;
  } catch (const std::exception& e) {
    LOGE("session init failed: %{public}s", e.what());
    g_running.store(false);
    g_session.reset();
    return false;
  }
}

void refreshTaskStatusLocked(TaskInfo* t) {
  if (!t) return;
  try {
    lt::torrent_status st = t->handle.status();
    t->name = st.name;
    t->hasMeta = st.has_metadata;
    t->ltState = static_cast<int>(st.state);
    t->pausedFlag = (st.flags & lt::torrent_flags::paused) != 0;
    t->total = st.total_wanted > 0 ? st.total_wanted : st.total;
    t->done = st.total_wanted_done > 0 ? st.total_wanted_done : st.total_done;
    t->downRate = st.download_payload_rate;
    t->peers = st.num_peers;
    t->seeds = st.num_seeds;
    t->lastErr = st.errc ? st.errc.message() : std::string();
    if (st.has_metadata && !t->offsetsReady) {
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
        t->offsetsReady = true;
      }
    }
    const bool completed = t->total > 0 && t->done >= t->total;
    if (completed || t->peers > 0) {
      t->reannounceStep = 0;
      return;
    }
    if (t->pausedFlag) return;
    // 仅未完成、非暂停且当前 0 个对端的任务重新宣告，按 30s→300s 指数退避，避免频繁强制宣告被公共 tracker 封禁
    static const int kBackoffSec[6] = {30, 60, 120, 180, 240, 300};
    const int step = std::min(t->reannounceStep, 5);
    const int interval = kBackoffSec[step];
    const auto now = std::chrono::steady_clock::now();
    if (now - t->lastForceReannounce >= std::chrono::seconds(interval)) {
      t->lastForceReannounce = now;
      if (t->reannounceStep < 5) t->reannounceStep++;
      t->handle.force_reannounce(0, -1);
      if (!t->hasMeta) t->handle.force_dht_announce();
    }
  } catch (...) {}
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
  // 收集全部可能的哈希键（v1、v2 截断、get_best、旧 info_hash），任一命中已有任务即复用
  std::vector<std::string> keys = collectHashAliasKeys(atp.info_hashes, atp.info_hash);
  appendUniqueHashKey(keys, canonicalHashParams(atp));
  for (const auto& k : keys) {
    auto existing = g_hashToTask.find(k);
    if (existing != g_hashToTask.end()) {
      const int existId = existing->second;
      // 去重命中时把本次带来的新别名并入原任务：否则后续按别名查找或清理文件会漏掉该别名
      auto tit = g_tasks.find(existId);
      if (tit != g_tasks.end()) {
        TaskInfo* et = tit->second.get();
        if (et->aliasHashes.empty() && !et->infoHash.empty()) et->aliasHashes.push_back(et->infoHash);
        for (const auto& ak : keys) {
          appendUniqueHashKey(et->aliasHashes, ak);
          g_hashToTask[ak] = existId;
        }
      }
      LOGI("duplicate task info_hash=%{public}s existingId=%{public}d", k.c_str(), existId);
      return existId;
    }
  }
  if (startPaused) {
    // 恢复的历史任务强制暂停：清除 auto_managed 并置 paused，避免队列管理器自动开跑
    atp.flags &= ~lt::torrent_flags::auto_managed;
    atp.flags |= lt::torrent_flags::paused;
    atp.flags |= lt::torrent_flags::override_resume_data;
  } else {
    atp.flags |= lt::torrent_flags::auto_managed;
    atp.flags &= ~lt::torrent_flags::paused;
  }
  // 分层 tracker 计划：保留磁力自带 tracker 优先权，合并内置与订阅源并封顶 40 个；
  // 用 override_trackers 防止 fastresume 里旧的 200 条僵尸 tracker 重新合并进来。
  const std::vector<std::string> originals(atp.trackers.begin(), atp.trackers.end());
  std::vector<std::string> planUrls;
  std::vector<int> planTiers;
  buildTrackerPlan(originals, planUrls, planTiers);
  atp.trackers = planUrls;
  atp.tracker_tiers = planTiers;
  atp.flags |= lt::torrent_flags::override_trackers;

  lt::error_code ec;
  LOGI("addParamsLocked: calling add_torrent savePath=%{public}s trackers=%{public}zu",
       savePath.c_str(), planUrls.size());
  lt::torrent_handle h = g_session->add_torrent(atp, ec);
  if (ec || !h.is_valid()) {
    LOGE("add_torrent failed: %{public}s", ec.message().c_str());
    return -1;
  }
  std::string hash = canonicalHashHex(h.info_hashes());
  if (hash.size() != 40) hash = toHexHash(h.info_hash());
  // 若 add_torrent 合并后拿到了更完整的 info_hashes（含 v1），主键仍以 v1 优先，避免与 ArkTS 侧不一致
  if (h.info_hashes().has_v1()) hash = toHexHash(h.info_hashes().get(lt::protocol_version::V1));
  std::vector<std::string> allAliases;
  appendUniqueHashKey(allAliases, hash);
  for (const auto& k : keys) appendUniqueHashKey(allAliases, k);
  const std::vector<std::string> handleAliases = collectHashAliasKeys(h.info_hashes(), lt::sha1_hash());
  for (const auto& k : handleAliases) appendUniqueHashKey(allAliases, k);
  int id = g_nextTaskId++;
  auto t = std::make_unique<TaskInfo>();
  t->id = id;
  t->handle = h;
  t->infoHash = hash;
  t->aliasHashes = allAliases;
  t->savePath = savePath;
  t->originalTrackers = originals;
  t->lastForceReannounce = std::chrono::steady_clock::now() - std::chrono::seconds(20);
  g_tasks[id] = std::move(t);
  for (const auto& k : allAliases) g_hashToTask[k] = id;
  LOGI("add task id=%{public}d info_hash=%{public}s keys=%{public}zu", id, hash.c_str(), keys.size());
  pushAlert("add task id=" + std::to_string(id) + " hash=" + hash);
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
    auto it = g_tasks.find(id);
    if (it != g_tasks.end()) {
      // .magnet 只按任务主键（v1 优先）落盘一份，避免纯 btmh 去重命中混合链时额外写入别名 .magnet
      persistMagnetSourceLocked(it->second->infoHash, uri);
      // 顺带清理历史版本遗留的非主键 .magnet 文件，防止重启后复活为重复任务
      for (const auto& ah : it->second->aliasHashes) {
        if (ah.size() == 40 && ah != it->second->infoHash) {
          ::unlink((g_saveDir + "/meta/" + ah + ".magnet").c_str());
        }
      }
    }
  }
  return retInt(env, id);
}

// 运行期追加 DHT 引导节点（"host:port" 列表，逗号/空白分隔）。
// 国内 DNS 污染会让 dht_bootstrap_nodes 里的域名解析到无关 IP，JS 侧用 DoH 拿到真实 IP 后
// 通过这里注入（add_dht_node 不做域名解析，直接按给定端点发包）。
napi_value NapiAddDhtNodes(napi_env env, napi_callback_info info) {
  std::string raw;
  if (!argString(env, info, 0, raw) || raw.empty()) return retInt(env, 0);
  std::lock_guard<std::mutex> lk(g_mutex);
  if (!g_session) return retInt(env, 0);
  int added = 0;
  size_t p = 0;
  while (p < raw.size() && added < 64) {
    size_t e = raw.find_first_of("\r\n,; \t", p);
    if (e == std::string::npos) e = raw.size();
    std::string item = raw.substr(p, e - p);
    p = e + 1;
    if (item.size() < 3 || item.size() > 300) continue;
    size_t colon = item.rfind(':');
    if (colon == std::string::npos || colon == 0 || colon + 1 >= item.size()) continue;
    std::string host = item.substr(0, colon);
    // 只接受字面量 IPv4/IPv6，避免再次走被污染的 DNS
    bool isIp = true;
    for (char c : host) {
      if (!(std::isdigit(static_cast<unsigned char>(c)) || c == '.' || c == ':' || c == '[' || c == ']')) {
        isIp = false;
        break;
      }
    }
    if (!isIp) continue;
    int port = std::atoi(item.c_str() + colon + 1);
    if (port <= 0 || port > 65535) continue;
    try {
      g_session->add_dht_node(std::make_pair(host, port));
      added++;
    } catch (...) {}
  }
  LOGI("addDhtNodes accepted=%{public}d", added);
  return retInt(env, added);
}

// 把外部拿到的 .torrent 内容注入已存在的磁力任务：
// - 解析 buffer 取出 info section，交给 set_metadata（libtorrent 会用 info-hash 校验，天然防投毒）；
// - 顺带把 .torrent 自带的 web seed 与 tracker 挂到任务上（缓存站拿到的种子常带原始 tracker/webseed）。
// 返回 1=注入成功，0=失败（哈希不匹配/任务已有元数据/解析失败）。
napi_value NapiInjectTorrent(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2] = {nullptr};
  if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2) {
    return retInt(env, 0);
  }
  int32_t taskId = 0;
  if (napi_get_value_int32(env, argv[0], &taskId) != napi_ok || taskId <= 0) return retInt(env, 0);
  void* data = nullptr;
  size_t len = 0;
  napi_typedarray_type type;
  if (napi_get_typedarray_info(env, argv[1], &type, &len, &data, nullptr, nullptr) != napi_ok ||
      type != napi_uint8_array || !data || len <= 20 || len > 16 * 1024 * 1024) {
    return retInt(env, 0);
  }
  lt::error_code ec;
  std::unique_ptr<lt::torrent_info> ti;
  try {
    ti = std::make_unique<lt::torrent_info>(
        lt::span<char const>(static_cast<char const*>(data), len), ec, lt::from_span);
  } catch (...) {
    return retInt(env, 0);
  }
  if (!ti || ec) return retInt(env, 0);
  std::lock_guard<std::mutex> lk(g_mutex);
  auto it = g_tasks.find(taskId);
  if (it == g_tasks.end()) return retInt(env, 0);
  TaskInfo* t = it->second.get();
  if (t->hasMeta) return retInt(env, 0);
  // 先比对哈希：缓存站可能返回同名不同内容，set_metadata 虽会校验，这里提前失败可省一次往返
  const lt::info_hash_t want = t->handle.info_hashes();
  const lt::info_hash_t got = ti->info_hashes();
  const bool match = (want.has_v1() && got.has_v1() && want.v1 == got.v1) ||
                     (want.has_v2() && got.has_v2() && want.v2 == got.v2);
  if (!match) {
    LOGW("injectTorrent hash mismatch task=%{public}d", taskId);
    return retInt(env, 0);
  }
  bool ok = false;
  try {
    ok = t->handle.set_metadata(ti->info_section());
  } catch (...) {}
  if (!ok) return retInt(env, 0);
  int seeds = 0;
  int trks = 0;
  try {
    for (const auto& ws : ti->web_seeds()) {
      if (ws.url.empty()) continue;
      t->handle.add_url_seed(ws.url);
      seeds++;
    }
  } catch (...) {}
  try {
    std::vector<lt::announce_entry> entries;
    for (const auto& ae : ti->trackers()) {
      if (ae.url.empty()) continue;
      entries.push_back(ae);
      trks++;
    }
    if (!entries.empty()) t->handle.add_tracker(entries.front());
  } catch (...) {}
  LOGI("injectTorrent ok task=%{public}d webseeds=%{public}d trackers=%{public}d", taskId, seeds, trks);
  return retInt(env, 1);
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
      type != napi_uint8_array || !data || len <= 20 || len > 16 * 1024 * 1024) {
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
      std::string hash = canonicalHashParams(atp);
      if (hash.size() != 40) {
        auto it = g_tasks.find(id);
        if (it != g_tasks.end()) hash = it->second->infoHash;
      }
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
    // 头尾索引提权放在 file_priority 之后（后者会重置该片文件分片优先级）
    if (prio > 0) {
      for (int idx : idxs) boostHeaderTailPiecesLocked(it->second.get(), idx);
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
    // 关闭 sequential_download（官方不推荐用于流媒体），统一用分片 deadline 窗口精确调度
    t->handle.unset_flags(lt::torrent_flags::sequential_download);
    if (ti->files().file_size(lt::file_index_t(fileIdx)) > 0) {
      t->handle.file_priority(lt::file_index_t(fileIdx),
          static_cast<lt::download_priority_t>(4));
    }
    boostHeaderTailPiecesLocked(t, fileIdx);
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
  bool closed = false;
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    auto it = g_streams.find(sid);
    if (it != g_streams.end()) {
      g_tokenToStream.erase(it->second->token);
      it->second->active.store(false);
      g_streams.erase(it);
      closed = true;
    }
  }
  // 唤醒阻塞在 waitPiecesReady 的 HTTP 连接，使其立即退出并释放分片窗口
  if (closed) g_pieceCv.notify_all();
  return retBool(env, closed);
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
  try {
    // libtorrent 规定：暂停 auto_managed 任务前必须先取消队列托管，否则会被队列管理器自动恢复
    it->second->handle.unset_flags(lt::torrent_flags::auto_managed);
    it->second->handle.pause();
    it->second->pausedFlag = true;
    requestSaveResumeLocked(it->second.get());
    return retBool(env, true);
  } catch (...) {
    return retBool(env, false);
  }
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
    it->second->pausedFlag = false;
    // 恢复后允许立即重新宣告，重新发现 Peer
    it->second->lastForceReannounce = std::chrono::steady_clock::now() - std::chrono::seconds(15);
    it->second->reannounceStep = 0;
    requestSaveResumeLocked(it->second.get());
    return retBool(env, true);
  } catch (...) {
    return retBool(env, false);
  }
}

napi_value NapiRemove(napi_env env, napi_callback_info info) {
  int taskId = -1;
  bool deleteFiles = false;
  argInt(env, info, 0, taskId);
  argBool(env, info, 1, deleteFiles);
  bool ok = false;
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    auto it = g_tasks.find(taskId);
    if (it == g_tasks.end()) return retBool(env, false);
    try {
      lt::remove_flags_t f = deleteFiles ? lt::session_handle::delete_files : lt::remove_flags_t(0);
      std::vector<std::string> hashes = it->second->aliasHashes;
      if (!it->second->infoHash.empty()) {
        if (std::find(hashes.begin(), hashes.end(), it->second->infoHash) == hashes.end()) {
          hashes.push_back(it->second->infoHash);
        }
      }
      it->second->removed.store(true);
      g_session->remove_torrent(it->second->handle, f);
      for (auto kit = g_hashToTask.begin(); kit != g_hashToTask.end();) {
        if (kit->second == taskId) kit = g_hashToTask.erase(kit);
        else ++kit;
      }
      // 移除任务时清理全部别名对应的 .torrent/.magnet/.resume，避免重启后从残留别名文件“复活”
      if (!g_saveDir.empty()) {
        for (const auto& h : hashes) {
          if (h.size() != 40) continue;
          ::unlink((g_saveDir + "/meta/" + h + ".torrent").c_str());
          ::unlink((g_saveDir + "/meta/" + h + ".magnet").c_str());
          ::unlink((g_saveDir + "/resume/" + h + ".resume").c_str());
        }
      }
      for (auto sit = g_streams.begin(); sit != g_streams.end();) {
        if (sit->second->taskId == taskId) {
          g_tokenToStream.erase(sit->second->token);
          sit->second->active.store(false);
          sit = g_streams.erase(sit);
        } else {
          ++sit;
        }
      }
      g_tasks.erase(it);
      ok = true;
    } catch (...) {
      ok = false;
    }
  }
  // 唤醒阻塞在该任务/流上的 HTTP 连接，让它们立刻退出并释放窗口
  if (ok) g_pieceCv.notify_all();
  return retBool(env, ok);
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
  // 清理孤儿残留：无对应任务的 .resume / .<hash>.parts 与临时文件，避免目录无限堆积
  {
    std::set<std::string> known;
    for (const auto& kv : sources) known.insert(kv.first);
    auto sweepTmpAndOrphans = [&known](const std::string& dirPath, bool removeOrphanResume) {
      DIR* d = ::opendir(dirPath.c_str());
      if (d == nullptr) return;
      struct dirent* e = nullptr;
      while ((e = ::readdir(d)) != nullptr) {
        std::string n = e->d_name;
        if (n == "." || n == "..") continue;
        if (n.size() >= 4 && n.compare(n.size() - 4, 4, ".tmp") == 0) {
          ::unlink((dirPath + "/" + n).c_str());
          continue;
        }
        if (removeOrphanResume && n.size() >= 8 &&
            n.compare(n.size() - 7, 7, ".resume") == 0) {
          std::string h = n.substr(0, n.size() - 7);
          if (h.size() == 40 && known.find(h) == known.end()) {
            ::unlink((dirPath + "/" + n).c_str());
          }
        }
      }
      ::closedir(d);
    };
    sweepTmpAndOrphans(metaDir, false);
    sweepTmpAndOrphans(resumeDir, true);
    sweepTmpAndOrphans(g_saveDir, false);
    DIR* sdir = ::opendir(g_saveDir.c_str());
    if (sdir != nullptr) {
      struct dirent* e = nullptr;
      while ((e = ::readdir(sdir)) != nullptr) {
        std::string n = e->d_name;
        // 未完成任务遗留的 .<40hex>.parts 分片文件/目录
        if (n.size() == 1 + 40 + 6 && n[0] == '.' &&
            n.compare(n.size() - 6, 6, ".parts") == 0) {
          std::string h = n.substr(1, 40);
          if (known.find(h) == known.end()) {
            removePathRecursive(g_saveDir + "/" + n);
          }
        }
      }
      ::closedir(sdir);
    }
  }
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
      if (!have) {
        // 元数据源损坏且无法解析：清理残留文件，避免每次启动重复失败
        if (!kv.second.first.empty()) ::unlink((metaDir + "/" + kv.second.first).c_str());
        if (!kv.second.second.empty()) ::unlink((metaDir + "/" + kv.second.second).c_str());
        continue;
      }
      std::vector<char> resumeBuf;
      if (readFileAll(resumeDir + "/" + hash + ".resume", resumeBuf) && !resumeBuf.empty()) {
        atp.resume_data = resumeBuf;
      }
      // 启动恢复一律暂停：不自动下载，等用户进入磁力页点击播放/开始后再恢复传输
      size_t beforeCount = g_tasks.size();
      const int id = addParamsLocked(atp, g_saveDir, true);
      if (id > 0) {
        try { g_tasks[id]->handle.unset_flags(lt::torrent_flags::auto_managed); } catch (...) {}
        try { g_tasks[id]->handle.pause(); } catch (...) {}
        if (g_tasks.size() > beforeCount) restored++;
        // 若本次来源文件哈希与任务主键不同（历史别名残留），清掉非主键的重复来源文件
        auto tit = g_tasks.find(id);
        if (tit != g_tasks.end() && hash != tit->second->infoHash) {
          const bool isAlias = std::find(tit->second->aliasHashes.begin(),
                                         tit->second->aliasHashes.end(), hash) != tit->second->aliasHashes.end();
          if (isAlias) {
            if (!kv.second.first.empty()) ::unlink((metaDir + "/" + kv.second.first).c_str());
            if (!kv.second.second.empty()) ::unlink((metaDir + "/" + kv.second.second).c_str());
            ::unlink((resumeDir + "/" + hash + ".resume").c_str());
          }
        }
      }
    } catch (...) {}
  }
  if (restored > 0) pushAlert("restored tasks=" + std::to_string(restored));
  return retInt(env, restored);
}

napi_value NapiPoll(napi_env env, napi_callback_info info) {
  (void)info;
  std::string out = "{\"tasks\":[";
  bool first = true;
  std::lock_guard<std::mutex> lk(g_mutex);
  for (auto& kv : g_tasks) {
    TaskInfo* t = kv.second.get();
    refreshTaskStatusLocked(t);
    if (!first) out += ",";
    first = false;
    out += "{\"id\":" + std::to_string(t->id) +
      ",\"infoHash\":\"" + t->infoHash + "\"" +
      ",\"name\":\"" + jsonEscape(t->name) + "\"" +
      ",\"state\":" + std::to_string(t->ltState) +
      ",\"paused\":" + (t->pausedFlag ? "true" : "false") +
      ",\"hasMeta\":" + (t->hasMeta ? "true" : "false") +
      ",\"done\":" + std::to_string(t->done) +
      ",\"total\":" + std::to_string(t->total) +
      ",\"downRate\":" + std::to_string(t->downRate) +
      ",\"peers\":" + std::to_string(t->peers) +
      ",\"seeds\":" + std::to_string(t->seeds) +
      ",\"trkOk\":" + (t->trkOk ? "true" : "false") +
      ",\"trkErr\":\"" + jsonEscape(t->trkErr) + "\"" +
      ",\"lastErr\":\"" + jsonEscape(t->lastErr) + "\"}";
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
  std::vector<std::string> alertSnapshot;
  std::vector<std::string> logSnapshot;
  size_t alertCount = 0;
  size_t logCount = 0;
  {
    // 持锁只做内存快照，文件 IO 与 hilog 输出移到锁外，避免阻塞 poll 与 HTTP 请求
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
    for (const auto& s : g_alerts) {
      out += s + "\n";
      if (alertSnapshot.size() < 12) alertSnapshot.push_back(s);
    }
    out += "=== Session logs ===\n";
    for (const auto& s : g_sessionLogs) {
      out += s + "\n";
      if (logSnapshot.size() < 40) logSnapshot.push_back(s);
    }
    alertCount = g_alerts.size();
    logCount = g_sessionLogs.size();
  }
  LOGI("DIAG alerts=%zu sessionLogs=%zu", alertCount, logCount);
  for (const auto& s : logSnapshot) LOGI("DIAG_LOG %{public}s", s.c_str());
  for (const auto& s : alertSnapshot) LOGI("DIAG_ALERT %{public}s", s.c_str());
  std::vector<char> bytes(out.begin(), out.end());
  writeFileAll(path, bytes);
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
      TaskInfo* t = kv.second.get();
      std::vector<std::string> urls;
      std::vector<int> tiers;
      buildTrackerPlan(t->originalTrackers, urls, tiers);
      std::vector<lt::announce_entry> entries;
      entries.reserve(urls.size());
      for (size_t i = 0; i < urls.size(); ++i) {
        lt::announce_entry ae(urls[i]);
        ae.tier = static_cast<std::uint8_t>(std::min(255, std::max(0, tiers[i])));
        entries.push_back(ae);
      }
      try {
        // 整体替换，避免旧实现只增不删导致每个任务累积数百个失效 tracker
        t->handle.replace_trackers(entries);
        applied += entries.size();
        t->reannounceStep = 0;
        t->lastForceReannounce = std::chrono::steady_clock::now() - std::chrono::seconds(10);
        t->handle.force_reannounce(0, -1);
        if (!t->hasMeta) t->handle.force_dht_announce();
      } catch (...) {}
    }
  }
  LOGI("setTrackers custom=%{public}zu tasksApplied=%{public}zu", g_customTrackers.size(), applied);
  return retInt(env, static_cast<int>(g_customTrackers.size()));
}

napi_value NapiSaveAllResume(napi_env env, napi_callback_info info) {
  (void)info;
  int requested = 0;
  {
    std::lock_guard<std::mutex> lk(g_mutex);
    if (!g_session) return retInt(env, 0);
    for (auto& kv : g_tasks) {
      TaskInfo* t = kv.second.get();
      if (!t || !t->hasMeta) continue;
      if (t->pausedFlag) continue;
      if (t->total > 0 && t->done >= t->total) continue;
      try {
        t->handle.save_resume_data(lt::torrent_handle::save_info_dict);
        requested++;
      } catch (...) {}
    }
  }
  // 退到后台时同时保存 DHT 路由表（锁外执行，避免阻塞会话网络线程）
  saveDhtStateNow();
  return retInt(env, requested);
}

napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"init", nullptr, NapiInit, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"addMagnet", nullptr, NapiAddMagnet, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"addTorrentBuffer", nullptr, NapiAddTorrentBuffer, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"addDhtNodes", nullptr, NapiAddDhtNodes, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"injectTorrent", nullptr, NapiInjectTorrent, nullptr, nullptr, nullptr, napi_default, nullptr},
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
    {"saveAllResume", nullptr, NapiSaveAllResume, nullptr, nullptr, nullptr, napi_default, nullptr},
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
