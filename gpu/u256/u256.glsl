// 256-bit EVM words on the GPU.
// A word is 8 limbs of 32 bits, w[0] = least significant.
// GPUs are 32-bit machines (64-bit integer ops are emulated with 32-bit pairs),
// so 32-bit limbs with uaddCarry/usubBorrow/umulExtended are the natural fit,
// and they need no optional Vulkan feature (shaderInt64).
// All functions follow EVM semantics (yellow paper), e.g. x / 0 = 0.

struct U256 { uint w[8]; };

U256 u_zero() { U256 r; for (int i = 0; i < 8; i++) r.w[i] = 0u; return r; }
U256 u_small(uint v) { U256 r = u_zero(); r.w[0] = v; return r; }
U256 u_bool(bool b) { return u_small(b ? 1u : 0u); }

bool u_iszero(U256 a) {
    uint x = 0u;
    for (int i = 0; i < 8; i++) x |= a.w[i];
    return x == 0u;
}
bool u_eq(U256 a, U256 b) {
    uint x = 0u;
    for (int i = 0; i < 8; i++) x |= a.w[i] ^ b.w[i];
    return x == 0u;
}
bool u_lt(U256 a, U256 b) {
    for (int i = 7; i >= 0; i--)
        if (a.w[i] != b.w[i]) return a.w[i] < b.w[i];
    return false;
}
bool u_neg(U256 a) { return (a.w[7] >> 31) != 0u; }
bool u_slt(U256 a, U256 b) {
    bool na = u_neg(a), nb = u_neg(b);
    if (na != nb) return na;
    return u_lt(a, b);
}
// True when the value does not fit in 32 bits (used for shift amounts, BYTE index).
bool u_big(U256 a) {
    uint x = 0u;
    for (int i = 1; i < 8; i++) x |= a.w[i];
    return x != 0u;
}

U256 u_add(U256 a, U256 b) {
    U256 r; uint c = 0u;
    for (int i = 0; i < 8; i++) {
        uint c1, c2;
        uint t = uaddCarry(a.w[i], b.w[i], c1);
        r.w[i] = uaddCarry(t, c, c2);
        c = c1 + c2;
    }
    return r;
}
U256 u_sub(U256 a, U256 b) {
    U256 r; uint bo = 0u;
    for (int i = 0; i < 8; i++) {
        uint b1, b2;
        uint t = usubBorrow(a.w[i], b.w[i], b1);
        r.w[i] = usubBorrow(t, bo, b2);
        bo = b1 + b2;
    }
    return r;
}
U256 u_negate(U256 a) { return u_sub(u_zero(), a); }
U256 u_abs(U256 a) { return u_neg(a) ? u_negate(a) : a; }

U256 u_mul(U256 a, U256 b) {
    U256 r = u_zero();
    for (int i = 0; i < 8; i++) {
        if (a.w[i] == 0u) continue;
        uint carry = 0u;
        for (int j = 0; i + j < 8; j++) {
            uint hi, lo, c1, c2;
            umulExtended(a.w[i], b.w[j], hi, lo);
            uint t = uaddCarry(r.w[i + j], lo, c1);
            r.w[i + j] = uaddCarry(t, carry, c2);
            carry = hi + c1 + c2;
        }
    }
    return r;
}

U256 u_not(U256 a) { U256 r; for (int i = 0; i < 8; i++) r.w[i] = ~a.w[i]; return r; }
U256 u_and(U256 a, U256 b) { U256 r; for (int i = 0; i < 8; i++) r.w[i] = a.w[i] & b.w[i]; return r; }
U256 u_or(U256 a, U256 b) { U256 r; for (int i = 0; i < 8; i++) r.w[i] = a.w[i] | b.w[i]; return r; }
U256 u_xor(U256 a, U256 b) { U256 r; for (int i = 0; i < 8; i++) r.w[i] = a.w[i] ^ b.w[i]; return r; }

// Shifts by a plain number of bits, 0..255.
U256 u_shl_n(U256 a, uint n) {
    U256 r = u_zero();
    int limbs = int(n >> 5u); uint bits = n & 31u;
    for (int i = 7; i >= limbs; i--) {
        uint v = a.w[i - limbs] << bits;
        if (bits != 0u && i - limbs - 1 >= 0) v |= a.w[i - limbs - 1] >> (32u - bits);
        r.w[i] = v;
    }
    return r;
}
U256 u_shr_n(U256 a, uint n, uint fill) {
    U256 r;
    int limbs = int(n >> 5u); uint bits = n & 31u;
    for (int i = 0; i < 8; i++) {
        int s = i + limbs;
        uint lo = s < 8 ? a.w[s] : fill;
        uint hi = s + 1 < 8 ? a.w[s + 1] : fill;
        r.w[i] = bits == 0u ? lo : (lo >> bits) | (hi << (32u - bits));
    }
    return r;
}

