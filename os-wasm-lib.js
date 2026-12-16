// SPDX-License-Identifier: MIT
//
// Emscripten JS library overrides for the QEMU wasm build.
//
// Emscripten 5's poll() is an "async" proxied call that waits on the browser
// main thread. With -sASYNCIFY and pthreads it throws ("rtn.then is not a
// function") when called from a worker, which is where QEMU runs under
// PROXY_TO_PTHREAD. QEMU's main loop only ever needs a readiness snapshot (it
// does its own waiting, see util/main-loop.c), so replace it with the
// synchronous implementation: report what is ready now and return.
addToLibrary({
  __syscall_poll__proxy: 'sync',
  __syscall_poll__async: false,
  __syscall_poll: (fds, nfds, timeout) => {
    var count = 0;
    for (var i = 0; i < nfds; i++) {
      var pollfd = fds + {{{ C_STRUCTS.pollfd.__size__ }}} * i;
      var fd = {{{ makeGetValue('pollfd', C_STRUCTS.pollfd.fd, 'i32') }}};
      var events = {{{ makeGetValue('pollfd', C_STRUCTS.pollfd.events, 'i16') }}};
      var flags = {{{ cDefs.POLLNVAL }}};
      var stream = FS.getStream(fd);
      if (stream) {
        flags = stream.stream_ops.poll
          ? stream.stream_ops.poll(stream, -1)
          : {{{ cDefs.POLLIN | cDefs.POLLOUT }}};
      }
      flags &= events | {{{ cDefs.POLLERR }}} | {{{ cDefs.POLLHUP }}};
      if (flags) count++;
      {{{ makeSetValue('pollfd', C_STRUCTS.pollfd.revents, 'flags', 'i16') }}};
    }
    return count;
  },
});
