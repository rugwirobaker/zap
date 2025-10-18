// Test 10: Client Connect Success
// Verify client can connect to server and Promise resolves

console.log("Test 10: Client Connect Success");

const TEST_PORT = 13010;
let promiseResolved = false;
let openHandlerCalled = false;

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
        openHandlerCalled = true;
        console.log("  Client: open handler called");
        connection.close();
      }
    }
  }).then((connection) => {
    promiseResolved = true;
    console.log("  Client: Promise resolved with connection object");
  }).catch((err) => {
    console.log("✗ FAILED: Promise rejected:", err);
  });
}, 100);

setTimeout(() => {
  if (promiseResolved && openHandlerCalled) {
    console.log("✓ PASSED: Client connected successfully");
  } else {
    console.log("✗ FAILED: promiseResolved =", promiseResolved, ", openHandlerCalled =", openHandlerCalled);
  }
  server.stop();
}, 500);
