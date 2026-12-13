import SearchQueue::*;
import CachePipe::*;
import GpuTypes::*;
import RegFile::*;
import Assert::*;
import Vector::*;
import FIFOF::*;
import Fifo::*;

Bool debug = False;

typedef 8 SetW;
typedef TSub#(30, TAdd#(LogWarpSize, SetW)) TagW;

typedef 4 LogTransactionQueueLen;
typedef TExp#(LogTransactionQueueLen) TransactionQueueLen;

typedef 4 Ways;
typedef Bit#(TLog#(Ways)) Way;

function Bit#(TagW) getTag(Bit#(32) address) = address[31:valueof(SetW)+logWarpSize+2];
function Bit#(SetW) getSet(Bit#(32) address) = address[valueof(SetW)+logWarpSize+1:logWarpSize+2];

function Bit#(32) setTag(Bit#(32) address, Bit#(TagW) tag);
  address[31:valueof(SetW)+logWarpSize+2] = tag;
  return address;
endfunction

interface Cache_IFC;
  interface DMemMaster master;
  interface DMemSlave slave;
endinterface

typedef enum {
  Read, Write, MMIO
} DMemResponseKind deriving(Bits, Eq);

typedef enum {
  Hit, Mis, MMIO
} Status deriving(Bits, Eq);

