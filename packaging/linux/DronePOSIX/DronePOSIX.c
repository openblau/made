#ifdef __linux__
#define _GNU_SOURCE
#else
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#include "DronePOSIX.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <sys/epoll.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#endif

static int close_with_errno(int fd, int error) {
    if (fd >= 0) close(fd);
    errno = error;
    return -1;
}

static int64_t monotonic_milliseconds(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) < 0) return -1;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

void drone_explicit_bzero(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
#ifdef __linux__
    explicit_bzero(ptr, len);
#elif defined(__APPLE__)
    (void)memset_s(ptr, len, 0, len);
#else
    volatile unsigned char *p = (volatile unsigned char *)ptr;
    while (len--) *p++ = 0;
#endif
}

long drone_page_size(void) {
    long page = sysconf(_SC_PAGESIZE);
    return page >= 4096 ? page : 4096;
}

static void reset_child_signals(void) {
    sigset_t empty;
    sigemptyset(&empty);
    sigprocmask(SIG_SETMASK, &empty, NULL);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = SIG_DFL;
    sigemptyset(&sa.sa_mask);
    int signals[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE, SIGUSR1, SIGUSR2, SIGALRM, SIGCHLD};
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        sigaction(signals[i], &sa, NULL);
    }
}

#ifdef __linux__
struct drone_linux_dirent64 {
    uint64_t d_ino;
    int64_t d_off;
    unsigned short d_reclen;
    unsigned char d_type;
    char d_name[];
};
#endif

/* Async-signal-safe close of all FDs >= min_fd (keeping optional keep_fd open). */
static void close_inherited_fds_from(int min_fd, int keep_fd) {
#ifdef __linux__
#ifdef SYS_close_range
    if (keep_fd < min_fd) {
        if (syscall(SYS_close_range, (unsigned int)min_fd, ~0u, 0) == 0) return;
        if (errno != ENOSYS && errno != EPERM) _exit(126);
    } else {
        if (keep_fd > min_fd) {
            if (syscall(SYS_close_range, (unsigned int)min_fd, (unsigned int)(keep_fd - 1), 0) == 0 &&
                syscall(SYS_close_range, (unsigned int)(keep_fd + 1), ~0u, 0) == 0) {
                return;
            }
            if (errno != ENOSYS && errno != EPERM) _exit(126);
        } else {
            if (syscall(SYS_close_range, (unsigned int)(keep_fd + 1), ~0u, 0) == 0) return;
            if (errno != ENOSYS && errno != EPERM) _exit(126);
        }
    }
#endif
    int dir_fd = open("/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir_fd >= 0) {
        char buf[4096];
        for (;;) {
            long nread = syscall(SYS_getdents64, dir_fd, buf, sizeof(buf));
            if (nread <= 0) break;
            long pos = 0;
            while (pos < nread) {
                struct drone_linux_dirent64 *entry = (struct drone_linux_dirent64 *)(buf + pos);
                if (entry->d_reclen == 0) break;
                const char *name = entry->d_name;
                if (name[0] >= '0' && name[0] <= '9') {
                    long parsed = 0;
                    bool ok = true;
                    for (const char *p = name; *p; p++) {
                        if (*p < '0' || *p > '9') { ok = false; break; }
                        parsed = parsed * 10 + (*p - '0');
                        if (parsed > INT_MAX) { ok = false; break; }
                    }
                    if (ok) {
                        int fd = (int)parsed;
                        if (fd >= min_fd && fd != dir_fd && fd != keep_fd) close(fd);
                    }
                }
                pos += entry->d_reclen;
            }
        }
        close(dir_fd);
        return;
    }
#endif
    long max_fd = sysconf(_SC_OPEN_MAX);
    if (max_fd < 0 || max_fd > 65536) max_fd = 65536;
    for (long fd = min_fd; fd < max_fd; fd++) {
        if ((int)fd != keep_fd) close((int)fd);
    }
}

static int set_fd_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static int set_fd_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static socklen_t socket_address(const char *path, struct sockaddr_un *addr) {
    if (!path) { errno = EINVAL; return 0; }
    size_t n = strlen(path);
    if (!n || n >= sizeof(addr->sun_path) || n >= 104) { errno = ENAMETOOLONG; return 0; }
    memset(addr, 0, sizeof(*addr));
    addr->sun_family = AF_UNIX;
    memcpy(addr->sun_path, path, n + 1);
#ifdef __APPLE__
    addr->sun_len = (uint8_t)(offsetof(struct sockaddr_un, sun_path) + n + 1);
    return (socklen_t)addr->sun_len;
#else
    return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + n + 1);
#endif
}

/* ============================================================================
 * Linux /proc/<pid>/stat, pidfd_open, epoll, and orphan reaping
 * ============================================================================ */

#ifdef __linux__

