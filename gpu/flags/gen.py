#!/usr/bin/env python3
"""Turns a contract's runtime bytecode into GLSL, one switch case per basic block.

This is a hand-made stand-in for the LLVM lowering proposed in hevm#1282:
- the bytecode is split into basic blocks (a JUMPDEST starts one; JUMP, JUMPI
  and halting opcodes end one);
- inside a block the EVM stack lives in local variables, so DUP/SWAP/POP cost
  nothing; only the block's net stack effect is written back at the end;
- each block's static gas and stack bounds are checked once on entry;
- jumps to constant targets go straight to the block; others look it up;
- an opcode we don't support ends the transaction with H_FALLBACK.

Usage: ./gen.py ../flags.solc.txt > contract.glsl
"""
import os, re, sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "u256"))
from check import OPS as REF  # exact EVM semantics in Python, also used to test u256.glsl
REF = dict(REF)

# opcode: (name, pops, pushes, static gas)
OPS = {
    0x00: ("STOP", 0, 0, 0), 0x01: ("ADD", 2, 1, 3), 0x02: ("MUL", 2, 1, 5), 0x03: ("SUB", 2, 1, 3),
    0x04: ("DIV", 2, 1, 5), 0x05: ("SDIV", 2, 1, 5), 0x06: ("MOD", 2, 1, 5), 0x07: ("SMOD", 2, 1, 5),
    0x0a: ("EXP", 2, 1, 10), 0x0b: ("SIGNEXTEND", 2, 1, 5),
    0x10: ("LT", 2, 1, 3), 0x11: ("GT", 2, 1, 3), 0x12: ("SLT", 2, 1, 3), 0x13: ("SGT", 2, 1, 3),
    0x14: ("EQ", 2, 1, 3), 0x15: ("ISZERO", 1, 1, 3), 0x16: ("AND", 2, 1, 3), 0x17: ("OR", 2, 1, 3),
    0x18: ("XOR", 2, 1, 3), 0x19: ("NOT", 1, 1, 3), 0x1a: ("BYTE", 2, 1, 3), 0x1b: ("SHL", 2, 1, 3),
    0x1c: ("SHR", 2, 1, 3), 0x1d: ("SAR", 2, 1, 3),
    0x33: ("CALLER", 0, 1, 2), 0x34: ("CALLVALUE", 0, 1, 2), 0x35: ("CALLDATALOAD", 1, 1, 3),
    0x36: ("CALLDATASIZE", 0, 1, 2),
    0x50: ("POP", 1, 0, 2), 0x51: ("MLOAD", 1, 1, 3), 0x52: ("MSTORE", 2, 0, 3), 0x53: ("MSTORE8", 2, 0, 3),
    0x54: ("SLOAD", 1, 1, 0), 0x55: ("SSTORE", 2, 0, 0), 0x56: ("JUMP", 1, 0, 8), 0x57: ("JUMPI", 2, 0, 10),
    0x59: ("MSIZE", 0, 1, 2), 0x5b: ("JUMPDEST", 0, 0, 1), 0x5f: ("PUSH0", 0, 1, 2),
    0xa0: ("LOG0", 2, 0, 0), 0xa1: ("LOG1", 3, 0, 0), 0xa2: ("LOG2", 4, 0, 0), 0xa3: ("LOG3", 5, 0, 0),
    0xa4: ("LOG4", 6, 0, 0),
    0xf3: ("RETURN", 2, 0, 0), 0xfd: ("REVERT", 2, 0, 0), 0xfe: ("INVALID", 0, 0, 0),
}
for i in range(32): OPS[0x60 + i] = (f"PUSH{i + 1}", 0, 1, 3)
for i in range(16): OPS[0x80 + i] = (f"DUP{i + 1}", i + 1, i + 2, 3)
for i in range(16): OPS[0x90 + i] = (f"SWAP{i + 1}", i + 2, i + 2, 3)

BINARY = {"ADD": "u_add", "MUL": "u_mul", "SUB": "u_sub", "DIV": "u_div", "SDIV": "u_sdiv",
          "MOD": "u_mod", "SMOD": "u_smod", "EXP": "u_exp", "SIGNEXTEND": "u_signextend",
          "AND": "u_and", "OR": "u_or", "XOR": "u_xor", "BYTE": "u_byte",
          "SHL": "u_shl", "SHR": "u_shr", "SAR": "u_sar"}
COMPARE = {"LT": "u_lt({a}, {b})", "GT": "u_lt({b}, {a})", "SLT": "u_slt({a}, {b})",
           "SGT": "u_slt({b}, {a})", "EQ": "u_eq({a}, {b})"}
ENDS = {"STOP", "JUMP", "JUMPI", "RETURN", "REVERT", "INVALID"}
CALLER = 0x10000  # Echidna's default sender

def parse_solc(path):
    text = open(path).read()
    code = bytes.fromhex(re.search(r"Binary of the runtime part:\s*\n([0-9a-f]+)", text).group(1))
    meta = int.from_bytes(code[-2:], "big")  # CBOR metadata length (solc appends it)
    code = code[:len(code) - meta - 2]
    sigs = re.findall(r"^([0-9a-f]{8}): (\S+)$", text, re.M)
    return code, sigs

