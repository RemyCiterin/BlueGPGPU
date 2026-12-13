#include <stdint.h>
#include <stdbool.h>
#include "stdlib.h"
#include "stats.h"
#include "geometry.h"

void sync() {
  asm volatile (".insn r CUSTOM_0, 0x0, 0x0, zero, zero, zero");
}

int NumWarps() {
  int ret;
  asm (".insn r CUSTOM_0, 0x0, 0x1, %[ret], zero, zero": [ret]"=r"(ret));
  return ret;
}

int WarpSize() {
  int ret;
  asm (".insn r CUSTOM_0, 0x0, 0x2, %[ret], zero, zero": [ret]"=r"(ret));
  return ret;
}

void foo(int x) {
  if (x == 0) sync();
  else foo(x-1);
}

#define SIZE 32
int matA[SIZE][SIZE] __attribute__((aligned(32))) __attribute__((section(".data")));
int matB[SIZE][SIZE] __attribute__((aligned(32))) __attribute__((section(".data")));
int matC[SIZE][SIZE] __attribute__((aligned(32))) __attribute__((section(".data")));

static inline int thread() {
  int ret;
  asm volatile ("mv %[ret],tp":[ret]"=r"(ret));
  return ret;
}

int main() {
  timestamp_t before;
  timestamp_t after;
  init_timestamp(&before);

  int register tp = thread();

  for (int i=0; i < SIZE; i++) {
    for (int j=0; j < SIZE; j++) {
      matC[i][j] += matA[i][tp] * matB[j][tp];
    }
  }

  sync();

  init_timestamp(&after);
  if (tp == 0) print_stats(0, &before, &after);
  if (tp == 0) printf("warps: %d size: %d\n", NumWarps(), WarpSize());
  if (tp == 0) printf("IPC: %d%\n",
      (100 * (after.instret - before.instret)) / (after.cycle - before.cycle));
}
