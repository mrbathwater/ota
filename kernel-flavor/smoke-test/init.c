// Minimal init for booting the freshly built kernel in QEMU, see ../smoke-test.sh
//
// It proves three things that compiling cannot: the kernel boots, KernelSU and SUSFS answer on their userspace
// interface with the versions we pinned, and the syscalls SUSFS hooks survive being called (the kernel is built
// with CFI, a hook with a mismatching prototype would panic here instead of on the phone).

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/klog.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

// From Wild KSU's kernel/supercalls.h and SUSFS' include/linux/susfs_def.h
#define KSU_INSTALL_MAGIC1 0xDEADBEEF
#define KSU_INSTALL_MAGIC2 0xCAFEBABE
#define SUSFS_MAGIC 0xFAFAFAFA
#define CMD_SUSFS_SHOW_VERSION 0x555e1
#define KSU_IOCTL_GET_INFO _IOC(_IOC_READ, 'K', 2, 0)

struct ksu_get_info_cmd {
    unsigned int version;
    unsigned int flags;
    unsigned int features;
};

struct st_susfs_version {
    char susfs_version[16];
    int err;
};

static int failures = 0;

static void check(int ok, const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    printf("KERNEL-SMOKE: %s: ", ok ? "ok" : "FAILED");
    vprintf(fmt, args);
    printf("\n");
    va_end(args);
    if (!ok) failures++;
}

static void slurp(const char *path) {
    char buf[4096];
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    while (read(fd, buf, sizeof(buf)) > 0) {}
    close(fd);
}

// Every syscall family the SUSFS patch adds a hook to: path lookup, stat, statfs, readdir, exec, the mount
// tables, the maps of a process, fdinfo, uname and the kernel symbols
static void exercise_hooks(const char *self) {
    struct stat st;
    struct statfs sfs;
    struct utsname uts;
    struct dirent *entry;
    DIR *dir;

    stat("/", &st);
    lstat("/proc/self/exe", &st);
    statfs("/proc", &sfs);
    access("/data/adb/ksu", F_OK);
    uname(&uts);
    if ((dir = opendir("/proc/self/fd"))) {
        while ((entry = readdir(dir))) {}
        closedir(dir);
    }
    slurp("/proc/self/mounts");
    slurp("/proc/self/mountinfo");
    slurp("/proc/self/mountstats");
    slurp("/proc/self/maps");
    slurp("/proc/self/smaps");
    slurp("/proc/self/fdinfo/0");
    slurp("/proc/kallsyms");
    slurp("/proc/bootconfig");
    slurp("/proc/cmdline");

    pid_t pid = fork();
    if (pid == 0) {
        execl(self, self, "child", (char *) NULL);
        _exit(127);
    }
    int status = -1;
    waitpid(pid, &status, 0);
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "exec of a child as uid %d", getuid());
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "child")) return 0;

    mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    int console = open("/dev/console", O_RDWR);
    if (console >= 0) {
        dup2(console, 0);
        dup2(console, 1);
        dup2(console, 2);
    }
    setvbuf(stdout, NULL, _IONBF, 0);
    mkdir("/proc", 0755);
    mount("proc", "/proc", "proc", 0, NULL);

    struct utsname uts;
    uname(&uts);
    printf("KERNEL-SMOKE: booted %s %s\n", uts.release, uts.version);
    const char *expected_release = getenv("expected_release");
    if (expected_release)
        check(!strcmp(uts.release, expected_release), "kernel release is %s", expected_release);

    // KernelSU hands out its control fd through the reboot syscall
    int fd = -1;
    syscall(SYS_reboot, KSU_INSTALL_MAGIC1, KSU_INSTALL_MAGIC2, 0, &fd);
    check(fd >= 0, "KernelSU installed its control fd (%d)", fd);
    struct ksu_get_info_cmd info = {0};
    int ret = ioctl(fd, KSU_IOCTL_GET_INFO, &info);
    check(ret == 0, "KSU_IOCTL_GET_INFO");
    printf("KERNEL-SMOKE: KernelSU version %u\n", info.version);
    const char *expected_ksu = getenv("expected_ksu");
    if (expected_ksu)
        check(info.version == (unsigned) atoi(expected_ksu), "KernelSU version is %s", expected_ksu);

    struct st_susfs_version susfs = {.err = -1};
    syscall(SYS_reboot, KSU_INSTALL_MAGIC1, SUSFS_MAGIC, CMD_SUSFS_SHOW_VERSION, &susfs);
    susfs.susfs_version[sizeof(susfs.susfs_version) - 1] = 0;
    check(susfs.err == 0, "SUSFS answers");
    printf("KERNEL-SMOKE: SUSFS version %s\n", susfs.susfs_version);
    const char *expected_susfs = getenv("expected_susfs");
    if (expected_susfs)
        check(!strcmp(susfs.susfs_version, expected_susfs), "SUSFS version is %s", expected_susfs);

    exercise_hooks(argv[0]);
    // And again the way an app would call them: SUSFS treats uids of apps differently from root
    pid_t pid = fork();
    if (pid == 0) {
        if (setgid(10123) || setuid(10123)) _exit(126);
        failures = 0; // Only report what goes wrong in here
        exercise_hooks(argv[0]);
        _exit(failures ? 1 : 0);
    }
    int status = -1;
    waitpid(pid, &status, 0);
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "hooked syscalls as app uid");

    // Anything the kernel complained about while we did all of that
    static char log[1 << 20];
    int len = klogctl(3 /* SYSLOG_ACTION_READ_ALL */, log, sizeof(log) - 1);
    if (len > 0) {
        log[len] = 0;
        for (char *line = strtok(log, "\n"); line; line = strtok(NULL, "\n")) {
            if (strstr(line, "expected_")) continue; // Our own kernel command line
            if (strstr(line, "KernelSU") || strstr(line, "susfs"))
                printf("KERNEL-SMOKE: kernel log: %s\n", line);
            if (strstr(line, "CFI failure") || strstr(line, "BUG:") || strstr(line, "Oops") ||
                strstr(line, "Call trace"))
                check(0, "kernel log: %s", line);
        }
    }

    printf("KERNEL-SMOKE: %s\n", failures ? "FAIL" : "PASS");
    sync();
    reboot(RB_POWER_OFF);
    return 1;
}
