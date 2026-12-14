/* Native worker for the isolated Steaming Apple persistent-disk pilot.
 * The controller passes an already locked fixture VM.lock and the blocking
 * read end of its control pipe. Write P or close the write end to power off.
 * The worker owns those two descriptors until exit, including during a
 * controller crash. A compatible Sharp session can also pass a fixed frame
 * descriptor, which the worker closes after registration.
 */
#include "libkrun.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

enum { display_port = 7119, input_port = 7120, audio_port = 7121 };

struct fixture {
    char bootstrap[PATH_MAX];
    char system[PATH_MAX];
    char home[PATH_MAX];
    char console[PATH_MAX];
    char display[PATH_MAX];
    char input[PATH_MAX];
    char audio[PATH_MAX];
    char network[PATH_MAX];
    uint8_t mac[6];
    int owner_control;
};

struct shutdown_control {
    int owner;
    int event;
};

static void fail(const char *reason) {
    fprintf(stderr, "Steaming Apple guest: %s\n", reason);
    exit(EXIT_FAILURE);
}

static int32_t check(const char *operation, int32_t result) {
    if (result >= 0) return result;
    fprintf(stderr, "Steaming Apple guest: %s: %s (%d)\n", operation, strerror(-result), result);
    exit(EXIT_FAILURE);
}

static void path_for(char output[PATH_MAX], const char *root, const char *name) {
    const int length = snprintf(output, PATH_MAX, "%s/%s", root, name);
    if (length < 0 || length >= PATH_MAX) fail("fixture path exceeds limit");
}

static void private_directory(const char *source, char output[PATH_MAX]) {
    struct stat info;
    if (realpath(source, output) == NULL || stat(output, &info) != 0 ||
        !S_ISDIR(info.st_mode) || info.st_uid != geteuid() || (info.st_mode & 0777) != 0700) {
        fail("fixture and run directories must be owner-only");
    }
}

static int descriptor(const char *value) {
    char *end = NULL;
    errno = 0;
    const long fd = strtol(value, &end, 10);
    if (end == value || *end != '\0' || errno != 0 || fd < 3 || fd > INT_MAX) {
        fail("invalid inherited descriptor");
    }
    return (int)fd;
}

static void verify_lock(const char *root, int fd) {
    struct stat supplied, expected;
    char path[PATH_MAX];
    path_for(path, root, "VM.lock");
    if (fstat(fd, &supplied) != 0 || lstat(path, &expected) != 0 ||
        !S_ISREG(supplied.st_mode) || supplied.st_uid != geteuid() ||
        (supplied.st_mode & 0777) != 0600 || supplied.st_nlink != 1 ||
        supplied.st_dev != expected.st_dev || supplied.st_ino != expected.st_ino ||
        flock(fd, LOCK_EX | LOCK_NB) != 0) {
        fail("fixture VM.lock is missing, unowned, or held by a different session");
    }
}

static void verify_control(int fd) {
    struct stat info;
    const int flags = fcntl(fd, F_GETFL);
    if (fstat(fd, &info) != 0 || !S_ISFIFO(info.st_mode) || flags < 0 ||
        (flags & (O_ACCMODE | O_NONBLOCK)) != O_RDONLY) {
        fail("control descriptor must be the blocking read end of a pipe");
    }
}

static void verify_shared_frame(int fd, int lock, int control) {
    if (fd == lock || fd == control) fail("shared frame cannot use a session control descriptor");

    struct stat info;
    const int flags = fcntl(fd, F_GETFL);
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
        (info.st_mode & 07777) != 0600 || info.st_nlink != 0 || info.st_size != (12 << 20) ||
        flags < 0 || (flags & (O_ACCMODE | O_APPEND)) != O_RDWR ||
        fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) {
        fail("shared frame must be a private anonymous writable 12 MiB file");
    }
}

static bool attach_shared_frame(uint32_t vm, int fd) {
    if (fd < 0) return false;

    typedef int32_t (*add_fixed_dax)(uint32_t, const char *, int, uint64_t);
    void *library = dlopen("@rpath/libkrun.1.dylib", RTLD_LAZY | RTLD_NOLOAD | RTLD_FIRST);
    bool enabled = false;
    if (library != NULL) {
        const add_fixed_dax add = (add_fixed_dax)dlsym(library, "krun_add_virtiofs_fixed_dax");
        if (add != NULL) enabled = add(vm, "steaming_probe", fd, UINT64_C(64) << 20) == 0;
        dlclose(library);
    }
    // The fixed-DAX API duplicates the descriptor on success.
    close(fd);
    fputs(enabled ? "STEAMINGAPPLE_WORKER_SHARED_FRAME=enabled\n" :
                    "STEAMINGAPPLE_WORKER_SHARED_FRAME=raw_fallback\n", stderr);
    return enabled;
}

