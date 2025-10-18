// Simple TCP test - just check if API exists
console.log("Testing TCP API...");

console.log("Zap object:", typeof Zap);
console.log("Zap.listen:", typeof Zap.listen);
console.log("Zap.connect:", typeof Zap.connect);

if (typeof Zap.listen === "function" && typeof Zap.connect === "function") {
  console.log("✓ TCP API is available");
} else {
  console.log("✗ TCP API is NOT available");
}
