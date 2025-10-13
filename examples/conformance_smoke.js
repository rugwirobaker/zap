// Zap JS Conformance Smoke Test (progressive, self-contained)

var results = { sections: 0, total: 0, passed: 0, failed: 0, skipped: 0 };

function section(name) {
    results.sections++;
    console.log("\n=== " + name + " ===");
}

function isArray(a) {
    if (typeof Array !== "undefined" && typeof Array.isArray === "function")
        return Array.isArray(a);
    return Object.prototype.toString.call(a) === "[object Array]";
}

function show(v) {
    var t = typeof v;
    if (v === null) return "null";
    if (t === "string") return '"' + v.replace(/"/g, '\\"') + '"';
    if (t === "number") {
        if (v !== v) return "NaN";
        if (v === 1 / 0) return "Infinity";
        if (v === -1 / 0) return "-Infinity";
        return String(v);
    }
    if (isArray(v)) {
        var parts = [];
        for (var i = 0; i < v.length; i++) parts.push(show(v[i]));
        return "[" + parts.join(", ") + "]";
    }
    return String(v);
}

function eq(a, b) {
    // Numbers: treat NaN as equal to NaN; small epsilon for floats.
    if (typeof a === "number" && typeof b === "number") {
        if (a !== a && b !== b) return true; // both NaN
        if (a === b) return true; // handles Infinity, -Infinity, and exact matches
        var d = a - b;
        if (d < 0) d = -d;
        return d < 1e-10;
    }
    if (a === b) return true;
    if (isArray(a) && isArray(b)) {
        if (a.length !== b.length) return false;
        for (var i = 0; i < a.length; i++) if (!eq(a[i], b[i])) return false;
        return true;
    }
    return false;
}

function test(name, actual, expected) {
    results.total++;
    var ok = eq(actual, expected);
    if (ok) {
        results.passed++;
        console.log("PASS - " + name);
    } else {
        results.failed++;
        console.log(
            "FAIL - " +
                name +
                ": expected " +
                show(expected) +
                ", got " +
                show(actual),
        );
    }
}

function checkBool(name, condition) {
    test(name, !!condition, true);
}

function skip(name, reason) {
    results.skipped++;
    console.log("SKIP - " + name + (reason ? " (" + reason + ")" : ""));
}

/* 1) Numbers */
section("Numbers - literals, arithmetic, comparisons");
test("integer literal", 123, 123);
test("negative integer", -5, -5);
test("float literal", 1.5, 1.5);
test("addition", 1 + 2, 3);
test("subtraction", 5 - 3, 2);
test("multiplication", 2 * 3, 6);
test("division", 7 / 2, 3.5);
test("modulo", 7 % 4, 3);
test("precedence", 1 + 2 * 3, 7);
test("parentheses", (1 + 2) * 3, 9);
test("unary minus", -(2 + 3), -5);
checkBool("comparison >", 3 > 2);
checkBool("comparison >=", 3 >= 3);
checkBool("comparison <", 2 < 3);
checkBool("comparison <=", 2 <= 2);
checkBool("strict equality ===", 5 === 5);
checkBool("strict inequality !==", 5 !== 6);

// Optional: Infinity/NaN behavior (skip if not present)
var hasInfinity = typeof Infinity === "number";
if (hasInfinity) {
    test("Infinity arithmetic", 1 / 0, Infinity);
} else {
    skip("Infinity arithmetic", "Infinity not defined");
}

/* 2) Strings */
section("Strings - literals, concatenation, length, indexing");
test("single-quoted literal", "a", "a");
test("double-quoted literal", "b", "b");
test("concatenation", "ab" + "cd", "abcd");
test("length", "zap".length, 3);
test("indexing (char at 1)", "zap"[1], "a");
test("escape newline affects length", "a\nb".length, 3);

// Optional: basic method
var hasSlice = typeof "".slice === "function";
if (hasSlice) {
    test("String.slice", "hello".slice(1, 4), "ell");
} else {
    skip("String.slice", "not supported");
}

/* 3) Arrays */
section("Arrays - creation, indexing, length, basic methods");
var a = [];
test("empty array length", a.length, 0);

a = [1, 2, 3];
test("index 0", a[0], 1);
test("index 2", a[2], 3);
a[1] = 42;
test("set/get index", a[1], 42);
test("length after in-bounds set", a.length, 3);

// Optional: extending length via assignment
var canExtend = true; // if setting a[5] breaks, change to feature-detected skip
try {
    a[5] = 9;
} catch (e) {
    canExtend = false;
}
if (canExtend) {
    test("length after sparse extend", a.length, 6);
    test("value at extended index", a[5], 9);
} else {
    skip("sparse array extension", "assignment beyond length not supported");
}

// Optional: push/pop/shift/unshift
var hasPush = !!(
    Array &&
    Array.prototype &&
    typeof Array.prototype.push === "function"
);
if (hasPush) {
    var b = [1];
    test("push returns new length", b.push(2), 2);
    test("push side-effect length", b.length, 2);
    test("pop returns last", b.pop(), 2);
    test("pop side-effect length", b.length, 1);

    var hasShift = typeof Array.prototype.shift === "function";
    if (hasShift) {
        b = [10, 20, 30];
        test("shift returns first", b.shift(), 10);
        test("shift side-effect length", b.length, 2);
    } else {
        skip("Array.shift", "not supported");
    }

    var hasUnshift = typeof Array.prototype.unshift === "function";
    if (hasUnshift) {
        b = [2, 3];
        test("unshift returns new length", b.unshift(1), 3);
        test("unshift side-effect", b[0], 1);
    } else {
        skip("Array.unshift", "not supported");
    }
} else {
    skip("Array.push/pop/shift/unshift", "not supported");
}

/* 4) Functions */
section("Functions - declaration, call, params, return, recursion");
function add(x, y) {
    return x + y;
}
test("function declaration call", add(2, 3), 5);

var mul = function (x, y) {
    return x * y;
};
test("function expression call", mul(3, 4), 12);

function noReturn() {
    var x = 1; /* no return */
}
var r = noReturn();
test("no return yields undefined", typeof r, "undefined");

// Recursion
function fact(n) {
    if (n <= 1) return 1;
    return n * fact(n - 1);
}
test("recursion factorial(5)", fact(5), 120);

// Optional: closure capture
var closureSupported = true;
var f;
try {
    f = (function () {
        var x = 3;
        return function () {
            return x + 2;
        };
    })();
} catch (e) {
    closureSupported = false;
}
if (closureSupported && typeof f === "function") {
    test("closure captures outer var", f(), 5);
} else {
    skip("closure capture", "not supported");
}

/* 5) Built-ins */
section("Built-ins - console.log");
checkBool(
    "console object/function exists",
    typeof console === "object" || typeof console === "function",
);
checkBool(
    "console.log is function",
    typeof console !== "undefined" && typeof console.log === "function",
);

// Smoke call (not scored; will throw if unsupported)
if (typeof console !== "undefined" && typeof console.log === "function") {
    console.log("console.log smoke test: hello from Zap conformance script");
}

/* 6) Objects */
section("Objects - literals, properties, methods");
var o = { a: 1, b: 2 };
test("object literal dot access", o.a, 1);
test("object literal bracket access", o["b"], 2);

// Property assignment and modification
o.c = 3;
test("property assignment", o.c, 3);
o.a = 10;
test("property modification", o.a, 10);

// Nested objects
var n = { inner: { value: 7, deeper: { k: 9 } } };
test("nested object access", n.inner.value, 7);
test("nested deeper access", n.inner.deeper.k, 9);

// Object methods and this binding
var m = {
    v: 5,
    get: function () {
        return this.v;
    },
    add: function (x) {
        return this.v + x;
    },
};
test("object method call returns value", m.get(), 5);
test("this binding in method call", m.add(2), 7);

// Optional: property deletion
var canDelete = true;
try {
    delete m.v;
} catch (e) {
    canDelete = false;
}
if (canDelete) {
    test("property deletion yields undefined", typeof m.v, "undefined");
} else {
    skip("property deletion", "delete not supported");
}

// Optional: Object.keys/values/entries
var kv = { x: 1, y: 2 };
var hasObjKeys =
    typeof Object !== "undefined" && typeof Object.keys === "function";
if (hasObjKeys) {
    test("Object.keys", Object.keys(kv), ["x", "y"]);
} else {
    skip("Object.keys", "not supported");
}
var hasObjValues =
    typeof Object !== "undefined" && typeof Object.values === "function";
if (hasObjValues) {
    test("Object.values", Object.values(kv), [1, 2]);
} else {
    skip("Object.values", "not supported");
}
var hasObjEntries =
    typeof Object !== "undefined" && typeof Object.entries === "function";
if (hasObjEntries) {
    test("Object.entries", Object.entries(kv), [
        ["x", 1],
        ["y", 2],
    ]);
} else {
    skip("Object.entries", "not supported");
}

/* 7) Classes */
section("Classes - declarations, constructors, methods, inheritance");

// Feature detection: avoid parse-time errors by only using class syntax inside Function if supported.
var classesSupported = true;
try {
    // Will throw if 'class' syntax is unsupported
    new Function("class _T { constructor(){} }");
} catch (e) {
    classesSupported = false;
}

if (classesSupported) {
    // Define and run class tests inside a dynamically created function to keep older engines safe.
    var runClassTests = new Function(
        "test",
        "checkBool",
        "skip",
        "class Point {                                   \n" +
            "  constructor(x, y) { this.x = x; this.y = y; } \n" +
            "  sum() { return this.x + this.y; }             \n" +
            "  static origin() { return new Point(0, 0); }   \n" +
            "}                                               \n" +
            "checkBool('class declaration typeof function', typeof Point === 'function'); \n" +
            "var p = new Point(1, 2);                         \n" +
            "checkBool('instanceof Point', p instanceof Point); \n" +
            "test('constructor sets instance properties', p.x + p.y, 3); \n" +
            "test('instance method (this binding)', p.sum(), 3);        \n" +
            "var o = Point.origin();                                     \n" +
            "checkBool('static method returns instance', o instanceof Point); \n" +
            "test('static method initializes values', o.x + o.y, 0);     \n" +
            "class Animal {                                              \n" +
            "  constructor(name) { this.name = name; }                   \n" +
            "  speak() { return this.name + ' makes a noise'; }          \n" +
            "}                                                           \n" +
            "class Dog extends Animal {                                  \n" +
            "  constructor(name) { super(name); this.kind = 'dog'; }     \n" +
            "  speak() { return super.speak() + '!'; }                   \n" +
            "}                                                           \n" +
            "var d = new Dog('Rex');                                     \n" +
            "checkBool('subclass instanceof base', d instanceof Animal); \n" +
            "test('inheritance + super method call', d.speak(), 'Rex makes a noise!'); \n" +
            "test('super in constructor (extra prop)', d.kind, 'dog');   \n",
    );
    runClassTests(test, checkBool, skip);
} else {
    skip("Classes - class syntax", "not supported");
}

/* 8) Error handling */
section("Error handling - try/catch/finally, error types");

// Basic try/catch
var caughtError = null;
try {
    throw new Error("test error");
} catch (e) {
    caughtError = e;
}
checkBool("try/catch catches thrown error", caughtError !== null);
test("caught error has message", caughtError.message, "test error");

// ReferenceError
var refError = null;
try {
    undefinedVariable;
} catch (e) {
    refError = e;
}
checkBool("ReferenceError is caught", refError !== null);
test("ReferenceError name", refError.name, "ReferenceError");

// TypeError
var typeError = null;
try {
    null.someMethod();
} catch (e) {
    typeError = e;
}
checkBool("TypeError is caught", typeError !== null);
test("TypeError name", typeError.name, "TypeError");

// Summary
console.log("\n=== Summary ===");
console.log(
    "Sections: " +
        results.sections +
        ", Total: " +
        results.total +
        ", Passed: " +
        results.passed +
        ", Failed: " +
        results.failed +
        ", Skipped: " +
        results.skipped,
);
