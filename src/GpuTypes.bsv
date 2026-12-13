import GpuInstr::*;
import Vector::*;
import Fifo::*;

// todo:
// - better scheduler (pipeling)
// - floating point unit with controllable width
// - generic memory interfaces
// - non blocking caches

typedef 6 LogNumWarp;
typedef Bit#(LogNumWarp) WarpId;
typedef TExp#(LogNumWarp) NumWarp;

typedef 2 LogWarpSize;
typedef TExp#(LogWarpSize) WarpSize;
typedef Bit#(LogWarpSize) WarpIdx;
typedef Bit#(WarpSize) WarpMask;

typedef TMul#(32, WarpSize) DataBusWidth;

typedef 12 LogStackSize;
typedef TExp#(LogStackSize) StackSize;

Integer logNumWarp = valueof(LogNumWarp);
Integer numWarp = valueof(NumWarp);
Integer logWarpSize = valueof(LogWarpSize);
Integer warpSize = valueof(WarpSize);
Integer dataBusWidth = valueof(DataBusWidth);
Integer logStackSize = valueof(LogStackSize);
Integer stackSize = valueof(StackSize);

Integer dtcmBytes = 'h10_000;
Integer itcmBytes = 'h10_000;

Bit#(32) stacksMinAddress = fromInteger(2**32 - stackSize * numWarp * warpSize);
Bit#(32) stacksMaxAddress = -1;

Bool useCache = True;

typedef Vector#(WarpSize, Bit#(32)) WarpOperand;

typedef struct {
  WarpId warp;
  Bit#(32) address;
} IMemRequest deriving(Bits);

typedef struct {
  WarpId warp;
  Bit#(32) data;
} IMemResponse deriving(Bits);

// Responses should be received in order (no ID or completion buffer now)
typedef struct {
  Bit#(32) address;
  Bool writeEnable;
  Bit#(DataBusWidth) data;
  Bit#(TDiv#(DataBusWidth,8)) strb;
} DMemRequest deriving(Bits);

// Responses should be received in order (no ID or completion buffer now)
typedef struct {
  Bit#(DataBusWidth) data;
} DMemResponse deriving(Bits);

interface DMemMaster;
  interface FifoO#(DMemRequest) request;
  interface FifoI#(DMemResponse) response;
endinterface

interface DMemSlave;
  interface FifoI#(DMemRequest) request;
  interface FifoO#(DMemResponse) response;
endinterface

typedef struct {
  WarpId warp;
  WarpMask grant;
  WarpMask locked;
} SchedulerInput deriving(Bits);

typedef struct {
  WarpId warp;
  WarpMask mask;
  WarpMask grant;
  Bit#(32) pc;
} Scheduler2Fetch deriving(Bits);

typedef struct {
  WarpMask grant;
  WarpId warp;
  WarpMask mask;
  Bit#(32) pc;
  Bit#(32) instr;
} Fetch2Decode deriving(Bits);

typedef struct {
  WarpMask grant;
  WarpId warp;
  WarpMask mask;
  Bit#(32) pc;
  RvInstr instr;
} Decode2RR deriving(Bits);

typedef struct {
  WarpMask grant;
  WarpId warp;
  WarpMask mask;
  Bit#(32) pc;
  RvInstr instr;
  Vector#(WarpSize, Bit#(32)) op1;
  Vector#(WarpSize, Bit#(32)) op2;
} RR2Exec deriving(Bits);

typedef struct {
  WarpMask locked;
  WarpId warp;
  WarpMask mask;
  RvInstr instr;
  Vector#(WarpSize, Bit#(32)) pc;
  Vector#(WarpSize, Bit#(32)) rd;
  Bool last;
} Exec2WB deriving(Bits);

typedef struct {
  WarpId warp;
  WarpMask mask;
  Vector#(WarpSize, Bit#(32)) pc;
  Maybe#(Vector#(WarpSize, Bit#(32))) sp;
} WB2Scheduler deriving(Bits);

typedef struct {
  WarpId warp;
  WarpMask mask;
  RvInstr instr;
  Vector#(WarpSize, Bit#(32)) rd;
} WB2RR deriving(Bits);
