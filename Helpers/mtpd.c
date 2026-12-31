/*
 * SWizardNeo MTP 文件管理守护进程（特权助手）
 *
 * 随 SWizardNeo.app 预编译打包（Contents/Helpers/mtpd），经 osascript 一次提权以 root 启动，
 * 通过 Unix socket 与应用通信（一行一条命令，字符串字段 base64）。
 * 驱动分离与 Uncached 打开沿用安装路径的已验证做法：
 * libusb 分离内核驱动 -> LIBMTP_Open_Raw_Device_Uncached。
 *
 * 安全边界：socket 位于 UUID 临时目录（0700）内、权限 0600 并移交
 * 给启动用户；单连接；HELLO 必须带一次性 token（读后即删文件）；
 * 上传/下载只允许暂存区内的单层文件名；空闲/断开超时自动退出。
 *
 * 并发模型：独立 socket 读线程只负责收行与置取消标志（设备卡在
 * libmtp 阻塞调用里、进度回调不再触发时，CANCEL 仍能被读到）；
 * 主线程串行执行命令；取消看门狗覆盖一切可能阻塞的 libmtp 调用，
 * 宽限期满重置 USB 打断阻塞，随后主线程在进程内重开会话恢复。
 */
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdint.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <ctype.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <dirent.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <libusb-1.0/libusb.h>
#include <libmtp.h>

#define ROOT_PARENT 0xFFFFFFFFu
#define MAX_LINE 65536
#define IDLE_TIMEOUT_MS (600LL * 1000)
#define DISCONNECT_GRACE_MS (30LL * 1000)
#define AUTH_TIMEOUT_MS (10LL * 1000)
#define MAX_LIFE_MS (4LL * 3600 * 1000)
#define DELETE_MAX_DEPTH 32
#define DELETE_MAX_ITEMS 10000
#define RESOLVE_MAX_DEPTH 64
#define SEND_TIMEOUT_SEC 10
/* 取消宽限：进度回调/检查点先尝试优雅中止，满 3 秒仍阻塞在
 * libmtp 里就重置 USB 打断；重置后 30 秒仍不收尾才退出进程。 */
#define CANCEL_GRACE_MS 3000LL
#define CANCEL_HARD_MS 30000LL
/* 取消后重开会话的总时限（单调时钟）；客户端已断开时只为清理
 * 远端半成品而恢复，用更短时限，尽快释放设备。 */
#define RECOVER_TOTAL_MS 15000LL
#define RECOVER_GONE_MS 8000LL

static LIBMTP_mtpdevice_t *g_dev = NULL; /* 仅主线程访问 */
static int g_libmtp_inited = 0;
static int g_suspended = 0;
static int g_listen_fd = -1;
static _Atomic int g_client_fd = -1;
static _Atomic int g_authenticated = 0;
static _Atomic int g_client_gone = 0;
static _Atomic int g_command_active = 0;
static _Atomic uint64_t g_current_cmd = 0;
static _Atomic int g_cancel_requested = 0;
static _Atomic int64_t g_cancel_deadline_ms = 0;
/* 取消标志指向的命令 id：dispatch 初始化时凭它区分「取消已
 * 针对本条命令到达」与「上一条命令的残留标志」，不覆盖已到
 * 取消。读线程在队列锁内写入，dispatch 在队列锁内读取。 */
static _Atomic uint64_t g_cancel_target_id = 0;
static _Atomic int g_blocking_depth = 0;
static _Atomic int g_session_interrupted = 0;
static _Atomic int64_t g_interrupt_at_ms = 0;
static pthread_mutex_t g_usb_reset_mutex = PTHREAD_MUTEX_INITIALIZER;
/* 恢复会话/清理半成品期间抑制看门狗重置（取消标志仍置位），
 * 但有硬截止：超过仍卡在打开设备里就退出进程释放设备。 */
static _Atomic int g_watchdog_suppressed = 0;
static _Atomic int64_t g_suppress_hard_deadline_ms = 0;
static char g_base_dir[PATH_MAX];
static char g_staging_dir[PATH_MAX];
static char g_socket_path[PATH_MAX];
static char g_token[160];
static uid_t g_owner_uid = 0;
static int g_staging_validated = 0;
static _Atomic int64_t g_started_at_ms = 0;
static _Atomic int64_t g_last_activity_ms = 0;
static _Atomic int64_t g_disconnected_at_ms = 0;
static _Atomic int64_t g_accepted_at_ms = 0;
static int64_t g_last_probe_at_ms = 0; /* 仅主线程 */
static volatile sig_atomic_t g_got_sigterm = 0;

/* 命令队列：单 pending 槽。忙时再来的非 CANCEL 命令回 ERR BUSY，
 * 不静默丢弃。pending 行与预取消 id 由队列锁保护。 */
static pthread_mutex_t g_queue_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_queue_cond = PTHREAD_COND_INITIALIZER;
static char g_pending_line[MAX_LINE];
static int g_has_pending_line = 0;
static _Atomic int g_has_pending_atomic = 0;
static uint64_t g_pending_id = 0;
static uint64_t g_precancel_id = 0;

static int64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void sleep_ms(int64_t ms) {
    if (ms <= 0) return;
    struct timespec ts = {(time_t)(ms / 1000),
                          (long)(ms % 1000) * 1000000L};
    nanosleep(&ts, NULL);
}

/* 取消/断开/信号任一成立，当前命令都应尽快收尾。 */
static int cancel_pending(void) {
    return g_cancel_requested || g_client_gone || g_got_sigterm;
}

/* 可能阻塞的 libmtp 调用统一纳入看门狗覆盖范围。 */
static void begin_blocking(void) { g_blocking_depth++; }
static void end_blocking(void) {
    g_blocking_depth--;
    if (g_blocking_depth == 0) {
        /* 主线程离开阻塞区前，确保旧会话的 USB 重置已经结束。 */
        pthread_mutex_lock(&g_usb_reset_mutex);
        pthread_mutex_unlock(&g_usb_reset_mutex);
    }
}

static void clear_errorstack(void) {
    if (g_dev) LIBMTP_Clear_Errorstack(g_dev);
}

/* ---------- 基础工具 ---------- */

static void on_sigterm(int sig) {
    (void)sig;
    g_got_sigterm = 1;
}

static const char b64_table[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/* OOM 返回 NULL，调用方必须判空（不拿 "-" 冒充内容）。 */
static char *b64_encode(const char *input) {
    if (!input) input = "";
    size_t len = strlen(input);
    if (len == 0) return strdup("-");
    size_t out_len = ((len + 2) / 3) * 4;
    char *out = malloc(out_len + 1);
    if (!out) return NULL;
    size_t i = 0, j = 0;
    while (i < len) {
        uint32_t octet_a = (unsigned char)input[i++];
        uint32_t octet_b = i < len ? (unsigned char)input[i++] : 0;
        uint32_t octet_c = i < len ? (unsigned char)input[i++] : 0;
        uint32_t triple = (octet_a << 16) | (octet_b << 8) | octet_c;
        out[j++] = b64_table[(triple >> 18) & 0x3F];
        out[j++] = b64_table[(triple >> 12) & 0x3F];
        out[j++] = b64_table[(triple >> 6) & 0x3F];
        out[j++] = b64_table[triple & 0x3F];
    }
    size_t mod = len % 3;
    if (mod == 1) { out[out_len - 1] = '='; out[out_len - 2] = '='; }
    else if (mod == 2) { out[out_len - 1] = '='; }
    out[out_len] = '\0';
    return out;
}

static int b64_value(char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

/* 解码到调用方缓冲，成功返回 1。空串用 "-" 表示。
 * 严格校验：填充只能出现在最后一组、解码结果不含 NUL、
 * 超出缓冲直接失败（调用方回错，不截断）。 */
static int b64_decode(const char *input, char *out, size_t out_size) {
    if (!input || out_size == 0) return 0;
    if (strcmp(input, "-") == 0) { out[0] = '\0'; return 1; }
    size_t len = strlen(input);
    if (len == 0 || len % 4 != 0) return 0;
    size_t written = 0;
    for (size_t i = 0; i < len; i += 4) {
        int last = (i + 4 == len);
        int pad = 0;
        if (input[i + 3] == '=') pad++;
        if (input[i + 2] == '=') pad++;
        if (pad > 0 && !last) return 0;
        if (input[i] == '=' || input[i + 1] == '=') return 0;
        int v0 = b64_value(input[i]);
        int v1 = b64_value(input[i + 1]);
        int v2 = pad >= 2 ? 0 : b64_value(input[i + 2]);
        int v3 = pad >= 1 ? 0 : b64_value(input[i + 3]);
        if (v0 < 0 || v1 < 0 || v2 < 0 || v3 < 0) return 0;
        uint32_t triple = ((uint32_t)v0 << 18) | ((uint32_t)v1 << 12) |
                          ((uint32_t)v2 << 6) | (uint32_t)v3;
        char bytes[3] = {
            (char)((triple >> 16) & 0xFF),
            (char)((triple >> 8) & 0xFF),
            (char)(triple & 0xFF)
        };
        for (int k = 0; k < 3 - pad; k++) {
            if (bytes[k] == '\0') return 0;
            if (written + 1 >= out_size) return 0;
            out[written++] = bytes[k];
        }
    }
    out[written] = '\0';
    return 1;
}

/* 严格无符号整数解析：纯数字、无符号、无尾随垃圾、不溢出。 */
static int parse_u64_strict(const char *s, uint64_t *out) {
    if (!s || !*s) return 0;
    for (const char *p = s; *p; p++) {
        if (!isdigit((unsigned char)*p)) return 0;
    }
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(s, &end, 10);
    if (errno == ERANGE || !end || *end != '\0') return 0;
    *out = (uint64_t)v;
    return 1;
}

static int parse_u32_strict(const char *s, uint32_t *out) {
    uint64_t v = 0;
    if (!parse_u64_strict(s, &v) || v > 0xFFFFFFFFull) return 0;
    *out = (uint32_t)v;
    return 1;
}

static int parse_int_range(const char *s, int lo, int hi, int *out) {
    uint64_t v = 0;
    if (!parse_u64_strict(s, &v) || v > (uint64_t)hi || (int64_t)v < lo)
        return 0;
    *out = (int)v;
    return 1;
}

static pthread_mutex_t g_send_mutex = PTHREAD_MUTEX_INITIALIZER;

/* 发送带 SO_SNDTIMEO：客户端不读时 write 超时返回 EAGAIN，
 * 标记断开而不是无限阻塞主线程/读线程。fd 的关闭也走同一把锁，
 * 避免写到已关闭后被复用的 fd。 */
static int send_all(const char *data, size_t len) {
    pthread_mutex_lock(&g_send_mutex);
    int fd = g_client_fd;
    int ok = 1;
    if (fd < 0) {
        ok = 0;
    } else {
        size_t sent = 0;
        while (sent < len) {
            ssize_t n = write(fd, data + sent, len - sent);
            if (n < 0) {
                if (errno == EINTR) continue;
                g_client_gone = 1;
                ok = 0;
                break;
            }
            if (n == 0) {
                g_client_gone = 1;
                ok = 0;
                break;
            }
            sent += (size_t)n;
        }
    }
    pthread_mutex_unlock(&g_send_mutex);
    return ok;
}

/* 发送一行：<id> <body>\n，body 由 printf 格式给出 */
static void send_line(uint64_t id, const char *fmt, ...) {
    char body[8192];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(body, sizeof(body), fmt, ap);
    va_end(ap);
    char line[8448];
    int n = snprintf(line, sizeof(line), "%llu %s\n",
                     (unsigned long long)id, body);
    if (n > 0) send_all(line, (size_t)n < sizeof(line) ? (size_t)n : sizeof(line) - 1);
}

static void send_ok(uint64_t id, const char *fmt, ...) {
    char rest[4096];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(rest, sizeof(rest), fmt, ap);
    va_end(ap);
    if (rest[0]) send_line(id, "OK %s", rest);
    else send_line(id, "OK");
}

static void send_error(uint64_t id, const char *code, const char *fmt, ...) {
    char msg[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    char *encoded = b64_encode(msg);
    send_line(id, "ERR %s %s", code, encoded ? encoded : "-");
    free(encoded);
}

static void send_log_event(const char *fmt, ...) {
    char msg[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    char *encoded = b64_encode(msg);
    send_line(0, "EVT LOG %s", encoded ? encoded : "-");
    free(encoded);
}

/* 取 libmtp 错误栈全文并清空，写入 buf */
static void take_errorstack(char *buf, size_t buf_size) {
    buf[0] = '\0';
    if (!g_dev) {
        snprintf(buf, buf_size, "（无设备）");
        return;
    }
    LIBMTP_error_t *err = LIBMTP_Get_Errorstack(g_dev);
    if (!err) {
        snprintf(buf, buf_size, "（无错误栈）");
        return;
    }
    size_t used = 0;
    for (LIBMTP_error_t *e = err; e; e = e->next) {
        if (used + 1 >= buf_size) break;
        int n = snprintf(buf + used, buf_size - used, "%s%s",
                         used ? "; " : "",
                         e->error_text ? e->error_text : "(null)");
        if (n > 0) used += (size_t)n;
    }
    LIBMTP_Clear_Errorstack(g_dev);
}

/* libmtp 调用失败的统一回复：取消优先，其次按动作报 MTP_ERROR。 */
static void send_mtp_failure(uint64_t id, const char *action,
                             const char *stack) {
    if (cancel_pending()) {
        send_error(id, "CANCELLED", "%s已取消。", action);
    } else {
        send_error(id, "MTP_ERROR", "%s失败：%s", action, stack);
    }
}

/* ---------- 名字与路径校验 ---------- */

/* 返回 NULL 表示合法，否则返回中文原因 */
static const char *validate_name(const char *name) {
    if (!name || name[0] == '\0') return "名称不能为空";
    if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0)
        return "名称不能是 . 或 ..";
    if (strlen(name) > 255) return "名称太长（超过 255 字节）";
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
        if (*p < 0x20 || *p == 0x7F) return "名称包含控制字符";
        if (strchr("/\\<>:\"|?*", *p)) return "名称包含非法字符 / \\ < > : \" | ? *";
    }
    size_t len = strlen(name);
    if (name[len - 1] == '.' || name[len - 1] == ' ')
        return "名称不能以点或空格结尾";
    return NULL;
}

static int has_package_extension(const char *name) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name) return 0;
    const char *ext = dot + 1;
    return strcasecmp(ext, "nsp") == 0 || strcasecmp(ext, "nsz") == 0 ||
           strcasecmp(ext, "xci") == 0 || strcasecmp(ext, "xcz") == 0;
}

