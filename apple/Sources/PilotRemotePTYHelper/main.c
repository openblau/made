#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>
#include <unistd.h>

// All state belongs to the main dispatch queue. Each direction admits a new
// read only after its preceding buffer has reached the other descriptor.
struct pump {
    int input, output;
    dispatch_source_t reader, writer;
    unsigned char bytes[65536];
    size_t first, end;
    int waiting;
};

static struct termios saved_mode;
static int peer = -1;
static struct pump keys, screen;

static void finish(int status) {
    tcsetattr(STDIN_FILENO, TCSANOW, &saved_mode);
    if (peer >= 0) close(peer);
    exit(status);
}

static void flush(struct pump *p) {
    while (p->first < p->end) {
        ssize_t n = write(p->output, p->bytes + p->first, p->end - p->first);
        if (n > 0) { p->first += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (!p->waiting) { p->waiting = 1; dispatch_resume(p->writer); }
            return;
        }
        finish(1);
    }
    if (p->waiting) { dispatch_suspend(p->writer); p->waiting = 0; }
    p->first = p->end = 0;
    dispatch_resume(p->reader);
}

static void start(struct pump *p, int input, int output) {
    p->input = input;
    p->output = output;
    p->reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, input, 0, dispatch_get_main_queue());
    p->writer = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, output, 0, dispatch_get_main_queue());
    if (!p->reader || !p->writer) finish(1);
    dispatch_source_set_event_handler(p->reader, ^{
        ssize_t n;
        do { n = read(p->input, p->bytes, sizeof(p->bytes)); } while (n < 0 && errno == EINTR);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        if (!n && p == &keys) {
            dispatch_source_cancel(p->reader);
            shutdown(peer, SHUT_WR);
            return;
        }
        if (n <= 0) finish(n < 0);
        p->end = (size_t)n;
        dispatch_suspend(p->reader);
        flush(p);
    });
    dispatch_source_set_event_handler(p->writer, ^{ if (p->waiting) flush(p); });
    dispatch_resume(p->reader);
}

int main(void) {
    const char *path = getenv("PILOT_REMOTE_PTY_SOCKET");
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    if (!path || path[0] != '/' || strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) return 1;
    struct stat st;
    if (lstat(path, &st) || !S_ISSOCK(st.st_mode) || st.st_uid != getuid()) return 1;
    if (tcgetattr(STDIN_FILENO, &saved_mode)) return 1;
    peer = socket(AF_UNIX, SOCK_STREAM, 0);
    if (peer < 0 || fcntl(peer, F_SETFD, FD_CLOEXEC)) return 1;
    addr.sun_len = (unsigned char)(offsetof(struct sockaddr_un, sun_path) + strlen(path) + 1);
    if (connect(peer, (struct sockaddr *)&addr, addr.sun_len)) return 1;
    uid_t user; gid_t group;
    if (getpeereid(peer, &user, &group) || user != getuid()) return 1;
    struct termios raw = saved_mode;
    cfmakeraw(&raw);
    if (tcsetattr(STDIN_FILENO, TCSANOW, &raw)) return 1;
    signal(SIGPIPE, SIG_IGN);
    const int descriptors[] = { STDIN_FILENO, STDOUT_FILENO, peer };
    for (size_t i = 0; i < sizeof(descriptors)/sizeof(descriptors[0]); ++i) {
        int flags = fcntl(descriptors[i], F_GETFL);
        if (flags < 0 || fcntl(descriptors[i], F_SETFL, flags | O_NONBLOCK)) finish(1);
    }
    start(&keys, STDIN_FILENO, peer);
    start(&screen, peer, STDOUT_FILENO);
    dispatch_main();
}
