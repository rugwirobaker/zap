// Test 30: Request Response
// Verify request-response pattern works correctly

console.log("Test 30: Request Response");

const TEST_PORT = 13030;
let responseReceived = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      const decoder = new TextDecoder();
      const request = decoder.decode(buffer);

      console.log("  Server: Received request:", request);

      // Process request and send response
      if (request === "GET /status") {
        connection.write("200 OK");
      } else {
        connection.write("404 Not Found");
      }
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
        const response = decoder.decode(buffer);

        console.log("  Client: Received response:", response);

        if (response === "200 OK") {
          responseReceived = true;
          console.log("✓ PASSED: Request-response pattern works");
        } else {
          console.log("✗ FAILED: Unexpected response:", response);
        }

        connection.close();
      },
      open(connection) {
        console.log("  Client: Sending request");
        connection.write("GET /status");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!responseReceived) {
    console.log("✗ FAILED: Response not received");
  }
  server.stop();
}, 1000);
