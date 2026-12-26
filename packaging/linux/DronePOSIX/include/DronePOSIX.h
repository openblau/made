#ifndef DRONE_POSIX_H
#define DRONE_POSIX_H
#include <stdint.h>
#include <sys/types.h>

struct drone_process_identity {
    pid_t pid;
    pid_t parent;
    pid_t group;
    uid_t uid;
    uint64_t start_ticks;
};

int drone_read_process_identity(pid_t pid, struct drone_process_identity *identity);
int drone_open_process(const struct drone_process_identity *expected);
int drone_process_exited(int pidfd, int timeout_ms);
int drone_signal_process(int pidfd, int signo);
int drone_connect_control(const char *path);
int drone_listen_control(const char *path);
int drone_activated_control(const char *path, int fd);
int drone_accept_control(int fd);
int drone_notify_ready(void);
int drone_verify_socket_peer(int fd);
ssize_t drone_socket_send(int fd, const void *data, size_t size);
struct drone_job_usage {
    int exit_code;
    uint64_t peak_bytes;
    uint64_t user_cpu_microseconds;
    uint64_t system_cpu_microseconds;
};
int drone_run_job(char *const argv[], int timeout_ms, struct drone_job_usage *result);
#endif
