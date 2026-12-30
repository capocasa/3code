/*
 * 3code sandbox deny shim (Linux only).
 *
 * LD_PRELOAD library interposed into the sandboxed command so the ask
 * gate can see sandbox file denials even when the failing program
 * prints nothing useful (Nim's readFile reports only the path, a
 * `2>/dev/null` redirect or a DEVNULL child hides the rest). When a
 * path syscall fails with EACCES, EPERM or EROFS the shim appends one
 * line to `<dir of the loaded shim>/deny.log`:
 *
 *   3code sandbox deny: <W|X|R|M> <call> <abs_path>: <errstr>
 *
 * The log path is derived from the shim's own loaded path (dladdr),
 * so no 3code environment variable is needed and the child's
 * environment stays clean. When the log is not writable (standalone
 * `sandbox restrict` without a deny dir) the shim is a no-op.
 *
 * Reporting is async-signal-safe and errno-preserving: raw syscalls,
 * stack buffers, byte copying, no malloc, snprintf or strerror. Every
 * real function is resolved with dlsym(RTLD_NEXT, ...); when a symbol
 * is missing (musl ships fewer of them) the wrapper falls back to the
 * asm-generic *at syscalls, which exist on every 64-bit Linux
 * including arm64 (no SYS_open/SYS_mkdir/SYS_unlink there).
 *
 * fopen and opendir get explicit interposition on top of the open
 * family: glibc calls an internal open alias its own PLT resolves
 * past LD_PRELOAD, and Nim readFile goes through fopen.
 */
#ifdef __linux__

#define _GNU_SOURCE
#include <dlfcn.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#define DENYSHIM_CAP 64
#define DENYSHIM_ENOENT_CAP 32
#define DENYSHIM_LOG_MAX 262144

static const char marker[] = "3code sandbox deny: ";

static char log_path[PATH_MAX];
static int log_ready;
static int report_count;
static int write_exec_count;
static int enoent_count;
static __thread int in_shim;

static int reportable(int e) {
  return e == EACCES || e == EPERM || e == EROFS;
}

static int reportable_masked(int e) {
  /* A Linux sub-path ask/deny directory under an allowed parent is
   * enforced with an empty tmpfs mount mask, so reads of existing files
   * inside it fail with ENOENT rather than EACCES. The parent filters
   * out genuine missing files by checking existence outside the fence. */
  return reportable(e) || e == ENOENT;
}

static const char *errstr_of(int e) {
  switch (e) {
  case EACCES: return "Permission denied";
  case EPERM: return "Operation not permitted";
  case EROFS: return "Read-only file system";
  case ENOENT: return "No such file or directory";
  default: return 0;
  }
}

static int is_system_enoent(const char *p) {
  return strncmp(p, "/usr/", 5) == 0 ||
         strncmp(p, "/lib", 4) == 0 ||
         strncmp(p, "/etc/", 5) == 0 ||
         strncmp(p, "/proc/", 6) == 0 ||
         strncmp(p, "/sys/", 5) == 0 ||
         strncmp(p, "/dev/", 5) == 0 ||
         strncmp(p, "/run/", 5) == 0;
}

static size_t cplen(char *buf, size_t cap, size_t n, const char *s,
                    size_t len) {
  if (n < cap) {
    size_t room = cap - n;
    size_t k = len < room ? len : room;
    memcpy(buf + n, s, k);
    return n + k;
  }
  return n;
}

static const char *base_name(const char *call) {
  const char *slash = strrchr(call, '/');
  return slash ? slash + 1 : call;
}

static long raw_open_append(const char *path) {
  return syscall(SYS_openat, AT_FDCWD, path, O_WRONLY | O_APPEND | O_CLOEXEC, 0);
}

static void denyshim_init(void) {
  Dl_info info;
  if (dladdr((void *)denyshim_init, &info) && info.dli_fname) {
    const char *slash = strrchr(info.dli_fname, '/');
    if (slash) {
      size_t n = 0;
      n = cplen(log_path, sizeof(log_path), n, info.dli_fname,
                (size_t)(slash - info.dli_fname) + 1);
      n = cplen(log_path, sizeof(log_path), n, "deny.log", 8);
      if (n < sizeof(log_path)) {
        log_path[n] = '\0';
        /* W_OK alone can be true for root on a read-only mount; the
         * kernel still refuses the write, and we ignore that below. */
        if (syscall(SYS_faccessat, AT_FDCWD, log_path, W_OK, 0) < 0)
          log_path[0] = '\0';
      } else {
        log_path[0] = '\0';
      }
    }
  }
  __atomic_store_n(&log_ready, 1, __ATOMIC_RELEASE);
}

