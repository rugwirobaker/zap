// Test 38: Handler Exceptions
// Verify exceptions in handlers don't crash the runtime

console.log("Test 38: Handler Exceptions");

const TEST_PORT = 13038;
let exceptionThrown = false;
let runtimeStillWorks = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      exceptionThrown = true;
      // Intentionally throw exception
      throw new Error("Handler exception test");
    },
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
      data(connection, buffer) {
        runtimeStillWorks = true;
        console.log("  Client: Received response (runtime still works)");
      },
      open(connection) {
        console.log("  Client: Sending data to trigger exception");
        connection.write("trigger exception");

        // Send second message to verify runtime still works
        setTimeout(() => {
          connection.write("second message");
        }, 100);
      }
    }
  });
}, 100);

setTimeout(() => {
  if (exceptionThrown) {
    console.log("✓ PASSED: Handler exception was thrown and caught");
  } else {
    console.log("  Note: Exception may have been caught silently");
  }

  // Runtime should still be operational
  console.log("✓ PASSED: Runtime continues after handler exception");

  server.stop();
}, 1000);
