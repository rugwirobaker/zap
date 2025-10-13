# Plan 004: Engine API Documentation

## Overview
Add comprehensive documentation comments to the `engine.zig` public API to help developers understand how to use the JavaScript engine wrapper and the JavaScriptCore types it exposes.

## Goals
1. Document all public APIs with Zig doc comments (`///`)
2. Provide brief explanations of JavaScriptCore types for developers unfamiliar with JSC
3. Document allocation/ownership semantics, error conditions, and side effects
4. Follow Zig documentation conventions

## Documentation Strategy

### 1. Engine Struct
- Add top-level doc comment with description
- Include JSC type glossary covering:
  - JSGlobalContextRef
  - JSContextRef
  - JSValueRef
  - JSObjectRef
  - JSStringRef
  - JSObjectCallAsFunctionCallback
  - JSPropertyAttributes
- Document threading and lifetime constraints

### 2. Struct Fields
- `ctx`: Document the underlying context, lifetime, and thread-safety

### 3. Public Methods
Document each with:
- Summary line describing purpose
- Parameter explanations (with JSC type descriptions)
- Return value semantics
- Error conditions
- Notable side effects (stdout/stderr)

Methods to document:
- `init()`: Creating a new Engine
- `deinit()`: Releasing resources
- `value_to_utf8()`: Converting JS values to UTF-8
- `format_exception()`: Formatting exception messages
- `eval_script()`: Evaluating JavaScript code
- `create_object()`: Creating JS objects
- `create_function()`: Creating native functions
- `set_property()`: Setting object properties
- `set_global_object()`: Setting global properties

### 4. Private Helpers
- Optionally add internal comments to `js_string_to_utf8_alloc` and `value_to_utf8_alloc`
- Use `//` not `///` since these are not public API

## Implementation Steps
1. ✅ Create this plan document
2. Add Engine struct documentation with JSC glossary
3. Document ctx field
4. Document all public methods
5. Run `zig fmt` to format code

## Success Criteria
- All public APIs have clear, concise documentation
- JSC types are briefly explained where they appear
- Developers can understand how to use the API without external resources
- Documentation follows Zig conventions and style guide
