// Test 28: Echo Server
// Verify bidirectional communication: client writes, server echoes, client receives

console.log("Test 28: Echo Server");

const TEST_PORT = 13028;
let clientReceived = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      // Echo back exactly what was received
      const decoder = new TextDecoder();
      const msg = decoder.decode(buffer);
      console.log("  Server: Echoing:", msg);
      connection.write(buffer);
    }
  }
});

setTimeout(() => {
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {
        const decoder = new TextDecoder();
        const msg = decoder.decode(buffer);

        console.log("  Client: Received echo:", msg);

        if (msg === "hello") {
          clientReceived = true;
          console.log("✓ PASSED: Echo server works correctly");
        } else {
          console.log("✗ FAILED: Expected 'hello', got:", msg);
        }

        connection.close();
      },
      open(connection) {
        console.log("  Client: Sending 'hello'");
        connection.write("hello");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!clientReceived) {
    console.log("✗ FAILED: Client did not receive echo");
  }
  server.stop();
}, 1000);
