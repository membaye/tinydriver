/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * car_sprite -- the player's car, seen from behind: 20 x 7 pixels drawn at
 * 4x, so 80 x 28 on screen.  Only the left half is stored (ten columns);
 * the renderer mirrors the column index about the centre line.
 *
 * The ROM is addressed in a 16-column space so that the mirror is a plain
 * bit inversion (col 15 - c = ~c): columns 0..5 are padding and read 0, the
 * car occupies columns 6..15 with column 15 on the centre line.
 *
 *   col:  6 7 8 9 10 11 12 13 14 15
 *   row0  . # # # #  #  #  #  #  #     rear wing
 *   row1  . . # . .  .  .  .  .  .     wing strut, glass is left dark
 *   row2  . # # # #  #  #  #  #  #     deck
 *   row3  # # # # #  #  #  #  #  #     tail lights overlaid on 8,9 by the renderer
 *   row4  # # # # #  #  .  .  .  .     bumper, dark diffuser in the middle
 *   row5  # # # # #  #  #  #  #  #     sill
 *   row6  # # # . .  .  .  .  .  .     tyres
 */

`default_nettype none

module car_sprite (
    input  wire [2:0] row,
    input  wire [3:0] col,
    output wire       pix
);

  reg [15:0] line;

  always @(*) begin
    case (row)
      3'd0:    line = 16'hFF80;   // 1111_1111_1000_0000
      3'd1:    line = 16'h0100;   // 0000_0001_0000_0000
      3'd2:    line = 16'hFF80;
      3'd3:    line = 16'hFFC0;   // 1111_1111_1100_0000
      3'd4:    line = 16'h0FC0;   // 0000_1111_1100_0000
      3'd5:    line = 16'hFFC0;
      3'd6:    line = 16'h01C0;   // 0000_0001_1100_0000
      default: line = 16'h0000;
    endcase
  end

  assign pix = line[col];

endmodule
