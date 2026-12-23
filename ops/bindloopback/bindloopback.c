/*
 * bindloopback.c - narrowly scoped macOS DYLD interposer for connect(2).
 *
 * Workaround for the macOS 27.3 non-blocking loopback connect behaviour where
 * the kernel returns EINPROGRESS before assigning an ephemeral local port, so
 * a caller that reads getsockname() right after connect() sees port 0.
 *
 * For an AF_INET/AF_INET6 SOCK_STREAM socket that is currently unbound
 * (getsockname() -> port 0 + wildcard address) and whose destination is
 * loopback (127/8, ::1, or ::ffff:127/8), bind the wildcard address of the same
 * family with port 0 first, then call the real connect() exactly once with the
 * caller's original addr/len.  Everything else is passed through untouched.
 *
 * This file intentionally has no libc stdio/allocator use in the interposed
 * path: all log lines are built in a fixed stack buffer and written with
 * write(2).  All probes fail closed (fall back to the original connect path).
 *
 * Build: ./build.sh  ->  universal arm64 + x86_64 bindloopback.dylib (ad-hoc signed)
 */

#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

/* Opt-in audit log: path to append plain-text decision lines to.  Unset/empty = no logging. */
#define CXBL_LOG_ENV "CX_BINDFIX_LOG"
/* Audit log size cap in bytes (default 1 MiB).  Only whole lines that fit
 * below the cap are appended; once the cap is reached logging stops. */
#define CXBL_LOG_MAX_ENV "CX_BINDFIX_LOG_MAX_BYTES"
#define CXBL_LOG_DEFAULT_MAX_BYTES 1048576ULL
/* TEST-ONLY hook: when set to a non-empty value other than "0", pretend bind() failed with EACCES.
 * It is checked only on the pre-bind path and exists to exercise the bind-failure fallback. */
#define CXBL_TEST_FAIL_BIND_ENV "CX_BINDFIX_TEST_FAIL_BIND"

#define CXBL_LINE_CAP 1024

/* ---------- tiny stack-only string builder (no stdio, no malloc) ---------- */

typedef struct {
    char b[CXBL_LINE_CAP];
    size_t n;
} cxbl_buf;

static void bx_init(cxbl_buf *b) { b->n = 0; }

static void bx_putc(cxbl_buf *b, char c) {
    if (b->n + 1 < sizeof(b->b)) b->b[b->n++] = c;
}

static void bx_puts(cxbl_buf *b, const char *s) {
    while (*s != '\0') bx_putc(b, *s++);
}

static void bx_putu(cxbl_buf *b, unsigned long long v) {
    char t[24];
    size_t n = 0;
    do { t[n++] = (char)('0' + (v % 10)); v /= 10; } while (v != 0);
    while (n > 0) bx_putc(b, t[--n]);
}

static void bx_puti(cxbl_buf *b, long long v) {
    if (v < 0) {
        bx_putc(b, '-');
        bx_putu(b, (unsigned long long)(-(v + 1)) + 1ULL);
    } else {
        bx_putu(b, (unsigned long long)v);
    }
}

/* Darwin's struct sockaddr starts with sa_len, so sa_family is NOT at offset 0.
 * Return -1 unless the caller-supplied length covers the family field itself. */
static int cxbl_sa_family(const struct sockaddr *sa, socklen_t len) {
    if (sa == NULL) return -1;
    if (len < (socklen_t)(offsetof(struct sockaddr, sa_family) + sizeof(sa_family_t))) return -1;
    return (int)sa->sa_family;
}

/* Parse a positive decimal byte count from the environment.  Unset, empty,
 * non-numeric, zero, or overflowing -> default.  Hand-rolled so the interposed
 * path stays stdio-free and does not touch errno. */
static unsigned long long cxbl_env_u64(const char *name, unsigned long long dflt) {
    const char *s = getenv(name);
    unsigned long long v = 0;

    if (s == NULL || s[0] == '\0') return dflt;
    while (*s != '\0') {
        if (*s < '0' || *s > '9') return dflt;
        if (v > (UINT64_MAX - 9ULL) / 10ULL) return dflt;
        v = v * 10ULL + (unsigned long long)(*s - '0');
        s++;
    }
    return (v == 0) ? dflt : v;
}

/* ---------- log field helpers ---------- */

