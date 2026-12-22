/*
 * SWizardNeo 文件管理真机探针
 *
 * 目的：在真机上验证 DBI MTP 文件操作的未知数（见研究报告第 4 节清单），
 * 决定文件管理功能形态。一次性程序，root 运行，每步独立记录 PASS/FAIL，
 * 失败不中断后续能跑的步骤，最后打印汇总表。
 *
 * 只动探针自己建的文件/目录，绝不删已有内容：每个探针名创建前先预检
 * （存在/不存在/列举失败三态，列举失败跳过该步，绝不当不存在继续建），
 * 同名条目已存在（疑似用户文件）就跳过/中止该步、不碰它；删除只删本次
 * 创建返回的 id，绝不按名回查删除。本地暂存文件 mkstemp 后全程持有 fd，
 * 写入与上传都走 fd，不按路径重开（防符号链接劫持）。
 *   - SD 根目录 swizard-probe.txt（及改名后的 swizard-probe-renamed.txt）
 *   - SD 根目录 swizard-probe-dir/（仅当本次新建才删目录本身）
 *   - atmosphere/contents/0100000000000000/cheats/swizard-probe-cheat.txt
 *     （目录逐层建、逐层记账，只删本次新建的层级）
 *   - SD 根目录 探针测试.txt
 *
 * 驱动分离与打开方式沿用 PrivilegedMTPSession 的已验证做法：
 * libusb 分离内核驱动 -> LIBMTP_Open_Raw_Device_Uncached。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdint.h>
#include <stdarg.h>
#include <time.h>
#include <unistd.h>
#include <libusb-1.0/libusb.h>
#include <libmtp.h>

#define ROOT_PARENT 0xFFFFFFFFu
#define MAX_STEPS 10

static LIBMTP_mtpdevice_t *g_dev = NULL;
static uint32_t g_sd_storage = 0;

typedef struct {
    const char *name;
    int status; /* 1=PASS 0=FAIL -1=SKIP */
    char detail[512];
    double seconds;
} StepResult;

static StepResult g_results[MAX_STEPS];
static int g_result_count = 0;

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void record(const char *name, int status, double started, const char *fmt, ...) {
    if (g_result_count >= MAX_STEPS) return;
    StepResult *r = &g_results[g_result_count++];
    r->name = name;
    r->status = status;
    r->seconds = now_sec() - started;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(r->detail, sizeof(r->detail), fmt, ap);
    va_end(ap);
    printf("[%s] %s（%.1f 秒）%s\n",
           status == 1 ? "PASS" : (status == 0 ? "FAIL" : "SKIP"),
           name, r->seconds, r->detail);
    fflush(stdout);
}

/* 打印并清空 libmtp 错误栈，返回首条错误文本（静态缓冲） */
static const char *dump_errorstack(const char *where) {
    static char buf[512];
    buf[0] = '\0';
    LIBMTP_error_t *err = LIBMTP_Get_Errorstack(g_dev);
    if (!err) {
        snprintf(buf, sizeof(buf), "（无错误栈）");
        return buf;
    }
    size_t used = 0;
    for (LIBMTP_error_t *e = err; e; e = e->next) {
        printf("    错误栈[%s] #%d: %s\n", where, (int)e->errornumber,
               e->error_text ? e->error_text : "(null)");
        if (used < sizeof(buf) - 1) {
            int n = snprintf(buf + used, sizeof(buf) - used, "%s%s",
                             used ? "; " : "",
                             e->error_text ? e->error_text : "(null)");
            if (n > 0) used += (size_t)n;
        }
    }
    fflush(stdout);
    LIBMTP_Clear_Errorstack(g_dev);
    return buf;
}

static const char *access_name(uint16_t cap) {
    switch (cap) {
        case 0x0000: return "读写";
        case 0x0001: return "只读（不可删）";
        case 0x0002: return "只读（可删）";
        default: return "未知";
    }
}

/* 列一层目录，调用方负责逐条 LIBMTP_destroy_file_t。空目录与出错都返回 NULL。 */
static LIBMTP_file_t *list_dir(uint32_t parent_id) {
    return LIBMTP_Get_Files_And_Folders(g_dev, g_sd_storage, parent_id);
}

static void free_list(LIBMTP_file_t *list) {
    while (list) {
        LIBMTP_file_t *next = list->next;
        LIBMTP_destroy_file_t(list);
        list = next;
    }
}

static int count_list(LIBMTP_file_t *list) {
    int n = 0;
    for (LIBMTP_file_t *f = list; f; f = f->next) n++;
    return n;
}

/* 在一层列表里按名找条目（大小写不敏感，FAT 语义）。want_dir: 1=文件夹 0=文件 -1=任意 */
static LIBMTP_file_t *find_entry(LIBMTP_file_t *list, const char *name, int want_dir) {
    for (LIBMTP_file_t *f = list; f; f = f->next) {
        if (!f->filename) continue;
        int is_dir = (f->filetype == LIBMTP_FILETYPE_FOLDER);
        if (want_dir >= 0 && is_dir != want_dir) continue;
        if (strcasecmp(f->filename, name) == 0) return f;
    }
    return NULL;
}

static void print_entries(LIBMTP_file_t *list, int max_print) {
    int shown = 0;
    for (LIBMTP_file_t *f = list; f; f = f->next) {
        if (shown >= max_print) {
            printf("    …（其余 %d 条略）\n", count_list(list) - shown);
            break;
        }
        printf("    %s %s  id=0x%08x parent=0x%08x size=%llu mtime=%lld\n",
               f->filetype == LIBMTP_FILETYPE_FOLDER ? "[目录]" : "[文件]",
               f->filename ? f->filename : "(无名)",
               f->item_id, f->parent_id,
               (unsigned long long)f->filesize,
               (long long)f->modificationdate);
        shown++;
    }
    fflush(stdout);
}

