# GPU proof of concept (throwaway)

Experimental code for argotorg/hevm#1282. It runs Echidna's fuzzing calls for
`tests/solidity/basic/flags.sol` on the GPU (Vulkan) and sends back to hevm only
the sequences that need it. This is a proof of concept, not code meant to be
merged: the shader is generated for one contract by a hand-written script, and
the real version should be produced from hevm.

## What is here

- `flags/gen.py`: splits the contract's runtime bytecode into basic blocks and
  writes one GLSL switch case per block. Inside a block the stack lives in local
  variables; static gas and stack bounds are checked once per block; jumps to
  constant targets are resolved ahead of time; constants are folded. An opcode
  it doesn't support ends the call with a fallback status, so hevm runs it.
- `flags/contract.glsl`: the output of `gen.py` for flags.sol (39 blocks).
- `flags/evm.glsl`: memory, storage (EIP-2929 warm/cold, EIP-2200/3529 SSTORE
  gas and refunds), calldata, logs and return data.
- `u256/u256.glsl`: 256-bit words as 8 x 32-bit limbs. `u256/check.py` holds
  exact EVM semantics in Python; `gen.py` uses it for constant folding.
- `ffi/batch.comp`: the compute shader. One thread runs one fuzzing sequence,
  one call per dispatch: the call, then every `echidna_` property, without
  keeping the properties' storage changes.
- `ffi/gpuevm.c`, `ffi/gpuevm.h`: a small C library around the shader. It keeps
  two input/output buffer pairs, so the CPU fills the next batch while the GPU
  runs the current one.
- `ffi/flags.runtime.hex`: the runtime bytecode the shader was generated from.
- `flags.solc.txt`: `solc --bin-runtime --opcodes --hashes` output for
  flags.sol (solc 0.7.5), the input of `gen.py`.

On the Echidna side, `lib/Echidna/GPU.hs` loads the library at run time and
`lib/Echidna/Worker/Fuzz.hs` calls it. Without the environment variables below,
Echidna runs as usual.

## How it works

Each worker generates a batch of sequences with Echidna's own generator
(corpus, mutations, dictionary) and runs them all on the GPU. Storage stays on
the GPU between calls. hevm executes a sequence again only if an open property
failed, a basic block or call end point was reached for the first time, or a
call could not run on the GPU. hevm then handles tests, coverage, corpus and
shrinking as usual. The other sequences only count as executed calls.

## Build and run

Needs a Vulkan driver, `glslc` (shaderc) and the Vulkan headers. From `gpu/`:

    python3 flags/gen.py flags.solc.txt > flags/contract.glsl   # optional, already committed
    glslc ffi/batch.comp -o ffi/batch.spv
    cc -O2 -Wall -Wextra -fPIC -shared ffi/gpuevm.c -o ffi/libgpuevm.so -lvulkan

Build Echidna from this branch as usual, then from `tests/solidity/basic`:

    export ECHIDNA_GPU_LIB=$PWD/../../../gpu/ffi/libgpuevm.so
    export ECHIDNA_GPU_SPV=$PWD/../../../gpu/ffi/batch.spv
    export ECHIDNA_GPU_CODE=$PWD/../../../gpu/ffi/flags.runtime.hex
    SOLC_VERSION=0.7.5 echidna flags.sol --contract Test --seq-len 100 --workers 16

Other variables:

- `ECHIDNA_GPU_BATCH`: sequences per batch per worker (default 2048).
- `ECHIDNA_GPU_PROPS`: property names in the shader's order, comma separated
  (default: the three properties of flags.sol).
- `ECHIDNA_GPU_DEBUG=1`: compares the GPU calldata encoding with Echidna's on
  every call.

Echidna stops with an error if the deployed code is not the code the shader
was generated from (metadata aside).

## Results

flags.sol, RX 9070 XT, 8 cores / 16 threads, calls per second as Echidna
reports them. Both rows use the same binary, with the GPU off and on:

| | 1 worker | 16 workers |
|---|---|---|
| CPU | 23,810 | 140,602 |
| GPU | 244,889 | 1,447,546 |
| speedup | 10.3x | 10.3x |

With the GPU on, Echidna finds the same results as without it:
`echidna_sometimesfalse` falsified and shrunk, the other two passing, 327
unique instructions.

## Limitations

- The shader is generated per contract by `gen.py`, not from hevm.
- Sender, timestamp, block number and calls to other contracts are not
  modelled.
- Per thread: stack 32, memory 512 bytes, 8 storage slots. Beyond them the
  call falls back to hevm.
- The GPU filter sees basic blocks and call end points, while Echidna's
  coverage is finer.