static void cxbl_log_head(cxbl_buf *b, int fd) {
    struct timespec ts;
    uint64_t tid = 0;

    bx_puts(b, "ts_ms=");
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0)
        bx_puti(b, (long long)ts.tv_sec * 1000LL + (long long)(ts.tv_nsec / 1000000L));
    else
        bx_putc(b, '?');
    bx_puts(b, " pid=");
    bx_puti(b, (long long)getpid());
    bx_puts(b, " tid=");
    if (pthread_threadid_np(NULL, &tid) == 0)
        bx_putu(b, (unsigned long long)tid);
    else
        bx_putc(b, '?');
    bx_puts(b, " fd=");
    bx_puti(b, fd);
}

static void cxbl_log_family(cxbl_buf *b, int family) {
    bx_puts(b, " family=");
    switch (family) {
    case AF_INET:  bx_puts(b, "AF_INET"); break;
    case AF_INET6: bx_puts(b, "AF_INET6"); break;
    case AF_UNIX:  bx_puts(b, "AF_UNIX"); break;
    case AF_UNSPEC: bx_puts(b, "AF_UNSPEC"); break;
    default: bx_puti(b, (long long)family); break;
    }
}

static void cxbl_log_socktype(cxbl_buf *b, int t) {
    bx_puts(b, " socktype=");
    switch (t) {
    case SOCK_STREAM: bx_puts(b, "stream"); break;
    case SOCK_DGRAM:  bx_puts(b, "dgram"); break;
    case SOCK_RAW:    bx_puts(b, "raw"); break;
    default: bx_puti(b, (long long)t); break;
    }
}

static void cxbl_log_dst(cxbl_buf *b, const struct sockaddr *sa, socklen_t len) {
    char abuf[INET6_ADDRSTRLEN];
    int family;

    if (sa == NULL) return;
    family = cxbl_sa_family(sa, len);
    if (family == AF_INET && len >= (socklen_t)sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)(const void *)sa;
        if (inet_ntop(AF_INET, &a->sin_addr, abuf, sizeof(abuf)) != NULL) {
            bx_puts(b, " dst=");
            bx_puts(b, abuf);
            bx_putc(b, ':');
            bx_putu(b, (unsigned long long)ntohs(a->sin_port));
        }
    } else if (family == AF_INET6 && len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)(const void *)sa;
        if (inet_ntop(AF_INET6, &a->sin6_addr, abuf, sizeof(abuf)) != NULL) {
            bx_puts(b, " dst=[");
            bx_puts(b, abuf);
            bx_puts(b, "]:");
            bx_putu(b, (unsigned long long)ntohs(a->sin6_port));
        }
    }
}

/* Append one complete line using a single O_APPEND write; flock serialises
 * threads that race on the same log file.  The file is capped at
 * CX_BINDFIX_LOG_MAX_BYTES (default 1 MiB): the size is checked under the lock
 * and a line is appended only if the WHOLE line fits below the cap, so the
 * file never ends with a partial line.  Never touches errno for the caller. */
static void cxbl_log_emit(cxbl_buf *b) {
    const char *path = getenv(CXBL_LOG_ENV);
    int saved_errno = errno;
    int fd;

    if (path == NULL || path[0] == '\0') return;
    bx_putc(b, '\n');

    fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        struct stat st;
        unsigned long long cap = cxbl_env_u64(CXBL_LOG_MAX_ENV, CXBL_LOG_DEFAULT_MAX_BYTES);

        (void)flock(fd, LOCK_EX);
        if (fstat(fd, &st) == 0 && st.st_size >= 0 &&
            (unsigned long long)st.st_size <= cap &&
            (unsigned long long)b->n <= cap - (unsigned long long)st.st_size) {
            off_t start = st.st_size;
            const char *p = b->b;
            size_t rem = b->n;
            while (rem > 0) {
                ssize_t w = write(fd, p, rem);
                if (w > 0) { p += w; rem -= (size_t)w; continue; }
                if (w < 0 && errno == EINTR) continue;
                break;
            }
            if (rem != 0) (void)ftruncate(fd, start);  /* never leave a half line */
        }
        (void)flock(fd, LOCK_UN);
        close(fd);
    }
    errno = saved_errno;
}