static void verify_home(const char *path, mode_t expected_mode) {
    struct stat info;
    uint8_t superblock[1024];
    const char synthetic_label[16] = "STASYNTHHOME";
    const int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 || fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) ||
        info.st_uid != geteuid() || (info.st_mode & 0777) != expected_mode ||
        info.st_nlink != 1 || info.st_size < 1048576 || info.st_size % 512 != 0 ||
        pread(fd, superblock, sizeof(superblock), 1024) != (ssize_t)sizeof(superblock) ||
        superblock[0x38] != 0x53 || superblock[0x39] != 0xef ||
        memcmp(superblock + 0x78, synthetic_label, sizeof(synthetic_label)) != 0) {
        fail("Home.raw must be a private synthetic ext4 image labelled STASYNTHHOME");
    }
    close(fd);
}

static void verify_socket(char output[PATH_MAX], const char *root, const char *name) {
    struct stat info;
    path_for(output, root, name);
    if (strlen(output) >= sizeof(((struct sockaddr_un *)0)->sun_path) ||
        lstat(output, &info) != 0 || !S_ISSOCK(info.st_mode) || info.st_uid != geteuid()) {
        fail("private run socket is missing or its path exceeds the Unix socket limit");
    }
}

static void parse_mac(const char *value, uint8_t mac[6]) {
    if (strlen(value) != 17 || strspn(value, "0123456789abcdefABCDEF:") != 17) {
        fail("invalid MAC address");
    }
    for (size_t i = 0; i < 6; ++i) {
        const char *part = value + i * 3;
        if (part[0] == ':' || part[1] == ':' || (i < 5 && part[2] != ':')) fail("invalid MAC address");
        const char byte[] = {part[0], part[1], '\0'};
        mac[i] = (uint8_t)strtoul(byte, NULL, 16);
    }
    if ((mac[0] & 3) != 2) fail("MAC address must be locally administered and unicast");
}

static void verify_fixture(struct fixture *fixture, char *args[], bool bounded_home) {
    struct stat info;
    char root[PATH_MAX], run[PATH_MAX], bootstrap_script[PATH_MAX];
    private_directory(args[0], root);
    private_directory(args[1], run);
    verify_lock(root, descriptor(args[2]));
    fixture->owner_control = descriptor(args[3]);
    verify_control(fixture->owner_control);
    parse_mac(args[4], fixture->mac);

    path_for(fixture->bootstrap, root, "Guest");
    path_for(bootstrap_script, fixture->bootstrap, "boot-persistent-pilot.sh");
    if (lstat(fixture->bootstrap, &info) != 0 || !S_ISDIR(info.st_mode) ||
        info.st_uid != geteuid() || (info.st_mode & 022) != 0 ||
        lstat(bootstrap_script, &info) != 0 || !S_ISREG(info.st_mode) ||
        info.st_uid != geteuid() || (info.st_mode & 022) != 0) {
        fail("persistent pilot bootstrap is missing");
    }
    path_for(fixture->system, root, "SteamRoot.raw");
    if (lstat(fixture->system, &info) != 0 || !S_ISREG(info.st_mode) ||
        (info.st_mode & 0222) != 0 || info.st_size != (INT64_C(12) << 30)) {
        fail("read-only 12 GiB SteamOS system replica is required");
    }
    path_for(fixture->home, root, "Home.raw");
    verify_home(fixture->home, bounded_home ? 0444 : 0600);
    verify_socket(fixture->display, run, "stream.sock");
    verify_socket(fixture->input, run, "input.sock");
    path_for(fixture->audio, run, "audio.sock");
    if (lstat(fixture->audio, &info) == 0) {
        verify_socket(fixture->audio, run, "audio.sock");
    } else if (errno == ENOENT) {
        fixture->audio[0] = '\0';
    } else {
        fail("private audio socket is inaccessible");
    }
    verify_socket(fixture->network, run, "vfkit.sock");
    path_for(fixture->console, run, "console.log");
}

