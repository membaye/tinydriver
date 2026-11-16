/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * car_sprite -- the player's car, seen from behind: 24 x 8 cells drawn at
 * 8 x 8 px, so 192 x 64 on screen.  Only the left half is described; the
 * renderer mirrors the column index, and the pixel within the cell, about
 * the centre line.
 *
 * Columns are numbered in a 16-column space so that the mirror is a plain
 * bit inversion: columns 0..3 are padding, the car is 4..15, and column 15
 * is next to the centre line.  Colour comes from where the cell is, so the
 * whole sprite is a handful of comparisons rather than a table:
 *
 *   col:   4 5 6 7 8 9 10 11 12 13 14 15
 *   row0   . . . . . . .  .  .  .  .  .
 *   row1   . . w w w w w  w  w  w  w  w     wing: the lower 4 px of the cell
 *   row2   . . W K K K K  K  K  K  K  K     wing support, dark slot under the wing
 *   row3   W W W W W W W  W  W  W  W  W     body
 *   row4   W L T T T K K  K  K  K  K  K     corner lamp, tail lights, black panel (plate at 14..15)
 *   row5   G G G G G G G  G  G  G  K  K     lower body in grey, number plate
 *   row6   G G G G K K K  E  E  K  K  K     valance, exhaust
 *   row7   K K K K K . .  .  .  .  .  .     tyre
 *
 * Three things are finer than a cell, all from the pixel-within-cell bits:
 *
 *   corners   the outer corner of the wing (row 1), of the body (row 3) and
 *             of the tyre (row 7) is cut at 45 degrees
 *   lamps     the corner lamp and the tail lights are 6 px high: the top
 *             and bottom pixel rows of their cells are panel
 *   exhaust   4 px high, in the middle of its cells
 *
 * code: 0 body (white, orange in a crash), 1 grey, 2 black, 3 tail light.
 * lamp marks the corner lamp, which the renderer colours as a variant of the
 * body.  The plate is 4 x 2 cells (32 x 16 px); the renderer writes UW on it.
 */

`default_nettype none

module car_sprite (
    input  wire [2:0] row,
    input  wire [3:0] col,
    input  wire [2:0] px,     // pixel within the cell, counted from the car's outer side
    input  wire [2:0] py,     // pixel within the cell, counted from the top
    output reg        on,
    output reg  [1:0] code,
    output reg        lamp
);

  // One comparison cuts all three corners.  px < 7 - py is the triangle above
  // the rising diagonal: the top outer corner.  The tyre's corner is the
  // bottom outer one, px < py.  7 - py is ~py, and the tyre's row is the only
  // one of the three with bit 2 set, so that bit picks the operand.
  wire cut   = (px < (py ^ {3{!row[2]}}));
  wire edge_y = (py == 3'd0) || (py == 3'd7);                   // top or bottom pixel row of the cell
  wire mid_y  = py[2] ^ py[1];                                  // pixel rows 2..5

  always @(*) begin
    on   = (col >= 4'd4);                                       // rows 3..6 are full width
    code = 2'd0;
    lamp = 1'b0;
    case (row)
      3'd0: on = 1'b0;
      3'd1: on = (col >= 4'd6) && py[2] && !((col == 4'd6) && cut);     // wing, corner cut
      3'd2: begin
        on = (col >= 4'd6);
        if (col != 4'd6) code = 2'd2;                           // the slot; column 6 is the support
      end
      3'd3: if ((col == 4'd4) && cut) on = 1'b0;                // shoulder
      3'd4: if ((col >= 4'd9) || ((col != 4'd4) && edge_y)) code = 2'd2;   // panel, and around the lamps
            else if (col == 4'd5)                           lamp = 1'b1;   // corner lamp
            else if (col != 4'd4)                           code = 2'd3;   // tail lights, columns 6..8
      3'd5: code = (col >= 4'd14) ? 2'd2 : 2'd1;                // plate : lower body
      3'd6: code = (!col[3] || (((col == 4'd11) || (col == 4'd12)) && mid_y)) ? 2'd1 : 2'd2;   // body, exhaust : valance
      default: begin                                            // row 7
        on   = (col >= 4'd4) && (col <= 4'd8) && !((col == 4'd4) && cut);  // tyre, corner cut
        code = 2'd2;
      end
    endcase
  end

endmodule
