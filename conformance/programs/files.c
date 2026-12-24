// File IO through wasi-libc: create, append, seek, truncate, list, rename, remove.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int by_name(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

static void list(const char *path) {
  char *names[64];
  int count = 0;
  DIR *directory = opendir(path);
  if (!directory) { printf("opendir %s: %s\n", path, strerror(errno)); return; }
  for (struct dirent *entry; count < 64 && (entry = readdir(directory));) names[count++] = strdup(entry->d_name);
  closedir(directory);
  qsort(names, count, sizeof *names, by_name);
  for (int i = 0; i < count; i++) printf("%s%s", names[i], i + 1 < count ? " " : "\n");
}

static void try_open(const char *path, int flags) {
  int fd = open(path, flags, 0644);
  printf("open %s: %s\n", path, fd < 0 ? strerror(errno) : "ok");
  if (fd >= 0) close(fd);
}

int main(void) {
  char buffer[64] = {0};
  struct stat info;
  printf("mkdir %d\n", mkdir("/data/sub", 0755));
  FILE *file = fopen("/data/sub/a.txt", "w");
  fprintf(file, "hello, %s\n", "file");
  fclose(file);
  file = fopen("/data/sub/a.txt", "a+");
  fputs("more\n", file);
  fseek(file, 7, SEEK_SET);
  printf("read %zu", fread(buffer, 1, sizeof buffer - 1, file));
  printf(" [%s]\n", buffer);
  fclose(file);
  printf("truncate %d\n", truncate("/data/sub/a.txt", 5));
  stat("/data/sub/a.txt", &info);
  printf("size %lld regular %d\n", (long long)info.st_size, S_ISREG(info.st_mode));
  printf("symlink %d\n", symlink("a.txt", "/data/sub/link"));
  printf("readlink %zd\n", readlink("/data/sub/link", buffer, sizeof buffer));
  list("/data/sub");
  printf("rename %d\n", rename("/data/sub/a.txt", "/data/b.txt"));
  list("/data/sub");
  try_open("/data/sub/link", O_RDONLY);
  try_open("/data/b.txt", O_CREAT | O_EXCL | O_WRONLY);
  try_open("/data/../etc/passwd", O_RDONLY);
  try_open("/etc/passwd", O_RDONLY);
  try_open("/data/outside", O_RDONLY);
  try_open("/data/input.txt/x", O_RDONLY);
  printf("rmdir %d %s\n", rmdir("/data/sub"), strerror(errno));
  printf("unlink %d\n", unlink("/data/sub/link"));
  printf("rmdir %d\n", rmdir("/data/sub"));
  return 0;
}