static void *watch_owner(void *argument) {
    const struct shutdown_control *control = argument;
    for (;;) {
        char command;
        const ssize_t count = read(control->owner, &command, 1);
        if (count < 0 && errno == EINTR) continue;
        if (count == 1 && command != 'P') continue;
        const uint64_t one = 1;
        ssize_t sent;
        do {
            sent = write(control->event, &one, sizeof(one));
        } while (sent < 0 && errno == EINTR);
        if (sent != (ssize_t)sizeof(one)) fputs("Steaming Apple guest: shutdown request failed\n", stderr);
        return NULL;
    }
}

static void verify_owner_control(int send_command) {
    int owner[2], event[2];
    if (pipe(owner) != 0 || pipe(event) != 0) fail("could not create control check pipes");
    struct shutdown_control control = {owner[0], event[1]};
    pthread_t watcher;
    if (pthread_create(&watcher, NULL, watch_owner, &control) != 0) fail("could not start control check");
    if (send_command && write(owner[1], "XP", 2) != 2) fail("could not write control check");
    if (!send_command) close(owner[1]);
    if (pthread_join(watcher, NULL) != 0) fail("could not join control check");
    close(event[1]);
    uint64_t request = 0;
    if (read(event[0], &request, sizeof(request)) != (ssize_t)sizeof(request) ||
        request != 1 || read(event[0], &request, 1) != 0) fail("incorrect shutdown request");
    if (send_command) close(owner[1]);
    close(owner[0]);
    close(event[0]);
}

static const char *display_environment(const char *mode) {
    if (strcmp(mode, "standard") == 0) return "STEAMINGAPPLE_DISPLAY_MODE=standard";
    if (strcmp(mode, "sharp") == 0) return "STEAMINGAPPLE_DISPLAY_MODE=sharp";
    if (strcmp(mode, "qhd") == 0) return "STEAMINGAPPLE_DISPLAY_MODE=qhd";
    if (strcmp(mode, "uhd") == 0) return "STEAMINGAPPLE_DISPLAY_MODE=uhd";
    fail("unknown display mode");
    return NULL;
}

static bool host_has_memory_gib(uint64_t minimum_gib) {
    uint64_t host_memory = 0;
    size_t size = sizeof(host_memory);
    return sysctlbyname("hw.memsize", &host_memory, &size, NULL, 0) == 0 &&
        size == sizeof(host_memory) && host_memory >= minimum_gib * 1024 * 1024 * 1024;
}

static uint8_t guest_cpu_count(bool fixed_memory) {
    if (!fixed_memory) return 3;

    uint32_t physical_cores = 0;
    size_t size = sizeof(physical_cores);
    if (sysctlbyname("hw.physicalcpu", &physical_cores, &size, NULL, 0) != 0 ||
            size != sizeof(physical_cores)) {
        return 3;
    }
    return physical_cores >= 10 ? 5 : 3;
}

