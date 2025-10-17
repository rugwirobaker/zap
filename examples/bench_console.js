// Tweak these three to shape the workload
const COUNT = 1_000_000; // total console.log calls
const SIZE = 64; // payload bytes per line (approx)
const MODE = "simple"; // simple | str | templ | multi | obj

function payload(n) {
    return "x".repeat(n);
}
const s = payload(SIZE);

// Warmup: let the JIT tier up before measuring
for (let i = 0; i < 5000; i++) console.log(""); // tiny warmup writes

// Steady-state: hammer the logging path
for (let i = 0; i < COUNT; i++) {
    switch (MODE) {
        case "simple":
            console.log(i);
            break;
        case "str":
            console.log(s);
            break;
        case "templ":
            console.log(`${i}:${s}`);
            break;
        case "multi":
            console.log("v", i, s);
            break;
        case "obj":
            console.log({ i, s });
            break; // exercises value->string
    }
}
