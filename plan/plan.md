To learn Zig I'm building a small Javascript Runtime like the likes of bun and deno but less capable. I will lean towards bun's model of builting primitives
instead of relying on packages for things like http servers and clients, File I/O, SQL, ...(https://bun.com/docs/api/*). But let's not get ahead of out ourselves. We need something minimal to get us rolling, a Javascript Runtime "Hello World".

To me that is `zap run hello.js` and it can at least parse/recognise `console.log` execute and output to stdout.
With the help of the Oracle let's make a plan to

1. initialize a zig project.
2. add validate the working of the major dependencies we will need going forward

```
┌─────────────┐     ┌─────────────┐     ┌─────────────┐
│  JS Engine  │ ◄──►│ Event Loop  │ ◄──►│ System APIs │
└─────────────┘     └─────────────┘     └─────────────┘
       ▲                    ▲
       └────── Interop ─────┘
```

  * Javascript Engine: Apple's JavaScriptCore(https://github.com/apple-opensource/JavaScriptCore) which is bun itself uses.
  * Event loop: which Handles async operations and timers Mitchell's https://github.com/mitchellh/libxev
  * System APIs: Bridge between native code and JS environment. It leans heavily on zig's standard library

3. and then write enough code to make `zap run hello.js` to work.
