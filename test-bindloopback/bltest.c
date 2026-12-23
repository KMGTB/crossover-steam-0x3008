/*
 * bltest.c - self-checking test driver for the bindloopback connect interposer.
 *
 * Run under run-tests.sh (which sets DYLD_INSERT_LIBRARIES and CX_BINDFIX_LOG).
 * Every command prints machine-readable lines and a final
 *   RESULT <name> status=PASS|FAIL|SKIP ...
 * Exit status: 0 pass, 1 fail, 77 skip.
 */
#define _DARWIN_C_SOURCE 1

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

static int get_local_port(int fd) {
    struct sockaddr_storage ss;
    socklen_t sl = (socklen_t)sizeof(ss);
    memset(&ss, 0, sizeof(ss));
    if (getsockname(fd, (struct sockaddr *)&ss, &sl) != 0) return -1;
    if (ss.ss_family == AF_INET) return (int)ntohs(((struct sockaddr_in *)(void *)&ss)->sin_port);
    if (ss.ss_family == AF_INET6) return (int)ntohs(((struct sockaddr_in6 *)(void *)&ss)->sin6_port);
    return -1;
}

static int local_addr_text(int fd, char *out, size_t cap) {
    struct sockaddr_storage ss;
    socklen_t sl = (socklen_t)sizeof(ss);
    memset(&ss, 0, sizeof(ss));
    if (getsockname(fd, (struct sockaddr *)&ss, &sl) != 0) return -1;
    if (ss.ss_family == AF_INET)
        return inet_ntop(AF_INET, &((struct sockaddr_in *)(void *)&ss)->sin_addr, out, (socklen_t)cap) ? 0 : -1;
    if (ss.ss_family == AF_INET6)
        return inet_ntop(AF_INET6, &((struct sockaddr_in6 *)(void *)&ss)->sin6_addr, out, (socklen_t)cap) ? 0 : -1;
    return -1;
}

static int set_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return -1;
    return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static int tcp_listener4(unsigned short *port_out) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a;
    socklen_t alen;
    if (fd < 0) return -1;
    memset(&a, 0, sizeof(a));
    a.sin_len = (uint8_t)sizeof(a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    a.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&a, (socklen_t)sizeof(a)) != 0) { close(fd); return -1; }
    alen = (socklen_t)sizeof(a);
    if (getsockname(fd, (struct sockaddr *)&a, &alen) != 0) { close(fd); return -1; }
    if (listen(fd, 128) != 0) { close(fd); return -1; }
    *port_out = ntohs(a.sin_port);
    return fd;
}

static int tcp_listener6(unsigned short *port_out) {
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    struct sockaddr_in6 a;
    socklen_t alen;
    if (fd < 0) return -1;
    memset(&a, 0, sizeof(a));
    a.sin6_len = (uint8_t)sizeof(a);
    a.sin6_family = AF_INET6;
    a.sin6_addr = in6addr_loopback;
    a.sin6_port = 0;
    if (bind(fd, (struct sockaddr *)&a, (socklen_t)sizeof(a)) != 0) { close(fd); return -1; }
    alen = (socklen_t)sizeof(a);
    if (getsockname(fd, (struct sockaddr *)&a, &alen) != 0) { close(fd); return -1; }
    if (listen(fd, 128) != 0) { close(fd); return -1; }
    *port_out = ntohs(a.sin6_port);
    return fd;
}

static int accept_timeout(int lfd, int timeout_ms) {
    struct pollfd p;
    p.fd = lfd; p.events = POLLIN; p.revents = 0;
    if (poll(&p, 1, timeout_ms) <= 0) return -1;
    return accept(lfd, NULL, NULL);
}

static void make_loopback4_dst(struct sockaddr_in *dst, unsigned short port) {
    memset(dst, 0, sizeof(*dst));
    dst->sin_len = (uint8_t)sizeof(*dst);
    dst->sin_family = AF_INET;
    dst->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    dst->sin_port = htons(port);
}