/* Resolve dirfd-relative paths so the parent gets the absolute path
 * the policy is matched against. Returns the length written to `out`
 * (always NUL-terminated), 0 when nothing could be resolved. */
static size_t resolve_abs(int dirfd, const char *path, char *out,
                          size_t outsz) {
  if (!path || !path[0]) return 0;
  if (path[0] == '/') {
    size_t n = cplen(out, outsz - 1, 0, path, strlen(path));
    out[n] = '\0';
    return n;
  }
  if (dirfd == AT_FDCWD) {
    char cwd[PATH_MAX];
    long r = syscall(SYS_getcwd, cwd, sizeof(cwd));
    if (r <= 1) return 0;
    /* The kernel counts the trailing NUL in the return value. */
    size_t n = cplen(out, outsz - 1, 0, cwd, (size_t)r - 1);
    if (n > 0 && out[n - 1] != '/')
      n = cplen(out, outsz - 1, n, "/", 1);
    n = cplen(out, outsz - 1, n, path, strlen(path));
    out[n] = '\0';
    return n;
  }
  if (dirfd >= 0) {
    /* /proc/self/fd/<dirfd> -> the directory the fd refers to. */
    char fdpath[64];
    static const char pfx[] = "/proc/self/fd/";
    size_t n = cplen(fdpath, sizeof(fdpath) - 1, 0, pfx, sizeof(pfx) - 1);
    char digits[16];
    int v = dirfd, i = 0;
    do {
      digits[i++] = (char)('0' + v % 10);
      v /= 10;
    } while (v > 0);
    while (i > 0) fdpath[n++] = digits[--i];
    fdpath[n] = '\0';
    char dirbuf[PATH_MAX];
    long r = syscall(SYS_readlinkat, AT_FDCWD, fdpath, dirbuf,
                     sizeof(dirbuf) - 1);
    if (r > 0 && dirbuf[0] == '/') {
      size_t m = cplen(out, outsz - 1, 0, dirbuf, (size_t)r);
      if (m > 0 && out[m - 1] != '/')
        m = cplen(out, outsz - 1, m, "/", 1);
      m = cplen(out, outsz - 1, m, path, strlen(path));
      out[m] = '\0';
      return m;
    }
  }
  /* Unresolvable: hand back the path as given. */
  size_t n = cplen(out, outsz - 1, 0, path, strlen(path));
  out[n] = '\0';
  return n;
}

static void report_at(char op, const char *call, int dirfd, const char *path,
                      int err) {
  if (in_shim) return;
  int saved = errno;
  in_shim = 1;
  if (!__atomic_load_n(&log_ready, __ATOMIC_ACQUIRE)) denyshim_init();
  if (log_path[0]) {
    char abspath[PATH_MAX];
    char buf[PATH_MAX + 160];
    size_t n = 0, cap = sizeof(buf) - 1;
    const char *es;
    const char *sup = "3code sandbox deny: further reports suppressed\n";
    int emit = 0;
    if (err == ENOENT) {
      if (resolve_abs(dirfd, path, abspath, sizeof(abspath)) > 0 &&
          !is_system_enoent(abspath)) {
        if (__atomic_fetch_add(&enoent_count, 1, __ATOMIC_RELAXED) <
            DENYSHIM_ENOENT_CAP)
          emit = 1;
      }
    } else {
      int *counter = (op == 'W' || op == 'X') ? &write_exec_count : &report_count;
      int cnt = __atomic_fetch_add(counter, 1, __ATOMIC_RELAXED);
      if (cnt >= DENYSHIM_CAP) {
        if (cnt == DENYSHIM_CAP)
          n = cplen(buf, cap, 0, sup, strlen(sup));
      } else if (resolve_abs(dirfd, path, abspath, sizeof(abspath)) > 0) {
        emit = 1;
      }
    }
    if (emit) {
      const char *name = base_name(call);
      es = errstr_of(err);
      if (!es) es = "Errno";
      n = cplen(buf, cap, 0, marker, sizeof(marker) - 1);
      buf[n] = op;
      n = cplen(buf, cap, n + 1, " ", 1);
      n = cplen(buf, cap, n, name, strlen(name));
      n = cplen(buf, cap, n, " ", 1);
      n = cplen(buf, cap, n, abspath, strlen(abspath));
      n = cplen(buf, cap, n, ": ", 2);
      n = cplen(buf, cap, n, es, strlen(es));
      if (n < cap) buf[n++] = '\n';
    }
    if (n > 0) {
      int fd = (int)raw_open_append(log_path);
      if (fd >= 0) {
        struct stat st;
        if (syscall(SYS_fstat, fd, &st) == 0 && st.st_size < DENYSHIM_LOG_MAX)
          syscall(SYS_write, fd, buf, n);
        syscall(SYS_close, fd);
      }
    }
  }
  errno = saved;
  in_shim = 0;
}