/* 逐层解析路径（相对 SD 根），成功返回末层目录 id，失败返回 0 */
static uint32_t resolve_dir(const char *path) {
    uint32_t parent = ROOT_PARENT;
    char buf[512];
    snprintf(buf, sizeof(buf), "%s", path);
    char *save = NULL;
    for (char *tok = strtok_r(buf, "/", &save); tok; tok = strtok_r(NULL, "/", &save)) {
        LIBMTP_file_t *list = list_dir(parent);
        LIBMTP_file_t *hit = find_entry(list, tok, 1);
        uint32_t id = hit ? hit->item_id : 0;
        free_list(list);
        if (!id) return 0;
        parent = id;
    }
    return parent;
}

/* 经 mkstemp 的 fd 写本地暂存文件（截断后重写），返回字节数，失败 -1。
 * 全程不按路径重开，路径被换成符号链接也劫持不到。 */
static long write_local(int fd, const char *content) {
    if (fd < 0 || ftruncate(fd, 0) != 0 || lseek(fd, 0, SEEK_SET) < 0) return -1;
    size_t len = strlen(content);
    size_t done = 0;
    while (done < len) {
        ssize_t n = write(fd, content + done, len - done);
        if (n <= 0) return -1;
        done += (size_t)n;
    }
    return (long)len;
}

/* 上传本地暂存 fd 到 parent_id 下，remote_name 为设备上文件名。
 * 成功返回本次创建的新 id，失败 0。走 fd 版发送，不按路径重开。 */
static uint32_t upload_file(int local_fd, const char *remote_name,
                            uint32_t parent_id, uint64_t size) {
    if (local_fd < 0 || lseek(local_fd, 0, SEEK_SET) < 0) return 0;
    LIBMTP_file_t *meta = LIBMTP_new_file_t();
    if (!meta) return 0;
    meta->filename = strdup(remote_name);
    if (!meta->filename) { LIBMTP_destroy_file_t(meta); return 0; }
    meta->filesize = size;
    meta->filetype = LIBMTP_FILETYPE_UNKNOWN;
    meta->parent_id = parent_id;
    meta->storage_id = g_sd_storage;
    int ret = LIBMTP_Send_File_From_File_Descriptor(g_dev, local_fd, meta, NULL, NULL);
    uint32_t new_id = (ret == 0) ? meta->item_id : 0;
    LIBMTP_destroy_file_t(meta);
    return new_id;
}

/* 在 parent 下按名查任意条目（文件或目录），三态返回：
 * 1=存在（id/是否目录经出参返回），0=不存在，
 * -1=列举失败。空目录与列举失败 libmtp 都返回 NULL，
 * 靠错误栈区分：列举前先清栈，NULL 且有错误栈才是失败。
 * 列举失败绝不能当不存在——调用方必须跳过该步，
 * 否则会在没看清的目录里创建/覆盖疑似用户文件。 */
static int lookup_entry(uint32_t parent_id, const char *name,
                        uint32_t *out_id, int *out_is_dir) {
    LIBMTP_Clear_Errorstack(g_dev);
    LIBMTP_file_t *list = list_dir(parent_id);
    if (!list && LIBMTP_Get_Errorstack(g_dev)) {
        dump_errorstack("lookup_entry");
        return -1;
    }
    LIBMTP_file_t *hit = find_entry(list, name, -1);
    int found = hit != NULL;
    if (hit) {
        if (out_id) *out_id = hit->item_id;
        if (out_is_dir)
            *out_is_dir = (hit->filetype == LIBMTP_FILETYPE_FOLDER);
    }
    free_list(list);
    return found;
}

/* 创建前预检三态：1=已有同名条目，0=不存在，-1=列举失败。
 * 有同名或列举失败就绝不创建/覆盖/删除，疑似用户文件原样保留。 */
static int name_exists(uint32_t parent_id, const char *name) {
    return lookup_entry(parent_id, name, NULL, NULL);
}

/* 回查本次创建的 id 本身：parent 下该 id 存在、名与大小相符返回 1。
 * 只认创建返回的 id，不按名认领同名条目（可能是用户文件）。 */
static int verify_created(uint32_t parent_id, uint32_t id, const char *name,
                          uint64_t expect_size) {
    LIBMTP_file_t *list = list_dir(parent_id);
    int ok = 0;
    for (LIBMTP_file_t *f = list; f; f = f->next) {
        if (f->item_id != id) continue;
        if (f->filename && strcasecmp(f->filename, name) == 0 &&
            f->filesize == expect_size) ok = 1;
        else printf("    回查不符：id=0x%08x 名=%s 大小=%llu（期望 %s / %llu）\n",
                    id, f->filename ? f->filename : "(无名)",
                    (unsigned long long)f->filesize, name,
                    (unsigned long long)expect_size);
        break;
    }
    free_list(list);
    return ok;
}

static int delete_id(uint32_t id, const char *what) {
    if (!id) return 0;
    int ret = LIBMTP_Delete_Object(g_dev, id);
    if (ret != 0) {
        printf("    删除失败 %s (id=0x%08x)\n", what, id);
        dump_errorstack("delete");
        return 0;
    }
    printf("    已删除 %s\n", what);
    fflush(stdout);
    return 1;
}