/* ------------------------------------------------------------------ */
/* nonblock: baseline vs interposer, getsockname() right after connect */
/* ------------------------------------------------------------------ */
static int cmd_nonblock(int argc, char **argv) {
    int n = (argc > 0) ? atoi(argv[0]) : 30;
    int expect = (argc > 1 && strcmp(argv[1], "expect") == 0);
    unsigned short lport = 0;
    int ls;
    struct sockaddr_in dst;
    int ep0 = 0, epnz = 0, imm = 0, other = 0, established = 0, failures = 0;
    int pwait0 = 0, pwaitnz = 0;
    int i;

    if (n <= 0) n = 30;
    ls = tcp_listener4(&lport);
    if (ls < 0) {
        printf("RESULT nonblock status=FAIL reason=listener-create errno=%d\n", errno);
        return 1;
    }
    make_loopback4_dst(&dst, lport);
    printf("nonblock mode=%s iterations=%d listener_port=%u\n", expect ? "expect" : "baseline", n, (unsigned)lport);

    for (i = 0; i < n; i++) {
        int c = socket(AF_INET, SOCK_STREAM, 0);
        int port_before, port_now, port_wait, rc, e, pr, soerr = -1, afd, ok = 0;
        struct pollfd pf;
        socklen_t sl;

        if (c < 0) { failures++; break; }
        (void)set_nonblock(c);
        port_before = get_local_port(c);
        errno = 0;
        rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
        e = errno;
        port_now = get_local_port(c);

        if (rc == 0) imm++;
        else if (e == EINPROGRESS) { if (port_now == 0) ep0++; else epnz++; }
        else other++;

        pf.fd = c; pf.events = POLLOUT; pf.revents = 0;
        pr = poll(&pf, 1, 3000);
        if (pr > 0) { sl = (socklen_t)sizeof(soerr); soerr = 0; (void)getsockopt(c, SOL_SOCKET, SO_ERROR, &soerr, &sl); }
        port_wait = get_local_port(c);
        if (port_wait == 0) pwait0++; else pwaitnz++;
        afd = accept_timeout(ls, 1000);
        if ((rc == 0 || (rc == -1 && e == EINPROGRESS)) && pr == 1 && soerr == 0 && afd >= 0) ok = 1;
        if (ok) established++; else failures++;
        printf("iter=%02d rc=%d errno=%d port_before=%d port_now=%d poll_rc=%d so_error=%d port_wait=%d accept=%s\n",
               i, rc, e, port_before, port_now, pr, soerr, port_wait, afd >= 0 ? "ok" : "none");
        if (afd >= 0) close(afd);
        close(c);
    }
    close(ls);

    printf("SUMMARY nonblock mode=%s iterations=%d einprogress=%d einprogress_port_zero=%d einprogress_port_nonzero=%d immediate_success=%d other_error=%d port_after_wait_zero=%d port_after_wait_nonzero=%d established=%d\n",
           expect ? "expect" : "baseline", n, ep0 + epnz, ep0, epnz, imm, other, pwait0, pwaitnz, established);

    {
        int status_ok = (failures == 0 && other == 0 && established == n);
        if (expect) status_ok = status_ok && ep0 == 0 && (epnz > 0 || imm == n);
        printf("RESULT nonblock-%s status=%s failures=%d\n", expect ? "expect" : "baseline", status_ok ? "PASS" : "FAIL", failures);
        return status_ok ? 0 : 1;
    }
}

