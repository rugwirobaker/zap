// Test 29: Concurrent Bidirectional
// Verify both sides can write simultaneously

console.log("Test 29: Concurrent Bidirectional");

const TEST_PORT = 13029;
let clientReceived = false;
let serverReceived = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      const decoder = new TextDecoder();
      const msg = decoder.decode(buffer);
      console.log("  Server: Received:", msg);

      if (msg === "client-msg") {
        serverReceived = true;
      }
    },
    open(connection) {
      console.log("  Server: Client connected, sending message");
      // Server sends immediately on connection
      connection.write("server-msg");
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
        console.log("  Client: Received:", msg);

        if (msg === "server-msg") {
          clientReceived = true;
        }
      },
      open(connection) {
        console.log("  Client: Connected, sending message");
        // Client also sends immediately
        connection.write("client-msg");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (clientReceived && serverReceived) {
    console.log("✓ PASSED: Bidirectional communication works");
  } else {
    console.log("✗ FAILED: clientReceived =", clientReceived, ", serverReceived =", serverReceived);
  }
  server.stop();
}, 1000);
