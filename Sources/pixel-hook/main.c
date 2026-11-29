// pixel-hook: forwards one Claude Code hook payload to a running Pixel Terminal.
//
// Contract (Claude must never be slowed down or disturbed by this helper):
//   - PIXELTERM_SOCK or PIXELTERM_PANE unset  -> exit 0 immediately.
//   - never writes to stdout/stderr, always exits 0.
//   - every step is bounded by a 1 s alarm.
// Message (one per connection, framed by EOF):
//   {"v":1,"pane":"<id>","pid":<claude pid or 0>,"hook":<raw hook JSON>}
// A payload over MAX_PAYLOAD is replaced by "hook":null plus "hook_head":"<escaped prefix>".

#include <errno.h>
#include <libproc.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define MAX_PAYLOAD (8 * 1024 * 1024)
#define HEAD_BYTES (16 * 1024)

static void on_alarm(int sig) { (void)sig; _exit(0); }

static pid_t parent_of(pid_t p) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &info, sizeof info) != (int)sizeof info) return 0;
    return (pid_t)info.pbi_ppid;
}

static int is_claude(pid_t p) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(p, path, sizeof path) <= 0) return 0;
    if (strstr(path, "/claude/versions/")) return 1;  // native installer: binary named after its version
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    return strcmp(base, "claude") == 0 || strcmp(base, "node") == 0;
}

// The hook may be spawned through a shell; walk a few levels up to find claude.
static pid_t find_claude(void) {
    const char *mock = getenv("PIXELTERM_HOOK_PID");  // scripts/mock-events.sh only
    if (mock && *mock) return (pid_t)atoi(mock);
    pid_t p = getppid();
    for (int i = 0; i < 5 && p > 1; i++) {
        if (is_claude(p)) return p;
        p = parent_of(p);
    }
    return 0;
}

typedef struct { char *buf; size_t len, cap; } sbuf;

static int sb_put(sbuf *s, const char *d, size_t n) {
    if (s->len + n > s->cap) {
        size_t cap = s->cap ? s->cap : 4096;
        while (cap < s->len + n) cap *= 2;
        char *nb = realloc(s->buf, cap);
        if (!nb) return -1;
        s->buf = nb; s->cap = cap;
    }
    memcpy(s->buf + s->len, d, n);
    s->len += n;
    return 0;
}

static void sb_str(sbuf *s, const char *d, size_t n) {  // JSON string literal
    sb_put(s, "\"", 1);
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)d[i];
        if (c == '"' || c == '\\') { char e[2] = {'\\', (char)c}; sb_put(s, e, 2); }
        else if (c < 0x20) { char e[8]; snprintf(e, sizeof e, "\\u%04x", c); sb_put(s, e, 6); }
        else sb_put(s, (const char *)&c, 1);
    }
    sb_put(s, "\"", 1);
}

static int looks_like_object(const sbuf *s) {
    for (size_t i = 0; i < s->len; i++) {
        char c = s->buf[i];
        if (c == ' ' || c == '\n' || c == '\r' || c == '\t') continue;
        return c == '{';
    }
    return 0;
}

int main(void) {
    const char *sock = getenv("PIXELTERM_SOCK");
    const char *pane = getenv("PIXELTERM_PANE");
    if (!sock || !*sock || !pane || !*pane) return 0;
    if (strlen(sock) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return 0;

    signal(SIGALRM, on_alarm);
    signal(SIGPIPE, SIG_IGN);
    alarm(1);

    sbuf in = {0};
    int truncated = 0;
    char chunk[65536];
    for (;;) {
        ssize_t n = read(0, chunk, sizeof chunk);
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (n == 0) break;
        if (truncated) continue;  // keep draining so the writer never sees EPIPE
        if (in.len + (size_t)n > MAX_PAYLOAD) {
            size_t room = MAX_PAYLOAD - in.len;
            sb_put(&in, chunk, room);
            truncated = 1;
            continue;
        }
        if (sb_put(&in, chunk, (size_t)n) < 0) truncated = 1;
    }

    sbuf out = {0};
    char num[32];
    sb_put(&out, "{\"v\":1,\"pane\":", 14);
    sb_str(&out, pane, strlen(pane));
    snprintf(num, sizeof num, ",\"pid\":%d", (int)find_claude());
    sb_put(&out, num, strlen(num));
    if (!truncated && looks_like_object(&in)) {
        sb_put(&out, ",\"hook\":", 8);
        sb_put(&out, in.buf, in.len);
    } else {
        sb_put(&out, ",\"hook\":null,\"hook_head\":", 25);
        sb_str(&out, in.buf ? in.buf : "", in.len < HEAD_BYTES ? in.len : HEAD_BYTES);
    }
    sb_put(&out, "}\n", 2);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock, sizeof addr.sun_path - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) return 0;
    size_t off = 0;
    while (off < out.len) {
        ssize_t n = write(fd, out.buf + off, out.len - off);
        if (n < 0) { if (errno == EINTR) continue; break; }
        off += (size_t)n;
    }
    close(fd);
    return 0;
}
