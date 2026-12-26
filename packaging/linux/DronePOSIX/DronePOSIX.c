#define _GNU_SOURCE
#include "DronePOSIX.h"
#ifdef __linux__
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <stddef.h>
#include <time.h>
#include <unistd.h>

static int close_with_errno(int fd, int error) {
    close(fd);
    errno = error;
    return -1;
}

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
    struct drone_process_identity captured = {.pid = pid, .uid = info.st_uid};
    for (unsigned index = 4; index <= 22; index++) {
        char *end = strchr(field, ' ');
        if (!end || end == field) { errno = EPROTO; return -1; }
        if (index == 4 || index == 5 || index == 22) {
            char *parsed;
            errno = 0;
            unsigned long long value = strtoull(field, &parsed, 10);
            if (*field < '0' || *field > '9' || parsed != end || errno ||
                (index != 22 && value > INT_MAX)) { errno = EPROTO; return -1; }
            if (index == 4) captured.parent = (pid_t)value;
            else if (index == 5) captured.group = (pid_t)value;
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
    struct drone_process_identity current;
    if (drone_read_process_identity(expected->pid, &current) != 0) return close_with_errno(fd, errno);
    if (current.uid != expected->uid || current.start_ticks != expected->start_ticks) return close_with_errno(fd, ESRCH);
    return fd;
}

static int64_t monotonic_milliseconds(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) < 0) return -1;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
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
        ready = epoll_wait(events, &event, 1, now < deadline ? (int)(deadline - now) : 0);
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

static socklen_t socket_address(const char *path, struct sockaddr_un *addr) {
    if (!path) { errno = EINVAL; return 0; }
    size_t n = strlen(path);
    if (!n || n >= sizeof(addr->sun_path)) { errno = ENAMETOOLONG; return 0; }
    memset(addr, 0, sizeof(*addr));
    addr->sun_family = AF_UNIX;
    memcpy(addr->sun_path, path, n + 1);
    return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + n + 1);
}

int drone_connect_control(const char *path) {
    struct sockaddr_un addr;
    socklen_t length = socket_address(path, &addr);
    if (!length) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&addr, length) != 0 || drone_verify_socket_peer(fd) != 0) return close_with_errno(fd, errno);
    return fd;
}

int drone_listen_control(const char *path) {
    struct sockaddr_un addr;
    socklen_t length = socket_address(path, &addr);
    if (!length) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    if (bind(fd, (struct sockaddr *)&addr, length) != 0) return close_with_errno(fd, errno);
    if (chmod(path, 0600) != 0 || listen(fd, 32) != 0) {
        int error = errno;
        unlink(path);
        return close_with_errno(fd, error);
    }
    return fd;
}

int drone_activated_control(const char *path, int fd) {
    struct sockaddr_un address = {0};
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
    int peer = accept4(fd, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
    if (peer < 0) return -1;
    if (drone_verify_socket_peer(peer) < 0) return close_with_errno(peer, errno);
    return peer;
}

int drone_notify_ready(void) {
    const char *path = getenv("NOTIFY_SOCKET");
    if (!path || !*path) return 0;
    struct sockaddr_un address;
    socklen_t length = socket_address(path, &address);
    if (!length) return -1;
    if (*path == '@') {
        address.sun_path[0] = 0;
        length--;
    } else if (*path != '/') { errno = EINVAL; return -1; }
    int fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    const char message[] = "READY=1";
    if (sendto(fd, message, sizeof(message)-1, MSG_NOSIGNAL, (struct sockaddr *)&address, length) < 0)
        return close_with_errno(fd, errno);
    close(fd);
    return 0;
}

int drone_verify_socket_peer(int fd) {
    struct ucred peer;
    socklen_t size = sizeof(peer);
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &size) != 0) return -1;
    if (size != sizeof(peer) || peer.uid != getuid()) { errno = EPERM; return -1; }
    return 0;
}

ssize_t drone_socket_send(int fd, const void *data, size_t size) {
    return send(fd, data, size, MSG_NOSIGNAL | MSG_DONTWAIT);
}
#endif

#ifdef __linux__
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <signal.h>

// Called only by the single-job droned supervisor. The leader stays unreaped
// while its process group is stopped, so the kernel cannot recycle its PID.
int drone_run_job(char *const argv[], int timeout_ms, struct drone_job_usage *result) {
    if (!argv || !argv[0] || argv[0][0] != '/' || !result || timeout_ms <= 0) { errno = EINVAL; return -1; }
    int ready[2];
    if (pipe2(ready, O_CLOEXEC) < 0) return -1;
    long max_fd = sysconf(_SC_OPEN_MAX);
    if (max_fd < 0) { close(ready[0]); return close_with_errno(ready[1], EINVAL); }
    pid_t supervisor = getpid();
    pid_t child = fork();
    if (child == 0) {
        close(ready[0]);
        if (setsid() < 0 || prctl(PR_SET_PDEATHSIG, SIGKILL) < 0 || getppid() != supervisor) _exit(126);
        if (write(ready[1], "1", 1) != 1) _exit(126);
        close(ready[1]);
        if (syscall(SYS_close_range, 3u, ~0u, 0) != 0) {
            if (errno != ENOSYS) _exit(126);
            for (long fd = 3; fd < max_fd; fd++) close((int)fd);
        }
        execv(argv[0], argv);
        _exit(errno == ENOENT ? 127 : 126);
    }
    close(ready[1]);
    if (child < 0) return close_with_errno(ready[0], errno);
    char mark = 0;
    ssize_t n;
    do { n = read(ready[0], &mark, 1); } while (n < 0 && errno == EINTR);
    close(ready[0]);
    int fd = (int)syscall(SYS_pidfd_open, child, 0);
    int exited = fd >= 0 && n == 1 ? drone_process_exited(fd, timeout_ms) : -1;
    if (mark == '1') kill(-child, SIGKILL);
    if (exited != 1) kill(child, SIGKILL);
    if (fd >= 0) close(fd);
    struct rusage usage = {0};
    int status = 0;
    pid_t waited;
    do { waited = wait4(child, &status, 0, &usage); } while (waited < 0 && errno == EINTR);
    if (waited != child || exited < 0) return -1;
    result->exit_code = exited == 0 ? 124 : WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    result->peak_bytes = (uint64_t)usage.ru_maxrss * 1024;
    result->user_cpu_microseconds = (uint64_t)usage.ru_utime.tv_sec * 1000000 + usage.ru_utime.tv_usec;
    result->system_cpu_microseconds = (uint64_t)usage.ru_stime.tv_sec * 1000000 + usage.ru_stime.tv_usec;
    return 0;
}
#endif
