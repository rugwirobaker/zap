// Test 16: Write String
// Verify write() with string returns correct byte count

console.log("Test 16: Write String");

const TEST_PORT = 13016;
let serverReceived = false;
let bytesWritten = 0;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      serverReceived = true;
      const decoder = new TextDecoder();
      const msg = decoder.decode(buffer);

      if (msg === "Hello, World!") {
        console.log("  Server: Received correct string");
        console.log("✓ PASSED: String write succeeded");
      } else {
        console.log("✗ FAILED: Received unexpected data:", msg);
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
        // Write string and capture return value
        const message = "Hello, World!";
        bytesWritten = connection.write(message);

        console.log("  Client: write() returned", bytesWritten, "bytes");

        if (bytesWritten !== message.length) {
          console.log("✗ WARNING: Expected", message.length, "bytes but got", bytesWritten);
        }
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
