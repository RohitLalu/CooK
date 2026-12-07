// tb_fault.v
// One run of the fault study (benchmarks/run_fault_study.py): does a copy made
// after the start-up test go wrong, and is anyone told?
// Any mesh size (-DNOC_MESH_X, -DNOC_MESH_Y): testbench cores on every tile
// but the last through ni.v, gateway and DMA model on the last tile. The
// runner compiles it with one block as gates and the rest as RTL (wrap.v gives
// both the original module names; GATE_NI = the tile whose interface is gates).
// fault_vpi.c holds one net (or two) at 0 or 1 for the whole run.
//   +fault=<hex>   links silent from power-up (bit tile*4 + direction)
//   +flip          the +fault links flip a bit of every flit instead
//   +hit=<hex> +hitn=<n>   one link (one bit, same layout): flip a bit of the
//                  n-th flit it carries after start-up, then heal
// Each tile in turn claims the DMA lock and makes three copies of WORDS words:
//   load  DDR -> own RAM        store  own RAM -> DDR
//   back  the stored words -> own RAM, then the core compares them
// A copy is TOLD ok when the requester saw the done bit and no poison, hang or
// time limit (the rules of demo_tests/programs/dma_lock.c). The gateway sets
// done only after its copy check passes; a rejected copy (STATUS bit 4 or 5)
// counts as not told ok. RIGHT means the
// words, read by the testbench from the memories, are the expected ones and
// the DMA was given the expected DDR address.
// Prints one line:
//   FS ready=<0|1> bist=<hex> rts=<hex> dead=<hex> avail=<hex> told=<bits> right=<bits>
//      cmp=<one bit per tile: core's own comparison passed> stray=<words changed elsewhere>
//      ni=<hex NI and gateway flags> rt=<hex router flags> cyc=<n> lim=<0|1>
//      hit=<0|1: the +hitn flit was corrupted>
//   FL <flits each link carried after start-up, link tile*4 + d, from 0>
// told and right: bit 3*tile + {0 load, 1 store, 2 back}.

`timescale 1ns/1ps
`include "noc_defs.vh"

