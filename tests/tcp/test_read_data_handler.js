// Test 23: Read Data Handler
// Verify data handler receives correct ArrayBuffer data

console.log("Test 23: Read Data Handler");

const TEST_PORT = 13023;
let dataHandlerCalled = false;
let receivedCorrectData = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      dataHandlerCalled = true;

      // Verify it's an ArrayBuffer
      if (!(buffer instanceof ArrayBuffer)) {
        console.log("✗ FAILED: buffer is not an ArrayBuffer, type:", typeof buffer);
        connection.close();
        return;
      }

      const decoder = new TextDecoder();
      const msg = decoder.decode(buffer);

      console.log("  Server: data handler received ArrayBuffer with", buffer.byteLength, "bytes");
      console.log("  Server: Message:", msg);

      if (msg === "test message") {
        receivedCorrectData = true;
        console.log("✓ PASSED: Data handler received correct data");
      } else {
        console.log("✗ FAILED: Unexpected message:", msg);
      }

      connection.close();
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
        connection.write("test message");
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!dataHandlerCalled) {
    console.log("✗ FAILED: Data handler was not called");
  } else if (!receivedCorrectData) {
    console.log("✗ FAILED: Data handler called but data incorrect");
  }
  server.stop();
}, 500);
