// Test: server.stop() should exit event loop immediately

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: 8889,
  socket: {
    data(connection, data) {
      console.log("Received data");
    },
  },
});

console.log(`Server listening on ${server.hostname}:${server.port}`);

// Stop the server immediately
setTimeout(() => {
  console.log("Stopping server...");
  server.stop();
  console.log("Server stopped - event loop should exit now");
}, 100);

console.log("Event loop started");