static void *lookup(const char *name) {
  int saved = errno;
  int prev = in_shim;
  in_shim = 1;
  void *p = dlsym(RTLD_NEXT, name);
  errno = saved;
  in_shim = prev;
  return p;
}

/* Real-function signatures, named so RESOLVE can declare a local. */
typedef int (*open_fn)(const char *, int, ...);
typedef int (*open64_fn)(const char *, int, ...);
typedef int (*openat_fn)(int, const char *, int, ...);
typedef int (*openat64_fn)(int, const char *, int, ...);
typedef FILE *(*fopen_fn)(const char *, const char *);
typedef FILE *(*fopen64_fn)(const char *, const char *);
typedef FILE *(*freopen_fn)(const char *, const char *, FILE *);
typedef FILE *(*freopen64_fn)(const char *, const char *, FILE *);
typedef int (*creat_fn)(const char *, mode_t);
typedef int (*creat64_fn)(const char *, mode_t);
typedef DIR *(*opendir_fn)(const char *);
typedef int (*chdir_fn)(const char *);
typedef int (*stat_fn)(const char *, struct stat *);
typedef int (*lstat_fn)(const char *, struct stat *);
typedef int (*stat64_fn)(const char *, struct stat64 *);
typedef int (*lstat64_fn)(const char *, struct stat64 *);
typedef int (*fstatat_fn)(int, const char *, struct stat *, int);
typedef int (*fstatat64_fn)(int, const char *, struct stat64 *, int);
typedef int (*statx_fn)(int, const char *, int, unsigned, struct statx *);
typedef int (*access_fn)(const char *, int);
typedef int (*faccessat_fn)(int, const char *, int, int);
typedef int (*mkdir_fn)(const char *, mode_t);
typedef int (*mkdirat_fn)(int, const char *, mode_t);
typedef int (*rmdir_fn)(const char *);
typedef int (*unlink_fn)(const char *);
typedef int (*unlinkat_fn)(int, const char *, int);
typedef int (*chmod_fn)(const char *, mode_t);
typedef int (*fchmodat_fn)(int, const char *, mode_t, int);
typedef int (*truncate_fn)(const char *, off_t);
typedef int (*truncate64_fn)(const char *, off64_t);
typedef int (*utimensat_fn)(int, const char *, const struct timespec *, int);
typedef int (*symlink_fn)(const char *, const char *);
typedef int (*symlinkat_fn)(const char *, int, const char *);
typedef int (*link_fn)(const char *, const char *);
typedef int (*linkat_fn)(int, const char *, int, const char *, int);
typedef int (*rename_fn)(const char *, const char *);
typedef int (*renameat_fn)(int, const char *, int, const char *);
typedef int (*renameat2_fn)(int, const char *, int, const char *, unsigned int);
typedef int (*execve_fn)(const char *, char *const[], char *const[]);
typedef int (*execv_fn)(const char *, char *const[]);
typedef int (*execvp_fn)(const char *, char *const[]);
typedef int (*execvpe_fn)(const char *, char *const[], char *const[]);

/* Resolve a cached real function pointer through an atomic slot so a
 * racing first call never stores a torn pointer. */
