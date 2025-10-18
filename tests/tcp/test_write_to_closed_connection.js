// Test 22: Write To Closed Connection
// Verify writing to closed connection is handled

console.log("Test 22: Write To Closed Connection");

const TEST_PORT = 13022;
let connectionClosed = false;
let writeAfterCloseHandled = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {}
  }
});

setTimeout(() => {
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {},
      open(connection) {
        console.log("  Client: Connected");

        // Close connection
        connection.close();
        connectionClosed = true;
        console.log("  Client: Connection closed");

        // Try to write after close
        setTimeout(() => {
          try {
            const result = connection.write("test");
            console.log("  Client: write() after close returned", result);
            writeAfterCloseHandled = true;
            // Note: May succeed (buffered) or fail - either is acceptable
          } catch (err) {
            console.log("  Client: write() after close threw:", err);
            writeAfterCloseHandled = true;
          }
        }, 100);
      },
      error(connection, error) {
        console.log("  Client: Error handler called:", error);
      }
    }
  });
}, 100);

setTimeout(() => {
  if (connectionClosed && writeAfterCloseHandled) {
    console.log("✓ PASSED: Write to closed connection handled");
  } else {
    console.log("✗ FAILED: Test incomplete - closed:", connectionClosed, ", writeHandled:", writeAfterCloseHandled);
  }
  server.stop();
}, 1000);
