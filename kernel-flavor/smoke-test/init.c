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
#include <sys/resource.h>
#include <signal.h>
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

// Runs the ksu_susfs built from the same sources as the kernel, returns its exit code
static int ksu_susfs(char *const args[]) {
    pid_t pid = fork();
    if (pid == 0) {
        execv("/ksu_susfs", args);
        _exit(127);
    }
    int status = -1;
    waitpid(pid, &status, 0);
    if (WIFSIGNALED(status)) printf("KERNEL-SMOKE: ksu_susfs %s was killed by signal %d\n", args[1], WTERMSIG(status));
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static void read_line(FILE *file, char *line, size_t size) {
    line[0] = 0;
    if (file && fgets(line, size, file)) line[strcspn(line, "\n")] = 0;
}

// The other default from that moment on: an app cannot tell through getpriority whether another app is running
#define IOPRIO_WHO_USER 3

static void test_priority_uid_filter(void) {
    pid_t running = fork();
    if (running == 0) {
        if (setgid(10200) || setuid(10200)) _exit(126);
        pause();
        _exit(0);
    }
    usleep(200 * 1000);
    errno = 0;
    getpriority(PRIO_USER, 10200);
    check(errno == 0, "root sees that uid 10200 has a process (errno %d)", errno);

    errno = 0;
    check(syscall(SYS_ioprio_get, IOPRIO_WHO_USER, 10200) >= 0, "root sees the io priority of uid 10200 (errno %d)", errno);

    // The asking app reports which of the questions got a wrong answer, one bit each
    pid_t asking = fork();
    if (asking == 0) {
        int wrong = 0;
        if (setgid(10123) || setuid(10123)) _exit(126);
        errno = 0;
        getpriority(PRIO_USER, 10200);
        if (errno != ESRCH) wrong |= 1;
        errno = 0;
        getpriority(PRIO_USER, 10123);
        if (errno != 0) wrong |= 2;
        errno = 0;
        if (syscall(SYS_ioprio_get, IOPRIO_WHO_USER, 10200) != -1 || errno != ESRCH) wrong |= 4;
        // Its own uid, by number and as 0 ("mine"): a stock kernel answers both
        if (syscall(SYS_ioprio_get, IOPRIO_WHO_USER, 10123) < 0) wrong |= 8;
        if (syscall(SYS_ioprio_get, IOPRIO_WHO_USER, 0) < 0) wrong |= 16;
        _exit(wrong);
    }
    int status = -1;
    waitpid(asking, &status, 0);
    int wrong = WIFEXITED(status) ? WEXITSTATUS(status) : 127;
    check(wrong < 32, "the asking app could run (status %d)", status);
    check(!(wrong & 1), "an app does not see through getpriority that uid 10200 has a process");
    check(!(wrong & 2), "an app sees its own uid through getpriority");
    check(!(wrong & 4), "an app does not see through ioprio_get that uid 10200 has a process");
    check(!(wrong & 8), "an app sees its own uid through ioprio_get, asked by number");
    check(!(wrong & 16), "an app sees its own uid through ioprio_get, asked as 0");
    kill(running, SIGKILL);
    waitpid(running, NULL, 0);
}

// What the build made the default: from the moment the first zygote is executed, uname reports the kernel of
// the stock OS. The zygote remembers the kernel version for all apps, so it must already see it itself.
static void test_default_uname(const struct utsname *real) {
    char release[128], version[128], mode[16];
    FILE *file = fopen("/uname", "r");
    read_line(file, release, sizeof(release));
    read_line(file, version, sizeof(version));
    read_line(file, mode, sizeof(mode));
    if (file) fclose(file);

    pid_t pid = fork();
    if (pid == 0) {
        execl("/system/bin/app_process", "app_process", "-Xzygote", release, version, mode, NULL);
        _exit(127);
    }
    int status = -1;
    waitpid(pid, &status, 0);
    struct utsname uts;
    uname(&uts);
    test_priority_uid_filter();
    if (!strcmp(mode, "default")) {
        check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "the zygote itself sees the default uname");
        printf("KERNEL-SMOKE: default uname is %s %s\n", uts.release, uts.version);
        check(!strcmp(uts.release, release) && !strcmp(uts.version, version), "default uname is the one of the stock kernel");
    } else {
        check(!strcmp(uts.release, real->release) && !strcmp(uts.version, real->version), "no default uname, kernel reports itself");
    }
}

// The userspace tool understands this kernel: uname can be replaced and restored, mounts can be hidden
static void test_ksu_susfs(const struct utsname *real) {
    char release[128], version[128];
    FILE *file = fopen("/uname", "r");
    read_line(file, release, sizeof(release));
    read_line(file, version, sizeof(version));
    if (file) fclose(file);
    check(release[0] && version[0], "uname to set was passed in");

    check(ksu_susfs((char *[]){"ksu_susfs", "show", "version", NULL}) == 0, "ksu_susfs show version");
    check(ksu_susfs((char *[]){"ksu_susfs", "set_uname", release, version, NULL}) == 0, "ksu_susfs set_uname");
    struct utsname uts;
    uname(&uts);
    printf("KERNEL-SMOKE: uname now reports %s %s\n", uts.release, uts.version);
    check(!strcmp(uts.release, release) && !strcmp(uts.version, version), "uname reports what was set");
    check(ksu_susfs((char *[]){"ksu_susfs", "set_uname", "default", "default", NULL}) == 0,
          "ksu_susfs set_uname default");
    uname(&uts);
    check(!strcmp(uts.release, real->release) && !strcmp(uts.version, real->version), "uname is back to the kernel's own");
    check(ksu_susfs((char *[]){"ksu_susfs", "hide_sus_mnts_for_non_su_procs", "1", NULL}) == 0,
          "ksu_susfs hide_sus_mnts_for_non_su_procs");
    // Only that the kernel takes the command: there is no app whose uid it could resolve in here
    int ret = ksu_susfs((char *[]){"ksu_susfs", "set_priority_uid_filter", "com.example.app", NULL});
    printf("KERNEL-SMOKE: ksu_susfs set_priority_uid_filter returned %d\n", ret);
    check(ret != 127 && ret != -1, "ksu_susfs set_priority_uid_filter ran");
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "child")) return 0;
    if (argc > 4 && !strcmp(argv[1], "-Xzygote")) {
        // The stand-in for the zygote, see test_default_uname
        struct utsname uts;
        uname(&uts);
        if (strcmp(argv[4], "default")) return 0;
        return strcmp(uts.release, argv[2]) || strcmp(uts.version, argv[3]);
    }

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

    test_default_uname(&uts);
    test_ksu_susfs(&uts);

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
