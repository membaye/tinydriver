/*
 * Copyright (c) 2026 Matthew Embaye
 * SPDX-License-Identifier: Apache-2.0
 *
 * the car sprite, 24 x 8 cells drawn at 8 x 8 px, so 192 x 64 on screen.
 * i only describe the left half and the renderer mirrors it, which halves the
 * logic, and then overlays the plate
 *
 * columns are numbered in a 16 column space so that the mirror is a plain bit
 * inversion: columns 0..3 are padding, the car is 4..15, and column 15 is right
 * next to the centre line. the colours come from where the cell is, so the
 * whole sprite is a handful of comparisons rather than a lut
 *
 *  visualized (w white, g grey, k black, t tail light, l corner lamp, e exhaust):
 *   col:   4 5 6 7 8 9 10 11 12 13 14 15
 *   row0   . . . . . . .  .  .  .  .  .
 *   row1   . . w w w w w  w  w  w  w  w     this is the roof (only its lower 4 px)
 *   row2   . . w k k k k  k  k  k  k  k     roof support, rear window
 *   row3   w w w w w w w  w  w  w  w  w     main body
 *   row4   w l t t t k k  k  k  k  k  k     tail lights, (plate at 14..15)
 *   row5   g g g g g g g  g  g  g  k  k     bumper + plate
 *   row6   g g g g k k k  e  e  k  k  k     exhaust
 *   row7   k k k k k . .  .  .  .  .  .     tires
 *
 * in an attempt to improve the artistry (this is my fourth or fifth car
 * attempt), i have three things finer than a cell, all from the pixel within
 * cell bits:
 * - corners: the outer corner of the roof (row 1), of the body (row 3) and of
 *            the tire (row 7) is cut at 45 degrees
 * - lamps:   the corner lamp and the tail lights are 6 px high, since the top
 *            and bottom pixel rows of their cells are panel
 * - exhaust: 4 px high, in the middle of its cells
 *
 * code: 0 body (white, orange in a crash), 1 grey, 2 black, 3 tail light. lamp
 * marks the corner lamp, which the renderer colours as a variant of the body.
 * the plate is 4 x 2 cells (32 x 16 px); the renderer writes UW on it.
 */

`default_nettype none

module car (
    input  wire [2:0] row,
    input  wire [3:0] col,
    input  wire [2:0] px,     // pixel within the cell, counted from the car's outer side
    input  wire [2:0] py,     // pixel within the cell, counted from the top
    output reg        on,
    output reg  [1:0] code,
    output reg        lamp
);

  // we can do a single comparison to cut all three corners: px < 7 - py is the
  // triangle above the rising diagonal, the top outer corner. then the tire's
  // corner is the bottom outer one, px < py. 7 - py is just ~py, and the tire's
  // row is the only one of the three with bit 2 set, so that bit picks the operand.

  wire cut   = (px < (py ^ {3{!row[2]}}));
  wire edge_y = (py == 3'd0) || (py == 3'd7);                   // top or bottom pixel row of the cell
  wire mid_y  = py[2] ^ py[1];                                  // pixel rows 2..5

  always @(*) begin
    on   = (col >= 4'd4);                                       // rows 3..6 are full width
    code = 2'd0;
    lamp = 1'b0;
    case (row)
      3'd0: on = 1'b0;
      3'd1: on = (col >= 4'd6) && py[2] && !((col == 4'd6) && cut);     // roof, corner cut
      3'd2: begin
        on = (col >= 4'd6);
        if (col != 4'd6) code = 2'd2;                           // the rear window; column 6 is the roof support
      end
      3'd3: if ((col == 4'd4) && cut) on = 1'b0;                // body corner
      3'd4: if ((col >= 4'd9) || ((col != 4'd4) && edge_y)) code = 2'd2;   // panel, and around the lamps
            else if (col == 4'd5)                           lamp = 1'b1;   // corner lamp
            else if (col != 4'd4)                           code = 2'd3;   // tail lights, columns 6..8
      3'd5: code = (col >= 4'd14) ? 2'd2 : 2'd1;                // plate : bumper
      3'd6: code = (!col[3] || (((col == 4'd11) || (col == 4'd12)) && mid_y)) ? 2'd1 : 2'd2;   // bumper, exhaust : black
      default: begin                                            // row 7
        on   = (col >= 4'd4) && (col <= 4'd8) && !((col == 4'd4) && cut);  // tire, corner cut
        code = 2'd2;
      end
    endcase
  end

endmodule
