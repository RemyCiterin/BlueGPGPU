import ConfigReg::*;
import Arbiter :: *;
import Vector :: *;
import GetPut :: *;
import DReg :: *;

import FIFOF::*;
import SpecialFIFOs::*;

`ifdef BSIM
import "BDPI" function Action simWriteSDRAM(Bit#(32) addr, Bit#(32) data, Bit#(4) mask);
import "BDPI" function ActionValue#(Bit#(32)) simReadSDRAM(Bit#(32) addr);
`endif

(* always_enabled, always_ready *)
interface PinsSDRAM;
  interface Clock sdram_nclk; // Inverse of the clock given to the sdram

  method Bit#(1) sdram_casn; // Those wires are used to encode the command
  method Bit#(1) sdram_rasn; // of the current operation: precharge,
  method Bit#(1) sdram_csn;  // autorefresh, read, write, modeset, nop,
  method Bit#(1) sdram_wen;  // activate...

  method Bit#(13) sdram_a;  // addresse used to encode the row/column

  method Bit#(2) sdram_ba;  // choose the current bank

  method Bit#(2) sdram_dqm; // choose the byte to read/write

  method Bool sdram_d_en;  // true when we write a data

  method Bit#(16) sdram_d_out; // write data

  (* prefix = "" *)
  method Action sdram_d_in((* port = "sdram_d_in" *) Bit#(16) data_in); // read_data
endinterface

typedef struct {
  Bit#(32) num_req;
  Bit#(32) num_mis;
  Bit#(32) num_refresh;
} BankStats deriving(Bits, FShow);

interface UserSDRAM;
  method Action request(Bit#(32) addr, Bit#(32) data, Bit#(4) mask);
  method ActionValue#(Bit#(32)) response();
endinterface

interface SDRAM;
  (* prefix = "" *)
  interface PinsSDRAM pins;
  interface UserSDRAM user;

  (* always_ready *)
  method BankStats stats;
endinterface

typedef enum {
  NOP = 4'b1000,
  PRECHARGE = 4'b0001,
  AUTOREFRESH = 4'b0100,
  MODESET = 4'b0000,
  READ = 4'b0110,
  WRITE = 4'b0010,
  ACTIVATE = 4'b0101
} SDRAM_COMMAND deriving(Bits, FShow, Eq);

typedef struct {
  Integer tRP; // precharge time
  Integer tMRD; // time of update of the MRS register
  Integer tRCD; // Activation time
  Integer tRC; // Auto refresh time
  Integer tCL; // Column update time
} ConfigSDRAM;

typedef 4 NumBank;
typedef Bit#(2) Bank;
typedef Bit#(4) Delay;

interface ControllerSDRAM;
  // send a command and select the delay until the next command
  method Action command(SDRAM_COMMAND cmd, Bank bank, Maybe#(Bit#(13)) addr);

  interface Vector#(NumBank, ArbiterClient_IFC) arbiters;

  // Give the value of the previous 32 received bits of data
  method Bit#(32) read();

  // Write some data
  method Action write(Bit#(16) data, Bit#(2) we);

  (* prefix = "" *)
  interface PinsSDRAM pins;
endinterface

// Control the pins of the SDRAM
(* synthesize *)
module mkControllerSDRAM(ControllerSDRAM);
  Clock clock <- exposeCurrentClock;

  Reg#(Bit#(13)) addresse <- mkReg(0);
  Reg#(SDRAM_COMMAND) cmd[2] <- mkCReg(2, NOP);
  Reg#(Bit#(2)) dqmReg <- mkReg(0);
  RWire#(Bit#(2)) dqmClear <- mkRWire;
  RWire#(Bit#(2)) dqmUpd <- mkRWire;

  (* fire_when_enabled, no_implicit_conditions *)
  rule update_dqm;
    if (dqmUpd.wget matches tagged Valid .upd) begin
      dqmReg <= upd;
    end else if (dqmClear.wget matches tagged Valid .upd) begin
      dqmReg <= upd;
    end
  endrule

  Reg#(Bit#(2)) bank <- mkReg(0);

  Arbiter_IFC#(NumBank) arbiter <- mkArbiter(False);

  Wire#(Bit#(16)) dataIn <- mkBypassWire;
  Reg#(Bit#(32)) inoutBuf <- mkReg(0);

  Reg#(Bit#(16)) dataOut <- mkReg(0);
  Reg#(Bool) dataEn <- mkDReg(False);

  rule defaultCmd;
    cmd[0] <= NOP;
  endrule

  rule readInput;
    inoutBuf <= {dataIn, truncateLSB(inoutBuf)};
  endrule

  interface arbiters = arbiter.clients;

  method Action write(Bit#(16) data, Bit#(2) we);
    action
      dataOut <= data;
      dataEn <= True;
      dqmUpd.wset(~we);
    endaction
  endmethod

  method read = inoutBuf;

  method Action command(SDRAM_COMMAND c, Bank ba, Maybe#(Bit#(13)) addr);
    action
      if (c == READ || c == AUTOREFRESH) dqmClear.wset(0);
      if (addr matches tagged Valid .a)
        addresse <= a;
      cmd[1] <= c;
      bank <= ba;
    endaction
  endmethod

  interface PinsSDRAM pins;
    interface sdram_nclk = clock;
    method sdram_csn = pack(cmd[0])[3];
    method sdram_wen = pack(cmd[0])[2];
    method sdram_rasn = pack(cmd[0])[1];
    method sdram_casn = pack(cmd[0])[0];
    method sdram_dqm = dqmReg;
    method sdram_a = addresse;
    method sdram_ba = bank;
    method sdram_d_in = dataIn._write;
    method sdram_d_en = dataEn;
    method sdram_d_out = dataOut;
  endinterface
endmodule

interface LocalDelaySdram;
  method Action send(Delay delay);
endinterface

interface DelaySdram;
  // send a global command adding a delay for all the future operations
  method Action sendGlobal(Delay delay);

  // Send a command only to a specific bank
  interface Vector#(NumBank, LocalDelaySdram) locals;

  (* always_ready *)
  method Vector#(NumBank, Bool) available;

  /* Now we represeny the delay constraints used to ensure
  the absence of race condition to acquire the data bus */

  // Block the reads for `readDelay` cycles, and the writes for `wrDelay` cycles
  (* always_ready *)
  method Bool readReady;
  method Action read(Delay readDelay, Delay writeDelay);



  // Reserve the bus for a given delay
  (* always_ready *)
  method Bool writeReady;
  method Action write(Delay delay);
endinterface

// Ensure that we respect the dalays, and the absence of bus race condition
(* synthesize *)
module mkDelaySdram(DelaySdram);
  Vector#(NumBank, Array#(Reg#(Delay))) bankDelay <- replicateM(mkCReg(2, 0));
  Reg#(Delay) rdDelay[2] <- mkCReg(2, 0);
  Reg#(Delay) wrDelay[2] <- mkCReg(2, 0);

  function Delay newDelay(Delay delay) = delay == 0 ? 0 : delay - 1;

  rule updateBankDelay;
    for (Integer i=0; i < valueOf(NumBank); i = i + 1)
      bankDelay[i][0] <= newDelay(bankDelay[i][0]);
    rdDelay[0] <= newDelay(rdDelay[0]);
    wrDelay[0] <= newDelay(wrDelay[0]);
  endrule

  Vector#(NumBank, LocalDelaySdram) localDelays = newVector;
  for (Integer bank = 0; bank < valueOf(NumBank); bank = bank + 1) begin
    localDelays[bank] = interface LocalDelaySdram;

      method Action send(Delay delay)
        if (bankDelay[bank][1] == 0);
        action
          bankDelay[bank][1] <= delay;
        endaction
      endmethod

    endinterface;
  end

  Bool readySendGlobal = True;
  Vector#(NumBank, Bool) localAvailable = newVector;
  for (Integer i=0; i < valueOf(NumBank); i = i + 1) begin
    if (bankDelay[i][1] != 0) readySendGlobal = False;
    localAvailable[i] = bankDelay[i][1] == 0;
  end

  method Action sendGlobal(Delay delay)
    if (readySendGlobal);
    action
      for (Integer i=0; i < valueOf(NumBank); i = i + 1)
        bankDelay[i][1] <= delay;
    endaction
  endmethod

  method locals = localDelays;

  method available = localAvailable;

  method readReady = rdDelay[1] == 0;
  method writeReady = wrDelay[1] == 0;

  method Action read(Delay rd, Delay wr)
    if (rdDelay[1] == 0);
    action
      rdDelay[1] <= rd;
      wrDelay[1] <= max(wrDelay[1], wr);
    endaction
  endmethod

  method Action write(Delay d)
    if (wrDelay[1] == 0);
    action
      rdDelay[1] <= max(rdDelay[1], d);
      wrDelay[1] <= d;
    endaction
  endmethod
endmodule

typedef enum {
  IDLE, REFRESH1, REFRESH2,
  CONFIG, RDWR, READREADY,
  WRITE1, INIT
} SDRAM_STATE deriving(Bits, FShow, Eq);

typedef enum {
  IDLE, READ0, READ1, WRITE0, WRITE1
} LocalSdramState deriving(Bits, FShow, Eq);

typedef enum {
  INIT,      // initialisation phase
  IDLE,      // ready to send command to memory
  PRECHARGE, // close all the banks before a MODESET command or a refresh
  REFRESH,   // send the AUTOREFRESH command
  MODESET    // setup the configuration of the MODE register
} GlobalSdramState deriving(Bits, FShow, Eq);

interface BankController;
  method Action request(Bit#(13) row, Bit#(9) col, Bit#(32) data, Bit#(4) mask);
  method ActionValue#(Bit#(32)) response;

  // close the bank
  method Action close();

  // return if the bank is in IDLE mode
  (* always_ready *)
  method Bool isIdle();

  (* always_ready *)
  method BankStats stats;
endinterface

// Control the read/write sequence of one bank
module mkBankController
  #(Bank bank, ControllerSDRAM mem, DelaySdram delays)
  (BankController);

  Bool rd_rdy = delays.readReady;
  Bool wr_rdy = delays.writeReady;
  Bool bus_rdy = delays.available[bank];
  Bool grant = mem.arbiters[bank].grant;

  FIFOF#(Bit#(32)) outputQ <- mkSizedBypassFIFOF(2);

  Reg#(LocalSdramState) state[2] <- mkCReg(2, IDLE);

  Reg#(Maybe#(Bit#(13))) open <- mkReg(Invalid);

  Reg#(Bit#(32)) num_req <- mkConfigReg(0);
  Reg#(Bit#(32)) num_mis <- mkConfigReg(0);

  Reg#(Bit#(32)) data <- mkReg(?);
  Reg#(Bit#(4)) mask <- mkReg(?);
  Reg#(Bit#(13)) row <- mkReg(?);
  Reg#(Bit#(9)) col <- mkReg(?);

  Bit#(32) addr = {9'b0, row,col[8:1],bank};

  Bit#(4) tRP = 3;
  //Bit#(4) tMRD = 2;
  Bit#(4) tRCD = 3;
  //Bit#(4) tRC = 9;
  Bit#(4) tCL = 3;

  Reg#(Bit#(32)) cycle <- mkReg(0);

  rule incrCycle;
    cycle <= cycle + 1;
  endrule

  rule misArbiterReq
    if (state[0] != IDLE && open != Valid(row) && bus_rdy);
    mem.arbiters[bank].request();
  endrule

  rule activate
    if (open == Invalid && grant);
    //$display("%d activate[%b]", cycle, bank);
    mem.command(ACTIVATE, bank, Valid(row));
    delays.locals[bank].send(tRCD);
    open <= Valid(row);
  endrule

  rule precharge
    if (open matches tagged Valid .r &&& r != row && grant);
    //$display("%d precharge[%b]", cycle, bank);
    mem.command(PRECHARGE, bank, Valid(0));
    delays.locals[bank].send(tRP);
    num_mis <= num_mis + 1;
    open <= Invalid;
  endrule

  rule read0Arbiter if (state[0] == READ0 && open == Valid(row) && bus_rdy && rd_rdy);
    mem.arbiters[bank].request();
  endrule

  rule read0
    if (state[0] == READ0 && open == Valid(row) && grant);
    //$display("%d read0[%b]", cycle, bank);
    mem.command(READ, bank, Valid({0,col}));
    delays.locals[bank].send(tCL+2);
    num_req <= num_req + 1;
    delays.read(2, tCL+2);
    state[0] <= READ1;
  endrule

  rule read1
    if (state[0] == READ1);
    //$display("%d read1[%b]", cycle, bank);
    delays.locals[bank].send(1);
    state[0] <= IDLE;

    `ifndef BSIM
    outputQ.enq(mem.read);
    `else
    let d <- simReadSDRAM(addr);
    outputQ.enq(d);
    `endif
  endrule

  rule write0Arbiter if (state[0] == WRITE0 && open == Valid(row) && bus_rdy && wr_rdy);
    mem.arbiters[bank].request();
  endrule

  rule write0
    if (state[0] == WRITE0 && open == Valid(row) && grant);
    //$display("%d write0[%b]", cycle, bank);
    mem.command(WRITE, bank, Valid({0,col}));
    delays.locals[bank].send(1);
    num_req <= num_req + 1;
    state[0] <= WRITE1;
    delays.write(2);

    `ifndef BSIM
    mem.write(data[15:0], mask[1:0]);
    `else
    simWriteSDRAM(addr, data, mask);
    `endif
  endrule

  rule write1
    if (state[0] == WRITE1);
    //$display("%d write1[%b]", cycle, bank);
    delays.locals[bank].send(tCL);
    state[0] <= IDLE;

    `ifndef BSIM
    mem.write(data[31:16], mask[3:2]);
    `endif
  endrule

  method Action request(Bit#(13) r, Bit#(9) c, Bit#(32) d, Bit#(4) m)
    if (state[1] == IDLE && outputQ.notFull);
    action
      //$display("%d request[%b]", cycle, bank);
      state[1] <= m == 0 ? READ0 : WRITE0;
      data <= d;
      mask <= m;
      row <= r;
      col <= c;
    endaction
  endmethod

  method Action close = open._write(Invalid);

  method Bool isIdle = state[1] == IDLE;

  method response = toGet(outputQ).get;

  method stats = BankStats{num_mis:num_mis, num_req:num_req, num_refresh: 0};
endmodule

(* synthesize *)
module mkSDRAM#(Bit#(16) clock_mhz) (SDRAM);
  Clock clock <- exposeCurrentClock;

  FIFOF#(Tuple3#(Bit#(32),Bit#(32),Bit#(4))) inputQ <- mkSizedFIFOF(4);
  FIFOF#(Bank) tagQ <- mkSizedFIFOF(valueOf(NumBank));
  FIFOF#(Bit#(32)) outputQ <- mkSizedFIFOF(2);

  Bit#(16) init_cycles = 100 * clock_mhz;
  Bit#(16) rf_cycles = clock_mhz * 78 / 10;
  //Bit#(13) addrMode = 13'b000_1_00_011_0_000;
  Bit#(13) addrMode = 13'b000_0_00_011_0_001;

  Bit#(4) tRP = 3;
  Bit#(4) tMRD = 2;
  Bit#(4) tRCD = 3;
  Bit#(4) tRC = 9;
  Bit#(4) tCL = 3;

  Reg#(GlobalSdramState) state <- mkReg(INIT);

  let delays <- mkDelaySdram;
  let mem <- mkControllerSDRAM;

  Vector#(NumBank, BankController) banks = newVector;
  for (Integer i=0; i < valueOf(NumBank); i = i + 1) begin
    banks[i] <- mkBankController(fromInteger(i), mem, delays);
  end

  Reg#(Bit#(16)) counter <- mkConfigReg(0);

  Reg#(Bool) isInit <- mkReg(False);

  Reg#(Bit#(32)) cycle <- mkReg(0);

  Reg#(Bit#(32)) num_refresh <- mkReg(0);

  rule init if (state == INIT);
    if (counter+1 >= init_cycles) begin
      state <= PRECHARGE;
      counter <= 0;
    end else
      counter <= counter + 1;
  endrule

  rule count if (isInit);
    if (state == REFRESH) counter <= 0;
    else counter <= counter + 1;
  endrule

  Bool mustRefresh = counter >= rf_cycles;
  for (Integer i=0; i < valueOf(NumBank); i = i + 1) begin
    if (!banks[i].isIdle()) mustRefresh = False;
  end

  rule idleToPrecharge
    if (state == IDLE && mustRefresh);
    state <= PRECHARGE;
  endrule

  for (Integer i=0; i < valueOf(NumBank); i = i + 1) begin
    match {.addr, .data, .we} = inputQ.first;
    Bank bank = fromInteger(i);

    rule idle
      if (state == IDLE && addr[1:0] == bank && counter < rf_cycles);

      banks[bank].request(addr[22:10], {addr[9:2],1'b0}, data, we);
      if (we == 0) tagQ.enq(bank);
      inputQ.deq();
    endrule
  end

  rule precharge
    if (state == PRECHARGE);
    // set Bit 10 to close all the banks
    mem.command(PRECHARGE, ?, Valid(1 << 10));
    state <= isInit ? REFRESH : MODESET;
    delays.sendGlobal(tRP);

    for (Integer i=0; i < valueOf(NumBank); i = i + 1) begin
      banks[i].close();
    end
  endrule

  rule refresh
    if (state == REFRESH);
    mem.command(AUTOREFRESH, ?, Invalid);
    num_refresh <= num_refresh + 1;
    if (isInit) state <= IDLE;
    delays.sendGlobal(tRC);
    isInit <= True;
  endrule

  rule modeset
    if (state == MODESET);
    mem.command(MODESET, 0, Valid(addrMode));
    delays.sendGlobal(tMRD);
    state <= REFRESH;
  endrule

  interface pins = mem.pins;

  interface UserSDRAM user;
    method Action request(Bit#(32) addr, Bit#(32) data, Bit#(4) we) =
      inputQ.enq(tuple3(addr, data, we));

    method ActionValue#(Bit#(32)) response;
      let tag = tagQ.first;
      tagQ.deq;

      let x <- banks[tag].response();
      return x;
    endmethod
  endinterface

  method stats = BankStats{
    num_mis:
      banks[0].stats.num_mis + banks[1].stats.num_mis +
      banks[2].stats.num_mis + banks[3].stats.num_mis,
    num_req:
      banks[0].stats.num_req + banks[1].stats.num_req +
      banks[2].stats.num_req + banks[3].stats.num_req,
    num_refresh: num_refresh
  };
endmodule
