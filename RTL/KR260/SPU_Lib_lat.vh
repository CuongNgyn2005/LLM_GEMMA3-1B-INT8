// ============================================================================
// SPU_Lib_lat.vh - fixed latencies of the SPU_Lib.v primitives and
// the SPU_Expf schedule (TASK exp1, step 5.C).
// Include inside a module body:   `include "SPU_Lib_lat.vh"
// Latency = clock edges from the edge that samples in_valid/start to the edge
// that sets out_valid/done.  tb_SPU_Lib checks every vector against
// these values; no other file may hard-code a primitive latency.
// Pipelined primitives accept one operation per enabled cycle.  Iterative
// primitives accept a new start one cycle after done (1 op per LAT+1 cycles).
// ============================================================================
localparam integer SPU_FP_ROUND_LAT        = 4;   // SPU_FP_RoundPipe RP1-RP4

localparam integer SPU_FP32_MUL_LAT        = 7  + SPU_FP_ROUND_LAT;   // 11
localparam integer SPU_FP_ADD_LAT          = 7  + SPU_FP_ROUND_LAT;   // 11, f32 and f64 core
localparam integer SPU_FP32_ADD_LAT        = SPU_FP_ADD_LAT;          // 11
localparam integer SPU_FP32_FMA_LAT        = 12 + SPU_FP_ROUND_LAT;   // 16
localparam integer SPU_FP64_ACC_LAT        = 2  + SPU_FP_ADD_LAT;     // 13
localparam integer SPU_FP32_TOF16_LAT      = 1  + SPU_FP_ROUND_LAT;   // 5
localparam integer SPU_F16_TOF32_LAT       = 1;

// Iterative: pre-stages + one quotient/root bit per cycle + 1 normalize stage
// + rounding pipeline.
localparam integer SPU_FP32_DIV_LAT        = 3 + 26 + 1 + SPU_FP_ROUND_LAT;   // 34
localparam integer SPU_FP32_SQRT_LAT       = 2 + 26 + 1 + SPU_FP_ROUND_LAT;   // 33
localparam integer SPU_FP64_DIVCORE_LAT    = 3 + 55 + 1 + SPU_FP_ROUND_LAT;   // 63
localparam integer SPU_FP64_DIVTOF32_LAT   = SPU_FP64_DIVCORE_LAT + 1 + SPU_FP_ROUND_LAT; // 68
localparam integer SPU_FP64_RECIPTOF32_LAT = SPU_FP64_DIVTOF32_LAT;                    // 68

// SPU_Expf schedule: cycle at which each value is ready, x enters at 0.
localparam integer SPU_EXPF_T_Z   = SPU_FP32_FMA_LAT;                  // z  = fma(x,C1,R)      16
localparam integer SPU_EXPF_T_N   = SPU_EXPF_T_Z + SPU_FP32_ADD_LAT;   // n  = z - R            27
localparam integer SPU_EXPF_T_T   = SPU_EXPF_T_N + SPU_FP32_FMA_LAT;   // t  = fma(-n,C2,x)     43
localparam integer SPU_EXPF_T_B   = SPU_EXPF_T_T + SPU_FP32_FMA_LAT;   // b  = fma(-n,C3,t)     59
localparam integer SPU_EXPF_T_UM  = SPU_EXPF_T_B + SPU_FP32_MUL_LAT;   // u = b*b, m1 = C4*b    70
localparam integer SPU_EXPF_T_P12 = SPU_EXPF_T_B + SPU_FP32_FMA_LAT;   // p1, p2                75
localparam integer SPU_EXPF_T_P3I = (SPU_EXPF_T_P12 > SPU_EXPF_T_UM) ? SPU_EXPF_T_P12 : SPU_EXPF_T_UM;
localparam integer SPU_EXPF_T_P3  = SPU_EXPF_T_P3I + SPU_FP32_FMA_LAT; // p3 = fma(p2,u,p1)     91
localparam integer SPU_EXPF_T_J   = SPU_EXPF_T_P3 + SPU_FP32_FMA_LAT;  // j  = fma(p3,u,m1)    107
localparam integer SPU_EXPF_T_R1  = SPU_EXPF_T_J + SPU_FP32_FMA_LAT;   // r1 = fma(q,j,q)      123
localparam integer SPU_EXPF_T_RC  = SPU_EXPF_T_R1 + SPU_FP32_MUL_LAT;  // rc = r1*s1           134
localparam integer SPU_EXPF_LAT = SPU_EXPF_T_RC + 1;              // y (select)           135
