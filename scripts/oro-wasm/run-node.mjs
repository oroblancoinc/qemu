#!/usr/bin/env node
// Boot the wasm build of qemu-system-riscv32 (esp32c3 machine) under Node.
//
//   node run-node.mjs --flash flash.bin --sd sd.img [--build DIR] [-- extra qemu args]
//
// The flash and SD images are copied into the in-memory Emscripten FS
// (writes are not persisted). Guest serial is on stdout; stdin is the
// guest serial input.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const opts = { build: path.resolve(here, '../../build-wasm'), flash: null, sd: null, rom: path.resolve(here, '../../pc-bios/esp32c3-rom.bin'), machine: 'esp32c3', serial: 'stdio' };
let extra = [];
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === '--') { extra = argv.slice(i + 1); break; }
  const k = argv[i].replace(/^--/, '');
  if (!(k in opts)) { console.error(`unknown option ${argv[i]}`); process.exit(2); }
  opts[k] = argv[++i];
}
if (!opts.flash) { console.error('--flash is required'); process.exit(2); }

const qemuArgs = [
  '-M', opts.machine,
  '-L', '/pc-bios',
  '-drive', 'file=/flash.bin,if=mtd,format=raw',
  ...(opts.sd ? ['-drive', 'file=/sd.img,if=sd,index=1,format=raw'] : []),
  '-global', 'driver=timer.esp32c3.timg,property=wdt_disable,value=true',
  '-nographic', '-serial', opts.serial, '-monitor', 'none',
  ...extra,
];

const { default: createQemu } = await import(pathToFileURL(path.join(opts.build, 'qemu-system-riscv32.js')));
await createQemu({
  arguments: qemuArgs,
  preRun: [(m) => {
    m.FS.mkdir('/pc-bios');
    m.FS.writeFile('/pc-bios/esp32c3-rom.bin', fs.readFileSync(opts.rom));
    m.FS.writeFile('/flash.bin', fs.readFileSync(opts.flash));
    if (opts.sd) m.FS.writeFile('/sd.img', fs.readFileSync(opts.sd));
  }],
});
