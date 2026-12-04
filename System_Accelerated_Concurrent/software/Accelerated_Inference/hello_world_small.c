#include <stdint.h>
#include <stdio.h>

#include "system.h"
#include "io.h"
#include "altera_avalon_timer_regs.h"

/*
 * Accelerated DNN inference on Nios II with the concurrent (16-lane)
 * accelerator, plus a cycle-accurate benchmark.
 *
 * Network:
 * input: 784
 * layer 1: 16 neurons + ReLU
 * layer 2: 16 neurons + ReLU
 * layer 3: 10 logits, no ReLU
 *
 * Data format:
 * signed Q8.8 fixed-point
 *
 * Memory map (from Platform Designer, see update_system.tcl):
 *   INPUT_LAYER_BASE   784 x Q8.8 input image (16-bit RAM, from test_image.mif)
 *   W1/W2/W3_BASE      lane-packed 256-bit weight ROMs (weights_biases/lanes)
 *   B1/B2/B3_BASE      16 x Q8.8 biases (16-bit RAM)
 *   ACT_BASE           activation buffer: h1 at +0x00, h2 at +0x40, logits at +0x80
 *   TIMER_0_BASE       32-bit interval timer used as a free-running cycle counter
 *
 * Requires a BSP generated from System_Accelerated_Concurrent/basics.sopcinfo
 * (it defines ACT_BASE and TIMER_0_BASE).
 */

#define INPUT_SIZE 784
#define H1_SIZE 16
#define H2_SIZE 16
#define OUTPUT_SIZE 10

/*
 * Accelerator register map (word offsets):
 *
 * reg 0: start (bit 0)          reads back {busy, done} in bits [1:0]
 * reg 1: input_base
 * reg 2: weights_base           32-byte aligned lane-packed weight words
 * reg 3: bias_base
 * reg 4: input_size
 * reg 5: output_size
 * reg 6: relu_enable
 * reg 7: output_base            activations are written here (biases stay intact)
 * reg 8: busy_cycles            read-only: clock cycles from start to done, last job
 * reg 9: read_wait_cycles       read-only: of those, streaming cycles waiting for data
 * reg 10: lanes                 read-only: neurons computed per cycle
 *
 * Registers 1-7 are latched when start is sampled.
 */
#define ACC_REG_START 0
#define ACC_REG_INPUT_BASE 1
#define ACC_REG_WEIGHTS_BASE 2
#define ACC_REG_BIAS_BASE 3
#define ACC_REG_INPUT_SIZE 4
#define ACC_REG_OUTPUT_SIZE 5
#define ACC_REG_RELU_ENABLE 6
#define ACC_REG_OUTPUT_BASE 7
#define ACC_REG_BUSY_CYCLES 8
#define ACC_REG_READ_WAIT_CYCLES 9
#define ACC_REG_LANES 10

#define ACC_STATUS_DONE 0x1
#define ACC_STATUS_BUSY 0x2

#define ACC_BASE ACC_0_BASE

/*
 * Activation buffer layout inside the ACT memory.
 */
#define H1_BASE (ACT_BASE + 0x00)
#define H2_BASE (ACT_BASE + 0x40)
#define LOGITS_BASE (ACT_BASE + 0x80)

/*
 * Benchmark length. Every iteration is a complete 3-layer inference.
 */
#define BENCH_ITERATIONS 100

/*
 * DE1-SoC HEX displays are active-low.
 */
static const uint8_t seven_seg_hex[16] = {
    0x40, // 0
    0x79, // 1
    0x24, // 2
    0x30, // 3
    0x19, // 4
    0x12, // 5
    0x02, // 6
    0x78, // 7
    0x00, // 8
    0x10, // 9
    0x08, // A
    0x03, // b
    0x46, // C
    0x21, // d
    0x06, // E
    0x0E  // F
};

static inline void write_prediction_to_outputs(int prediction)
{
    IOWR(SEV_SEG_BASE, 0, seven_seg_hex[prediction & 0xF]);
}

static inline int16_t read_q8_8(uint32_t base, int index)
{
    /*
     * Each Q8.8 value is 16 bits = 2 bytes.
     */
    return (int16_t)IORD_16DIRECT(base, index * 2);
}

static int argmax_q8_8_from_memory(uint32_t base, int size)
{
    int best_index = 0;
    int16_t best_value = read_q8_8(base, 0);

    for (int i = 1; i < size; i++)
    {
        int16_t value = read_q8_8(base, i);

        if (value > best_value)
        {
            best_value = value;
            best_index = i;
        }
    }

    return best_index;
}

static void print_q8_8_vector(const char *name, uint32_t base, int size)
{
    printf("%s:\n", name);

    for (int i = 0; i < size; i++)
    {
        int16_t raw = read_q8_8(base, i);

        /*
         * Print raw Q8.8 integer.
         * Real value = raw / 256.0
         */
        printf("%d: %d\n", i, raw);
    }
}