/*
 * 暂存区相对路径只允许单层文件名（无斜杠），拼出绝对路径。
 * for_upload=1 时要求是暂存区内、属主为启动用户、非符号链接的普通文件；
 * for_upload=0 时要求目标尚不存在（下载落点）。
 */
static int resolve_staging_path(const char *rel, int for_upload,
                                char *out, size_t out_size) {
    if (!rel || rel[0] == '\0' || strlen(rel) > 255) return 0;
    if (strchr(rel, '/') || strchr(rel, '\\')) return 0;
    if (strcmp(rel, ".") == 0 || strcmp(rel, "..") == 0) return 0;
    for (const unsigned char *p = (const unsigned char *)rel; *p; p++) {
        if (*p < 0x20 || *p == 0x7F) return 0;
    }
    if (snprintf(out, out_size, "%s/%s", g_staging_dir, rel) >= (int)out_size)
        return 0;
    struct stat st;
    if (for_upload) {
        if (lstat(out, &st) != 0) return 0;
        if (!S_ISREG(st.st_mode)) return 0;
        if (st.st_uid != g_owner_uid) return 0;
        char real[PATH_MAX];
        if (!realpath(out, real)) return 0;
        size_t prefix = strlen(g_staging_dir);
        if (strncmp(real, g_staging_dir, prefix) != 0 || real[prefix] != '/')
            return 0;
    } else {
        if (lstat(out, &st) == 0) return 0; /* 已存在则拒绝，防覆盖 */
        if (errno != ENOENT) return 0;
    }
    return 1;
}

/* 退出时清暂存区半成品（下载残片、上传副本）：只删单层普通文件
 * 与符号链接，不跟随链接、不动子目录；目录未通过校验时不碰。 */
static void cleanup_staging(void) {
    if (!g_staging_validated) return;
    DIR *dir = opendir(g_staging_dir);
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 ||
            strcmp(entry->d_name, "..") == 0) continue;
        char path[PATH_MAX];
        if (snprintf(path, sizeof(path), "%s/%s",
                     g_staging_dir, entry->d_name) >= (int)sizeof(path))
            continue;
        struct stat st;
        if (lstat(path, &st) != 0) continue;
        if (S_ISREG(st.st_mode) || S_ISLNK(st.st_mode)) unlink(path);
    }
    closedir(dir);
}

/* ---------- 设备 ---------- */

static void close_device(void) {
    if (g_dev) {
        begin_blocking();
        LIBMTP_Release_Device(g_dev);
        end_blocking();
        g_dev = NULL;
    }
}

/* 轻量探活：只枚举 libusb 设备列表核对 VID/PID，不打开设备。
 * Switch 按 B 退出 MTP 后设备从 USB 总线消失，这里能查出来。 */
static int device_present_on_bus(void) {
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) != 0) return 1; /* 查不了就当还在，不误报断开 */
    libusb_device **list = NULL;
    ssize_t count = libusb_get_device_list(ctx, &list);
    int found = 0;
    if (count >= 0) {
        for (ssize_t i = 0; i < count; i++) {
            struct libusb_device_descriptor desc;
            if (libusb_get_device_descriptor(list[i], &desc) == 0 &&
                desc.idVendor == 0x057E && desc.idProduct == 0x201D) {
                found = 1;
                break;
            }
        }
        libusb_free_device_list(list, 1);
    } else {
        found = 1;
    }
    libusb_exit(ctx);
    return found;
}

/*
 * 设备存活检测：已打开设备且空闲时每 2 秒探一次（命令执行中主线程
 * 阻塞在命令里，不会探，不打扰传输）。设备消失则释放句柄并
 * 主动发 DEVICE_GONE 事件，界面立即变未连接。
 * force=1 时不等间隔（PING 时用）。
 */
static void probe_device_gone(int force) {
    if (!g_dev || g_suspended || g_client_fd < 0 || !g_authenticated) return;
    int64_t now = mono_ms();
    if (!force && now - g_last_probe_at_ms < 2000) return;
    g_last_probe_at_ms = now;
    if (device_present_on_bus()) return;
    close_device();
    char *encoded = b64_encode(
        "Switch 已断开 MTP 连接（可能在 DBI 里按了 B 退出，或 USB 线断开）。");
    send_line(0, "EVT DEVICE_GONE %s", encoded ? encoded : "-");
    free(encoded);
}

/* 打开设备：分离内核驱动 + Uncached 打开（与安装路径相同做法）。
 * 全程纳入看门狗：OPEN 中途取消且卡住时可被重置打断。 */
static int open_device_inner(char *err_buf, size_t err_size) {
    if (g_dev) return 1;
    libusb_context *usb_ctx = NULL;
    if (libusb_init(&usb_ctx) == 0) {
        libusb_device_handle *h =
            libusb_open_device_with_vid_pid(usb_ctx, 0x057E, 0x201D);
        if (h) {
            libusb_set_auto_detach_kernel_driver(h, 1);
            libusb_detach_kernel_driver(h, 0);
            libusb_close(h);
        }
        libusb_exit(usb_ctx);
    }
    if (!g_libmtp_inited) {
        LIBMTP_Init();
        g_libmtp_inited = 1;
    }
    LIBMTP_raw_device_t *rawdevs = NULL;
    int numdevs = 0;
    LIBMTP_error_number_t err = LIBMTP_Detect_Raw_Devices(&rawdevs, &numdevs);
    if (err != LIBMTP_ERROR_NONE || numdevs == 0) {
        snprintf(err_buf, err_size,
                 "未找到 MTP 设备。确认 Switch 已打开 DBI 并启动 MTP 连接"
                 "（Run MTP responder）、USB 线已连接，且没有其他软件占用设备。");
        free(rawdevs);
        return 0;
    }
    int pick = -1;
    for (int i = 0; i < numdevs; i++) {
        if (rawdevs[i].device_entry.vendor_id == 0x057E &&
            rawdevs[i].device_entry.product_id == 0x201D) {
            pick = i;
            break;
        }
    }
    if (pick < 0) {
        snprintf(err_buf, err_size, "找到的 MTP 设备不是 Nintendo Switch。");
        free(rawdevs);
        return 0;
    }
    g_dev = LIBMTP_Open_Raw_Device_Uncached(&rawdevs[pick]);
    free(rawdevs);
    if (!g_dev) {
        snprintf(err_buf, err_size,
                 "打开 MTP 设备失败。确认 DBI 仍在启动 MTP 连接（Run MTP responder）状态后重试。");
        return 0;
    }
    clear_errorstack();
    if (LIBMTP_Get_Storage(g_dev, LIBMTP_STORAGE_SORTBY_NOTSORTED) != 0 ||
        !g_dev->storage) {
        char stack[512];
        take_errorstack(stack, sizeof(stack));
        snprintf(err_buf, err_size, "读取存储列表失败：%s", stack);
        close_device();
        return 0;
    }
    g_suspended = 0;
    return 1;
}

static int open_device(char *err_buf, size_t err_size) {
    begin_blocking();
    int ok = open_device_inner(err_buf, err_size);
    end_blocking();
    return ok;
}

/* 确保设备可用；暂停状态下不自动打开（给安装让路） */
static int require_device(uint64_t id) {
    if (g_dev) return 1;
    if (g_suspended) {
        send_error(id, "DEVICE_GONE",
                   "文件管理已暂停并释放设备（给安装让路），请先恢复连接。");
        return 0;
    }
    char err_buf[1024];
    if (!open_device(err_buf, sizeof(err_buf))) {
        if (cancel_pending())
            send_error(id, "CANCELLED", "连接设备已取消。");
        else
            send_error(id, "NO_DEVICE", "%s", err_buf);
        return 0;
    }
    return 1;
}

/* DBI 存储编号：描述以 "N:" 开头，与语言无关；自定义存储返回 0 */
static int storage_number(const char *desc) {
    if (!desc || !isdigit((unsigned char)desc[0])) return 0;
    char *end = NULL;
    long n = strtol(desc, &end, 10);
    if (!end || *end != ':' || n <= 0 || n > 99) return 0;
    return (int)n;
}

/* 描述缺失/空白，或以数字开头却不是合法 "N:" 编号：无法判定
 * 该存储的写策略，按只读处理（fail-closed）。无编号的非空描述
 * 是 dbi.config 自定义存储，按 AccessCapability 判定。 */
static int storage_desc_unclassifiable(const char *desc) {
    if (!desc) return 1;
    const unsigned char *p = (const unsigned char *)desc;
    while (*p && isspace(*p)) p++;
    if (*p == '\0') return 1;
    if (isdigit(*p) && storage_number(desc) == 0) return 1;
    return 0;
}

static LIBMTP_devicestorage_t *find_storage(uint32_t sid) {
    if (!g_dev) return NULL;
    for (LIBMTP_devicestorage_t *s = g_dev->storage; s; s = s->next) {
        if (s->id == sid) return s;
    }
    /* 链表可能已过期，刷新一次再找 */
    clear_errorstack();
    begin_blocking();
    int ret = LIBMTP_Get_Storage(g_dev, LIBMTP_STORAGE_SORTBY_NOTSORTED);
    end_blocking();
    if (ret == 0) {
        for (LIBMTP_devicestorage_t *s = g_dev->storage; s; s = s->next) {
            if (s->id == sid) return s;
        }
    }
    return NULL;
}

/*
 * 条目是否在 Mods & Cheats 子树内（含该目录本身）：沿 parent
 * 链向上找名为 "Mods & Cheats" 的文件夹。返回 1 在子树内、
 * 0 确实不在、-1 无法确认（元数据读不到/链异常/跨存储）——
 * 调用方对 -1 按只读拒绝（fail-closed），不放行。
 */
static int in_mods_and_cheats_subtree(uint32_t item_id, uint32_t sid) {
    uint32_t current = item_id;
    for (int depth = 0; depth < 64; depth++) {
        if (current == ROOT_PARENT || current == 0) return 0;
        clear_errorstack();
        begin_blocking();
        LIBMTP_file_t *meta = LIBMTP_Get_Filemetadata(g_dev, current);
        end_blocking();
        if (!meta) {
            clear_errorstack();
            return -1;
        }
        int same_storage = meta->storage_id == sid;
        int is_mods = same_storage &&
                      meta->filetype == LIBMTP_FILETYPE_FOLDER &&
                      meta->filename &&
                      strcasecmp(meta->filename, "Mods & Cheats") == 0;
        uint32_t parent = meta->parent_id;
        LIBMTP_destroy_file_t(meta);
        if (!same_storage) return -1;
        if (is_mods) return 1;
        if (parent == current) return -1;
        current = parent;
    }
    return -1;
}

/*
 * 写操作策略（守护进程侧兜底，界面侧同样拦截）：
 * 2/3 NAND、8 相册、9 卡带只读；5/6 安装入口只许往根目录上传
 * 游戏包；7 存档不许改名/建目录；4 已安装游戏仅 Mods & Cheats
 * 子树可写（守护进程沿 parent 链自行判定，不只靠界面）；
 * 未知编号（非 0/1/4/5/6/7 且非 2/3/8/9，如未来 DBI 新增
 * 的 10 号）一律只读 fail-closed，不按 AccessCapability 放行。
 * 上传/建目录还要校验 parent 确实属于该 storage 且是文件夹，
 * 不能拿别的分区的目录 id 绕过只读策略。
 * op: 'u' 上传 'd' 删除 'm' 建目录 'r' 改名
 * parent_id：'u'/'m' 为目标目录，'d'/'r' 为条目所在目录。
 */
