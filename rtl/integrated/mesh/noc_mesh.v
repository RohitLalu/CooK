// noc_mesh.v
// The network fabric for an NOC_MESH_X x NOC_MESH_Y mesh, generated from the
// mesh-size knobs in noc_defs.vh: one router per node, two link_buffers per
// internal edge (one each way), one end_buff per mesh-edge port.
//
// Nothing here is hand-wired per direction. Every connection is computed from
// (x, y, direction) by the same few lines, which is the point: the earlier
// hand-copied four_router_top accumulated a long list of swapped and
// duplicated wires.
//
// Flattened buses, tile id = y*MESH_X + x:
//   loc_*         one router L port per tile, tile t at bit t / slice t
//   router buses  router t, port p at index t*5 + p
//   link faults   bit t*4 + d = the link LEAVING tile t in direction d
//                 (d: 0=N 1=S 2=E 3=W), see link_buffer FAULT
//   bist_status   router t at [10t +: 10] = {in[4:0], out[4:0]} (bist_node.v)
//
// BIST: one bist_node per router, between the router and its links. All of
// them run the ping-pong once after reset (they leave reset together), share
// the dead links they found (gossip over verified links only) and raise
// bist_done together. From then on a router never sends on an output whose
// own ping-pong failed or whose link is in the dead-link mask: port_disable
// to the router is the external port_disable OR the node's port_dead. So a
// broken link is dropped in both directions, at both ends, and the router
// routes around it with the mask (noc_router.v, 2x2 only).

`timescale 1ns/1ps
`include "noc_defs.vh"

