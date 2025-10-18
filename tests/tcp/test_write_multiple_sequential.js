// Test 18: Write Multiple Sequential
// Verify multiple writes arrive in order

console.log("Test 18: Write Multiple Sequential");

const TEST_PORT = 13018;
let receivedMessages = [];

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      const decoder = new TextDecoder();
      const msg = decoder.decode(buffer);
      receivedMessages.push(msg);

      console.log("  Server: Received chunk", receivedMessages.length, ":", msg);

      // Check if we received all 3 messages
      if (receivedMessages.length === 3) {
        // Verify order
        if (receivedMessages[0] === "first" &&
            receivedMessages[1] === "second" &&
            receivedMessages[2] === "third") {
          console.log("✓ PASSED: All writes received in correct order");
        } else {
          console.log("✗ FAILED: Messages out of order:", receivedMessages);
        }
        connection.close();
      }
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
        // Write 3 messages sequentially
        connection.write("first");
        connection.write("second");
        connection.write("third");
        console.log("  Client: Wrote 3 sequential messages");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (receivedMessages.length !== 3) {
    console.log("✗ FAILED: Expected 3 messages, got", receivedMessages.length);
  }
  server.stop();
}, 1000);
