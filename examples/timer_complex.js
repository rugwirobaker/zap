console.log("Start");

setTimeout(() => {
    console.log("Timeout 1");
}, 100);

setTimeout(() => {
    console.log("Timeout 2");
}, 100);

let count = 0;
const id = setInterval(() => {
    console.log("Interval", ++count);
    if (count === 3) clearInterval(id);
}, 50);

console.log("End");

// Expected: Start, End, Interval 1, Interval 2, Interval 3, Timeout 1, Timeout 2