int drone_read_process_identity(pid_t pid, struct drone_process_identity *identity) {
    if (pid <= 0 || !identity) { errno = EINVAL; return -1; }
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d", pid);
    int directory = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (directory < 0) return -1;
    struct stat info;
    if (fstat(directory, &info) < 0) return close_with_errno(directory, errno);
    if (info.st_uid != getuid()) return close_with_errno(directory, EPERM);
    int descriptor = openat(directory, "stat", O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (descriptor < 0) return close_with_errno(directory, errno);
    close(directory);
    char buffer[8192];
    ssize_t count;
    do { count = read(descriptor, buffer, sizeof(buffer) - 1); } while (count < 0 && errno == EINTR);
    if (count <= 0 || (size_t)count >= sizeof(buffer) - 1) return close_with_errno(descriptor, count < 0 ? errno : EPROTO);
    close(descriptor);
    buffer[count] = 0;

    // comm can contain spaces, newlines and closing parentheses. The final
    // closing parenthesis precedes field 3, the one-byte process state.
    char *last = strrchr(buffer, ')');
    if (!last || last[1] != ' ' || !last[2] || last[3] != ' ') { errno = EPROTO; return -1; }
    char *field = last + 4;
    struct drone_process_identity captured = {.pid = pid, .uid = info.st_uid, .state = last[2]};
    for (unsigned index = 4; index <= 22; index++) {
        char *end = strchr(field, ' ');
        if (!end || end == field) { errno = EPROTO; return -1; }
        if (index == 4 || index == 5 || index == 6 || index == 22) {
            char *parsed;
            errno = 0;
            unsigned long long value = strtoull(field, &parsed, 10);
            if (*field < '0' || *field > '9' || parsed != end || errno ||
                (index != 22 && value > INT_MAX)) { errno = EPROTO; return -1; }
            if (index == 4) captured.parent = (pid_t)value;
            else if (index == 5) captured.group = (pid_t)value;
            else if (index == 6) captured.session = (pid_t)value;
            else captured.start_ticks = value;
        }
        field = end + 1;
    }
    *identity = captured;
    return 0;
}

int drone_open_process(const struct drone_process_identity *expected) {
    if (!expected || expected->uid != getuid()) { errno = EPERM; return -1; }
    int fd = (int)syscall(SYS_pidfd_open, expected->pid, 0);
    if (fd < 0) return -1;
    if (set_fd_cloexec(fd) != 0) return close_with_errno(fd, errno);
    struct drone_process_identity current;
    if (drone_read_process_identity(expected->pid, &current) != 0) return close_with_errno(fd, errno);
    if (current.uid != expected->uid || current.start_ticks != expected->start_ticks) return close_with_errno(fd, ESRCH);
    return fd;
}

int drone_process_exited(int pidfd, int timeout_ms) {
    if (pidfd < 0 || timeout_ms < 0) { errno = EINVAL; return -1; }
    int events = epoll_create1(EPOLL_CLOEXEC);
    if (events < 0) return -1;
    struct epoll_event event = {.events = EPOLLIN, .data.fd = pidfd};
    if (epoll_ctl(events, EPOLL_CTL_ADD, pidfd, &event) != 0) return close_with_errno(events, errno);
    int64_t now = monotonic_milliseconds();
    if (now < 0) return close_with_errno(events, errno);
    int64_t deadline = now + timeout_ms;
    int ready;
    do {
        int remaining = now < deadline ? (int)((deadline - now) > INT_MAX ? INT_MAX : (deadline - now)) : 0;
        ready = epoll_wait(events, &event, 1, remaining);
        if (ready >= 0 || errno != EINTR) break;
        now = monotonic_milliseconds();
        if (now < 0) return close_with_errno(events, errno);
    } while (now < deadline);
    if (ready < 0 && errno == EINTR) ready = 0;
    if (ready < 0) return close_with_errno(events, errno);
    close(events);
    return ready;
}

int drone_signal_process(int pidfd, int signo) {
    return (int)syscall(SYS_pidfd_send_signal, pidfd, signo, NULL, 0);
}

ssize_t drone_list_group_members(pid_t pgid, pid_t *out_pids, size_t max_pids) {
    if (pgid <= 1 || (!out_pids && max_pids > 0)) { errno = EINVAL; return -1; }
    DIR *proc = opendir("/proc");
    if (!proc) return -1;
    uid_t self_uid = getuid();
    size_t count = 0;
    struct dirent *entry;
    while ((entry = readdir(proc)) != NULL) {
        const char *name = entry->d_name;
        if (name[0] < '1' || name[0] > '9') continue;
        char *end = NULL;
        errno = 0;
        long val = strtol(name, &end, 10);
        if (errno != 0 || !end || *end != '\0' || val <= 1 || val > INT_MAX) continue;
        struct drone_process_identity id;
        if (drone_read_process_identity((pid_t)val, &id) != 0) continue;
        if (id.uid == self_uid && id.group == pgid && id.state != 'Z') {
            if (count < max_pids) out_pids[count] = id.pid;
            count++;
        }
    }
    closedir(proc);
    return (ssize_t)(count < max_pids ? count : max_pids);
}

int drone_kill_orphaned_group(const struct drone_process_identity *expected, int timeout_ms) {
    if (!expected || expected->group <= 1 || expected->group == getpid() || expected->group == getpgrp()) {
        errno = EINVAL;
        return -1;
    }
    uid_t self_uid = getuid();
    if (expected->uid != self_uid) { errno = EPERM; return -1; }

    /* Verify leader or surviving members match expected birth start_ticks + UID (#441). */
    struct drone_process_identity leader;
    if (drone_read_process_identity(expected->group, &leader) == 0) {
        if (leader.uid != self_uid || leader.start_ticks != expected->start_ticks) {
            return 0; /* Leader PID was reused; original group is gone. */
        }
    } else if (errno == EPERM) {
        return -1;
    } else {
        pid_t members[256];
        ssize_t n = drone_list_group_members(expected->group, members, 256);
        if (n < 0) return -1;
        if (n == 0) return 0;
        for (ssize_t i = 0; i < n; i++) {
            struct drone_process_identity m;
            if (drone_read_process_identity(members[i], &m) != 0) {
                if (kill(members[i], 0) == 0 || errno == EPERM) return -1;
                continue;
            }
            if (m.uid != self_uid || m.start_ticks < expected->start_ticks) return -1;
        }
    }

    if (kill(-expected->group, SIGKILL) != 0 && errno != ESRCH) return -1;

    int64_t deadline = monotonic_milliseconds() + (timeout_ms > 0 ? timeout_ms : 1000);
    for (;;) {
        pid_t members[256];
        ssize_t n = drone_list_group_members(expected->group, members, 256);
        if (n < 0) return -1;
        if (n == 0) return 0;
        if (monotonic_milliseconds() >= deadline) { errno = ETIMEDOUT; return -1; }
        bool safe = true;
        for (ssize_t i = 0; i < n; i++) {
            struct drone_process_identity m;
            if (drone_read_process_identity(members[i], &m) != 0 ||
                m.uid != self_uid || m.start_ticks < expected->start_ticks) {
                safe = false;
                break;
            }
        }
        if (!safe) return -1;
        (void)kill(-expected->group, SIGKILL);
        struct timespec pause = {.tv_sec = 0, .tv_nsec = 10 * 1000 * 1000};
        nanosleep(&pause, NULL);
    }
}

uint32_t drone_epoll_readable_events(void) {
    return (uint32_t)(EPOLLIN | EPOLLHUP | EPOLLERR);
}

int drone_epoll_create(void) {
    return epoll_create1(EPOLL_CLOEXEC);
}

int drone_epoll_add(int epfd, int fd, uint32_t events) {
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = events;
    ev.data.fd = fd;
    return epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &ev);
}

int drone_epoll_del(int epfd, int fd) {
    return epoll_ctl(epfd, EPOLL_CTL_DEL, fd, NULL);
}