int main(void) {
    printf("=== SWizardNeo MTP 文件管理探针 ===\n");
    printf("前置：Lite 已开 DBI -> Run MTP responder，USB 线连 Mac，SWizardNeo/OpenMTP 已关闭。\n\n");
    fflush(stdout);

    /* 本地暂存文件：mkstemp 独占创建（root 运行，固定 /tmp 路径可被符号链接劫持），
     * 路径留到汇总时 unlink。 */
    char local_src_buf[] = "/tmp/swizard_probe_src_XXXXXX";
    const char *local_src = NULL;
    int src_fd = -1; /* mkstemp 后全程持有，汇总时 close + unlink */

    /* ---- 打开设备：沿用 PrivilegedMTPSession 已验证做法 ---- */
    libusb_context *usb_ctx = NULL;
    if (libusb_init(&usb_ctx) == 0) {
        libusb_device_handle *h = libusb_open_device_with_vid_pid(usb_ctx, 0x057E, 0x201D);
        if (h) {
            libusb_set_auto_detach_kernel_driver(h, 1);
            int dr = libusb_detach_kernel_driver(h, 0);
            printf("内核驱动分离返回：%d\n", dr);
            libusb_close(h);
        } else {
            printf("libusb 未找到 Switch（057E:201D），继续尝试 libmtp 枚举\n");
        }
        libusb_exit(usb_ctx);
    }
    fflush(stdout);

    LIBMTP_Init();
    LIBMTP_raw_device_t *rawdevs = NULL;
    int numdevs = 0;
    LIBMTP_error_number_t err = LIBMTP_Detect_Raw_Devices(&rawdevs, &numdevs);
    if (err != LIBMTP_ERROR_NONE || numdevs == 0) {
        printf("[FAIL] 未找到 MTP 设备（err=%d, numdevs=%d）。确认 DBI 在 Run MTP responder、线是数据线、没有别的软件占设备。\n",
               (int)err, numdevs);
        return 1;
    }
    int pick = -1;
    for (int i = 0; i < numdevs; i++) {
        printf("枚举到 MTP 设备 %d：%s %s (VID=%04x PID=%04x)\n", i,
               rawdevs[i].device_entry.vendor ? rawdevs[i].device_entry.vendor : "?",
               rawdevs[i].device_entry.product ? rawdevs[i].device_entry.product : "?",
               rawdevs[i].device_entry.vendor_id, rawdevs[i].device_entry.product_id);
        if (rawdevs[i].device_entry.vendor_id == 0x057E &&
            rawdevs[i].device_entry.product_id == 0x201D) pick = i;
    }
    fflush(stdout);
    if (pick < 0) {
        printf("[FAIL] 枚举到的 MTP 设备里没有 Switch（057E:201D），不打开其它设备。\n");
        free(rawdevs);
        return 1;
    }
    g_dev = LIBMTP_Open_Raw_Device_Uncached(&rawdevs[pick]);
    free(rawdevs);
    if (!g_dev) {
        printf("[FAIL] LIBMTP_Open_Raw_Device_Uncached 打开设备失败。\n");
        return 1;
    }
    printf("设备已打开。\n\n");
    fflush(stdout);

    /* ---- a. 列全部存储 ---- */
    double t = now_sec();
    int a_ok = 0;
    if (LIBMTP_Get_Storage(g_dev, LIBMTP_STORAGE_SORTBY_NOTSORTED) != 0) {
        record("a. 列全部存储", 0, t, "LIBMTP_Get_Storage 失败：%s", dump_errorstack("get_storage"));
    } else {
        int n = 0;
        for (LIBMTP_devicestorage_t *s = g_dev->storage; s; s = s->next) {
            const char *desc = s->StorageDescription ? s->StorageDescription : "(无描述)";
            printf("  存储 id=0x%08x 名称=%s 读写=%s(0x%04x) 容量=%.2f GB 剩余=%.2f GB 卷标=%s\n",
                   s->id, desc, access_name(s->AccessCapability), s->AccessCapability,
                   s->MaxCapacity / 1e9, s->FreeSpaceInBytes / 1e9,
                   s->VolumeIdentifier ? s->VolumeIdentifier : "(无)");
            n++;
            if (strncmp(desc, "1:", 2) == 0) g_sd_storage = s->id;
        }
        fflush(stdout);
        a_ok = (n > 0 && g_sd_storage != 0);
        record("a. 列全部存储", a_ok, t, "共 %d 个存储，1: SD Card id=0x%08x%s",
               n, g_sd_storage, g_sd_storage ? "" : "（没找到 1: 前缀，后续步骤跳过）");
    }
    if (!g_sd_storage) goto summary;

    /* ---- b. 列 SD 根目录 ---- */
    t = now_sec();
    {
        LIBMTP_Clear_Errorstack(g_dev);
        LIBMTP_file_t *list = list_dir(ROOT_PARENT);
        int listed = list != NULL || !LIBMTP_Get_Errorstack(g_dev);
        int n = count_list(list);
        print_entries(list, 60);
        int mtime_nonzero = 0;
        for (LIBMTP_file_t *f = list; f; f = f->next)
            if (f->modificationdate != 0) mtime_nonzero++;
        free_list(list);
        record("b. 列 SD 根目录", listed, t, "根目录 %d 条，mtime 非零 %d 条%s",
               n, mtime_nonzero, !listed ? "（空或出错，看错误栈）" : "");
        if (!listed) dump_errorstack("list_root");
    }

    /* ---- c. 列 atmosphere/contents ---- */
    t = now_sec();
    uint32_t contents_id = resolve_dir("atmosphere/contents");
    if (!contents_id) {
        record("c. 列 atmosphere/contents", 0, t, "逐层解析失败（目录不存在或列举失败）");
        dump_errorstack("resolve_contents");
    } else {
        LIBMTP_Clear_Errorstack(g_dev);
        LIBMTP_file_t *list = list_dir(contents_id);
        int listed = list != NULL || !LIBMTP_Get_Errorstack(g_dev);
        int n = count_list(list);
        print_entries(list, 20);
        free_list(list);
        record("c. 列 atmosphere/contents", listed, t, "contents id=0x%08x，共 %d 条", contents_id, n);
        if (!listed) dump_errorstack("list_contents");
    }

    /* ---- d. 上传 txt 到 SD 根目录并回查 ---- */
    t = now_sec();
    const char *content_v1 = "SWizardNeo MTP probe v1\n";
    long size_v1 = -1;
    src_fd = mkstemp(local_src_buf);
    if (src_fd >= 0) {
        local_src = local_src_buf;
        size_v1 = write_local(src_fd, content_v1);
    }
    uint32_t root_file_id = 0;
    int probe_txt_state = size_v1 < 0 ? 0
        : name_exists(ROOT_PARENT, "swizard-probe.txt");
    int probe_renamed_state = size_v1 < 0 ? 0
        : name_exists(ROOT_PARENT, "swizard-probe-renamed.txt");
    if (size_v1 < 0) {
        record("d. 上传 txt 到 SD 根目录", 0, t, "写本地暂存文件失败，后续上传类步骤跳过");
        goto summary;
    } else if (probe_txt_state < 0 || probe_renamed_state < 0) {
        /* 列举失败看不清根目录：跳过该步，探针整体中止，
         * 不在没看清的目录里创建。 */
        record("d. 上传 txt 到 SD 根目录", -1, t,
               "列 SD 根目录失败（见错误栈），无法预检同名条目，跳过；请手动确认后重跑");
        goto summary;
    } else if (probe_txt_state > 0 || probe_renamed_state > 0) {
        /* 同名条目已在卡上：疑似用户文件（或上次探针残留），不覆盖不删除，
         * 探针整体中止，请手动确认/改名后重跑。 */
        record("d. 上传 txt 到 SD 根目录", -1, t,
               "SD 根目录已有 swizard-probe.txt 或 swizard-probe-renamed.txt，未动它；请手动确认后重跑");
        goto summary;
    } else {
        root_file_id = upload_file(src_fd, "swizard-probe.txt", ROOT_PARENT, (uint64_t)size_v1);
        if (!root_file_id) {
            char err[512];
            snprintf(err, sizeof(err), "%s", dump_errorstack("upload_root"));
            int residue = name_exists(ROOT_PARENT, "swizard-probe.txt");
            record("d. 上传 txt 到 SD 根目录", 0, t,
                   "Send_File 失败：%s%s", err,
                   residue > 0 ? "；swizard-probe.txt 已出现（可能半成品），未按名删除，请手动检查"
                   : residue < 0 ? "；列目录失败，无法确认半成品残留，请手动检查"
                   : "");
        } else {
            int found = verify_created(ROOT_PARENT, root_file_id, "swizard-probe.txt", (uint64_t)size_v1);
            record("d. 上传 txt 到 SD 根目录", found, t,
                   "上传 id=0x%08x，回查%s", root_file_id, found ? "存在且大小相符" : "没找到或大小不符");
        }
    }

    /* ---- e. 新建文件夹再往里上传（命门） ---- */
    t = now_sec();
    uint32_t probe_dir_id = 0;
    int probe_dir_created = 0;
    uint32_t probe_dir_file_id = 0;
    int inside_not_ours = 0; /* inside.txt 预检时已有/看不清，i 步不算残留 */
    {
        /* 建目录前查任意同名：同名文件占位时绝不建目录硬撞，
         * 列举失败看不清时跳过该步。 */
        uint32_t existing_id = 0;
        int existing_is_dir = 0;
        int dir_state = lookup_entry(ROOT_PARENT, "swizard-probe-dir",
                                     &existing_id, &existing_is_dir);
        if (dir_state < 0) {
            record("e. 新建文件夹并往里上传（命门）", -1, t,
                   "列 SD 根目录失败（见错误栈），无法预检 swizard-probe-dir，跳过");
        } else if (dir_state > 0 && !existing_is_dir) {
            record("e. 新建文件夹并往里上传（命门）", -1, t,
                   "SD 根目录已有同名文件 swizard-probe-dir，未动它；请手动确认后重跑");
        } else {
            if (dir_state > 0) {
                probe_dir_id = existing_id;
            } else {
                char name[] = "swizard-probe-dir";
                probe_dir_id = LIBMTP_Create_Folder(g_dev, name, ROOT_PARENT, g_sd_storage);
                if (probe_dir_id) probe_dir_created = 1;
                else dump_errorstack("mkdir_probe_dir");
            }
            int inside_state = (!probe_dir_id || probe_dir_created) ? 0
                : name_exists(probe_dir_id, "inside.txt");
            if (!probe_dir_id) {
                record("e. 新建文件夹并往里上传（命门）", 0, t, "Create_Folder 失败，见错误栈");
            } else if (inside_state > 0) {
                /* 目录是上次残留且里面已有 inside.txt：疑似用户文件，不覆盖不删除。 */
                inside_not_ours = 1;
                record("e. 新建文件夹并往里上传（命门）", -1, t,
                       "swizard-probe-dir 已存在且含 inside.txt，未动它；请手动确认后重跑");
            } else if (inside_state < 0) {
                inside_not_ours = 1;
                record("e. 新建文件夹并往里上传（命门）", -1, t,
                       "列 swizard-probe-dir 失败（见错误栈），无法预检 inside.txt，跳过");
            } else if (!probe_dir_created) {
                inside_not_ours = 1;
                record("e. 新建文件夹并往里上传（命门）", -1, t,
                       "swizard-probe-dir 已存在（上次残留？）id=0x%08x，本次不删目录本身", probe_dir_id);
            } else {
                /* 第一次：建完立即上传，不做任何刷新 */
                probe_dir_file_id = upload_file(src_fd, "inside.txt", probe_dir_id, (uint64_t)size_v1);
                if (probe_dir_file_id) {
                    int found = verify_created(probe_dir_id, probe_dir_file_id, "inside.txt", (uint64_t)size_v1);
                    record("e. 新建文件夹并往里上传（命门）", found, t,
                           "建完立即上传成功（目录%s），回查%s",
                           probe_dir_created ? "本次新建" : "已存在",
                           found ? "存在" : "没找到");
                } else {
                    char first_err[512];
                    snprintf(first_err, sizeof(first_err), "%s",
                             dump_errorstack("upload_new_dir_immediate"));
                    int residue = name_exists(probe_dir_id, "inside.txt");
                    if (residue > 0) {
                        /* 首次上传报错但同名条目已出现：可能是半成品，id 未知，
                         * 不按名删除、不重试覆盖，留给手动检查。 */
                        record("e. 新建文件夹并往里上传（命门）", 0, t,
                               "立即上传被拒（%s）且 inside.txt 已出现（可能半成品），未按名删除，请手动检查",
                               first_err);
                    } else if (residue < 0) {
                        record("e. 新建文件夹并往里上传（命门）", 0, t,
                               "立即上传被拒（%s），列目录失败无法确认 inside.txt 半成品残留，不重试，请手动检查",
                               first_err);
                    } else {
                        printf("  建完立即上传被拒，接着试刷新后重试：\n");
                        /* 刷新：列父目录 + 列新目录，再重试 */
                        LIBMTP_file_t *r = list_dir(ROOT_PARENT);
                        LIBMTP_file_t *again = find_entry(r, "swizard-probe-dir", 1);
                        if (again) probe_dir_id = again->item_id;
                        free_list(r);
                        LIBMTP_file_t *inner = list_dir(probe_dir_id);
                        free_list(inner);
                        probe_dir_file_id = upload_file(src_fd, "inside.txt", probe_dir_id, (uint64_t)size_v1);
                        if (probe_dir_file_id) {
                            int found = verify_created(probe_dir_id, probe_dir_file_id, "inside.txt", (uint64_t)size_v1);
                            record("e. 新建文件夹并往里上传（命门）", found, t,
                                   "立即上传被拒（%s），列父目录+列新目录刷新后重试成功，回查%s",
                                   first_err, found ? "存在" : "没找到");
                        } else {
                            char retry_err[512];
                            snprintf(retry_err, sizeof(retry_err), "%s",
                                     dump_errorstack("upload_new_dir_retry"));
                            int retry_residue = name_exists(probe_dir_id, "inside.txt");
                            record("e. 新建文件夹并往里上传（命门）", 0, t,
                                   "立即上传被拒（%s），刷新后重试仍失败：%s%s",
                                   first_err, retry_err,
                                   retry_residue > 0
                                       ? "；inside.txt 已出现（可能半成品），未按名删除，请手动检查"
                                   : retry_residue < 0
                                       ? "；列目录失败，无法确认 inside.txt 半成品残留，请手动检查"
                                       : "");
                        }
                    }
                }
            }
        }
    }

    /* ---- f. 金手指路径全链路 ---- */
    t = now_sec();
    /* 逐层记账：只删本次新建的层级。层级顺序 atmosphere / contents / TID / cheats */
    const char *cheat_layers[4] = {"atmosphere", "contents", "0100000000000000", "cheats"};
    uint32_t cheat_layer_ids[4] = {0, 0, 0, 0};
    int cheat_layer_created[4] = {0, 0, 0, 0};
    uint32_t cheat_file_id = 0;
    int cheat_not_ours = 0; /* cheat txt 预检时已有/看不清，i 步不算残留 */
    {
        uint32_t parent = ROOT_PARENT;
        int ok = 1;
        int skip = 0;
        for (int i = 0; i < 4 && ok && !skip; i++) {
            /* 建目录前查任意同名：同名文件占位时不建目录硬撞，
             * 列举失败看不清时跳过该步。 */
            uint32_t existing_id = 0;
            int existing_is_dir = 0;
            int layer_state = lookup_entry(parent, cheat_layers[i],
                                           &existing_id, &existing_is_dir);
            if (layer_state < 0) {
                printf("  层级预检列举失败：%s\n", cheat_layers[i]);
                skip = 1;
                break;
            }
            if (layer_state > 0 && !existing_is_dir) {
                printf("  层级同名文件占位，未动它：%s\n", cheat_layers[i]);
                skip = 1;
                break;
            }
            if (layer_state > 0) {
                cheat_layer_ids[i] = existing_id;
                printf("  层级已存在：%s id=0x%08x\n", cheat_layers[i], existing_id);
            } else {
                char name[64];
                snprintf(name, sizeof(name), "%s", cheat_layers[i]);
                cheat_layer_ids[i] = LIBMTP_Create_Folder(g_dev, name, parent, g_sd_storage);
                if (cheat_layer_ids[i]) {
                    cheat_layer_created[i] = 1;
                    printf("  层级新建：%s id=0x%08x\n", cheat_layers[i], cheat_layer_ids[i]);
                    /* 新建后列一遍父目录刷新映射，再往下走 */
                    LIBMTP_file_t *refresh = list_dir(parent);
                    free_list(refresh);
                } else {
                    printf("  层级新建失败：%s\n", cheat_layers[i]);
                    dump_errorstack("mkdir_cheat_layer");
                    ok = 0;
                }
            }
            parent = cheat_layer_ids[i];
        }
        fflush(stdout);
        int cheat_state = (ok && !skip)
            ? name_exists(cheat_layer_ids[3], "swizard-probe-cheat.txt") : 0;
        if (skip) {
            record("f. 金手指路径全链路", -1, t,
                   "逐层预检未通过（列举失败或同名文件占位，见上方日志），跳过，未动已有条目");
        } else if (!ok) {
            record("f. 金手指路径全链路", 0, t, "逐层建目录失败，见上方日志");
        } else if (cheat_state < 0) {
            cheat_not_ours = 1;
            record("f. 金手指路径全链路", -1, t,
                   "列 cheats 目录失败（见错误栈），无法预检 swizard-probe-cheat.txt，跳过");
        } else if (cheat_state > 0) {
            /* 同名条目已在 cheats 里：疑似用户文件，不覆盖不删除。 */
            cheat_not_ours = 1;
            record("f. 金手指路径全链路", -1, t,
                   "cheats 已有 swizard-probe-cheat.txt，未动它；请手动确认后重跑");
        } else {
            cheat_file_id = upload_file(src_fd, "swizard-probe-cheat.txt",
                                        cheat_layer_ids[3], (uint64_t)size_v1);
            if (!cheat_file_id) {
                char first_err[512];
                snprintf(first_err, sizeof(first_err), "%s",
                         dump_errorstack("upload_cheat_first"));
                int residue = name_exists(cheat_layer_ids[3],
                                          "swizard-probe-cheat.txt");
                if (residue > 0) {
                    /* 首次上传报错但同名条目已出现：可能是半成品，id 未知，
                     * 不按名删除、不重试覆盖，留给手动检查。 */
                    record("f. 金手指路径全链路", 0, t,
                           "cheats 上传被拒（%s）且 swizard-probe-cheat.txt 已出现（可能半成品），未按名删除，请手动检查",
                           first_err);
                } else if (residue < 0) {
                    record("f. 金手指路径全链路", 0, t,
                           "cheats 上传被拒（%s），列目录失败无法确认半成品残留，不重试，请手动检查",
                           first_err);
                } else {
                    /* 刷新 cheats 目录后重试一次 */
                    printf("  金手指 txt 首次上传被拒，刷新后重试：\n");
                    LIBMTP_file_t *refresh = list_dir(cheat_layer_ids[3]);
                    free_list(refresh);
                    cheat_file_id = upload_file(src_fd, "swizard-probe-cheat.txt",
                                                cheat_layer_ids[3], (uint64_t)size_v1);
                    if (!cheat_file_id) {
                        char retry_err[512];
                        snprintf(retry_err, sizeof(retry_err), "%s",
                                 dump_errorstack("upload_cheat_retry"));
                        int retry_residue = name_exists(
                            cheat_layer_ids[3], "swizard-probe-cheat.txt");
                        record("f. 金手指路径全链路", 0, t,
                               "cheats 上传被拒（%s），刷新后重试仍失败：%s%s",
                               first_err, retry_err,
                               retry_residue > 0
                                   ? "；swizard-probe-cheat.txt 已出现（可能半成品），未按名删除，请手动检查"
                               : retry_residue < 0
                                   ? "；列目录失败，无法确认半成品残留，请手动检查"
                                   : "");
                    }
                }
            }
            if (cheat_file_id) {
                int found = verify_created(cheat_layer_ids[3], cheat_file_id, "swizard-probe-cheat.txt",
                                           (uint64_t)size_v1);
                record("f. 金手指路径全链路", found, t,
                       "atmosphere/contents/0100000000000000/cheats 上传成功，回查%s（新建层级 %d 层）",
                       found ? "存在" : "没找到",
                       cheat_layer_created[0] + cheat_layer_created[1] +
                       cheat_layer_created[2] + cheat_layer_created[3]);
            }
        }
    }

    /* ---- g. 同名覆盖：先试直接覆盖（预期被拒），再先删再发 ---- */
    t = now_sec();
    uint32_t pending_old_id = 0, pending_direct_id = 0;
    {
        const char *content_v2 = "SWizardNeo MTP probe v2, longer content for overwrite check\n";
        long size_v2 = write_local(src_fd, content_v2);
        if (!root_file_id) {
            record("g. 同名覆盖（先删再发）", -1, t, "d 步没成功，跳过");
        } else if (size_v2 < 0) {
            record("g. 同名覆盖（先删再发）", 0, t, "写本地暂存文件失败");
        } else {
            uint32_t direct = upload_file(src_fd, "swizard-probe.txt",
                                          ROOT_PARENT, (uint64_t)size_v2);
            char direct_note[256];
            if (direct) {
                LIBMTP_Clear_Errorstack(g_dev);
                LIBMTP_file_t *list = list_dir(ROOT_PARENT);
                int listed = list && !LIBMTP_Get_Errorstack(g_dev);
                int old_present = 0, matches = 0, verified = 0;
                for (LIBMTP_file_t *f = list; f; f = f->next) {
                    if (f->item_id == root_file_id && direct != root_file_id) old_present = 1;
                    if (!f->filename || strcasecmp(f->filename, "swizard-probe.txt") != 0) continue;
                    matches++;
                    if (f->item_id == direct && f->filetype != LIBMTP_FILETYPE_FOLDER &&
                        f->filesize == (uint64_t)size_v2) verified = 1;
                }
                free_list(list);
                if (!listed) dump_errorstack("overwrite_direct");
                if (!listed || old_present || matches != 1 || !verified) {
                    pending_direct_id = direct;
                    if (direct != root_file_id && (!listed || old_present))
                        pending_old_id = root_file_id;
                    root_file_id = 0;
                    record("g. 同名覆盖（先删再发）", 0, t,
                           "直接同名覆盖回查不符（id=0x%08x）", direct);
                    goto rename_probe;
                }
                snprintf(direct_note, sizeof(direct_note), "直接同名覆盖竟然成功（id=0x%08x）", direct);
                root_file_id = direct;
            } else {
                snprintf(direct_note, sizeof(direct_note), "直接同名覆盖被拒（预期）：%s",
                         dump_errorstack("overwrite_direct"));
            }
            printf("  %s\n", direct_note);
            /* 先删再发：只删本次创建的 root_file_id，不按名回查删除 */
            int deleted = delete_id(root_file_id, "swizard-probe.txt（覆盖前删除）");
            if (deleted) root_file_id = 0;
            uint32_t resent = 0;
            char resend_note[384] = "";
            if (deleted) {
                resent = upload_file(src_fd, "swizard-probe.txt",
                                     ROOT_PARENT, (uint64_t)size_v2);
                if (!resent) {
                    char err[512];
                    snprintf(err, sizeof(err), "%s",
                             dump_errorstack("overwrite_resend"));
                    int residue = name_exists(ROOT_PARENT, "swizard-probe.txt");
                    snprintf(resend_note, sizeof(resend_note), "（%s%s）", err,
                             residue > 0
                                 ? "；swizard-probe.txt 已出现（可能半成品），未按名删除，请手动检查"
                             : residue < 0
                                 ? "；列目录失败，无法确认半成品残留，请手动检查"
                                 : "");
                }
            }
            int found = resent ? verify_created(ROOT_PARENT, resent, "swizard-probe.txt",
                                                (uint64_t)size_v2) : 0;
            if (resent) root_file_id = resent;
            record("g. 同名覆盖（先删再发）", found, t,
                   "%s；先删再发%s%s，回查新大小 %ld %s",
                   direct_note, resent ? "成功" : "失败", resend_note, size_v2,
                   found ? "相符" : "不符/没找到");
        }
    }

rename_probe:
    /* ---- h. rename 试探 ---- */
    t = now_sec();
    int renamed = 0;
    {
        int renamed_state = root_file_id
            ? name_exists(ROOT_PARENT, "swizard-probe-renamed.txt") : 0;
        if (!root_file_id) {
            record("h. rename 试探", -1, t, "没有可改名的探针文件，跳过");
        } else if (renamed_state < 0) {
            record("h. rename 试探", -1, t,
                   "列 SD 根目录失败（见错误栈），无法预检改名目标，跳过");
        } else if (renamed_state > 0) {
            /* 改名目标已有同名条目：疑似用户文件，不改名覆盖它。 */
            record("h. rename 试探", -1, t,
                   "SD 根目录已有 swizard-probe-renamed.txt，未动它；请手动确认后重跑");
        } else {
            char newname[] = "swizard-probe-renamed.txt";
            int ret = LIBMTP_Set_Object_Filename(g_dev, root_file_id, newname);
            if (ret != 0) {
                record("h. rename 试探", 0, t, "Set_Object_Filename 返回 %d：%s",
                       ret, dump_errorstack("rename"));
            } else {
                /* 只认本次创建的 id 已改成新名，不按名认领同名条目 */
                LIBMTP_file_t *root = list_dir(ROOT_PARENT);
                for (LIBMTP_file_t *f = root; f; f = f->next)
                    if (f->item_id == root_file_id && f->filename &&
                        strcasecmp(f->filename, "swizard-probe-renamed.txt") == 0)
                        renamed = 1;
                free_list(root);
                record("h. rename 试探", renamed, t, "改名返回成功，回列%s",
                       renamed ? "见到新名" : "没见到新名");
                if (renamed) {
                    char back[] = "swizard-probe.txt";
                    int ret2 = LIBMTP_Set_Object_Filename(g_dev, root_file_id, back);
                    printf("  改回原名返回：%d\n", ret2);
                    if (ret2 == 0) renamed = 0;
                    else dump_errorstack("rename_back");
                    fflush(stdout);
                }
            }
        }
    }

    /* ---- i. 清理探针自己建的东西 ---- */
    t = now_sec();
    {
        int cleaned = 0, attempted = 0;
        /* f 的测试 txt 与新建层级（深到浅） */
        /* 只删本次创建返回的 id；上传失败的半成品 id 未知，不按名删，
         * f 步已提示手动检查。 */
        if (cheat_file_id) { attempted++; cleaned += delete_id(cheat_file_id, "cheats/swizard-probe-cheat.txt"); }
        for (int i = 3; i >= 0; i--) {
            if (cheat_layer_created[i] && cheat_layer_ids[i]) {
                attempted++;
                char what[128];
                snprintf(what, sizeof(what), "金手指测试目录层级 %s", cheat_layers[i]);
                cleaned += delete_id(cheat_layer_ids[i], what);
            }
        }
        /* e 的 inside.txt 与目录（目录仅本次新建才删） */
        if (probe_dir_file_id) { attempted++; cleaned += delete_id(probe_dir_file_id, "swizard-probe-dir/inside.txt"); }
        if (probe_dir_created && probe_dir_id) {
            attempted++;
            cleaned += delete_id(probe_dir_id, "swizard-probe-dir");
        }
        /* d/g/h 的根目录文件（改名没改回时按新名删） */
        if (pending_old_id) {
            attempted++;
            cleaned += delete_id(pending_old_id, "swizard-probe.txt（同名覆盖旧对象）");
        }
        if (pending_direct_id) {
            attempted++;
            cleaned += delete_id(pending_direct_id, "swizard-probe.txt");
        }
        if (root_file_id) {
            attempted++;
            cleaned += delete_id(root_file_id, renamed ? "swizard-probe-renamed.txt" : "swizard-probe.txt");
        }
        /* 回查无残留，不以拿到 id 为前提：上传失败的半成品
         * id 未知，靠同名回查才发现得了。d 步预检已保证
         * 探针名创建前不存在，残留即本次的；inside.txt /
         * cheat 预检时已有或看不清的已标记不算残留。
         * 列举失败算残留未知，该步判失败并提示手动检查，
         * 绝不当无残留报 PASS。 */
        int residue = 0, residue_unknown = 0;
        int states[4];
        states[0] = name_exists(ROOT_PARENT, "swizard-probe.txt");
        states[1] = name_exists(ROOT_PARENT, "swizard-probe-renamed.txt");
        states[2] = probe_dir_created
            ? name_exists(ROOT_PARENT, "swizard-probe-dir") : 0;
        states[3] = (probe_dir_id && !inside_not_ours)
            ? name_exists(probe_dir_id, "inside.txt") : 0;
        for (int i = 0; i < 4; i++) {
            if (states[i] > 0) residue++;
            else if (states[i] < 0) residue_unknown++;
        }
        if (cheat_layer_ids[3] && !cheat_not_ours) {
            int cheat_residue = name_exists(cheat_layer_ids[3],
                                            "swizard-probe-cheat.txt");
            if (cheat_residue > 0) residue++;
            else if (cheat_residue < 0) residue_unknown++;
        }
        record("i. 清理探针文件与目录",
               attempted == cleaned && residue == 0 && residue_unknown == 0, t,
               "删除 %d/%d，残留 %d 项%s", cleaned, attempted, residue,
               residue_unknown
                   ? "，另有列目录失败无法确认残留，请手动检查" : "");
    }

    /* ---- j. 中文文件名全链路 ---- */
    t = now_sec();
    {
        long size = write_local(src_fd, content_v1);
        const char *zh_name = "探针测试.txt";
        uint32_t id = 0;
        int zh_state = size < 0 ? 0 : name_exists(ROOT_PARENT, zh_name);
        if (size < 0) {
            record("j. 中文文件名上传/列出/删除", 0, t, "写本地暂存文件失败，跳过上传");
        } else if (zh_state < 0) {
            record("j. 中文文件名上传/列出/删除", -1, t,
                   "列 SD 根目录失败（见错误栈），无法预检 探针测试.txt，跳过");
        } else if (zh_state > 0) {
            /* 同名条目已在卡上：疑似用户文件，不覆盖不删除。 */
            record("j. 中文文件名上传/列出/删除", -1, t,
                   "SD 根目录已有 探针测试.txt，未动它；请手动确认后重跑");
        } else if (!(id = upload_file(src_fd, zh_name, ROOT_PARENT, (uint64_t)size))) {
            char err[512];
            snprintf(err, sizeof(err), "%s", dump_errorstack("upload_zh"));
            int residue = name_exists(ROOT_PARENT, zh_name);
            record("j. 中文文件名上传/列出/删除", 0, t,
                   "中文名上传失败：%s%s", err,
                   residue > 0 ? "；探针测试.txt 已出现（可能半成品），未按名删除，请手动检查"
                   : residue < 0 ? "；列目录失败，无法确认半成品残留，请手动检查"
                   : "");
        } else {
            /* 只认本次创建的 id 已按中文名列出，删除也只删这个 id */
            int listed = verify_created(ROOT_PARENT, id, zh_name, (uint64_t)size);
            int deleted = delete_id(id, "探针测试.txt");
            record("j. 中文文件名上传/列出/删除", listed && deleted, t,
                   "上传成功，回列%s，删除%s",
                   listed ? "见到中文名" : "没见到（乱码或被改名）",
                   deleted ? "成功" : "失败");
        }
    }

summary:
    printf("\n=== 汇总 ===\n");
    int pass = 0, fail = 0, skip = 0;
    for (int i = 0; i < g_result_count; i++) {
        StepResult *r = &g_results[i];
        printf("[%s] %s（%.1f 秒）%s\n",
               r->status == 1 ? "PASS" : (r->status == 0 ? "FAIL" : "SKIP"),
               r->name, r->seconds, r->detail);
        if (r->status == 1) pass++;
        else if (r->status == 0) fail++;
        else skip++;
    }
    printf("合计：PASS %d，FAIL %d，SKIP %d\n", pass, fail, skip);
    printf("把以上全部输出截图或复制回传。\n");
    fflush(stdout);

    if (src_fd >= 0) close(src_fd);
    if (local_src) unlink(local_src);
    LIBMTP_Release_Device(g_dev);
    return fail > 0 ? 2 : (pass == MAX_STEPS ? 0 : 3);
}
