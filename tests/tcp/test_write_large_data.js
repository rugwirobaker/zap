// Test 19: Write Large Data
// Verify writing 128KB (larger than 64KB read buffer)

console.log("Test 19: Write Large Data");

const TEST_PORT = 13019;
const DATA_SIZE = 128 * 1024; // 128KB
let totalReceived = 0;
let receivedChunks = 0;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      receivedChunks++;
      totalReceived += buffer.byteLength;

      console.log("  Server: Chunk", receivedChunks, "-", buffer.byteLength, "bytes (total:", totalReceived, ")");

      // Check if we've received all data
      if (totalReceived >= DATA_SIZE) {
        if (totalReceived === DATA_SIZE) {
          console.log("✓ PASSED: Large data received correctly (", receivedChunks, "chunks)");
        } else {
          console.log("✗ FAILED: Received", totalReceived, "bytes, expected", DATA_SIZE);
        }
        connection.close();
      }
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
        // Create large ArrayBuffer
        const arrayBuffer = new ArrayBuffer(DATA_SIZE);
        const view = new Uint8Array(arrayBuffer);

        // Fill with pattern
        for (let i = 0; i < DATA_SIZE; i++) {
          view[i] = i % 256;
        }

        const bytesWritten = connection.write(arrayBuffer);
        console.log("  Client: Wrote", bytesWritten, "bytes (", DATA_SIZE / 1024, "KB)");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (totalReceived !== DATA_SIZE) {
    console.log("✗ FAILED: Incomplete transfer -", totalReceived, "of", DATA_SIZE, "bytes");
  }
  server.stop();
}, 2000);
