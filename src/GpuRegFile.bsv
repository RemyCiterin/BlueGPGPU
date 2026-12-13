import GpuInstr::*;
import Vector::*;

import FIFOF::*;
import BRAMCore::*;

import GpuTypes::*;

interface RR_IFC;
  method Action enq(Decode2RR req);
  method ActionValue#(RR2Exec) deq;
  (* always_ready *) method Bool canDeq;

  method Action writeBack(WB2RR wb);
endinterface

(* synthesize *)
module mkFullRegisterRead(RR_IFC);
  FIFOF#(Decode2RR) fifo <- mkLFIFOF;
  RR_IFC rf0 <- mkHalfRegisterRead;
  RR_IFC rf1 <- mkHalfRegisterRead;

  rule step;
    fifo.deq;
    let req = fifo.first;
    if (req.warp[0] == 0) rf0.enq(req);
    else rf1.enq(req);
  endrule

  method enq = fifo.enq;

  method canDeq = rf0.canDeq || rf1.canDeq;
  method ActionValue#(RR2Exec) deq;
    if (rf0.canDeq) begin
      let resp <- rf0.deq;
      return resp;
    end else begin
      let resp <- rf1.deq;
      return resp;
    end
  endmethod

  method Action writeBack(WB2RR req);
    rf0.writeBack(req);
    rf1.writeBack(req);
  endmethod
endmodule

(* synthesize *)
module mkHalfRegisterRead(RR_IFC);
  FIFOF#(Decode2RR) fifo <- mkLFIFOF;
  Reg#(Bit#(2)) state[2] <- mkCReg(2, 0);
  Reg#(Vector#(WarpSize, Bit#(32))) tmp <- mkRegU;

  Vector#(WarpSize, BRAM_DUAL_PORT#(Tuple2#(WarpId, Bit#(5)), Bit#(32)))
    regfile <- replicateM(mkBRAMCore2(numWarp*32, False));

  Vector#(WarpSize, Bit#(32)) response = newVector;
  for (Integer i=0; i < warpSize; i = i + 1)
    response[i] = regfile[i].a.read;

  function Action readReq(WarpId warp, ArchReg arch);
    action
      for (Integer i=0; i < warpSize; i = i + 1)
        regfile[i].a.put(False, tuple2(warp, arch.raw), ?);
    endaction
  endfunction

  rule step if (state[0] == 1);
    readReq(fifo.first.warp, fifo.first.instr.rs2);
    state[0] <= 'b11;
    tmp <= response;
  endrule

  method Action enq(Decode2RR req) if (state[1] == 0);
    readReq(req.warp, req.instr.rs1);
    state[1] <= 'b1;
    fifo.enq(req);
  endmethod

  method Bool canDeq = state[0] == 'b11 && fifo.notEmpty;
  method ActionValue#(RR2Exec) deq if (state[0] == 'b11);
    state[0] <= 0;
    fifo.deq;

    return RR2Exec{
      op1: fifo.first.instr.rs1.raw == 0 ? replicate(0) : tmp,
      op2: fifo.first.instr.rs2.raw == 0 ? replicate(0) : response,
      grant: fifo.first.grant,
      instr: fifo.first.instr,
      warp: fifo.first.warp,
      mask: fifo.first.mask,
      pc: fifo.first.pc
    };
  endmethod

  method Action writeBack(WB2RR req);
    for (Integer i=0; i < warpSize; i = i + 1) if (req.mask[i] == 1)
      regfile[i].b.put(True, tuple2(req.warp, req.instr.rd.raw), req.rd[i]);
  endmethod
endmodule