static int write_allowed(uint64_t id, uint32_t sid, uint32_t parent_id,
                         char op, const char *upload_name) {
    LIBMTP_devicestorage_t *s = find_storage(sid);
    if (!s) {
        if (cancel_pending())
            send_error(id, "CANCELLED", "操作已取消。");
        else
            send_error(id, "NOT_FOUND", "存储不存在（可能已被 DBI 关闭）。");
        return 0;
    }
    if (storage_desc_unclassifiable(s->StorageDescription)) {
        send_error(id, "READ_ONLY",
                   "该存储的描述缺失或无法识别，已按只读处理。");
        return 0;
    }
    int number = storage_number(s->StorageDescription);
    if (number == 2 || number == 3 || number == 8 || number == 9) {
        send_error(id, "READ_ONLY", "该分区是只读的，不能写入或删除。");
        return 0;
    }
    /* 未知编号 fail-closed：只认 0 自定义、1 SD、4/5/6/7，
     * 其余编号（如 10+）按只读，绝不落到 AccessCapability 放行。 */
    if (number != 0 && number != 1 && number != 4 && number != 5 &&
        number != 6 && number != 7) {
        send_error(id, "READ_ONLY",
                   "该存储编号无法识别，已按只读处理。");
        return 0;
    }
    if (number == 5 || number == 6) {
        if (op != 'u') {
            send_error(id, "READ_ONLY",
                       "安装入口只能上传游戏包，不能删除、改名或建目录。");
            return 0;
        }
        if (!upload_name || !has_package_extension(upload_name)) {
            send_error(id, "INVALID_NAME",
                       "安装入口只接受 .nsp / .nsz / .xci / .xcz 游戏包。");
            return 0;
        }
        if (parent_id != ROOT_PARENT) {
            send_error(id, "PATH_FORBIDDEN",
                       "安装入口只能往根目录上传游戏包。");
            return 0;
        }
        return 1;
    }
    if (number == 7 && (op == 'm' || op == 'r')) {
        send_error(id, "READ_ONLY", "存档区不能新建文件夹或改名。");
        return 0;
    }
    if (number == 4 && op == 'r') {
        send_error(id, "READ_ONLY", "已安装游戏区不能改名。");
        return 0;
    }
    if (number == 4) {
        /* 仅 Mods & Cheats 子树可写：上传/建目录看目标目录，
         * 删除看条目所在目录（删 Mods & Cheats 本身时其父目录
         * 不在子树内，同样拒绝）。无法确认一律拒绝。 */
        int in_subtree = parent_id == ROOT_PARENT
                             ? 0
                             : in_mods_and_cheats_subtree(parent_id, sid);
        if (in_subtree != 1) {
            if (cancel_pending())
                send_error(id, "CANCELLED", "操作已取消。");
            else
                send_error(id, "READ_ONLY",
                           "已安装游戏区仅 Mods & Cheats 目录内可写，"
                           "其余位置已拒绝。");
            return 0;
        }
    }
    /* AccessCapability：0 读写，1 只读不可删，2 只读可删；
     * 未知值按只读。4/7 虚拟视图除外（见上，靠编号规则）。 */
    if (number != 4 && number != 7) {
        unsigned cap = s->AccessCapability;
        int cap_ok = (cap == 0) || (cap == 2 && op == 'd');
        if (!cap_ok) {
            send_error(id, "READ_ONLY", "该存储报告为只读。");
            return 0;
        }
    }
    if ((op == 'u' || op == 'm') && parent_id != ROOT_PARENT) {
        clear_errorstack();
        begin_blocking();
        LIBMTP_file_t *parent = LIBMTP_Get_Filemetadata(g_dev, parent_id);
        end_blocking();
        if (!parent) {
            char stack[1024];
            take_errorstack(stack, sizeof(stack));
            if (cancel_pending())
                send_error(id, "CANCELLED", "操作已取消。");
            else
                send_error(id, "NOT_FOUND", "目标文件夹不存在：%s", stack);
            return 0;
        }
        int parent_ok = parent->storage_id == sid &&
                        parent->filetype == LIBMTP_FILETYPE_FOLDER;
        LIBMTP_destroy_file_t(parent);
        if (!parent_ok) {
            send_error(id, "PATH_FORBIDDEN",
                       "目标目录不属于该存储或不是文件夹，已拒绝。");
            return 0;
        }
    }
    return 1;
}

/* ---------- 目录列举工具 ---------- */

static void free_file_list(LIBMTP_file_t *list) {
    while (list) {
        LIBMTP_file_t *next = list->next;
        LIBMTP_destroy_file_t(list);
        list = next;
    }
}

/*
 * 在一层里按名查找（大小写不敏感，FAT 语义）。
 * 返回 1 找到、0 确实不存在（空目录或无此名）、-1 列举失败
 * （错误栈写入 err_buf）。调用前清错误栈，NULL 才能区分
 * 空目录与出错/断开。
 */
static int find_in_parent(uint32_t sid, uint32_t parent_id, const char *name,
                          uint32_t *out_id, int *out_is_dir,
                          uint64_t *out_size, char *err_buf, size_t err_size) {
    clear_errorstack();
    begin_blocking();
    LIBMTP_file_t *list = LIBMTP_Get_Files_And_Folders(g_dev, sid, parent_id);
    end_blocking();
    if (!list) {
        if (LIBMTP_Get_Errorstack(g_dev)) {
            if (err_buf) take_errorstack(err_buf, err_size);
            else clear_errorstack();
            return -1;
        }
        return 0;
    }
    int found = 0;
    for (LIBMTP_file_t *f = list; f; f = f->next) {
        if (f->filename && strcasecmp(f->filename, name) == 0) {
            if (out_id) *out_id = f->item_id;
            if (out_is_dir) *out_is_dir = (f->filetype == LIBMTP_FILETYPE_FOLDER);
            if (out_size) *out_size = f->filesize;
            found = 1;
            break;
        }
    }
    free_file_list(list);
    return found;
}

/* find_in_parent 列举失败的统一回复：取消 / 断开 / 一般错误。 */
static void send_list_failure(uint64_t id, const char *stack) {
    if (cancel_pending()) {
        send_error(id, "CANCELLED", "列目录已取消。");
    } else if (!device_present_on_bus()) {
        send_error(id, "DEVICE_GONE",
                   "列目录失败（设备可能已断开）：%s", stack);
    } else {
        send_error(id, "MTP_ERROR", "列目录失败：%s", stack);
    }
}

/* ---------- 取消看门狗与会话恢复 ---------- */

/* 重置 USB 设备，打断主线程阻塞在 libmtp 里的 bulk 读/写。
 * 用独立 libusb 上下文打开同一设备（root 下可与 libmtp 的句柄并存），
 * reset 后设备重新枚举，主线程的调用以 USB 错误返回，
 * 随后由主线程关闭旧会话并重开，进程不退出。 */
static void perform_usb_reset(void) {
    for (int attempt = 0; attempt < 3; attempt++) {
        if (g_blocking_depth <= 0 || !g_session_interrupted ||
            g_watchdog_suppressed || !cancel_pending()) return;
        libusb_context *ctx = NULL;
        if (libusb_init(&ctx) != 0) {
            send_log_event("重置 USB 第 %d 次失败（libusb 初始化失败），%s",
                           attempt + 1,
                           attempt < 2 ? "正在重试…" : "已放弃重试。");
            sleep_ms(300);
            continue;
        }
        libusb_device_handle *h =
            libusb_open_device_with_vid_pid(ctx, 0x057E, 0x201D);
        if (!h) {
            libusb_exit(ctx);
            send_log_event("重置 USB 第 %d 次失败（打不开设备，可能正在重新枚举），%s",
                           attempt + 1,
                           attempt < 2 ? "正在重试…" : "已放弃重试。");
            sleep_ms(300);
            continue;
        }
        int rc = libusb_reset_device(h);
        libusb_close(h);
        libusb_exit(ctx);
        if (rc == 0) {
            if (attempt > 0)
                send_log_event("USB 重置重试成功，已通知 Switch 中断当前传输。");
            return;
        }
        send_log_event("重置 USB 第 %d 次失败（%s），%s", attempt + 1,
                       libusb_error_name(rc),
                       attempt < 2 ? "正在重试…" : "已放弃重试。");
        sleep_ms(300);
    }
    send_log_event("重置 USB 多次失败，Switch 可能未收到取消通知；"
                   "若 DBI 仍卡住，请在 Switch 上按 B 退出。");
}

/* USB 调用自身也可能阻塞；独立计时，不依赖重置线程返回。 */
static void *usb_reset_deadline(void *arg) {
    _Atomic int64_t *deadline = arg;
    for (;;) {
        int64_t until = *deadline;
        if (!until) return NULL;
        int64_t remaining = until - mono_ms();
        if (remaining <= 0) {
            if (*deadline) _exit(70);
            return NULL;
        }
        sleep_ms(remaining < 100 ? remaining : 100);
    }
}

static void interrupt_blocked_transfer(void) {
    _Atomic int64_t deadline = g_interrupt_at_ms + CANCEL_HARD_MS;
    pthread_t timer;
    if (pthread_create(&timer, NULL, usb_reset_deadline, &deadline) != 0) {
        /* 无独立计时保障时不进入可能阻塞的 USB 调用；
         * 原看门狗继续检查同一硬截止。 */
        return;
    }
    perform_usb_reset();
    deadline = 0;
    pthread_join(timer, NULL);
}

/* 硬退出前先发 DEVICE_GONE 说明原因，界面不只看到连接莫名断开。 */
static void hard_exit_with_notice(const char *message) {
    char *encoded = b64_encode(message);
    send_line(0, "EVT DEVICE_GONE %s", encoded ? encoded : "-");
    free(encoded);
    cleanup_staging();
    _exit(70);
}

/*
 * 取消看门狗：覆盖一切阻塞在 libmtp 里的命令（传输、列目录、
 * 删除、打开设备等）。取消/断开/信号后宽限期满仍阻塞，就重置
 * USB 打断它，主线程收尾时在进程内重开会话恢复连接。只有重置后
 * 硬截止仍不收尾、或恢复/清理阶段超过硬截止（极端情况），
 * 才退出进程释放设备，客户端会说明原因。
 */
static void *cancel_watchdog(void *arg) {
    (void)arg;
    for (;;) {
        sleep_ms(200);
        int64_t now = mono_ms();
        if (g_watchdog_suppressed) {
            if (g_suppress_hard_deadline_ms > 0 &&
                now >= g_suppress_hard_deadline_ms) {
                fprintf(stderr, "恢复连接超时仍未收尾，守护进程退出释放设备。\n");
                fflush(stderr);
                hard_exit_with_notice(
                    "恢复与 Switch 的连接超时，守护进程已退出并释放设备。"
                    "确认 DBI 仍在启动 MTP 连接（Run MTP responder）后"
                    "点「连接 Switch」重新连接。");
            }
            continue;
        }
        if (g_blocking_depth <= 0) continue;
        if (!cancel_pending()) continue;
        if (g_cancel_deadline_ms == 0)
            g_cancel_deadline_ms = now + CANCEL_GRACE_MS;
        if (!g_session_interrupted && now >= g_cancel_deadline_ms) {
            pthread_mutex_lock(&g_usb_reset_mutex);
            if (g_blocking_depth <= 0 || g_watchdog_suppressed ||
                g_session_interrupted || !cancel_pending() ||
                !g_cancel_deadline_ms || now < g_cancel_deadline_ms) {
                pthread_mutex_unlock(&g_usb_reset_mutex);
                continue;
            }
            g_session_interrupted = 1;
            g_interrupt_at_ms = now;
            fprintf(stderr, "取消后命令未收尾，重置 USB 设备打断并准备重开会话。\n");
            fflush(stderr);
            interrupt_blocked_transfer();
            pthread_mutex_unlock(&g_usb_reset_mutex);
        } else if (g_session_interrupted && g_interrupt_at_ms > 0 &&
                   now - g_interrupt_at_ms >= CANCEL_HARD_MS) {
            fprintf(stderr, "重置 USB 后命令仍未收尾，守护进程退出释放设备。\n");
            fflush(stderr);
            hard_exit_with_notice(
                "取消后 Switch 长时间无响应，守护进程已退出并释放设备。"
                "确认 DBI 仍在启动 MTP 连接（Run MTP responder）后"
                "点「连接 Switch」重新连接。");
        }
    }
    return NULL;
}

static uint64_t g_progress_last_sent = 0;
static int64_t g_progress_last_at_ms = 0;

static int progress_callback(uint64_t sent, uint64_t total, const void *data) {
    (void)data;
    int64_t now = mono_ms();
    g_last_activity_ms = now; /* 长传输不能触发空闲超时 */
    if (sent >= total || sent - g_progress_last_sent >= 262144 ||
        now - g_progress_last_at_ms >= 1000) {
        send_line(g_current_cmd, "EVT PROGRESS %llu %llu",
                  (unsigned long long)sent, (unsigned long long)total);
        g_progress_last_sent = sent;
        g_progress_last_at_ms = now;
    }
    /* CANCEL 由独立读线程置标志，这里只查标志中止传输。 */
    if (cancel_pending()) return 1;
    return 0;
}

static void reset_progress(void) {
    g_progress_last_sent = 0;
    g_progress_last_at_ms = 0;
}

