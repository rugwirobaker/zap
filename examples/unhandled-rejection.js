// Test unhandled promise rejection

console.log("Starting test...");

// This promise rejection should be caught and reported
Promise.reject(new Error("This is an unhandled rejection!"));

console.log("Test complete - waiting for rejection to be detected...");
