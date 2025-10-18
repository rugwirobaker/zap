// Test 21: Write Invalid Argument
// Verify write() rejects invalid arguments

console.log("Test 21: Write Invalid Argument");

const TEST_PORT = 13021;
let testsPassed = 0;
let testsTotal = 0;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {}
  }
});

setTimeout(() => {
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {},
      open(connection) {
        // Test 1: No arguments
        testsTotal++;
        try {
          connection.write();
          console.log("✗ write() with no args should have thrown");
        } catch (err) {
          console.log("  write() with no args correctly rejected");
          testsPassed++;
        }

        // Test 2: Number argument
        testsTotal++;
        try {
          connection.write(42);
          console.log("✗ write(number) should have thrown");
        } catch (err) {
          console.log("  write(number) correctly rejected");
          testsPassed++;
        }

        // Test 3: Plain object
        testsTotal++;
        try {
          connection.write({ foo: "bar" });
          console.log("✗ write(object) should have thrown");
        } catch (err) {
          console.log("  write(object) correctly rejected");
          testsPassed++;
        }

        // Test 4: null
        testsTotal++;
        try {
          connection.write(null);
          console.log("✗ write(null) should have thrown");
        } catch (err) {
          console.log("  write(null) correctly rejected");
          testsPassed++;
        }

        setTimeout(() => {
          if (testsPassed === testsTotal) {
            console.log("✓ PASSED: All invalid arguments rejected (", testsPassed, "/", testsTotal, ")");
          } else {
            console.log("✗ FAILED:", testsPassed, "of", testsTotal, "tests passed");
          }
          connection.close();
        }, 100);
      }
    }
  });
}, 100);

setTimeout(() => {
  server.stop();
}, 1000);
