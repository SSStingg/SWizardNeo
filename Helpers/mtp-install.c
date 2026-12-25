/*
 * SWizardNeo MTP 安装助手（特权助手）
 *
 * 随 SWizardNeo.app 预编译打包（Contents/Helpers/mtp-install），
 * 经 osascript 一次提权以 root 启动。参数走清单文件，见 load_manifest。
 * 输出行协议：LOG:/PROGRESS:/OK/ERROR:，与 Swift 侧 PrivilegedMTPOutput 对应。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdint.h>
#include <time.h>
#include <errno.h>
#include <ctype.h>
#include <sys/stat.h>
#include <unistd.h>
#include <pthread.h>
#include <libusb-1.0/libusb.h>
#include <libmtp.h>

typedef struct { char *path; char *name; uint64_t size; } FileEntry;

/* 打印前替换控制字符：文件名/存储描述/错误文本来自
 * 设备与 libmtp，不可信，内含换行能伪造 OK/ERROR/
 * PROGRESS 行。UTF-8 字节（>=0x80）原样保留。 */
static void sanitize_copy(char *dst, size_t cap, const char *src) {
    if (cap == 0) return;
    size_t i = 0;
    for (; src && src[i] && i + 1 < cap; i++) {
        unsigned char c = (unsigned char)src[i];
        dst[i] = (c < 0x20 || c == 0x7F) ? '?' : (char)c;
    }
    dst[i] = '\0';
}

static uint16_t g_vendor_id = 0;
static uint16_t g_product_id = 0;
static char g_cancel_path[4096] = "";

static int cancel_requested(void) {
    return g_cancel_path[0] != '\0' && access(g_cancel_path, F_OK) == 0;
}

/* 取消看门狗：进度回调 return 1 是优雅中止（libmtp
 * 停发当前文件）；但取消可能发生在没有进度回调的
 * 阻塞点（打开设备/读存储），或回调中止后 libmtp
 * 仍不返回。宽限 3 秒仍活着就重置 USB 拆除 gadget
 * 通知 DBI，再 _exit 强退，绝不留孤儿继续安装。 */
static void *cancel_watchdog(void *arg) {
    (void)arg;
    for (;;) {
        if (cancel_requested()) {
            for (int i = 0; i < 30; i++) usleep(100000);
            libusb_context *ctx = NULL;
            if (libusb_init(&ctx) == 0 && ctx) {
                libusb_device_handle *dev =
                    libusb_open_device_with_vid_pid(ctx, g_vendor_id, g_product_id);
                if (dev) {
                    libusb_set_configuration(dev, 0);
                    libusb_reset_device(dev);
                    libusb_close(dev);
                }
                libusb_exit(ctx);
            }
            printf("ERROR:已取消\n");
            fflush(stdout);
            _exit(70);
        }
        usleep(200000);
    }
    return NULL;
}

/* 进度回调：节流打印 PROGRESS 行（256KB 或 1 秒一次），
 * 界面实时显示进度。查到取消标志 return 1 中止传输，
 * libmtp 随即停发当前文件。 */
static const char *g_current_name = "";
static uint64_t g_last_sent = 0;
static time_t g_last_at = 0;

static int progress_callback(uint64_t sent, uint64_t total,
                             const void *data) {
    (void)data;
    if (cancel_requested()) return 1;
    time_t now = time(NULL);
    if (sent >= total || sent - g_last_sent >= 262144 ||
        now != g_last_at) {
        char safe_name[512];
        sanitize_copy(safe_name, sizeof(safe_name), g_current_name);
        printf("PROGRESS:%s:%llu:%llu\n", safe_name,
               (unsigned long long)sent,
               (unsigned long long)total);
        fflush(stdout);
        g_last_sent = sent;
        g_last_at = now;
    }
    return 0;
}

/* 清单 size 严格解析：只收纯十进制数字串（strtoull 会
 * 跳前导空白、吃正负号，负数还会回绕成天文数字），
 * 再查 errno 与 end 指针，溢出/残尾一律拒绝。 */
static int parse_size_strict(const char *text, uint64_t *out) {
    if (!text || !*text) return 0;
    for (const char *c = text; *c; c++) {
        if (!isdigit((unsigned char)*c)) return 0;
    }
    errno = 0;
    char *end = NULL;
    unsigned long long value = strtoull(text, &end, 10);
    if (errno == ERANGE || !end || *end != '\0') return 0;
    *out = (uint64_t)value;
    return 1;
}

