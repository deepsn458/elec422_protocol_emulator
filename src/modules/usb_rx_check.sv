// usb_rx_check - CRC16 checker for received low-speed USB data packets
//
//   * Watches the D+/D- levels the state machine samples with IN PINS, 1
//     (one sample per USB bit) while a packet is received.
//   * Undoes NRZI (no change = 1, change = 0; the line idles with D+ low),
//     finds the end of SYNC (the first 1 after a 0), drops the stuffed bit
//     after six 1s, skips the 8 PID bits and runs CRC16 over the rest.
//   * The first SE0 sample (D+ and D- low) ends the packet. Later samples
//     only advance sample_cnt.
//   * crc_good is high once a packet with whole bytes and a correct CRC16 has
//     ended. Handshakes (no CRC16) and silence leave it low.
//   * sample_cnt counts every sample modulo 16: the number of samples in the
//     last, partial ISR word.
//   * clear restarts the checker for the next packet.

`default_nettype none

module usb_rx_check (
  input  logic       clk,
  input  logic       rst,          // synchronous, active high
  input  logic       clear,        // one-cycle pulse, wins over sample
  input  logic       sample,       // dp and dm hold a new bit sample
  input  logic       dp,
  input  logic       dm,
  output logic       crc_good,
  output logic [3:0] sample_cnt
);

  localparam logic [15:0] POLY    = 16'h8005;   // x^16 + x^15 + x^2 + 1
  localparam logic [15:0] RESIDUE = 16'h800D;   // after data and a good CRC16

  logic        prev_dp;            // previous sample's level
  logic        ended;              // SE0 seen
  logic        seen_zero;          // inside SYNC
  logic        synced;             // SYNC complete
  logic        pid_done;
  logic [2:0]  ones;               // consecutive 1s, for unstuffing
  logic [2:0]  bit_cnt;            // bit position in the current byte
  logic [15:0] crc;

  logic se0, data_bit, stuffed;

  assign se0      = !dp && !dm;
  assign data_bit = (dp == prev_dp);
  assign stuffed  = (ones == 3'd6);
  assign crc_good = ended && pid_done && (bit_cnt == 3'd0) && (crc == RESIDUE);

  always_ff @(posedge clk) begin
    if (rst || clear) begin
      prev_dp    <= 1'b0;
      ended      <= 1'b0;
      seen_zero  <= 1'b0;
      synced     <= 1'b0;
      pid_done   <= 1'b0;
      ones       <= '0;
      bit_cnt    <= '0;
      crc        <= '1;
      sample_cnt <= '0;
    end else if (sample) begin
      sample_cnt <= sample_cnt + 4'd1;
      if (se0) begin
        ended <= 1'b1;
      end else if (!ended) begin
        prev_dp <= dp;
        if (!synced) begin
          if (!data_bit) begin
            seen_zero <= 1'b1;
          end else if (seen_zero) begin
            synced <= 1'b1;
            ones   <= 3'd1;        // SYNC's final 1 counts towards stuffing
          end
        end else if (stuffed) begin
          ones <= '0;              // drop the stuffed bit
        end else begin
          ones    <= data_bit ? ones + 3'd1 : 3'd0;
          bit_cnt <= bit_cnt + 3'd1;
          if (!pid_done)
            pid_done <= (bit_cnt == 3'd7);
          else
            crc <= {crc[14:0], 1'b0} ^ ((crc[15] ^ data_bit) ? POLY : 16'h0000);
        end
      end
    end
  end

endmodule

`default_nettype wire
