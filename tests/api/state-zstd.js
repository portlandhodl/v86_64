#!/usr/bin/env node

// Restores zstd-compressed states, including truncated and corrupt ones, which must be rejected.

import url from "node:url";
import zlib from "node:zlib";
import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";

const __dirname = url.fileURLToPath(new URL(".", import.meta.url));

process.on("unhandledRejection", exn => { throw exn; });

const TEST_RELEASE_BUILD = +process.env.TEST_RELEASE_BUILD;
const { V86 } = await import(TEST_RELEASE_BUILD ? "../../build/libv86.mjs" : "../../src/main.js");

function compress(data)
{
    if(zlib.zstdCompressSync)
    {
        return new Uint8Array(zlib.zstdCompressSync(data));
    }
    try
    {
        return new Uint8Array(execFileSync("zstd", ["-c"], { input: data, maxBuffer: 1 << 30 }));
    }
    catch(e)
    {
        if(e.code !== "ENOENT") throw e;
        console.log("zstd not available, test skipped");
        process.exit(0);
    }
}

const config = {
    bios: { url: __dirname + "/../../bios/seabios.bin" },
    vga_bios: { url: __dirname + "/../../bios/vgabios.bin" },
    memory_size: 64 * 1024 * 1024,
    disable_jit: +process.env.DISABLE_JIT,
    log_level: 0,
};
if(process.env.V86_WASM_PATH) config.wasm_path = process.env.V86_WASM_PATH;

function create()
{
    return new Promise(resolve => {
        const emulator = new V86(config);
        emulator.add_listener("emulator-loaded", () => resolve(emulator));
    });
}

const PATTERN_ADDRESS = 0x200000;
const PATTERN_LENGTH = 5 * 1024 * 1024 + 123; // read in several chunks

const first = await create();
const pattern = new Uint8Array(PATTERN_LENGTH);
for(let i = 0, x = 1; i < PATTERN_LENGTH; i++)
{
    x = Math.imul(x, 1103515245) + 12345 | 0;
    pattern[i] = x >>> 16;
}
first.write_memory(pattern, PATTERN_ADDRESS);
const state = new Uint8Array(await first.save_state());
await first.destroy();

const compressed = compress(state);
console.log(`state: ${state.length} bytes, compressed: ${compressed.length} bytes`);

const second = await create();

for(const length of [20, 1000, compressed.length >> 1, compressed.length - 100])
{
    await assert.rejects(async () => second.restore_state(compressed.slice(0, length).buffer), `${length} bytes`);
}

const wrong_length = state.slice();
new Int32Array(wrong_length.buffer)[2] -= 4;
await assert.rejects(async () => second.restore_state(compress(wrong_length).buffer), "wrong length");

// also after the failed attempts, and more than once
for(let i = 0; i < 2; i++)
{
    second.write_memory(new Uint8Array(PATTERN_LENGTH), PATTERN_ADDRESS);
    await second.restore_state(compressed.slice().buffer);
    assert.deepEqual(second.read_memory(PATTERN_ADDRESS, PATTERN_LENGTH), pattern);
}
await second.destroy();
console.log("[+] state-zstd test passed");
process.exit(0);
