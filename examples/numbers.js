// Benchmark: logging numbers (should use fast path)
let count = 0;
const id = setInterval(() => {
    count++;
    console.log(count);
    if (count === 10) {
        clearInterval(id);
    }
}, 10);
