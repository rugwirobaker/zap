// Test 33: Rapid Connect/Disconnect
// Stress test: rapidly open and close connections

console.log("Test 33: Rapid Connect/Disconnect");

const TEST_PORT = 13033;
const NUM_RAPID_CONNECTIONS = 10;
let connectCount = 0;
let closeCount = 0;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {},
    open(connection) {
      connectCount++;
      console.log("  Server: Connection", connectCount);
    },
    close(connection) {
      closeCount++;
    }
  }
});

setTimeout(() => {
  // Rapidly create connections
  for (let i = 0; i < NUM_RAPID_CONNECTIONS; i++) {
    setTimeout(() => {
      Zap.connect({
        hostname: "127.0.0.1",
        port: TEST_PORT,
        socket: {
          data(connection, buffer) {},
          open(connection) {
            // Close immediately
            connection.close();
          }
        }
      });
    }, i * 10); // Stagger by 10ms
  }
}, 100);

setTimeout(() => {
  console.log("  Total connections:", connectCount);
  console.log("  Total closes:", closeCount);

  if (connectCount === NUM_RAPID_CONNECTIONS) {
    console.log("✓ PASSED: Rapid connections handled (", connectCount, "connections)");
  } else {
    console.log("✗ FAILED: Expected", NUM_RAPID_CONNECTIONS, "connections, got", connectCount);
  }

  server.stop();
}, 2000);