static void cxbl_log_skip(int fd, const struct sockaddr *addr, socklen_t len,
                          const char *reason, int socktype, int probe_errno,
                          const char *local) {
    cxbl_buf b;
    bx_init(&b);
    cxbl_log_head(&b, fd);
    cxbl_log_dst(&b, addr, len);
    cxbl_log_family(&b, cxbl_sa_family(addr, len));
    if (socktype >= 0) cxbl_log_socktype(&b, socktype);
    bx_puts(&b, " action=skip reason=");
    bx_puts(&b, reason);
    if (probe_errno != 0) { bx_puts(&b, " probe_errno="); bx_puti(&b, (long long)probe_errno); }
    if (local != NULL) { bx_puts(&b, " local="); bx_puts(&b, local); }
    cxbl_log_emit(&b);
}

static void cxbl_log_prebind(int fd, const struct sockaddr *addr, socklen_t len,
                             int socktype, const char *local) {
    cxbl_buf b;
    bx_init(&b);
    cxbl_log_head(&b, fd);
    cxbl_log_dst(&b, addr, len);
    cxbl_log_family(&b, cxbl_sa_family(addr, len));
    cxbl_log_socktype(&b, socktype);
    bx_puts(&b, " action=prebind local=");
    bx_puts(&b, local);
    cxbl_log_emit(&b);
}

static void cxbl_log_bind_failed(int fd, const struct sockaddr *addr, socklen_t len,
                                 int socktype, int err, int hook) {
    cxbl_buf b;
    bx_init(&b);
    cxbl_log_head(&b, fd);
    cxbl_log_dst(&b, addr, len);
    cxbl_log_family(&b, cxbl_sa_family(addr, len));
    cxbl_log_socktype(&b, socktype);
    bx_puts(&b, " action=bind-failed stage=bind errno=");
    bx_puti(&b, (long long)err);
    if (hook) bx_puts(&b, " trigger=test-hook");
    cxbl_log_emit(&b);
}

static void cxbl_log_result(int fd, const struct sockaddr *addr, socklen_t len,
                            const char *action, int rc, int err) {
    cxbl_buf b;
    bx_init(&b);
    cxbl_log_head(&b, fd);
    cxbl_log_dst(&b, addr, len);
    cxbl_log_family(&b, cxbl_sa_family(addr, len));
    bx_puts(&b, " action=");
    bx_puts(&b, action);
    bx_puts(&b, " rc=");
    bx_puti(&b, (long long)rc);
    bx_puts(&b, " errno=");
    bx_puti(&b, (long long)err);
    cxbl_log_emit(&b);
}

/* ---------- address predicates ---------- */

/* True only for 127.0.0.0/8, ::1, and ::ffff:127.0.0.0/8. */
static int cxbl_is_loopback_dst(int family, const struct sockaddr *addr) {
    if (family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)(const void *)addr;
        return (ntohl(a->sin_addr.s_addr) & 0xff000000u) == 0x7f000000u;
    }
    if (family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)(const void *)addr;
        if (IN6_IS_ADDR_LOOPBACK(&a->sin6_addr)) return 1;
        if (IN6_IS_ADDR_V4MAPPED(&a->sin6_addr)) {
            uint32_t v4;
            memcpy(&v4, &a->sin6_addr.s6_addr[12], sizeof(v4));
            return (ntohl(v4) & 0xff000000u) == 0x7f000000u;
        }
        return 0;
    }
    return 0;
}

/* Render a sockaddr as 'a.b.c.d:port' or '[v6]:port'.  Returns 0 on success. */
static int cxbl_format_sa(const struct sockaddr *sa, socklen_t len, char *out, size_t cap) {
    char abuf[INET6_ADDRSTRLEN];
    cxbl_buf b;
    int family;

    if (sa == NULL) return -1;
    bx_init(&b);
    family = cxbl_sa_family(sa, len);
    if (family == AF_INET && len >= (socklen_t)sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)(const void *)sa;
        if (inet_ntop(AF_INET, &a->sin_addr, abuf, sizeof(abuf)) == NULL) return -1;
        bx_puts(&b, abuf);
        bx_putc(&b, ':');
        bx_putu(&b, (unsigned long long)ntohs(a->sin_port));
    } else if (family == AF_INET6 && len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)(const void *)sa;
        if (inet_ntop(AF_INET6, &a->sin6_addr, abuf, sizeof(abuf)) == NULL) return -1;
        bx_puts(&b, "[");
        bx_puts(&b, abuf);
        bx_puts(&b, "]:");
        bx_putu(&b, (unsigned long long)ntohs(a->sin6_port));
    } else {
        return -1;
    }
    if (b.n + 1 > cap) return -1;
    memcpy(out, b.b, b.n);
    out[b.n] = '\0';
    return 0;
}

