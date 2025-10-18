#!/bin/bash
# TCP Integration Test Runner
# Runs all TCP tests and reports results

set -e

# Color codes for output
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ZAP_BUILD_DIR="${SCRIPT_DIR}/../../../zig-out/bin"
ZAP_BIN="${ZAP_BUILD_DIR}/zap"

# Check if zap binary exists
if [ ! -f "$ZAP_BIN" ]; then
    echo -e "${RED}Error: zap binary not found at $ZAP_BIN${NC}"
    echo "Please run 'zig build' first"
    exit 1
fi

# Get all test files
TEST_FILES=($(ls "$SCRIPT_DIR"/test_*.js | sort))

echo "========================================="
echo "TCP Integration Test Suite"
echo "========================================="
echo "Total tests: ${#TEST_FILES[@]}"
echo ""

PASSED=0
FAILED=0
ERRORS=0

for test_file in "${TEST_FILES[@]}"; do
    test_name=$(basename "$test_file" .js)
    echo -n "Running $test_name... "

    # Run test and capture output
    if output=$("$ZAP_BIN" run "$test_file" 2>&1); then
        # Check if output contains PASSED
        if echo "$output" | grep -q "✓ PASSED"; then
            echo -e "${GREEN}PASSED${NC}"
            PASSED=$((PASSED + 1))
        elif echo "$output" | grep -q "✗ FAILED"; then
            echo -e "${RED}FAILED${NC}"
            echo "$output" | grep "✗ FAILED"
            FAILED=$((FAILED + 1))
        else
            echo -e "${YELLOW}UNKNOWN${NC}"
            echo "$output"
            FAILED=$((FAILED + 1))
        fi
    else
        echo -e "${RED}ERROR${NC}"
        echo "$output"
        ERRORS=$((ERRORS + 1))
    fi
done

echo ""
echo "========================================="
echo "Test Results"
echo "========================================="
echo -e "${GREEN}Passed:${NC} $PASSED"
echo -e "${RED}Failed:${NC} $FAILED"
echo -e "${RED}Errors:${NC} $ERRORS"
echo "Total:  ${#TEST_FILES[@]}"

if [ $FAILED -eq 0 ] && [ $ERRORS -eq 0 ]; then
    echo -e "\n${GREEN}All tests passed!${NC}"
    exit 0
else
    echo -e "\n${RED}Some tests failed${NC}"
    exit 1
fi