int drone_epoll_wait(int epfd, struct drone_epoll_ready *out_events, int max_events, int timeout_ms) {
    if (max_events <= 0 || !out_events) { errno = EINVAL; return -1; }
    int capped = max_events > 64 ? 64 : max_events;
    struct epoll_event raw[64];
    int n;
    do {
        n = epoll_wait(epfd, raw, capped, timeout_ms);
    } while (n < 0 && errno == EINTR);
    if (n <= 0) return n;
    for (int i = 0; i < n; i++) {
        out_events[i].fd = raw[i].data.fd;
        out_events[i].events = raw[i].events;
    }
    return n;
}

#else

int drone_read_process_identity(pid_t pid, struct drone_process_identity *identity) {
    (void)pid; (void)identity;
    errno = ENOSYS;
    return -1;
}

int drone_open_process(const struct drone_process_identity *expected) {
    (void)expected;
    errno = ENOSYS;
    return -1;
}

int drone_process_exited(int pidfd, int timeout_ms) {
    (void)pidfd; (void)timeout_ms;
    errno = ENOSYS;
    return -1;
}

int drone_signal_process(int pidfd, int signo) {
    (void)pidfd; (void)signo;
    errno = ENOSYS;
    return -1;
}

ssize_t drone_list_group_members(pid_t pgid, pid_t *out_pids, size_t max_pids) {
    (void)pgid; (void)out_pids; (void)max_pids;
    errno = ENOSYS;
    return -1;
}

int drone_kill_orphaned_group(const struct drone_process_identity *expected, int timeout_ms) {
    (void)expected; (void)timeout_ms;
    errno = ENOSYS;
    return -1;
}

uint32_t drone_epoll_readable_events(void) { return 0; }
int drone_epoll_create(void) { errno = ENOSYS; return -1; }
int drone_epoll_add(int epfd, int fd, uint32_t events) { (void)epfd; (void)fd; (void)events; errno = ENOSYS; return -1; }
int drone_epoll_del(int epfd, int fd) { (void)epfd; (void)fd; errno = ENOSYS; return -1; }
int drone_epoll_wait(int epfd, struct drone_epoll_ready *out_events, int max_events, int timeout_ms) {
    (void)epfd; (void)out_events; (void)max_events; (void)timeout_ms; errno = ENOSYS; return -1;
}

#endif

/* ============================================================================
 * Local Unix control socket & systemd socket activation / sd_notify
 * ============================================================================ */

int drone_verify_socket_peer(int fd) {
#ifdef __linux__
    struct ucred peer;
    socklen_t size = sizeof(peer);
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &size) != 0) return -1;
    if (size != sizeof(peer) || peer.uid != getuid()) { errno = EPERM; return -1; }
    return 0;
#else
    uid_t uid = 0;
    gid_t gid = 0;
    if (getpeereid(fd, &uid, &gid) != 0) return -1;
    if (uid != getuid()) { errno = EPERM; return -1; }
    return 0;
#endif
}

ssize_t drone_socket_send(int fd, const void *data, size_t size) {
#ifdef __linux__
    return send(fd, data, size, MSG_NOSIGNAL | MSG_DONTWAIT);
#else
    return send(fd, data, size, MSG_DONTWAIT);
#endif
}

int drone_connect_control(const char *path) {
    struct sockaddr_un addr;
    socklen_t length = socket_address(path, &addr);
    if (!length) return -1;
#ifdef __linux__
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
#else
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
#endif
    if (fd < 0) return -1;
#ifndef __linux__
    if (set_fd_cloexec(fd) != 0) return close_with_errno(fd, errno);
    int no_sigpipe = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe));
#endif
    if (connect(fd, (struct sockaddr *)&addr, length) != 0 || drone_verify_socket_peer(fd) != 0) {
        return close_with_errno(fd, errno);
    }
    return fd;
}

int drone_listen_control(const char *path) {
    struct sockaddr_un addr;
    socklen_t length = socket_address(path, &addr);
    if (!length) return -1;
#ifdef __linux__
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
#else
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
#endif
    if (fd < 0) return -1;
#ifndef __linux__
    if (set_fd_cloexec(fd) != 0) return close_with_errno(fd, errno);
#endif
    if (bind(fd, (struct sockaddr *)&addr, length) != 0) return close_with_errno(fd, errno);
    if (chmod(path, 0600) != 0 || listen(fd, 32) != 0) {
        int error = errno;
        unlink(path);
        return close_with_errno(fd, error);
    }
    return fd;
}

int drone_activated_control(const char *path, int fd) {
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    socklen_t n = sizeof(address);
    int accepting = 0;
    socklen_t size = sizeof(accepting);
    if (getsockname(fd, (struct sockaddr *)&address, &n) != 0 ||
        getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &accepting, &size) != 0) return -1;
    if (n > sizeof(address) || address.sun_family != AF_UNIX || !accepting ||
        strnlen(address.sun_path, sizeof(address.sun_path)) == sizeof(address.sun_path) ||
        strcmp(address.sun_path, path) != 0) { errno = EINVAL; return -1; }
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) return -1;
    return fd;
}

int drone_accept_control(int fd) {
#ifdef __linux__
    int peer = accept4(fd, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
#else
    int peer = accept(fd, NULL, NULL);
#endif
    if (peer < 0) return -1;
#ifndef __linux__
    if (set_fd_cloexec(peer) != 0 || set_fd_nonblock(peer) != 0) return close_with_errno(peer, errno);
    int no_sigpipe = 1;
    (void)setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe));
#endif
    if (drone_verify_socket_peer(peer) < 0) return close_with_errno(peer, errno);
    return peer;
}

int drone_notify_ready(void) {
#ifdef __linux__
    const char *path = getenv("NOTIFY_SOCKET");
    if (!path || !*path) return 0;
    struct sockaddr_un address;
    size_t n = strlen(path);
    if (n == 0 || n >= sizeof(address.sun_path)) { errno = ENAMETOOLONG; return -1; }
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path, n + 1);
    socklen_t length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + n + 1);
    if (*path == '@') {
        address.sun_path[0] = 0;
        length--;
    } else if (*path != '/') { errno = EINVAL; return -1; }
    int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    const char message[] = "READY=1";
    if (sendto(fd, message, sizeof(message) - 1, MSG_NOSIGNAL, (struct sockaddr *)&address, length) < 0)
        return close_with_errno(fd, errno);
    close(fd);
    return 0;
#else
    return 0;
#endif
}

/* ============================================================================
 * Supervised Job Runner (pidfd + epoll + close_range + rusage)
 * ============================================================================ */