#define RESOLVE(name, type)                                              \
  static void *name##_slot;                                              \
  type real = (type)__atomic_load_n(&name##_slot, __ATOMIC_ACQUIRE);     \
  if (!real) {                                                           \
    real = (type)lookup(#name);                                          \
    if (real)                                                            \
      __atomic_store_n(&name##_slot, (void *)real, __ATOMIC_RELEASE);    \
  }

/* Variadic open: the mode argument is only present with O_CREAT (or
 * O_TMPFILE, which on Linux is a multi-bit mask including O_DIRECTORY,
 * so both bits must match). */
static int open_needs_mode(int flags) {
#ifdef O_TMPFILE
  if ((flags & O_TMPFILE) == O_TMPFILE) return 1;
#endif
  return (flags & O_CREAT) != 0;
}

static char open_op(int flags) {
  return (flags & (O_WRONLY | O_RDWR | O_CREAT | O_TRUNC)) ? 'W' : 'R';
}

static char fopen_op(const char *mode) {
  if (mode && (strchr(mode, 'w') || strchr(mode, 'a') || strchr(mode, '+')))
    return 'W';
  return 'R';
}

/* ---- open family ------------------------------------------------------ */

static int raw_open(int dirfd, const char *path, int flags, int mode) {
  return (int)syscall(SYS_openat, dirfd, path, flags, mode);
}

int open(const char *path, int flags, ...) {
  RESOLVE(open, open_fn);
  int mode = 0;
  if (open_needs_mode(flags)) {
    va_list ap;
    va_start(ap, flags);
    mode = va_arg(ap, int);
    va_end(ap);
  }
  int r = real ? real(path, flags, mode) : raw_open(AT_FDCWD, path, flags, mode);
  if (r < 0 && reportable_masked(errno)) report_at(open_op(flags), "open", AT_FDCWD, path, errno);
  return r;
}

#ifdef open64
#undef open64
#endif
int open64(const char *path, int flags, ...) {
  RESOLVE(open64, open64_fn);
  int mode = 0;
  if (open_needs_mode(flags)) {
    va_list ap;
    va_start(ap, flags);
    mode = va_arg(ap, int);
    va_end(ap);
  }
  int r = real ? real(path, flags, mode) : raw_open(AT_FDCWD, path, flags, mode);
  if (r < 0 && reportable_masked(errno)) report_at(open_op(flags), "open64", AT_FDCWD, path, errno);
  return r;
}

int openat(int dirfd, const char *path, int flags, ...) {
  RESOLVE(openat, openat_fn);
  int mode = 0;
  if (open_needs_mode(flags)) {
    va_list ap;
    va_start(ap, flags);
    mode = va_arg(ap, int);
    va_end(ap);
  }
  int r = real ? real(dirfd, path, flags, mode) : raw_open(dirfd, path, flags, mode);
  if (r < 0 && reportable_masked(errno)) report_at(open_op(flags), "openat", dirfd, path, errno);
  return r;
}

#ifdef openat64
#undef openat64
#endif
int openat64(int dirfd, const char *path, int flags, ...) {
  RESOLVE(openat64, openat64_fn);
  int mode = 0;
  if (open_needs_mode(flags)) {
    va_list ap;
    va_start(ap, flags);
    mode = va_arg(ap, int);
    va_end(ap);
  }
  int r = real ? real(dirfd, path, flags, mode) : raw_open(dirfd, path, flags, mode);
  if (r < 0 && reportable_masked(errno)) report_at(open_op(flags), "openat64", dirfd, path, errno);
  return r;
}

static FILE *raw_fopen(const char *path, const char *mode) {
  int flags = O_RDONLY;
  if (mode) {
    if (strchr(mode, '+')) flags = O_RDWR;
    else if (strchr(mode, 'w') || strchr(mode, 'a')) flags = O_WRONLY;
    if (strchr(mode, 'w') || strchr(mode, 'a')) flags |= O_CREAT;
    if (strchr(mode, 'a')) flags |= O_APPEND;
    if (strchr(mode, 'w') && !strchr(mode, 'x')) flags |= O_TRUNC;
    if (strchr(mode, 'x')) flags |= O_EXCL;
  }
#ifdef O_CLOEXEC
  flags |= O_CLOEXEC;
#endif
  int fd = raw_open(AT_FDCWD, path, flags, 0666);
  if (fd < 0) return NULL;
  FILE *f = fdopen(fd, mode);
  if (!f) {
    int saved = errno;
    syscall(SYS_close, fd);
    errno = saved;
  }
  return f;
}

FILE *fopen(const char *path, const char *mode) {
  RESOLVE(fopen, fopen_fn);
  FILE *f = real ? real(path, mode) : raw_fopen(path, mode);
  if (!f && reportable_masked(errno)) report_at(fopen_op(mode), "fopen", AT_FDCWD, path, errno);
  return f;
}

#ifdef fopen64
#undef fopen64
#endif
FILE *fopen64(const char *path, const char *mode) {
  RESOLVE(fopen64, fopen64_fn);
  FILE *f = real ? real(path, mode) : raw_fopen(path, mode);
  if (!f && reportable_masked(errno)) report_at(fopen_op(mode), "fopen64", AT_FDCWD, path, errno);
  return f;
}

#ifdef freopen
#undef freopen
#endif
FILE *freopen(const char *path, const char *mode, FILE *stream) {
  RESOLVE(freopen, freopen_fn);
  FILE *f = NULL;
  if (real) {
    f = real(path, mode, stream);
  } else {
    fclose(stream);
    f = raw_fopen(path, mode);
  }
  if (!f && reportable_masked(errno)) report_at(fopen_op(mode), "freopen", AT_FDCWD, path, errno);
  return f;
}

#ifdef freopen64
#undef freopen64
#endif
FILE *freopen64(const char *path, const char *mode, FILE *stream) {
  RESOLVE(freopen64, freopen64_fn);
  FILE *f = NULL;
  if (real) {
    f = real(path, mode, stream);
  } else {
    fclose(stream);
    f = raw_fopen(path, mode);
  }
  if (!f && reportable_masked(errno)) report_at(fopen_op(mode), "freopen64", AT_FDCWD, path, errno);
  return f;
}

#ifdef creat
#undef creat
#endif
int creat(const char *path, mode_t mode) {
  RESOLVE(creat, creat_fn);
  int r = real ? real(path, mode)
               : raw_open(AT_FDCWD, path, O_CREAT | O_WRONLY | O_TRUNC, (int)mode);
  if (r < 0 && reportable_masked(errno)) report_at('W', "creat", AT_FDCWD, path, errno);
  return r;
}

#ifdef creat64
#undef creat64
#endif
int creat64(const char *path, mode_t mode) {
  RESOLVE(creat64, creat64_fn);
  int r = real ? real(path, mode)
               : raw_open(AT_FDCWD, path, O_CREAT | O_WRONLY | O_TRUNC, (int)mode);
  if (r < 0 && reportable_masked(errno)) report_at('W', "creat64", AT_FDCWD, path, errno);
  return r;
}

DIR *opendir(const char *path) {
  RESOLVE(opendir, opendir_fn);
  DIR *d = NULL;
  if (real) {
    d = real(path);
  } else {
    int flags = O_RDONLY;
#ifdef O_DIRECTORY
    flags |= O_DIRECTORY;
#endif
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = raw_open(AT_FDCWD, path, flags, 0);
    if (fd >= 0) d = fdopendir(fd);
  }
  if (!d && reportable_masked(errno)) report_at('R', "opendir", AT_FDCWD, path, errno);
  return d;
}

int chdir(const char *path) {
  RESOLVE(chdir, chdir_fn);
  int r = real ? real(path) : (int)syscall(SYS_chdir, path);
  if (r < 0 && reportable_masked(errno)) report_at('R', "chdir", AT_FDCWD, path, errno);
  return r;
}

/* ---- metadata --------------------------------------------------------- */

#if defined(__LP64__)
/* The kernel's struct stat is glibc's on 64-bit Linux; the 32-bit
 * layouts differ, so there the raw fallback is unavailable. */
static int raw_stat(int dirfd, const char *path, struct stat *st, int flags) {
  return (int)syscall(SYS_newfstatat, dirfd, path, st, flags);
}
#define RAW_STAT(a, b, c, d) raw_stat(a, b, c, d)
#else
#define RAW_STAT(a, b, c, d) (errno = ENOSYS, -1)
#endif

/* The 64-bit struct stat64 has the kernel layout too, so the raw
 * fallback takes either struct. */
#define WRAP_STAT(name, stype, flags)                                      \
  int name(const char *path, struct stype *st) {                           \
    RESOLVE(name, name##_fn);                                              \
    int r = real ? real(path, st)                                          \
                  : RAW_STAT(AT_FDCWD, path, (struct stat *)st, flags);    \
    if (r < 0 && reportable(errno))                                        \
      report_at('M', #name, AT_FDCWD, path, errno);                        \
    return r;                                                              \
  }

#ifdef stat
#undef stat
#endif
WRAP_STAT(stat, stat, 0)
#ifdef stat64
#undef stat64
#endif
WRAP_STAT(stat64, stat64, 0)
#ifdef lstat
#undef lstat
#endif
WRAP_STAT(lstat, stat, AT_SYMLINK_NOFOLLOW)
#ifdef lstat64
#undef lstat64
#endif
WRAP_STAT(lstat64, stat64, AT_SYMLINK_NOFOLLOW)

#ifdef fstatat
#undef fstatat
#endif
int fstatat(int dirfd, const char *path, struct stat *st, int flags) {
  RESOLVE(fstatat, fstatat_fn);
  int r = real ? real(dirfd, path, st, flags)
               : RAW_STAT(dirfd, path, st, flags);
  if (r < 0 && reportable(errno)) report_at('M', "fstatat", dirfd, path, errno);
  return r;
}

#ifdef fstatat64
#undef fstatat64
#endif
int fstatat64(int dirfd, const char *path, struct stat64 *st, int flags) {
  RESOLVE(fstatat64, fstatat64_fn);
  int r = real ? real(dirfd, path, st, flags)
               : RAW_STAT(dirfd, path, (struct stat *)st, flags);
  if (r < 0 && reportable(errno)) report_at('M', "fstatat64", dirfd, path, errno);
  return r;
}

#ifdef __GLIBC__
#if __GLIBC_PREREQ(2, 28)
int statx(int dirfd, const char *path, int flags, unsigned mask,
          struct statx *stx) {
  RESOLVE(statx, statx_fn);
#ifdef SYS_statx
  int r = real ? real(dirfd, path, flags, mask, stx)
               : (int)syscall(SYS_statx, dirfd, path, flags, mask, stx);
#else
  int r = real ? real(dirfd, path, flags, mask, stx) : (errno = ENOSYS, -1);
#endif
  if (r < 0 && reportable(errno)) report_at('M', "statx", dirfd, path, errno);
  return r;
}
#endif
#endif

int access(const char *path, int mode) {
  RESOLVE(access, access_fn);
  int r = real ? real(path, mode) : (int)syscall(SYS_faccessat, AT_FDCWD, path, mode, 0);
  if (r < 0 && reportable(errno)) report_at('M', "access", AT_FDCWD, path, errno);
  return r;
}

int faccessat(int dirfd, const char *path, int mode, int flags) {
  RESOLVE(faccessat, faccessat_fn);
  int r = real ? real(dirfd, path, mode, flags)
               : (int)syscall(SYS_faccessat, dirfd, path, mode, flags);
  if (r < 0 && reportable(errno)) report_at('M', "faccessat", dirfd, path, errno);
  return r;
}

/* ---- write family ----------------------------------------------------- */

#ifdef mkdir
#undef mkdir
#endif
int mkdir(const char *path, mode_t mode) {
  RESOLVE(mkdir, mkdir_fn);
  int r = real ? real(path, mode) : (int)syscall(SYS_mkdirat, AT_FDCWD, path, mode);
  if (r < 0 && reportable(errno)) report_at('W', "mkdir", AT_FDCWD, path, errno);
  return r;
}

int mkdirat(int dirfd, const char *path, mode_t mode) {
  RESOLVE(mkdirat, mkdirat_fn);
  int r = real ? real(dirfd, path, mode) : (int)syscall(SYS_mkdirat, dirfd, path, mode);
  if (r < 0 && reportable(errno)) report_at('W', "mkdirat", dirfd, path, errno);
  return r;
}

#ifdef rmdir
#undef rmdir
#endif
int rmdir(const char *path) {
  RESOLVE(rmdir, rmdir_fn);
  int r = real ? real(path) : (int)syscall(SYS_unlinkat, AT_FDCWD, path, AT_REMOVEDIR);
  if (r < 0 && reportable(errno)) report_at('W', "rmdir", AT_FDCWD, path, errno);
  return r;
}

#ifdef unlink
#undef unlink
#endif
int unlink(const char *path) {
  RESOLVE(unlink, unlink_fn);
  int r = real ? real(path) : (int)syscall(SYS_unlinkat, AT_FDCWD, path, 0);
  if (r < 0 && reportable(errno)) report_at('W', "unlink", AT_FDCWD, path, errno);
  return r;
}

int unlinkat(int dirfd, const char *path, int flags) {
  RESOLVE(unlinkat, unlinkat_fn);
  int r = real ? real(dirfd, path, flags) : (int)syscall(SYS_unlinkat, dirfd, path, flags);
  if (r < 0 && reportable(errno)) report_at('W', "unlinkat", dirfd, path, errno);
  return r;
}

#ifdef chmod
#undef chmod
#endif
int chmod(const char *path, mode_t mode) {
  RESOLVE(chmod, chmod_fn);
  int r = real ? real(path, mode) : (int)syscall(SYS_fchmodat, AT_FDCWD, path, mode, 0);
  if (r < 0 && reportable(errno)) report_at('W', "chmod", AT_FDCWD, path, errno);
  return r;
}

int fchmodat(int dirfd, const char *path, mode_t mode, int flags) {
  RESOLVE(fchmodat, fchmodat_fn);
  int r = real ? real(dirfd, path, mode, flags)
               : (int)syscall(SYS_fchmodat, dirfd, path, mode, flags);
  if (r < 0 && reportable(errno)) report_at('W', "fchmodat", dirfd, path, errno);
  return r;
}

#ifdef truncate
#undef truncate
#endif
int truncate(const char *path, off_t len) {
  RESOLVE(truncate, truncate_fn);
  int r = real ? real(path, len) : (int)syscall(SYS_truncate, path, len);
  if (r < 0 && reportable(errno)) report_at('W', "truncate", AT_FDCWD, path, errno);
  return r;
}

#ifdef truncate64
#undef truncate64
#endif
int truncate64(const char *path, off64_t len) {
  RESOLVE(truncate64, truncate64_fn);
  int r = real ? real(path, len) : (int)syscall(SYS_truncate, path, len);
  if (r < 0 && reportable(errno)) report_at('W', "truncate64", AT_FDCWD, path, errno);
  return r;
}

int utimensat(int dirfd, const char *path, const struct timespec times[2],
              int flags) {
  RESOLVE(utimensat, utimensat_fn);
  int r = real ? real(dirfd, path, times, flags)
               : (int)syscall(SYS_utimensat, dirfd, path, times, flags);
  if (r < 0 && reportable(errno)) report_at('W', "utimensat", dirfd, path, errno);
  return r;
}

/* ---- link family: destination first, then the source when different -- */

#ifdef symlink
#undef symlink
#endif
int symlink(const char *target, const char *linkpath) {
  RESOLVE(symlink, symlink_fn);
  int r = real ? real(target, linkpath) : (int)syscall(SYS_symlinkat, target, AT_FDCWD, linkpath);
  if (r < 0 && reportable(errno)) report_at('W', "symlink", AT_FDCWD, linkpath, errno);
  return r;
}

int symlinkat(const char *target, int newdirfd, const char *linkpath) {
  RESOLVE(symlinkat, symlinkat_fn);
  int r = real ? real(target, newdirfd, linkpath)
               : (int)syscall(SYS_symlinkat, target, newdirfd, linkpath);
  if (r < 0 && reportable(errno)) report_at('W', "symlinkat", newdirfd, linkpath, errno);
  return r;
}

#ifdef link
#undef link
#endif
int link(const char *oldp, const char *newp) {
  RESOLVE(link, link_fn);
  int r = real ? real(oldp, newp) : (int)syscall(SYS_linkat, AT_FDCWD, oldp, AT_FDCWD, newp, 0);
  if (r < 0 && reportable(errno)) {
    report_at('W', "link", AT_FDCWD, newp, errno);
    if (strcmp(oldp, newp) != 0)
      report_at('W', "link", AT_FDCWD, oldp, errno);
  }
  return r;
}

int linkat(int oldfd, const char *oldp, int newfd, const char *newp, int flags) {
  RESOLVE(linkat, linkat_fn);
  int r = real ? real(oldfd, oldp, newfd, newp, flags)
               : (int)syscall(SYS_linkat, oldfd, oldp, newfd, newp, flags);
  if (r < 0 && reportable(errno)) {
    report_at('W', "linkat", newfd, newp, errno);
    if (oldfd != newfd || strcmp(oldp, newp) != 0)
      report_at('W', "linkat", oldfd, oldp, errno);
  }
  return r;
}

static int raw_renameat(int oldfd, const char *oldp, int newfd,
                        const char *newp, unsigned int flags) {
#ifdef SYS_renameat2
  return (int)syscall(SYS_renameat2, oldfd, oldp, newfd, newp, flags);
#elif defined(SYS_renameat)
  if (flags == 0)
    return (int)syscall(SYS_renameat, oldfd, oldp, newfd, newp);
  errno = ENOSYS;
  return -1;
#else
  (void)oldfd; (void)oldp; (void)newfd; (void)newp; (void)flags;
  errno = ENOSYS;
  return -1;
#endif
}

#ifdef rename
#undef rename
#endif
int rename(const char *oldp, const char *newp) {
  RESOLVE(rename, rename_fn);
  int r = real ? real(oldp, newp) : raw_renameat(AT_FDCWD, oldp, AT_FDCWD, newp, 0);
  if (r < 0 && reportable(errno)) {
    report_at('W', "rename", AT_FDCWD, newp, errno);
    if (strcmp(oldp, newp) != 0)
      report_at('W', "rename", AT_FDCWD, oldp, errno);
  }
  return r;
}

#ifdef renameat
#undef renameat
#endif
int renameat(int oldfd, const char *oldp, int newfd, const char *newp) {
  RESOLVE(renameat, renameat_fn);
  int r = real ? real(oldfd, oldp, newfd, newp)
               : raw_renameat(oldfd, oldp, newfd, newp, 0);
  if (r < 0 && reportable(errno)) {
    report_at('W', "renameat", newfd, newp, errno);
    if (oldfd != newfd || strcmp(oldp, newp) != 0)
      report_at('W', "renameat", oldfd, oldp, errno);
  }
  return r;
}

#ifdef __GLIBC__
#if __GLIBC_PREREQ(2, 28)
#ifdef renameat2
#undef renameat2
#endif
int renameat2(int oldfd, const char *oldp, int newfd, const char *newp,
              unsigned int flags) {
  RESOLVE(renameat2, renameat2_fn);
  int r = real ? real(oldfd, oldp, newfd, newp, flags)
               : raw_renameat(oldfd, oldp, newfd, newp, flags);
  if (r < 0 && reportable(errno)) {
    report_at('W', "renameat2", newfd, newp, errno);
    if (oldfd != newfd || strcmp(oldp, newp) != 0)
      report_at('W', "renameat2", oldfd, oldp, errno);
  }
  return r;
}
#endif
#endif

/* ---- exec ------------------------------------------------------------- */

int execve(const char *path, char *const argv[], char *const envp[]) {
  RESOLVE(execve, execve_fn);
  int r = real ? real(path, argv, envp) : (int)syscall(SYS_execve, path, argv, envp);
  if (r < 0 && reportable_masked(errno)) report_at('X', "execve", AT_FDCWD, path, errno);
  return r;
}

#ifdef execv
#undef execv
#endif
int execv(const char *path, char *const argv[]) {
  RESOLVE(execv, execv_fn);
  int r = real ? real(path, argv) : (int)syscall(SYS_execve, path, argv, environ);
  if (r < 0 && reportable_masked(errno)) report_at('X', "execv", AT_FDCWD, path, errno);
  return r;
}

#ifdef execvp
#undef execvp
#endif
int execvp(const char *file, char *const argv[]) {
  RESOLVE(execvp, execvp_fn);
  int r = real ? real(file, argv) : (int)syscall(SYS_execve, file, argv, environ);
  if (r < 0 && (reportable(errno) || (errno == ENOENT && strchr(file, '/') != NULL)))
    report_at('X', "execvp", AT_FDCWD, file, errno);
  return r;
}

#ifdef execvpe
#undef execvpe
#endif
int execvpe(const char *file, char *const argv[], char *const envp[]) {
  RESOLVE(execvpe, execvpe_fn);
  int r = real ? real(file, argv, envp) : (int)syscall(SYS_execve, file, argv, envp);
  if (r < 0 && (reportable(errno) || (errno == ENOENT && strchr(file, '/') != NULL)))
    report_at('X', "execvpe", AT_FDCWD, file, errno);
  return r;
}

__attribute__((constructor)) static void denyshim_ctor(void) {
  int saved = errno;
  int prev = in_shim;
  in_shim = 1;
  denyshim_init();
  in_shim = prev;
  errno = saved;
}

#else
/* Not Linux: the shim is neither built nor embedded, but the file
 * must stay a valid translation unit for compilers that see it. */
typedef int threecode_denyshim_unused;
#endif
