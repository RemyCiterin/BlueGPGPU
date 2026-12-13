.section .text.start
.global _start
_start:
 # Clear .bss section
  la t0, __bss_start
  la t1, __bss_end
  bgeu t0, t1, .bss_zero_loop_end
.bss_zero_loop:
  sb zero, (t0)
  addi t0, t0, 1
  bltu t0, t1, .bss_zero_loop
.bss_zero_loop_end:

  # setup stacks and tp
  li sp, -128
  csrr tp, mhartid

  addi sp, sp, -16
  call main
  addi sp, sp, 16
.infinite_loop:
  j .infinite_loop

.section .data
_sync:
  .word 0

#.section .data
#.align 4
#  .skip 0x1000000
#stack_top:
#  .skip 0x100