int drone_run_job_io(
    char *const argv[],
    char *const envp[],
    const char *cwd,
    int stdin_fd,
    int stdout_fd,
    int stderr_fd,
    int timeout_ms,
    struct drone_job_usage *result
) {
    if (!argv || !argv[0] || argv[0][0] != '/' || !result || timeout_ms <= 0) { errno = EINVAL; return -1; }
    int ready[2];
#ifdef __linux__
    if (pipe2(ready, O_CLOEXEC) < 0) return -1;
#else
    if (pipe(ready) < 0) return -1;
    if (set_fd_cloexec(ready[0]) != 0 || set_fd_cloexec(ready[1]) != 0) {
        close(ready[0]);
        return close_with_errno(ready[1], errno);
    }
#endif
    pid_t supervisor = getpid();
    pid_t child = fork();
    if (child == 0) {
        close(ready[0]);
        if (setsid() < 0) _exit(126);
#ifdef __linux__
        if (prctl(PR_SET_PDEATHSIG, SIGKILL) < 0 || getppid() != supervisor) _exit(126);
#else
        (void)supervisor;
#endif
        reset_child_signals();
        if (cwd && *cwd && chdir(cwd) != 0) _exit(126);
        if (stdin_fd >= 0 && stdin_fd != STDIN_FILENO) {
            if (dup2(stdin_fd, STDIN_FILENO) < 0) _exit(126);
        } else if (stdin_fd < 0) {
            int null_fd = open("/dev/null", O_RDONLY);
            if (null_fd >= 0) { (void)dup2(null_fd, STDIN_FILENO); if (null_fd > 2) close(null_fd); }
        }
        if (stdout_fd >= 0 && stdout_fd != STDOUT_FILENO) {
            if (dup2(stdout_fd, STDOUT_FILENO) < 0) _exit(126);
        }
        if (stderr_fd >= 0 && stderr_fd != STDERR_FILENO) {
            if (dup2(stderr_fd, STDERR_FILENO) < 0) _exit(126);
        }
        if (write(ready[1], "1", 1) != 1) _exit(126);
        close(ready[1]);
        close_inherited_fds_from(3, -1);
        if (envp) {
            execve(argv[0], argv, envp);
        } else {
            execv(argv[0], argv);
        }
        _exit(errno == ENOENT ? 127 : 126);
    }
    close(ready[1]);
    if (child < 0) return close_with_errno(ready[0], errno);
    char mark = 0;
    ssize_t n;
    do { n = read(ready[0], &mark, 1); } while (n < 0 && errno == EINTR);
    close(ready[0]);

    int exited = -1;
#ifdef __linux__
    int fd = (int)syscall(SYS_pidfd_open, child, 0);
    exited = (fd >= 0 && n == 1) ? drone_process_exited(fd, timeout_ms) : -1;
    if (mark == '1') kill(-child, SIGKILL);
    if (exited != 1) kill(child, SIGKILL);
    if (fd >= 0) close(fd);
#else
    int64_t deadline = monotonic_milliseconds() + timeout_ms;
    exited = 0;
    while (n == 1) {
        siginfo_t info;
        memset(&info, 0, sizeof(info));
        int rc = waitid(P_PID, (id_t)child, &info, WEXITED | WNOHANG | WNOWAIT);
        if (rc == 0 && info.si_pid == child) { exited = 1; break; }
        if (monotonic_milliseconds() >= deadline) { exited = 0; break; }
        struct timespec pause = {.tv_sec = 0, .tv_nsec = 5 * 1000 * 1000};
        nanosleep(&pause, NULL);
    }
    if (mark == '1') kill(-child, SIGKILL);
    if (exited != 1) kill(child, SIGKILL);
#endif
    struct rusage usage;
    memset(&usage, 0, sizeof(usage));
    int status = 0;
    pid_t waited;
    do { waited = wait4(child, &status, 0, &usage); } while (waited < 0 && errno == EINTR);
    if (waited != child || exited < 0) return -1;
    if (exited == 0) {
        result->exit_code = 124;
        result->term_signal = SIGKILL;
    } else if (WIFEXITED(status)) {
        result->exit_code = WEXITSTATUS(status);
        result->term_signal = 0;
    } else {
        result->term_signal = WTERMSIG(status);
        result->exit_code = 128 + result->term_signal;
    }
#ifdef __linux__
    /* Linux always reports ru_maxrss in KiB regardless of 4K/16K/64K page size. */
    result->peak_bytes = (uint64_t)usage.ru_maxrss * 1024ULL;
#else
    /* Darwin reports ru_maxrss directly in bytes. */
    result->peak_bytes = (uint64_t)usage.ru_maxrss;
#endif
    result->user_cpu_microseconds = (uint64_t)usage.ru_utime.tv_sec * 1000000ULL + (uint64_t)usage.ru_utime.tv_usec;
    result->system_cpu_microseconds = (uint64_t)usage.ru_stime.tv_sec * 1000000ULL + (uint64_t)usage.ru_stime.tv_usec;
    return 0;
}

int drone_run_job(char *const argv[], int timeout_ms, struct drone_job_usage *result) {
    return drone_run_job_io(argv, NULL, NULL, -1, -1, -1, timeout_ms, result);
}

/* ============================================================================
 * Raw-PTY and Plain-Pipe Process Helpers
 * ============================================================================ */

int drone_pty_open(int *master_fd, int *slave_fd, uint16_t cols, uint16_t rows, char *slave_name, size_t slave_name_size) {
    if (!master_fd || !slave_fd) { errno = EINVAL; return -1; }
    int master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master < 0) return -1;
    if (set_fd_cloexec(master) != 0 || grantpt(master) != 0 || unlockpt(master) != 0) {
        return close_with_errno(master, errno);
    }
    char path_buf[256];
#ifdef __linux__
    if (ptsname_r(master, path_buf, sizeof(path_buf)) != 0) {
        return close_with_errno(master, errno);
    }
    if (strncmp(path_buf, "/dev/pts/", 9) != 0) {
        return close_with_errno(master, EPROTO);
    }
#else
    const char *pts = ptsname(master);
    if (!pts || strlen(pts) >= sizeof(path_buf) || strncmp(pts, "/dev/ttys", 9) != 0) {
        return close_with_errno(master, EPROTO);
    }
    strcpy(path_buf, pts);
