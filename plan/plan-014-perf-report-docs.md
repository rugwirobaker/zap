# Plan 014: Document Perf Reporting Workflow

## Oracle Guidance
Aim for a concise contributor doc that captures the refined `perf report` usage, emphasizes how to surface the hottest symbols quickly, and hints at improving symbol resolution with debug info.

## Steps
1. Review existing perf artifacts (`perf.report.txt`, current commands) to make sure the doc reflects actual workflow.
2. Sketch the doc structure: intro, recording command, reporting command, optional call-stack view, debug-info tips.
3. Draft the `@docs/perf-reporting.md` file with the recommended commands and notes.
4. Run `zig fmt` to maintain formatting requirements before concluding the session.