// EVM shift opcodes: the shift amount comes first, like on the EVM stack.
U256 u_shl(U256 shift, U256 v) {
    if (u_big(shift) || shift.w[0] >= 256u) return u_zero();
    return u_shl_n(v, shift.w[0]);
}
U256 u_shr(U256 shift, U256 v) {
    if (u_big(shift) || shift.w[0] >= 256u) return u_zero();
    return u_shr_n(v, shift.w[0], 0u);
}
U256 u_sar(U256 shift, U256 v) {
    uint fill = u_neg(v) ? 0xffffffffu : 0u;
    if (u_big(shift) || shift.w[0] >= 256u) { U256 r; for (int i = 0; i < 8; i++) r.w[i] = fill; return r; }
    return u_shr_n(v, shift.w[0], fill);
}

// BYTE i x: byte i counted from the most significant end.
U256 u_byte(U256 i, U256 x) {
    if (u_big(i) || i.w[0] >= 32u) return u_zero();
    uint k = 31u - i.w[0];
    return u_small((x.w[k >> 2u] >> ((k & 3u) * 8u)) & 0xffu);
}

// SIGNEXTEND b x: extend the sign of the (b+1)-byte value x.
U256 u_signextend(U256 b, U256 x) {
    if (u_big(b) || b.w[0] >= 31u) return x;
    uint bit = b.w[0] * 8u + 7u;
    uint limb = bit >> 5u, off = bit & 31u;
    bool neg = ((x.w[limb] >> off) & 1u) != 0u;
    uint mask = off == 31u ? 0u : (0xffffffffu << (off + 1u));
    U256 r = x;
    r.w[limb] = neg ? (x.w[limb] | mask) : (x.w[limb] & ~mask);
    for (uint i = limb + 1u; i < 8u; i++) r.w[i] = neg ? 0xffffffffu : 0u;
    return r;
}

// Unsigned division with remainder, schoolbook shift-subtract.
// Skips the leading zero bits of the dividend, so small numbers are fast.
void u_divmod(U256 a, U256 b, out U256 q, out U256 r) {
    q = u_zero(); r = u_zero();
    if (u_iszero(b)) return;
    if (u_lt(a, b)) { r = a; return; }
    int top = 7;
    while (top > 0 && a.w[top] == 0u) top--;
    for (int i = top * 32 + 31; i >= 0; i--) {
        r = u_shl_n(r, 1u);
        r.w[0] |= (a.w[i >> 5] >> uint(i & 31)) & 1u;
        if (!u_lt(r, b)) {
            r = u_sub(r, b);
            q.w[i >> 5] |= 1u << uint(i & 31);
        }
    }
}
U256 u_div(U256 a, U256 b) { U256 q, r; u_divmod(a, b, q, r); return q; }
U256 u_mod(U256 a, U256 b) { U256 q, r; u_divmod(a, b, q, r); return r; }

// Signed division: rounds towards zero; -2^255 / -1 = -2^255 (wraps).
U256 u_sdiv(U256 a, U256 b) {
    U256 q, r;
    u_divmod(u_abs(a), u_abs(b), q, r);
    return u_neg(a) != u_neg(b) ? u_negate(q) : q;
}
// Signed modulo: the result takes the sign of the dividend.
U256 u_smod(U256 a, U256 b) {
    U256 q, r;
    u_divmod(u_abs(a), u_abs(b), q, r);
    return u_neg(a) ? u_negate(r) : r;
}

// EXP by square-and-multiply over the exponent's bits.
U256 u_exp(U256 base, U256 e) {
    U256 r = u_small(1u);
    int top = 7;
    while (top > 0 && e.w[top] == 0u) top--;
    for (int i = top * 32 + 31; i >= 0; i--) {
        r = u_mul(r, r);
        if (((e.w[i >> 5] >> uint(i & 31)) & 1u) != 0u) r = u_mul(r, base);
    }
    return r;
}
