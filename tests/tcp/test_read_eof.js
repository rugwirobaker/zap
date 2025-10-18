// Test 25: Read EOF
// Verify close/end handler fires when client closes connection

console.log("Test 25: Read EOF");

const TEST_PORT = 13025;
let serverCloseHandlerCalled = false;
let clientEndHandlerCalled = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {},
    open(connection) {
      console.log("  Server: Client connected");
    },
    close(connection) {
      serverCloseHandlerCalled = true;
      console.log("  Server: close handler called");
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

        // Close immediately to trigger EOF
        setTimeout(() => {
          connection.close();
          console.log("  Client: Closed connection");
        }, 100);
      },
      end(connection) {
        clientEndHandlerCalled = true;
        console.log("  Client: end handler called");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (serverCloseHandlerCalled) {
    console.log("✓ PASSED: EOF handled correctly (server close handler called)");
  } else {
    console.log("✗ FAILED: Server close handler not called");
  }
  server.stop();
}, 1000);