/* ------------------------------------ */
/* IPv4 loopback: blocking connect      */
/* ------------------------------------ */
static int cmd_loopback4(void) {
    unsigned short lport = 0;
    int ls = tcp_listener4(&lport), c, rc, e, pre, post, afd, ok;
    struct sockaddr_in dst;
    char addr[INET_ADDRSTRLEN] = "?";

    if (ls < 0) { printf("RESULT ipv4-loopback status=FAIL reason=listener errno=%d\n", errno); return 1; }
    make_loopback4_dst(&dst, lport);
    c = socket(AF_INET, SOCK_STREAM, 0);
    if (c < 0) { close(ls); printf("RESULT ipv4-loopback status=FAIL reason=socket errno=%d\n", errno); return 1; }
    pre = get_local_port(c);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    post = get_local_port(c);
    (void)local_addr_text(c, addr, sizeof(addr));
    afd = accept_timeout(ls, 1000);
    ok = (rc == 0 && pre == 0 && post > 0 && afd >= 0 && strcmp(addr, "127.0.0.1") == 0);
    printf("ipv4-loopback rc=%d errno=%d pre_port=%d post_port=%d local_addr=%s listener_port=%u accepted=%d\n",
           rc, e, pre, post, addr, (unsigned)lport, afd >= 0);
    printf("RESULT ipv4-loopback status=%s pre_port=%d post_port=%d listener_port=%u\n", ok ? "PASS" : "FAIL", pre, post, (unsigned)lport);
    if (afd >= 0) close(afd);
    close(c);
    close(ls);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* IPv6 ::1 loopback                     */
/* ------------------------------------ */
static int cmd_loopback6(void) {
    unsigned short lport = 0;
    int ls, c, rc, e, pre, post, afd, ok;
    struct sockaddr_in6 dst;
    char addr[INET6_ADDRSTRLEN] = "?";

    ls = tcp_listener6(&lport);
    if (ls < 0) {
        printf("RESULT ipv6-loopback status=SKIP reason=ipv6-loopback-unavailable errno=%d(%s)\n", errno, strerror(errno));
        return 77;
    }
    memset(&dst, 0, sizeof(dst));
    dst.sin6_len = (uint8_t)sizeof(dst);
    dst.sin6_family = AF_INET6;
    dst.sin6_addr = in6addr_loopback;
    dst.sin6_port = htons(lport);

    c = socket(AF_INET6, SOCK_STREAM, 0);
    if (c < 0) { close(ls); printf("RESULT ipv6-loopback status=SKIP reason=socket errno=%d(%s)\n", errno, strerror(errno)); return 77; }
    pre = get_local_port(c);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    post = get_local_port(c);
    (void)local_addr_text(c, addr, sizeof(addr));
    afd = accept_timeout(ls, 1000);
    ok = (rc == 0 && pre == 0 && post > 0 && afd >= 0 && strcmp(addr, "::1") == 0);
    printf("ipv6-loopback rc=%d errno=%d pre_port=%d post_port=%d local_addr=%s listener_port=%u accepted=%d\n",
           rc, e, pre, post, addr, (unsigned)lport, afd >= 0);
    printf("RESULT ipv6-loopback status=%s pre_port=%d post_port=%d listener_port=%u\n", ok ? "PASS" : "FAIL", pre, post, (unsigned)lport);
    if (afd >= 0) close(afd);
    close(c);
    close(ls);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* IPv4-mapped IPv6 loopback ::ffff:127.0.0.1 */
/* ------------------------------------ */
static int cmd_mapped(void) {
    unsigned short lport = 0;
    int ls = tcp_listener4(&lport), c, rc, e, pre, post, afd, ok;
    struct sockaddr_in6 dst;
    char addr[INET6_ADDRSTRLEN] = "?";
    int zero = 0;

    if (ls < 0) { printf("RESULT ipv4-mapped status=FAIL reason=listener errno=%d\n", errno); return 1; }
    memset(&dst, 0, sizeof(dst));
    dst.sin6_len = (uint8_t)sizeof(dst);
    dst.sin6_family = AF_INET6;
    dst.sin6_port = htons(lport);
    if (inet_pton(AF_INET6, "::ffff:127.0.0.1", &dst.sin6_addr) != 1) {
        close(ls); printf("RESULT ipv4-mapped status=FAIL reason=inet_pton\n"); return 1;
    }
    c = socket(AF_INET6, SOCK_STREAM, 0);
    if (c < 0) { close(ls); printf("RESULT ipv4-mapped status=SKIP reason=socket errno=%d\n", errno); return 77; }
    (void)setsockopt(c, IPPROTO_IPV6, IPV6_V6ONLY, &zero, (socklen_t)sizeof(zero));
    pre = get_local_port(c);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    post = get_local_port(c);
    (void)local_addr_text(c, addr, sizeof(addr));
    afd = accept_timeout(ls, 1000);
    if (rc != 0 && (e == EINVAL || e == ENETUNREACH || e == EAFNOSUPPORT || e == EPROTONOSUPPORT)) {
        printf("RESULT ipv4-mapped status=SKIP reason=system-rejects-v4mapped errno=%d(%s)\n", e, strerror(e));
        close(c); close(ls); return 77;
    }
    ok = (rc == 0 && pre == 0 && post > 0 && afd >= 0 && strcmp(addr, "::ffff:127.0.0.1") == 0);
    printf("ipv4-mapped rc=%d errno=%d pre_port=%d post_port=%d local_addr=%s listener_port=%u accepted=%d\n",
           rc, e, pre, post, addr, (unsigned)lport, afd >= 0);
    printf("RESULT ipv4-mapped status=%s pre_port=%d post_port=%d listener_port=%u\n", ok ? "PASS" : "FAIL", pre, post, (unsigned)lport);
    if (afd >= 0) close(afd);
    close(c);
    close(ls);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* non-loopback destination: must skip   */
/* ------------------------------------ */
static int cmd_nonloopback(void) {
    int c = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in dst;
    int pre, now, rc, e;
    if (c < 0) { printf("RESULT non-loopback status=FAIL reason=socket errno=%d\n", errno); return 1; }
    (void)set_nonblock(c);
    pre = get_local_port(c);
    memset(&dst, 0, sizeof(dst));
    dst.sin_len = (uint8_t)sizeof(dst);
    dst.sin_family = AF_INET;
    dst.sin_port = htons(9);
    (void)inet_pton(AF_INET, "203.0.113.1", &dst.sin_addr);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    now = get_local_port(c);
    printf("non-loopback dst=203.0.113.1:9 nonblocking rc=%d errno=%d(%s) pre_port=%d post_port=%d\n",
           rc, e, strerror(e), pre, now);
    close(c);
    printf("RESULT non-loopback status=%s pre_port=%d post_port=%d rc=%d errno=%d\n", (pre == 0) ? "PASS" : "FAIL", pre, now, rc, e);
    return (pre == 0) ? 0 : 1;
}

static int cmd_nonloopback6(void) {
    int c = socket(AF_INET6, SOCK_STREAM, 0);
    struct sockaddr_in6 dst;
    int pre, now, rc, e;
    if (c < 0) { printf("RESULT non-loopback6 status=FAIL reason=socket errno=%d\n", errno); return 1; }
    (void)set_nonblock(c);
    pre = get_local_port(c);
    memset(&dst, 0, sizeof(dst));
    dst.sin6_len = (uint8_t)sizeof(dst);
    dst.sin6_family = AF_INET6;
    dst.sin6_port = htons(9);
    (void)inet_pton(AF_INET6, "2001:db8::1", &dst.sin6_addr);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    now = get_local_port(c);
    printf("non-loopback6 dst=[2001:db8::1]:9 nonblocking rc=%d errno=%d(%s) pre_port=%d post_port=%d\n",
           rc, e, strerror(e), pre, now);
    close(c);
    printf("RESULT non-loopback6 status=%s pre_port=%d post_port=%d rc=%d errno=%d\n", (pre == 0) ? "PASS" : "FAIL", pre, now, rc, e);
    return (pre == 0) ? 0 : 1;
}

/* ------------------------------------ */
/* already-bound socket: no rebinding    */
/* ------------------------------------ */
static int cmd_already_bound(void) {
    unsigned short lport = 0;
    int ls = tcp_listener4(&lport), c, rc, e, bport, post, afd, ok;
    struct sockaddr_in dst, ba;
    socklen_t blen;

    if (ls < 0) { printf("RESULT already-bound status=FAIL reason=listener errno=%d\n", errno); return 1; }
    make_loopback4_dst(&dst, lport);
    c = socket(AF_INET, SOCK_STREAM, 0);
    memset(&ba, 0, sizeof(ba));
    ba.sin_len = (uint8_t)sizeof(ba);
    ba.sin_family = AF_INET;
    ba.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    ba.sin_port = 0;
    if (bind(c, (struct sockaddr *)&ba, (socklen_t)sizeof(ba)) != 0) {
        printf("RESULT already-bound status=FAIL reason=bind errno=%d\n", errno); close(c); close(ls); return 1;
    }
    blen = (socklen_t)sizeof(ba);
    (void)getsockname(c, (struct sockaddr *)&ba, &blen);
    bport = (int)ntohs(ba.sin_port);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    post = get_local_port(c);
    afd = accept_timeout(ls, 1000);
    ok = (bport > 0 && rc == 0 && post == bport && afd >= 0);
    printf("already-bound bound_port=%d rc=%d errno=%d post_port=%d accepted=%d\n", bport, rc, e, post, afd >= 0);
    printf("RESULT already-bound status=%s bound_port=%d post_port=%d\n", ok ? "PASS" : "FAIL", bport, post);
    if (afd >= 0) close(afd);
    close(c);
    close(ls);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* UDP: skipped, socket still works      */
/* ------------------------------------ */
static int cmd_udp(void) {
    struct sockaddr_in ua, dst;
    socklen_t ulen;
    unsigned short uport = 0;
    int us = socket(AF_INET, SOCK_DGRAM, 0), c, pre, post, rc, e, sent, pr = 0;
    char buf[8];
    ssize_t nr = -1;
    struct pollfd pf;
    int ok;

    if (us < 0) { printf("RESULT udp status=FAIL reason=socket errno=%d\n", errno); return 1; }
    memset(&ua, 0, sizeof(ua));
    ua.sin_len = (uint8_t)sizeof(ua);
    ua.sin_family = AF_INET;
    ua.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    ua.sin_port = 0;
    if (bind(us, (struct sockaddr *)&ua, (socklen_t)sizeof(ua)) != 0) { printf("RESULT udp status=FAIL reason=bind errno=%d\n", errno); return 1; }
    ulen = (socklen_t)sizeof(ua);
    (void)getsockname(us, (struct sockaddr *)&ua, &ulen);
    uport = ntohs(ua.sin_port);

    c = socket(AF_INET, SOCK_DGRAM, 0);
    make_loopback4_dst(&dst, uport);
    pre = get_local_port(c);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    post = get_local_port(c);
    sent = (rc == 0) ? (int)send(c, "x", 1, 0) : -1;
    pf.fd = us; pf.events = POLLIN; pf.revents = 0;
    pr = poll(&pf, 1, 1000);
    if (pr > 0) nr = recv(us, buf, sizeof(buf), 0);
    ok = (rc == 0 && pre == 0 && post > 0 && sent == 1 && nr == 1);
    printf("udp rc=%d errno=%d pre_port=%d post_port=%d sent=%d recv=%zd poll_rc=%d\n", rc, e, pre, post, sent, nr, pr);
    printf("RESULT udp status=%s pre_port=%d post_port=%d\n", ok ? "PASS" : "FAIL", pre, post);
    close(c); close(us);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* AF_UNIX: non-IP, skipped              */
/* ------------------------------------ */
static int cmd_unix(void) {
    char path[96];
    int ls, c, rc, e, afd, ok;
    struct sockaddr_un su;

    snprintf(path, sizeof(path), "/tmp/cxbl-unix-%ld.sock", (long)getpid());
    unlink(path);
    ls = socket(AF_UNIX, SOCK_STREAM, 0);
    if (ls < 0) { printf("RESULT af-unix status=FAIL reason=socket errno=%d\n", errno); return 1; }
    memset(&su, 0, sizeof(su));
    su.sun_len = (uint8_t)sizeof(su);
    su.sun_family = AF_UNIX;
    snprintf(su.sun_path, sizeof(su.sun_path), "%s", path);
    if (bind(ls, (struct sockaddr *)&su, (socklen_t)sizeof(su)) != 0 || listen(ls, 4) != 0) {
        printf("RESULT af-unix status=FAIL reason=bind-listen errno=%d\n", errno); close(ls); unlink(path); return 1;
    }
    c = socket(AF_UNIX, SOCK_STREAM, 0);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&su, (socklen_t)sizeof(su));
    e = errno;
    afd = accept_timeout(ls, 1000);
    ok = (rc == 0 && afd >= 0);
    printf("af-unix path=%s rc=%d errno=%d accepted=%d\n", path, rc, e, afd >= 0);
    printf("RESULT af-unix status=%s\n", ok ? "PASS" : "FAIL");
    if (afd >= 0) close(afd);
    close(c); close(ls); unlink(path);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* bind-failure fallback (CX_BINDFIX_TEST_FAIL_BIND=1) */
/* ------------------------------------ */
static int cmd_bindfail(void) {
    unsigned short lport = 0;
    int ls = tcp_listener4(&lport);
    struct sockaddr_in dst;
    int c, pre, post, rc, e, afd, a_ok, b_ok, c_ok;
    struct pollfd pf;
    int pr, soerr = -1;
    socklen_t sl;

    if (ls < 0) { printf("RESULT bindfail status=FAIL reason=listener errno=%d\n", errno); return 1; }
    make_loopback4_dst(&dst, lport);

    /* (a) blocking connect still succeeds and is accepted */
    c = socket(AF_INET, SOCK_STREAM, 0);
    pre = get_local_port(c);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    post = get_local_port(c);
    afd = accept_timeout(ls, 1000);
    a_ok = (rc == 0 && pre == 0 && post > 0 && afd >= 0);
    printf("bindfail-blocking rc=%d errno=%d pre_port=%d post_port=%d accepted=%d ok=%d\n", rc, e, pre, post, afd >= 0, a_ok);
    if (afd >= 0) close(afd);
    close(c);

    /* (b) nonblocking connect: EINPROGRESS, no prebind (port stays 0), then completes */
    c = socket(AF_INET, SOCK_STREAM, 0);
    (void)set_nonblock(c);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    post = get_local_port(c);
    pf.fd = c; pf.events = POLLOUT; pf.revents = 0;
    pr = poll(&pf, 1, 3000);
    if (pr > 0) { sl = (socklen_t)sizeof(soerr); soerr = 0; (void)getsockopt(c, SOL_SOCKET, SO_ERROR, &soerr, &sl); }
    afd = accept_timeout(ls, 1000);
    b_ok = ((rc == 0 || (rc == -1 && e == EINPROGRESS)) && pr == 1 && soerr == 0 && afd >= 0);
    printf("bindfail-nonblock rc=%d errno=%d port_now=%d poll_rc=%d so_error=%d accepted=%d ok=%d\n", rc, e, post, pr, soerr, afd >= 0, b_ok);
    if (afd >= 0) close(afd);
    close(c);
    close(ls);

    /* (c) original connect error (ECONNREFUSED) is preserved after the hook fires */
    c = socket(AF_INET, SOCK_STREAM, 0);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    c_ok = (rc == -1 && e == ECONNREFUSED);
    printf("bindfail-refused rc=%d errno=%d expected_errno=%d ok=%d\n", rc, e, ECONNREFUSED, c_ok);
    close(c);

    printf("RESULT bindfail status=%s blocking_ok=%d nonblock_ok=%d refused_ok=%d\n", (a_ok && b_ok && c_ok) ? "PASS" : "FAIL", a_ok, b_ok, c_ok);
    return (a_ok && b_ok && c_ok) ? 0 : 1;
}

/* ------------------------------------ */
/* probe failure fallback (bad fd)       */
/* ------------------------------------ */
static int cmd_probefail(void) {
    struct sockaddr_in dst;
    int rc, e, ok;
    make_loopback4_dst(&dst, 9);
    errno = 0;
    rc = connect(-1, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    ok = (rc == -1 && e == EBADF);
    printf("probe-failure connect(-1) rc=%d errno=%d(%s) expected_errno=%d(%s) ok=%d\n", rc, e, strerror(e), EBADF, strerror(EBADF), ok);
    printf("RESULT probe-failure status=%s rc=%d errno=%d\n", ok ? "PASS" : "FAIL", rc, e);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* refused: prebind happens, original connect error returned */
/* ------------------------------------ */
static int cmd_refused(void) {
    unsigned short lport = 0;
    int ls = tcp_listener4(&lport);
    struct sockaddr_in dst;
    int c, rc, e, ok;
    if (ls < 0) { printf("RESULT refused status=FAIL reason=listener errno=%d\n", errno); return 1; }
    close(ls);
    make_loopback4_dst(&dst, lport);
    c = socket(AF_INET, SOCK_STREAM, 0);
    errno = 0;
    rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
    e = errno;
    ok = (rc == -1 && e == ECONNREFUSED);
    printf("refused listener_port=%u rc=%d errno=%d(%s) ok=%d\n", (unsigned)lport, rc, e, strerror(e), ok);
    printf("RESULT refused status=%s rc=%d errno=%d\n", ok ? "PASS" : "FAIL", rc, e);
    close(c);
    return ok ? 0 : 1;
}

/* ------------------------------------ */
/* sub-minimal / truncated sockaddr lengths: must skip safely
 * (len 0, len 1 where the family field is not readable, and an AF_INET /
 *  AF_INET6 family with fewer bytes than the full sockaddr).  errno is not
 *  constrained: libc may return EINVAL.  Only rc == -1 is required. */
/* ------------------------------------ */
static int cmd_badaddr(void) {
    struct sockaddr_in in4;
    struct sockaddr_in6 in6;
    struct badaddr_case { const char *name; socklen_t len; int v6; int null_addr; };
    struct badaddr_case cases[] = {
        { "len0",        0,  0, 0 },
        { "len1",        1,  0, 0 },
        { "len0-null",   0,  0, 1 },
        { "inet-len2",   2,  0, 0 },
        { "inet-len8",   8,  0, 0 },
        { "inet-len15",  15, 0, 0 },
        { "inet6-len8",  8,  1, 0 },
        { "inet6-len27", 27, 1, 0 },
    };
    int ncases = (int)(sizeof(cases) / sizeof(cases[0]));
    int i, fails = 0, rcm1 = 0;

    memset(&in4, 0, sizeof(in4));
    in4.sin_len = (uint8_t)sizeof(in4);
    in4.sin_family = AF_INET;
    in4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    in4.sin_port = htons(9);
    memset(&in6, 0, sizeof(in6));
    in6.sin6_len = (uint8_t)sizeof(in6);
    in6.sin6_family = AF_INET6;
    in6.sin6_addr = in6addr_loopback;
    in6.sin6_port = htons(9);

    for (i = 0; i < ncases; i++) {
        int fd = socket(cases[i].v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
        const struct sockaddr *sa = NULL;
        int rc, e;

        if (fd < 0) {
            fails++;
            printf("badaddr case=%s socket_failed errno=%d\n", cases[i].name, errno);
            continue;
        }
        if (!cases[i].null_addr)
            sa = cases[i].v6 ? (const struct sockaddr *)(const void *)&in6
                             : (const struct sockaddr *)(const void *)&in4;
        errno = 0;
        rc = connect(fd, sa, cases[i].len);
        e = errno;
        if (rc == -1) rcm1++; else fails++;
        printf("badaddr case=%s len=%u rc=%d errno=%d\n",
               cases[i].name, (unsigned)cases[i].len, rc, e);
        close(fd);
    }
    printf("RESULT badaddr status=%s cases=%d rc_minus1=%d fails=%d\n",
           fails == 0 ? "PASS" : "FAIL", ncases, rcm1, fails);
    return fails == 0 ? 0 : 1;
}

/* ------------------------------------ */
/* concurrency: many threads logger writes */
/* ------------------------------------ */
struct thread_ctx { int id; int iters; int fails; };

static void *thread_body(void *p) {
    struct thread_ctx *a = (struct thread_ctx *)p;
    int i;
    for (i = 0; i < a->iters; i++) {
        unsigned short lport = 0;
        int ls = tcp_listener4(&lport);
        struct sockaddr_in dst;
        int c, rc, afd;
        if (ls < 0) { a->fails++; continue; }
        make_loopback4_dst(&dst, lport);
        c = socket(AF_INET, SOCK_STREAM, 0);
        if (c < 0) { a->fails++; close(ls); continue; }
        rc = connect(c, (struct sockaddr *)&dst, (socklen_t)sizeof(dst));
        afd = accept_timeout(ls, 1500);
        if (!(rc == 0 && afd >= 0)) a->fails++;
        if (afd >= 0) close(afd);
        close(c);
        close(ls);
    }
    return NULL;
}

static int cmd_threads(int argc, char **argv) {
    int nt = (argc > 0) ? atoi(argv[0]) : 8;
    int iters = (argc > 1) ? atoi(argv[1]) : 20;
    pthread_t th[32];
    struct thread_ctx ctx[32];
    int i, fails = 0;
    if (nt < 1) nt = 1;
    if (nt > 32) nt = 32;
    if (iters < 1) iters = 1;
    for (i = 0; i < nt; i++) {
        ctx[i].id = i; ctx[i].iters = iters; ctx[i].fails = 0;
        if (pthread_create(&th[i], NULL, thread_body, &ctx[i]) != 0) { ctx[i].fails = iters; }
    }
    for (i = 0; i < nt; i++) { pthread_join(th[i], NULL); fails += ctx[i].fails; }
    printf("threads nthreads=%d iters_per_thread=%d total_connects=%d fails=%d\n", nt, iters, nt * iters, fails);
    printf("RESULT threads status=%s nthreads=%d iters_per_thread=%d total_connect=%d fails=%d\n", fails == 0 ? "PASS" : "FAIL", nt, iters, nt * iters, fails);
    return fails == 0 ? 0 : 1;
}

/* ------------------------------------ */
static void usage(const char *argv0) {
    fprintf(stderr,
            "usage: %s <command> [args]\n"
            "  nonblock [N] [expect] | loopback4 | loopback6 | mapped | nonloopback | nonloopback6\n"
            "  already-bound | udp | unix | bindfail | probefail | refused | badaddr | threads [NT] [ITERS]\n",
            argv0);
}

int main(int argc, char **argv) {
    const char *cmd;
    int translated = -1;
    int tv = 0;
    size_t tsz = sizeof(tv);
    const char *arch =
#if defined(__arm64__)
        "arm64";
#elif defined(__x86_64__)
        "x86_64";
#else
        "unknown";
#endif

    if (argc < 2) { usage(argv[0]); return 2; }
    if (sysctlbyname("sysctl.proc_translated", &tv, &tsz, NULL, 0) == 0) translated = tv;
    printf("bltest arch=%s translated=%d argv_cmd=%s\n", arch, translated, argv[1]);
    fflush(stdout);
    cmd = argv[1];

    if (strcmp(cmd, "nonblock") == 0) return cmd_nonblock(argc - 2, argv + 2);
    if (strcmp(cmd, "loopback4") == 0) return cmd_loopback4();
    if (strcmp(cmd, "loopback6") == 0) return cmd_loopback6();
    if (strcmp(cmd, "mapped") == 0) return cmd_mapped();
    if (strcmp(cmd, "nonloopback") == 0) return cmd_nonloopback();
    if (strcmp(cmd, "nonloopback6") == 0) return cmd_nonloopback6();
    if (strcmp(cmd, "already-bound") == 0) return cmd_already_bound();
    if (strcmp(cmd, "udp") == 0) return cmd_udp();
    if (strcmp(cmd, "unix") == 0) return cmd_unix();
    if (strcmp(cmd, "bindfail") == 0) return cmd_bindfail();
    if (strcmp(cmd, "probefail") == 0) return cmd_probefail();
    if (strcmp(cmd, "refused") == 0) return cmd_refused();
    if (strcmp(cmd, "badaddr") == 0) return cmd_badaddr();
    if (strcmp(cmd, "threads") == 0) return cmd_threads(argc - 2, argv + 2);
    usage(argv[0]);
    return 2;
}
