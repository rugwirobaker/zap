// Test if Bun.file().writer() with flush() calls fsync
const file = Bun.file("/tmp/test-bun-fsync.txt");
const writer = file.writer();

console.log("Writing data...");
await writer.write("Hello World");

console.log("Calling flush()...");
await writer.flush();

console.log("Calling end()...");
await writer.end();

console.log("Done");