static int run_worker(struct fixture *fixture, bool bounded_home, const char *display_mode,
                      bool compact_heartbeat, bool damage_rectangles, bool gaming_view,
                      uint32_t requested_memory_mib, int shared_frame_fd) {
    const struct rlimit core_limit = {0, 0};
    if (setrlimit(RLIMIT_CORE, &core_limit) != 0) fail("could not disable worker core dumps");
    const int console = open(fixture->console, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (console < 0) fail("could not reserve a private console log");
    close(console);

    check("initialize libkrun logging", krun_init_log(STDERR_FILENO, KRUN_LOG_LEVEL_INFO,
        KRUN_LOG_STYLE_NEVER, KRUN_LOG_OPTION_NO_ENV));
    const uint32_t vm = (uint32_t)check("create libkrun context", krun_create_ctx());
    uint32_t memory_mib = requested_memory_mib;
    if (memory_mib == 0) {
        const bool uhd = strcmp(display_mode, "STEAMINGAPPLE_DISPLAY_MODE=uhd") == 0;
        memory_mib = !bounded_home && uhd && host_has_memory_gib(16) ? 4096 : 3072;
    }
    const uint8_t vcpus = guest_cpu_count(requested_memory_mib != 0);
    check("configure guest CPUs and memory", krun_set_vm_config(vm, vcpus, memory_mib));
    // Remap reported free RAM so macOS can reclaim pages written by the guest.
    check("enable guest free page reclamation", krun_set_balloon_free_page_reporting_mode(
        vm, KRUN_FREE_PAGE_REPORTING_MODE_REPLACE));
    fputs("STEAMINGAPPLE_WORKER_FREE_PAGES=replace\n", stderr);
    fprintf(stderr, "STEAMINGAPPLE_WORKER_VCPUS=%u\n", (unsigned int)vcpus);
    fprintf(stderr, "STEAMINGAPPLE_WORKER_MEMORY_MIB=%u\n", memory_mib);
    check("disable implicit socket networking", krun_disable_implicit_vsock(vm));
    check("enable private vsock without TSI", krun_add_vsock(vm, 0));
    check("map Plasma input", krun_add_vsock_port(vm, input_port, fixture->input));
    check("map Plasma display", krun_add_vsock_port(vm, display_port, fixture->display));
    if (fixture->audio[0] != '\0') {
        check("map guest audio", krun_add_vsock_port(vm, audio_port, fixture->audio));
    }
    check("enable Venus", krun_set_gpu_options(vm,
        VIRGLRENDERER_VENUS | VIRGLRENDERER_NO_VIRGL | VIRGLRENDERER_USE_EXTERNAL_BLOB |
        VIRGLRENDERER_THREAD_SYNC | VIRGLRENDERER_USE_ASYNC_FENCE_CB));
    check("connect private vfkit NAT", krun_add_net_unixgram(vm, fixture->network, -1,
        fixture->mac, COMPAT_NET_FEATURES, NET_FLAG_VFKIT));
    check("set pilot bootstrap root", krun_set_root(vm, fixture->bootstrap));
    const bool shared_frame = attach_shared_frame(vm, shared_frame_fd);
    check("attach read-only SteamOS system", krun_add_disk(vm, "steamos-inspect", fixture->system, true));
    check(bounded_home ? "attach read-only synthetic Home" : "attach writable synthetic Home",
        krun_add_disk3(vm, "steamos-pilot-home", fixture->home,
            KRUN_DISK_FORMAT_RAW, bounded_home, false, KRUN_SYNC_RELAXED));
    check("configure private console", krun_set_console_output(vm, fixture->console));
    const char *const arguments[] = {"/boot-persistent-pilot.sh", NULL};
    const char *const environment[] = {"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "KRUN_INIT_PID1=1",
        bounded_home ? "STEAM_SESSION_HOME_MODE=bounded-warm-home" : "STEAM_SESSION_HOME_MODE=persistent-pilot",
        "STEAM_SESSION_NETWORK=vfkit", display_mode,
        gaming_view ? "STEAMINGAPPLE_START_VIEW=gaming" : "STEAMINGAPPLE_START_VIEW=desktop",
        compact_heartbeat ? "STEAMINGAPPLE_COMPACT_DISPLAY_HEARTBEAT=1" : "STEAMINGAPPLE_COMPACT_DISPLAY_HEARTBEAT=0",
        damage_rectangles ? "STEAMINGAPPLE_DISPLAY_DAMAGE_RECTANGLES=1" : NULL,
        shared_frame ? "STEAMINGAPPLE_SHARED_FRAME=1" : NULL,
        NULL};
    check("set guest bootstrap command", krun_set_exec(vm, "/bin/sh", arguments, environment));

    struct shutdown_control control = {fixture->owner_control,
        check("enable guest shutdown device", krun_get_shutdown_eventfd(vm))};
    pthread_t watcher;
    if (pthread_create(&watcher, NULL, watch_owner, &control) != 0) fail("could not monitor the controller pipe");
    fputs("STEAMINGAPPLE_WORKER_CONTROL=ready\n", stderr);
    // libkrun owns the process until guest shutdown. It returns only on startup failure.
    check("enter libkrun guest", krun_start_enter(vm));
    return EXIT_FAILURE;
}

int main(int argc, char **argv) {
    const int runtime_check = argc == 2 && strcmp(argv[1], "--check-runtime") == 0;
    const int fixture_check = argc == 7 && strcmp(argv[1], "--check-fixture") == 0;
    const char shared_frame_option[] = "--shared-frame-fd=";
    const bool wants_shared_frame = argc >= 8 &&
        strncmp(argv[argc - 1], shared_frame_option, sizeof(shared_frame_option) - 1) == 0;
    const int memory_argc = argc - (wants_shared_frame ? 1 : 0);
    uint32_t requested_memory_mib = 0;
    if (memory_argc >= 8) {
        const char *last_option = argv[memory_argc - 1];
        if (strcmp(last_option, "--memory-6gb") == 0) requested_memory_mib = 6144;
        if (strcmp(last_option, "--memory-8gb") == 0) requested_memory_mib = 8192;
    }
    const int view_argc = memory_argc - (requested_memory_mib != 0 ? 1 : 0);
    const bool gaming_view = view_argc >= 8 && strcmp(argv[view_argc - 1], "--gaming-view") == 0;
    const int run_argc = view_argc - (gaming_view ? 1 : 0);
    const bool compact_heartbeat = (run_argc == 9 || run_argc == 10) && strcmp(argv[8], "--compact-heartbeat") == 0;
    const bool damage_rectangles = run_argc == 10 && compact_heartbeat && strcmp(argv[9], "--damage-rectangles") == 0;
    const bool run_arguments = run_argc == 7 || run_argc == 8 || (run_argc == 9 && compact_heartbeat) || damage_rectangles;
    const bool run = run_arguments && strcmp(argv[1], "--run") == 0;
    const bool bounded_home = run_arguments && strcmp(argv[1], "--run-bounded-home") == 0;
    if (!runtime_check && !fixture_check && !run && !bounded_home) {
        fprintf(stderr, "Usage: %s --check-runtime | --check-fixture FIXTURE RUN_DIR LOCK_FD CONTROL_FD MAC | "
                        "{--run|--run-bounded-home} FIXTURE RUN_DIR LOCK_FD CONTROL_FD MAC "
                        "[DISPLAY_MODE [--compact-heartbeat [--damage-rectangles]]] [--gaming-view] "
                        "[--memory-6gb|--memory-8gb] [--shared-frame-fd=FD]\n", argv[0]);
        return 2;
    }
    if (requested_memory_mib != 0 && bounded_home) fail("fixed guest memory is unavailable with bounded Home");
    if (requested_memory_mib != 0 && !host_has_memory_gib(requested_memory_mib / 512)) {
        fail("fixed guest memory requires twice that amount of host memory");
    }
    if (fixture_check) {
        struct fixture fixture;
        verify_fixture(&fixture, argv + 2, false);
        puts("STEAMINGAPPLE_WORKER_FIXTURE=valid");
        return EXIT_SUCCESS;
    }
    // libkrun also opens the firmware by basename. Preload the bundled image
    // using the executable's rpath so no DYLD override or CWD is required.
    if (dlopen("@rpath/libkrunfw.5.dylib", RTLD_NOW | RTLD_GLOBAL) == NULL) {
        fail("could not load the bundled libkrun firmware");
    }
    if (runtime_check) {
        const uint32_t vm = (uint32_t)check("create libkrun context", krun_create_ctx());
        const int event = check("enable guest shutdown device", krun_get_shutdown_eventfd(vm));
        const uint64_t one = 1;
        if (write(event, &one, sizeof(one)) != (ssize_t)sizeof(one)) fail("could not signal libkrun shutdown");
        close(event);
        check("free libkrun context", krun_free_ctx(vm));
        verify_owner_control(1);
        verify_owner_control(0);
        puts("STEAMINGAPPLE_WORKER_RUNTIME=valid");
        return EXIT_SUCCESS;
    }
    const char *display_mode = display_environment(run_argc >= 8 ? argv[7] : "standard");
    int shared_frame_fd = -1;
    if (wants_shared_frame) {
        if (!run || !damage_rectangles || strcmp(display_mode, "STEAMINGAPPLE_DISPLAY_MODE=sharp") != 0) {
            fail("shared frame requires Sharp display with compact damage frames and persistent Home");
        }
        shared_frame_fd = descriptor(argv[argc - 1] + sizeof(shared_frame_option) - 1);
        verify_shared_frame(shared_frame_fd, descriptor(argv[4]), descriptor(argv[5]));
    }
    struct fixture fixture;
    verify_fixture(&fixture, argv + 2, bounded_home);
    return run_worker(&fixture, bounded_home, display_mode, compact_heartbeat, damage_rectangles,
                      gaming_view, requested_memory_mib, shared_frame_fd);
}
