// Test 3: Server Stop With Active Connections
// Verify server.stop() doesn't close active connections (default behavior)

console.log("Test 3: Server Stop With Active Connections");

const TEST_PORT = 13003;
let clientConnected = false;
let clientDataReceived = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      // Echo back
      connection.write(buffer);
    },
    open(connection) {
      console.log("  Server: Client connected");
    },
    close(connection) {
      console.log("  Server: Client closed");
    }
  }
});

setTimeout(() => {
  // Connect client
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {
        clientDataReceived = true;
        const decoder = new TextDecoder();
        const msg = decoder.decode(buffer);

        if (msg === "test") {
          console.log("  Client: Received echo after server.stop()");
          console.log("✓ PASSED: Connection remains active after server.stop()");
        } else {
          console.log("✗ FAILED: Unexpected message:", msg);
        }

        connection.close();
      },
      open(connection) {
        clientConnected = true;
        console.log("  Client: Connected");

        // Stop server immediately (while connection is active)
        server.stop();
        console.log("  Server: stop() called with active connection");

        // Send data AFTER stop - connection should still work
        setTimeout(() => {
          connection.write("test");
        }, 50);
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!clientDataReceived) {
    console.log("✗ FAILED: Client did not receive echo");
  }
}, 1000);
