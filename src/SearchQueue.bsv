import Vector::*;

interface SearchQueue#(numeric type size, type a);
  method Action enq(a value);
  (* always_ready *) method Bool canEnq;

  (* always_ready *) method Bool canDeq;
  method Action deq;

  (* always_ready *) method Bool search(a value);
endinterface

module mkSearchQueue(SearchQueue#(size, a)) provisos(Eq#(a), Bits#(a, aW));
  Vector#(size, Reg#(a)) elems <- replicateM(mkRegU);
  Reg#(Bit#(size)) valids[2] <- mkCReg(2, 0);
  Integer max_idx = valueof(size)-1;

  method Bool canEnq = valids[1][0] == 0;
  method Action enq(a elem) if (valids[1][0] == 0);
    valids[1] <= (valids[1] >> 1) | (1 << (max_idx));
    for (Integer i=0; i < max_idx; i = i + 1) elems[i] <= elems[i+1];
    elems[max_idx] <= elem;
  endmethod

  method Bool canDeq = valids[0][max_idx] == 1;
  method Action deq if (valids[0][max_idx] == 1);
    valids[0] <= valids[0] & (valids[0]-1);
  endmethod

  method Bool search(a value);
    Bool result = False;
    for (Integer i=0; i < valueof(size); i = i + 1) begin
      if (valids[1][i] == 1 && elems[i] == value) result = True;
    end
    return result;
  endmethod
endmodule
