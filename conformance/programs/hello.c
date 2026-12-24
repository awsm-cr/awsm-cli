#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
  printf("Hello from C\n");
  for (int i = 1; i < argc; i++) printf("argument %d: %s\n", i, argv[i]);
  printf("GREETING=%s\n", getenv("GREETING") ? getenv("GREETING") : "(unset)");
  printf("HOME=%s\n", getenv("HOME") ? getenv("HOME") : "(unset)");
  fprintf(stderr, "to stderr\n");
  return argc;
}
