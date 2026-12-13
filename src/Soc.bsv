import RvInstr::*;
import RvAlu::*;

import GpuCore::*;

interface SocIfc;
  (* always_ready, always_enabled *) method Bit#(8) led;
endinterface

module [Module] mkSoc(SocIfc);
  let core <- mkCore;

  method led = truncate(core.program_counter);
endmodule

module [Module] mkSocSim();
  mkCore;
endmodule
