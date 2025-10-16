console.log("Starting async loop test");

async function writeFiles() {
    console.log("Inside writeFiles");
    for (let i = 0; i < 5; i++) {
        console.log(`Writing file ${i}`);
        await Zap.write(`/tmp/test-${i}.txt`, `Content ${i}`);
    }
    console.log("All files written");
}

console.log("Calling writeFiles()");
writeFiles()
    .then(() => {
        console.log("Promise resolved");
    })
    .catch((err) => {
        console.error("Error:", err);
    });

console.log("End of script");
