// Test 4: Server Stop Close Connections
// Verify server.stop(true) closes active connections

console.log("Test 4: Server Stop Close Connections");

const TEST_PORT = 13004;
let clientClosed = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {},
    open(connection) {
      console.log("  Server: Client connected");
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
        console.log("  Client: Connected");

        // Stop server with closeActiveConnections = true
        setTimeout(() => {
          server.stop(true);
          console.log("  Server: stop(true) called");
        }, 50);
      },
      close(connection) {
        clientClosed = true;
        console.log("  Client: Connection closed");
        console.log("✓ PASSED: Connection closed after server.stop(true)");
      },
      end(connection) {
        console.log("  Client: Connection ended (EOF)");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!clientClosed) {
    console.log("✗ FAILED: Client connection was not closed");
  }
}, 1000);
