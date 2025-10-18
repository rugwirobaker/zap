// Test 32: Connection Data Property
// Verify connection.data property can be get/set

console.log("Test 32: Connection Data Property");

const TEST_PORT = 13032;
let dataPropertyWorks = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      // Set custom data
      connection.data = { requestCount: 1, userId: 123 };

      // Read it back
      if (connection.data.userId === 123) {
        console.log("  Server: connection.data property works");
        dataPropertyWorks = true;
      }

      connection.close();
    },
    open(connection) {
      // Initially undefined
      console.log("  Server: Initial connection.data:", connection.data);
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
        // Client can also use connection.data
        connection.data = "client-specific-data";
        connection.write("test");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (dataPropertyWorks) {
    console.log("✓ PASSED: connection.data property works");
  } else {
    console.log("✗ FAILED: connection.data property did not work");
  }
  server.stop();
}, 500);