module noc_mesh #(
    parameter [4*`NOC_NUM_TILES-1:0] LINK_FAULT_MASK = {4*`NOC_NUM_TILES{1'b0}},
    parameter integer LINK_FAULT_MODE = 1,
    parameter integer LINK_FAULT_BIT  = 0,      // link_buffer FBIT (modes 3 to 5)
    parameter [0:0]   LINK_FAULT_VAL  = 1'b0,   // link_buffer FVAL
    // one stuck wire on one router output, for the fault-coverage campaign:
    // router RT_FAULT_TILE, output RT_FAULT_PORT, flit bit RT_FAULT_BIT
    // (-1 = the output's valid wire) stuck at RT_FAULT_VAL. -1 = none.
    parameter integer RT_FAULT_TILE   = -1,
    parameter integer RT_FAULT_PORT   = 0,
    parameter integer RT_FAULT_BIT    = 0,
    parameter [0:0]   RT_FAULT_VAL    = 1'b0,
    parameter integer LB_DEPTH        = `NOC_LB_DEPTH,
    parameter integer WD_PRESCALE_W   = 2,
    parameter integer WD_LOCK_LIMIT   = 8,
    parameter integer WD_STARVE_LIMIT = 64,
    parameter integer BIST_PHASE      = 32
) (
    input  wire clk,
    input  wire rst_n,

    // tile -> router L input
    input  wire [`NOC_NUM_TILES-1:0]             loc_in_valid,
    output wire [`NOC_NUM_TILES-1:0]             loc_in_ready,
    input  wire [`NOC_NUM_TILES*`NOC_FLIT_W-1:0] loc_in_flit,
    // router L output -> tile
    output wire [`NOC_NUM_TILES-1:0]             loc_out_valid,
    input  wire [`NOC_NUM_TILES-1:0]             loc_out_ready,
    input  wire [`NOC_NUM_TILES-1:0]             loc_out_room,
    output wire [`NOC_NUM_TILES*`NOC_FLIT_W-1:0] loc_out_flit,

    // BIST / debug, router t at slice t
    input  wire [`NOC_NUM_TILES*5-1:0]           port_disable,
    input  wire                                  err_clear,
    output wire [`NOC_NUM_TILES*5*`NOC_E_W-1:0]  rt_in_err,
    output wire [`NOC_NUM_TILES*5-1:0]           rt_out_dead,
    output wire [`NOC_NUM_TILES*5-1:0]           rt_out_wd,
    output wire [`NOC_NUM_TILES*8-1:0]           rt_drop_cnt,

    // run-time fault injection (board switches): links selected by the mask
    // go silent, or flip a bit when fault_rt_flip is 1. Tie the mask to 0.
    input  wire [4*`NOC_NUM_TILES-1:0]           fault_rt_mask,
    input  wire                                  fault_rt_flip,
    // run-time fault inside a router: bit t flips one data bit of everything
    // router t sends to its local port (a broken crossbar output). Tie to 0.
    input  wire [`NOC_NUM_TILES-1:0]             fault_router,

    // links declared dead after start-up (gateway CSR 0x170, gw_ni.v), the
    // same mask in every router, on top of the BIST's. Tie to 0 without it.
    input  wire [`NOC_LINKS_W-1:0]               sw_dead,

    // link BIST results
    output wire [`NOC_NUM_TILES*10-1:0]          bist_status,
    // router self-test results: router t at [10t +: 10] = {in_bad, out_bad}, 1 = failed
    output wire [`NOC_NUM_TILES*10-1:0]          rt_status,
    output wire                                  bist_done
);

`include "noc_funcs.vh"

    localparam integer NT = `NOC_NUM_TILES;
    localparam integer MX = `NOC_MESH_X;
    localparam integer MY = `NOC_MESH_Y;
    localparam integer FW = `NOC_FLIT_W;
    localparam integer PN = `NOC_P_N, PS = `NOC_P_S, PE = `NOC_P_E,
                       PW = `NOC_P_W, PL = `NOC_P_L;

    // router-facing side of each bist_node, router t port p at index t*5+p
    wire [NT*5-1:0]    rr_in_valid,  rr_in_ready;
    wire [NT*5*FW-1:0] rr_in_flit;
    wire [NT*5-1:0]    rr_out_valid, rr_out_ready, rr_out_room;
    wire [NT*5*FW-1:0] rr_out_flit;
    wire [NT-1:0]      node_done;
    wire [NT-1:0]      rt_ready;      // router route tables built for the current mask
    wire [NT*`NOC_LINKS_W-1:0] dead_links;
    // done once BIST has ended and every router has its route table; stays done
    // when a table is later rebuilt (a link marked dead at run time)
    reg bist_done_r;
    always @(posedge clk or negedge rst_n)
        if (!rst_n)                        bist_done_r <= 1'b0;
        else if (&node_done && &rt_ready)  bist_done_r <= 1'b1;
    assign bist_done = bist_done_r;

    // link-facing side of each bist_node (what the links and NIs see)
    wire [NT*5-1:0]    r_in_valid,  r_in_ready;
    wire [NT*5*FW-1:0] r_in_flit;
    wire [NT*5-1:0]    r_out_valid, r_out_ready, r_out_room;
    wire [NT*5*FW-1:0] r_out_flit;

    genvar gx, gy, gd;
    generate
        for (gy = 0; gy < MY; gy = gy + 1) begin : g_row
            for (gx = 0; gx < MX; gx = gx + 1) begin : g_col
                localparam integer ID = gy*MX + gx;
                // {L, W, E, S, N}
                localparam [4:0] PORTS = {1'b1, (gx > 0), (gx < MX-1), (gy < MY-1), (gy > 0)};

                // never send on an unverified outlink or onto a dead link
                wire [4:0] port_dead;
                wire [4:0] bist_dis = node_done[ID] ? port_dead : 5'b0;
                // outputs onto a link declared dead after start-up
                wire [4:0] sw_dis;
                assign sw_dis[PL] = 1'b0;

                // fault injection sits between the router and its BIST node, so the
                // self-test sees what a broken router would send
                wire [5*FW-1:0] ro_flit, ro_flip;
                wire [4:0]      ro_valid;
                assign ro_flip = ro_flit ^ (fault_router[ID] ? ({{(5*FW-1){1'b0}}, 1'b1} << (PL*FW)) : {5*FW{1'b0}});
                localparam STUCK_D = (RT_FAULT_TILE == ID) && (RT_FAULT_BIT >= 0);
                localparam STUCK_V = (RT_FAULT_TILE == ID) && (RT_FAULT_BIT < 0);
                localparam [5*FW-1:0] SMASK = STUCK_D ? ({{(5*FW-1){1'b0}}, 1'b1} << (RT_FAULT_PORT*FW + RT_FAULT_BIT)) : {5*FW{1'b0}};
                localparam [4:0]      VMASK = STUCK_V ? (5'b1 << RT_FAULT_PORT) : 5'b0;
                assign rr_out_flit[ID*5*FW +: 5*FW] = (ro_flip & ~SMASK) | (RT_FAULT_VAL ? SMASK : {5*FW{1'b0}});
                assign rr_out_valid[ID*5 +: 5]      = (ro_valid & ~VMASK) | (RT_FAULT_VAL ? VMASK : 5'b0);

                noc_router #(
                    .MY_X(gx), .MY_Y(gy), .PORT_EXISTS(PORTS),
                    .WD_PRESCALE_W(WD_PRESCALE_W),
                    .WD_LOCK_LIMIT(WD_LOCK_LIMIT),
                    .WD_STARVE_LIMIT(WD_STARVE_LIMIT)
                ) u_router (
                    .clk(clk), .rst_n(rst_n),
                    .in_valid (rr_in_valid [ID*5 +: 5]),
                    .in_ready (rr_in_ready [ID*5 +: 5]),
                    .in_flit  (rr_in_flit  [ID*5*FW +: 5*FW]),
                    .out_valid(ro_valid),
                    .out_ready(rr_out_ready[ID*5 +: 5]),
                    .out_room (rr_out_room [ID*5 +: 5]),
                    .out_flit (ro_flit),
                    // the external override applies only after BIST: the router
                    // self-test must see the router as it is, not a debug setting
                    .port_disable((node_done[ID] ? port_disable[ID*5 +: 5] : 5'b0) | bist_dis | sw_dis),
                    .dead_links(dead_links[ID*`NOC_LINKS_W +: `NOC_LINKS_W] | sw_dead),
                    .route_ready(rt_ready[ID]),
                    .err_clear(err_clear),
                    .in_err   (rt_in_err  [ID*5*`NOC_E_W +: 5*`NOC_E_W]),
                    .out_dead (rt_out_dead[ID*5 +: 5]),
                    .out_wd   (rt_out_wd  [ID*5 +: 5]),
                    .drop_cnt (rt_drop_cnt[ID*8 +: 8]),
                    .cap_valid(), .cap_port(), .cap_flit()
                );

                bist_node #(
                    .PORT_EXISTS(PORTS), .MY_ID(ID), .PHASE_CYCLES(BIST_PHASE), .NVEC(LB_DEPTH)
                ) u_bist (
                    .clk(clk), .rst_n(rst_n),
                    .r_out_valid(rr_out_valid[ID*5 +: 5]), .r_out_ready(rr_out_ready[ID*5 +: 5]),
                    .r_out_room (rr_out_room [ID*5 +: 5]), .r_out_flit (rr_out_flit [ID*5*FW +: 5*FW]),
                    .r_in_valid (rr_in_valid [ID*5 +: 5]), .r_in_ready (rr_in_ready [ID*5 +: 5]),
                    .r_in_flit  (rr_in_flit  [ID*5*FW +: 5*FW]),
                    .l_out_valid(r_out_valid[ID*5 +: 5]), .l_out_ready(r_out_ready[ID*5 +: 5]),
                    .l_out_room (r_out_room [ID*5 +: 5]), .l_out_flit (r_out_flit [ID*5*FW +: 5*FW]),
                    .l_in_valid (r_in_valid [ID*5 +: 5]), .l_in_ready (r_in_ready [ID*5 +: 5]),
                    .l_in_flit  (r_in_flit  [ID*5*FW +: 5*FW]),
                    .status(bist_status[ID*10 +: 10]),
                    .rt_status(rt_status[ID*10 +: 10]),
                    .dead_links(dead_links[ID*`NOC_LINKS_W +: `NOC_LINKS_W]),
                    .port_dead(port_dead),
                    .done(node_done[ID])
                );

                // local port straight to the tile
                assign r_in_valid[ID*5+PL]            = loc_in_valid[ID];
                assign loc_in_ready[ID]               = r_in_ready[ID*5+PL];
                assign r_in_flit[(ID*5+PL)*FW +: FW]  = loc_in_flit[ID*FW +: FW];
                assign loc_out_valid[ID]              = r_out_valid[ID*5+PL];
                assign r_out_ready[ID*5+PL]           = loc_out_ready[ID];
                assign r_out_room[ID*5+PL]            = loc_out_room[ID];
                assign loc_out_flit[ID*FW +: FW]      = r_out_flit[(ID*5+PL)*FW +: FW];

                for (gd = 0; gd < 4; gd = gd + 1) begin : g_dir
                    localparam integer NX  = gx + ((gd == PE) ? 1 : 0) - ((gd == PW) ? 1 : 0);
                    localparam integer NY  = gy + ((gd == PS) ? 1 : 0) - ((gd == PN) ? 1 : 0);
                    localparam integer HAS = (NX >= 0) && (NX < MX) && (NY >= 0) && (NY < MY);
                    localparam integer NID = NY*MX + NX;
                    localparam integer OPP = (gd == PN) ? PS : (gd == PS) ? PN :
                                             (gd == PE) ? PW : PE;
                    localparam integer FLT = LINK_FAULT_MASK[ID*4+gd] ? LINK_FAULT_MODE : 0;

                    assign sw_dis[gd] = HAS ? sw_dead[noc_link_bit(ID, gd)] : 1'b0;

                    if (HAS) begin : g_link
                        // our output gd -> neighbour's input OPP
                        link_buffer #(.DEPTH(LB_DEPTH), .FAULT(FLT), .FBIT(LINK_FAULT_BIT),
                                      .FVAL(LINK_FAULT_VAL)) u_lb (
                            .clk(clk), .rst_n(rst_n),
                            .rt_silent(fault_rt_mask[ID*4+gd] && !fault_rt_flip),
                            .rt_flip  (fault_rt_mask[ID*4+gd] &&  fault_rt_flip),
                            .in_valid (r_out_valid[ID*5+gd]),
                            .in_ready (r_out_ready[ID*5+gd]),
                            .in_room  (r_out_room [ID*5+gd]),
                            .in_flit  (r_out_flit [(ID*5+gd)*FW +: FW]),
                            .out_valid(r_in_valid [NID*5+OPP]),
                            .out_ready(r_in_ready [NID*5+OPP]),
                            .out_flit (r_in_flit  [(NID*5+OPP)*FW +: FW])
                        );
                    end else begin : g_edge
                        end_buff #(.MODE(0)) u_eb (
                            .out_valid(r_in_valid [ID*5+gd]),
                            .out_flit (r_in_flit  [(ID*5+gd)*FW +: FW]),
                            .out_ready(r_out_ready[ID*5+gd]),
                            .out_room (r_out_room [ID*5+gd])
                        );
                    end
                end
            end
        end
    endgenerate

endmodule
