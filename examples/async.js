console.log("1: Before async function");

async function test() {
    console.log("2: Inside async function (before await)");
    await Promise.resolve(42);
    console.log("3: After await");
    return "done";
}

console.log("4: Calling async function");
const p = test();
console.log("5: After calling async function, got:", p);

p.then((result) => {
    console.log("6: Promise resolved with:", result);
});

console.log("7: End of script");
