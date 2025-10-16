# AGENTS.md - Zap JavaScript Runtime

## Project Overview
A JavaScript runtime written in Zig for learning purposes.

## Commands
- Build: `zig build`
- Test: `zig build test`
- Run: `zig build run`
- Single test: `zig test <test-file>.zig`

## Architecture
- Language: Zig 0.15.1
- Purpose: JavaScript runtime implementation
- Project structure to be established

### Zig 0.15.1 API Changes (Common Gotchas)

**ArrayList API** (unmanaged by default):
```zig
// ❌ OLD (pre-0.15): std.ArrayList(T).init(allocator)
// ✅ NEW (0.15+): std.ArrayList(T){}
var list = std.ArrayList(T){};
list.append(allocator, item) catch {};  // Pass allocator to methods
list.deinit(allocator);                 // Pass allocator to deinit
```

**stderr/stdout API** (use std.fs.File):
```zig
// ❌ OLD: std.io.getStdErr()
// ✅ NEW: std.fs.File.stderr()
var buf: [4096]u8 = undefined;
var bw = std.fs.File.stderr().writer(&buf);
_ = bw.interface.writeAll("text") catch {};
```

References:
- [ArrayList changes](https://ziggit.dev/t/arraylist-and-allocator-updating-code-to-0-15/12167)
- [Zig 0.15.1 release notes](https://ziglang.org/download/0.15.1/release-notes.html#ArrayList-make-unmanaged-the-default)

## Ground Rules

- Always start with a planning phase with the help of the "Oracle".
- Bread down larger tasks into smaller self-contained tasks as part of the plan.
- Write the plan down to a plan/plan-00x with a self descriptive title and a short intro.
- Don't execute(code changes) the plan before I give you ane explicit go ahead.
- Only add documentation to public APIs.
- I will always handle system wide changes(like dependency installation) that require root access.
- Run `zig fmt` as the last step of each code editing session.

## Efficiency tips

- It's not yet a standard but a lot of content websites now return plain text or markdown when instructed so.
Whenever possible set `Accept: text/markdown` or `Accept: text/plain` on WebFetch to indicate content type preference.

## Tools at your disposal.

### File Operations
- **Find Files**: `fd`
- **Find Text**: `rg` (ripgrep)
- **Find Code Structure** (Zig): `ast-grep --lang zig`

### Data Processing
- **Select among matches**: pipe to `fzf`
- **JSON**: `jq`
- **YAML/XML**: `yq`
- **Hex/Binary viewing**: `hexyl`

## Code Style
- Follow Zig style guide: snake_case for functions/variables, PascalCase for types
- Use `const` over `var` when possible
- Explicit error handling with Zig error unions
- Document public APIs with doc comments (`///`)
- Prefer explicit types over `var` inference for clarity
- Keep allocator usage explicit and trackable
