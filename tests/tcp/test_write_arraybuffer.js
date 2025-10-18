// Test 17: Write ArrayBuffer
// Verify write() works with ArrayBuffer

console.log("Test 17: Write ArrayBuffer");

const TEST_PORT = 13017;
let serverReceived = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      serverReceived = true;
      const view = new Uint8Array(buffer);

      // Verify data is correct sequence
      let correct = true;
      for (let i = 0; i < view.length; i++) {
        if (view[i] !== i % 256) {
          correct = false;
          break;
        }
      }

      if (correct) {
        console.log("  Server: Received correct ArrayBuffer data");
        console.log("✓ PASSED: ArrayBuffer write succeeded");
      } else {
        console.log("✗ FAILED: ArrayBuffer data corrupted");
      }

      connection.close();
    }
  }
});

setTimeout(() => {
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {},
      open(connection) {
        // Create ArrayBuffer with pattern
        const size = 256;
        const arrayBuffer = new ArrayBuffer(size);
        const view = new Uint8Array(arrayBuffer);

        for (let i = 0; i < size; i++) {
          view[i] = i % 256;
        }

        const bytesWritten = connection.write(arrayBuffer);
        console.log("  Client: Wrote", bytesWritten, "bytes from ArrayBuffer");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!serverReceived) {
    console.log("✗ FAILED: Server did not receive data");
  }
  server.stop();
}, 500);
