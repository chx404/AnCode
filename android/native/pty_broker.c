/* SPDX-License-Identifier: MIT */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

/* Local pipe protocol, frame = type:u8 + length:u32be + body. */
enum { HEADER = 5, MAX_BODY = 16384, TICK_MS = 50, DRAIN_MS = 400, STOP_MS = 1000 };
struct frame { unsigned char data[HEADER + MAX_BODY]; size_t used, need; };
static const int stop_signals[] = {SIGTERM, SIGINT, SIGHUP};
static volatile sig_atomic_t stop_requested;
static void request_stop(int signo) { (void)signo; stop_requested = 1; }

static uint32_t read32(const unsigned char *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static uint16_t read16(const unsigned char *p) { return (uint16_t)((unsigned)p[0] << 8 | p[1]); }
static void put32(unsigned char *p, uint32_t v) {
    p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16);
    p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v;
}
static void prepare(struct frame *f, unsigned char kind, size_t n) {
    f->data[0] = kind; put32(f->data + 1, (uint32_t)n); f->need = HEADER + n; f->used = 0;
}
static int nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags < 0 ? -1 : fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}
static bool retry(void) { return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK; }
static int64_t ms(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) < 0) abort();
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
static int dimension(const char *s) {
    char *rest = NULL;
    for (const char *p = s; *p; ++p) if (*p < '0' || *p > '9') return -1;
    long n = strtol(s, &rest, 10);
    return rest != s && !*rest && n > 0 && n <= 65535 ? (int)n : -1;
}
static int window(int fd, uint16_t rows, uint16_t cols) {
    const struct winsize size = { .ws_row = rows, .ws_col = cols };
    return ioctl(fd, TIOCSWINSZ, &size);
}
static void notify_child(int master, pid_t child, bool leader_alive, int sig) {
    const pid_t fg = tcgetpgrp(master);
    if (fg > 1 && fg != child) (void)kill(-fg, sig);
    (void)kill(-child, sig);
    if (leader_alive) (void)kill(child, sig); /* Also covers the pre-setsid race. */
}
static int setup_child(int slave, int master, char **cmd) {
    close(master);
    for (size_t i = 0; i < sizeof(stop_signals) / sizeof(*stop_signals); ++i)
        if (signal(stop_signals[i], SIG_DFL) == SIG_ERR) return 126;
    if (setsid() < 0 || ioctl(slave, TIOCSCTTY, 0) < 0) {
        static const char msg[] = "orca-pty: controlling terminal setup failed\n";
        const ssize_t ignored = write(slave, msg, sizeof(msg) - 1);
        (void)ignored;
        return 126;
    }
    if (signal(SIGPIPE, SIG_DFL) == SIG_ERR) return 126;
    for (int fd = 0; fd <= 2; ++fd) if (dup2(slave, fd) < 0) return 126;
    close(slave);
    execvp(cmd[0], cmd);
    const int missing = errno == ENOENT;
    static const char msg[] = "orca-pty: exec failed\n";
    const ssize_t ignored = write(STDERR_FILENO, msg, sizeof(msg) - 1);
    (void)ignored;
    return missing ? 127 : 126;
}
static int relay(int master, pid_t child) {
    struct frame in = { .need = HEADER }, out = {0};
    size_t input_offset = HEADER;
    bool tty_open = true, exited = false, exit_frame = false, killed = false, malformed = false, client_gone = false;
    int64_t stop_at = 0, drain_until = 0;
    int status = 0;
    for (;;) {
        if (!exited) {
            const pid_t waited = waitpid(child, &status, WNOHANG);
            if (waited == child || (waited < 0 && errno != EINTR)) {
                if (waited < 0) status = 125 << 8;
                exited = true;
                drain_until = ms() + DRAIN_MS;
            }
        }
        if (!stop_at && (stop_requested || (!tty_open && !exited))) {
            notify_child(master, child, !exited, SIGTERM);
            stop_at = ms() + STOP_MS;
        }
        if (stop_at && !killed && ms() >= stop_at) {
            notify_child(master, child, !exited, SIGKILL);
            killed = true;
        }
        if (exited && client_gone && (!stop_at || killed)) return 125;
        if (exited && ms() >= drain_until) tty_open = false;
        if (exited && !tty_open && out.need == 0 && (!stop_at || killed)) {
            if (client_gone) return 125;
            if (malformed) {
                static const char message[] = "invalid PTY input frame";
                prepare(&out, 'E', sizeof(message) - 1);
                memcpy(out.data + HEADER, message, sizeof(message) - 1);
                malformed = false;
            } else {
                unsigned code = WIFEXITED(status) ? (unsigned)WEXITSTATUS(status) : (unsigned)(128 + WTERMSIG(status));
                prepare(&out, 'X', 4);
                put32(out.data + HEADER, code);
                exit_frame = true;
            }
        }
        const bool write_tty = tty_open && !stop_at && !exited && in.used == in.need && in.need > HEADER && in.data[0] == 'I';
        struct pollfd fds[] = {
            { .fd = !stop_at && !exited ? STDIN_FILENO : -1, .events = write_tty ? 0 : POLLIN },
            { .fd = !client_gone ? STDOUT_FILENO : -1, .events = out.need ? POLLOUT : 0 },
            { .fd = tty_open && (out.need == 0 || write_tty) ? master : -1,
              .events = (short)((out.need == 0 ? POLLIN : 0) | (write_tty && !stop_at && !exited ? POLLOUT : 0)) },
        };
        int rc = poll(fds, sizeof(fds) / sizeof(*fds), TICK_MS);
        if (rc < 0 && errno == EINTR) continue;
        if (rc < 0 || (fds[1].revents & (POLLERR | POLLHUP | POLLNVAL))) {
            client_gone = true;
            out.need = 0;
            if (!stop_at) { notify_child(master, child, !exited, SIGTERM); stop_at = ms() + STOP_MS; }
            continue;
        }
        /* Treat the input pipe's disappearance as a request for shutdown even
           when PTY input is backed up. The output can still be drained. */
        if (fds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) {
            const ssize_t n = read(STDIN_FILENO, in.data + in.used, in.need - in.used);
            bool stop = false;
            if (n > 0) {
                in.used += (size_t)n;
                if (in.used == HEADER && in.need == HEADER) {
                    const uint32_t len = read32(in.data + 1);
                    const int kind = in.data[0];
                    if ((kind == 'I' && len > 0 && len <= MAX_BODY) || (kind == 'R' && len == 4)) in.need += len;
                    else if (kind == 'Q' && len == 0) stop = true;
                    else { malformed = true; stop = true; }
                } else if (in.used == in.need && in.data[0] == 'R') {
                    uint16_t rows = read16(in.data + HEADER), cols = read16(in.data + HEADER + 2);
                    if (!rows || !cols) { malformed = true; stop = true; }
                    else if (tty_open) (void)window(master, rows, cols);
                    in.used = 0; in.need = HEADER;
                }
            } else if (n == 0 || !retry()) { malformed = in.used != 0; stop = true; }
            if (stop) { notify_child(master, child, true, SIGTERM); stop_at = ms() + STOP_MS; }
        }
        if (write_tty && (fds[2].revents & POLLOUT)) {
            const ssize_t n = write(master, in.data + input_offset, in.need - input_offset);
            if (n > 0) {
                input_offset += (size_t)n;
                if (input_offset == in.need) { in.used = 0; in.need = HEADER; input_offset = HEADER; }
            } else if (n < 0 && !retry()) tty_open = false;
        }
        if (tty_open && !out.need && (fds[2].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            const ssize_t n = read(master, out.data + HEADER, MAX_BODY);
            if (n > 0) prepare(&out, 'O', (size_t)n);
            else if (n == 0 || !retry()) tty_open = false; /* Linux returns EIO on slave hangup. */
        }
        if (!tty_open) { in.used = 0; in.need = HEADER; input_offset = HEADER; }
        if (out.need && (fds[1].revents & POLLOUT)) {
            const ssize_t n = write(STDOUT_FILENO, out.data + out.used, out.need - out.used);
            if (n > 0) {
                out.used += (size_t)n;
                if (out.used == out.need) {
                    if (exit_frame) return 0;
                    out.need = 0;
                }
            } else if (n < 0 && !retry()) {
                client_gone = true; out.need = 0;
                if (!stop_at) { notify_child(master, child, !exited, SIGTERM); stop_at = ms() + STOP_MS; }
            }
        }
    }
}

int main(int argc, char **argv) {
    if (argc < 5 || strcmp(argv[3], "--") != 0 || dimension(argv[1]) < 0 || dimension(argv[2]) < 0) {
        fputs("usage: pty-broker ROWS COLS -- PROGRAM [ARG...]\n", stderr);
        return 2;
    }
    if (signal(SIGPIPE, SIG_IGN) == SIG_ERR || nonblock(STDIN_FILENO) < 0 || nonblock(STDOUT_FILENO) < 0) { perror("pty-broker pipe setup"); return 125; }
    const struct sigaction action = { .sa_handler = request_stop };
    for (size_t i = 0; i < sizeof(stop_signals) / sizeof(*stop_signals); ++i) {
        if (sigaction(stop_signals[i], &action, NULL) < 0) { perror("pty-broker signals"); return 125; }
    }
    const int master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    char name[128];
    if (master < 0 || grantpt(master) < 0 || unlockpt(master) < 0 || ptsname_r(master, name, sizeof(name)) != 0) { perror("pty-broker open PTY"); return 125; }
    const int slave = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave < 0 || nonblock(master) < 0 || window(master, (uint16_t)dimension(argv[1]), (uint16_t)dimension(argv[2])) < 0) { perror("pty-broker PTY setup"); return 125; }
    const pid_t pid = fork();
    if (pid < 0) { perror("pty-broker fork"); return 125; }
    if (!pid) _exit(setup_child(slave, master, argv + 4));
    close(slave);
    const int result = relay(master, pid);
    close(master);
    return result;
}
