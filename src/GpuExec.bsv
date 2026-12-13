import GpuInstr::*;
import GpuAlu::*;

import FIFOF::*;
import Vector::*;
import BuildList::*;

import GpuTypes::*;

interface EXEC_IFC;
  method Action enq(RR2Exec req, Bit#(64) instret, Bit#(64) cycle);
  method ActionValue#(Exec2WB) deq;
endinterface

(* synthesize *)
module mkExec(EXEC_IFC);
  Vector#(WarpSize, AluIfc) alus <- replicateM(mkAlu(True, True, True));

  FIFOF#(RR2Exec) fifo <- mkLFIFOF;
  Reg#(Bit#(64)) instret <- mkReg(0);
  Reg#(Bit#(64)) cycle <- mkReg(0);

  method Action enq(RR2Exec req, Bit#(64) ins, Bit#(64) clc);
    //$write("warp: %0d mask: %b instr: ", req.warp, req.mask);
    //displayRvInstr(req.instr);
    fifo.enq(req);

    for (Integer i=0; i < warpSize; i = i + 1) begin
      AluRequest alureq = AluRequest{
        instr: req.instr,
        rs1: req.op1[i],
        rs2: req.op2[i],
        pc: req.pc
      };

      alus[i].enter(alureq);
    end

    instret <= ins;
    cycle <= clc;
  endmethod

  method ActionValue#(Exec2WB) deq;
    RR2Exec req = fifo.first;
    fifo.deq;

    Exec2WB ret = Exec2WB{
      locked: req.instr.opcode == Sync ? req.mask & ~req.grant : 0,
      pc: replicate(?),
      rd: replicate(?),
      instr: req.instr,
      warp: req.warp,
      mask: req.mask,
      last: True
    };

    for (Integer i=0; i < warpSize; i = i + 1) begin
      ret.pc[i] = ret.locked[i] == 1 ? req.pc : alus[i].response.pc;
      ret.rd[i] = alus[i].response.rd;
      alus[i].deq;

      if (req.instr.opcode == NWarp) ret.rd[i] = fromInteger(numWarp);
      if (req.instr.opcode == SWarp) ret.rd[i] = fromInteger(warpSize);

      // martid access: return threadid
      if (List::elem(req.instr.opcode, lst(Csrrw, Csrrc, Csrrs))) begin
        if (req.instr.csr == 'hf14) ret.rd[i] = {0, req.warp, (WarpIdx)'(fromInteger(i))};
        if (req.instr.csr == 'hb02) ret.rd[i] = truncate(instret);
        if (req.instr.csr == 'hb00) ret.rd[i] = truncate(cycle);
      end
    end

    return ret;
  endmethod
endmodule
