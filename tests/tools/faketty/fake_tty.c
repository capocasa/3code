/* Fake-TTY shim: the sandbox here denies /dev/pts, so a real PTY cannot be
 * opened. The interactive binary only needs (a) isatty true on fds 0-2,
 * (b) TIOCGWINSZ answers, and (c) termios calls that succeed. The reported
 * size is re-read from a file on every ioctl so the driver can "resize" the
 * terminal mid-run and then raise SIGWINCH exactly like a real terminal.
 *
 * env: FAKE_TTY_SIZE=/path/to/file   (contents: "<rows> <cols>")
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#include <sys/syscall.h>

static int (*real_isatty)(int);
static int (*real_ioctl)(int, unsigned long, void *);
static int (*real_write)(int, const void *, size_t);
static int (*real_tcgetattr)(int, struct termios *);
static long long out_bytes = 0;
static int logged_cols = -1, logged_rows = -1;
static int (*real_tcsetattr)(int, int, const struct termios *);

static void bind_real(void) {
  if (!real_isatty) real_isatty = dlsym(RTLD_NEXT, "isatty");
  if (!real_ioctl) real_ioctl = dlsym(RTLD_NEXT, "ioctl");
  if (!real_write) real_write = dlsym(RTLD_NEXT, "write");
  if (!real_tcgetattr) real_tcgetattr = dlsym(RTLD_NEXT, "tcgetattr");
  if (!real_tcsetattr) real_tcsetattr = dlsym(RTLD_NEXT, "tcsetattr");
}

static int fake_fd(int fd) { return fd >= 0 && fd <= 2; }

static void fake_size(int *rows, int *cols) {
  *rows = 24;
  *cols = 80;
  const char *path = getenv("FAKE_TTY_SIZE");
  if (!path) return;
  FILE *f = fopen(path, "r");
  if (!f) return;
  int r = 0, c = 0;
  if (fscanf(f, "%d %d", &r, &c) == 2 && r > 0 && c > 0) {
    *rows = r;
    *cols = c;
  }
  fclose(f);
}

int isatty(int fd) {
  bind_real();
  if (fake_fd(fd)) return 1;
  return real_isatty(fd);
}

int ioctl(int fd, unsigned long request, ...) {
  bind_real();
  va_list ap;
  va_start(ap, request);
  void *arg = va_arg(ap, void *);
  va_end(ap);
  if (getenv("FAKE_TTY_DEBUG")) syscall(SYS_write, 2, "IOCTL\n", 6);
  if (fake_fd(fd) && request == TIOCGWINSZ) {
    struct winsize *ws = (struct winsize *)arg;
    int rows, cols;
    fake_size(&rows, &cols);
    ws->ws_row = rows;
    ws->ws_col = cols;
    ws->ws_xpixel = 0;
    ws->ws_ypixel = 0;
    if (cols != logged_cols || rows != logged_rows) {
      logged_cols = cols;
      logged_rows = rows;
      /* In-band marker on stderr, which the driver points at the same pipe
       * as stdout: markers land in the byte stream exactly where the app
       * learned the new size, before it paints at that width. */
      char marker[64];
      int n = snprintf(marker, sizeof(marker), "\033]9999;%dx%d\007", cols, rows);
      char dbg[96];
      int dn = snprintf(dbg, sizeof(dbg), "MARK n=%d fd=%d req=%lu\n", n, fd, request);
      if (getenv("FAKE_TTY_DEBUG")) syscall(SYS_write, 2, dbg, (size_t)dn);
      if (n > 0) syscall(SYS_write, 2, marker, (size_t)n);
    }
    return 0;
  }
  return real_ioctl(fd, request, arg);
}

ssize_t write(int fd, const void *buf, size_t count) {
  bind_real();
  ssize_t n = real_write(fd, buf, count);
  if (fd == 1 && n > 0) out_bytes += n;
  return n;
}

int tcgetattr(int fd, struct termios *t) {
  bind_real();
  if (fake_fd(fd)) {
    memset(t, 0, sizeof(*t));
    /* Canonical-ish sane mode: the app flips flags and reads them back. */
    t->c_iflag = ICRNL | IXON;
    t->c_oflag = OPOST | ONLCR;
    t->c_cflag = CS8 | CREAD | HUPCL;
    t->c_lflag = ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN;
    t->c_cc[VMIN] = 1;
    t->c_cc[VTIME] = 0;
    return 0;
  }
  return real_tcgetattr(fd, t);
}

int tcsetattr(int fd, int action, const struct termios *t) {
  bind_real();
  if (fake_fd(fd)) return 0;
  return real_tcsetattr(fd, action, t);
}

int tcgetpgrp(int fd) {
  (void)fd;
  return getpgrp();
}
