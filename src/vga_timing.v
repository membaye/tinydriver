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
 *
 * vc[5:4] exist twice.  Those two row bits are read all over the chip -- the
 * car and font rows, the HUD windows, the sun and the stars as well as the
 * counter's own logic -- and with 19 and 16 loads they were the start of the
 * slowest path in the design, behind two levels of fan-out buffers.  vc_n is
 * a second copy for the renderer alone, so each copy drives about half.  It
 * is kept inverted so that synthesis cannot merge it back into vc.
 *
 * Register without reset: vc_n.  It is rewritten on every clock from the
 * line counter, which is reset.
 *
 * hc and vc are the only registers on the chip with an asynchronous reset:
 * they use the library's reset flip-flop instead of a gate in front of an
 * ordinary one.  Every other register is cleared or loaded through logic
 * that is steered by these two counters, so they are the one place where
 * reset has to work whatever state the flip-flops wake up in -- and a reset
 * made of gates did not, in gate-level simulation.  Synthesis is free to
 * rearrange such a reset together with the logic behind it, and one run
 * turned vc[0] into "not ((vc0 and a) or (not vc0 and b))" with the reset
 * inside both a and b.  That is the right function, but a simulator that
 * starts vc0 at X cannot evaluate "X or not X", so vc stayed X for ever.  A
 * reset pin on the flip-flop itself cannot be rearranged.  arst_n comes from
 * a flip-flop, so it still ends on a clock edge; it only starts one clock
 * sooner.  hsync, vsync and the colours keep their synchronous reset, so no
 * video pin can show the difference.
 */

`default_nettype none

module vga_timing (
    input  wire       clk,
    input  wire       rst_n,   // synchronous reset for hsync and vsync
    input  wire       arst_n,  // the same reset, used asynchronously by hc and vc
    output reg  [9:0] hc,      // clock within the line, 0..799
    output reg  [9:0] vc,      // line within the frame, 0..524
    output reg        hsync,   // active low, registered
    output reg        vsync,   // active low, registered
    output wire       active,  // hc < 640 && vc < 480
    output wire [9:0] hc_next, // the value hc takes at the next clock (wraps 799 -> 0)
    output reg  [5:4] vc_n     // ~vc[5:4]: the renderer's own copy of the two busiest row bits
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

  always @(posedge clk or negedge arst_n) begin
    if (!arst_n) begin
      hc <= 10'd0;
      vc <= 10'd0;
    end else begin
      hc <= hc_next;
      vc <= vc_next;
    end
  end

  always @(posedge clk) begin
    if (!rst_n) begin
      hsync <= 1'b1;
      vsync <= 1'b1;
    end else begin
      hsync <= ~((hc >= H_SYNC0) && (hc <= H_SYNC1));
      vsync <= ~((vc >= V_SYNC0) && (vc <= V_SYNC1));
    end
  end

  always @(posedge clk) vc_n <= ~vc_next[5:4];                // a copy of vc: no reset needed

  assign active = (hc < H_ACTIVE) && (vc < V_ACTIVE);

endmodule
