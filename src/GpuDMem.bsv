import Connectable::*;
import BuildVector::*;
import GpuInstr::*;
import Vector::*;
import GpuAlu::*;

import ClientServer::*;
import GetPut::*;
import FIFOF::*;
import Fifo::*;

import BRAMCore::*;
import BuildVector::*;

import GpuTypes::*;
import GpuCache::*;

// A coalescing request combine the request of multiple threads of a warp, doing so we can do one
// request in the best case instead of doing `WarpSize` independent requests.
//
// The combined request use the concept of leader, the leader if the smallest warp id of the active
// threads in the combined request.
//
// Coalescing strategies:
// - same address: multiple lanes use the exact same address
// - same block: `address[leader][31:2+logBWords] == address[i][31:2+logBWords]` and:
//    byte mode: `accressWidth == Byte` and `address[leader][logBWords-1:0] == i` and
//      `address[leader][logBWords+1:logBWords] == address[i][logBWords+1:logBWords]`
//    half mode: `accressWidth == Half` and `address[leader][logBWords:1] == i` and
//      `address[leader][logBWords+1] == address[i][logBWords+1]`
//    word mode: `address[leader][logBWords+1:2] == i` and
//      `address[leader][1:0] == address[i][1:0]`
//
// The last constraint doesn't enforce the access mode to allow efficient non-word word-interleaved
// stack accesses.

typedef Vector#(WarpSize, Bit#(32)) WarpOperand;

typedef union tagged {
  // The threads requested consecutives bytes. The i-th thread requested data aligned to i bytes.
  void SameBlockByte;

  // The threads requested consecutives halves. The i-th thread requested data aligned to 2*i bytes.
  void SameBlockHalf;

  // The threads requested consecutives words, this word can be then use to only use a portion of it
  // (byte of half). The i-th thread requested word is aligned to 2*i bytes.
  void SameBlockWord;

  // All the threads requested the same memory words, the strategy store the index of the leader
  WarpIdx SameAddress;
} Strategy deriving(Bits, FShow, Eq);

typedef struct {
  WarpId warp;
  WarpMask mask;
  RvInstr instr;
  Strategy strategy;
  Bit#(32) pc;
  Bit#(TDiv#(DataBusWidth,8)) strb;
  Bit#(DataBusWidth) data;

  // Address of the leader (necessary the smallest address of the warp)
  Bit#(32) address;
  Bool last;
} CoalescedMemop deriving(Bits);

// Return the masks of SIMT lanes that satisfy a strategy given the leader address
function WarpMask coalescingEval(
  WarpMask actives,
  WarpMask leader,
  RvInstr instr,
  Strategy strategy,
  Bit#(32) address,
  WarpOperand addresses
);
  Vector#(WarpSize, Bool) mask = replicate(False);
  Integer width = logWarpSize;

  for (Integer i=0; i < warpSize; i = i + 1) begin
    case (strategy) matches
      tagged SameAddress .* : begin
        mask[i] = addresses[i] == address;
      end
      SameBlockWord : begin
        mask[i] = WarpIdx'(addresses[i][width+1:2]) == fromInteger(i) &&
          addresses[i][1:0] == address[1:0];
      end
      SameBlockHalf : begin
        mask[i] = WarpIdx'(addresses[i][width:1]) == fromInteger(i) &&
          addresses[i][width+1] == address[width+1] &&
          instr.accessWidth == Half;
      end
      SameBlockByte : begin
        mask[i] = WarpIdx'(addresses[i][width-1:0]) == fromInteger(i) &&
          Bit#(2)'(addresses[i][width+1:width]) == address[width+1:width] &&
          instr.accessWidth == Byte;
      end
    endcase

    mask[i] = mask[i] &&
      Bit#(TSub#(30,LogWarpSize))'(address[31:width+2]) == addresses[i][31:width+2];
  end

  WarpMask ret = pack(mask) & actives;
  if ((ret & leader) == 0) ret = 0;
  return ret;
endfunction