/* 暂存文件复核：lstat 不跟随链接（路径被换成符号链接
 * 指向别的文件也拒绝），须为普通文件且实际大小与
 * 声明 size 逐字节一致。清单加载时全量查一遍（打开
 * 设备前），发送每个文件前再查一遍收窄竞态窗口。 */
static int staged_file_matches(const char *path, uint64_t declared_size) {
    struct stat st;
    return lstat(path, &st) == 0 && S_ISREG(st.st_mode) &&
           st.st_size >= 0 && (uint64_t)st.st_size == declared_size;
}

/* 参数走清单文件（argv[1]），不拼源码：
 * 第 1 行 vendor/product（十六进制）/target_storage/has_override，
 * 第 2 行取消标志文件路径（可空），其后每行 size<TAB>暂存路径<TAB>文件名。
 * 文件名含控制字符已在 Swift 侧拒绝，TAB/换行不会出现在字段里。 */
static int load_manifest(const char *path, FileEntry **out_files,
                         int *out_count, uint32_t *out_target,
                         int *out_has_override) {
    FILE *fp = fopen(path, "r");
    if (!fp) return -1;
    char line[8192];
    unsigned vendor = 0, product = 0;
    unsigned long target = 0;
    int has_override = 0;
    if (!fgets(line, sizeof(line), fp) ||
        sscanf(line, "%x %x %lu %d", &vendor, &product,
               &target, &has_override) != 4) {
        fclose(fp);
        return -1;
    }
    g_vendor_id = (uint16_t)vendor;
    g_product_id = (uint16_t)product;
    *out_target = (uint32_t)target;
    *out_has_override = has_override ? 1 : 0;
    if (!fgets(line, sizeof(line), fp)) { fclose(fp); return -1; }
    line[strcspn(line, "\r\n")] = '\0';
    snprintf(g_cancel_path, sizeof(g_cancel_path), "%s", line);
    FileEntry *files = NULL;
    int count = 0, cap = 0;
    while (fgets(line, sizeof(line), fp)) {
        line[strcspn(line, "\r\n")] = '\0';
        if (line[0] == '\0') continue;
        char *tab1 = strchr(line, '\t');
        char *tab2 = tab1 ? strchr(tab1 + 1, '\t') : NULL;
        if (!tab1 || !tab2) { fclose(fp); return -1; }
        *tab1 = '\0';
        *tab2 = '\0';
        if (count == cap) {
            cap = cap ? cap * 2 : 16;
            files = realloc(files, (size_t)cap * sizeof(FileEntry));
            if (!files) { fclose(fp); return -1; }
        }
        uint64_t declared_size = 0;
        if (!parse_size_strict(line, &declared_size) ||
            tab1[1] == '\0' || tab2[1] == '\0') {
            fclose(fp);
            return -1;
        }
        files[count].size = declared_size;
        files[count].path = strdup(tab1 + 1);
        files[count].name = strdup(tab2 + 1);
        if (!files[count].path || !files[count].name) {
            fclose(fp);
            return -1;
        }
        /* 打开设备前全量复核：声明 size 必须与暂存文件
         * 实际大小逐字节一致，且须为普通文件。清单被改/
         * 暂存被换时宁可整单拒绝，也不按错大小发给 DBI
         * （libmtp 按声明大小发、DBI 按声明大小收，错位
         * 会装出坏包或卡死）。 */
        if (!staged_file_matches(files[count].path, declared_size)) {
            fclose(fp);
            return -1;
        }
        count++;
    }
    fclose(fp);
    if (count == 0) return -1;
    *out_files = files;
    *out_count = count;
    return 0;
}

