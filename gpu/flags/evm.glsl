// Per-thread EVM state and the opcodes that touch it (memory, storage,
// calldata, logs, gas). Used by the code gen.py generates for one contract.
// Gas rules: Berlin+ (EIP-2929 warm/cold, EIP-2200/3529 SSTORE).
// Anything outside the small fixed limits returns false: the caller stops
// the transaction with H_FALLBACK, meaning "hevm on the CPU handles this".

const uint H_RETURN = 1u;   // STOP or RETURN
const uint H_REVERT = 2u;
const uint H_ERROR = 3u;    // exceptional halt: invalid opcode or jump, all gas used
const uint H_FALLBACK = 4u; // unsupported here: CPU must re-run the transaction

const int STACK_MAX = 32;
const uint MEM_BYTES = 512u;
const int STORE_N = 8;

// The EVM stack and memory of every thread live in one GPU buffer, interleaved
// (word i of thread t at i * nthreads + t), so neighbouring threads touch
// neighbouring addresses. Arrays indexed at run time inside the shader would
// make the driver compiler blow up.
// Layout per thread: stack, memory, storage table (key, value, original, warm), saved values.
const uint OFF_MEM = uint(STACK_MAX) * 8u;
const uint OFF_STORE = OFF_MEM + MEM_BYTES / 4u;
const uint STORE_ENTRY = 25u;
const uint OFF_SAVED = OFF_STORE + uint(STORE_N) * STORE_ENTRY;
const uint SCRATCH_WORDS = OFF_SAVED + uint(STORE_N) * 8u;
layout(std430, set = 0, binding = 3) buffer Scratch { uint scratch[]; };
uint tid, nthreads;

// Other global variables in a shader are private to each thread.
int sp;
U256 st_get(int k) {
    U256 r;
    for (int j = 0; j < 8; j++) r.w[j] = scratch[(uint(k) * 8u + uint(j)) * nthreads + tid];
    return r;
}
void st_set(int k, U256 v) {
    for (int j = 0; j < 8; j++) scratch[(uint(k) * 8u + uint(j)) * nthreads + tid] = v.w[j];
}

// Memory, big-endian: word k holds bytes 4k..4k+3.
uint mem_get(uint k) { return scratch[(OFF_MEM + k) * nthreads + tid]; }
void mem_put(uint k, uint v) { scratch[(OFF_MEM + k) * nthreads + tid] = v; }

U256 sc_get(uint off) {
    U256 r;
    for (int j = 0; j < 8; j++) r.w[j] = scratch[(off + uint(j)) * nthreads + tid];
    return r;
}
void sc_set(uint off, U256 v) {
    for (int j = 0; j < 8; j++) scratch[(off + uint(j)) * nthreads + tid] = v.w[j];
}
// Storage table entry i: key, current value, value at transaction start, warm flag.
U256 s_key(uint i) { return sc_get(OFF_STORE + i * STORE_ENTRY); }
U256 s_val(uint i) { return sc_get(OFF_STORE + i * STORE_ENTRY + 8u); }
U256 s_orig(uint i) { return sc_get(OFF_STORE + i * STORE_ENTRY + 16u); }
bool s_warm(uint i) { return scratch[(OFF_STORE + i * STORE_ENTRY + 24u) * nthreads + tid] != 0u; }
void set_key(uint i, U256 v) { sc_set(OFF_STORE + i * STORE_ENTRY, v); }
void set_val(uint i, U256 v) { sc_set(OFF_STORE + i * STORE_ENTRY + 8u, v); }
void set_orig(uint i, U256 v) { sc_set(OFF_STORE + i * STORE_ENTRY + 16u, v); }
void set_warm(uint i, bool w) { scratch[(OFF_STORE + i * STORE_ENTRY + 24u) * nthreads + tid] = w ? 1u : 0u; }
uint msize_w;               // memory size in 32-byte words

uint cd[9];                 // calldata, big-endian, zero beyond cdsize
uint cdsize;
U256 callvalue;

uint gas_used;
uint gas_limit;
int refund;
uint nlogs;
U256 ret_word;              // first 32 bytes of return/revert data

uint s_n;                   // entries used in the storage table
int end_block;              // basic block being run; after run_code, the one it stopped in

bool charge(uint g) {
    gas_used += g;
    return gas_used <= gas_limit;
}

uint mem_cost(uint w) { return 3u * w + (w * w) / 512u; }

// Expands memory to cover [off, off+size); false if out of our limits or gas.
bool mem_touch(U256 off, U256 size, out uint o, out uint n) {
    o = 0u; n = 0u;
    if (u_iszero(size)) return true;
    if (u_big(off) || u_big(size) || off.w[0] > MEM_BYTES || size.w[0] > MEM_BYTES) return false;
    o = off.w[0]; n = size.w[0];
    if (o + n > MEM_BYTES) return false;
    uint w = (o + n + 31u) / 32u;
    if (w > msize_w) {
        if (!charge(mem_cost(w) - mem_cost(msize_w))) return false;
        msize_w = w;
    }
    return true;
}