/*
 * 取消后恢复连接：中途停发会让 MTP 会话失步（设备还在等剩余数据），
 * 无论命令是及时返回还是被看门狗重置打断，都关闭旧会话并在进程内
 * 重开（重新分离驱动 + 打开 + 读存储），socket 不断、不用再输密码。
 * 设备重置后重新枚举需要时间，总时限用单调时钟计量；
 * 恢复途中客户端断开或收到信号立即放弃（cleanup_mode=1 表示
 * 客户端已断开、只为清理半成品而恢复，不因断开放弃，但时限更短）。
 */
static int recover_session_after_cancel(int cleanup_mode, int failed) {
    int64_t budget = cleanup_mode ? RECOVER_GONE_MS : RECOVER_TOTAL_MS;
    int64_t deadline = mono_ms() + budget;
    g_suppress_hard_deadline_ms = deadline + 10000;
    g_watchdog_suppressed = 1;
    if (!g_client_gone)
        send_log_event(failed
            ? "传输失败，正在恢复与 Switch 的连接并清理半成品…"
            : "操作已取消，正在恢复与 Switch 的连接…");
    close_device();
    int recovered = 0;
    for (;;) {
        if (g_got_sigterm) break;
        if (!cleanup_mode && g_client_gone) break;
        int64_t now = mono_ms();
        if (now >= deadline) break;
        char err_buf[1024];
        if (open_device(err_buf, sizeof(err_buf))) {
            recovered = 1;
            break;
        }
        int64_t remain = deadline - mono_ms();
        if (remain <= 0) break;
        sleep_ms(remain < 500 ? remain : 500);
    }
    if (recovered) {
        g_session_interrupted = 0;
        g_interrupt_at_ms = 0;
        if (!g_client_gone) {
            /* 无主事件：重开会话后旧对象 ID 失效，先通知客户端作废排队请求。 */
            send_error(0, "SESSION_REOPENED", "%s", "SESSION_REOPENED");
            send_log_event("已恢复连接，可继续浏览文件。");
        }
    }
    g_watchdog_suppressed = 0;
    g_suppress_hard_deadline_ms = 0;
    return recovered;
}

/* ---------- 命令处理 ---------- */

/* 返回 0 表示编码 OOM，调用方回内存不足错误。 */
static int send_storage_item(uint64_t id, LIBMTP_devicestorage_t *s) {
    char *desc = b64_encode(s->StorageDescription ? s->StorageDescription : "");
    char *volume = b64_encode(s->VolumeIdentifier ? s->VolumeIdentifier : "");
    if (!desc || !volume) {
        free(desc);
        free(volume);
        return 0;
    }
    send_line(id, "ITEM %u %u %llu %llu %s %s",
              s->id, (unsigned)s->AccessCapability,
              (unsigned long long)s->MaxCapacity,
              (unsigned long long)s->FreeSpaceInBytes, desc, volume);
    free(desc);
    free(volume);
    return 1;
}

static int send_file_item(uint64_t id, uint32_t sid, LIBMTP_file_t *f) {
    char *name = b64_encode(f->filename ? f->filename : "");
    if (!name) return 0;
    send_line(id, "ITEM %u %u %u %d %llu %lld %u %s",
              f->item_id, f->parent_id, sid,
              f->filetype == LIBMTP_FILETYPE_FOLDER ? 1 : 0,
              (unsigned long long)f->filesize,
              (long long)f->modificationdate,
              (unsigned)f->filetype, name);
    free(name);
    return 1;
}

static void cmd_list_storages(uint64_t id) {
    if (!require_device(id)) return;
    clear_errorstack();
    begin_blocking();
    int ret = LIBMTP_Get_Storage(g_dev, LIBMTP_STORAGE_SORTBY_NOTSORTED);
    end_blocking();
    if (ret != 0) {
        char stack[1024];
        take_errorstack(stack, sizeof(stack));
        send_mtp_failure(id, "读取存储列表", stack);
        return;
    }
    int count = 0;
    for (LIBMTP_devicestorage_t *s = g_dev->storage; s; s = s->next) {
        if (!send_storage_item(id, s)) {
            send_error(id, "MTP_ERROR", "守护进程内存不足。");
            return;
        }
        count++;
    }
    send_ok(id, "%d", count);
}

/* 设备基本信息：PTP DeviceInfo 字段（制造商/型号/设备版本/序列号/友好名）。
 * 大气层版本不在 MTP 协议里，拿不到不编造；未报告的字段回空串。
 * 序列号只回给应用界面显示，不写日志。 */
static void cmd_device_info(uint64_t id) {
    if (!require_device(id)) return;
    char *values[5];
    char *(*getters[5])(LIBMTP_mtpdevice_t *) = {
        LIBMTP_Get_Manufacturername, LIBMTP_Get_Modelname,
        LIBMTP_Get_Deviceversion, LIBMTP_Get_Serialnumber,
        LIBMTP_Get_Friendlyname
    };
    for (int i = 0; i < 5; i++) {
        clear_errorstack();
        begin_blocking();
        values[i] = getters[i](g_dev);
        end_blocking();
        clear_errorstack();
    }
    if (cancel_pending()) {
        for (int i = 0; i < 5; i++) free(values[i]);
        send_error(id, "CANCELLED", "读取设备信息已取消。");
        return;
    }
    char *encoded[5] = {NULL, NULL, NULL, NULL, NULL};
    int oom = 0;
    for (int i = 0; i < 5; i++) {
        encoded[i] = b64_encode(values[i] ? values[i] : "");
        if (!encoded[i]) oom = 1;
    }
    if (oom) {
        send_error(id, "MTP_ERROR", "守护进程内存不足。");
    } else {
        send_ok(id, "%s %s %s %s %s", encoded[0], encoded[1], encoded[2],
                encoded[3], encoded[4]);
    }
    for (int i = 0; i < 5; i++) {
        free(values[i]);
        free(encoded[i]);
    }
}

static void cmd_list(uint64_t id, uint32_t sid, uint32_t parent_id) {
    if (!require_device(id)) return;
    if (!find_storage(sid)) {
        if (cancel_pending())
            send_error(id, "CANCELLED", "列目录已取消。");
        else
            send_error(id, "NOT_FOUND", "存储不存在（可能已被 DBI 关闭）。");
        return;
    }
    clear_errorstack();
    begin_blocking();
    LIBMTP_file_t *list = LIBMTP_Get_Files_And_Folders(g_dev, sid, parent_id);
    end_blocking();
    if (!list) {
        /* 调用前已清错误栈：有错误栈才是出错/断开，无则是空目录 */
        if (LIBMTP_Get_Errorstack(g_dev)) {
            char stack[1024];
            take_errorstack(stack, sizeof(stack));
            send_list_failure(id, stack);
            return;
        }
        if (cancel_pending()) {
            send_error(id, "CANCELLED", "列目录已取消。");
            return;
        }
        send_ok(id, "0 0");
        return;
    }
    int count = 0;
    for (LIBMTP_file_t *f = list; f; f = f->next) {
        if (cancel_pending()) {
            free_file_list(list);
            send_error(id, "CANCELLED", "列目录已取消。");
            return;
        }
        if (!send_file_item(id, sid, f)) {
            free_file_list(list);
            send_error(id, "MTP_ERROR", "守护进程内存不足。");
            return;
        }
        count++;
    }
    free_file_list(list);
    send_ok(id, "%d 0", count);
}

static void cmd_stat(uint64_t id, uint32_t item_id) {
    if (!require_device(id)) return;
    clear_errorstack();
    begin_blocking();
    LIBMTP_file_t *f = LIBMTP_Get_Filemetadata(g_dev, item_id);
    end_blocking();
    if (!f) {
        char stack[1024];
        take_errorstack(stack, sizeof(stack));
        if (cancel_pending())
            send_error(id, "CANCELLED", "读取条目信息已取消。");
        else
            send_error(id, "NOT_FOUND", "条目不存在：%s", stack);
        return;
    }
    char *name = b64_encode(f->filename ? f->filename : "");
    if (!name) {
        send_error(id, "MTP_ERROR", "守护进程内存不足。");
    } else {
        send_ok(id, "%u %u %u %d %llu %lld %u %s",
                f->item_id, f->parent_id, f->storage_id,
                f->filetype == LIBMTP_FILETYPE_FOLDER ? 1 : 0,
                (unsigned long long)f->filesize,
                (long long)f->modificationdate,
                (unsigned)f->filetype, name);
    }
    free(name);
    LIBMTP_destroy_file_t(f);
}

static void cmd_resolve(uint64_t id, uint32_t sid, const char *path) {
    if (!require_device(id)) return;
    if (!find_storage(sid)) {
        if (cancel_pending())
            send_error(id, "CANCELLED", "解析路径已取消。");
        else
            send_error(id, "NOT_FOUND", "存储不存在（可能已被 DBI 关闭）。");
        return;
    }
    if (!path || path[0] == '\0') {
        send_ok(id, "%u 1", ROOT_PARENT);
        return;
    }
    /* 路径严格校验：不许首尾斜杠、空段、. / .. 段、超长段、过深。
     * 超长路径在解码阶段已回错，这里不做截断。 */
    size_t path_len = strlen(path);
    if (path[0] == '/' || path[path_len - 1] == '/' ||
        strstr(path, "//") != NULL) {
        send_error(id, "BAD_REQUEST", "RESOLVE 路径不合规：%s", path);
        return;
    }
    char buf[4096];
    if (path_len >= sizeof(buf)) {
        send_error(id, "BAD_REQUEST", "RESOLVE 路径过长。");
        return;
    }
    memcpy(buf, path, path_len + 1);
    uint32_t parent = ROOT_PARENT;
    int is_dir = 1;
    int depth = 0;
    char *save = NULL;
    for (char *tok = strtok_r(buf, "/", &save); tok;
         tok = strtok_r(NULL, "/", &save)) {
        depth++;
        if (depth > RESOLVE_MAX_DEPTH || strlen(tok) > 255 ||
            strcmp(tok, ".") == 0 || strcmp(tok, "..") == 0) {
            send_error(id, "BAD_REQUEST", "RESOLVE 路径不合规：%s", path);
            return;
        }
        if (!is_dir) {
            send_error(id, "NOT_FOUND", "路径不存在：%s", path);
            return;
        }
        if (cancel_pending()) {
            send_error(id, "CANCELLED", "解析路径已取消。");
            return;
        }
        uint32_t found = 0;
        int found_dir = 0;
        char stack[1024];
        int rc = find_in_parent(sid, parent, tok, &found, &found_dir,
                                NULL, stack, sizeof(stack));
        if (rc < 0) {
            send_list_failure(id, stack);
            return;
        }
        if (rc == 0) {
            send_error(id, "NOT_FOUND", "路径不存在：%s", path);
            return;
        }
        parent = found;
        is_dir = found_dir;
    }
    send_ok(id, "%u %d", parent, is_dir);
}

static void cmd_mkdir(uint64_t id, uint32_t sid, uint32_t parent_id,
                      const char *name) {
    if (!require_device(id)) return;
    const char *invalid = validate_name(name);
    if (invalid) {
        send_error(id, "INVALID_NAME", "%s", invalid);
        return;
    }
    if (!write_allowed(id, sid, parent_id, 'm', NULL)) return;
    uint32_t existing = 0;
    int existing_is_dir = 0;
    char stack[1024];
    int rc = find_in_parent(sid, parent_id, name, &existing,
                            &existing_is_dir, NULL, stack, sizeof(stack));
    if (rc < 0) {
        send_list_failure(id, stack);
        return;
    }
    if (rc > 0) {
        if (existing_is_dir) {
            send_ok(id, "%u 1", existing);
        } else {
            send_error(id, "EXISTS", "同名文件已存在：%s", name);
        }
        return;
    }
    if (cancel_pending()) {
        send_error(id, "CANCELLED", "新建文件夹已取消。");
        return;
    }
    char name_copy[512];
    memcpy(name_copy, name, strlen(name) + 1); /* validate_name 已限 255 */
    clear_errorstack();
    begin_blocking();
    uint32_t new_id = LIBMTP_Create_Folder(g_dev, name_copy, parent_id, sid);
    end_blocking();
    if (!new_id) {
        take_errorstack(stack, sizeof(stack));
        if (cancel_pending())
            send_error(id, "CANCELLED",
                       "新建文件夹已取消（是否已创建请刷新确认）。");
        else
            send_error(id, "MTP_ERROR", "新建文件夹失败：%s", stack);
        return;
    }
    /* 列一遍父目录，刷新 DBI 的路径映射，随后往新目录上传更稳 */
    if (!cancel_pending()) {
        clear_errorstack();
        begin_blocking();
        LIBMTP_file_t *refresh =
            LIBMTP_Get_Files_And_Folders(g_dev, sid, parent_id);
        end_blocking();
        free_file_list(refresh);
        clear_errorstack();
    }
    send_ok(id, "%u 0", new_id);
}

/*
 * 删除远端半成品（取消上传后清理）：优先按已知 item_id 并核对
 * 所属 storage/parent/文件名，核对不上再按名在父目录里找。
 * 返回 1 已删除、0 未找到（可能已被 DBI 消费）、
 * 2 同名的是目录（不是半成品文件，上层按未找到处理，
 * 绝不报删除失败、更不许删目录）、-1 删除失败。
 * 调用期间看门狗应处于抑制状态（取消标志仍置位）。
 */