int main(int argc, char **argv) {
    FileEntry *files = NULL;
    int file_count = 0;
    uint32_t target_storage = 0;
    int has_override = 0;
    if (argc < 2 ||
        load_manifest(argv[1], &files, &file_count,
                      &target_storage, &has_override) != 0) {
        printf("ERROR:安装清单读取失败\n");
        fflush(stdout);
        return 1;
    }

    pthread_t watchdog;
    int watchdog_rc = pthread_create(&watchdog, NULL,
                                     cancel_watchdog, NULL);
    if (watchdog_rc != 0) {
        /* 没有看门狗，取消就可能留孤儿 helper 继续装：
         * 宁可中止安装，也不无看门狗开跑。 */
        printf("ERROR:取消看门狗启动失败（%d），已中止安装\n",
               watchdog_rc);
        fflush(stdout);
        return 1;
    }
    pthread_detach(watchdog);
    if (cancel_requested()) {
        printf("ERROR:已取消\n");
        return 70;
    }

    // Step 1: Use libusb to detach kernel driver (requires root)
    libusb_context *usb_ctx;
    libusb_init(&usb_ctx);
    libusb_device_handle *usb_handle = libusb_open_device_with_vid_pid(usb_ctx, g_vendor_id, g_product_id);
    if (usb_handle) {
        libusb_set_auto_detach_kernel_driver(usb_handle, 1);
        int dr = libusb_detach_kernel_driver(usb_handle, 0);
        printf("LOG:内核驱动分离：%d\n", dr); fflush(stdout);
        // Release but keep auto-detach — kernel driver stays detached briefly
        libusb_close(usb_handle);
    }
    libusb_exit(usb_ctx);
    printf("LOG:内核驱动已释放\n"); fflush(stdout);
    if (cancel_requested()) {
        printf("ERROR:已取消\n");
        return 70;
    }

    // Step 2: Now use libmtp while kernel driver is still detached
    LIBMTP_Init();
    printf("LOG:libmtp 已初始化\n"); fflush(stdout);

    LIBMTP_raw_device_t *rawdevs = NULL;
    int numdevs = 0;
    LIBMTP_error_number_t err = LIBMTP_Detect_Raw_Devices(&rawdevs, &numdevs);
    if (err != LIBMTP_ERROR_NONE || numdevs == 0) {
        printf("ERROR:驱动分离后未找到 MTP 设备\n");
        return 1;
    }
    printf("LOG:找到 %d 个 MTP 设备\n", numdevs); fflush(stdout);

    /* 按 VID/PID 选设备：机器上可能同时挂着别的 MTP
     * 设备（手机/相机），开 rawdevs[0] 会装错设备。 */
    int chosen = -1;
    for (int i = 0; i < numdevs; i++) {
        if (rawdevs[i].device_entry.vendor_id == g_vendor_id &&
            rawdevs[i].device_entry.product_id == g_product_id) {
            chosen = i;
            break;
        }
    }
    if (chosen < 0) {
        printf("ERROR:未找到指定 MTP 设备（VID %04X PID %04X）\n",
               g_vendor_id, g_product_id);
        free(rawdevs);
        return 1;
    }

    LIBMTP_mtpdevice_t *device = LIBMTP_Open_Raw_Device_Uncached(&rawdevs[chosen]);
    free(rawdevs);
    if (!device) {
        printf("ERROR:打开 MTP 设备失败\n");
        return 1;
    }
    printf("LOG:已通过 libmtp 打开设备\n"); fflush(stdout);
    if (cancel_requested()) {
        printf("ERROR:已取消\n");
        LIBMTP_Release_Device(device);
        return 70;
    }

    // Find install storage
    LIBMTP_Get_Storage(device, LIBMTP_STORAGE_SORTBY_NOTSORTED);
    LIBMTP_devicestorage_t *install_storage = NULL;
    LIBMTP_devicestorage_t *storage = device->storage;

    if (has_override) {
        while (storage) {
            char safe_desc[512];
            sanitize_copy(safe_desc, sizeof(safe_desc),
                          storage->StorageDescription);
            printf("LOG:  存储 %u：%s\n", storage->id, safe_desc);
            fflush(stdout);
            if (storage->id == target_storage) { install_storage = storage; break; }
            storage = storage->next;
        }
        /* 指定了存储就必须用它：找不到直接报错，绝不
         * 静默回退到 5:/6: 自动判定装错位置（用户
         * 选了 NAND 却装到 SD，或反之）。 */
        if (!install_storage) {
            printf("ERROR:指定存储 %u 不存在，请在 Switch 上确认 DBI 存储列表后重试\n",
                   target_storage);
            LIBMTP_Release_Device(device);
            return 1;
        }
    }

    if (!install_storage) {
        // DBI storage numbering is language-independent: 5 = SD install,
        // 6 = NAND install. Localized DBI builds rename storages (e.g.
        // "5: Instalação no cartão SD"), so match the numeric prefix
        // first and only fall back to the English "install" suffix.
        LIBMTP_devicestorage_t *fallback_storage = NULL;
        storage = device->storage;
        while (storage) {
            const char *desc = storage->StorageDescription ? storage->StorageDescription : "";
            char safe_desc[512];
            sanitize_copy(safe_desc, sizeof(safe_desc), desc);
            printf("LOG:  存储 %u：%s\n", storage->id, safe_desc); fflush(stdout);
            if (strncmp(desc, "5:", 2) == 0) {
                install_storage = storage; // SD install — preferred, stop here
                printf("LOG:  → 安装存储！\n"); fflush(stdout);
                break;
            }
            if (strncmp(desc, "6:", 2) == 0 && !fallback_storage) {
                fallback_storage = storage; // NAND install
            }
            int len = strlen(desc);
            if (len >= 7 && !fallback_storage) {
                const char *suffix = desc + len - 7; // "install" = 7 chars
                if (strcasecmp(suffix, "install") == 0) {
                    fallback_storage = storage;
                }
            }
            storage = storage->next;
        }
        if (!install_storage) install_storage = fallback_storage;
    }
    if (!install_storage) {
        printf("ERROR:未找到安装存储\n");
        LIBMTP_Release_Device(device);
        return 1;
    }
    {
        char safe_desc[512];
        sanitize_copy(safe_desc, sizeof(safe_desc),
                      install_storage->StorageDescription);
        printf("LOG:使用存储 %u：%s\n", install_storage->id,
               safe_desc[0] ? safe_desc : "?");
        fflush(stdout);
    }

    // Send each file
    for (int i = 0; i < file_count; i++) {
        if (!files[i].path) continue;
        if (cancel_requested()) {
            printf("ERROR:已取消\n");
            LIBMTP_Release_Device(device);
            return 70;
        }
        {
            char safe_name[512];
            sanitize_copy(safe_name, sizeof(safe_name), files[i].name);
            printf("LOG:正在安装 %s（%llu 字节）\n", safe_name,
                   (unsigned long long)files[i].size);
            fflush(stdout);
        }

        if (!staged_file_matches(files[i].path, files[i].size)) {
            char safe_name[512];
            sanitize_copy(safe_name, sizeof(safe_name), files[i].name);
            printf("ERROR:%s 暂存文件大小与清单不一致，已中止安装\n",
                   safe_name);
            LIBMTP_Release_Device(device);
            return 1;
        }

        LIBMTP_file_t *fileMeta = LIBMTP_new_file_t();
        fileMeta->filename = strdup(files[i].name);
        fileMeta->filesize = files[i].size;
        fileMeta->filetype = LIBMTP_FILETYPE_UNKNOWN;
        fileMeta->parent_id = 0xFFFFFFFF; // root of install storage
        fileMeta->storage_id = install_storage->id;

        g_current_name = files[i].name;
        g_last_sent = 0;
        g_last_at = 0;
        int ret = LIBMTP_Send_File_From_File(
            device,
            files[i].path,
            fileMeta,
            progress_callback,
            NULL  // callback data
        );

        LIBMTP_destroy_file_t(fileMeta);

        if (ret != 0) {
            if (cancel_requested()) {
                printf("ERROR:已取消\n");
                LIBMTP_Clear_Errorstack(device);
                LIBMTP_Release_Device(device);
                return 70;
            }
            LIBMTP_error_t *errstack = LIBMTP_Get_Errorstack(device);
            char safe_name[512];
            char safe_error[1024];
            sanitize_copy(safe_name, sizeof(safe_name), files[i].name);
            sanitize_copy(safe_error, sizeof(safe_error),
                          errstack ? errstack->error_text : NULL);
            printf("ERROR:%s 传输失败：%s\n", safe_name,
                   safe_error[0] ? safe_error : "未知");
            LIBMTP_Clear_Errorstack(device);
            LIBMTP_Release_Device(device);
            return 1;
        }

        {
            char safe_name[512];
            sanitize_copy(safe_name, sizeof(safe_name), files[i].name);
            printf("LOG:%s 已安装\n", safe_name);
            printf("PROGRESS:%s:%llu:%llu\n", safe_name,
                   (unsigned long long)files[i].size,
                   (unsigned long long)files[i].size);
            fflush(stdout);
        }
    }

    LIBMTP_Release_Device(device);
    printf("OK\n");
    return 0;
}
