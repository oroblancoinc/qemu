#!/usr/bin/env node
// Boot the wasm build of qemu-system-riscv32 (esp32c3 machine) under Node.
//
//   node run-node.mjs --flash flash.bin --sd sd.img [--build DIR] [-- extra qemu args]
//
// The flash and SD images are copied into the in-memory Emscripten FS
// (writes are not persisted). Guest serial is on stdout; stdin is the
// guest serial input. --serial takes a QEMU -serial argument instead of the
// default JS-backed device (e.g. --serial stdio, --serial file:/dev/stdout).
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const opts = { build: path.resolve(here, '../../build-wasm'), flash: null, sd: null, rom: path.resolve(here, '../../pc-bios/esp32c3-rom.bin'), machine: 'esp32c3', serial: 'js', pcm: null };
let extra = [];
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === '--') { extra = argv.slice(i + 1); break; }
  const k = argv[i].replace(/^--/, '');
  if (!(k in opts)) { console.error(`unknown option ${argv[i]}`); process.exit(2); }
  opts[k] = argv[++i];
}
if (!opts.flash) { console.error('--flash is required'); process.exit(2); }

// Guest serial port <-> JS. A character device is registered in the Emscripten
// FS (which lives on this, the main, thread) and QEMU opens it as a "file"
// chardev for both directions. Unlike "-serial stdio", which goes through
// Emscripten's TTY layer (always "readable", synchronous host reads), the
// device only reports POLLIN when bytes are queued, so QEMU's main loop does
// not spin on it. A browser front end can use exactly the same device with
// xterm.js: call serialWrite() from term.onData() and term.write() in onOutput.
const SERIAL_DEV = '/dev/oro-serial';
const POLLIN = 0x1, POLLOUT = 0x4, EAGAIN = 6;
const serialIn = [];                       // queued Uint8Array chunks for the guest
function serialWrite(data) {               // JS -> guest UART
  serialIn.push(typeof data === 'string' ? new TextEncoder().encode(data) : data);
}
function registerSerial(m, onOutput) {
  const FS = m.FS;
  const dev = FS.makedev(64, 0);
  FS.registerDevice(dev, {
    read(stream, buffer, offset, length) {
      if (!serialIn.length) throw new FS.ErrnoError(EAGAIN);
      let n = 0;
      while (n < length && serialIn.length) {
        const chunk = serialIn[0];
        const take = Math.min(chunk.length, length - n);
        buffer.set(chunk.subarray(0, take), offset + n);
        n += take;
        if (take === chunk.length) serialIn.shift(); else serialIn[0] = chunk.subarray(take);
      }
      return n;
    },
    write(stream, buffer, offset, length) {
      onOutput(buffer.slice(offset, offset + length));
      return length;
    },
    poll() { return POLLOUT | (serialIn.length ? POLLIN : 0); },
  });
  FS.mkdev(SERIAL_DEV, dev);
}

const serialArgs = opts.serial === 'js'
  ? ['-chardev', `file,id=ser0,path=${SERIAL_DEV},input-path=${SERIAL_DEV}`, '-serial', 'chardev:ser0']
  : ['-serial', opts.serial];

// Optional I2S PCM capture (--pcm FILE): the I2S model writes the PCM it drains
// to a chardev; give it a JS-backed device the same way as the serial port.
const I2S_DEV = '/dev/oro-i2s';
const pcmArgs = opts.pcm
  ? ['-chardev', `file,id=i2s,path=${I2S_DEV}`, '-global', 'driver=esp32c3.i2s,property=chardev,value=i2s']
  : [];
function registerPcmSink(m, onPcm) {
  const dev = m.FS.makedev(64, 1);
  m.FS.registerDevice(dev, {
    write(stream, buffer, offset, length) { onPcm(buffer.slice(offset, offset + length)); return length; },
  });
  m.FS.mkdev(I2S_DEV, dev);
}

const qemuArgs = [
  '-M', opts.machine,
  '-L', '/pc-bios',
  '-drive', 'file=/flash.bin,if=mtd,format=raw',
  ...(opts.sd ? ['-drive', 'file=/sd.img,if=sd,index=1,format=raw'] : []),
  '-global', 'driver=timer.esp32c3.timg,property=wdt_disable,value=true',
  '-nographic', ...serialArgs, ...pcmArgs, '-monitor', 'none',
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
    if (opts.pcm) {
      const pcmFd = fs.openSync(opts.pcm, 'w');
      registerPcmSink(m, (bytes) => fs.writeSync(pcmFd, bytes));
    }
    if (opts.serial === 'js') {
      registerSerial(m, (bytes) => fs.writeSync(1, bytes));
      process.stdin.on('data', serialWrite);
    }
  }],
});