/*
 * ---- free-running cycle counter on timer_0 ----
 *
 * The interval timer counts down from its period and wraps; with the period
 * set to 0xFFFFFFFF and continuous mode it is a 32-bit cycle counter at
 * ALT_CPU_FREQ. Writing the snapshot register latches the current count.
 * The HAL timestamp driver is deliberately not used so the BSP needs no
 * timestamp-timer setting.
 */
static void cycle_counter_init(void)
{
    IOWR_ALTERA_AVALON_TIMER_CONTROL(TIMER_0_BASE, ALTERA_AVALON_TIMER_CONTROL_STOP_MSK);
    IOWR_ALTERA_AVALON_TIMER_PERIODL(TIMER_0_BASE, 0xFFFF);
    IOWR_ALTERA_AVALON_TIMER_PERIODH(TIMER_0_BASE, 0xFFFF);
    IOWR_ALTERA_AVALON_TIMER_CONTROL(TIMER_0_BASE,
                                     ALTERA_AVALON_TIMER_CONTROL_CONT_MSK |
                                     ALTERA_AVALON_TIMER_CONTROL_START_MSK);
}

static inline uint32_t cycle_counter_now(void)
{
    IOWR_ALTERA_AVALON_TIMER_SNAPL(TIMER_0_BASE, 0);
    return ((uint32_t)(IORD_ALTERA_AVALON_TIMER_SNAPH(TIMER_0_BASE) & 0xFFFF) << 16) |
           (uint32_t)(IORD_ALTERA_AVALON_TIMER_SNAPL(TIMER_0_BASE) & 0xFFFF);
}

/*
 * The counter counts down, so elapsed cycles = start - end (mod 2^32).
 */
static inline uint32_t cycles_between(uint32_t start, uint32_t end)
{
    return start - end;
}

/*
 * ---- accelerator driver ----
 */
static void accelerator_wait_done(void)
{
    while ((IORD(ACC_BASE, ACC_REG_START) & ACC_STATUS_DONE) == 0)
    {
        /*
         * Busy wait.
         */
    }
}

/*
 * Per-layer figures from the accelerator's own counters, for the last job.
 */
typedef struct
{
    uint32_t busy_cycles;
    uint32_t read_wait_cycles;
} acc_layer_stats_t;

static void accelerator_run_layer(
    uint32_t input_base,
    uint32_t weights_base,
    uint32_t bias_base,
    uint32_t output_base,
    uint32_t input_size,
    uint32_t output_size,
    uint32_t relu_enable,
    acc_layer_stats_t *stats)
{
    /*
     * Make sure start is low before configuring the layer.
     */
    IOWR(ACC_BASE, ACC_REG_START, 0);

    /*
     * Configure accelerator registers. They are latched when start is
     * sampled, so the order does not matter.
     */
    IOWR(ACC_BASE, ACC_REG_INPUT_BASE, input_base);
    IOWR(ACC_BASE, ACC_REG_WEIGHTS_BASE, weights_base);
    IOWR(ACC_BASE, ACC_REG_BIAS_BASE, bias_base);
    IOWR(ACC_BASE, ACC_REG_OUTPUT_BASE, output_base);
    IOWR(ACC_BASE, ACC_REG_INPUT_SIZE, input_size);
    IOWR(ACC_BASE, ACC_REG_OUTPUT_SIZE, output_size);
    IOWR(ACC_BASE, ACC_REG_RELU_ENABLE, relu_enable);

    /*
     * Start the FSM, wait for done, then drop start so it returns to idle.
     */
    IOWR(ACC_BASE, ACC_REG_START, 1);
    accelerator_wait_done();
    IOWR(ACC_BASE, ACC_REG_START, 0);

    if (stats != NULL)
    {
        stats->busy_cycles = IORD(ACC_BASE, ACC_REG_BUSY_CYCLES);
        stats->read_wait_cycles = IORD(ACC_BASE, ACC_REG_READ_WAIT_CYCLES);
    }
}

/*
 * One complete inference: input image -> h1 -> h2 -> logits, all in the
 * activation buffer. The biases are never modified, so this can be called
 * any number of times.
 */
static void run_inference(acc_layer_stats_t stats[3])
{
    accelerator_run_layer(INPUT_LAYER_BASE, W1_BASE, B1_BASE, H1_BASE,
                          INPUT_SIZE, H1_SIZE, 1, stats ? &stats[0] : NULL);

    accelerator_run_layer(H1_BASE, W2_BASE, B2_BASE, H2_BASE,
                          H1_SIZE, H2_SIZE, 1, stats ? &stats[1] : NULL);

    accelerator_run_layer(H2_BASE, W3_BASE, B3_BASE, LOGITS_BASE,
                          H2_SIZE, OUTPUT_SIZE, 0, stats ? &stats[2] : NULL);
}

