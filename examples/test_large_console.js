// Test 1: Single large write (1MB string)
console.log("Test 1: Single 1MB write");
const oneMB = "x".repeat(1024 * 1024);
console.log(oneMB);
console.log("Test 1 complete\n");

// Test 2: Very large single write (10MB string)
console.log("Test 2: Single 10MB write");
const tenMB = "y".repeat(10 * 1024 * 1024);
console.log(tenMB);
console.log("Test 2 complete\n");

// Test 3: Many incremental writes that accumulate
console.log("Test 3: 1000 incremental writes (100 bytes each = ~100KB total)");
for (let i = 0; i < 1000; i++) {
    console.log("z".repeat(100));
}
console.log("Test 3 complete\n");

// Test 4: Multiple arguments with large strings
console.log("Test 4: Multiple large arguments");
const arg1 = "a".repeat(1024 * 100); // 100KB
const arg2 = "b".repeat(1024 * 100); // 100KB
const arg3 = "c".repeat(1024 * 100); // 100KB
console.log(arg1, arg2, arg3);
console.log("Test 4 complete\n");

console.log("All tests complete!");
