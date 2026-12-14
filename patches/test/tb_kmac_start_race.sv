// Firmware starts a hash while a hardware application asks KMAC for one, at every cycle offset around the arbitration.
// Inputs change on the falling clock edge. Whoever wins, the application must get its digest and firmware must be able to hash afterwards, with no reset between.
// Run by run.sh. Exit text: "RESULT: pass" or "RESULT: FAIL".
module tb_kmac_start_race #(parameter bit EnMasking = 0);
  import kmac_pkg::*;
  import kmac_reg_pkg::*;
  import tlul_pkg::*;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  tl_h2d_t tl_h, tl_q; tl_d2h_t tl_d;
  app_req_t [3:0] app_req; app_rsp_t [3:0] app_rsp;
  edn_pkg::edn_req_t edn_req; edn_pkg::edn_rsp_t edn_rsp;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) edn_rsp <= '0;
    else begin
      edn_rsp.edn_ack <= edn_req.edn_req && !edn_rsp.edn_ack;
      edn_rsp.edn_bus <= edn_rsp.edn_bus * 32'd1664525 + 32'd1013904223;
      edn_rsp.edn_fips <= 1'b1;
    end

  always_comb begin // the bus integrity bits every OpenTitan block checks
    tl_h = tl_q;
    tl_h.a_user.instr_type = prim_mubi_pkg::MuBi4False;
    tl_h.a_user.cmd_intg = get_cmd_intg(tl_h);
    tl_h.a_user.data_intg = get_data_intg(tl_h.a_data);
  end

  kmac #(.EnMasking(EnMasking)) dut (
    .clk_i(clk), .rst_ni(rst_n), .rst_shadowed_ni(rst_n), .clk_edn_i(clk), .rst_edn_ni(rst_n),
    .tl_i(tl_h), .tl_o(tl_d),
    .alert_rx_i({NumAlerts{prim_alert_pkg::ALERT_RX_DEFAULT}}), .alert_tx_o(),
    .keymgr_key_i(keymgr_dpe_pkg::HW_KEY_REQ_DEFAULT),
    .app_i(app_req), .app_o(app_rsp), .entropy_o(edn_req), .entropy_i(edn_rsp),
    .lc_escalate_en_i(lc_ctrl_pkg::Off),
    .intr_kmac_done_o(), .intr_fifo_empty_o(), .intr_kmac_err_o(), .en_masking_o(), .idle_o());

  localparam int INTR = 'h00, CFG = 'h14, CMD = 'h18, STATUS = 'h1c, ENTROPY = 'h28, STATE = 'h400, FIFO = 'h800;
  localparam logic [31:0] START = 'h07, PROCESS = 'h32, DONE = 'h35, ERR_PROCESSED = 'h400;
  localparam logic [31:0] ABC_0 = 32'h60663348, ABC_1 = 32'h77a86013; // SHAKE256("abc"), first 8 bytes

  task automatic bus(input bit wr, input int addr, input logic [31:0] wdata, input logic [3:0] mask,
                     output logic [31:0] rdata);
    bit taken = 0;
    tl_q.a_valid = 1; tl_q.a_opcode = wr ? (&mask ? PutFullData : PutPartialData) : Get;
    tl_q.a_size = &mask ? 2 : 0; tl_q.a_address = addr; tl_q.a_mask = mask; tl_q.a_data = wdata;
    while (!taken) begin #1 taken = tl_d.a_ready; @(negedge clk); end
    tl_q.a_valid = 0;
    #1;
    while (!tl_d.d_valid) begin @(negedge clk); #1; end
    if (tl_d.d_error) begin $display("bus error at %h", addr); $finish; end
    rdata = tl_d.d_data;
    @(negedge clk);
  endtask
  logic [31:0] nul;
  task automatic wr(input int addr, input logic [31:0] d); bus(1, addr, d, 4'hf, nul); endtask

  task automatic reset();
    rst_n = 0; tl_q = TL_H2D_DEFAULT; app_req = '0;
    repeat (5) @(negedge clk);
    rst_n = 1;
    repeat (5) @(negedge clk);
    wr(ENTROPY, 0); wr(ENTROPY, 0);
    wr(CFG, 'h24); wr(CFG, 'h24); // SHAKE256
    for (int i = 0; i < 2000; i++) begin
      logic [31:0] s;
      bus(0, STATUS, 0, 4'hf, s);
      if (s[20]) return;
    end
    $display("no entropy"); $finish;
  endtask

  task automatic wait_status(input int b, output bit ok);
    logic [31:0] s;
    ok = 0;
    for (int i = 0; i < 400 && !ok; i++) begin bus(0, STATUS, 0, 4'hf, s); ok = s[b]; end
  endtask

  // The rest of a firmware hash of "abc", after the start command.
  task automatic finish_hash(output bit ok);
    logic [31:0] a, b, e;
    bit s;
    wait_status(1, s); ok = s;
    if (!s) return;
    bus(1, FIFO, 32'h00000061, 4'b0001, nul); bus(1, FIFO, 32'h00000062, 4'b0001, nul); bus(1, FIFO, 32'h00000063, 4'b0001, nul);
    wr(CMD, PROCESS);
    wait_status(2, s); ok &= s;
    bus(0, STATE, 0, 4'hf, a); bus(0, STATE + 4, 0, 4'hf, b);
    if (EnMasking) begin
      logic [31:0] m;
      bus(0, STATE + 'h100, 0, 4'hf, m); a ^= m;
      bus(0, STATE + 'h104, 0, 4'hf, m); b ^= m;
    end
    ok &= a == ABC_0 && b == ABC_1;
    wr(CMD, DONE);
    bus(0, INTR, 0, 4'hf, e); ok &= !e[2];
  endtask

  // What the programmer's guide gives firmware to recover from an error.
  task automatic recover();
    bit ok;
    wr(CMD, ERR_PROCESSED); wr(INTR, 'h4);
    wait_status(0, ok);
  endtask

  logic [63:0] app_digest; bit app_done;
  task automatic app_word(input logic [63:0] d, input bit last);
    bit taken = 0;
    app_req[1].req_valid = 1; app_req[1].data_s0 = d; app_req[1].req_last = last;
    while (!taken) begin #1 taken = app_rsp[1].req_ready; @(negedge clk); end
    app_req[1].req_valid = 0; app_req[1].req_last = 0;
  endtask
  task automatic application(input int delay); // two message words, as the life-cycle block's token
    app_done = 0;
    repeat (delay) @(negedge clk);
    app_req[1].rsp_ready = 1; app_req[1].strb = '1;
    app_word(64'h0123456789abcdef, 0); app_word(64'hfedcba9876543210, 1);
    #1;
    while (!app_rsp[1].rsp_valid) begin @(negedge clk); #1; end
    app_digest = app_rsp[1].digest_s0[63:0] ^ (EnMasking ? app_rsp[1].digest_s1[63:0] : 64'h0);
    @(negedge clk); app_done = 1;
  endtask

  int bad = 0, errors = 0, races = 0;
  string at = "start";
  initial begin
    logic [63:0] want; bit ok; logic [31:0] e;
    reset(); at = "first firmware hash";
    wr(CMD, START); finish_hash(ok); at = "first application hash";
    application(0); want = app_digest;
    if (!ok || want == 0) begin $display("the test itself does not work: hash ok %0d", ok); bad++; end
    // hasty: firmware sends its next command (an empty message) at once, without looking for an error
    for (int hasty = 0; hasty < 2; hasty++) for (int offset = 0; offset < 24; offset++) begin
      bit after;
      at = "sweep";
      reset();
      fork
        application(offset);
        begin
          repeat (8) @(negedge clk);
          wr(CMD, START);
          if (hasty) wr(CMD, PROCESS);
          repeat (20) @(negedge clk);
          bus(0, INTR, 0, 4'hf, e);
          if (!e[2] && hasty) begin wait_status(2, ok); wr(CMD, DONE); if (!ok) begin $display("offset %0d: firmware won, no hash", offset); bad++; end end
          if (!e[2] && !hasty) begin finish_hash(ok); if (!ok) begin $display("offset %0d: firmware won, wrong hash", offset); bad++; end end
        end
      join_none
      begin : wait_both
        int t = 0;
        repeat (30) @(negedge clk);
        while (!app_done && t < 20000) begin @(negedge clk); t++; end
        repeat (3000) @(negedge clk);
      end
      if (!app_done || app_digest != want) begin $display("offset %0d: the application got no or a wrong digest", offset); bad++; end
      if (e[2]) begin races += !hasty; recover(); end
      wr(CMD, START); finish_hash(after);
      if (!after) begin recover(); wr(CMD, START); finish_hash(after); if (!after) begin recover(); wr(CMD, START); finish_hash(after); end end
      $display("%s offset %2d: %s, next firmware hash %s", hasty ? "hasty" : "     ", offset, e[2] ? "firmware told of an error" : "no error", after ? "ok" : "REFUSED FOR GOOD");
      if (!after) bad++;
      disable fork;
    end
    if (races == 0 || races == 24) begin $display("the sweep misses the arbitration"); bad++; end
    $display("EnMasking %0d, %0d bad. RESULT: %s", EnMasking, bad, bad == 0 ? "pass" : "FAIL");
    $finish;
  end
  initial begin
    #5ms;
    $display("RESULT: FAIL, timeout: %s; reset %0d; bus valid %0d ready %0d address %h answer %0d; application valid %0d ready %0d answer %0d",
             at, rst_n, tl_h.a_valid, tl_d.a_ready, tl_h.a_address, tl_d.d_valid, app_req[1].req_valid, app_rsp[1].req_ready, app_rsp[1].rsp_valid);
    $finish;
  end
endmodule