def disassemble(code):
    ins, pc = [], 0
    while pc < len(code):
        op = code[pc]
        n = op - 0x5f if 0x60 <= op <= 0x7f else 0
        ins.append((pc, op, int.from_bytes(code[pc + 1:pc + 1 + n], "big") if n else None))
        pc += 1 + n
    return ins

def split_blocks(ins):
    blocks, cur = [], []
    for i in ins:
        name = OPS.get(i[1], ("?",))[0]
        if name == "JUMPDEST" and cur:
            blocks.append(cur); cur = []
        cur.append(i)
        if name in ENDS:
            blocks.append(cur); cur = []
    if cur: blocks.append(cur)
    return blocks

def pow2(v):  # log2 of a constant power of two below 2^256, else None
    return v.bit_length() - 1 if v and v & (v - 1) == 0 and v.bit_length() <= 256 else None

def const(v):
    return "U256(uint[8](" + ", ".join(f"0x{(v >> (32 * k)) & 0xffffffff:08x}u" for k in range(8)) + "))"

class Block:
    """Symbolic stack for one block: `stack` holds local variable names, bottom first."""
    def __init__(self, out):
        self.out, self.stack, self.base, self.n, self.maxh = out, [], 0, 0, 0
        self.consts, self.origin = {}, {}

    def var(self, expr, value=None):
        name = f"v{self.n}"; self.n += 1
        self.out.append(f"U256 {name} = {expr};")
        if value is not None: self.consts[name] = value
        return name

    def get(self, i):  # i-th from the top
        while len(self.stack) <= i:
            name = self.var(f"st_get(sp - {self.base + 1})")
            self.origin[name] = self.base
            self.stack.insert(0, name); self.base += 1
        return self.stack[-1 - i]

    def pop(self):
        v = self.get(0); self.stack.pop(); return v

    def push(self, name):
        self.stack.append(name)
        self.maxh = max(self.maxh, len(self.stack) - self.base)

    def writeback(self):
        for j, name in enumerate(self.stack):
            depth = self.base - 1 - j  # depth from the top at block entry for this position
            if self.origin.get(name) == depth: continue
            pos = j - self.base
            self.out.append(f"st_set(sp {'+' if pos >= 0 else '-'} {abs(pos)}, {name});")
        diff = len(self.stack) - self.base
        if diff: self.out.append(f"sp += {diff};")