static int delete_remote_partial(uint32_t sid, uint32_t parent_id,
                                 const char *name, uint32_t known_id) {
    uint32_t target = 0;
    if (known_id) {
        clear_errorstack();
        begin_blocking();
        LIBMTP_file_t *meta = LIBMTP_Get_Filemetadata(g_dev, known_id);
        end_blocking();
        if (meta) {
            if (meta->storage_id == sid && meta->parent_id == parent_id &&
                meta->filename && strcasecmp(meta->filename, name) == 0 &&
                meta->filetype != LIBMTP_FILETYPE_FOLDER) {
                target = known_id;
            }
            LIBMTP_destroy_file_t(meta);
        }
        clear_errorstack();
    }
    if (!target) {
        int is_dir = 0;
        int rc = find_in_parent(sid, parent_id, name, &target, &is_dir,
                                NULL, NULL, 0);
        if (rc <= 0) return rc == 0 ? 0 : -1;
        if (is_dir) return 2; /* 同名目录：独立码，上层按未找到处理 */
    }
    clear_errorstack();
    begin_blocking();
    int ret = LIBMTP_Delete_Object(g_dev, target);
    end_blocking();
    clear_errorstack();
    return ret == 0 ? 1 : -1;
}

/* 会话重开后对象 ID 失效；上传前保存从根目录开始的路径分量。 */
static char *snapshot_upload_parent(uint32_t sid, uint32_t parent_id,
                                    char *buf, size_t capacity) {
    char *p = buf + capacity;
    *--p = '\0';
    while (parent_id && parent_id != LIBMTP_FILES_AND_FOLDERS_ROOT) {
        if (cancel_pending()) return NULL;
        clear_errorstack();
        begin_blocking();
        LIBMTP_file_t *f = LIBMTP_Get_Filemetadata(g_dev, parent_id);
        end_blocking();
        clear_errorstack();
        if (!f) return NULL;
        if (f->storage_id != sid || f->item_id != parent_id ||
            f->filetype != LIBMTP_FILETYPE_FOLDER ||
            !f->filename || !f->filename[0]) {
            LIBMTP_destroy_file_t(f);
            return NULL;
        }
        size_t n = strlen(f->filename) + 1;
        if (n > (size_t)(p - buf)) {
            LIBMTP_destroy_file_t(f);
            return NULL;
        }
        p -= n;
        memcpy(p, f->filename, n);
        parent_id = f->parent_id;
        LIBMTP_destroy_file_t(f);
    }
    return p;
}

static int resolve_upload_parent(uint32_t sid, const char *path,
                                 uint32_t *parent_id) {
    if (!path || !find_storage(sid)) return 0;
    uint32_t current = LIBMTP_FILES_AND_FOLDERS_ROOT;
    while (*path) {
        uint32_t child = 0;
        int is_dir = 0;
        int rc = find_in_parent(sid, current, path, &child, &is_dir,
                                NULL, NULL, 0);
        if (rc <= 0 || !is_dir || !child ||
            child == LIBMTP_FILES_AND_FOLDERS_ROOT) return 0;
        current = child;
        path += strlen(path) + 1;
    }
    *parent_id = current;
    return 1;
}

static void cmd_upload(uint64_t id, uint32_t sid, uint32_t parent_id,
                       const char *name, const char *staging_rel,
                       uint64_t size, int overwrite) {
    if (!require_device(id)) return;
    const char *invalid = validate_name(name);
    if (invalid) {
        send_error(id, "INVALID_NAME", "%s", invalid);
        return;
    }
    LIBMTP_devicestorage_t *storage = find_storage(sid);
    int is_install = storage &&
        (storage_number(storage->StorageDescription) == 5 ||
         storage_number(storage->StorageDescription) == 6);
    if (!write_allowed(id, sid, parent_id, 'u', name)) return;
    char local_path[PATH_MAX];
    if (!resolve_staging_path(staging_rel, 1, local_path, sizeof(local_path))) {
        send_error(id, "PATH_FORBIDDEN", "暂存文件不合规，已拒绝上传。");
        return;
    }
    struct stat st;
    if (stat(local_path, &st) != 0 || (uint64_t)st.st_size != size) {
        send_error(id, "IO_ERROR", "暂存文件大小与声明不一致，已拒绝上传。");
        return;
    }
    int replaced = 0;
    uint32_t existing = 0;
    int existing_is_dir = 0;
    char stack[1024];
    int rc = find_in_parent(sid, parent_id, name, &existing,
                            &existing_is_dir, NULL, stack, sizeof(stack));
    if (rc < 0) {
        send_list_failure(id, stack);
        return;
    }
    if (rc > 0) {
        if (existing_is_dir) {
            send_error(id, "EXISTS", "同名文件夹已存在，不能覆盖：%s", name);
            return;
        }
        if (overwrite == 2) {
            send_ok(id, "0 0 1");
            return;
        }
        if (overwrite != 1) {
            send_error(id, "EXISTS", "同名文件已存在：%s", name);
            return;
        }
    }
    LIBMTP_file_t *meta = LIBMTP_new_file_t();
    if (!meta) {
        send_error(id, "MTP_ERROR", "守护进程内存不足。");
        return;
    }
    meta->filename = strdup(name);
    if (!meta->filename) {
        LIBMTP_destroy_file_t(meta);
        send_error(id, "MTP_ERROR", "守护进程内存不足。");
        return;
    }
    if (rc > 0) {
        if (cancel_pending()) {
            LIBMTP_destroy_file_t(meta);
            send_error(id, "CANCELLED", "上传已取消。");
            return;
        }
        /* DBI 拒绝直接同名覆盖，必须先删再发（真机已验证） */
        clear_errorstack();
        begin_blocking();
        int del_ret = LIBMTP_Delete_Object(g_dev, existing);
        end_blocking();
        if (del_ret != 0) {
            take_errorstack(stack, sizeof(stack));
            if (cancel_pending())
                send_error(id, "CANCELLED",
                           "上传已取消（原文件是否已删除请刷新确认）。");
            else
                send_error(id, "MTP_ERROR", "覆盖前删除旧文件失败：%s", stack);
            LIBMTP_destroy_file_t(meta);
            return;
        }
        replaced = 1;
    }
    if (cancel_pending()) {
        LIBMTP_destroy_file_t(meta);
        send_error(id, "CANCELLED", "上传已取消。%s",
                   replaced ? "注意：原文件已在覆盖前删除。" : "");
        return;
    }
    meta->filesize = size;
    meta->filetype = LIBMTP_FILETYPE_UNKNOWN;
    meta->parent_id = parent_id;
    meta->storage_id = sid;
    char parent_path[PATH_MAX];
    const char *saved_parent = snapshot_upload_parent(
        sid, parent_id, parent_path, sizeof(parent_path));
    if (cancel_pending()) {
        LIBMTP_destroy_file_t(meta);
        send_error(id, "CANCELLED", "上传已取消。%s",
                   replaced ? "注意：原文件已在覆盖前删除。" : "");
        return;
    }
    reset_progress();
    clear_errorstack();
    begin_blocking();
    int ret = LIBMTP_Send_File_From_File(g_dev, local_path, meta,
                                         progress_callback, NULL);
    end_blocking();
    uint32_t new_id = meta->item_id;
    LIBMTP_destroy_file_t(meta);

    if (ret == 0) {
        if (cancel_pending()) {
            /* 取消在收尾阶段到达、libmtp 仍报成功：删掉已落地文件，
             * 按取消回复，不冒充成功。会话本身已正常收尾，不用重开。 */
            g_suppress_hard_deadline_ms = mono_ms() + 15000;
            g_watchdog_suppressed = 1;
            int partial = delete_remote_partial(sid, parent_id, name, new_id);
            g_watchdog_suppressed = 0;
            g_suppress_hard_deadline_ms = 0;
            /* partial==2 同名目录按未找到处理，不报删除失败 */
            send_error(id, "CANCELLED", "上传已取消。%s%s%s",
                       replaced ? "注意：原文件已在覆盖前删除。" : "",
                       partial < 0 ? "已落地文件删除失败，请手动删除。" : "",
                       is_install
                           ? "安装入口已接收的游戏包可能已开始安装，请以 Switch 显示为准。" : "");
            return;
        }
        if (!new_id) {
            uint32_t found = 0;
            if (find_in_parent(sid, parent_id, name, &found, NULL, NULL,
                               NULL, 0) > 0)
                new_id = found;
        }
        send_ok(id, "%u %d 0", new_id, replaced);
        return;
    }

    if (cancel_pending()) {
        /* 中途中止会让会话失步：先重开会话，再删远端半成品。
         * 客户端已断开时也做（时限更短），随后主循环释放设备；
         * 收到信号则 recover 立即放弃、进程退出。 */
        int cleanup_mode = g_client_gone ? 1 : 0;
        int recovered = recover_session_after_cancel(cleanup_mode, 0);
        int partial = 0;
        if (recovered) {
            g_suppress_hard_deadline_ms = mono_ms() + 15000;
            g_watchdog_suppressed = 1;
            partial = resolve_upload_parent(sid, saved_parent, &parent_id)
                ? delete_remote_partial(sid, parent_id, name, 0)
                : -1;
            g_watchdog_suppressed = 0;
            g_suppress_hard_deadline_ms = 0;
        }
        if (!recovered && !g_client_gone && !g_got_sigterm) {
            send_error(id, "DEVICE_GONE",
                       "上传已取消，但与 Switch 的连接未能自动恢复。"
                       "确认 DBI 仍在启动 MTP 连接（Run MTP responder）后"
                       "点「连接 Switch」重新连接，不用再输管理员密码。%s",
                       replaced ? "注意：原文件已在覆盖前删除。" : "");
            return;
        }
        /* partial==2 同名目录按未找到处理，不报留有半成品 */
        send_error(id, "CANCELLED", "上传已取消。%s%s%s",
                   replaced ? "注意：原文件已在覆盖前删除。" : "",
                   partial < 0 || !recovered
                       ? "远端可能留有半成品文件，请刷新后手动删除。" : "",
                   is_install
                       ? "安装入口已接收的游戏包可能已开始安装，请以 Switch 显示为准。" : "");
        return;
    }

    take_errorstack(stack, sizeof(stack));
    /* 非取消失败同样可能让会话失步并留半成品：先重开会话，
     * 再清理半成品，不凭目录元数据将传输失败改判成功。
     * 恢复失败回 DEVICE_GONE，界面据此停批并自动重连。 */
    int recovered = recover_session_after_cancel(0, 1);
    int partial = -1;
    if (recovered) {
        g_suppress_hard_deadline_ms = mono_ms() + 15000;
        g_watchdog_suppressed = 1;
        int resolved = resolve_upload_parent(sid, saved_parent, &parent_id);
        g_watchdog_suppressed = 0;
        g_suppress_hard_deadline_ms = 0;
        if (!resolved) goto upload_cleanup_result;
    }
    if (!recovered) {
        if (!g_client_gone && !g_got_sigterm) {
            send_error(id, "DEVICE_GONE",
                       "上传失败：%s。与 Switch 的连接未能自动恢复，"
                       "文件是否已落地请刷新确认。确认 DBI 仍在启动 "
                       "MTP 连接（Run MTP responder）后点「连接 Switch」"
                       "重新连接，不用再输管理员密码。%s",
                       stack,
                       replaced ? "注意：原文件已在覆盖前删除。" : "");
        } else {
            send_error(id, "MTP_ERROR", "上传失败：%s", stack);
        }
        return;
    }
    g_suppress_hard_deadline_ms = mono_ms() + 15000;
    g_watchdog_suppressed = 1;
    partial = delete_remote_partial(sid, parent_id, name, 0);
    g_watchdog_suppressed = 0;
    g_suppress_hard_deadline_ms = 0;
upload_cleanup_result:
    send_error(id, "MTP_ERROR", "上传失败：%s%s%s%s", stack,
               replaced ? "。注意：原文件已在覆盖前删除。" : "",
               partial < 0
                   ? "远端可能留有半成品文件，请刷新后手动删除。"
                   : partial == 1
                       ? "已清理远端半成品并恢复连接。"
                       /* 0 未找到 / 2 同名目录：都按未找到处理，
                        * 不冒称已清理。 */
                       : "远端未找到半成品文件，连接已恢复。",
               is_install
                   ? "安装入口已接收的游戏包可能已开始安装，请以 Switch 显示为准。" : "");
}

