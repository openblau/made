#include "RouteSignals.h"
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>

static volatile sig_atomic_t signal_fd = -1;
static void wake(int signo) {
    int saved = errno;
    uint8_t byte = (uint8_t)signo;
    if (signal_fd >= 0) (void)write((int)signal_fd, &byte, 1);
    errno = saved;
}

int route_signal_reader(void) {
    int fds[2];
    if (pipe(fds) < 0) return -1;
    for (int i = 0; i < 2; i++) {
        if (fcntl(fds[i], F_SETFD, FD_CLOEXEC) < 0 || fcntl(fds[i], F_SETFL, O_NONBLOCK) < 0) {
            close(fds[0]); close(fds[1]); return -1;
        }
    }
    signal_fd = fds[1];
    struct sigaction action = {0};
    action.sa_handler = wake;
    sigemptyset(&action.sa_mask);
    int signals[] = {SIGINT, SIGHUP, SIGTERM, SIGWINCH};
    for (unsigned i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        if (sigaction(signals[i], &action, NULL) < 0) {
            signal_fd = -1; close(fds[0]); close(fds[1]); return -1;
        }
    }
    return fds[0];
}
