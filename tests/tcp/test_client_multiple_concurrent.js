// Test 15: Multiple Concurrent Clients
// Verify server can handle multiple simultaneous connections

console.log("Test 15: Multiple Concurrent Clients");

const TEST_PORT = 13015;
const NUM_CLIENTS = 5;
let connectedCount = 0;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      // Echo back
      connection.write(buffer);
    },
    open(connection) {
      console.log("  Server: Client", connectedCount + 1, "connected");
    }
  }
});

setTimeout(() => {
  // Connect multiple clients simultaneously
  for (let i = 0; i < NUM_CLIENTS; i++) {
    const clientId = i + 1;

    Zap.connect({
      hostname: "127.0.0.1",
      port: TEST_PORT,
      socket: {
        data(connection, buffer) {
          const decoder = new TextDecoder();
          const msg = decoder.decode(buffer);

          if (msg === `client${clientId}`) {
            console.log("  Client", clientId, "received correct echo");
            connection.close();
          } else {
            console.log("✗ Client", clientId, "received wrong data:", msg);
          }
        },
        open(connection) {
          connectedCount++;
          console.log("  Client", clientId, "connected");

          // Send unique message
          connection.write(`client${clientId}`);
        }
      }
    });
  }
}, 100);

setTimeout(() => {
  if (connectedCount === NUM_CLIENTS) {
    console.log("✓ PASSED: All", NUM_CLIENTS, "clients connected");
  } else {
    console.log("✗ FAILED: Only", connectedCount, "of", NUM_CLIENTS, "clients connected");
  }
  server.stop();
}, 1000);
