// Regenerates the "expect" values in app_bundle_cases.json from the cloud validator. Copy the cloud checkout's
// packages/app-manifest/src/{bundle,manifest}.ts into a scratch dir under ./src, change their ".js" import suffixes to
// ".ts", put zod in node_modules beside them, then run:
//   node --experimental-strip-types app_bundle_cloud_runner.ts app_bundle_cases.json
// Compare the printed map with the file, and update the two source hashes in the file's header to the stamp's.
import { readFileSync } from "node:fs";
import { validateBundle } from "./src/bundle.ts";
const spec = JSON.parse(readFileSync(process.argv[2]!, "utf8"));
const out: Record<string, string> = {};
for (const c of spec.cases) {
  const r = validateBundle(c.manifest, c.files.map((f: { path: string; size: number }) => ({ path: f.path, bytes: new Uint8Array(f.size) })));
  out[c.name] = r.ok ? "ok" : r.code;
}
console.log(JSON.stringify(out, null, 1));