module tb_fault;

    localparam NT = `NOC_NUM_TILES;
    localparam FW = `NOC_FLIT_W;
    localparam integer WORDS = 8;
    localparam integer NC = NT - 1;                  // core tiles
    localparam integer LIMIT = 40000 * NC;           // cycles for the whole run
    localparam [31:0] GW  = NC << 12;
    localparam [31:0] DMA = GW + 32'h200;
    localparam [31:0] POISON = `NOC_POISON_DATA;

    generate
        if (NT > 16 || `NOC_OFFSET_BITS != 12) begin : tb_check
            TB_ERROR_tb_fault_assumes_at_most_16_tiles_of_4KB u_err ();
        end
    endgenerate

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    reg  [4*NT-1:0]  fault = 0, hit = 0;
    reg              flip = 0;
    wire [NT-1:0]    ni2r_valid, ni2r_ready, r2ni_valid, r2ni_ready, r2ni_room;
    wire [NT*FW-1:0] ni2r_flit, r2ni_flit;
    wire [NT*5*`NOC_E_W-1:0] rt_in_err;
    wire [NT*5-1:0]  rt_out_dead, rt_out_wd;
    wire [NT*8-1:0]  rt_drop_cnt;
    wire [NT*10-1:0] bist_status, rt_status;
    wire             mesh_done;
    wire [`NOC_LINKS_W-1:0] sw_dead;

    noc_mesh u_mesh (
        .clk(clk), .rst_n(rst_n),
        .loc_in_valid(ni2r_valid), .loc_in_ready(ni2r_ready), .loc_in_flit(ni2r_flit),
        .loc_out_valid(r2ni_valid), .loc_out_ready(r2ni_ready),
        .loc_out_room(r2ni_room), .loc_out_flit(r2ni_flit),
        .port_disable({NT*5{1'b0}}), .err_clear(1'b0),
        .rt_in_err(rt_in_err), .rt_out_dead(rt_out_dead),
        .rt_out_wd(rt_out_wd), .rt_drop_cnt(rt_drop_cnt),
        .fault_rt_mask(fault), .fault_rt_flip(flip), .fault_router({NT{1'b0}}),
        .bist_status(bist_status), .rt_status(rt_status), .sw_dead(sw_dead), .bist_done(mesh_done)
    );

    reg  [NC-1:0]    c_valid = 0;
    reg  [31:0]      c_addr = 0, c_wdata = 0;
    reg  [3:0]       c_wstrb = 0;
    wire [NC-1:0]    c_ready;
    wire [NC*32-1:0] c_rdata;
    wire [NC*5-1:0]  ni_err;
    wire [4:0]       gw_err;
    event            fill, dump;                      // all_ram -> tile RAMs, tile RAMs -> all_ram
    reg  [31:0]      all_ram [0:NC*1024-1];

    genvar gt;
    generate for (gt = 0; gt < NC; gt = gt + 1) begin : t
        ni #(.MY_ID(gt), .GW_ID(NC), .RD_PROTECT(1)) u_ni (
            .clk(clk), .rst_n(rst_n),
            .mem_valid(c_valid[gt]), .mem_instr(1'b0), .mem_ready(c_ready[gt]),
            .mem_addr(c_addr), .mem_wdata(c_wdata), .mem_wstrb(c_wstrb), .mem_rdata(c_rdata[gt*32 +: 32]),
            .in_valid(r2ni_valid[gt]), .in_ready(r2ni_ready[gt]), .in_room(r2ni_room[gt]),
            .in_flit(r2ni_flit[gt*FW +: FW]),
            .out_valid(ni2r_valid[gt]), .out_ready(ni2r_ready[gt]), .out_flit(ni2r_flit[gt*FW +: FW]),
            .err_flags(ni_err[gt*5 +: 5]), .sw_status(), .bist_status(bist_status[gt*10 +: 10]),
            .core_trap(1'b0), .core_restart(), .rt_flags(31'b0)
        );
        integer w;
        if (gt == `GATE_NI) begin : m
            always @(fill) for (w = 0; w < 1024; w = w + 1) u_ni.g.u.mem[w] = all_ram[gt*1024 + w];
            always @(dump) for (w = 0; w < 1024; w = w + 1) all_ram[gt*1024 + w] = u_ni.g.u.mem[w];
        end else begin : m
            always @(fill) for (w = 0; w < 1024; w = w + 1) u_ni.r.u.mem[w] = all_ram[gt*1024 + w];
            always @(dump) for (w = 0; w < 1024; w = w + 1) all_ram[gt*1024 + w] = u_ni.r.u.mem[w];
        end
    end endgenerate

    wire [9:0]  awaddr, araddr;
    wire        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
    wire [31:0] wdata, rdata, mm_tdata, s2_tdata;
    wire [3:0]  wstrb, mm_tkeep, s2_tkeep;
    wire [1:0]  bresp, rresp;
    wire        mm_tlast, mm_tvalid, mm_tready, s2_tlast, s2_tvalid, s2_tready;
    wire [2:0]  gw_flags;
    wire        sys_ready;
    wire [NT-1:0] avail;

    // the DDR zones are drawn for three core tiles; larger meshes share one zone
    gw_ni #(.MY_ID(NC), .ZONE_EN(NT == 4)) u_gw (
        .clk(clk), .rst_n(rst_n),
        .in_valid(r2ni_valid[NC]), .in_ready(r2ni_ready[NC]), .in_room(r2ni_room[NC]),
        .in_flit(r2ni_flit[NC*FW +: FW]),
        .out_valid(ni2r_valid[NC]), .out_ready(ni2r_ready[NC]), .out_flit(ni2r_flit[NC*FW +: FW]),
        .m_axil_awaddr(awaddr), .m_axil_awvalid(awvalid), .m_axil_awready(awready),
        .m_axil_wdata(wdata), .m_axil_wstrb(wstrb), .m_axil_wvalid(wvalid), .m_axil_wready(wready),
        .m_axil_bresp(bresp), .m_axil_bvalid(bvalid), .m_axil_bready(bready),
        .m_axil_araddr(araddr), .m_axil_arvalid(arvalid), .m_axil_arready(arready),
        .m_axil_rdata(rdata), .m_axil_rresp(rresp), .m_axil_rvalid(rvalid), .m_axil_rready(rready),
        .s_axis_mm2s_tdata(mm_tdata), .s_axis_mm2s_tkeep(mm_tkeep), .s_axis_mm2s_tlast(mm_tlast),
        .s_axis_mm2s_tvalid(mm_tvalid), .s_axis_mm2s_tready(mm_tready),
        .m_axis_s2mm_tdata(s2_tdata), .m_axis_s2mm_tkeep(s2_tkeep), .m_axis_s2mm_tlast(s2_tlast),
        .m_axis_s2mm_tvalid(s2_tvalid), .m_axis_s2mm_tready(s2_tready),
        .err_flags(gw_err), .sw_status(), .gw_flags(gw_flags), .gw_info(),
        .bist_mesh_done(mesh_done), .bist_own_status(bist_status[NC*10 +: 10]),
        .sys_ready(sys_ready), .avail(avail), .sw_dead(sw_dead),
        .rt_flags(31'b0)
    );

    axi_dma_model u_dma (
        .clk(clk), .rst_n(rst_n),
        .s_awaddr(awaddr), .s_awvalid(awvalid), .s_awready(awready),
        .s_wdata(wdata), .s_wstrb(wstrb), .s_wvalid(wvalid), .s_wready(wready),
        .s_bresp(bresp), .s_bvalid(bvalid), .s_bready(bready),
        .s_araddr(araddr), .s_arvalid(arvalid), .s_arready(arready),
        .s_rdata(rdata), .s_rresp(rresp), .s_rvalid(rvalid), .s_rready(rready),
        .mm2s_tdata(mm_tdata), .mm2s_tkeep(mm_tkeep), .mm2s_tlast(mm_tlast),
        .mm2s_tvalid(mm_tvalid), .mm2s_tready(mm_tready),
        .s2mm_tdata(s2_tdata), .s2mm_tkeep(s2_tkeep), .s2mm_tlast(s2_tlast),
        .s2mm_tvalid(s2_tvalid), .s2mm_tready(s2_tready)
    );

    // ---- flits per link after start-up; one corrupted flit (+hit, +hitn) ----
    integer fl [0:4*NT-1];
    integer k, q, hk = 0, hitn = 0;
    reg     hit_on = 0, did_hit = 0;
    initial for (q = 0; q < 4*NT; q = q + 1) fl[q] = 0;
    always @(posedge clk)
        if (sys_ready === 1'b1)
            for (q = 0; q < 4*NT; q = q + 1)
                if (u_mesh.r_out_valid[(q/4)*5 + q%4] && u_mesh.r_out_ready[(q/4)*5 + q%4]) fl[q] = fl[q] + 1;
    // the link_buffer writes the flit at the next edge with the flip applied;
    // mask set after and cleared before flip, so the link is never silent
    always @(posedge clk) begin
        #1;
        if (hit_on) begin fault = 0;  flip = 0;  hit_on = 0; end
        if (hitn > 0 && !did_hit && sys_ready === 1'b1 && fl[hk] == hitn - 1 &&
            u_mesh.r_out_valid[(hk/4)*5 + hk%4] && u_mesh.r_out_ready[(hk/4)*5 + hk%4]) begin
            flip = 1;  fault = hit;  hit_on = 1;  did_hit = 1;
        end
    end

    // ---- one core access; a core that hangs stays failed ----
    integer cyc = 0;
    always @(posedge clk) cyc = cyc + 1;
    reg        hung;
    reg [31:0] rd;
    integer    n;
    task xfer;
        input integer who;
        input [31:0] a;
        input [31:0] d;
        input [3:0]  s;
        begin
            rd = POISON;
            if (!hung) begin
                c_addr = a;  c_wdata = d;  c_wstrb = s;  c_valid[who] = 1'b1;
                n = 0;
                @(posedge clk); #1;
                while (c_ready[who] !== 1'b1 && n < 8000) begin @(posedge clk); #1; n = n + 1; end
                if (n >= 8000) hung = 1'b1;
                else rd = c_rdata[who*32 +: 32];
                c_valid[who] = 1'b0;
            end
        end
    endtask

    reg got;                                          // result of wait_bit
    integer t0;
    task wait_bit;
        input integer who;
        input [31:0] a;
        input [31:0] mask;
        begin
            got = 1'b0;  t0 = cyc;
            begin : poll
                while (cyc - t0 < 40000 && cyc < LIMIT) begin
                    xfer(who, a, 0, 4'h0);
                    if (hung || rd === POISON) disable poll;
                    if ((rd & mask) !== 32'b0 && (rd & mask) !== 32'bx) begin got = 1'b1; disable poll; end
                end
            end
        end
    endtask

    // ---- reference copies of every memory ----
    reg [31:0] x_ram [0:NC*1024-1];
    reg [31:0] x_ddr [0:1023];
    function [31:0] mix;                              // pattern with every bit both 0 and 1 in 8 words
        input [31:0] k;
        mix = (k * 32'h9E37_79B1) ^ (k[0] ? 32'hFFFF_FFFF : 32'h0) ^ (k << 13);
    endfunction
    function [31:0] zone;
        input integer who;
        zone = (NT != 4 || who == 0) ? 32'h0000_0000 : (who == 1) ? 32'h02C0_0000 : 32'h0580_0000;
    endfunction

    localparam integer LD = 32'h400, ST = 32'h500, BK = 32'h600;   // byte offsets in a tile
    reg [3*NC-1:0] told = 0, right = 0;
    reg [NC-1:0] cmp = 0;
    integer who, i, stray;
    reg ok, started, lim;
    reg [31:0] v, base;

    task judge_ram;                                   // WORDS at byte offset o of tile `who` as expected?
        input integer o;
        begin
            ok = 1'b1;
            -> dump;  #1;
            for (i = 0; i < WORDS; i = i + 1)
                if (all_ram[who*1024 + o/4 + i] !== x_ram[who*1024 + o/4 + i]) ok = 1'b0;
        end
    endtask

    task mm2s;                                        // DDR byte address a -> own RAM offset o
        input [31:0] a;
        input integer o;
        begin
            xfer(who, GW + 32'h100, base + o, 4'hF);
            xfer(who, DMA + 32'h00, 32'h1, 4'hF);
            xfer(who, DMA + 32'h18, a, 4'hF);
            xfer(who, DMA + 32'h28, WORDS*4, 4'hF);
            wait_bit(who, GW + 32'h10C, 32'h12);      // done or rejected
            started = got && rd[1] === 1'b1;
            if (got) begin
                xfer(who, GW + 32'h10C, 32'h12, 4'hF);
                repeat (200) @(posedge clk);          // let the last posted words land
                #1;
            end
        end
    endtask

    initial begin
        if ($value$plusargs("fault=%h", fault)) ;
        if ($test$plusargs("flip")) flip = 1;
        if ($value$plusargs("hit=%h", hit) && $value$plusargs("hitn=%d", hitn))
            for (k = 0; k < 4*NT; k = k + 1) if (hit[k]) hk = k;
        hung = 1'b0;  lim = 1'b0;
        #1;
        for (i = 0; i < NC*1024; i = i + 1) begin all_ram[i] = mix(i);  x_ram[i] = mix(i); end
        for (i = 0; i < 1024; i = i + 1) begin u_dma.mem[i] = mix(i + 20000);  x_ddr[i] = mix(i + 20000); end
        -> fill;
        repeat (6) @(posedge clk);
        #1 rst_n = 1;
        while (sys_ready !== 1'b1 && cyc < 2000 + 4000*NT) begin @(posedge clk); #1; end
        if (sys_ready === 1'b1) begin : work
            for (who = 0; who < NC; who = who + 1) begin : per_tile
                hung = 1'b0;
                base = who << 12;
                wait_bit(who, GW + 32'h114, 32'h8000_0000);
                if (!got) disable per_tile;
                // load
                for (i = 0; i < WORDS; i = i + 1) x_ram[who*1024 + LD/4 + i] = x_ddr[who*16 + i];
                mm2s(zone(who) + who*64, LD);
                judge_ram(LD);
                if (u_dma.mm2s_sa !== zone(who) + who*64) ok = 1'b0;
                told[3*who] = started;  right[3*who] = ok;
                // store
                if (started) begin
                    for (i = 0; i < WORDS; i = i + 1) x_ddr[512 + who*16 + i] = x_ram[who*1024 + ST/4 + i];
                    xfer(who, GW + 32'h104, base + ST, 4'hF);
                    xfer(who, DMA + 32'h30, 32'h1, 4'hF);
                    xfer(who, DMA + 32'h48, zone(who) + 32'h800 + who*64, 4'hF);
                    xfer(who, DMA + 32'h58, WORDS*4, 4'hF);
                    xfer(who, GW + 32'h108, WORDS, 4'hF);
                    wait_bit(who, GW + 32'h10C, 32'h28);
                    started = got && rd[3] === 1'b1;
                    if (got) begin
                        xfer(who, GW + 32'h10C, 32'h28, 4'hF);
                        repeat (50) @(posedge clk);
                        #1;
                    end
                    ok = (u_dma.s2mm_da === zone(who) + 32'h800 + who*64);
                    for (i = 0; i < WORDS; i = i + 1)
                        if (u_dma.mem[512 + who*16 + i] !== x_ddr[512 + who*16 + i]) ok = 1'b0;
                    told[3*who + 1] = started;  right[3*who + 1] = ok;
                end
                // read back and compare, as a careful program would
                if (started) begin
                    for (i = 0; i < WORDS; i = i + 1) x_ram[who*1024 + BK/4 + i] = x_ddr[512 + who*16 + i];
                    mm2s(zone(who) + 32'h800 + who*64, BK);
                    judge_ram(BK);
                    if (u_dma.mm2s_sa !== zone(who) + 32'h800 + who*64) ok = 1'b0;
                    told[3*who + 2] = started;  right[3*who + 2] = ok;
                    if (started) begin
                        cmp[who] = 1'b1;
                        for (i = 0; i < WORDS; i = i + 1) begin
                            xfer(who, base + BK + 4*i, 0, 4'h0);  v = rd;
                            xfer(who, base + ST + 4*i, 0, 4'h0);
                            if (hung || v !== rd) cmp[who] = 1'b0;
                        end
                    end
                end
                xfer(who, GW + 32'h114, 32'h0, 4'hF);
                if (cyc >= LIMIT) begin lim = 1'b1; disable work; end
            end
        end
        // words changed where nothing should have been written: a copy that the
        // requester knows failed may leave its own target half written
        stray = 0;
        -> dump;  #1;
        for (who = 0; who < NC; who = who + 1)
            for (i = 0; i < 1024; i = i + 1)
                if (!((i >= LD/4 && i < LD/4 + WORDS) || (i >= BK/4 && i < BK/4 + WORDS)) &&
                    all_ram[who*1024 + i] !== x_ram[who*1024 + i]) stray = stray + 1;
        for (i = 0; i < 1024; i = i + 1)
            if (!(i >= 512 && (i % 16) < WORDS && i < 512 + NC*16) && u_dma.mem[i] !== x_ddr[i]) stray = stray + 1;
        $display("FS ready=%b bist=%h rts=%h dead=%h avail=%h told=%b right=%b cmp=%b stray=%0d ni=%h rt=%h cyc=%0d lim=%b hit=%b",
                 sys_ready, bist_status, rt_status, u_mesh.dead_links, avail, told, right, cmp, stray,
                 {gw_flags, gw_err, ni_err},
                 {|rt_in_err, |rt_out_dead, |rt_out_wd, |rt_drop_cnt}, cyc, lim, did_hit);
        $write("FL");
        for (k = 0; k < 4*NT; k = k + 1) $write(" %0d", fl[k]);
        $write("\n");
        $finish;
    end
endmodule
