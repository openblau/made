#ifndef DRONE_POSIX_H
#define DRONE_POSIX_H
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

struct drone_process_identity {
    pid_t pid;
    pid_t parent;
    pid_t group;
    pid_t session;
    uid_t uid;
    char state;
    uint64_t start_ticks;
};

struct drone_job_usage {
    int exit_code;
    int term_signal;
    uint64_t peak_bytes;
    uint64_t user_cpu_microseconds;
    uint64_t system_cpu_microseconds;
};

struct drone_epoll_ready {
    int fd;
    uint32_t events;
};

/* Cross-platform memory zeroing and page-size helpers */
void drone_explicit_bzero(void *ptr, size_t len);
long drone_page_size(void);

/* Process identity, pidfd, epoll, and orphan-group reaping (Linux primary) */
int drone_read_process_identity(pid_t pid, struct drone_process_identity *identity);
int drone_open_process(const struct drone_process_identity *expected);
int drone_process_exited(int pidfd, int timeout_ms);
int drone_signal_process(int pidfd, int signo);
ssize_t drone_list_group_members(pid_t pgid, pid_t *out_pids, size_t max_pids);
int drone_kill_orphaned_group(const struct drone_process_identity *expected, int timeout_ms);

/* Linux epoll wrappers (safe across x86-64 packed struct and ARM64 ABI) */
uint32_t drone_epoll_readable_events(void);
int drone_epoll_create(void);
int drone_epoll_add(int epfd, int fd, uint32_t events);
int drone_epoll_del(int epfd, int fd);
int drone_epoll_wait(int epfd, struct drone_epoll_ready *out_events, int max_events, int timeout_ms);

/* Local Unix control socket & systemd activation/readiness */
int drone_connect_control(const char *path);
int drone_listen_control(const char *path);
int drone_activated_control(const char *path, int fd);
int drone_accept_control(int fd);
int drone_notify_ready(void);
int drone_verify_socket_peer(int fd);
ssize_t drone_socket_send(int fd, const void *data, size_t size);

/* Supervised job execution with pidfd + epoll + close_range + rusage */
int drone_run_job(char *const argv[], int timeout_ms, struct drone_job_usage *result);
int drone_run_job_io(
    char *const argv[],
    char *const envp[],
    const char *cwd,
    int stdin_fd,
    int stdout_fd,
    int stderr_fd,
    int timeout_ms,
    struct drone_job_usage *result
);

/* Cross-platform raw-PTY and plain-pipe process helpers */
int drone_pty_open(int *master_fd, int *slave_fd, uint16_t cols, uint16_t rows, char *slave_name, size_t slave_name_size);
int drone_pty_spawn(
    int slave_fd,
    const char *executable,
    char *const argv[],
    char *const envp[],
    const char *cwd,
    pid_t *out_pid,
    int *out_pidfd
);
int drone_pty_resize(int master_fd, uint16_t cols, uint16_t rows);
pid_t drone_pty_foreground_pgrp(int master_fd);

int drone_pipe_spawn(
    const char *command,
    const char *cwd,
    char *const envp[],
    pid_t *out_pid,
    int *out_pidfd,
    int *out_stdin_fd,
    int *out_stdout_fd
);

/* Cross-platform POSIX TCP sockets (LAN + Tailscale, IPv4/IPv6) */
#define DRONE_TCP_RECV_MAX_CHUNK (256u * 1024u)
#define DRONE_TCP_IOV_MAX 16u

enum {
    DRONE_POLL_IN  = 1u << 0,
    DRONE_POLL_OUT = 1u << 1,
    DRONE_POLL_ERR = 1u << 2,
    DRONE_POLL_HUP = 1u << 3
};

struct drone_poll_entry {
    int fd;
    uint16_t events;
    uint16_t revents;
};

struct drone_iovec {
    const void *base;
    size_t len;
};

int drone_tcp_listen(const char *host, uint16_t port, uint16_t *bound_port);
int drone_tcp_accept(int listen_fd, int timeout_ms);
int drone_tcp_accept_nonblock(int listen_fd);
int drone_tcp_connect(const char *host, uint16_t port, int timeout_ms);
int drone_tcp_set_nonblock(int fd, int nonblock);
int drone_tcp_get_keepalive(int fd, int *out_idle, int *out_intvl, int *out_cnt);
int drone_tcp_send_all(int fd, const void *data, size_t size, int timeout_ms);
ssize_t drone_tcp_send_vectored(int fd, const struct drone_iovec *iovs, size_t iov_count);
int drone_tcp_send_vectored_all(int fd, const struct drone_iovec *iovs, size_t iov_count, int timeout_ms);
ssize_t drone_tcp_recv_some(int fd, void *data, size_t max_size);
int drone_tcp_recv_exact(int fd, void *data, size_t size, int timeout_ms);
int drone_poll_wait(struct drone_poll_entry *entries, size_t count, int timeout_ms);
int drone_wakeup_pipe_open(int *read_fd, int *write_fd);
void drone_wakeup_pipe_signal(int write_fd);
void drone_wakeup_pipe_drain(int read_fd);
void drone_tcp_close(int fd);

#endif
