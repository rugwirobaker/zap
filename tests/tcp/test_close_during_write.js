// Test 35: Close During Write
// Edge case: close connection while data is being sent

console.log("Test 35: Close During Write");

const TEST_PORT = 13035;
let testCompleted = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      console.log("  Server: Received", buffer.byteLength, "bytes");
    },
    close(connection) {
      console.log("  Server: Connection closed");
    },
    error(connection, error) {
      console.log("  Server: Error:", error);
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
        // Start writing large data
        const largeData = new ArrayBuffer(64 * 1024); // 64KB

        connection.write(largeData);

        // Close immediately without waiting for write to complete
        connection.close();

        testCompleted = true;
        console.log("  Client: Closed during write");
      },
      error(connection, error) {
        console.log("  Client: Error:", error);
      }
    }
  });
}, 100);

setTimeout(() => {
  if (testCompleted) {
    console.log("✓ PASSED: Close during write handled without crash");
  } else {
    console.log("✗ FAILED: Test did not complete");
  }
  server.stop();
}, 1000);
