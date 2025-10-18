// TCP Debug Test
console.log("Step 1: Script started");

try {
  console.log("Step 2: About to call Zap.listen()");

  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: 9876,
    socket: {
      data(connection, buffer) {
        console.log("Server: data callback");
      }
    }
  });

  console.log("Step 3: Zap.listen() returned:", server);
  console.log("Step 4: Server type:", typeof server);

} catch (err) {
  console.log("ERROR caught:", err);
}

console.log("Step 5: End of script");
