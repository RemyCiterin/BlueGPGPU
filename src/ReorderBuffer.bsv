import RegFile::*;
import Vector::*;

typedef Bit#(TLog#(n)) ROBToken#(numeric type n);

// Contrary to CompletionBuffer.bsv, the methods doesn't conflicts
interface ReorderBuffer#(numeric type n, type a);
  (* always_ready *) method Bool canEnter;
  method ActionValue#(ROBToken#(n)) enter;
  method Action complete(ROBToken#(n) tok, a value);

  (* always_ready *) method Bool canDeq;
  (* always_ready *) method a first;
  method Action deq;
endinterface

module mkReorderBuffer(ReorderBuffer#(n, a)) provisos(Bits#(a, aW));
  Reg#(ROBToken#(n)) tail[2] <- mkCReg(2, 0);
  Reg#(Bool) empty[2] <- mkCReg(2, True);
  Reg#(Bool) full[2] <- mkCReg(2, False);
  Reg#(ROBToken#(n)) head <- mkReg(0);

  ROBToken#(n) high = fromInteger(valueof(n) - 1);
  RegFile#(ROBToken#(n), a) rf <- mkRegFileWCF(0, high);

  // Ensure complete is scheduled before enq so we can't perform two update with the same position
  // at the same cycle, instead we have to wait one cycle after enter to complete the operation
  RegFile#(ROBToken#(n), Bool) valids[2];
  valids[0] <- mkRegFileWCF(0, high);
  valids[1] <- mkRegFile(0, high);

  function ROBToken#(n) next(ROBToken#(n) tok) = tok == high ? 0 : tok + 1;

  method canEnter = !full[1];
  method ActionValue#(ROBToken#(n)) enter if (!full[1]);
    valids[1].upd(head, valids[0].sub(head));
    full[1] <= next(head) == tail[1];
    head <= next(head);
    empty[1] <= False;
    return head;
  endmethod

  method Action complete(ROBToken#(n) tok, a val);
    valids[0].upd(tok, !valids[1].sub(tok));
    rf.upd(tok, val);
  endmethod

  method first = rf.sub(tail[0]);
  method Bool canDeq = !empty[0] && (valids[0].sub(tail[0]) != valids[1].sub(tail[0]));
  method Action deq if (!empty[0] && (valids[0].sub(tail[0]) != valids[1].sub(tail[0])));
    empty[0] <= next(tail[0]) == head;
    tail[0] <= next(tail[0]);
    full[0] <= False;
  endmethod
endmodule

(* synthesize *)
module mkTestReorderBuffer(ReorderBuffer#(42, Bit#(32)));
  let ifc <- mkReorderBuffer;
  return ifc;
endmodule
