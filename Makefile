TOP ?= src/Soc.bsv
BSIM_MODULE ?= mkSocSim
BUILD_MODULE ?= mkSoc
SIM_CYCLES ?= 1000000000

BUILD = build
BSIM = bsim
PACKAGES = ./src/:+
SIM_FILE = ./build/mkTop_sim

LIB = \
			$(BLUESPECDIR)/Verilog/SizedFIFO.v \
			$(BLUESPECDIR)/Verilog/SizedFIFO0.v \
			$(BLUESPECDIR)/Verilog/FIFOL10.v \
			$(BLUESPECDIR)/Verilog/FIFOL1.v \
			$(BLUESPECDIR)/Verilog/FIFOL2.v \
			$(BLUESPECDIR)/Verilog/FIFO1.v \
			$(BLUESPECDIR)/Verilog/FIFO2.v \
			$(BLUESPECDIR)/Verilog/FIFO20.v \
			$(BLUESPECDIR)/Verilog/FIFO10.v \
			$(BLUESPECDIR)/Verilog/BRAM1.v \
			$(BLUESPECDIR)/Verilog/BRAM2.v \
			$(BLUESPECDIR)/Verilog/BRAM1Load.v \
			$(BLUESPECDIR)/Verilog/BRAM2Load.v \
			$(BLUESPECDIR)/Verilog/BRAM1BE.v \
			$(BLUESPECDIR)/Verilog/BRAM2BE.v \
			$(BLUESPECDIR)/Verilog/BRAM1BELoad.v \
			$(BLUESPECDIR)/Verilog/BRAM2BELoad.v \
			$(BLUESPECDIR)/Verilog/RevertReg.v \
			$(BLUESPECDIR)/Verilog/RegFile.v \
			$(BLUESPECDIR)/Verilog/RegFileLoad.v \
			$(BLUESPECDIR)/Verilog/ClockDiv.v \
			$(BLUESPECDIR)/Verilog/SyncFIFO.v \
			$(BLUESPECDIR)/Verilog/SyncResetA.v


SOURCES = $(LIB) build/*.v src/top.v

BSC_FLAGS = -show-schedule -show-range-conflict -keep-fires -aggressive-conditions \
						-check-assert -no-warn-action-shadowing -sched-dot \
 						+RTS -K128M -RTS

SYNTH_FLAGS = -bdir $(BUILD) -vdir $(BUILD) -simdir $(BUILD) \
							-info-dir $(BUILD) -fdir $(BUILD)

BSIM_FLAGS = -bdir $(BSIM) -vdir $(BSIM) -simdir $(BSIM) -parallel-sim-link 4 \
							-info-dir $(BSIM) -fdir $(BSIM) -D BSIM -l pthread

DOT_FILES = $(shell ls ./build/*_combined_full.dot) \
	$(shell ls ./build/*_conflict.dot)

.PHONY: elf
elf:
	elf_to_hex/elf_to_hex_1024 soft/build/gpu_firmware.elf DMem1024.hex
	elf_to_hex/elf_to_hex_512 soft/build/gpu_firmware.elf DMem512.hex
	elf_to_hex/elf_to_hex_256 soft/build/gpu_firmware.elf DMem256.hex
	elf_to_hex/elf_to_hex_128 soft/build/gpu_firmware.elf DMem128.hex
	elf_to_hex/elf_to_hex_64 soft/build/gpu_firmware.elf DMem64.hex
	elf_to_hex/elf_to_hex_32 soft/build/gpu_firmware.elf DMem.hex
	elf_to_hex/elf_to_hex_32 soft/build/gpu_firmware.elf IMem.hex

.PHONY: dot
dot:
	$(foreach f, $(DOT_FILES), sed -i '/_init_register_file/d' $(f);)
	$(foreach f, $(DOT_FILES), sed -i '/_fifo_enqueue/d' $(f);)
	$(foreach f, $(DOT_FILES), sed -i '/_fifo_dequeue/d' $(f);)
	$(foreach f, $(DOT_FILES), sed -i '/_update_register_file/d' $(f);)
	$(foreach f, $(DOT_FILES), sed -i '/_canon/d' $(f);)
	$(foreach f, $(DOT_FILES), sed -i '/_block_ram_apply_read/d' $(f);)
	$(foreach f, $(DOT_FILES), sed -i '/_block_ram_apply_write/d' $(f);)
	$(foreach f, $(DOT_FILES), sed -i '/Sched /d' $(f);)

.PHONY: compile
compile:
	bsc \
		$(SYNTH_FLAGS) $(BSC_FLAGS) \
		-p $(PACKAGES) -verilog -u -g $(BUILD_MODULE) $(TOP)

.PHONY: iverilog
iverilog:
	iverilog -o build/test_sdram.vvp -s test_sdram \
		src/*.v build/*.v $(LIB)
	vvp build/test_sdram.vvp

.PHONY: build
build:
	cabal run systolic-array

.PHONY: compile_sim
compile_sim:
	bsc $(BSC_FLAGS) $(BSIM_FLAGS) -p $(PACKAGES) -sim -u -g $(BSIM_MODULE) $(TOP)
	bsc $(BSC_FLAGS) $(BSIM_FLAGS) -sim -e $(BSIM_MODULE) -o \
		$(BSIM)/bsim $(BSIM)/*.ba src/simulation.c

.PHONY: run
run:
	stdbuf -o0 -i0 ./bsim/bsim -m $(SIM_CYCLES)

.PHONY: sim
sim: compile_sim run

.PHONY: yosys_test
yosys_test:
	yosys \
		-DULX3S -q -p "synth_ecp5 -abc2 -top mkBlinky -json ./build/mkBlinky.json" \
		$(LIB) build/*.v

.PHONY: yosys
yosys:
	yosys \
		-DULX3S -q -p "synth_ecp5 -abc2 -top top -json ./build/mkTop.json" \
		$(LIB) build/*.v src/top_ulx3s.v

.PHONY: nextpnr
nextpnr:
	nextpnr-ecp5 --force --router router1 --timing-allow-fail --json ./build/mkTop.json \
		--lpf ulx3s.lpf --textcfg ./build/mkTop_out.config --85k --freq 25 --package CABGA381

.PHONY: ecppack
ecppack:
	ecppack --compress --svf-rowsize 100000 --svf ./build/mkTop.svf \
		./build/mkTop_out.config ./build/mkTop.bit

# Used to test the performance (FMAX and ressources) of a design named `mkTest` and ignoring the IO
# unconstrained pins of the FPGA (assign up-to 365 IO pins randomly)
.PHONY: test_fmax
test_fmax: compile
	yosys -DULX3S -q -p "synth_ecp5 -abc2 -top mkCache -json /tmp/test.json" \
		build/*.v $(LIB)
	nextpnr-ecp5 --force --timing-allow-fail --json /tmp/test.json --lpf ulx3s.lpf \
		--textcfg ./build/mkTop_out.config --85k --package CABGA381 --lpf-allow-unconstrained

.PHONY: clean
clean:
	rm -rf build/*
	rm -rf bsim/*
