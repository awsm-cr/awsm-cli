// Traps in another thread, while the first one waits for it.
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

static void *crash(void *argument) { usleep(50000); __builtin_trap(); }

int main(void) {
  pthread_t thread;
  pthread_create(&thread, NULL, crash, NULL);
  pthread_join(thread, NULL);
  puts("not reached");
}
