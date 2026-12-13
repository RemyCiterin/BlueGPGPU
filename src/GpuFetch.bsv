import GpuTypes::*;
import GpuInstr::*;
import FIFOF::*;

import BRAMCore::*;

interface Fetch_IFC;
  (* always_ready *) method Bool canEnq;
  method Action enq(Scheduler2Fetch req);

  (* always_ready *) method Bool canDeq;
  method Fetch2Decode fetch2decode;
  method Action deq;
endinterface

(* synthesize *)
module mkFetch(Fetch_IFC);
  BRAM_PORT#(Bit#(32), Bit#(32)) bram <-
    mkBRAMCore1Load(itcmBytes / 4, False, "IMem.hex", False);
  FIFOF#(Scheduler2Fetch) fifo <- mkLFIFOF;

  method canEnq = fifo.notFull;
  method canDeq = fifo.notEmpty;
  method deq = fifo.deq;

  method Action enq(req);
    bram.put(False, (req.pc - 32'h80000000) / 4, ?);
    fifo.enq(req);
  endmethod

  method fetch2decode;
    return Fetch2Decode{
      grant: fifo.first.grant,
      mask: fifo.first.mask,
      warp: fifo.first.warp,
      pc: fifo.first.pc,
      instr: bram.read
    };
  endmethod
endmodule

interface Decode_IFC;
  method Action enq(Fetch2Decode req);
  method ActionValue#(Decode2RR) deq;
endinterface

(* synthesize *)
module mkDecode(Decode_IFC);
  FIFOF#(Fetch2Decode) fifo <- mkLFIFOF;

  method enq = fifo.enq;
  method ActionValue#(Decode2RR) deq;
    fifo.deq;
    return Decode2RR{
      instr: decodeRvInstr(fifo.first.instr),
      grant: fifo.first.grant,
      mask: fifo.first.mask,
      warp: fifo.first.warp,
      pc: fifo.first.pc
    };
  endmethod
endmodule
