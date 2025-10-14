setTimeout(() => {
    console.log("Outer");
    setTimeout(() => {
        console.log("Inner");
    }, 10);
}, 10);