#endif
    int slave = open(path_buf, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave < 0) return close_with_errno(master, errno);
    if (set_fd_cloexec(slave) != 0) {
        int err = errno;
        close(slave);
        return close_with_errno(master, err);
    }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = cols > 0 ? cols : 80;
    ws.ws_row = rows > 0 ? rows : 24;
    (void)ioctl(slave, TIOCSWINSZ, &ws);
    struct termios term;
    if (tcgetattr(slave, &term) == 0) {
#ifdef IUTF8
        term.c_iflag |= (tcflag_t)IUTF8;
#endif
        (void)tcsetattr(slave, TCSANOW, &term);
    }
    if (set_fd_nonblock(master) != 0) {
        int err = errno;
        close(slave);
        return close_with_errno(master, err);
    }
    if (slave_name && slave_name_size > 0) {
        size_t len = strlen(path_buf);
        if (len >= slave_name_size) {
            close(slave);
            return close_with_errno(master, ENAMETOOLONG);
        }
        memcpy(slave_name, path_buf, len + 1);
    }
    *master_fd = master;
    *slave_fd = slave;
    return 0;
}

int drone_pty_spawn(
    int slave_fd,
    const char *executable,
    char *const argv[],
    char *const envp[],
    const char *cwd,
    pid_t *out_pid,
    int *out_pidfd
) {
    if (slave_fd < 0 || !executable || !*executable || !argv || !argv[0] || !out_pid) {
        errno = EINVAL;
        return -1;
    }
    int exec_err[2];
#ifdef __linux__
    if (pipe2(exec_err, O_CLOEXEC) < 0) return -1;
#else
    if (pipe(exec_err) < 0) return -1;
    if (set_fd_cloexec(exec_err[0]) != 0 || set_fd_cloexec(exec_err[1]) != 0) {
        close(exec_err[0]);
        return close_with_errno(exec_err[1], errno);
    }
#endif
    pid_t child = fork();
    if (child == 0) {
        close(exec_err[0]);
        if (setsid() < 0) {
            int err = errno; (void)write(exec_err[1], &err, sizeof(err)); _exit(126);
        }
        if (ioctl(slave_fd, TIOCSCTTY, 0) < 0) {
            int err = errno; (void)write(exec_err[1], &err, sizeof(err)); _exit(126);
        }
        reset_child_signals();
        if (cwd && *cwd && chdir(cwd) != 0) {
            int err = errno; (void)write(exec_err[1], &err, sizeof(err)); _exit(126);
        }
        if (dup2(slave_fd, STDIN_FILENO) < 0 ||
            dup2(slave_fd, STDOUT_FILENO) < 0 ||
            dup2(slave_fd, STDERR_FILENO) < 0) {
            int err = errno; (void)write(exec_err[1], &err, sizeof(err)); _exit(126);
        }
        /* Keep exec_err[1] open with CLOEXEC so successful exec closes it automatically. */
        close_inherited_fds_from(3, exec_err[1]);
        if (envp) {
            execve(executable, argv, envp);
        } else {
            execv(executable, argv);
        }
        int err = errno;
        (void)write(exec_err[1], &err, sizeof(err));
        _exit(err == ENOENT ? 127 : 126);
    }
    close(exec_err[1]);
    if (child < 0) return close_with_errno(exec_err[0], errno);
    int child_errno = 0;
    ssize_t n;
    do { n = read(exec_err[0], &child_errno, sizeof(child_errno)); } while (n < 0 && errno == EINTR);
    close(exec_err[0]);
    if (n > 0) {
        int status = 0;
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
        errno = child_errno != 0 ? child_errno : EIO;
        return -1;
    }
    *out_pid = child;
    if (out_pidfd) {
#ifdef __linux__
        int pfd = (int)syscall(SYS_pidfd_open, child, 0);
        if (pfd >= 0) (void)set_fd_cloexec(pfd);
        *out_pidfd = pfd;
#else
        *out_pidfd = -1;
#endif
    }
    return 0;
}

int drone_pty_resize(int master_fd, uint16_t cols, uint16_t rows) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = cols;
    ws.ws_row = rows;
    return ioctl(master_fd, TIOCSWINSZ, &ws);
}

pid_t drone_pty_foreground_pgrp(int master_fd) {
    return tcgetpgrp(master_fd);
}

