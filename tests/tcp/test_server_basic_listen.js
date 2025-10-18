// Test 1: Server Basic Listen
// Verify server can be created and exposes correct properties

console.log("Test 1: Server Basic Listen");

const TEST_PORT = 13001;
const TEST_HOST = "127.0.0.1";

try {
  const server = Zap.listen({
    hostname: TEST_HOST,
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {
        // Required handler
      }
    }
  });

  // Verify server properties
  if (server.port !== TEST_PORT) {
    console.log("✗ FAILED: Expected port", TEST_PORT, "but got", server.port);
  } else if (server.hostname !== TEST_HOST) {
    console.log("✗ FAILED: Expected hostname", TEST_HOST, "but got", server.hostname);
  } else if (typeof server.stop !== "function") {
    console.log("✗ FAILED: server.stop is not a function");
  } else if (typeof server.unref !== "function") {
    console.log("✗ FAILED: server.unref is not a function");
  } else {
    console.log("✓ PASSED: Server properties verified");
  }

  // Cleanup
  server.stop();

} catch (err) {
  console.log("✗ FAILED: Exception thrown:", err);
}
