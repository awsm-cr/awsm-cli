// Mutexes, condition variables, joins and the like between many threads.
// Everything they protect is changed without atomic instructions.
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <semaphore.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define THREADS 8
#define ROUNDS 3000

static void check(int ok, const char *what) {
  if (!ok) {
    fprintf(stderr, "failed: %s\n", what);
    abort();
  }
}

static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static long counter;
static _Thread_local long mine;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static int initialized;
static void initialize(void) { initialized++; }

static void *count(void *argument) {
  pthread_once(&once, initialize);
  for (int i = 0; i < ROUNDS; i++) {
    pthread_mutex_lock(&mutex);
    counter++;
    pthread_mutex_unlock(&mutex);
    mine += (long)argument;
  }
  return (void *)mine;
}

// A bounded queue.
static pthread_mutex_t queue_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t not_empty = PTHREAD_COND_INITIALIZER, not_full = PTHREAD_COND_INITIALIZER;
static int queue[4], queued, head;

static void *produce(void *argument) {
  for (int i = 1; i <= ROUNDS; i++) {
    pthread_mutex_lock(&queue_mutex);
    while (queued == 4) pthread_cond_wait(&not_full, &queue_mutex);
    queue[(head + queued++) % 4] = i;
    pthread_cond_signal(&not_empty);
    pthread_mutex_unlock(&queue_mutex);
  }
  return NULL;
}

static void *consume(void *argument) {
  long sum = 0;
  for (int i = 0; i < ROUNDS; i++) {
    pthread_mutex_lock(&queue_mutex);
    while (queued == 0) pthread_cond_wait(&not_empty, &queue_mutex);
    sum += queue[head];
    head = (head + 1) % 4;
    queued--;
    pthread_cond_signal(&not_full);
    pthread_mutex_unlock(&queue_mutex);
  }
  return (void *)sum;
}

static pthread_rwlock_t rwlock = PTHREAD_RWLOCK_INITIALIZER;
static long first, second;

static void *read_or_write(void *argument) {
  for (int i = 0; i < ROUNDS; i++) {
    if ((i + (long)argument) % 4 == 0) {
      pthread_rwlock_wrlock(&rwlock);
      first++;
      second++;
      pthread_rwlock_unlock(&rwlock);
    } else {
      pthread_rwlock_rdlock(&rwlock);
      check(first == second, "rwlock");
      pthread_rwlock_unlock(&rwlock);
    }
  }
  return NULL;
}

static sem_t permits;
static pthread_barrier_t barrier;
static int inside, arrived;

static void *limited(void *argument) {
  __atomic_fetch_add(&arrived, 1, __ATOMIC_SEQ_CST);
  pthread_barrier_wait(&barrier);
  check(__atomic_load_n(&arrived, __ATOMIC_SEQ_CST) == THREADS, "barrier");
  for (int i = 0; i < 200; i++) {
    sem_wait(&permits);
    check(__atomic_fetch_add(&inside, 1, __ATOMIC_SEQ_CST) < 3, "semaphore");
    __atomic_fetch_sub(&inside, 1, __ATOMIC_SEQ_CST);
    sem_post(&permits);
  }
  return NULL;
}

// Threads that use the heap, and all descriptors of the program.
static int file;

static void *input_and_output(void *argument) {
  long number = (long)argument;
  char name[32], line[64], back[64];
  snprintf(name, sizeof name, "/data/own-%ld", number);
  for (int i = 0; i < 40; i++) {
    char *block = malloc(100 + i * 50);
    memset(block, (int)number, 100 + i * 50);
    int own = open(name, O_CREAT | O_RDWR | O_TRUNC, 0644);
    check(own >= 0, "open");
    int size = snprintf(line, sizeof line, "thread %ld round %02d\n", number, i);
    check(write(own, line, size) == size, "write");
    check(pread(own, back, size, 0) == size && !memcmp(line, back, size), "pread");
    check(close(own) == 0, "close");
    check(write(file, line, size) == size, "append");
    check(block[99 + i * 50] == number, "heap");
    free(block);
  }
  return NULL;
}

static void each(void *(*body)(void *), long results[THREADS]) {
  pthread_t threads[THREADS];
  for (long i = 0; i < THREADS; i++) check(pthread_create(&threads[i], NULL, body, (void *)i) == 0, "create");
  for (long i = 0; i < THREADS; i++) {
    void *result;
    check(pthread_join(threads[i], &result) == 0, "join");
    if (results) results[i] = (long)result;
  }
}

static void *nothing(void *argument) { return argument; }

int main(void) {
  long results[THREADS];
  each(count, results);
  check(counter == THREADS * ROUNDS && initialized == 1 && mine == 0, "mutex");
  for (long i = 0; i < THREADS; i++) check(results[i] == i * ROUNDS, "thread local");

  pthread_t producers[3], consumers[3];
  for (int i = 0; i < 3; i++) {
    pthread_create(&producers[i], NULL, produce, NULL);
    pthread_create(&consumers[i], NULL, consume, NULL);
  }
  long sum = 0;
  for (int i = 0; i < 3; i++) {
    void *result;
    pthread_join(producers[i], NULL);
    pthread_join(consumers[i], &result);
    sum += (long)result;
  }
  check(sum == 3L * ROUNDS * (ROUNDS + 1) / 2, "condition variables");

  each(read_or_write, NULL);
  check(first == second && first == THREADS * ROUNDS / 4, "rwlock total");

  sem_init(&permits, 0, 3);
  pthread_barrier_init(&barrier, NULL, THREADS);
  each(limited, NULL);

  file = open("/data/shared", O_CREAT | O_RDWR | O_APPEND, 0644);
  check(file >= 0, "open shared");
  each(input_and_output, NULL);
  check(lseek(file, 0, SEEK_END) == THREADS * 40 * 18, "size of the shared file");

  // More threads one after the other than may run at once.
  for (long i = 0; i < 100; i++) {
    pthread_t thread;
    void *result;
    check(pthread_create(&thread, NULL, nothing, (void *)i) == 0, "create again");
    pthread_join(thread, &result);
    check((long)result == i, "join again");
  }

  struct timespec until;
  clock_gettime(CLOCK_REALTIME, &until);
  until.tv_nsec += 20 * 1000 * 1000;
  if (until.tv_nsec >= 1000000000) until.tv_nsec -= 1000000000, until.tv_sec++;
  pthread_mutex_lock(&queue_mutex);
  check(pthread_cond_timedwait(&not_empty, &queue_mutex, &until) == ETIMEDOUT, "timed wait");
  pthread_mutex_unlock(&queue_mutex);
  puts("all is well");
  return 0;
}