int drone_pipe_spawn(
    const char *command,
    const char *cwd,
    char *const envp[],
    pid_t *out_pid,
    int *out_pidfd,
    int *out_stdin_fd,
    int *out_stdout_fd
) {
    if (!command || !*command || !out_pid || !out_stdin_fd || !out_stdout_fd) {
        errno = EINVAL;
        return -1;
    }
    int in_pipe[2] = {-1, -1};
    int out_pipe[2] = {-1, -1};
    int err_pipe[2] = {-1, -1};
#ifdef __linux__
    if (pipe2(in_pipe, O_CLOEXEC) < 0 || pipe2(out_pipe, O_CLOEXEC) < 0 || pipe2(err_pipe, O_CLOEXEC) < 0) {
#else
    if (pipe(in_pipe) < 0 || pipe(out_pipe) < 0 || pipe(err_pipe) < 0) {
#endif
        int err = errno;
        if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
        if (out_pipe[0] >= 0) { close(out_pipe[0]); close(out_pipe[1]); }
        if (err_pipe[0] >= 0) { close(err_pipe[0]); close(err_pipe[1]); }
        errno = err;
        return -1;
    }
#ifndef __linux__
    int all_fds[6] = {in_pipe[0], in_pipe[1], out_pipe[0], out_pipe[1], err_pipe[0], err_pipe[1]};
    for (int i = 0; i < 6; i++) (void)set_fd_cloexec(all_fds[i]);
    int no_sigpipe = 1;
    (void)fcntl(in_pipe[1], F_SETNOSIGPIPE, no_sigpipe);
#endif
    (void)set_fd_nonblock(in_pipe[1]);
    (void)set_fd_nonblock(out_pipe[0]);

    pid_t child = fork();
    if (child == 0) {
        close(in_pipe[1]);
        close(out_pipe[0]);
        close(err_pipe[0]);
        if (setpgid(0, 0) < 0) {
            int err = errno; (void)write(err_pipe[1], &err, sizeof(err)); _exit(126);
        }
        reset_child_signals();
        if (cwd && *cwd && chdir(cwd) != 0) {
            int err = errno; (void)write(err_pipe[1], &err, sizeof(err)); _exit(126);
        }
        int devnull = open("/dev/null", O_WRONLY);
        if (dup2(in_pipe[0], STDIN_FILENO) < 0 ||
            dup2(out_pipe[1], STDOUT_FILENO) < 0 ||
            (devnull >= 0 && dup2(devnull, STDERR_FILENO) < 0)) {
            int err = errno; (void)write(err_pipe[1], &err, sizeof(err)); _exit(126);
        }
        close_inherited_fds_from(3, err_pipe[1]);
        char *argv[4] = {(char *)"/bin/sh", (char *)"-c", (char *)command, NULL};
        if (envp) {
            execve("/bin/sh", argv, envp);
        } else {
            execv("/bin/sh", argv);
        }
        int err = errno;
        (void)write(err_pipe[1], &err, sizeof(err));
        _exit(err == ENOENT ? 127 : 126);
    }
    close(in_pipe[0]);
    close(out_pipe[1]);
    close(err_pipe[1]);
    if (child < 0) {
        int err = errno;
        close(in_pipe[1]);
        close(out_pipe[0]);
        close(err_pipe[0]);
        errno = err;
        return -1;
    }
    int child_errno = 0;
    ssize_t n;
    do { n = read(err_pipe[0], &child_errno, sizeof(child_errno)); } while (n < 0 && errno == EINTR);
    close(err_pipe[0]);
    if (n > 0) {
        close(in_pipe[1]);
        close(out_pipe[0]);
        int status = 0;
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
        errno = child_errno != 0 ? child_errno : EIO;
        return -1;
    }
    *out_pid = child;
    *out_stdin_fd = in_pipe[1];
    *out_stdout_fd = out_pipe[0];
    if (out_pidfd) {
#ifdef __linux__
        int pfd = (int)syscall(SYS_pidfd_open, child, 0);
        if (pfd >= 0) (void)set_fd_cloexec(pfd);
        *out_pidfd = pfd;
#else
        *out_pidfd = -1;
#endif
    }
    return 0;
}

/* ============================================================================
 * Cross-platform POSIX TCP Transport Sockets (LAN + Tailscale, IPv4 / IPv6)
 * ============================================================================ */

static void configure_tcp_socket(int fd) {
    int one = 1;
    int keepidle = 15;
    int keepintvl = 5;
    int keepcnt = 3;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
#if defined(TCP_KEEPIDLE)
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &keepidle, sizeof(keepidle));
#elif defined(TCP_KEEPALIVE)
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &keepidle, sizeof(keepidle));
#endif
#ifdef TCP_KEEPINTVL
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &keepintvl, sizeof(keepintvl));
#endif
#ifdef TCP_KEEPCNT
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &keepcnt, sizeof(keepcnt));
#endif
#ifdef __APPLE__
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
}

int drone_tcp_set_nonblock(int fd, int nonblock) {
    if (fd < 0) { errno = EINVAL; return -1; }
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return -1;
    int next = nonblock ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
    return fcntl(fd, F_SETFL, next);
}

int drone_tcp_get_keepalive(int fd, int *out_idle, int *out_intvl, int *out_cnt) {
    if (fd < 0) { errno = EINVAL; return -1; }
    int idle = -1;
    int intvl = -1;
    int cnt = -1;
    socklen_t len = sizeof(int);
#if defined(TCP_KEEPIDLE)
    if (getsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, &len) != 0) return -1;
#elif defined(TCP_KEEPALIVE)
    if (getsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, &len) != 0) return -1;
#endif
#ifdef TCP_KEEPINTVL
    len = sizeof(int);
    if (getsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, &len) != 0) return -1;
#endif
#ifdef TCP_KEEPCNT
    len = sizeof(int);
    if (getsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, &len) != 0) return -1;
#endif
    if (out_idle) *out_idle = idle;
    if (out_intvl) *out_intvl = intvl;
    if (out_cnt) *out_cnt = cnt;
    return 0;
}

int drone_tcp_listen(const char *host, uint16_t port, uint16_t *bound_port) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_PASSIVE;
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%u", (unsigned)port);
    const char *node = (host && *host) ? host : "0.0.0.0";
    struct addrinfo *res = NULL;
    if (getaddrinfo(node, port_str, &hints, &res) != 0 || !res) {
        errno = EINVAL;
        return -1;
    }
    int fd = -1;
    int last_err = EADDRNOTAVAIL;
    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
#ifdef __linux__
        fd = socket(ai->ai_family, ai->ai_socktype | SOCK_CLOEXEC, ai->ai_protocol);
#else
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
#endif
        if (fd < 0) { last_err = errno; continue; }
#ifndef __linux__
        (void)set_fd_cloexec(fd);
#endif
        int reuse = 1;
        (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
        if (ai->ai_family == AF_INET6 && (!host || strcmp(host, "::") == 0)) {
            int v6only = 0;
            (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof(v6only));
        }
        if (bind(fd, ai->ai_addr, ai->ai_addrlen) == 0 && listen(fd, 32) == 0) {
            struct sockaddr_storage ss;
            socklen_t slen = sizeof(ss);
            if (getsockname(fd, (struct sockaddr *)&ss, &slen) == 0 && bound_port) {
                if (ss.ss_family == AF_INET) {
                    *bound_port = ntohs(((struct sockaddr_in *)&ss)->sin_port);
                } else if (ss.ss_family == AF_INET6) {
                    *bound_port = ntohs(((struct sockaddr_in6 *)&ss)->sin6_port);
                }
            }
            freeaddrinfo(res);
            return fd;
        }
        last_err = errno;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    errno = last_err;
    return -1;
}

int drone_tcp_accept(int listen_fd, int timeout_ms) {
    if (listen_fd < 0) { errno = EINVAL; return -1; }
    if (timeout_ms >= 0) {
        struct pollfd pfd = {.fd = listen_fd, .events = POLLIN, .revents = 0};
        int ready;
        do { ready = poll(&pfd, 1, timeout_ms); } while (ready < 0 && errno == EINTR);
        if (ready == 0) { errno = EAGAIN; return -1; }
        if (ready < 0) return -1;
    }
#ifdef __linux__
    int client = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC);
#else
    int client = accept(listen_fd, NULL, NULL);
#endif
    if (client < 0) return -1;
#ifndef __linux__
    if (set_fd_cloexec(client) != 0) return close_with_errno(client, errno);
#endif
    configure_tcp_socket(client);
    return client;
}

int drone_tcp_accept_nonblock(int listen_fd) {
    if (listen_fd < 0) { errno = EINVAL; return -1; }
    int client;
    do {
#ifdef __linux__
        client = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
#else
        client = accept(listen_fd, NULL, NULL);
#endif
    } while (client < 0 && errno == EINTR);
    if (client < 0) return -1;
#ifndef __linux__
    if (set_fd_cloexec(client) != 0 || set_fd_nonblock(client) != 0) {
        return close_with_errno(client, errno);
    }
#endif
    configure_tcp_socket(client);
    return client;
}

