// Contract: the pipeline runs every test group of tests/regression.mjs. The
// caller .github/workflows/docker.yml sets `test-jobs`, every command of that
// list is `npm run <script>` of a script package.json defines as
// `bash tests/test-range.sh <group script>...`, and the ranges together name
// the npm script of every group of tests/regression.mjs exactly once, or each
// part <group script>:<suffix> of a group exactly once, except the group
// build, whose place the job build of the pipeline takes. The parts of the
// ownership contract select each section of tests/stack-ownership.sh once.
// The names under which the ranges take the product images are those of
// docker-compose.yml.
//
// Usage: node tests/pipeline-contract.mjs
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const WORKFLOW = ".github/workflows/docker.yml";
let passed = 0;
const failed = [];
const check = (name, ok, detail) => {
  if (ok) {
    passed += 1;
    console.log(`  PASS  ${name}`);
  } else {
    failed.push(name);
    console.log(`  FAIL  ${name}: ${detail}`);
  }
};

console.log("==> Pipeline contract: the ranges of test-jobs cover every test group");
const scripts = JSON.parse(readFileSync(resolve(ROOT, "package.json"), "utf8")).scripts ?? {};

// the value of test-jobs in the caller, a JSON list in single quotes on one line
const workflow = readFileSync(resolve(ROOT, WORKFLOW), "utf8");
const line = workflow.split("\n").find((text) => /^\s+test-jobs:/.test(text));
let commands;
try {
  commands = JSON.parse(line.replace(/^\s+test-jobs:\s*'(.*)'\s*$/, "$1"));
} catch {}
check("caller_sets_test_jobs", Array.isArray(commands) && commands.length > 0 && commands.every((command) => typeof command === "string"),
  `${WORKFLOW} sets no test-jobs list: ${line ?? "(no line)"}`);
commands = Array.isArray(commands) ? commands : [];

// every command runs a range script of package.json
const ranges = [];
for (const command of commands) {
  const name = command.match(/^npm run ([\w:.-]+)$/)?.[1];
  const groups = name && scripts[name]?.match(/^bash tests\/test-range\.sh((?: [\w:.-]+)+)$/)?.[1].trim().split(" ");
  check(`test_job_${name ?? command}_runs_a_range`, Boolean(groups),
    name ? `package.json defines ${name} as «${scripts[name] ?? "nothing"}»` : `«${command}» is no npm run <script>`);
  if (groups) ranges.push(...groups);
}

// the groups of the regression, as `<position> <id> (npm run <script>; …)`
const listed = execFileSync(process.execPath, [resolve(ROOT, "tests/regression.mjs"), "--list"], { cwd: ROOT, encoding: "utf8" });
const groups = listed.split("\n").map((text) => text.match(/^\d+ ([\w-]+) \(npm run ([\w:.-]+);/)).filter(Boolean)
  .map(([, id, script]) => ({ id, script })).filter(({ id }) => id !== "build");
check("regression_lists_its_groups", groups.length > 0, `tests/regression.mjs --list names no group: ${listed}`);
// the scripts named <group script>:<suffix> are the parts of a group, such as
// test:forward-auth:chromium and test:forward-auth:firefox of test:forward-auth;
// a range runs either the whole group or every part, and each exactly once
const parts = (script) => Object.keys(scripts).filter((name) => name.startsWith(`${script}:`));
const covered = new Set();
for (const { id, script } of groups) {
  const whole = ranges.filter((range) => range === script).length;
  const pieces = parts(script).map((part) => [part, ranges.filter((range) => range === part).length]);
  const byParts = pieces.length > 0 && pieces.every(([, count]) => count === 1);
  check(`group_${id}_runs_in_one_range`, (whole === 1 && pieces.every(([, count]) => count === 0)) || (whole === 0 && byParts),
    `${script} stands in ${whole} ranges of test-jobs${pieces.length ? `, its parts ${pieces.map(([part, count]) => `${part} in ${count}`).join(", ")}` : ""}`);
  covered.add(script);
  for (const [part] of pieces) covered.add(part);
}
for (const script of new Set(ranges)) {
  check(`range_script_${script}_is_a_group`, covered.has(script), `${script} is no group of tests/regression.mjs and no part of one`);
}

// the parts of the ownership contract together run each of its sections once
const sections = execFileSync("bash", [resolve(ROOT, "tests/stack-ownership.sh"), "--list"], { cwd: ROOT, encoding: "utf8" }).split("\n").filter(Boolean);
const ownershipParts = parts("test:ownership").map((part) => [part, scripts[part].match(/^bash tests\/stack-ownership\.sh --sections ([\w,-]+)$/)?.[1].split(",")]);
const inParts = ownershipParts.flatMap(([, selected]) => selected ?? []);
check("ownership_parts_run_every_section_once",
  sections.length > 0 && ownershipParts.every(([, selected]) => selected) && inParts.length === sections.length && sections.every((section) => inParts.includes(section)),
  `tests/stack-ownership.sh --list names ${sections.join(", ")}; the parts select ${ownershipParts.map(([part, selected]) => `${part}: ${selected?.join(",") ?? scripts[part]}`).join("; ")}`);

// the ranges take the product images under the names _stack_published_image
// of tests/stack.sh reads from docker-compose.yml: the image: of each product
// service, and an error for a name without one, such as a volume
const compose = readFileSync(resolve(ROOT, "docker-compose.yml"), "utf8").split("\n");
const publishedImage = (service) => {
  try {
    return execFileSync("bash", ["-c", 'source tests/stack.sh && _stack_published_image "$1"', "_", service], { cwd: ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
  } catch (error) {
    return { status: error.status, stderr: String(error.stderr ?? "") };
  }
};
for (const service of ["openclaw-gateway", "openclaw-sandbox", "openclaw-alert-relay"]) {
  const start = compose.indexOf(`  ${service}:`);
  const end = compose.findIndex((text, index) => index > start && /^ {2}\S/.test(text));
  const declared = start < 0 ? undefined : compose.slice(start + 1, end < 0 ? undefined : end).map((text) => text.match(/^ {4}image: (\S+)$/)?.[1]).find(Boolean);
  const read = publishedImage(service);
  check(`published_image_of_${service}_is_its_compose_image`, declared !== undefined && read === declared,
    `tests/stack.sh reads ${JSON.stringify(read)}, docker-compose.yml names ${declared ?? "no image"}`);
}
const missing = publishedImage("openclaw-config");
check("name_without_an_image_has_no_published_image", typeof missing === "object" && missing.status === 1 && missing.stderr.includes("names no image"),
  `tests/stack.sh answers ${JSON.stringify(missing)} for the volume openclaw-config`);

console.log("");
console.log(`==> Pipeline contract results: ${passed} passed, ${failed.length} failed`);
if (failed.length) {
  console.log(`==> Failed contracts: ${failed.join(" ")}`);
  process.exit(1);
}
