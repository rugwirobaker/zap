// Test: Runtime.deinit() should cleanup servers even if close() is not called

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: 8891,
  socket: {
    data(connection, data) {
      console.log("Received:", new TextDecoder().decode(data));
    },
    open(connection) {
      console.log("Connection opened");
    },
    close(connection) {
      console.log("Connection closed");
    },
  },
});

console.log(`Server listening on ${server.hostname}:${server.port}`);

// Call server.stop() but NOT server.close()
// This should leave the server context allocated
setTimeout(() => {
  console.log("Stopping server (without close)...");
  server.stop();
  console.log("Server stopped. Exiting in 100ms...");

  // Exit after a delay to let the event loop clean up
  setTimeout(() => {
    console.log("Test complete - Runtime.deinit() should cleanup the server");
  }, 100);
}, 100);

console.log("Test started");
