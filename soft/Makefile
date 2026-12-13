#CFLAGS =	-march=rv32im_zicsr -mabi=ilp32 -fno-builtin \
					-ffreestanding -nostdlib -O3
#CC = riscv32-none-elf-gcc
#LD = riscv32-none-elf-ld
#
#.PHONY: compile
#compile:
#	$(CC) $(CFLAGS) -Tsrc/linker.ld -Isrc \
#		-o build/gpu_firmware.elf src/*.c src/*.s -lgcc
#	riscv32-none-elf-objdump build/gpu_firmware.elf -D > firmware.s

all: compile objdump hex

compiler_rt:
	echo 'comptime { _ = @import("std"); }' > build/dummy.zig
	zig build-lib build/dummy.zig \
	  -target riscv32-freestanding \
	  -mcpu=generic_rv32+m \
	  -fcompiler-rt \
		-femit-bin=build/libcompiler_rt.a \
	  -OReleaseSmall


compile: compiler_rt
	# No cache to fix issues with ".incbin src/test.lua"
	zig cc --target=riscv32-freestanding-none -mcpu=generic_rv32+m \
		-ffreestanding -nostdlib src/*.c src/init.s -Tsrc/linker.ld \
		-o build/main -fno-sanitize=undefined -I src \
		-Wimplicit-function-declaration ./build/libcompiler_rt.a \
		--no-warnings -Wa -MD -Os

qemu:
	qemu-system-riscv32 \
  	-M virt -serial stdio -display \
  	none -m 1024M -bios none \
  	-kernel build/main \
  	-cpu rv32,pmp=false -smp 1

qemu_gdb:
	qemu-system-riscv32 \
  	-machine virt \
  	-bios none \
  	-nographic \
  	-kernel build/main \
		-smp 1 \
		-m 1G -s -S

hex:
	../elf_to_hex/elf_to_hex_32 build/main ../IMem.hex
	../elf_to_hex/elf_to_hex_32 build/main ../DMem.hex
	../elf_to_hex/elf_to_hex_64 build/main ../DMem64.hex
	../elf_to_hex/elf_to_hex_128 build/main ../DMem128.hex
	../elf_to_hex/elf_to_hex_256 build/main ../DMem256.hex
	../elf_to_hex/elf_to_hex_512 build/main ../DMem512.hex
	../elf_to_hex/elf_to_hex_1024 build/main ../DMem1024.hex

objdump:
	@echo "Objdump"
	riscv32-none-elf-objdump -d build/main > build/firmware.asm

clean:
	@echo "Clean"
	@rm -f ./build/*
