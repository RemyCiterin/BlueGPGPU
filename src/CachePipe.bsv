import BRAMCore :: *;
import RegFile :: *;
import Assert :: *;
import Vector :: *;

import StmtFSM::*;

// The `dirty` field means that a `tag` has been modified in the same set since the `enq` method was
// called for the request. As a consequence the tag may not be up to date and the request must be
// canceled. Doing so (if forwarding is high), one can perform multiple consecutive requests with
// the same set.
interface CachePipe
  #(numeric type tagW, numeric type ways, numeric type setW, type payload, type req);

  (* always_ready *) method Bool canEnter;
  method Action enter(Bit#(tagW) tag, Bit#(setW) set, Maybe#(Bit#(TLog#(ways))) way, req request);

  method Action deq
    (Bool wrTag, Bool wrPayload, Maybe#(Bit#(tagW)) newTag, payload payload);
  (* always_ready *) method Maybe#(Bit#(tagW)) tag;
  (* always_ready *) method Bit#(TLog#(ways)) way;
  (* always_ready *) method payload data;
  (* always_ready *) method Bool dirty;
  (* always_ready *) method Bool valid;
  (* always_ready *) method req _read;
endinterface

(* synthesize *)
module mkTestCachePipe(CachePipe#(16, 32, 8, Bit#(256), void));
  let ifc <- mkCachePipe(False);
  return ifc;
endmodule

// 3-cycle latency cache pipeline, this pipeline is optimised for FMAX, in particular it doesn't
// check for hazard. The caller must ensure it never contains two requests for the same set.
module mkCachePipe#(Bool forwarding) (CachePipe#(tagW, ways, setW, payload, req))
  provisos(
    Bits#(payload, payloadW),
    Bits#(req, reqW),
    Alias#(Bit#(TLog#(ways)), way),
    Alias#(Bit#(tagW), tag),
    Alias#(Bit#(setW), set)
  );

  ///////////////////////////////////////////////////////////////////////////////////////
  // Forwarding from deq to previous stage
  ///////////////////////////////////////////////////////////////////////////////////////
  RWire#(Tuple3#(way, set, payload)) forward_payload_update <- mkRWire;
  RWire#(Tuple3#(way, set, Maybe#(tag))) forward_tag_update <- mkRWire;
  Maybe#(set) dirty_set = case (forward_tag_update.wget) matches
    tagged Valid {.*, .set, .*} : Valid(set);
    Invalid : Invalid;
  endcase;

  ///////////////////////////////////////////////////////////////////////////////////////
  // Random remplacement policy
  ///////////////////////////////////////////////////////////////////////////////////////
  Reg#(way) randomWay <- mkReg(0);

  ///////////////////////////////////////////////////////////////////////////////////////
  // Tags
  ///////////////////////////////////////////////////////////////////////////////////////
  Vector#(ways, RegFile#(set, Maybe#(tag))) tagRams <-
    replicateM(mkRegFileWCF(0, fromInteger(2**valueof(setW)-1)));
  Vector#(ways, Reg#(Maybe#(tag))) tagRegs <- replicateM(mkRegU);

  ///////////////////////////////////////////////////////////////////////////////////////
  // Initialization
  ///////////////////////////////////////////////////////////////////////////////////////
  Reg#(Bool) init <- mkReg(False);
  Reg#(set) initSet <- mkReg(0);

  rule init_rl if (!init);
    for (Integer i=0; i < valueof(ways); i = i + 1) begin
      tagRams[i].upd(initSet, Invalid);
    end

    initSet <= initSet + 1;
    if (initSet + 1 == 0) init <= True;
  endrule

  ///////////////////////////////////////////////////////////////////////////////////////
  // Data rams (may contains cache lines and metadata like states, owners)
  ///////////////////////////////////////////////////////////////////////////////////////
  BRAM_DUAL_PORT#(Bit#(TAdd#(TLog#(ways), setW)), payload)
    payloadRams <- mkBRAMCore2(valueof(ways) * 2**valueof(setW), False);

  ///////////////////////////////////////////////////////////////////////////////////////
  // Stage 1 states
  ///////////////////////////////////////////////////////////////////////////////////////
  Reg#(Bool) stage1_valid[2] <- mkCReg(2, False);
  Reg#(Maybe#(Tuple2#(way, payload))) stage1_forwarded <- mkRegU;
  Reg#(Tuple2#(tag, set)) stage1_address <- mkRegU;
  Reg#(Maybe#(way)) stage1_way <- mkRegU;
  Reg#(req) stage1_request <- mkRegU;

  ///////////////////////////////////////////////////////////////////////////////////////
  // Stage 2 states
  ///////////////////////////////////////////////////////////////////////////////////////
  Reg#(Bool) stage2_valid[2] <- mkCReg(2, False);
  Reg#(Maybe#(payload)) stage2_forwarded <- mkRegU;
  Reg#(Tuple2#(tag, set)) stage2_address <- mkRegU;
  Reg#(Maybe#(tag)) stage2_tag <- mkRegU;
  Reg#(req) stage2_request <- mkRegU;
  Reg#(Bool) stage2_dirty <- mkRegU;
  Reg#(way) stage2_way <- mkRegU;

  ///////////////////////////////////////////////////////////////////////////////////////
  // Stage 3 states
  ///////////////////////////////////////////////////////////////////////////////////////
  Reg#(Bool) stage3_valid[2] <- mkCReg(2, False);
  Reg#(Tuple2#(tag, set)) stage3_address <- mkRegU;
  Reg#(Maybe#(payload)) stage3_forwarded <- mkRegU;
  Reg#(Maybe#(tag)) stage3_tag <- mkRegU;
  Reg#(payload) stage3_payload <- mkRegU;
  Reg#(req) stage3_request <- mkRegU;
  Reg#(Bool) stage3_dirty <- mkRegU;
  Reg#(way) stage3_way <- mkRegU;

  ///////////////////////////////////////////////////////////////////////////////////////
  // Stage 1
  ///////////////////////////////////////////////////////////////////////////////////////
  (* fire_when_enabled, no_implicit_conditions *)
  rule matching if (stage1_valid[0] && !stage2_valid[1] && init);
    stage1_valid[0] <= False;
    stage2_valid[1] <= True;

    Maybe#(tag) t = tagRegs[randomWay];
    way w = randomWay;

    for (Integer i=0; i < valueof(ways); i = i + 1) begin
      if (tagRegs[i] == Valid(stage1_address.fst)) begin
        w = fromInteger(i);
        t = tagRegs[i];
      end
    end

    if (isValid(stage1_way)) begin
      w = validValue(stage1_way);
      t = tagRegs[w];
    end

    payloadRams.a.put(False, {w, stage1_address.snd}, ?);
    stage2_dirty <= dirty_set == Valid(stage1_address.snd);
    stage2_request <= stage1_request;
    stage2_address <= stage1_address;
    stage2_way <= w;
    stage2_tag <= t;

    // Forwarding
    if (
      forward_payload_update.wget matches tagged Valid {.way, .set, .payload} &&&
      way == w && set == stage1_address.snd
    ) begin
      stage2_forwarded <= Valid(payload);
    end else if (stage1_forwarded matches tagged Valid {.way, .payload} &&& way == w) begin
      stage2_forwarded <= Valid(payload);
    end else begin
      stage2_forwarded <= Invalid;
    end
  endrule

  ///////////////////////////////////////////////////////////////////////////////////////
  // Stage 2
  ///////////////////////////////////////////////////////////////////////////////////////
  (* fire_when_enabled, no_implicit_conditions *)
  rule buffer_payload_output if (stage2_valid[0] && !stage3_valid[1] && init);
    stage2_valid[0] <= False;
    stage3_valid[1] <= True;

    stage3_dirty <= dirty_set == Valid(stage2_address.snd) || stage2_dirty;
    stage3_payload <= payloadRams.a.read;
    stage3_request <= stage2_request;
    stage3_address <= stage2_address;
    stage3_way <= stage2_way;
    stage3_tag <= stage2_tag;

    // Forwarding
    if (
      forward_payload_update.wget matches tagged Valid {.way, .set, .payload} &&&
      way == stage2_way && set == stage2_address.snd
    ) begin
      stage3_forwarded <= Valid(payload);
    end else begin
      stage3_forwarded <= stage2_forwarded;
    end
  endrule

  ///////////////////////////////////////////////////////////////////////////////////////
  // Stage 3
  ///////////////////////////////////////////////////////////////////////////////////////
  method data = isValid(stage3_forwarded) && forwarding ?
    validValue(stage3_forwarded) : stage3_payload;
  method valid = stage3_valid[0] && init;
  method _read = stage3_request;
  method dirty = stage3_dirty;
  method tag = stage3_tag;
  method way = stage3_way;

  method Action deq(Bool wrTag, Bool wrPayload, Maybe#(tag) newTag, payload payload)
    if (stage3_valid[0] && init);
    stage3_valid[0] <= False;

    if (wrTag) tagRams[stage3_way].upd(stage3_address.snd, newTag);
    if (wrPayload) payloadRams.b.put(True, {stage3_way, stage3_address.snd}, payload);

    if (wrTag && forwarding)
      forward_tag_update.wset(tuple3(stage3_way, stage3_address.snd, newTag));
    if (wrPayload && forwarding)
      forward_payload_update.wset(tuple3(stage3_way, stage3_address.snd, payload));
  endmethod

  ///////////////////////////////////////////////////////////////////////////////////////
  // Stage 0
  ///////////////////////////////////////////////////////////////////////////////////////
  method canEnter = !stage1_valid[1] && init;

  method Action enter(tag t, set s, Maybe#(way) w, req request) if (!stage1_valid[1] && init);
    stage1_address <= tuple2(t, s);
    randomWay <= randomWay + 1;
    stage1_request <= request;
    stage1_valid[1] <= True;
    stage1_way <= w;

    // Forwarding / hazard detection
    for (Integer i=0; i < valueof(ways); i = i + 1) begin
      Maybe#(tag) out = tagRams[i].sub(s);

      if (
        forward_tag_update.wget matches tagged Valid {.way, .set, .tag} &&&
        set == s && way == fromInteger(i)
      ) begin
        out = tag;
      end

      tagRegs[i] <= out;
    end

    if (forward_payload_update.wget matches tagged Valid {.way, .set, .payload} &&& set == s)
      stage1_forwarded <= Valid(tuple2(way, payload));
    else stage1_forwarded <= Invalid;
  endmethod
endmodule
