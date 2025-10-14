let count = 0;
const id = setInterval(() => {
    count++;
    console.log(`Interval: ${count}`);
    if (count === 5) {
        clearInterval(id);
        console.log("Interval stopped");
    }
}, 50);
