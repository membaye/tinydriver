`default_nettype none
`timescale 1ns / 1ps

/* Testbench wrapper: instantiates the project and exposes its pins to the
   cocotb tests in test.py.  Pass +vcd on the simulator command line
   (PLUSARGS=+vcd with cocotb) to dump a waveform; the frame tests run for
   millions of clocks, so dumping is off by default. */
module tb ();

  initial begin
    if ($test$plusargs("vcd")) begin
      $dumpfile("tb.vcd");
      $dumpvars(0, tb);
    end
  end

  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  reg [7:0] uio_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;
`ifdef GL_TEST
  wire VPWR = 1'b1;
  wire VGND = 1'b0;
`endif

  tt_um_tinydriver user_project (
`ifdef GL_TEST
      .VPWR(VPWR),
      .VGND(VGND),
`endif
      .ui_in  (ui_in),    // dedicated inputs
      .uo_out (uo_out),   // dedicated outputs
      .uio_in (uio_in),   // IOs: input path
      .uio_out(uio_out),  // IOs: output path
      .uio_oe (uio_oe),   // IOs: enable path (active high: 0=input, 1=output)
      .ena    (ena),      // goes high when the design is selected
      .clk    (clk),      // clock
      .rst_n  (rst_n)     // not reset
  );

endmodule
