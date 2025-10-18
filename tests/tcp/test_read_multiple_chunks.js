// Test 24: Read Multiple Chunks
// Verify data handler is called multiple times for multiple writes

console.log("Test 24: Read Multiple Chunks");

const TEST_PORT = 13024;
let receivedChunks = 0;
const expectedChunks = 3;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      receivedChunks++;
      const decoder = new TextDecoder();
      const msg = decoder.decode(buffer);

      console.log("  Server: Chunk", receivedChunks, ":", msg);

      if (receivedChunks === expectedChunks) {
        console.log("✓ PASSED: Received all", expectedChunks, "chunks");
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
        // Send 3 separate chunks with delays
        connection.write("chunk1");

        setTimeout(() => {
          connection.write("chunk2");
        }, 50);

        setTimeout(() => {
          connection.write("chunk3");
        }, 100);
      }
    }
  });
}, 100);

setTimeout(() => {
  if (receivedChunks !== expectedChunks) {
    console.log("✗ FAILED: Expected", expectedChunks, "chunks, got", receivedChunks);
  }
  server.stop();
}, 1000);
