/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * vga_timing -- 640x480 @ 60 Hz timing generator.
 *
 * Two free-running counters are the only timing state in the design: hc
 * counts clocks across a line (0..799) and vc counts lines down a frame
 * (0..524).  Everything else in the chip is keyed off these two numbers.
 *
 *              visible  front  sync  back   total
 *   line (hc)    640     16     96    48     800 clocks   hsync low 656..751
 *   frame (vc)   480     10      2    33     525 lines    vsync low 490..491
 *
 *   800 x 525 x 60 Hz = 25.175 MHz
 *
 * hsync and vsync are registered, so they lag hc/vc by one clock.  The
 * colour outputs in the renderer are registered the same way, so sync and
 * colour arrive at the pins aligned.
 */

`default_nettype none

module vga_timing (
    input  wire       clk,
    input  wire       rst_n,
    output reg  [9:0] hc,      // clock within the line, 0..799
    output reg  [9:0] vc,      // line within the frame, 0..524
    output reg        hsync,   // active low, registered
    output reg        vsync,   // active low, registered
    output wire       active,  // hc < 640 && vc < 480
    output wire [9:0] hc_next  // the value hc takes at the next clock (wraps 799 -> 0)
);

  localparam [9:0] H_ACTIVE = 10'd640;
  localparam [9:0] H_SYNC0  = 10'd656;   // 640 + 16
  localparam [9:0] H_SYNC1  = 10'd751;   // 656 + 96 - 1
  localparam [9:0] H_LAST   = 10'd799;
  localparam [9:0] V_ACTIVE = 10'd480;
  localparam [9:0] V_SYNC0  = 10'd490;   // 480 + 10
  localparam [9:0] V_SYNC1  = 10'd491;   // 490 + 2 - 1
  localparam [9:0] V_LAST   = 10'd524;

  wire h_last = (hc == H_LAST);
  wire v_last = (vc == V_LAST);

  // Shared with the line engine, which decodes its strobes from it one
  // clock early and registers them (see line_engine.v).
  assign hc_next = h_last ? 10'd0 : hc + 10'd1;
  wire [9:0] vc_next = h_last ? (v_last ? 10'd0 : vc + 10'd1) : vc;

  always @(posedge clk) begin
    if (!rst_n) begin
      hc    <= 10'd0;
      vc    <= 10'd0;
      hsync <= 1'b1;
      vsync <= 1'b1;
    end else begin
      hc <= hc_next;
      vc <= vc_next;
      hsync <= ~((hc >= H_SYNC0) && (hc <= H_SYNC1));
      vsync <= ~((vc >= V_SYNC0) && (vc <= V_SYNC1));
    end
  end

  assign active = (hc < H_ACTIVE) && (vc < V_ACTIVE);

endmodule
