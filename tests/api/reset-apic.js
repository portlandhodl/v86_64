#!/usr/bin/env node

// Interrupts that are pending or in service when the machine is restarted must be gone afterwards:
// they block the interrupts of the restarted guest

import url from "node:url";
import assert from "node:assert/strict";

const __dirname = url.fileURLToPath(new URL(".", import.meta.url));

process.on("unhandledRejection", exn => { throw exn; });

const TEST_RELEASE_BUILD = +process.env.TEST_RELEASE_BUILD;
const { V86 } = await import(TEST_RELEASE_BUILD ? "../../build/libv86.mjs" : "../../src/main.js");

const emulator = new V86({
    bios: { url: __dirname + "/../../bios/seabios.bin" },
    vga_bios: { url: __dirname + "/../../bios/vgabios.bin" },
    memory_size: 32 * 1024 * 1024,
    autostart: false,
    log_level: 0,
});
await new Promise(resolve => emulator.add_listener("emulator-loaded", resolve));

const cpu = emulator.v86.cpu;

// see the layout of the structs in apic.rs and ioapic.rs
const apic = () => new Uint32Array(cpu.wasm_memory.buffer, cpu.get_apic_addr(), 46);
const ioapic = () => new Uint32Array(cpu.wasm_memory.buffer, cpu.get_ioapic_addr(), 52);

const initial_apic = Array.from(apic());
const initial_ioapic = Array.from(ioapic());

apic()[3] = 1234; // timer_initial_count
apic()[13] = 0x20; // tpr
apic().fill(0x10101010, 16, 40); // irr, isr, tmr
ioapic()[2] = 0x30; // redirection of irq 2: unmasked, vector 0x30
ioapic()[24 + 2] = 1 << 24; // destination
ioapic()[50] = 0b110; // irr
ioapic()[51] = 0b010; // irq_value: only irq 1 is still raised

emulator.restart();

initial_ioapic[50] = 0b010;
initial_ioapic[51] = 0b010;
assert.deepEqual(Array.from(apic()), initial_apic, "apic");
assert.deepEqual(Array.from(ioapic()), initial_ioapic, "ioapic");

await emulator.destroy();
console.log("Done");
