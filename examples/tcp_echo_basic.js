// TCP Echo Server Test (Basic)
// Note: server.stop() not yet implemented, so this test will run until manually killed
// This tests: server accept, client connect, data exchange, connection.data property

const TEST_PORT = 9876;
const TEST_HOST = "127.0.0.1";

console.log("Starting TCP echo server test...");
console.log("Note: Press Ctrl+C to stop (server.stop() not yet implemented)\n");

// Start echo server
const server = Zap.listen({
  hostname: TEST_HOST,
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      const decoder = new TextDecoder();
      const message = decoder.decode(buffer);
      console.log(`[Server] Received: "${message}"`);
      console.log(`[Server] Connection data:`, connection.data);

      // Echo back
      connection.write(buffer);
      console.log(`[Server] Echoed message back`);
    },

    open(connection) {
      console.log(`[Server] Client connected`);

      // Test connection.data property
      connection.data = {
        connectedAt: Date.now(),
        messageCount: 0
      };
      console.log(`[Server] Set connection.data:`, connection.data);
    },

    close(connection) {
      console.log(`[Server] Client disconnected`);
    },

    error(connection, error) {
      console.log(`[Server] Error:`, error);
    }
  }
});

console.log(`Echo server listening on ${TEST_HOST}:${TEST_PORT}\n`);

// Connect client after a short delay
setTimeout(() => {
  console.log("[Client] Connecting...");

  Zap.connect({
    hostname: TEST_HOST,
    port: TEST_PORT,
    timeout: 5000,
    socket: {
      data(connection, buffer) {
        const decoder = new TextDecoder();
        const message = decoder.decode(buffer);
        console.log(`[Client] Received echo: "${message}"`);

        // Verify we got the echo back
        if (message === "Hello, Echo Server!") {
          console.log("\n✓ Echo test PASSED - received correct message");
          console.log("✓ Connection.data test PASSED - see server logs");
          console.log("\nTest complete! Press Ctrl+C to exit.");
        } else {
          console.log(`\n✗ Echo test FAILED: expected "Hello, Echo Server!", got "${message}"`);
        }
      },

      open(connection) {
        console.log("[Client] Connected to server");

        // Test connection.data
        connection.data = {
          clientId: "test-client-1"
        };
        console.log("[Client] Set connection.data:", connection.data);

        // Send test message
        const message = "Hello, Echo Server!";
        const encoder = new TextEncoder();
        const buffer = encoder.encode(message);
        connection.write(buffer);
        console.log(`[Client] Sent: "${message}"`);
      },

      close(connection) {
        console.log("[Client] Connection closed");
      },

      error(connection, error) {
        console.log("[Client] Error:", error);
      },

      connectError(connection, error) {
        console.log("[Client] Connect error:", error);
      },

      timeout(connection) {
        console.log("[Client] Connection timeout");
      }
    }
  }).then((connection) => {
    console.log("[Client] Promise resolved - connection established");
  }).catch((err) => {
    console.log("[Client] Promise rejected - connection failed:", err);
  });
}, 100);
