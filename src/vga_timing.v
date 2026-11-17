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
 * The end of the line is a flip-flop, line_end, not a comparator.  "hc is
 * 799" wraps hc, steps vc and starts the frame strobes, and as a ten-bit
 * compare it sat at the head of every one of those paths, behind the fan-out
 * buffers of the counter bits it read: the seven slowest paths on the chip,
 * two of them short of the clock period at the slow corner.  It is now
 * decoded a clock early, at 798, and registered, so all of that starts at a
 * lightly loaded flip-flop.
 *
 * The counters wrap by clearing bits, not by loading zero.  One past the
 * last count is 800 or 525, and only the bits that are set in those two
 * numbers have to be cleared to make it zero: three gates on hc and four on
 * vc, where a load would put a gate on every bit.  And vc has no enable: it
 * adds line_end, so the adder holds it for the other 799 clocks of the line.
 *
 * vc[5:4] exist twice.  Those two row bits are read all over the chip -- the
 * car and font rows, the HUD windows, the sun and the stars as well as the
 * counter's own logic -- and with 19 and 16 loads they were the start of the
 * slowest path in the design, behind two levels of fan-out buffers.  vc_n is
 * a second copy for the renderer alone, so each copy drives about half.  It
 * is kept inverted so that synthesis cannot merge it back into vc.
 *
 * Registers without reset: line_end, hsync, vsync and vc_n.  All four are
 * rewritten on every clock from the two counters, which are reset: within a
 * clock of hc and vc being held at zero, line_end is 0, both syncs are idle
 * (high) and vc_n is 11.  The syncs had a reset of their own once; it could
 * only ever load the value they were about to take anyway.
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
 * sooner.  The colours keep a synchronous reset, and the syncs are idle for
 * as long as the counters are held, so no video pin can show the difference.
 */

`default_nettype none

module vga_timing (
    input  wire       clk,
    input  wire       arst_n,   // asynchronous reset of hc and vc; it comes from a flip-flop
    output reg  [9:0] hc,       // clock within the line, 0..799
    output reg  [9:0] vc,       // line within the frame, 0..524
    output reg        hsync,    // active low, registered
    output reg        vsync,    // active low, registered
    output wire       h_active, // hc < 640: a visible column
    output wire       active,   // hc < 640 && vc < 480: a visible pixel
    output reg        line_end, // hc == 799: the last clock of the line
    output wire [9:0] hc_next,  // the value hc takes at the next clock (wraps 799 -> 0)
    output reg  [5:4] vc_n      // ~vc[5:4]: the renderer's own copy of the two busiest row bits
);

  localparam [9:0] H_ACTIVE = 10'd640;
  localparam [9:0] H_SYNC0  = 10'd656;   // 640 + 16
  localparam [9:0] H_SYNC1  = 10'd751;   // 656 + 96 - 1
  localparam [9:0] V_ACTIVE = 10'd480;
  localparam [9:0] V_SYNC0  = 10'd490;   // 480 + 10
  localparam [9:0] V_SYNC1  = 10'd491;   // 490 + 2 - 1

  // ------------------------------------------------------------ end of line
  // Set while hc is 799, so it is decoded from 798 = 11_0001_1110.  hc never
  // passes 799, and bits 9 and 8 are both set only from 768 on, where bits
  // 7:5 are still zero: seven bits name 798, and the other three need no
  // test.  (The renderer used to keep a flip-flop for "hc is 768..799"; this
  // one took its place, so the strobe cost no register.)
  always @(posedge clk)                                         // a decode of hc: no reset needed
    line_end <= hc[9] && hc[8] && (hc[4:0] == 5'b11110);

  // ----------------------------------------------------------- line counter
  // After 799 comes 800 = 11_0010_0000.  Clearing its three set bits is the
  // wrap to zero; the other seven bits of the increment are zero already.
  // hc_next is shared with the line engine, which decodes its strobes from
  // it one clock early and registers them (see line_engine.v).
  wire [9:0] hc_inc = hc + 10'd1;
  assign hc_next = {hc_inc[9:8] & {2{!line_end}},               // bits 9 and 8 of 800
                    hc_inc[7:6],
                    hc_inc[5]   & !line_end,                    // bit 5 of 800
                    hc_inc[4:0]};

  // ---------------------------------------------------------- frame counter
  // vc adds line_end: +1 on the last clock of a line, +0 on the others.
  // The last line is 524 = 10_0000_1100, the only count vc reaches that has
  // bits 9, 3 and 2 all set, so those three bits are the whole decode.  One
  // past it is 525 = 10_0000_1101, and clearing those four bits is the wrap.
  wire       frame_end = line_end && vc[9] && vc[3] && vc[2];   // the last clock of line 524
  wire [9:0] vc_inc    = vc + {9'd0, line_end};
  wire [9:0] vc_next   = {vc_inc[9]   & !frame_end,             // bit 9 of 525
                          vc_inc[8:4],
                          vc_inc[3:2] & {2{!frame_end}},        // bits 3 and 2 of 525
                          vc_inc[1],
                          vc_inc[0]   & !frame_end};            // bit 0 of 525

  always @(posedge clk or negedge arst_n) begin
    if (!arst_n) begin
      hc <= 10'd0;
      vc <= 10'd0;
    end else begin
      hc <= hc_next;
      vc <= vc_next;
    end
  end

  // ------------------------------------------------------------------ syncs
  always @(posedge clk) begin                                   // decodes of hc and vc: no reset needed
    hsync <= ~((hc >= H_SYNC0) && (hc <= H_SYNC1));             // low for 96 clocks from hc 656
    vsync <= ~((vc >= V_SYNC0) && (vc <= V_SYNC1));             // low for lines 490 and 491
  end

  always @(posedge clk) vc_n <= ~vc_next[5:4];                  // a copy of vc: no reset needed

  assign h_active = (hc < H_ACTIVE);
  assign active   = h_active && (vc < V_ACTIVE);

endmodule