static void cmd_download(uint64_t id, uint32_t item_id, const char *staging_rel) {
    if (!require_device(id)) return;
    char local_path[PATH_MAX];
    if (!resolve_staging_path(staging_rel, 0, local_path, sizeof(local_path))) {
        send_error(id, "PATH_FORBIDDEN", "下载落点不合规，已拒绝。");
        return;
    }
    if (cancel_pending()) {
        send_error(id, "CANCELLED", "下载已取消。");
        return;
    }
    reset_progress();
    clear_errorstack();
    begin_blocking();
    int ret = LIBMTP_Get_File_To_File(g_dev, item_id, local_path,
                                      progress_callback, NULL);
    end_blocking();
    if (ret == 0 && cancel_pending()) {
        /* 取消在收尾阶段到达：删本地落点，按取消回复。 */
        unlink(local_path);
        send_error(id, "CANCELLED", "下载已取消。");
        return;
    }
    if (ret != 0) {
        unlink(local_path);
        if (cancel_pending()) {
            if (!g_client_gone && !g_got_sigterm &&
                !recover_session_after_cancel(0, 0)) {
                send_error(id, "DEVICE_GONE",
                           "下载已取消，但与 Switch 的连接未能自动恢复。"
                           "确认 DBI 仍在启动 MTP 连接（Run MTP responder）后"
                           "点「连接 Switch」重新连接，不用再输管理员密码。");
                return;
            }
            send_error(id, "CANCELLED", "下载已取消。");
            return;
        }
        char stack[1024];
        take_errorstack(stack, sizeof(stack));
        /* 非取消失败同样可能让会话失步：重开会话再回复，
         * 恢复失败回 DEVICE_GONE，界面据此停批并自动重连。 */
        if (!g_client_gone && !g_got_sigterm) {
            if (!recover_session_after_cancel(0, 1)) {
                send_error(id, "DEVICE_GONE",
                           "下载失败：%s。与 Switch 的连接未能自动恢复。"
                           "确认 DBI 仍在启动 MTP 连接（Run MTP responder）后"
                           "点「连接 Switch」重新连接，不用再输管理员密码。",
                           stack);
                return;
            }
            send_error(id, "MTP_ERROR", "下载失败：%s（已恢复连接）", stack);
            return;
        }
        send_error(id, "MTP_ERROR", "下载失败：%s", stack);
        return;
    }
    chmod(local_path, 0644);
    if (chown(local_path, g_owner_uid, (gid_t)-1) != 0) {
        /* 移交失败不致命，应用仍可读暂存区 */
    }
    struct stat st;
    uint64_t size = stat(local_path, &st) == 0 ? (uint64_t)st.st_size : 0;
    send_ok(id, "%llu", (unsigned long long)size);
}

typedef struct {
    int deleted;
    int failed;
    int cancelled;
} DeleteStats;

static void delete_recursive(uint32_t sid, uint32_t item_id, int is_dir,
                             int depth, DeleteStats *stats) {
    if (stats->cancelled) return;
    if (cancel_pending()) {
        stats->cancelled = 1;
        return;
    }
    if (depth > DELETE_MAX_DEPTH ||
        stats->deleted + stats->failed >= DELETE_MAX_ITEMS) {
        stats->failed++;
        return;
    }
    if (is_dir) {
        clear_errorstack();
        begin_blocking();
        LIBMTP_file_t *children =
            LIBMTP_Get_Files_And_Folders(g_dev, sid, item_id);
        end_blocking();
        if (!children && LIBMTP_Get_Errorstack(g_dev)) {
            /* 列子目录失败（断开/出错）：不删父目录，避免误删或误报 */
            clear_errorstack();
            if (cancel_pending()) stats->cancelled = 1;
            else stats->failed++;
            return;
        }
        /* 先抄下子条目再递归，避免边删边遍历链表 */
        typedef struct { uint32_t id; int is_dir; } Child;
        Child *kids = NULL;
        size_t kid_count = 0, kid_cap = 0;
        int oom = 0;
        for (LIBMTP_file_t *f = children; f; f = f->next) {
            if (kid_count == kid_cap) {
                size_t new_cap = kid_cap ? kid_cap * 2 : 32;
                Child *grown = realloc(kids, new_cap * sizeof(Child));
                if (!grown) {
                    oom = 1;
                    break;
                }
                kids = grown;
                kid_cap = new_cap;
            }
            kids[kid_count].id = f->item_id;
            kids[kid_count].is_dir = (f->filetype == LIBMTP_FILETYPE_FOLDER);
            kid_count++;
        }
        free_file_list(children);
        if (oom) {
            free(kids);
            stats->failed++;
            return; /* 子条目没抄全，不删父目录 */
        }
        int failed_before = stats->failed;
        for (size_t i = 0; i < kid_count; i++) {
            if (cancel_pending()) {
                stats->cancelled = 1;
                free(kids);
                return;
            }
            delete_recursive(sid, kids[i].id, kids[i].is_dir, depth + 1, stats);
            if (stats->cancelled) {
                free(kids);
                return;
            }
        }
        free(kids);
        if (stats->failed > failed_before) {
            /* 有子条目没删掉，父目录保留并计一次失败 */
            stats->failed++;
            return;
        }
    }
    if (cancel_pending()) {
        stats->cancelled = 1;
        return;
    }
    if (stats->deleted + stats->failed >= DELETE_MAX_ITEMS) {
        stats->failed++;
        return;
    }
    clear_errorstack();
    begin_blocking();
    int ret = LIBMTP_Delete_Object(g_dev, item_id);
    end_blocking();
    if (ret == 0) {
        stats->deleted++;
        if (stats->deleted % 20 == 0) {
            send_line(g_current_cmd, "EVT PROGRESS %d 0", stats->deleted);
        }
    } else {
        clear_errorstack();
        if (cancel_pending()) stats->cancelled = 1;
        else stats->failed++;
    }
}

static void cmd_delete(uint64_t id, uint32_t item_id, int recursive) {
    if (!require_device(id)) return;
    clear_errorstack();
    begin_blocking();
    LIBMTP_file_t *meta = LIBMTP_Get_Filemetadata(g_dev, item_id);
    end_blocking();
    if (!meta) {
        char stack[1024];
        take_errorstack(stack, sizeof(stack));
        if (cancel_pending())
            send_error(id, "CANCELLED", "删除已取消。");
        else
            send_error(id, "NOT_FOUND", "条目不存在：%s", stack);
        return;
    }
    uint32_t sid = meta->storage_id;
    uint32_t parent_id = meta->parent_id;
    int is_dir = (meta->filetype == LIBMTP_FILETYPE_FOLDER);
    LIBMTP_destroy_file_t(meta);
    if (!write_allowed(id, sid, parent_id, 'd', NULL)) return;
    if (is_dir && !recursive) {
        clear_errorstack();
        begin_blocking();
        LIBMTP_file_t *children =
            LIBMTP_Get_Files_And_Folders(g_dev, sid, item_id);
        end_blocking();
        if (!children && LIBMTP_Get_Errorstack(g_dev)) {
            char stack[1024];
            take_errorstack(stack, sizeof(stack));
            send_list_failure(id, stack);
            return;
        }
        int has_children = children != NULL;
        free_file_list(children);
        if (has_children) {
            send_error(id, "NOT_EMPTY", "文件夹非空，未删除。");
            return;
        }
    }
    DeleteStats stats = {0, 0, 0};
    delete_recursive(sid, item_id, is_dir && recursive, 0, &stats);
    if (stats.cancelled) {
        send_error(id, "CANCELLED", "删除已取消，已删除 %d 项。%s",
                   stats.deleted,
                   g_session_interrupted ? "进行中的一项结果未知，请刷新确认。" : "");
        return;
    }
    if (stats.failed > 0) {
        send_error(id, "PARTIAL", "删除未完全成功：已删除 %d 项，失败 %d 项。",
                   stats.deleted, stats.failed);
        return;
    }
    send_ok(id, "%d", stats.deleted);
}

static void cmd_rename(uint64_t id, uint32_t item_id, const char *new_name) {
    if (!require_device(id)) return;
    const char *invalid = validate_name(new_name);
    if (invalid) {
        send_error(id, "INVALID_NAME", "%s", invalid);
        return;
    }
    clear_errorstack();
    begin_blocking();
    LIBMTP_file_t *meta = LIBMTP_Get_Filemetadata(g_dev, item_id);
    end_blocking();
    if (!meta) {
        char stack[1024];
        take_errorstack(stack, sizeof(stack));
        if (cancel_pending())
            send_error(id, "CANCELLED", "改名已取消。");
        else
            send_error(id, "NOT_FOUND", "条目不存在：%s", stack);
        return;
    }
    uint32_t sid = meta->storage_id;
    uint32_t parent_id = meta->parent_id;
    LIBMTP_destroy_file_t(meta);
    if (!write_allowed(id, sid, parent_id, 'r', NULL)) return;
    uint32_t clash = 0;
    char stack[1024];
    int rc = find_in_parent(sid, parent_id, new_name, &clash, NULL, NULL,
                            stack, sizeof(stack));
    if (rc < 0) {
        send_list_failure(id, stack);
        return;
    }
    if (rc > 0 && clash != item_id) {
        send_error(id, "EXISTS", "同名条目已存在：%s", new_name);
        return;
    }
    if (cancel_pending()) {
        send_error(id, "CANCELLED", "改名已取消。");
        return;
    }
    char name_copy[512];
    memcpy(name_copy, new_name, strlen(new_name) + 1);
    clear_errorstack();
    begin_blocking();
    int ret = LIBMTP_Set_Object_Filename(g_dev, item_id, name_copy);
    end_blocking();
    if (ret != 0) {
        take_errorstack(stack, sizeof(stack));
        if (cancel_pending())
            send_error(id, "CANCELLED", "改名已取消（是否已改请刷新确认）。");
        else
            send_error(id, "MTP_ERROR", "改名失败：%s", stack);
        return;
    }
    send_ok(id, "");
}

/* ---------- socket 读线程 ---------- */

static int token_matches(const char *given) {
    size_t a = strlen(given), b = strlen(g_token);
    if (a != b || b == 0) return 0;
    unsigned char diff = 0;
    for (size_t i = 0; i < a; i++) diff |= (unsigned char)(given[i] ^ g_token[i]);
    return diff == 0;
}

static void set_socket_timeouts(int fd) {
    struct timeval tv = {SEND_TIMEOUT_SEC, 0};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
}

/* 断开当前连接（仅读线程调用）：关 fd 与发送走同一把锁；
 * 命令进行中则置取消标志+截止时间，看门狗负责打断阻塞调用；
 * 丢弃该连接的 pending/预取消，唤醒主循环释放设备。 */
static void reader_disconnect(void) {
    pthread_mutex_lock(&g_send_mutex);
    int fd = g_client_fd;
    g_client_fd = -1;
    if (fd >= 0) close(fd);
    pthread_mutex_unlock(&g_send_mutex);
    g_authenticated = 0;
    g_client_gone = 1;
    g_disconnected_at_ms = mono_ms();
    if (g_command_active && !g_cancel_requested)
        g_cancel_deadline_ms = mono_ms() + CANCEL_GRACE_MS;
    pthread_mutex_lock(&g_queue_mutex);
    if (g_command_active) g_cancel_target_id = g_current_cmd;
    g_has_pending_line = 0;
    g_has_pending_atomic = 0;
    g_pending_id = 0;
    g_precancel_id = 0;
    pthread_cond_signal(&g_queue_cond);
    pthread_mutex_unlock(&g_queue_mutex);
}

/*
 * 读线程收到一整行：CANCEL 立即置标志（不排队，设备卡住也能取消）；
 * 其他命令进单 pending 槽，槽满回 ERR BUSY，不静默丢弃。
 * 未鉴权时 CANCEL 也排队，由主线程回 AUTH。
 */
static void reader_handle_line(char *line) {
    g_last_activity_ms = mono_ms();
    char *save = NULL;
    char *id_token = strtok_r(line, " ", &save);
    char *cmd = strtok_r(NULL, " ", &save);
    uint64_t id = 0;
    if (!id_token || !cmd || !parse_u64_strict(id_token, &id) || id == 0) {
        send_error(0, "BAD_REQUEST", "请求格式不合规。");
        return;
    }
    if (g_authenticated && strcmp(cmd, "CANCEL") == 0) {
        char *target_token = strtok_r(NULL, " ", &save);
        char *extra = strtok_r(NULL, " ", &save);
        uint64_t target = 0;
        if (!target_token || extra ||
            !parse_u64_strict(target_token, &target)) {
            send_error(id, "BAD_REQUEST", "CANCEL 参数不合规。");
            return;
        }
        int ack = 0;
        pthread_mutex_lock(&g_queue_mutex);
        if (g_command_active &&
            (target == 0 || target == (uint64_t)g_current_cmd)) {
            if (!g_cancel_requested ||
                g_cancel_target_id != (uint64_t)g_current_cmd)
                g_cancel_deadline_ms = mono_ms() + CANCEL_GRACE_MS;
            g_cancel_target_id = g_current_cmd;
            g_cancel_requested = 1;
        } else if (g_has_pending_line && target == g_pending_id) {
            g_precancel_id = target; /* 还没开始执行，轮到时直接取消 */
        } else {
            ack = 1; /* 无此进行中命令，无事可取消 */
        }
        pthread_mutex_unlock(&g_queue_mutex);
        if (ack) send_ok(id, "");
        return;
    }
    int busy = 0;
    pthread_mutex_lock(&g_queue_mutex);
    if (g_has_pending_line) {
        busy = 1;
    } else {
        snprintf(g_pending_line, sizeof(g_pending_line), "%s %s%s%s",
                 id_token, cmd, save && *save ? " " : "",
                 save ? save : "");
        g_pending_id = id;
        g_has_pending_line = 1;
        g_has_pending_atomic = 1;
        pthread_cond_signal(&g_queue_cond);
    }
    pthread_mutex_unlock(&g_queue_mutex);
    if (busy) {
        send_error(id, "BUSY",
                   "守护进程正忙，上一条命令尚未处理，请稍后重试。");
    }
}

