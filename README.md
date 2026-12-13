# BlueGPGPU

BlueGPGPU is a 32-bit RISC-V based programmable GPGPU.

One of the challenges that come with designing a GPGPU is having a compiler as most compilers are
not designed with the constraints of GPUs in mind. In particular compilers may duplicate inline
assembly, making synchronization primitives and thread reconvergence harder to implement.
Due to those reasons most GPUs use custom architectures and require modified versions of GCC/LLVM.
Even other RISC-V based GPGPU require some modified versions of LLVM to tackle this issue.
This GPU is made with those issues in mind, and with the idea to offer a good thredaoff for small
GPUs.

## Compiler agnostic architecture

In order to run on unmodified compilers BlueGPGPU use two different techniques for warp
synchronization:

1. Explicit synchronization using special synchronization instruction
    `0b000000010000000000000000000001011`. But the compiler may duplicate such instructions due to
    optimizations, so the core is made such that a warp can start again when all the treads in a
    warp reached a synchronization instruction (not necessary the same).
2. Implicit synchronization (also known as thread reconvergence) is made by always choosing the
   thread with the smallest stack pointer/program counter (the concatenation of `pc` and `sp`).
   Doing so the core doesn't depends on compiler generated synchronization points.

