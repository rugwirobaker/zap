const id1 = setTimeout(() => {
    console.log("This should not print");
}, 100);

const id2 = setTimeout(() => {
    console.log("This should print");
}, 100);

clearTimeout(id1);
