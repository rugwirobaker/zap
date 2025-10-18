// Test 31: Multiple Connections Independent
// Verify multiple connections maintain independent state

console.log("Test 31: Multiple Connections Independent");

const TEST_PORT = 13031;
const NUM_CONNECTIONS = 3;
let responsesReceived = {};

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      const decoder = new TextDecoder();
      const msg = decoder.decode(buffer);

      console.log("  Server: Received:", msg);

      // Echo back with prefix
      connection.write("echo:" + msg);
    }
  }
});

setTimeout(() => {
  // Create multiple independent connections
  for (let i = 0; i < NUM_CONNECTIONS; i++) {
    const clientId = i + 1;
    const message = `client${clientId}`;

    Zap.connect({
      hostname: "127.0.0.1",
      port: TEST_PORT,
      socket: {
        data(connection, buffer) {
          const decoder = new TextDecoder();
          const response = decoder.decode(buffer);

          console.log("  Client", clientId, "received:", response);

          // Verify we got our own echo back
          if (response === `echo:${message}`) {
            responsesReceived[clientId] = true;
          } else {
            console.log("✗ Client", clientId, "got wrong response:", response);
            responsesReceived[clientId] = false;
          }

          connection.close();
        },
        open(connection) {
          console.log("  Client", clientId, "connected, sending:", message);
          connection.write(message);
        }
      }
    });
  }
}, 100);

setTimeout(() => {
  let allCorrect = true;
  let receivedCount = 0;

  for (let i = 1; i <= NUM_CONNECTIONS; i++) {
    if (responsesReceived[i] === true) {
      receivedCount++;
    } else if (responsesReceived[i] === false) {
      allCorrect = false;
    }
  }

  if (receivedCount === NUM_CONNECTIONS && allCorrect) {
    console.log("✓ PASSED: All", NUM_CONNECTIONS, "connections independent");
  } else {
    console.log("✗ FAILED:", receivedCount, "of", NUM_CONNECTIONS, "received correct responses");
  }

  server.stop();
}, 1500);