def gen_block(bi, blk, block_at, nblocks):
    body, s, gas = [], None, 0
    s = Block(body)
    fall = bi + 1 if bi + 1 < nblocks else None
    end = None
    for pc, op, arg in blk:
        if op not in OPS:
            s.writeback(); body.append(f"return H_FALLBACK; // unsupported opcode 0x{op:02x} at pc {pc}")
            end = "done"; break
        name, pops, pushes, g = OPS[op]
        gas += g
        if name.startswith("PUSH"):
            s.push(s.var(const(arg or 0), arg or 0))
        elif name.startswith("DUP"):
            s.push(s.get(int(name[3:]) - 1))
        elif name.startswith("SWAP"):
            k = int(name[4:])
            s.get(k)
            s.stack[-1], s.stack[-1 - k] = s.stack[-1 - k], s.stack[-1]
        elif name == "POP":
            s.pop()
        elif name == "JUMPDEST":
            pass
        elif name in BINARY or name in COMPARE:
            a, b = s.pop(), s.pop()
            ca, cb = s.consts.get(a), s.consts.get(b)
            if name == "EXP":
                if cb is not None: gas += 50 * ((cb.bit_length() + 7) // 8)
                else: body.append(f"if (!charge(50u * u_bytelen({b}))) return H_FALLBACK;")
            if ca is not None and cb is not None:  # constant folding
                v = REF[name](ca, cb); s.push(s.var(const(v), v))
            elif name == "MUL" and pow2(ca) is not None:
                s.push(s.var(f"u_shl_n({b}, {pow2(ca)}u)"))
            elif name == "MUL" and pow2(cb) is not None:
                s.push(s.var(f"u_shl_n({a}, {pow2(cb)}u)"))
            elif name == "DIV" and pow2(cb) is not None:
                s.push(s.var(f"u_shr_n({a}, {pow2(cb)}u, 0u)"))
            elif name in COMPARE:
                s.push(s.var("u_bool(" + COMPARE[name].format(a=a, b=b) + ")"))
            else:
                s.push(s.var(f"{BINARY[name]}({a}, {b})"))
        elif name in ("ISZERO", "NOT"):
            a = s.pop(); ca = s.consts.get(a)
            if ca is not None:
                v = REF[name](ca, 0); s.push(s.var(const(v), v))
            elif name == "ISZERO":
                s.push(s.var(f"u_bool(u_iszero({a}))"))
            else:
                s.push(s.var(f"u_not({a})"))
        elif name == "CALLER":
            s.push(s.var(const(CALLER)))
        elif name == "CALLVALUE":
            s.push(s.var("callvalue"))
        elif name == "CALLDATASIZE":
            s.push(s.var("u_small(cdsize)"))
        elif name == "CALLDATALOAD":
            s.push(s.var(f"op_calldataload({s.pop()})"))
        elif name == "MSIZE":
            s.push(s.var("u_small(msize_w * 32u)"))
        elif name == "MLOAD":
            off = s.pop(); r = s.var("u_zero()")
            body.append(f"if (!op_mload({off}, {r})) return H_FALLBACK;"); s.push(r)
        elif name in ("MSTORE", "MSTORE8"):
            off, v = s.pop(), s.pop()
            body.append(f"if (!op_{name.lower()}({off}, {v})) return H_FALLBACK;")
        elif name == "SLOAD":
            k = s.pop(); r = s.var("u_zero()")
            body.append(f"if (!op_sload({k}, {r})) return H_FALLBACK;"); s.push(r)
        elif name == "SSTORE":
            k, v = s.pop(), s.pop()
            body.append(f"if (!op_sstore({k}, {v})) return H_FALLBACK;")
        elif name.startswith("LOG"):
            off, size = s.pop(), s.pop()
            for _ in range(int(name[3:])): s.pop()  # topics: not needed by the spike
            body.append(f"if (!op_log({off}, {size}, {name[3:]}u)) return H_FALLBACK;")
        elif name in ("RETURN", "REVERT"):
            off, size = s.pop(), s.pop()
            s.writeback()
            body.append(f"if (!op_return({off}, {size})) return H_FALLBACK;")
            body.append(f"return H_{name};"); end = "done"
        elif name == "STOP":
            s.writeback(); body.append("ret_word = u_zero(); return H_RETURN;"); end = "done"
        elif name == "INVALID":
            body.append("return H_ERROR;"); end = "done"
        elif name in ("JUMP", "JUMPI"):
            target = s.pop()
            cond = s.pop() if name == "JUMPI" else None
            s.writeback()
            if target in s.consts:
                t = block_at.get(s.consts[target])
                dest = f"b = {t};" if t is not None else "return H_ERROR;"
            else:
                body.append(f"int t = block_of({target});")
                body.append("if (t < 0) return H_ERROR;")
                dest = "b = t;"
            if cond:
                body.append(f"if (!u_iszero({cond})) {{ {dest} }} else {{ b = {fall}; }}")
            else:
                body.append(dest)
            body.append("continue;"); end = "done"
    if end is None:  # falls through into the next JUMPDEST
        s.writeback()
        body += [f"b = {fall};", "continue;"] if fall is not None else ["ret_word = u_zero(); return H_RETURN;"]
    head = [f"if (sp < {s.base} || sp + {s.maxh} > STACK_MAX) return H_FALLBACK;",
            f"if (!charge({gas}u)) return H_FALLBACK;",
            f"cov[{bi // 32}] |= {1 << (bi % 32)}u;"]
    return head + body

def main():
    code, sigs = parse_solc(sys.argv[1])
    blocks = split_blocks(disassemble(code))
    block_at = {b[0][0]: i for i, b in enumerate(blocks) if b[0][1] == 0x5b}
    props = [(int(h, 16), n) for h, n in sigs if n.startswith("echidna_")]
    funcs = [(int(h, 16), n) for h, n in sigs if not n.startswith("echidna_")]
    o = [f"// Generated by gen.py from {sys.argv[1].split('/')[-1]}: {len(code)} bytes, {len(blocks)} blocks.",
         f"const int NBLOCKS = {len(blocks)};",
         f"uint cov[{(len(blocks) + 31) // 32}];",
         f"const uint NFUNCS = {len(funcs)}u;",
         "const uint FUNC_SEL[NFUNCS] = uint[](" + ", ".join(f"0x{h:08x}u" for h, _ in funcs) + ");",
         "// " + ", ".join(n for _, n in funcs) + " (spike: each takes one int256 or nothing)",
         f"const uint NPROPS = {len(props)}u;",
         "const uint PROP_SEL[NPROPS] = uint[](" + ", ".join(f"0x{h:08x}u" for h, _ in props) + ");",
         "// " + ", ".join(n for _, n in props),
         "", "int block_of(U256 pc) {", "    if (u_big(pc)) return -1;", "    switch (pc.w[0]) {"]
    o += [f"    case {pc}u: return {i};" for pc, i in sorted(block_at.items())]
    o += ["    default: return -1;", "    }", "}", "",
          "uint run_code() {", "    int b = 0;", "    for (;;) {", "        end_block = b;", "        switch (b) {"]
    for i, blk in enumerate(blocks):
        o.append(f"        case {i}: {{ // pc {blk[0][0]}")
        o += ["            " + line for line in gen_block(i, blk, block_at, len(blocks))]
        o.append("        }")
    o += ["        default: return H_ERROR;", "        }", "    }", "}"]
    print("\n".join(o))

if __name__ == "__main__":
    main()