int drone_tcp_connect(const char *host, uint16_t port, int timeout_ms) {
    if (!host || !*host || port == 0) { errno = EINVAL; return -1; }
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%u", (unsigned)port);
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, port_str, &hints, &res) != 0 || !res) {
        errno = EHOSTUNREACH;
        return -1;
    }
    int effective_timeout = timeout_ms > 0 ? timeout_ms : 5000;
    int last_err = ECONNREFUSED;
    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
#ifdef __linux__
        int fd = socket(ai->ai_family, ai->ai_socktype | SOCK_CLOEXEC | SOCK_NONBLOCK, ai->ai_protocol);
#else
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
#endif
        if (fd < 0) { last_err = errno; continue; }
#ifndef __linux__
        if (set_fd_cloexec(fd) != 0 || set_fd_nonblock(fd) != 0) {
            last_err = errno;
            close(fd);
            continue;
        }
#endif
        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc != 0 && errno == EINPROGRESS) {
            struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
            int ready;
            do { ready = poll(&pfd, 1, effective_timeout); } while (ready < 0 && errno == EINTR);
            if (ready > 0) {
                int so_err = 0;
                socklen_t len = sizeof(so_err);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &len) == 0 && so_err == 0) {
                    rc = 0;
                } else {
                    errno = so_err != 0 ? so_err : ECONNREFUSED;
                    rc = -1;
                }
            } else {
                errno = ready == 0 ? ETIMEDOUT : errno;
                rc = -1;
            }
        }
        if (rc == 0) {
            int flags = fcntl(fd, F_GETFL);
            if (flags >= 0) (void)fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
            configure_tcp_socket(fd);
            freeaddrinfo(res);
            return fd;
        }
        last_err = errno;
        close(fd);
    }
    freeaddrinfo(res);
    errno = last_err;
    return -1;
}

int drone_tcp_send_all(int fd, const void *data, size_t size, int timeout_ms) {
    if (fd < 0 || (!data && size > 0)) { errno = EINVAL; return -1; }
    const uint8_t *bytes = (const uint8_t *)data;
    size_t offset = 0;
    int64_t deadline = timeout_ms > 0 ? monotonic_milliseconds() + timeout_ms : -1;
    while (offset < size) {
        if (deadline >= 0) {
            int64_t left = deadline - monotonic_milliseconds();
            if (left <= 0) { errno = ETIMEDOUT; return -1; }
            struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
            int ready = poll(&pfd, 1, (int)(left > INT_MAX ? INT_MAX : left));
            if (ready < 0 && errno == EINTR) continue;
            if (ready == 0) { errno = ETIMEDOUT; return -1; }
            if (ready < 0) return -1;
        }
#ifdef __linux__
        ssize_t n = send(fd, bytes + offset, size - offset, MSG_NOSIGNAL);
#else
        ssize_t n = send(fd, bytes + offset, size - offset, 0);
#endif
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        offset += (size_t)n;
    }
    return 0;
}

ssize_t drone_tcp_send_vectored(int fd, const struct drone_iovec *iovs, size_t iov_count) {
    if (fd < 0 || !iovs || iov_count == 0 || iov_count > DRONE_TCP_IOV_MAX) {
        errno = EINVAL;
        return -1;
    }
    struct iovec raw[DRONE_TCP_IOV_MAX];
    size_t active = 0;
    for (size_t i = 0; i < iov_count; i++) {
        if (iovs[i].len == 0) continue;
        if (!iovs[i].base) { errno = EINVAL; return -1; }
        raw[active].iov_base = (void *)iovs[i].base;
        raw[active].iov_len = iovs[i].len;
        active++;
    }
    if (active == 0) return 0;

#ifdef __linux__
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = raw;
    msg.msg_iovlen = active;
    ssize_t n;
    do {
        n = sendmsg(fd, &msg, MSG_NOSIGNAL | MSG_DONTWAIT);
    } while (n < 0 && errno == EINTR);
    if (n < 0 && errno == ENOTSOCK) {
        do {
            n = writev(fd, raw, (int)active);
        } while (n < 0 && errno == EINTR);
    }
    return n;
#else
    int flags = fcntl(fd, F_GETFL);
    if (flags >= 0 && (flags & O_NONBLOCK) != 0) {
        ssize_t n;
        do {
            n = writev(fd, raw, (int)active);
        } while (n < 0 && errno == EINTR);
        return n;
    }
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = raw;
    msg.msg_iovlen = (int)active;
    ssize_t n;
    do {
        n = sendmsg(fd, &msg, MSG_DONTWAIT);
    } while (n < 0 && errno == EINTR);
    if (n < 0 && errno == ENOTSOCK) {
        do {
            n = writev(fd, raw, (int)active);
        } while (n < 0 && errno == EINTR);
    }
    return n;
#endif
}

