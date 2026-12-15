// Regenerates runner-redaction-shapes.json from the cloud runner's redact.ts (read-only copy):
//   cp <cloud>/packages/runner-protocol/src/redact.ts /tmp/redact.mts
//   node --experimental-strip-types scripts/lib/gen-runner-redaction-shapes.mts /tmp/redact.mts > scripts/lib/runner-redaction-shapes.json
const r = await import(process.argv[2].startsWith("/") ? process.argv[2] : "./" + process.argv[2]);
const out = { _comment: "Generated from the cloud runner's runner-protocol redact.ts by gen-runner-redaction-shapes.mts; do not edit by hand.", marker: "[redacted]", token_shapes: r.TOKEN_SHAPE_PATTERN_SOURCES, telemetry_shapes: r.TELEMETRY_SHAPES };
console.log(JSON.stringify(out, null, 1));
