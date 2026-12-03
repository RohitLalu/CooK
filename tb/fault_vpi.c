/* fault_vpi.c -- run-time stuck-at faults for tb_fault.v (Icarus VPI module).
 *   +list=<file>   write every one-bit net and register below tb_fault, one
 *                  full name per line, then carry on; the line number (from 0)
 *                  is the net's index
 *   +net=<index> +stuck=<0|1>      hold that net at the value for the whole run
 *   +net2=<index> +stuck2=<0|1>    a second fault (double-fault study)
 * Used only in simulation. Built by benchmarks/run_fault_study.py. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vpi_user.h>

static long want[2] = { -1, -1 }, seen = 0;
static int  val[2];
static FILE *list;

static const char *plus(const char *key)
{
    s_vpi_vlog_info info;
    int i;
    size_t n = strlen(key);
    vpi_get_vlog_info(&info);
    for (i = 0; i < info.argc; i++)
        if (!strncmp(info.argv[i], key, n)) return info.argv[i] + n;
    return NULL;
}

static void one(vpiHandle h)
{
    int k;
    if (vpi_get(vpiSize, h) != 1) return;
    if (list) fprintf(list, "%s\n", vpi_get_str(vpiFullName, h));
    for (k = 0; k < 2; k++)
        if (seen == want[k]) {
            s_vpi_value v;
            s_vpi_time t = { vpiSimTime, 0, 0, 0.0 };
            v.format = vpiScalarVal;
            v.value.scalar = val[k] ? vpi1 : vpi0;
            vpi_put_value(h, &v, &t, vpiForceFlag);
        }
    seen++;
}

static void walk(vpiHandle scope)
{
    static const int kinds[2] = { vpiNet, vpiReg };
    int k;
    vpiHandle it, h;
    for (k = 0; k < 2; k++)
        if ((it = vpi_iterate(kinds[k], scope)))
            while ((h = vpi_scan(it))) one(h);
    if ((it = vpi_iterate(vpiInternalScope, scope)))
        while ((h = vpi_scan(it)))
            if (vpi_get(vpiType, h) == vpiModule || vpi_get(vpiType, h) == vpiGenScope) walk(h);
}

/* at time 1, after every net has its first value: a force before that does not
 * propagate in Icarus */
static PLI_INT32 start(p_cb_data cb)
{
    const char *s;
    vpiHandle it, top;
    (void)cb;
    if ((s = plus("+list="))) list = fopen(s, "w");
    if ((s = plus("+net=")))    want[0] = atol(s);
    if ((s = plus("+net2=")))   want[1] = atol(s);
    if ((s = plus("+stuck=")))  val[0] = atoi(s);
    if ((s = plus("+stuck2="))) val[1] = atoi(s);
    if (!list && want[0] < 0) return 0;
    it = vpi_iterate(vpiModule, NULL);
    while (it && (top = vpi_scan(it))) walk(top);
    if (list) { fclose(list); list = NULL; }
    if (want[0] >= seen || want[1] >= seen) { vpi_printf("FAULT_VPI bad index\n"); vpi_control(vpiFinish, 1); }
    return 0;
}

static void reg(void)
{
    static s_vpi_time t = { vpiSimTime, 0, 1, 0.0 };
    s_cb_data cb;
    memset(&cb, 0, sizeof cb);
    cb.reason = cbAfterDelay;
    cb.time = &t;
    cb.cb_rtn = start;
    vpi_register_cb(&cb);
}

void (*vlog_startup_routines[])(void) = { reg, 0 };