/*
 * 读线程独占 socket 读取与 accept：命令阻塞在 libmtp 里时，
 * CANCEL/断开仍能被及时发现。单连接：已有连接或命令进行中
 * （旧连接刚断开、新连接抢入会串话）时新连接回 BUSY。
 */
static void *socket_reader(void *arg) {
    (void)arg;
    static char buf[MAX_LINE];
    size_t len = 0;
    for (;;) {
        if (g_client_gone && g_client_fd >= 0 && !g_command_active) {
            reader_disconnect();
            len = 0;
            continue;
        }
        if (g_client_fd >= 0 && !g_authenticated && !g_command_active &&
            !g_has_pending_atomic && g_accepted_at_ms > 0 &&
            mono_ms() - g_accepted_at_ms > AUTH_TIMEOUT_MS) {
            send_error(0, "AUTH", "鉴权超时，已断开。");
            reader_disconnect();
            len = 0;
            continue;
        }
        struct pollfd pfds[2];
        pfds[0].fd = g_listen_fd;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        int client_fd = g_client_fd;
        pfds[1].fd = client_fd;
        pfds[1].events = client_fd >= 0 ? POLLIN : 0;
        pfds[1].revents = 0;
        int ready = poll(pfds, 2, 500);
        if (ready < 0) {
            if (errno == EINTR) continue;
            sleep_ms(100);
            continue;
        }
        if (pfds[0].revents & POLLIN) {
            int accepted = accept(g_listen_fd, NULL, NULL);
            if (accepted >= 0) {
                set_socket_timeouts(accepted);
                if (g_client_fd >= 0 || g_command_active) {
                    const char *busy = "0 ERR BUSY -\n";
                    size_t sent = 0;
                    while (sent < strlen(busy)) {
                        ssize_t n = write(accepted, busy + sent,
                                          strlen(busy) - sent);
                        if (n <= 0) break;
                        sent += (size_t)n;
                    }
                    close(accepted);
                } else {
                    /* 先清断开计时再发布新 fd，防主循环在两条赋值之间误退。 */
                    g_disconnected_at_ms = 0;
                    g_accepted_at_ms = mono_ms();
                    g_last_activity_ms = g_accepted_at_ms;
                    g_authenticated = 0;
                    g_client_gone = 0;
                    /* 新连接清掉旧连接的残留取消标志，防 id 复用
                     * 时误认领到新连接的命令上。 */
                    pthread_mutex_lock(&g_queue_mutex);
                    g_cancel_requested = 0;
                    g_cancel_target_id = 0;
                    g_cancel_deadline_ms = 0;
                    g_precancel_id = 0;
                    pthread_mutex_unlock(&g_queue_mutex);
                    g_client_fd = accepted;
                    len = 0;
                }
            }
        }
        client_fd = g_client_fd;
        if (client_fd >= 0 &&
            (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            if (len >= sizeof(buf) - 1) {
                send_error(0, "BAD_REQUEST", "请求过长，已断开。");
                reader_disconnect();
                len = 0;
                continue;
            }
            ssize_t n = read(client_fd, buf + len, sizeof(buf) - 1 - len);
            if (n < 0) {
                if (errno == EINTR || errno == EAGAIN) continue;
                reader_disconnect();
                len = 0;
                continue;
            }
            if (n == 0) {
                reader_disconnect();
                len = 0;
                continue;
            }
            len += (size_t)n;
            for (;;) {
                char *newline = memchr(buf, '\n', len);
                if (!newline) break;
                size_t line_len = (size_t)(newline - buf);
                char line[MAX_LINE];
                memcpy(line, buf, line_len);
                line[line_len] = '\0';
                if (line_len > 0 && line[line_len - 1] == '\r')
                    line[line_len - 1] = '\0';
                size_t consumed = line_len + 1;
                memmove(buf, buf + consumed, len - consumed);
                len -= consumed;
                if (line[0] != '\0') reader_handle_line(line);
            }
            if (len >= sizeof(buf) - 1) {
                send_error(0, "BAD_REQUEST", "请求过长，已断开。");
                reader_disconnect();
                len = 0;
            }
        }
    }
    return NULL;
}

/* ---------- 命令分发（主线程，严格参数解析） ---------- */

static int no_extra_args(char **save) {
    return strtok_r(NULL, " ", save) == NULL;
}

/* 分发一条命令；返回 1 表示应退出进程（QUIT） */
static int dispatch_line(char *line) {
    g_last_activity_ms = mono_ms();
    char *save = NULL;
    char *id_token = strtok_r(line, " ", &save);
    char *cmd = strtok_r(NULL, " ", &save);
    uint64_t id = 0;
    if (!id_token || !cmd || !parse_u64_strict(id_token, &id) || id == 0) {
        send_error(0, "BAD_REQUEST", "请求格式不合规。");
        return 0;
    }
    int precancelled = 0;
    pthread_mutex_lock(&g_queue_mutex);
    if (g_precancel_id == id) {
        precancelled = 1;
        g_precancel_id = 0;
    }
    /* 主循环摘下 pending 到这里之间，读线程可能已收到针对本条
     * 命令的 CANCEL（或连接断开）并置了标志：凭 target id 认领，
     * 绝不用 precancelled=0 把已到取消覆盖掉。上一条命令的残留
     * 标志 target 不等本条 id，照常清掉。 */
    int arrived = (g_cancel_requested || g_client_gone) &&
                  g_cancel_target_id == id;
    if (arrived) precancelled = 1;
    g_cancel_requested = precancelled;
    if (precancelled) {
        g_cancel_target_id = id;
        if (!arrived || g_cancel_deadline_ms == 0)
            g_cancel_deadline_ms = mono_ms();
    } else {
        g_cancel_deadline_ms = 0;
    }
    pthread_mutex_unlock(&g_queue_mutex);
    g_session_interrupted = 0;
    g_interrupt_at_ms = 0;
    int quit = 0;

    if (strcmp(cmd, "HELLO") == 0) {
        if (precancelled) {
            send_error(id, "AUTH", "鉴权已取消。");
            g_client_gone = 1;
            goto done;
        }
        char *token = strtok_r(NULL, " ", &save);
        char *proto = strtok_r(NULL, " ", &save);
        if (!token || !proto || strcmp(proto, "1") != 0 ||
            !no_extra_args(&save) || !token_matches(token)) {
            send_error(id, "AUTH", "鉴权失败。");
            g_client_gone = 1;
        } else {
            g_authenticated = 1;
            send_ok(id, "1 rename=1");
        }
        goto done;
    }
    if (!g_authenticated) {
        send_error(id, "AUTH", "尚未鉴权。");
        g_client_gone = 1;
        goto done;
    }
    if (precancelled && strcmp(cmd, "QUIT") != 0 &&
        strcmp(cmd, "CLOSE") != 0 && strcmp(cmd, "SUSPEND") != 0) {
        send_error(id, "CANCELLED", "操作已取消。");
        goto done;
    }

    if (strcmp(cmd, "PING") == 0) {
        if (!no_extra_args(&save)) {
            send_error(id, "BAD_REQUEST", "PING 参数不合规。");
        } else {
            probe_device_gone(1);
            send_ok(id, "");
        }
    } else if (strcmp(cmd, "QUIT") == 0) {
        if (!no_extra_args(&save)) {
            send_error(id, "BAD_REQUEST", "QUIT 参数不合规。");
        } else {
            send_ok(id, "");
            quit = 1;
        }
    } else if (strcmp(cmd, "CANCEL") == 0) {
        char *target_token = strtok_r(NULL, " ", &save);
        uint64_t target = 0;
        if (!target_token || !parse_u64_strict(target_token, &target) ||
            !no_extra_args(&save)) {
            send_error(id, "BAD_REQUEST", "CANCEL 参数不合规。");
        } else {
            send_ok(id, ""); /* 空闲时无事可取消 */
        }
    } else if (strcmp(cmd, "OPEN") == 0 || strcmp(cmd, "RESUME") == 0) {
        if (!no_extra_args(&save)) {
            send_error(id, "BAD_REQUEST", "OPEN 参数不合规。");
        } else {
            g_suspended = 0;
            char err_buf[1024];
            if (open_device(err_buf, sizeof(err_buf))) send_ok(id, "");
            else if (cancel_pending())
                send_error(id, "CANCELLED", "连接设备已取消。");
            else send_error(id, "NO_DEVICE", "%s", err_buf);
        }
    } else if (strcmp(cmd, "CLOSE") == 0 || strcmp(cmd, "SUSPEND") == 0) {
        if (!no_extra_args(&save)) {
            send_error(id, "BAD_REQUEST", "SUSPEND 参数不合规。");
        } else {
            close_device();
            g_suspended = 1;
            send_ok(id, "");
        }
    } else if (strcmp(cmd, "LIST_STORAGES") == 0) {
        if (!no_extra_args(&save))
            send_error(id, "BAD_REQUEST", "LIST_STORAGES 参数不合规。");
        else cmd_list_storages(id);
    } else if (strcmp(cmd, "DEVICE_INFO") == 0) {
        if (!no_extra_args(&save))
            send_error(id, "BAD_REQUEST", "DEVICE_INFO 参数不合规。");
        else cmd_device_info(id);
    } else if (strcmp(cmd, "LIST") == 0) {
        char *sid_s = strtok_r(NULL, " ", &save);
        char *parent_s = strtok_r(NULL, " ", &save);
        uint32_t sid = 0, parent = 0;
        if (!sid_s || !parent_s || !parse_u32_strict(sid_s, &sid) ||
            !parse_u32_strict(parent_s, &parent) || !no_extra_args(&save))
            send_error(id, "BAD_REQUEST", "LIST 参数不合规。");
        else cmd_list(id, sid, parent);
    } else if (strcmp(cmd, "STAT") == 0) {
        char *item_s = strtok_r(NULL, " ", &save);
        uint32_t item = 0;
        if (!item_s || !parse_u32_strict(item_s, &item) ||
            !no_extra_args(&save))
            send_error(id, "BAD_REQUEST", "STAT 参数不合规。");
        else cmd_stat(id, item);
    } else if (strcmp(cmd, "RESOLVE") == 0) {
        char *sid_s = strtok_r(NULL, " ", &save);
        char *path_b64 = strtok_r(NULL, " ", &save);
        uint32_t sid = 0;
        char path[4096];
        if (!sid_s || !path_b64 || !parse_u32_strict(sid_s, &sid) ||
            !no_extra_args(&save))
            send_error(id, "BAD_REQUEST", "RESOLVE 参数不合规。");
        else if (!b64_decode(path_b64, path, sizeof(path)))
            send_error(id, "BAD_REQUEST", "RESOLVE 路径过长或不合规。");
        else cmd_resolve(id, sid, path);
    } else if (strcmp(cmd, "MKDIR") == 0) {
        char *sid_s = strtok_r(NULL, " ", &save);
        char *parent_s = strtok_r(NULL, " ", &save);
        char *name_b64 = strtok_r(NULL, " ", &save);
        uint32_t sid = 0, parent = 0;
        char name[1024];
        if (!sid_s || !parent_s || !name_b64 ||
            !parse_u32_strict(sid_s, &sid) ||
            !parse_u32_strict(parent_s, &parent) || !no_extra_args(&save) ||
            !b64_decode(name_b64, name, sizeof(name)))
            send_error(id, "BAD_REQUEST", "MKDIR 参数不合规。");
        else cmd_mkdir(id, sid, parent, name);
    } else if (strcmp(cmd, "UPLOAD") == 0) {
        char *sid_s = strtok_r(NULL, " ", &save);
        char *parent_s = strtok_r(NULL, " ", &save);
        char *name_b64 = strtok_r(NULL, " ", &save);
        char *rel_b64 = strtok_r(NULL, " ", &save);
        char *size_s = strtok_r(NULL, " ", &save);
        char *overwrite_s = strtok_r(NULL, " ", &save);
        uint32_t sid = 0, parent = 0;
        uint64_t size = 0;
        int overwrite = 0;
        char name[1024], rel[1024];
        if (!sid_s || !parent_s || !name_b64 || !rel_b64 || !size_s ||
            !overwrite_s || !parse_u32_strict(sid_s, &sid) ||
            !parse_u32_strict(parent_s, &parent) ||
            !parse_u64_strict(size_s, &size) ||
            !parse_int_range(overwrite_s, 0, 2, &overwrite) ||
            !no_extra_args(&save) ||
            !b64_decode(name_b64, name, sizeof(name)) ||
            !b64_decode(rel_b64, rel, sizeof(rel)))
            send_error(id, "BAD_REQUEST", "UPLOAD 参数不合规。");
        else cmd_upload(id, sid, parent, name, rel, size, overwrite);
    } else if (strcmp(cmd, "DOWNLOAD") == 0) {
        char *item_s = strtok_r(NULL, " ", &save);
        char *rel_b64 = strtok_r(NULL, " ", &save);
        uint32_t item = 0;
        char rel[1024];
        if (!item_s || !rel_b64 || !parse_u32_strict(item_s, &item) ||
            !no_extra_args(&save) || !b64_decode(rel_b64, rel, sizeof(rel)))
            send_error(id, "BAD_REQUEST", "DOWNLOAD 参数不合规。");
        else cmd_download(id, item, rel);
    } else if (strcmp(cmd, "DELETE") == 0) {
        char *item_s = strtok_r(NULL, " ", &save);
        char *recursive_s = strtok_r(NULL, " ", &save);
        uint32_t item = 0;
        int recursive = 0;
        if (!item_s || !recursive_s || !parse_u32_strict(item_s, &item) ||
            !parse_int_range(recursive_s, 0, 1, &recursive) ||
            !no_extra_args(&save))
            send_error(id, "BAD_REQUEST", "DELETE 参数不合规。");
        else cmd_delete(id, item, recursive);
    } else if (strcmp(cmd, "RENAME") == 0) {
        char *item_s = strtok_r(NULL, " ", &save);
        char *name_b64 = strtok_r(NULL, " ", &save);
        uint32_t item = 0;
        char name[1024];
        if (!item_s || !name_b64 || !parse_u32_strict(item_s, &item) ||
            !no_extra_args(&save) || !b64_decode(name_b64, name, sizeof(name)))
            send_error(id, "BAD_REQUEST", "RENAME 参数不合规。");
        else cmd_rename(id, item, name);
    } else {
        send_error(id, "BAD_REQUEST", "未知命令：%s", cmd);
    }

done:
    /* 命令被看门狗重置打断后会话已死：回复已发出、下一条命令
     * 执行前先在进程内重开会话。上传/下载已自行恢复（标志已清）；
     * 客户端已断开或收到信号则不恢复，主循环释放设备/退出。 */
    if (g_session_interrupted && g_dev && !g_client_gone &&
        !g_got_sigterm && !quit) {
        if (!recover_session_after_cancel(0, 0)) {
            char *encoded = b64_encode(
                "与 Switch 的连接未能自动恢复。确认 DBI 仍在启动 MTP 连接"
                "（Run MTP responder）后点「连接 Switch」重新连接，"
                "不用再输管理员密码。");
            send_line(0, "EVT DEVICE_GONE %s", encoded ? encoded : "-");
            free(encoded);
        }
    }
    g_current_cmd = 0;
    g_last_activity_ms = mono_ms();
    return quit;
}

/* ---------- 启动与主循环 ---------- */

static int check_private_dir(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0) return 0;
    if (!S_ISDIR(st.st_mode)) return 0;
    if (st.st_uid != g_owner_uid) return 0;
    if ((st.st_mode & 0077) != 0) return 0;
    return 1;
}

