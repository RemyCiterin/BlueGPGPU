import GpuAlu::*;
import GpuInstr::*;
import Vector::*;

import FIFOF::*;
import SpecialFIFOs::*;
import ConfigReg::*;
import DReg::*;

import RegFile::*;
import BRAMCore::*;

import BuildList::*;

import GpuTypes::*;
import GpuFetch::*;
import GpuRegFile::*;
import GpuExec::*;
import GpuDMem::*;

interface Scheduler_IFC;
  method Action enq(SchedulerInput in);
  method ActionValue#(Scheduler2Fetch) deq;
  method Action writeBack(WB2Scheduler in);
  method Action init(WarpId warp, Bit#(32) pc);
endinterface

(* synthesize *)
module mkScheduler(Scheduler_IFC);
  // Port "a" for read and port "b" for writes
  Vector#(WarpSize, BRAM_DUAL_PORT#(WarpId, Bit#(32)))
    pcFile <- replicateM(mkBRAMCore2(numWarp, False));
  Vector#(WarpSize, BRAM_DUAL_PORT#(WarpId, Bit#(32)))
    spFile <- replicateM(mkBRAMCore2(numWarp, False));

  FIFOF#(SchedulerInput) stage0Q <- mkLFIFOF;
  FIFOF#(Tuple3#(SchedulerInput, WarpOperand, WarpOperand)) stage1Q <- mkLFIFOF;
  FIFOF#(Tuple3#(SchedulerInput, WarpOperand, Bit#(32))) stage2Q <- mkLFIFOF;

  rule stage1;
    WarpOperand sp = newVector;
    WarpOperand pc = newVector;
    for (Integer i=0; i < warpSize; i = i + 1) pc[i] = pcFile[i].a.read;
    for (Integer i=0; i < warpSize; i = i + 1) sp[i] = spFile[i].a.read;
    stage1Q.enq(tuple3(stage0Q.first, pc, sp));
    stage0Q.deq;
  endrule

  rule stage2;
    match {.req, .pc, .sp} = stage1Q.first;
    stage1Q.deq;

    List#(Bit#(64)) pairs = List::nil;
    for (Integer i=0; i < warpSize; i = i + 1) begin
      if (req.locked[i] == 0) pairs = List::cons({sp[i], pc[i]}, pairs);
      else pairs = List::cons('1, pairs);
    end

    // Use a binary tree to reduce the list, improve fmax
    match {.bestSp, .bestPc} = split(List::fold(min, pairs));

    stage2Q.enq(tuple3(req, pc, bestPc));
  endrule

  method Action init(WarpId warp, Bit#(32) pc);
    for (Integer i=0; i < warpSize; i = i + 1) pcFile[i].b.put(True, warp, pc);
    for (Integer i=0; i < warpSize; i = i + 1) spFile[i].b.put(True, warp, -16);
  endmethod

  method Action enq(SchedulerInput req);
    for (Integer i=0; i < warpSize; i = i + 1) pcFile[i].a.put(False, req.warp, ?);
    for (Integer i=0; i < warpSize; i = i + 1) spFile[i].a.put(False, req.warp, ?);
    stage0Q.enq(req);
  endmethod

  method ActionValue#(Scheduler2Fetch) deq;
    match {.req, .pcVec, .pc} = stage2Q.first;
    WarpMask mask = 0;
    stage2Q.deq;

    for (Integer i=0; i < warpSize; i = i + 1)
      mask[i] = (pcVec[i] == pc && req.locked[i] == 0) ? 1 : 0;

    return Scheduler2Fetch{
      grant: req.grant & mask,
      warp: req.warp,
      mask: mask,
      pc: pc
    };
  endmethod

  method Action writeBack(WB2Scheduler req);
    for (Integer i=0; i < warpSize; i = i + 1) if (req.mask[i] == 1) begin
      if (req.sp matches tagged Valid .sp) spFile[i].b.put(True, req.warp, sp[i]);
      pcFile[i].b.put(True, req.warp, req.pc[i]);
    end
  endmethod
endmodule

interface CoreIfc;
  method Bit#(32) program_counter;
endinterface

(* synthesize *)
module mkCore(CoreIfc);
  let fetch <- mkFetch;
  let decode <- mkDecode;
  let scheduler <- mkScheduler;
  let regfile <- mkFullRegisterRead;
  let memory <- mkMemoryUnit;
  let exec <- mkExec;

  Reg#(Bit#(16)) forwardProgress[2] <- mkCReg(2, 0);
  rule incr_forward_progress;
    forwardProgress[0] <= forwardProgress[0] + 1;
    if (forwardProgress[0] + 1 == 0) begin
      $display("deadlock");
      $finish;
    end
  endrule

  // Ensure we can schedule `scheduler` and `wb` at the same time
  FIFOF#(Exec2WB) wbQ <- mkFIFOF;

  Reg#(WarpId) warp <- mkReg(0);
  RegFile#(WarpId, WarpMask) lockedFile <- mkRegFileFull;
  RegFile#(WarpId, WarpMask) grantFile <- mkRegFileFull;
  Reg#(Bit#(NumWarp)) scoreboard[2] <- mkCReg(2, 0);

  Reg#(Bool) initDone <- mkReg(False);

  Reg#(Bit#(64)) cycle <- mkReg(0);
  Reg#(Bit#(64)) instret <- mkReg(0);
  rule incr_cycle; cycle <= cycle + 1; endrule

  rule init if (!initDone);
    scheduler.init(warp, 'h80000000);
    if (warp+1 == 0) initDone <= True;
    lockedFile.upd(warp, 0);
    grantFile.upd(warp, 0);
    warp <= warp + 1;
  endrule

  rule scheduler_in if (initDone && scoreboard[0][warp] == 0);
    scoreboard[0][warp] <= 1;
    scheduler.enq(SchedulerInput{
      locked: lockedFile.sub(warp),
      grant: grantFile.sub(warp),
      warp: warp
    });
    warp <= warp + 1;
  endrule

  rule scheduler2fetch if (initDone);
    let x <- scheduler.deq;
    fetch.enq(x);
  endrule

  rule fetch2decode;
    decode.enq(fetch.fetch2decode);
    fetch.deq;
  endrule

  rule decode2rr;
    let x <- decode.deq;
    regfile.enq(x);
  endrule

  rule rr2exec;
    let x <- regfile.deq;
    instret <= instret + zeroExtend(pack(countOnes(x.mask)));
    if (x.instr.isMemAccess) memory.enq(x);
    else exec.enq(x, instret, cycle);
  endrule

  rule mem2wb;
    let x <- memory.deq;
    wbQ.enq(x);
  endrule

  rule exec2wb;
    let x <- exec.deq;
    wbQ.enq(x);
  endrule

  Reg#(Bit#(32)) global_pc <- mkDReg(0);
  rule wb if (initDone);
    wbQ.deq;
    let req = wbQ.first;
    if (req.last) scoreboard[1][req.warp] <= 0;
    global_pc <= req.pc[0];

    scheduler.writeBack(WB2Scheduler{
      sp: req.instr.rd.raw == 2 ? Valid(req.rd) : Invalid,
      warp: req.warp,
      mask: req.mask,
      pc: req.pc
    });

    WarpMask locked = (lockedFile.sub(req.warp) & ~req.mask) | (req.locked & req.mask);

    if (locked == '1) lockedFile.upd(req.warp, 0);
    else lockedFile.upd(req.warp, locked);

    if (locked == '1) grantFile.upd(req.warp, '1);
    else grantFile.upd(req.warp, grantFile.sub(req.warp) & ~req.mask);

    forwardProgress[1] <= 0;

    regfile.writeBack(WB2RR{
      instr: req.instr,
      mask: req.mask,
      warp: req.warp,
      rd: req.rd
    });
  endrule

  method program_counter = global_pc;
endmodule


(* synthesize *)
module mkTest(CoreIfc);
  let ifc <- mkCore;
  return ifc;
endmodule