int drone_tcp_send_vectored_all(int fd, const struct drone_iovec *iovs, size_t iov_count, int timeout_ms) {
    if (fd < 0 || !iovs || iov_count == 0 || iov_count > DRONE_TCP_IOV_MAX) {
        errno = EINVAL;
        return -1;
    }
    struct drone_iovec cur[DRONE_TCP_IOV_MAX];
    size_t active = 0;
    for (size_t i = 0; i < iov_count; i++) {
        if (iovs[i].len == 0) continue;
        if (!iovs[i].base) { errno = EINVAL; return -1; }
        cur[active++] = iovs[i];
    }
    if (active == 0) return 0;

    size_t idx = 0;
    int64_t deadline = timeout_ms > 0 ? monotonic_milliseconds() + timeout_ms : -1;
    while (idx < active) {
        ssize_t n = drone_tcp_send_vectored(fd, &cur[idx], active - idx);
        if (n > 0) {
            size_t remaining = (size_t)n;
            while (idx < active && remaining > 0) {
                if (remaining >= cur[idx].len) {
                    remaining -= cur[idx].len;
                    idx++;
                } else {
                    cur[idx].base = (const uint8_t *)cur[idx].base + remaining;
                    cur[idx].len -= remaining;
                    remaining = 0;
                }
            }
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int wait_ms = -1;
            if (deadline >= 0) {
                int64_t left = deadline - monotonic_milliseconds();
                if (left <= 0) { errno = ETIMEDOUT; return -1; }
                wait_ms = (int)(left > INT_MAX ? INT_MAX : left);
            }
            struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
            int ready;
            do {
                ready = poll(&pfd, 1, wait_ms);
            } while (ready < 0 && errno == EINTR && (deadline < 0 || monotonic_milliseconds() < deadline));
            if (ready == 0) { errno = ETIMEDOUT; return -1; }
            if (ready < 0) return -1;
            if ((pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 && (pfd.revents & POLLOUT) == 0) {
                errno = EPIPE;
                return -1;
            }
            continue;
        }
        if (n == 0) { errno = EPIPE; return -1; }
        return -1;
    }
    return 0;
}

ssize_t drone_tcp_recv_some(int fd, void *data, size_t max_size) {
    if (fd < 0 || !data || max_size == 0) { errno = EINVAL; return -1; }
    size_t capped = max_size > DRONE_TCP_RECV_MAX_CHUNK ? DRONE_TCP_RECV_MAX_CHUNK : max_size;
    ssize_t n;
    do {
        n = recv(fd, data, capped, MSG_DONTWAIT);
    } while (n < 0 && errno == EINTR);
    return n;
}

int drone_tcp_recv_exact(int fd, void *data, size_t size, int timeout_ms) {
    if (fd < 0 || (!data && size > 0)) { errno = EINVAL; return -1; }
    uint8_t *bytes = (uint8_t *)data;
    size_t offset = 0;
    int64_t deadline = timeout_ms > 0 ? monotonic_milliseconds() + timeout_ms : -1;
    while (offset < size) {
        if (deadline >= 0) {
            int64_t left = deadline - monotonic_milliseconds();
            if (left <= 0) { errno = ETIMEDOUT; return -1; }
            struct pollfd pfd = {.fd = fd, .events = POLLIN, .revents = 0};
            int ready = poll(&pfd, 1, (int)(left > INT_MAX ? INT_MAX : left));
            if (ready < 0 && errno == EINTR) continue;
            if (ready == 0) { errno = ETIMEDOUT; return -1; }
            if (ready < 0) return -1;
        }
        ssize_t n = recv(fd, bytes + offset, size - offset, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) { errno = ECONNRESET; return -1; }
        if (n < 0) return -1;
        offset += (size_t)n;
    }
    return 0;
}

int drone_poll_wait(struct drone_poll_entry *entries, size_t count, int timeout_ms) {
    if (count > 0 && !entries) { errno = EINVAL; return -1; }
    if (count == 0) {
        if (timeout_ms <= 0) return 0;
        struct timespec req = {
            .tv_sec = timeout_ms / 1000,
            .tv_nsec = (long)(timeout_ms % 1000) * 1000000L
        };
        (void)nanosleep(&req, NULL);
        return 0;
    }

    struct pollfd stack_pfds[64];
    struct pollfd *pfds = stack_pfds;
    if (count > 64) {
        pfds = (struct pollfd *)calloc(count, sizeof(struct pollfd));
        if (!pfds) { errno = ENOMEM; return -1; }
    }

    for (size_t i = 0; i < count; i++) {
        pfds[i].fd = entries[i].fd;
        short ev = 0;
        if ((entries[i].events & DRONE_POLL_IN) != 0) ev |= POLLIN;
        if ((entries[i].events & DRONE_POLL_OUT) != 0) ev |= POLLOUT;
        pfds[i].events = ev;
        pfds[i].revents = 0;
        entries[i].revents = 0;
    }

    int64_t deadline = timeout_ms > 0 ? monotonic_milliseconds() + timeout_ms : -1;
    int ready = 0;
    for (;;) {
        int wait_ms = timeout_ms;
        if (deadline >= 0) {
            int64_t left = deadline - monotonic_milliseconds();
            if (left <= 0) { ready = 0; break; }
            wait_ms = (int)(left > INT_MAX ? INT_MAX : left);
        }
        ready = poll(pfds, (nfds_t)count, wait_ms);
        if (ready >= 0 || errno != EINTR) break;
        if (timeout_ms == 0) { ready = 0; break; }
    }

    int saved_errno = errno;
    if (ready > 0) {
        for (size_t i = 0; i < count; i++) {
            uint16_t rev = 0;
            if ((pfds[i].revents & POLLIN) != 0) rev |= DRONE_POLL_IN;
            if ((pfds[i].revents & POLLOUT) != 0) rev |= DRONE_POLL_OUT;
            if ((pfds[i].revents & (POLLERR | POLLNVAL)) != 0) rev |= DRONE_POLL_ERR;
            if ((pfds[i].revents & POLLHUP) != 0) rev |= DRONE_POLL_HUP;
            entries[i].revents = rev;
        }
    }
    if (pfds != stack_pfds) free(pfds);
    errno = saved_errno;
    return ready;
}

int drone_wakeup_pipe_open(int *read_fd, int *write_fd) {
    if (!read_fd || !write_fd) { errno = EINVAL; return -1; }
    int fds[2] = {-1, -1};
#ifdef __linux__
    if (pipe2(fds, O_CLOEXEC | O_NONBLOCK) < 0) return -1;
#else
    if (pipe(fds) < 0) return -1;
    if (set_fd_cloexec(fds[0]) != 0 || set_fd_cloexec(fds[1]) != 0 ||
        set_fd_nonblock(fds[0]) != 0 || set_fd_nonblock(fds[1]) != 0) {
        int err = errno;
        close(fds[0]);
        close(fds[1]);
        errno = err;
        return -1;
    }
    int no_sigpipe = 1;
    (void)fcntl(fds[1], F_SETNOSIGPIPE, no_sigpipe);
#endif
    *read_fd = fds[0];
    *write_fd = fds[1];
    return 0;
}

void drone_wakeup_pipe_signal(int write_fd) {
    if (write_fd < 0) return;
    uint8_t byte = 1;
    ssize_t rc;
    do {
        rc = write(write_fd, &byte, 1);
    } while (rc < 0 && errno == EINTR);
    (void)rc;
}

void drone_wakeup_pipe_drain(int read_fd) {
    if (read_fd < 0) return;
    uint8_t scratch[64];
    for (;;) {
        ssize_t n = read(read_fd, scratch, sizeof(scratch));
        if (n > 0) continue;
        if (n < 0 && errno == EINTR) continue;
        break;
    }
}

void drone_tcp_close(int fd) {
    if (fd < 0) return;
    (void)shutdown(fd, SHUT_RDWR);
    (void)close(fd);
}
