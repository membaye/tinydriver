/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * car_sprite -- the player's car, seen from behind: 24 x 8 cells drawn at
 * 8 x 8 px, so 192 x 64 on screen.  Only the left half is described; the
 * renderer mirrors the column index about the centre line.
 *
 * Columns are numbered in a 16-column space so that the mirror is a plain
 * bit inversion: columns 0..3 are padding, the car is 4..15, and column 15
 * is next to the centre line.  Colour comes from where the cell is, so the
 * whole sprite is a handful of comparisons rather than a table:
 *
 *   col:   4 5 6 7 8 9 10 11 12 13 14 15
 *   row0   . . . . W W W  W  W  W  W  W     roof
 *   row1   . G G G G G G  G  G  G  G  G     rear wing (grey)
 *   row2   . . W W W G W  K  K  K  K  K     deck, wing strut, dark gap under the wing
 *   row3   W W W W W W W  W  W  W  W  W     body
 *   row4   W T T T T W W  W  W  W  K  K     tail lights, number plate (black)
 *   row5   W W W W W W W  W  W  W  K  K     number plate
 *   row6   W W W W W W W  W  W  W  W  W     bumper
 *   row7   K K K K K . .  .  .  .  .  .     tyres
 *
 * code: 0 body (white, orange in a crash), 1 grey, 2 black, 3 tail light.
 * The plate is 4 x 2 cells (32 x 16 px); the renderer writes UW on it.
 */

`default_nettype none

module car_sprite (
    input  wire [2:0] row,
    input  wire [3:0] col,
    output reg        on,
    output reg  [1:0] code
);

  always @(*) begin
    on   = (col >= 4'd4);
    code = 2'd0;
    case (row)
      3'd0: on = (col >= 4'd8);
      3'd1: begin
        on   = (col >= 4'd5);
        code = 2'd1;
      end
      3'd2: begin
        on = (col >= 4'd6);
        if (col == 4'd9)       code = 2'd1;
        else if (col >= 4'd11) code = 2'd2;
      end
      3'd4: if ((col >= 4'd5) && (col <= 4'd8)) code = 2'd3;
            else if (col >= 4'd14)         code = 2'd2;
      3'd5: if (col >= 4'd14) code = 2'd2;
      3'd7: begin
        on   = (col >= 4'd4) && (col <= 4'd8);
        code = 2'd2;
      end
      default: ;
    endcase
  end

endmodule