function Bit#(TDiv#(DataBusWidth,8))
  coalescingMask(WarpMask actives, RvInstr instr, Strategy strategy, Bit#(32) address);

  case (strategy) matches
    SameBlockByte : begin
      Vector#(4, WarpMask) strb = replicate(0);
      Bit#(2) offset = address[logWarpSize+1:logWarpSize];
      for (Integer i=0; i < warpSize; i = i + 1)
        strb[offset][i] = actives[i];
      return pack(strb);
    end
    SameBlockHalf : begin
      Vector#(2, Vector#(WarpSize, Bit#(2))) strb = replicate(replicate(0));
      for (Integer i=0; i < warpSize; i = i + 1)
        strb[address[logWarpSize]][i] = {actives[i], actives[i]};
      return pack(strb);
    end
    SameBlockWord : begin
      Vector#(WarpSize, Bit#(4)) strb = replicate(0);
      for (Integer i=0; i < warpSize; i = i + 1) if (actives[i] == 1)
        strb[i] = memopMask(instr, address);
      return pack(strb);
    end
    tagged SameAddress .* : begin
      Vector#(WarpSize, Bit#(4)) strb = replicate(0);
      WarpIdx choosen_word = address[logWarpSize+1:2];
      strb[choosen_word] = memopMask(instr, address);
      return pack(strb);
    end
  endcase
endfunction

function Bit#(DataBusWidth) coalescingData(
  RvInstr instr, Strategy strategy, Bit#(32) address, WarpOperand data);

  case (strategy) matches
    SameBlockByte : begin
      Bit#(2) offset = address[logWarpSize+1:logWarpSize];
      Vector#(4, Vector#(WarpSize, Bit#(8))) bytes = replicate(replicate(?));
      for (Integer i=0; i < warpSize; i = i + 1)
        bytes[offset][i] = truncate(data[i]);
      return pack(bytes);
    end
    SameBlockHalf : begin
      Vector#(2, Vector#(WarpSize, Bit#(16))) halves = replicate(replicate(?));
      for (Integer i=0; i < warpSize; i = i + 1)
        halves[address[logWarpSize]][i] = truncate(data[i]);
      return pack(halves);
    end
    SameBlockWord : begin
      WarpOperand words = replicate(?);
      for (Integer i=0; i < warpSize; i = i + 1)
        words[i] = memopData(address, data[i]);
      return pack(words);
    end
    tagged SameAddress .id : begin
      return pack(replicate(memopData(address, data[id])));
    end
  endcase
endfunction

function WarpOperand coalescingRd(
  RvInstr instr, Strategy strategy, Bit#(32) address, Bit#(DataBusWidth) data);
  WarpOperand rd = ?;

  case (strategy) matches
    SameBlockByte : begin
      Bit#(2) offset = address[logWarpSize+1:logWarpSize];
      Vector#(4, Vector#(WarpSize, Bit#(8))) bytes = unpack(data);
      for (Integer i=0; i < warpSize; i = i + 1)
        rd[i] = instr.isUnsigned ? zeroExtend(bytes[offset][i]) : signExtend(bytes[offset][i]);
    end
    SameBlockHalf : begin
      Bit#(1) offset = address[logWarpSize];
      Vector#(2, Vector#(WarpSize, Bit#(16))) halves = unpack(data);
      for (Integer i=0; i < warpSize; i = i + 1)
        rd[i] = instr.isUnsigned ? zeroExtend(halves[offset][i]) : signExtend(halves[offset][i]);
    end
    SameBlockWord : begin
      WarpOperand words = unpack(data);
      for (Integer i=0; i < warpSize; i = i + 1)
        rd[i] = memopRd(instr, address, words[i]);
    end
    tagged SameAddress .* : begin
      WarpOperand words = unpack(data);
      WarpIdx choosen_word = address[logWarpSize+1:2];
      rd = replicate(memopRd(instr, address, words[choosen_word]));
    end
  endcase

  return rd;
endfunction

interface CoalescingUnit_IFC;
  method Action enq(RR2Exec req);
  interface FifoO#(CoalescedMemop) response;
endinterface

(* synthesize *)
module mkCoalescingUnit(CoalescingUnit_IFC);
  // Stage list:
  // 1. consume requests
  // 2. compute addresses / retry previous uncoalesced requests
  // 3. compute leader request
  // 4. evaluate and choose strategies, send remaining lanes to stage 1
  // 5. compute coalesced requests (strb and data)

  FIFOF#(RR2Exec) fifo1 <- mkLFIFOF;
  FIFOF#(Tuple2#(RR2Exec, WarpOperand)) fifo2 <- mkLFIFOF;
  FIFOF#(Tuple5#(RR2Exec, WarpOperand, WarpMask, WarpIdx, Bit#(32))) fifo3 <- mkLFIFOF;
  FIFOF#(Tuple4#(RR2Exec, Strategy, Bit#(32), Bool)) fifo4 <- mkLFIFOF;
  FIFOF#(CoalescedMemop) fifo5 <- mkLFIFOF;

  Fifo#(2, Tuple2#(RR2Exec, WarpOperand)) retryQ <- mkFifo;

  function Bit#(32) interleaveStackAddress(Bit#(32) addr, WarpId id, WarpIdx idx);
    Bit#(TSub#(LogStackSize, 2)) stack_offset = addr[logStackSize-1:2];
    Bit#(TSub#(32, LogStackSize)) msbs = addr[31:logStackSize];
    Bit#(2) word_offset = addr[1:0];

    if (msbs == -1) begin
      return {-1, stack_offset, id, idx, word_offset};
    end else return addr;
  endfunction

  rule stage1 if (!retryQ.canDeq);
    let req = fifo1.first;
    WarpOperand addresses = newVector;
    for (Integer i=0; i < warpSize; i = i + 1)
      addresses[i] = interleaveStackAddress(req.op1[i] + req.instr.imm, req.warp, fromInteger(i));
    fifo2.enq(tuple2(req, addresses));
    fifo1.deq;
  endrule

  rule retry;
    fifo2.enq(retryQ.first);
    retryQ.deq;
  endrule

  rule stage2;
    match {.req, .addresses} = fifo2.first;
    WarpMask leader_mask = req.mask & ~(req.mask - 1);
    WarpIdx leader_idx = pack(truncate(countZerosLSB(req.mask)));
    fifo3.enq(tuple5(req, addresses, leader_mask, leader_idx, addresses[leader_idx]));
    fifo2.deq;
  endrule

  Bit#(32) laneMask = ~(fromInteger(dataBusWidth/8)-1);

  function WarpMask clearLsb(WarpMask mask) = mask & (mask - 1);

  rule stage3;
    match {.req, .addresses, .leader_mask, .leader_idx, .leader_address} = fifo3.first;

    // Evaluate each strategy
    WarpMask same_address_mask = coalescingEval(
      req.mask, leader_mask, req.instr, SameAddress(leader_idx), leader_address, addresses);
    WarpMask same_block_byte_mask = coalescingEval(
      req.mask, leader_mask, req.instr, SameBlockByte, leader_address, addresses);
    WarpMask same_block_half_mask = coalescingEval(
      req.mask, leader_mask, req.instr, SameBlockHalf, leader_address, addresses);
    WarpMask same_block_word_mask = coalescingEval(
      req.mask, leader_mask, req.instr, SameBlockWord, leader_address, addresses);

    // Choose the current strategy
    WarpMask actives;
    Strategy strategy;
    if (clearLsb(same_block_word_mask) != 0) begin
      actives = same_block_word_mask;
      strategy = SameBlockWord;
    end else if (clearLsb(same_block_half_mask) != 0) begin
      actives = same_block_half_mask;
      strategy = SameBlockHalf;
    end else if (clearLsb(same_block_byte_mask) != 0) begin
      actives = same_block_byte_mask;
      strategy = SameBlockByte;
    end else begin
      strategy = SameAddress(leader_idx);
      actives = same_address_mask;
    end

    if (actives == 0) begin
      $display("ERROR: actives reach zero");
      $finish;
    end

    // Sequential operations for MMIO
    if (leader_address < 'h80000000) actives = leader_mask;

    Bool last = actives == req.mask;

    if (!last) begin
      RR2Exec retry_req = req;
      retry_req.mask = req.mask & ~actives;
      retryQ.enq(tuple2(retry_req, addresses));
    end

    req.mask = actives;
    fifo4.enq(tuple4(req, strategy, leader_address, last));
    fifo3.deq;
  endrule

  rule stage4;
    match {.req, .strategy, .address, .last} = fifo4.first;
    fifo4.deq;

    WarpOperand op2 = newVector;
    for (Integer i=0; i < warpSize; i = i + 1) op2[i] = req.op2[i];

    Vector#(WarpSize, Bit#(TSub#(TLog#(DataBusWidth),3))) offset = newVector;
    Bit#(TDiv#(DataBusWidth,8)) strb = coalescingMask(req.mask, req.instr, strategy, address);
    Bit#(DataBusWidth) data = coalescingData(req.instr, strategy, address, op2);

    fifo5.enq(CoalescedMemop{
      strategy: strategy,
      address: address,
      instr: req.instr,
      warp: req.warp,
      mask: req.mask,
      last: last,
      pc: req.pc,
      data: data,
      strb: strb
    });
  endrule

  method enq = fifo1.enq;
  interface FifoO response;
    method canDeq = fifo5.notEmpty;
    method first = fifo5.first;
    method deq = fifo5.deq;
  endinterface
endmodule

typedef struct {
  Bit#(32) minAddress;
  Bit#(32) maxAddress;
} DMemRegion;

module mkDMemInterconnect#(Vector#(n, DMemRegion) conf, DMemMaster master)
  (Vector#(n, DMemMaster));

  Fifo#(16, Bit#(TLog#(n))) tagQ <- mkFifo;

  FIFOF#(DMemRequest) request <- mkFIFOF;
  FIFOF#(DMemRequest) response <- mkFIFOF;

  Vector#(n, DMemMaster) masters = newVector;
  for (Integer i=0; i < valueof(n); i = i + 1) begin
    Bool guard =
      conf[i].minAddress <= master.request.first.address &&
      master.request.first.address <= conf[i].maxAddress &&
      tagQ.canEnq;

    masters[i] = interface DMemMaster;
      interface FifoO request;
        method Action deq if (guard);
          tagQ.enq(fromInteger(i));
          master.request.deq;
        endmethod

        method canDeq = master.request.canDeq ? guard : False;
        method first = master.request.first;
      endinterface

      interface FifoI response;
        method Bool canEnq =
          tagQ.canDeq ? tagQ.first == fromInteger(i) && master.response.canEnq : False;

        method Action enq(DMemResponse resp) if (tagQ.first == fromInteger(i));
          master.response.enq(resp);
          tagQ.deq;
        endmethod
      endinterface
    endinterface;
  end

  return masters;
endmodule

(* synthesize *)
module mkDTCM(DMemSlave);
  String file_name = case (dataBusWidth) matches
    1024 : "DMem1024.hex";
    512 : "DMem512.hex";
    256 : "DMem256.hex";
    128 : "DMem128.hex";
    64 : "DMem64.hex";
    32 : "DMem.hex";
  endcase;

  BRAM_PORT_BE#(Bit#(32), Bit#(DataBusWidth), TDiv#(DataBusWidth,8))
    dmem <- mkBRAMCore1BELoad(dtcmBytes / (dataBusWidth / 8), False, file_name, False);

  FIFOF#(void) stage1 <- mkLFIFOF;
  FIFOF#(Bit#(DataBusWidth)) stage2 <- mkLFIFOF;

  rule stage1to2;
    stage2.enq(dmem.read);
    stage1.deq;
  endrule

  interface FifoI request;
    method canEnq = stage1.notFull;
    method Action enq(DMemRequest req);
      let dmem_address = (req.address - 'h80000000) >> log2(dataBusWidth/8);
      stage1.enq(?);

      if (req.address >= 'h80000000) begin
        if (req.writeEnable) dmem.put(req.strb, dmem_address, req.data);
        else dmem.put(0, dmem_address, ?);
      end

      if (req.address == 'h10000000) begin
        $write("%c", req.data[7:0]);
      end
    endmethod
  endinterface

  interface FifoO response;
    method deq = stage2.deq;
    method canDeq = stage2.notEmpty;
    method first = DMemResponse{data: stage2.first};
  endinterface
endmodule

(* synthesize *)
module mkStacks(DMemSlave);
  Integer bytes_per_lane = dataBusWidth / 8;
  Integer stacks_mem_bytes = stackSize * numWarp * warpSize;
  BRAM_PORT_BE#(Bit#(32), Bit#(DataBusWidth), TDiv#(DataBusWidth,8))
    stacks <- mkBRAMCore1BE(stacks_mem_bytes / bytes_per_lane, False);

  FIFOF#(void) stage1 <- mkLFIFOF;
  FIFOF#(Bit#(DataBusWidth)) stage2 <- mkLFIFOF;

  rule stage1to2;
    stage2.enq(stacks.read);
    stage1.deq;
  endrule

  interface FifoI request;
    method canEnq = stage1.notFull;
    method Action enq(DMemRequest req);
      let stack_address = (req.address - stacksMinAddress) >> log2(dataBusWidth/8);
      if (req.writeEnable) stacks.put(req.strb, stack_address, req.data);
      else stacks.put(0, stack_address, ?);
      stage1.enq(?);
    endmethod
  endinterface

  interface FifoO response;
    method deq = stage2.deq;
    method canDeq = stage2.notEmpty;
    method first = DMemResponse{data: stage2.first};
  endinterface
endmodule

interface MemoryUnit_IFC;
  method Action enq(RR2Exec req);
  method ActionValue#(Exec2WB) deq;
endinterface

(* synthesize *)
module mkMemoryUnit(MemoryUnit_IFC);
  CoalescingUnit_IFC coalescing <- mkCoalescingUnit;

  Fifo#(32, CoalescedMemop) memopQ <- mkFifo;
  Fifo#(1, DMemResponse) responseQ <- mkPipelineFifo;

  Vector#(2, DMemRegion) regions = vec(
    DMemRegion{minAddress:0, maxAddress:stacksMinAddress-1},
    DMemRegion{minAddress:stacksMinAddress, maxAddress:stacksMaxAddress}
  );

  DMemMaster master = interface DMemMaster;
    interface response = toFifoI(responseQ);
    interface FifoO request;
      method Bool canDeq = coalescing.response.canDeq && memopQ.canEnq;
      method DMemRequest first = DMemRequest{
        writeEnable: coalescing.response.first.instr.opcode == Store,
        address: coalescing.response.first.address,
        data: coalescing.response.first.data,
        strb: coalescing.response.first.strb
      };

      method Action deq;
        memopQ.enq(coalescing.response.first);
        coalescing.response.deq;
      endmethod
    endinterface
  endinterface;

  Vector#(2, DMemMaster) masters <- mkDMemInterconnect(regions, master);

  DMemSlave stacks <- mkStacks;
  Cache_IFC cache <- mkCache;
  DMemSlave tcm <- mkDTCM;

  if (useCache) begin
    mkConnection(cache.master.request, tcm.request);
    mkConnection(tcm.response, cache.master.response);
    mkConnection(masters[0].request, cache.slave.request);
    mkConnection(cache.slave.response, masters[0].response);
  end else begin
    mkConnection(masters[0].request, tcm.request);
    mkConnection(tcm.response, masters[0].response);
  end

  mkConnection(masters[1].request, stacks.request);
  mkConnection(stacks.response, masters[1].response);

  method Action enq(RR2Exec req);
    coalescing.enq(req);
  endmethod

  method ActionValue#(Exec2WB) deq;
    CoalescedMemop req = memopQ.first;
    WarpOperand rd = coalescingRd(req.instr, req.strategy, req.address, responseQ.first.data);
    responseQ.deq;
    memopQ.deq;

    return Exec2WB{
      pc: replicate(req.pc+4),
      instr: req.instr,
      warp: req.warp,
      mask: req.mask,
      last: req.last,
      locked: 0,
      rd: rd
    };
  endmethod
endmodule
