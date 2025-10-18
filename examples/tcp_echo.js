// TCP Echo Server Test
// Tests basic TCP server functionality: accept connections, echo data back

const TEST_PORT = 9876;
const TEST_HOST = "127.0.0.1";

console.log("Starting TCP echo server test...");

// Track test state
let serverReceived = false;
let clientReceived = false;

// Start echo server
const server = Zap.listen({
  hostname: TEST_HOST,
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      const decoder = new TextDecoder();
      const message = decoder.decode(buffer);
      console.log(`Server received: "${message}"`);
      serverReceived = true;

      // Echo back
      connection.write(buffer);
    },

    open(connection) {
      console.log("Server: Client connected");
    },

    close(connection) {
      console.log("Server: Client disconnected");
    },

    error(connection, error) {
      console.log("Server error:", error);
    }
  }
});

console.log(`Echo server listening on ${TEST_HOST}:${TEST_PORT}`);

// Connect client after a short delay
setTimeout(() => {
  console.log("Connecting client...");

  Zap.connect({
    hostname: TEST_HOST,
    port: TEST_PORT,
    timeout: 5000,
    socket: {
      data(connection, buffer) {
        const decoder = new TextDecoder();
        const message = decoder.decode(buffer);
        console.log(`Client received echo: "${message}"`);
        clientReceived = true;

        // Verify we got the echo back
        if (message === "Hello, Echo Server!") {
          console.log("✓ Echo test PASSED");
        } else {
          console.log("✗ Echo test FAILED: unexpected message");
        }

        // Stop server
        server.stop();
      },

      open(connection) {
        console.log("Client: Connected to server");

        // Send test message
        const message = "Hello, Echo Server!";
        const encoder = new TextEncoder();
        const buffer = encoder.encode(message);
        connection.write(buffer);
        console.log(`Client sent: "${message}"`);
      },

      close(connection) {
        console.log("Client: Connection closed");
      },

      error(connection, error) {
        console.log("Client error:", error);
      },

      connectError(connection, error) {
        console.log("Client connect error:", error);
      },

      timeout(connection) {
        console.log("Client connection timeout");
      }
    }
  }).then((connection) => {
    console.log("Client: Connection established via Promise");
  }).catch((err) => {
    console.log("Client: Connection failed:", err);
  });
}, 100);

// Verify test completed after event loop finishes
setTimeout(() => {
  console.log("\nTest Summary:");
  console.log("  Server received data:", serverReceived);
  console.log("  Client received echo:", clientReceived);

  if (serverReceived && clientReceived) {
    console.log("\n✓ All tests PASSED");
  } else {
    console.log("\n✗ Some tests FAILED");
  }
}, 1000);
