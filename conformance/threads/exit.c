// Ends the program from another thread, while threads wait and compute.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static pthread_mutex_t forever = PTHREAD_MUTEX_INITIALIZER;
static void *lock(void *argument) { pthread_mutex_lock(&forever); return NULL; }
static void *spin(void *argument) { for (volatile int i = 0;; i++); }
static void *nap(void *argument) { sleep(1000); return NULL; }
static void *leave(void *argument) { usleep(50000); puts("leaving"); exit(42); }

int main(void) {
  pthread_t thread;
  pthread_mutex_lock(&forever);
  pthread_create(&thread, NULL, lock, NULL);
  pthread_create(&thread, NULL, spin, NULL);
  pthread_create(&thread, NULL, nap, NULL);
  pthread_create(&thread, NULL, leave, NULL);
  pthread_join(thread, NULL);
  puts("not reached");
}
