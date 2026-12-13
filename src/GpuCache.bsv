import ReorderBuffer::*;
import SearchQueue::*;
import CachePipe::*;
import GpuTypes::*;
import RegFile::*;
import GetPut::*;
import Assert::*;
import Vector::*;
import FIFOF::*;
import Fifo::*;

Bool debug = False;

typedef 8 SetW;
typedef TSub#(30, TAdd#(LogWarpSize, SetW)) TagW;

typedef 3 LogTransactionQueueLen;
typedef TExp#(LogTransactionQueueLen) TransactionQueueLen;

typedef ROBToken#(TransactionQueueLen) Token;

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

typedef union tagged {
  void Read;
  void Write;
  Token MMIO;
} DMemResponseKind deriving(Bits, Eq);

typedef struct {
  DMemRequest request;
  Token token;
  Maybe#(DMemResponse) response;
} PipelineState deriving(Bits);

(* synthesize *)
module mkCache(Cache_IFC);
  // Pipelined used to store the tags and data
  CachePipe#(TagW, Ways, SetW, Bit#(DataBusWidth), PipelineState) pipeline <- mkCachePipe(True);

  // Reorder the responses from the cache:
  // - the responses may be known out of order because of the secondary queue
  // - but the protocol expect the responses to come in order to the gpu
  // So this is a buffer that give a token each times we enq something, and that we can use to store
  // the responses using the `complete` method, and use the `deq` method to read the data in order
  // It is also used to ensure at most `TransactionQueueLen` requests are inflight at any times.
  ReorderBuffer#(TransactionQueueLen, DMemResponse) reorderBuffer <- mkReorderBuffer;

  // Hold the secondary mist in two situations:
  // - multiple requests using the same `set` can be in the cache pipeline at the same time, and in
  //    case of a mist one can rewrite the tags and invalidate the read that was made for the other.
  //    So the pipeline emit a dirty bit meaning that the output may be invalid. In this case we
  //    enqueue the request it to retry it later.
  // - the `set` is already present in another cache miss, in this case we don't trust the output of
  //   the pipeline and retry the request when it's set leave the search queue.
  FIFOF#(Tuple2#(DMemRequest, Token)) secondaryQ <- mkSizedFIFOF(valueof(TransactionQueueLen));

  FIFOF#(DMemRequest) fetchQ <- mkLFIFOF;

  Reg#(Bit#(32)) cycle <- mkReg(0);
  rule incr_cycle; cycle <= cycle + 1; endrule

  Reg#(Bit#(32)) numHit <- mkReg(0);
  Reg#(Bit#(32)) numMis1 <- mkReg(0);
  Reg#(Bit#(32)) numMis2 <- mkReg(0);
  Reg#(Bit#(32)) numStall <- mkReg(0);

  // Requests from memory
  FIFOF#(DMemRequest) memRequestQ <- mkLFIFOF;

  // The type of response we expect to see from memory, the length of this queue must be twice the
  // size of the reorder buffer because some requests emits a read and a write.
  FIFOF#(DMemResponseKind) memResponseKind <- mkSizedFIFOF(2*valueof(TransactionQueueLen));

  // The responses from memory, it must be twice the size of the reorder buffer because some
  // requests emits a read and a write.
  FIFOF#(DMemResponse) memResponseQ <- mkSizedFIFOF(2*valueof(TransactionQueueLen));

  // This queue contains the primary mist
  FIFOF#(Tuple3#(DMemRequest, Token, Way))
    retryQ <- mkSizedFIFOF(valueof(TransactionQueueLen));

  // Hazard detection, ensure we only have one mist per set at any times
  SearchQueue#(TransactionQueueLen, Bit#(SetW)) searchQ <- mkSearchQueue;

  rule receive_mmio if (memResponseKind.first matches tagged MMIO .token);
    if (debug) $display("[%0d] ", cycle, "receive mmio");
    reorderBuffer.complete(token, memResponseQ.first);
    memResponseKind.deq;
    memResponseQ.deq;
  endrule

  // We receive a response for an eviction request
  rule evict_resp if (memResponseKind.first == Write);
    if (debug) $display("[%0d] ", cycle, "receive write resp");
    memResponseKind.deq;
    memResponseQ.deq;
  endrule

  rule enq_secondary if (!searchQ.search(getSet(secondaryQ.first.fst.address)));
    if (debug) $display("[%0d] ", cycle, "secondary pipeline enq");
    match {.request, .token} = secondaryQ.first;
    Bit#(TagW) tag = getTag(request.address);
    Bit#(SetW) set = getSet(request.address);
    pipeline.enter(tag, set, Invalid, PipelineState{
      request:request, token:token, response:Invalid
    });
    secondaryQ.deq;
  endrule

  rule deq_primary if (pipeline.response matches Invalid &&& !fetchQ.notEmpty);
    if (debug) $display("[%0d] ", cycle, "primary pipeline deq");
    DMemRequest request = pipeline.request;
    Token token = pipeline.token;

    Bit#(TagW) tag = getTag(request.address);
    Bit#(SetW) set = getSet(request.address);

    if (request.address < 'h80000000) begin
      if (debug) $display("\tmmio");
      memRequestQ.enq(request);
      memResponseKind.enq(MMIO(token));
      pipeline.deq(False, False, ?, ?);
    end else if (pipeline.dirty || searchQ.search(set)) begin
      if (debug) $display("\tsecondary miss");
      secondaryQ.enq(tuple2(request, token));
      pipeline.deq(False, False, ?, ?);
      numMis2 <= numMis2 + 1;
    end else if (pipeline.tag == Valid(tag)) begin
      if (debug) $display("\thit");
      // Hit: perform the request
      Vector#(TMul#(4, WarpSize), Bit#(8)) block = unpack(pipeline.data);

      if (request.writeEnable) begin
        for (Integer i=0; i < warpSize*4; i = i + 1) if (request.strb[i] == 1)
          block[i] = request.data[8*i+7:8*i];
      end

      pipeline.deq(False, True, ?, pack(block));
      reorderBuffer.complete(token, DMemResponse{data: pipeline.data});
      numHit <= numHit + 1;

      if (numHit % 10000 == 0)
        $display("[%0d] hit: %0d mist: %0d / %0d stall: %0d",
          cycle, numHit, numMis1, numMis2, numStall);
    end else begin
      if (debug) $display("\tprimary mist");
      // Mist: flush the current cache line and fetch the new one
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
      retryQ.enq(tuple3(request, token, pipeline.way));
      pipeline.deq(True, False, Invalid, ?);
      fetchQ.enq(fetch_request);
      numMis1 <= numMis1 + 1;
      searchQ.enq(set);
    end
  endrule

  // We receive a response from memory following a cache miss, we have to retry the request
  rule enq_retry if (memResponseKind.first == Read);
    if (debug) $display("[%0d] ", cycle, "retry pipeline enq");
    match {.request, .token, .way} = retryQ.first;
    let response = memResponseQ.first;
    memResponseKind.deq;
    memResponseQ.deq;
    retryQ.deq;

    Bit#(TagW) tag = getTag(request.address);
    Bit#(SetW) set = getSet(request.address);
    pipeline.enter(tag, set, Valid(way), PipelineState{
      request:request, token: token, response: Valid(response)
    });
  endrule

  rule deq_retry if (pipeline.response matches tagged Valid .mem_response);
    if (debug) $display("[%0d] ", cycle, "retry pipeline deq");
    dynamicAssert(!pipeline.dirty, "tag should not be dirty");
    DMemRequest request = pipeline.request;
    Token token = pipeline.token;
    searchQ.deq;

    Vector#(TMul#(4, WarpSize), Bit#(8)) response = unpack(mem_response.data);

    if (request.writeEnable) begin
      for (Integer i=0; i < warpSize*4; i = i + 1) if (request.strb[i] == 1)
        response[i] = request.data[8*i+7:8*i];
    end

    pipeline.deq(True, True, Valid(getTag(request.address)), pack(response));
    reorderBuffer.complete(token, mem_response);
  endrule

  rule fetch_req;
    memRequestQ.enq(fetchQ.first);
    memResponseKind.enq(Read);
    fetchQ.deq;
  endrule

  Reg#(Bit#(32)) req_count <- mkReg(0);
  Reg#(Bit#(32)) resp_count <- mkReg(0);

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
      method canEnq = reorderBuffer.canEnter;
      method Action enq(DMemRequest request);
        if (debug) $display("[%0d] %d-nth request ", cycle, req_count, "primary pipeline enq ");
        Token token <- reorderBuffer.enter;
        Bit#(TagW) tag = getTag(request.address);
        Bit#(SetW) set = getSet(request.address);
        pipeline.enter(tag, set, Invalid, PipelineState{
          request:request, token:token, response:Invalid
        });
        req_count <= req_count+1;
      endmethod
    endinterface

    interface FifoO response;
      method canDeq = reorderBuffer.canDeq;
      method first = reorderBuffer.first;
      method Action deq;
        if (debug) $display("[%0d] %d-nth response ", cycle, resp_count, "deq");
        resp_count <= resp_count + 1;
        reorderBuffer.deq;
      endmethod
    endinterface
  endinterface
endmodule