/* getsockname() after our successful bind: only used to fill the audit log. */
static void cxbl_get_local_text(int fd, char *out, size_t cap) {
    struct sockaddr_storage ss;
    socklen_t slen = (socklen_t)sizeof(ss);

    memset(&ss, 0, sizeof(ss));
    if (getsockname(fd, (struct sockaddr *)&ss, &slen) == 0 &&
        cxbl_format_sa((const struct sockaddr *)&ss, slen, out, cap) == 0)
        return;
    if (cap > 0) {
        out[0] = '?';
        if (cap > 1) out[1] = '\0';
    }
}

/* ---------- the interposed connect ---------- */

static int cxbl_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    const int entry_errno = errno;
    const char *log_path = getenv(CXBL_LOG_ENV);
    const int log_on = (log_path != NULL && log_path[0] != '\0');
    int family = 0;
    socklen_t need = 0;
    int socktype = -1;
    socklen_t stlen = 0;
    struct sockaddr_storage ss;
    socklen_t sslen = 0;
    char local[96];
    unsigned int local_port = 0;
    int wildcard = 0;
    int bind_rc = 0;
    int bind_errno = 0;
    int fail_hook = 0;
    const char *hook = NULL;
    int rc = 0;
    int rc_errno = 0;

    local[0] = '\0';

    /* ---- filter 1: a usable AF_INET / AF_INET6 destination ---- */
    family = cxbl_sa_family(addr, len);
    if (family < 0) {
        if (log_on) cxbl_log_skip(fd, addr, len, "invalid-address", -1, 0, NULL);
        goto original;
    }
    if (family != AF_INET && family != AF_INET6) {
        if (log_on) cxbl_log_skip(fd, addr, len, "non-ip", -1, 0, NULL);
        goto original;
    }
    need = (family == AF_INET) ? (socklen_t)sizeof(struct sockaddr_in)
                               : (socklen_t)sizeof(struct sockaddr_in6);
    if (len < need) {
        if (log_on) cxbl_log_skip(fd, addr, len, "address-too-short", -1, 0, NULL);
        goto original;
    }

    /* ---- filter 2: destination must be loopback ---- */
    if (!cxbl_is_loopback_dst(family, addr)) {
        if (log_on) cxbl_log_skip(fd, addr, len, "non-loopback", -1, 0, NULL);
        goto original;
    }

    /* ---- filter 3: SO_TYPE must be SOCK_STREAM ---- */
    socktype = 0;
    stlen = (socklen_t)sizeof(socktype);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &socktype, &stlen) != 0) {
        int e = errno;
        if (log_on) cxbl_log_skip(fd, addr, len, "getsockopt-failed", -1, e, NULL);
        goto original;
    }
    if (socktype != SOCK_STREAM) {
        if (log_on) cxbl_log_skip(fd, addr, len, "not-stream", socktype, 0, NULL);
        goto original;
    }

    /* ---- filter 4: socket must currently be unbound ---- */
    memset(&ss, 0, sizeof(ss));
    sslen = (socklen_t)sizeof(ss);
    if (getsockname(fd, (struct sockaddr *)&ss, &sslen) != 0) {
        int e = errno;
        if (log_on) cxbl_log_skip(fd, addr, len, "getsockname-failed", socktype, e, NULL);
        goto original;
    }
    if (sslen < need) {
        if (log_on) cxbl_log_skip(fd, addr, len, "local-address-too-short", socktype, 0, NULL);
        goto original;
    }
    if (cxbl_sa_family((const struct sockaddr *)&ss, sslen) != family) {
        if (log_on) cxbl_log_skip(fd, addr, len, "local-family-mismatch", socktype, 0, NULL);
        goto original;
    }
    if (family == AF_INET) {
        const struct sockaddr_in *l = (const struct sockaddr_in *)(const void *)&ss;
        local_port = (unsigned int)ntohs(l->sin_port);
        wildcard = (l->sin_addr.s_addr == htonl(INADDR_ANY));
    } else {
        const struct sockaddr_in6 *l = (const struct sockaddr_in6 *)(const void *)&ss;
        local_port = (unsigned int)ntohs(l->sin6_port);
        wildcard = IN6_IS_ADDR_UNSPECIFIED(&l->sin6_addr) ? 1 : 0;
    }
    if (cxbl_format_sa((const struct sockaddr *)&ss, sslen, local, sizeof(local)) != 0) {
        if (log_on) cxbl_log_skip(fd, addr, len, "local-unparsed", socktype, 0, NULL);
        goto original;
    }
    if (local_port != 0) {
        if (log_on) cxbl_log_skip(fd, addr, len, "already-bound", socktype, 0, local);
        goto original;
    }
    if (!wildcard) {
        if (log_on) cxbl_log_skip(fd, addr, len, "bound-local-address", socktype, 0, local);
        goto original;
    }

    /* ---- all conditions hold: bind wildcard same-family port 0, then connect exactly once ---- */
    hook = getenv(CXBL_TEST_FAIL_BIND_ENV);
    fail_hook = (hook != NULL && hook[0] != '\0' && strcmp(hook, "0") != 0);

    if (fail_hook) {
        bind_rc = -1;
        bind_errno = EACCES;
    } else if (family == AF_INET) {
        struct sockaddr_in ba;
        memset(&ba, 0, sizeof(ba));
        ba.sin_len = (uint8_t)sizeof(ba);
        ba.sin_family = AF_INET;
        ba.sin_port = 0;
        ba.sin_addr.s_addr = htonl(INADDR_ANY);
        bind_rc = bind(fd, (const struct sockaddr *)&ba, (socklen_t)sizeof(ba));
        bind_errno = (bind_rc == 0) ? 0 : errno;
    } else {
        struct sockaddr_in6 ba;
        memset(&ba, 0, sizeof(ba));
        ba.sin6_len = (uint8_t)sizeof(ba);
        ba.sin6_family = AF_INET6;
        ba.sin6_port = 0;
        ba.sin6_addr = in6addr_any;
        bind_rc = bind(fd, (const struct sockaddr *)&ba, (socklen_t)sizeof(ba));
        bind_errno = (bind_rc == 0) ? 0 : errno;
    }

    if (bind_rc != 0) {
        /* Bind failure is NOT fatal: fall through to the untouched connect path. */
        if (log_on) cxbl_log_bind_failed(fd, addr, len, socktype, bind_errno, fail_hook);
        errno = entry_errno;
        rc = connect(fd, addr, len);
        rc_errno = errno;
        if (log_on) cxbl_log_result(fd, addr, len, "bind-failed-result", rc, rc_errno);
        errno = rc_errno;
        return rc;
    }

    if (log_on) {
        char chosen[96];
        cxbl_get_local_text(fd, chosen, sizeof(chosen));
        cxbl_log_prebind(fd, addr, len, socktype, chosen);
    }

    errno = entry_errno;
    rc = connect(fd, addr, len);
    rc_errno = errno;
    if (log_on) cxbl_log_result(fd, addr, len, "prebind-result", rc, rc_errno);
    errno = rc_errno;
    return rc;

original:
    /* Every probe above is errno-neutral for the caller: restore the entry errno
     * and let the real connect() define both return value and errno. */
    errno = entry_errno;
    return connect(fd, addr, len);
}

/*
 * dyld interposition: the pair below is what makes other images' connect()
 * references resolve to cxbl_connect.  Calls to connect() made from THIS image
 * are not interposed (dyld only interposes references from other images), so
 * cxbl_connect's own connect(...) calls reach libSystem's original connect.
 * That is the standard dyld interposer pattern; tests confirm no recursion.
 */
#define CXBL_DYLD_INTERPOSE(replacement, replacee) \
    __attribute__((used)) static struct { \
        const void *replacement; \
        const void *replacee; \
    } _cxbl_interpose_##replacee __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(uintptr_t)&(replacement), \
        (const void *)(uintptr_t)&(replacee) \
    };

CXBL_DYLD_INTERPOSE(cxbl_connect, connect)