int main(void)
{
    int prediction;
    uint32_t lanes;
    acc_layer_stats_t stats[3];
    int16_t first_logits[OUTPUT_SIZE];
    uint32_t total_min = 0xFFFFFFFF;
    uint32_t total_max = 0;
    uint64_t total_sum = 0;
    uint64_t busy_sum[3] = {0, 0, 0};
    uint64_t wait_sum[3] = {0, 0, 0};
    int idempotent = 1;

    printf("Concurrent accelerator: Nios II DNN inference using Q8.8\n");

    lanes = IORD(ACC_BASE, ACC_REG_LANES);
    printf("accelerator reports %lu lanes, CPU clock %d Hz\n", (unsigned long)lanes, ALT_CPU_FREQ);

    /*
     * Register readback sanity check: a written value must come back.
     */
    IOWR(ACC_BASE, ACC_REG_INPUT_BASE, 0x12345678);
    if (IORD(ACC_BASE, ACC_REG_INPUT_BASE) != 0x12345678)
    {
        printf("ERROR: register readback failed (got 0x%08lx)\n",
               (unsigned long)IORD(ACC_BASE, ACC_REG_INPUT_BASE));
    }

    cycle_counter_init();

    /*
     * First inference: the answer.
     */
    printf("Running inference...\n");
    run_inference(stats);

    print_q8_8_vector("Logits", LOGITS_BASE, OUTPUT_SIZE);
    prediction = argmax_q8_8_from_memory(LOGITS_BASE, OUTPUT_SIZE);
    printf("Predicted label: %d\n", prediction);
    write_prediction_to_outputs(prediction);

    for (int i = 0; i < OUTPUT_SIZE; i++)
    {
        first_logits[i] = read_q8_8(LOGITS_BASE, i);
    }

    /*
     * Benchmark: BENCH_ITERATIONS complete inferences, timed with the cycle
     * counter around the whole 3-layer sequence (register writes, polling
     * and all), plus the accelerator's own per-layer counters. Nothing is
     * printed inside the timed region.
     */
    printf("Benchmarking %d inferences...\n", BENCH_ITERATIONS);

    for (int it = 0; it < BENCH_ITERATIONS; it++)
    {
        uint32_t t0 = cycle_counter_now();
        run_inference(stats);
        uint32_t t1 = cycle_counter_now();
        uint32_t total = cycles_between(t0, t1);

        total_sum += total;
        if (total < total_min) total_min = total;
        if (total > total_max) total_max = total;

        for (int l = 0; l < 3; l++)
        {
            busy_sum[l] += stats[l].busy_cycles;
            wait_sum[l] += stats[l].read_wait_cycles;
        }
    }

    /*
     * The last inference must have produced exactly the same logits as the
     * first one: the layer engine is stateless and the biases are intact.
     */
    for (int i = 0; i < OUTPUT_SIZE; i++)
    {
        if (read_q8_8(LOGITS_BASE, i) != first_logits[i])
        {
            idempotent = 0;
        }
    }

    {
        uint32_t total_avg = (uint32_t)(total_sum / BENCH_ITERATIONS);
        uint64_t busy_total = busy_sum[0] + busy_sum[1] + busy_sum[2];
        uint32_t busy_avg = (uint32_t)(busy_total / BENCH_ITERATIONS);
        static const char *const layer_names[3] = {"layer 1 (784x16)", "layer 2 (16x16)", "layer 3 (16x10)"};

        printf("\n---- benchmark, %d inferences ----\n", BENCH_ITERATIONS);
        printf("accelerator only (busy_cycles, per layer, average):\n");
        for (int l = 0; l < 3; l++)
        {
            uint32_t busy = (uint32_t)(busy_sum[l] / BENCH_ITERATIONS);
            uint32_t wait = (uint32_t)(wait_sum[l] / BENCH_ITERATIONS);
            printf("  %-18s %8lu cycles, read-wait %3lu%%\n", layer_names[l],
                   (unsigned long)busy, (unsigned long)(busy ? (100 * wait) / busy : 0));
        }
        printf("  %-18s %8lu cycles = %lu us\n", "sum", (unsigned long)busy_avg,
               (unsigned long)(busy_avg / (ALT_CPU_FREQ / 1000000)));
        printf("end to end (timer, incl. CPU register writes and polling):\n");
        printf("  min %lu  avg %lu  max %lu cycles = %lu us average\n",
               (unsigned long)total_min, (unsigned long)total_avg, (unsigned long)total_max,
               (unsigned long)(total_avg / (ALT_CPU_FREQ / 1000000)));
        printf("  CPU overhead per inference: %lu cycles (%lu%%)\n",
               (unsigned long)(total_avg - busy_avg),
               (unsigned long)(total_avg ? (100 * (total_avg - busy_avg)) / total_avg : 0));
        printf("repeatability: logits after %d runs %s the first run\n", BENCH_ITERATIONS,
               idempotent ? "MATCH" : "DIFFER FROM");
        printf("----------------------------------\n");
    }

    while (1)
    {
        /*
         * Keep displaying prediction.
         */
        write_prediction_to_outputs(prediction);

        /*
         * Keep switch-to-LED sanity test alive.
         */
        int sw = IORD(SWITCHES_BASE, 0);
        IOWR(LEDS_BASE, 0, sw);
    }

    return 0;
}
