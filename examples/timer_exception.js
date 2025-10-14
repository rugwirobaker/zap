setTimeout(() => {
    console.log("Before exception");
    throw new Error("Test error");
}, 10);

setTimeout(() => {
    console.log("After exception");
}, 20);
