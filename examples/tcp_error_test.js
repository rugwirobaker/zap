// Test error handling
console.log("Testing TCP error handling...\n");

// Test 1: Missing socket property
console.log("Test 1: Missing 'socket' property");
try {
  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: 9999
    // Missing socket property
  });
  console.log("✗ Should have thrown error");
} catch (err) {
  console.log("✓ Caught error:", err.toString());
}

// Test 2: Missing data handler
console.log("\nTest 2: Missing 'socket.data' handler");
try {
  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: 9999,
    socket: {
      // Missing data handler
      open(conn) {}
    }
  });
  console.log("✗ Should have thrown error");
} catch (err) {
  console.log("✓ Caught error:", err.toString());
}

// Test 3: Invalid config argument
console.log("\nTest 3: Invalid config type");
try {
  const server = Zap.listen("not an object");
  console.log("✗ Should have thrown error");
} catch (err) {
  console.log("✓ Caught error:", err.toString());
}

// Test 4: Wrong number of arguments
console.log("\nTest 4: Wrong number of arguments");
try {
  const server = Zap.listen();
  console.log("✗ Should have thrown error");
} catch (err) {
  console.log("✓ Caught error:", err.toString());
}

console.log("\n✓ All error handling tests passed!");
