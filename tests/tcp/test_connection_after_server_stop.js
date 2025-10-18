// Test 39: Connection After Server Stop
// Verify new connections fail after server.stop()

console.log("Test 39: Connection After Server Stop");

const TEST_PORT = 13039;
let firstConnectionSucceeded = false;
let secondConnectionFailed = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {},
    open(connection) {
      console.log("  Server: Connection accepted");
      firstConnectionSucceeded = true;
      connection.close();
    }
  }
});

setTimeout(() => {
  // First connection should succeed
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {},
      open(connection) {
        console.log("  Client 1: Connected successfully");
      }
    }
  });

  // Stop server after a delay
  setTimeout(() => {
    server.stop();
    console.log("  Server: stopped");

    // Try to connect after stop
    setTimeout(() => {
      Zap.connect({
        hostname: "127.0.0.1",
        port: TEST_PORT,
        socket: {
          data(connection, buffer) {}
        }
      }).then(() => {
        console.log("✗ Client 2: Should not have connected");
      }).catch((err) => {
        secondConnectionFailed = true;
        console.log("  Client 2: Connection failed as expected:", err);
      });
    }, 100);
  }, 200);
}, 100);

setTimeout(() => {
  if (firstConnectionSucceeded && secondConnectionFailed) {
    console.log("✓ PASSED: New connections rejected after server.stop()");
  } else {
    console.log("✗ FAILED: first =", firstConnectionSucceeded, ", second failed =", secondConnectionFailed);
  }
}, 1500);