static void cleanup_and_exit(int code) {
    close_device();
    cleanup_staging();
    pthread_mutex_lock(&g_send_mutex);
    if (g_client_fd >= 0) close(g_client_fd);
    g_client_fd = -1;
    pthread_mutex_unlock(&g_send_mutex);
    if (g_listen_fd >= 0) close(g_listen_fd);
    unlink(g_socket_path);
    exit(code);
}

/*
 * daemon.log 由 mtpd 自己打开，绝不经 root shell 重定向：
 * shell 的 >> 会跟随预埋符号链接以 root 追加任意文件。
 * 调用前 main 已校验工作目录（启动用户所有、0700、非链接）；
 * 这里 O_NOFOLLOW|O_EXCL 独占新建（工作目录每次启动都是
 * 新 UUID，日志预先存在即异常，宁可启动失败），fstat 复核
 * 普通文件且单链接（防硬链接指向系统文件再被 fchown），
 * 移交启动用户 0600（应用要读日志尾部诊断），dup2 到
 * stdout/stderr。此后一切报错进日志；double-fork 的孙进程
 * 继承这两个 fd，不继承 osascript 管道，不会挂死启动等待。
 */
static int open_daemon_log(void) {
    char log_path[PATH_MAX];
    if (snprintf(log_path, sizeof(log_path), "%s/daemon.log",
                 g_base_dir) >= (int)sizeof(log_path))
        return 0;
    int fd = open(log_path,
                  O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW,
                  0600);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_nlink != 1 ||
        fchown(fd, g_owner_uid, (gid_t)-1) != 0 ||
        fchmod(fd, 0600) != 0) {
        close(fd);
        unlink(log_path);
        return 0;
    }
    fflush(NULL);
    if (dup2(fd, STDOUT_FILENO) < 0 ||
        dup2(fd, STDERR_FILENO) < 0) {
        close(fd);
        return 0;
    }
    if (fd > STDERR_FILENO) close(fd);
    setvbuf(stdout, NULL, _IOLBF, 0);
    setvbuf(stderr, NULL, _IOLBF, 0);
    return 1;
}

/*
 * 双重 fork + setsid 自行脱离控制台（osascript 提权环境没有控制
 * 终端，nohup 会报 "can't detach from console" 直接失败）。
 * 一切校验（目录/token/socket）在 fork 前完成；父进程等孙进程
 * 经管道报就绪（线程已起）才以 0 退出，shell 随之打印 STARTED；
 * 校验或启动失败父进程非零退出，绝不先报 STARTED 再死。
 */
static void daemonize_or_exit(void) {
    int ready_pipe[2];
    if (pipe(ready_pipe) != 0) {
        fprintf(stderr, "创建就绪管道失败: %s\n", strerror(errno));
        exit(2);
    }
    fflush(NULL);
    pid_t pid = fork();
    if (pid < 0) exit(2);
    if (pid > 0) {
        close(ready_pipe[1]);
        struct pollfd pfd = {ready_pipe[0], POLLIN, 0};
        int ready = poll(&pfd, 1, 10000);
        char byte = 0;
        ssize_t n = ready > 0 ? read(ready_pipe[0], &byte, 1) : -1;
        close(ready_pipe[0]);
        if (n == 1 && byte == 'R') _exit(0);
        /* 启动失败或超时：杀掉已 setsid 的进程组，不留孤儿占用设备 */
        kill(-pid, SIGTERM);
        kill(pid, SIGTERM);
        _exit(2);
    }
    close(ready_pipe[0]);
    if (setsid() < 0) {
        ssize_t ignored = write(ready_pipe[1], "E", 1);
        (void)ignored;
        _exit(2);
    }
    pid = fork();
    if (pid < 0) {
        ssize_t ignored = write(ready_pipe[1], "E", 1);
        (void)ignored;
        _exit(2);
    }
    if (pid > 0) {
        close(ready_pipe[1]);
        _exit(0);
    }
    umask(0077);
    if (chdir("/") != 0) { /* 切不走也不影响 socket 绝对路径 */ }
    /* stdout/stderr 已在 main 里 dup2 到 daemon.log
     * （open_daemon_log），fork 继承，不重开、不跟随链接。 */
    int null_fd = open("/dev/null", O_RDONLY);
    if (null_fd >= 0) {
        dup2(null_fd, STDIN_FILENO);
        if (null_fd > STDERR_FILENO) close(null_fd);
    }
    pthread_t watchdog_thread, reader_thread;
    if (pthread_create(&watchdog_thread, NULL, cancel_watchdog, NULL) != 0 ||
        pthread_create(&reader_thread, NULL, socket_reader, NULL) != 0) {
        fprintf(stderr, "创建守护线程失败。\n");
        fflush(stderr);
        ssize_t ignored = write(ready_pipe[1], "E", 1);
        (void)ignored;
        _exit(2);
    }
    pthread_detach(watchdog_thread);
    pthread_detach(reader_thread);
    ssize_t ignored = write(ready_pipe[1], "R", 1);
    (void)ignored;
    close(ready_pipe[1]);
}

int main(int argc, char *argv[]) {
    if (argc != 3) return 2;
    uint64_t uid_value = 0;
    if (argv[1][0] != '/' || strlen(argv[1]) >= PATH_MAX - 32 ||
        !parse_u64_strict(argv[2], &uid_value) || uid_value > 2147483647ull) {
        fprintf(stderr, "参数不合规。\n");
        return 2;
    }
    snprintf(g_base_dir, sizeof(g_base_dir), "%s", argv[1]);
    g_owner_uid = (uid_t)uid_value;
    if (snprintf(g_staging_dir, sizeof(g_staging_dir),
                 "%s/staging", g_base_dir) >= (int)sizeof(g_staging_dir) ||
        snprintf(g_socket_path, sizeof(g_socket_path),
                 "%s/mtpd.sock", g_base_dir) >= (int)sizeof(g_socket_path)) {
        fprintf(stderr, "工作目录路径过长。\n");
        return 2;
    }
    struct sockaddr_un addr;
    if (strlen(g_socket_path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "socket 路径过长。\n");
        return 2;
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_sigterm);
    signal(SIGINT, on_sigterm);

    if (!check_private_dir(g_base_dir) || !check_private_dir(g_staging_dir)) {
        fprintf(stderr, "工作目录不合规（须为启动用户所有、权限 0700）\n");
        return 2;
    }
    g_staging_validated = 1;
    if (!open_daemon_log()) {
        /* stderr 此刻还是 shell 的 /dev/null，报错无处可去；
         * 非零退出让 shell 不打印 STARTED，应用报启动失败。
         * 日志打不开（预埋链接/文件等异常）宁可不启动。 */
        return 2;
    }
    /* token 文件读后立即删除，不进 argv/环境变量；严格单行校验 */
    char token_path[PATH_MAX];
    if (snprintf(token_path, sizeof(token_path), "%s/token", g_base_dir) >=
        (int)sizeof(token_path))
        return 2;
    FILE *token_file = fopen(token_path, "r");
    if (!token_file) {
        fprintf(stderr, "打开 token 文件失败: %s\n", strerror(errno));
        return 2;
    }
    char *got = fgets(g_token, sizeof(g_token), token_file);
    int extra = got ? fgetc(token_file) : EOF;
    fclose(token_file);
    unlink(token_path);
    if (!got || extra != EOF) {
        fprintf(stderr, "token 文件不合规\n");
        return 2;
    }
    g_token[strcspn(g_token, "\r\n")] = '\0';
    size_t token_len = strlen(g_token);
    int token_ok = token_len >= 32;
    for (size_t i = 0; i < token_len; i++) {
        if (!isalnum((unsigned char)g_token[i])) token_ok = 0;
    }
    if (!token_ok) {
        fprintf(stderr, "token 不合规\n");
        return 2;
    }

    g_listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (g_listen_fd < 0) {
        fprintf(stderr, "创建 socket 失败: %s\n", strerror(errno));
        return 2;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, g_socket_path, strlen(g_socket_path) + 1);
    unlink(g_socket_path);
    if (bind(g_listen_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        fprintf(stderr, "bind socket 失败: %s\n", strerror(errno));
        return 2;
    }
    if (chown(g_socket_path, g_owner_uid, (gid_t)-1) != 0) {
        /* 移交失败则应用连不上，直接退出好过留孤儿 */
        fprintf(stderr, "移交 socket 失败: %s\n", strerror(errno));
        unlink(g_socket_path);
        return 2;
    }
    chmod(g_socket_path, 0600);
    if (listen(g_listen_fd, 4) != 0) {
        fprintf(stderr, "listen socket 失败: %s\n", strerror(errno));
        unlink(g_socket_path);
        return 2;
    }

    g_started_at_ms = mono_ms();
    g_last_activity_ms = g_started_at_ms;
    g_disconnected_at_ms = g_started_at_ms;

    daemonize_or_exit();

    for (;;) {
        char line[MAX_LINE];
        int have_line = 0;
        pthread_mutex_lock(&g_queue_mutex);
        if (!g_has_pending_line) {
            struct timespec abstime;
            clock_gettime(CLOCK_REALTIME, &abstime);
            abstime.tv_nsec += 500L * 1000 * 1000;
            if (abstime.tv_nsec >= 1000000000L) {
                abstime.tv_sec += 1;
                abstime.tv_nsec -= 1000000000L;
            }
            pthread_cond_timedwait(&g_queue_cond, &g_queue_mutex, &abstime);
        }
        if (g_has_pending_line) {
            snprintf(line, sizeof(line), "%s", g_pending_line);
            g_has_pending_line = 0;
            g_has_pending_atomic = 0;
            g_current_cmd = g_pending_id;
            g_pending_id = 0;
            g_command_active = 1;
            have_line = 1;
        }
        pthread_mutex_unlock(&g_queue_mutex);

        if (have_line) {
            int quit = dispatch_line(line);
            g_command_active = 0;
            if (quit || g_got_sigterm) cleanup_and_exit(0);
            continue;
        }

        int64_t now = mono_ms();
        if (g_got_sigterm) cleanup_and_exit(0);
        if (now - g_started_at_ms > MAX_LIFE_MS) cleanup_and_exit(0);
        if (g_client_fd >= 0 && now - g_last_activity_ms > IDLE_TIMEOUT_MS)
            cleanup_and_exit(0);
        if (g_client_fd < 0) {
            /* 断开立即释放设备，不再占用到宽限期满；进程短暂保留
             * 以便同 token 重连，宽限期满退出并清暂存区。 */
            if (g_dev) close_device();
            if (g_disconnected_at_ms > 0 &&
                now - g_disconnected_at_ms > DISCONNECT_GRACE_MS)
                cleanup_and_exit(0);
        }
        probe_device_gone(0);
    }
}
