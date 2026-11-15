/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * depth_divider -- serial restoring divider, one quotient bit per clock.
 *
 * Computes q = floor(init * 2^10 / d) over ten run cycles.  The dividend is
 * never stored: because the dividends we need (2^14 and curve * 2^10) have
 * all their set bits in the top five positions, the top of the dividend is
 * loaded straight into the partial remainder and the remaining ten dividend
 * bits are zeros, which a restoring divider shifts in for free.
 *
 *   step: rs = {rem, 0};  if rs >= d: rem = rs - d, bit = 1  else rem = rs, bit = 0
 *
 * Requires init < d (true for every road row: d >= 24 > 16 >= init) and
 * d held stable while running.  rem < d <= 319 always, so 9 bits suffice;
 * the result is read from q the clock after the last run cycle.
 *
 * Registers without reset: rem, q -- loaded by `load` before every use.
 */

`default_nettype none

module depth_divider (
    input  wire       clk,
    input  wire       load,   // rem <= init, q <= 0
    input  wire       run,    // one quotient bit per clock while high
    input  wire [4:0] init,   // top of the dividend: 16 for 2^14, or |curve| for curve*2^10
    input  wire [8:0] d,      // divisor
    output reg  [9:0] q
);

  reg  [8:0] rem;
  wire [9:0] rs   = {rem, 1'b0};
  wire       ge   = (rs >= {1'b0, d});
  wire [9:0] diff = rs - {1'b0, d};

  always @(posedge clk) begin
    if (load) begin
      rem <= {4'd0, init};
      q   <= 10'd0;
    end else if (run) begin
      rem <= ge ? diff[8:0] : rs[8:0];
      q   <= {q[8:0], ge};
    end
  end

  wire _unused_ok = &{diff[9], 1'b0};

endmodule
