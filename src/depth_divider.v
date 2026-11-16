/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * depth_divider -- serial restoring divider, one quotient bit per clock.
 *
 * Produces q = floor(init * 2^10 / d), most significant bit first, on the
 * ten clocks after `load`.  The dividend is never stored: because the
 * dividends we need (2^14 and curve * 2^10) have all their set bits in the
 * top five positions, the top of the dividend is loaded straight into the
 * partial remainder and the remaining ten dividend bits are zeros, which a
 * restoring divider shifts in for free.
 *
 *   step: rs = {rem, 0};  if rs >= d: rem = rs - d, bit = 1  else rem = rs, bit = 0
 *
 * Only the remainder lives here.  The quotient is not stored either: the
 * caller shifts qbit into whatever register it wants the result in, so the
 * divider is nine flip-flops and one subtractor.
 *
 * The remainder steps on every clock that is not a load -- there is no run
 * enable to pay for.  After the tenth bit it would carry on dividing zeros,
 * so the caller stops it by loading 0: a zero remainder stays zero, and a
 * register that does not change draws no switching power.
 *
 * Requires init < d (true for every road row: d >= 24 > 16 >= init) and
 * d held stable while the caller is collecting bits.  rem < d <= 319
 * always, so 9 bits suffice.
 *
 * Register without reset: rem -- loaded by `load` before every use.
 */

`default_nettype none

module depth_divider (
    input  wire       clk,
    input  wire       load,   // rem <= init: start a division
    input  wire [4:0] init,   // top of the dividend: 16 for 2^14, or |curve| for curve*2^10
    input  wire [8:0] d,      // divisor
    output wire       qbit    // this clock's quotient bit
);

  reg  [8:0]  rem;
  wire [9:0]  rs   = {rem, 1'b0};                    // remainder with the next dividend bit (a 0) shifted in
  wire [10:0] diff = {1'b0, rs} - {2'b00, d};        // one subtractor: bit 10 is the borrow, rs < d

  assign qbit = !diff[10];                           // rs >= d: the divisor goes in

  always @(posedge clk)                              // datapath only: no reset needed
    rem <= load ? {4'd0, init}                       // start: the top of the dividend
         : qbit ? diff[8:0]                          // it went in: keep the difference
         :        rs[8:0];                           // it did not: restore (keep rs)

  wire _unused_ok = &{diff[9], 1'b0};                // rs - d < d <= 319 when it is kept: bit 9 is always 0

endmodule
