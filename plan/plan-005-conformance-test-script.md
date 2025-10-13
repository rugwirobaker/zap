# Plan 005: Conformance Test Script

## Overview
Create a comprehensive, progressive conformance test script to validate Zap's JavaScript runtime implementation across core features.

## Goals
- Provide a self-contained test suite for validating runtime conformity
- Test Numbers, Strings, Arrays, Functions, and Built-ins (console.log)
- Enable progressive development with optional feature detection
- Offer clear PASS/FAIL/SKIP output for quick diagnosis

## Structure

### Test Harness
- Minimal self-contained harness with:
  - `section(name)` - mark test sections
  - `test(name, actual, expected)` - verify equality with deep comparison
  - `skip(name, reason)` - skip unsupported features
  - Summary reporter for test results

### Test Sections

1. **Numbers**
   - Integer and float literals
   - Arithmetic operations (+, -, *, /, %)
   - Operator precedence and parentheses
   - Comparisons (>, >=, <, <=, ===, !==)
   - Optional: Infinity/NaN behavior

2. **Strings**
   - Single and double-quoted literals
   - Concatenation
   - Length property
   - Indexing
   - Optional: String methods (slice)

3. **Arrays**
   - Creation and length
   - Indexing (get/set)
   - Sparse arrays
   - Optional: Array methods (push, pop, shift, unshift)

4. **Functions**
   - Function declarations and expressions
   - Parameters and return values
   - Undefined return handling
   - Recursion
   - Optional: Closures

5. **Built-ins**
   - console.log availability and functionality

## Implementation Details

- Use only core language features (no try/catch, no template literals, no imports)
- Gate optional tests with feature detection to avoid crashes
- Use var declarations for maximum compatibility
- Provide expected vs. actual output for failures
- Print summary with sections/total/passed/failed/skipped counts

## Future Enhancements
- Objects and prototypes
- Control flow (if/while/for)
- Exception handling
- Additional built-ins (Math, Date, JSON)
- ES6+ features (let/const, arrow functions)
- TAP/JSON output for CI integration
