Part 1: Fault runs
How it works
Yosys turns each block into logic gates. Each run holds one gate output at 0 or 1.
Each run then does the self-test, and every core makes three DMA copies.
All 13 gate builds match the original design (same results, same 3,098 cycles).
I added three test files: tb_fault.v, fault_vpi.c and run_fault_study.py. Nothing in rtl/ changed.
First look (2×2, 441 of 5,000 runs)
Result	Count
Self-test said "healthy" despite the fault	270
→ wrong data, but the core was told "done"	33
→ and no error flag anywhere	19
Most silent cases are in the tile interface: data sits there unprotected before its check bits are added or after they are checked.
Reading the data back in software caught 84 of the 87 bad copies (one fault can spoil several). A hardware check must therefore win on speed or cost.
These counts treat all blocks equally. The final table will weight them by size.
Bigger meshes
Mesh	Healthy run	Planned faults per block
2×2	9 of 9 copies right	1,000
3×3	24 of 24 right	300
4×4	45 of 45 right	100 (slow)
Detour test: 2×2 only, because larger meshes ignore broken links. Changing that means an RTL change.
DDR zones: I turned them off above 2×2, as they only cover three cores.
Not extended yet: the older benchmarks and crypto results.
Vivado: with 64 KB per tile, 3×3 needs about 128 of 135 block RAMs, and 4×4 needs about 240. So 4×4 needs 32 KB tiles or smaller. I don't know yet if the logic fits.
The full set may take most of a day. Keep the laptop plugged in with the lid open.

Decisions to make after the runs
If we see	Then consider
Many silent bad copies	Add an end-of-copy count and checksum
Read-back catches nearly all	Keep it in software, and publish the cost comparison
Losses mostly in the tile interface	Carry check bits through it
Detour faults matter	Add a detour self-test
Part 2: Paper pointers
Working title: Healthy but Wrong: DMA Copy Errors After Network-on-Chip Self-Test

1. Introduction (write now)
Chips with many cores use a network, and parts of it can break.
Self-tests find most broken parts, then traffic goes around them.
Problem: no test is perfect, and a "done" signal doesn't prove the data is right.
Real case: Meta 2026, silent corruption from unconfirmed writes (a software bug).
Objectives:
O1: Measure how often a copy goes wrong after the self-test passes.
O2: Find which block causes it, including the self-test itself.
O3: Check whether the detour is tested before it is needed.
O4: Compare the cheapest checks.
O5: Repeat on 2×2, 3×3 and 4×4, and check on an FPGA.
End with a contributions list. Don't write "first".
2. Background and literature review (write now)
Group	Papers	What they leave open
Self-test	Strano 2011, Zhang 2014, software tests 2017 and 2023, component test 2024, base thesis 2018	Missed faults not followed to the data
Checking while running	NoCAlert 2012, non-blocking test 2017, Coelho 2018	Mostly routers; no faults put in the checkers
Detours and recovery	Vicis, uDIREC, recovery 2014, multi-layer 2017, routing 2020, FL-RuNS 2019	Often assume faults are already known
Health tracking	Kerkhoff 2010, SoCDep2 2016	The manager or map itself isn't broken in tests
Silent bad data	AXI monitor 2026, neutron 2026, RDMA 2026, Meta 2026	Not DMA after a network self-test
Finish with one gap paragraph and a table comparing us with Zhang 2014.

3. Methodology (write now)
System: 2×2 mesh, three PicoRV32 cores, one DMA gateway to DDR.
Self-test: links, then routers, then sharing the dead-link list (545 cycles).
Gateway check: reads each tile's status before allowing DMA.
Faults: one stuck gate output per run.
59,572 gate outputs give 119,144 possible faults on 2×2.
The sample is random with a fixed seed. Give 95% ranges.
Workload: load, store, read back and compare.
Outcomes: harmless, caught by the test, core knew, flagged elsewhere, silent, never starts.
FPGA: Nexys4 DDR, 50 MHz.
Figures: system diagram, test flow, outcome tree.

4. Results (leave gaps for most)
Table or figure	Status
Self-test time: 545 cycles	Ready
Wire faults found: 1,695 of 1,816 (93.3%)	Ready; not gate-level
FPGA: 16 of 16 single link faults survived	Ready; confirm from the report
FPGA size: 19,323–19,395 LUTs	Ready; confirm from the report
Outcomes per block, 2×2	Running
Detour faults	Queued
3×3 and 4×4	Queued
Cost of each check	After our decision
5. Conclusion (write last)
Answer each objective in one sentence with one number. Then state the main lesson.

6. Limitations and future work (draft now)
One permanent fault at a time, and no timing faults.
Gates come from Yosys, not from a real chip layout.
The DDR and DMA engine are simulation models, and the cores are test drivers.
The gateway is fixed, which is a single weak point.
Detours work only on 2×2.
Future: random flips, general detours, backup gateway, real-chip gate library.