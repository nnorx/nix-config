/*
 * night-shift-read-at DIR NAME: the regular file NAME in the plain directory
 * DIR, to stdout. The dispatcher reads files agents write, and Node has no
 * openat: opening DIR once and NAME within it means a DIR swapped for a link
 * after its check cannot point the read elsewhere. Exit 3: no such file,
 * 4: DIR is not a plain directory, 5: NAME is not a regular file.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum { OK, ERROR, USAGE, NONE, NOT_DIR, NOT_FILE };

static int fail(const char *what) {
  fprintf(stderr, "night-shift-read-at: %s: %s\n", what, strerror(errno));
  return ERROR;
}

int main(int argc, char **argv) {
  if (argc != 3 || !*argv[2] || strchr(argv[2], '/') || !strcmp(argv[2], ".") || !strcmp(argv[2], "..")) {
    fputs("usage: night-shift-read-at DIR NAME, a NAME with no /\n", stderr);
    return USAGE;
  }
  const char *name = argv[2];
  // O_NONBLOCK, as for NAME below: a FIFO for DIR is refused, never waited on.
  int dir = open(argv[1], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK);
  if (dir < 0) return errno == ENOENT ? NONE : errno == ELOOP || errno == ENOTDIR ? NOT_DIR : fail(argv[1]);
  struct stat d, st, f;
  if (fstat(dir, &d) < 0) return fail(argv[1]);
  if (!S_ISDIR(d.st_mode)) return NOT_DIR;
  // Looked at first, so that nothing but a regular file is opened.
  if (fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) < 0) return errno == ENOENT ? NONE : fail(name);
  if (!S_ISREG(st.st_mode)) return NOT_FILE;
  // O_NONBLOCK: a FIFO swapped in would otherwise hold the open.
  int fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0) return NOT_FILE;
  if (fstat(fd, &f) < 0) return fail(name);
  if (!S_ISREG(f.st_mode) || f.st_dev != st.st_dev || f.st_ino != st.st_ino) return NOT_FILE;
  char buf[65536];
  ssize_t n;
  while ((n = read(fd, buf, sizeof buf)) > 0)
    if (fwrite(buf, 1, (size_t)n, stdout) != (size_t)n) return fail("stdout");
  if (n < 0) return fail(name);
  return fflush(stdout) ? fail("stdout") : OK;
}