(* synthesize *)
module mkCache(Cache_IFC);
  CachePipe#(TagW, Ways, SetW, Bit#(DataBusWidth), Tuple2#(DMemRequest, Maybe#(DMemResponse)))
    pipeline <- mkCachePipe(True);

  FIFOF#(DMemRequest) fetchQ <- mkLFIFOF;

  Reg#(Bit#(32)) cycle <- mkReg(0);
  rule incr_cycle; cycle <= cycle + 1; endrule

  Reg#(Bit#(32)) numHit <- mkReg(0);
  Reg#(Bit#(32)) numMis <- mkReg(0);
  Reg#(Bit#(32)) numStall <- mkReg(0);

  // Ensure we always have enough buffering to accept new requests
  FIFOF#(DMemRequest) memRequestQ <- mkLFIFOF;
  FIFOF#(DMemResponseKind) memResponseKind <- mkSizedFIFOF(valueof(TransactionQueueLen));
  FIFOF#(DMemResponse) memResponseQ <- mkSizedFIFOF(2*valueof(TransactionQueueLen));

  FIFOF#(Tuple2#(DMemRequest, Way))
    retryQ <- mkSizedFIFOF(valueof(TransactionQueueLen));

  FIFOF#(void) inflightQ <- mkLSizedFIFOF(valueof(TransactionQueueLen));
  FIFOF#(Status) statusQ <- mkLSizedFIFOF(valueof(TransactionQueueLen));

  FIFOF#(DMemRequest) gpuRequestQ <- mkLFIFOF;
  FIFOF#(DMemResponse) gpuResponseIfHitQ <- mkLSizedFIFOF(valueof(TransactionQueueLen));
  FIFOF#(DMemResponse) gpuResponseIfMMIOQ <- mkLFIFOF;
  FIFOF#(DMemResponse) gpuResponseIfMisQ <- mkLFIFOF;

  // Hazard detection, ensure we only process one request per set at a time
  SearchQueue#(TransactionQueueLen, Bit#(SetW)) searchQ <- mkSearchQueue;

  rule receive_mmio if (memResponseKind.first == MMIO);
    if (debug) $display("[%0d] ", cycle, "receive mmio");
    gpuResponseIfMMIOQ.enq(memResponseQ.first);
    memResponseKind.deq;
    memResponseQ.deq;
  endrule

  // We receive a response for an eviction request
  rule evict_resp if (memResponseKind.first == Write);
    if (debug) $display("[%0d] ", cycle, "receive write resp");
    memResponseKind.deq;
    memResponseQ.deq;
  endrule

  rule stall if (searchQ.search(getSet(gpuRequestQ.first.address)));
    numStall <= numStall + 1;
  endrule

  rule enq_primary if (!searchQ.search(getSet(gpuRequestQ.first.address)));
    if (debug) $display("[%0d] ", cycle, "primary pipeline enq");
    DMemRequest request = gpuRequestQ.first;
    Bit#(TagW) tag = getTag(request.address);
    Bit#(SetW) set = getSet(request.address);
    pipeline.enter(tag, set, Invalid, tuple2(request, Invalid));
    searchQ.enq(set);
    inflightQ.enq(?);
    gpuRequestQ.deq;
  endrule

  rule deq_primary if (pipeline.snd matches Invalid &&& !fetchQ.notEmpty);
    dynamicAssert(!pipeline.dirty, "tag should not be dirty");
    if (debug) $display("[%0d] ", cycle, "primary pipeline deq");
    DMemRequest request = pipeline.fst;

    Bit#(TagW) tag = getTag(request.address);
    Bit#(SetW) set = getSet(request.address);

    if (request.address < 'h80000000) begin
      statusQ.enq(MMIO);
      memRequestQ.enq(request);
      memResponseKind.enq(MMIO);
      pipeline.deq(False, False, ?, ?);
    end else if (pipeline.tag == Valid(tag)) begin
      // Hit: perform the request
      Vector#(TMul#(4, WarpSize), Bit#(8)) block = unpack(pipeline.data);

      if (request.writeEnable) begin
        for (Integer i=0; i < warpSize*4; i = i + 1) if (request.strb[i] == 1)
          block[i] = request.data[8*i+7:8*i];
      end

      statusQ.enq(Hit);
      pipeline.deq(False, True, ?, pack(block));
      gpuResponseIfHitQ.enq(DMemResponse{data: pipeline.data});
      numHit <= numHit + 1;

      if (numHit % 10000 == 0)
        $display("[%0d] hit: %0d mis: %0d stall: %0d", cycle, numHit, numMis, numStall);
    end else begin
      // Mis: flush the current cache line and fetch the new one
      DMemRequest fetch_request = DMemRequest {
        address: request.address,
        writeEnable: False,
        strb: '1,
        data: ?
      };

      DMemRequest evict_request = DMemRequest {
        address: setTag(request.address, validValue(pipeline.tag)),
        data: pipeline.data,
        writeEnable: True,
        strb: '1
      };

      if (isValid(pipeline.tag)) memResponseKind.enq(Write);
      if (isValid(pipeline.tag)) memRequestQ.enq(evict_request);
      retryQ.enq(tuple2(request, pipeline.way));
      pipeline.deq(True, False, Invalid, ?);
      fetchQ.enq(fetch_request);
      numMis <= numMis + 1;
      statusQ.enq(Mis);
    end
  endrule

  // We receive a reponse from memory following a cache miss, we have to retry the request
  (* descending_urgency="enq_retry,enq_primary" *)
  rule enq_retry if (memResponseKind.first == Read);
    if (debug) $display("[%0d] ", cycle, "secondary pipeline enq");
    match {.request, .way} = retryQ.first;
    let response = memResponseQ.first;
    memResponseKind.deq;
    memResponseQ.deq;
    retryQ.deq;

    Bit#(TagW) tag = getTag(request.address);
    Bit#(SetW) set = getSet(request.address);
    pipeline.enter(tag, set, Valid(way), tuple2(request, Valid(response)));
  endrule

  rule deq_retry if (pipeline.snd matches tagged Valid .mem_response);
    dynamicAssert(!pipeline.dirty, "tag should not be dirty");
    if (debug) $display("[%0d] ", cycle, "secondary pipeline deq");
    DMemRequest request = pipeline.fst;

    Vector#(TMul#(4, WarpSize), Bit#(8)) response = unpack(mem_response.data);

    if (request.writeEnable) begin
      for (Integer i=0; i < warpSize*4; i = i + 1) if (request.strb[i] == 1)
        response[i] = request.data[8*i+7:8*i];
    end

    pipeline.deq(True, True, Valid(getTag(request.address)), pack(response));
    gpuResponseIfMisQ.enq(mem_response);
  endrule

  rule fetch_req;
    memRequestQ.enq(fetchQ.first);
    memResponseKind.enq(Read);
    fetchQ.deq;
  endrule

  interface DMemMaster master;
    interface FifoO request;
      method canDeq = memRequestQ.notEmpty;
      method first = memRequestQ.first;
      method deq = memRequestQ.deq;
    endinterface

    interface FifoI response;
      method canEnq = memResponseQ.notFull;
      method enq = memResponseQ.enq;
    endinterface
  endinterface

  interface DMemSlave slave;
    interface FifoI request;
      method canEnq = gpuRequestQ.notFull;
      method Action enq(DMemRequest request);
        if (debug) $display("[%0d] ", cycle, "enq");
        gpuRequestQ.enq(request);
      endmethod
    endinterface

    interface FifoO response;
      method canDeq = statusQ.notEmpty;
      method first =
        case (statusQ.first) matches
          MMIO : gpuResponseIfMMIOQ.first;
          Hit : gpuResponseIfHitQ.first;
          Mis : gpuResponseIfMisQ.first;
        endcase;
      method Action deq;
        if (debug) $display("[%0d] ", cycle, "deq");
        inflightQ.deq;
        searchQ.deq;
        statusQ.deq;

        case (statusQ.first) matches
          MMIO : gpuResponseIfMMIOQ.deq;
          Hit : gpuResponseIfHitQ.deq;
          Mis : gpuResponseIfMisQ.deq;
        endcase
      endmethod
    endinterface
  endinterface
endmodule
