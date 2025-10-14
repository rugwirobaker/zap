console.log("1: Start");

setTimeout(() => console.log("4: Timeout 1"), 100);
setTimeout(() => console.log("5: Timeout 2"), 100);
setTimeout(() => console.log("6: Timeout 3"), 100);

setTimeout(() => console.log("3: Timeout 0ms"), 0);

console.log("2: End");
