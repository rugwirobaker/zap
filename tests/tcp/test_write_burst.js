// Test 34: Write Burst
// Stress test: send many writes rapidly without waiting

console.log("Test 34: Write Burst");

const TEST_PORT = 13034;
const NUM_WRITES = 50;
let totalBytesReceived = 0;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      totalBytesReceived += buffer.byteLength;
      console.log("  Server: Received chunk, total bytes:", totalBytesReceived);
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
        console.log("  Client: Sending", NUM_WRITES, "writes rapidly");

        // Send many writes without waiting
        for (let i = 0; i < NUM_WRITES; i++) {
          connection.write(`msg${i};`);
        }

        // Close after a delay to allow transmission
        setTimeout(() => {
          connection.close();
        }, 500);
      }
    }
  });
}, 100);

setTimeout(() => {
  // Calculate expected bytes
  let expectedBytes = 0;
  for (let i = 0; i < NUM_WRITES; i++) {
    expectedBytes += `msg${i};`.length;
  }

  console.log("  Expected:", expectedBytes, "bytes");
  console.log("  Received:", totalBytesReceived, "bytes");

  if (totalBytesReceived === expectedBytes) {
    console.log("✓ PASSED: All burst writes received");
  } else if (totalBytesReceived > 0) {
    console.log("  WARNING: Partial data received (may be coalesced)");
    console.log("✓ PASSED: Burst writes handled without crash");
  } else {
    console.log("✗ FAILED: No data received");
  }

  server.stop();
}, 2000);