uint mem_byte(uint i) { return (mem_get(i >> 2u) >> (24u - 8u * (i & 3u))) & 0xffu; }
void mem_set_byte(uint i, uint b) {
    uint sh = 24u - 8u * (i & 3u);
    mem_put(i >> 2u, (mem_get(i >> 2u) & ~(0xffu << sh)) | ((b & 0xffu) << sh));
}

U256 mem_word(uint o) {
    U256 r;
    if ((o & 3u) == 0u) {
        for (int j = 0; j < 8; j++) r.w[7 - j] = mem_get((o >> 2u) + uint(j));
    } else {
        for (int j = 0; j < 8; j++) {
            uint v = 0u;
            for (uint k = 0u; k < 4u; k++) v = (v << 8u) | mem_byte(o + uint(j) * 4u + k);
            r.w[7 - j] = v;
        }
    }
    return r;
}

bool op_mload(U256 off, out U256 r) {
    uint o, n;
    r = u_zero();
    if (!mem_touch(off, u_small(32u), o, n)) return false;
    r = mem_word(o);
    return true;
}

bool op_mstore(U256 off, U256 v) {
    uint o, n;
    if (!mem_touch(off, u_small(32u), o, n)) return false;
    if ((o & 3u) == 0u) {
        for (int j = 0; j < 8; j++) mem_put((o >> 2u) + uint(j), v.w[7 - j]);
    } else {
        for (uint i = 0u; i < 32u; i++) mem_set_byte(o + i, v.w[(31u - i) >> 2u] >> (8u * ((31u - i) & 3u)));
    }
    return true;
}

bool op_mstore8(U256 off, U256 v) {
    uint o, n;
    if (!mem_touch(off, u_small(1u), o, n)) return false;
    mem_set_byte(o, v.w[0]);
    return true;
}

uint cd_byte(uint i) { return i < cdsize ? (cd[i >> 2u] >> (24u - 8u * (i & 3u))) & 0xffu : 0u; }

U256 op_calldataload(U256 off) {
    U256 r = u_zero();
    if (u_big(off) || off.w[0] >= cdsize) return r;
    uint o = off.w[0];
    for (int j = 0; j < 8; j++) {
        uint v = 0u;
        for (uint k = 0u; k < 4u; k++) v = (v << 8u) | cd_byte(o + uint(j) * 4u + k);
        r.w[7 - j] = v;
    }
    return r;
}

// Finds a storage slot, adding it (value 0) if new; -1 when our table is full.
int slot(U256 k) {
    for (uint i = 0u; i < s_n; i++) if (u_eq(s_key(i), k)) return int(i);
    if (s_n == uint(STORE_N)) return -1;
    set_key(s_n, k); set_val(s_n, u_zero()); set_orig(s_n, u_zero()); set_warm(s_n, false);
    return int(s_n++);
}

bool op_sload(U256 k, out U256 r) {
    r = u_zero();
    int i = slot(k);
    if (i < 0) return false;
    if (!charge(s_warm(uint(i)) ? 100u : 2100u)) return false;
    set_warm(uint(i), true);
    r = s_val(uint(i));
    return true;
}

bool op_sstore(U256 k, U256 v) {
    if (gas_limit - gas_used <= 2300u) return false;
    int i = slot(k);
    if (i < 0) return false;
    uint g = 0u;
    if (!s_warm(uint(i))) { g += 2100u; set_warm(uint(i), true); }
    U256 cur = s_val(uint(i)), orig = s_orig(uint(i));
    if (u_eq(cur, v)) {
        g += 100u;
    } else if (u_eq(orig, cur)) {
        g += u_iszero(orig) ? 20000u : 2900u;
        if (!u_iszero(orig) && u_iszero(v)) refund += 4800;
    } else {
        g += 100u;
        if (!u_iszero(orig)) {
            if (u_iszero(cur)) refund -= 4800;
            else if (u_iszero(v)) refund += 4800;
        }
        if (u_eq(orig, v)) refund += u_iszero(orig) ? 19900 : 2800;
    }
    if (!charge(g)) return false;
    set_val(uint(i), v);
    return true;
}

bool op_log(U256 off, U256 size, uint topics) {
    uint o, n;
    if (!mem_touch(off, size, o, n)) return false;
    if (!charge(375u + 375u * topics + 8u * n)) return false;
    nlogs++;
    return true;
}

// RETURN / REVERT: keeps the first 32 bytes of the data, zero padded.
bool op_return(U256 off, U256 size) {
    uint o, n;
    if (!mem_touch(off, size, o, n)) return false;
    ret_word = u_zero();
    for (uint i = 0u; i < 32u && i < n; i++) {
        uint k = 31u - i;
        ret_word.w[k >> 2u] |= mem_byte(o + i) << (8u * (k & 3u));
    }
    return true;
}

uint u_bytelen(U256 a) {
    for (int i = 7; i >= 0; i--)
        if (a.w[i] != 0u) return uint(i) * 4u + (uint(findMSB(a.w[i])) / 8u) + 1u;
    return 0u;
}
