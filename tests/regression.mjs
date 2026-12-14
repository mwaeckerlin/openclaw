// The regression of this project: every test group, each as its own npm
// script, in one run that a failed group does not stop. The group build is the
// production build, and every group that tests an image requires it; such a
// group builds the product of this checkout once more under the private tags
// of its stack (tests/stack.sh), from the cache the build group filled. Up
// to REGRESSION_WORKERS groups (default and maximum 2) run at the same time,
// each on a compose project or container names of its own. On a CI runner
// (CI=true) one group runs at a time, because the second group is admitted
// before the first one has taken its memory, and a runner of 16GB can lose
// both to the OOM killer. A second group starts only while MemAvailable of
// /proc/meminfo stays at REGRESSION_MEMORY_RESERVE_GB (default 8) or more
// after its need, the peak `docker stats --no-stream` measured for it in an
// earlier run, else its estimate below.
//
// The journal (REGRESSION_JOURNAL, default build/regression.json) records every
// running group before it starts and its result, with the identity of the
// files it ran on, as soon as it ends, so an interrupted run resumes with the
// groups that were cut off and keeps every group that passed. The files are
// measured before a group is admitted and again after it ends: a group starts
// only when its prerequisites passed on the same files, and a group whose files
// changed while it ran is invalidated, never passed. A run first takes the
// groups that never passed or failed last, then the catch-up: the groups that
// passed on other files than the current ones. A group that passed on the
// current files does not run again, unless --again clears the results. The
// verdict measures the files once more, and they are approved once every group
// has passed on them. Files that could not be observed (git cannot list them,
// a file cannot be read) start no group, leave no pass and approve nothing.
// One run at a time holds the flock of <journal>.lock.
//
// Usage: node tests/regression.mjs [--list] [--from <id|position>] [--to <id|position>] [--again]
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { closeSync, existsSync, mkdirSync, openSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";

// stable ids; `requires` names the groups whose success a group needs,
// `stack` the start of the names of the containers it starts (tests/stack.sh
// gives each group a compose project or name prefix of its own, with the hash
// of the checkout), `memoryGB` the estimate before a measurement exists
const CASES = [
  { id: "docs", script: "test:docs", requires: [], stack: null, memoryGB: 0.5 },
  { id: "unit", script: "test:unit", requires: [], stack: null, memoryGB: 1 },
  { id: "compose", script: "test:compose", requires: [], stack: null, memoryGB: 0.5 },
  { id: "ownership", script: "test:ownership", requires: [], stack: null, memoryGB: 0.5 },
  { id: "unprivileged", script: "test:unprivileged", requires: [], stack: null, memoryGB: 0.5 },
  { id: "runner", script: "test:runner", requires: [], stack: null, memoryGB: 0.5 },
  { id: "pipeline", script: "test:pipeline", requires: [], stack: null, memoryGB: 0.5 },
  { id: "build", script: "build", requires: [], stack: null, memoryGB: 3 },
  { id: "image", script: "test:image", requires: ["build"], stack: "openclaw-gateway-image-test", memoryGB: 2 },
  { id: "migration", script: "test:migration", requires: ["build"], stack: "openclaw-state-migration-test", memoryGB: 2 },
  { id: "sandbox", script: "test:sandbox", requires: ["build"], stack: "openclaw-sandbox-image-test", memoryGB: 1 },
  { id: "mcp", script: "test:mcp", requires: ["build"], stack: "openclaw-mcp-servers-test", memoryGB: 1.5 },
  { id: "opencode", script: "test:opencode", requires: ["build"], stack: "openclaw-opencode", memoryGB: 2 },
  { id: "hindsight", script: "test:hindsight", requires: ["build"], stack: "openclaw-hindsight-banks-test", memoryGB: 3 },
  { id: "subscription", script: "test:subscription", requires: ["build"], stack: "openclaw-subscription-e2e", memoryGB: 4 },
  { id: "oidc", script: "test:oidc", requires: ["build"], stack: "openclaw-oidc-e2e", memoryGB: 4 },
  { id: "forward-auth", script: "test:forward-auth", requires: ["build"], stack: "openclaw-forward-auth-e2e", memoryGB: 5 },
  { id: "alert-network", script: "test:alert-network", requires: ["build"], stack: "openclaw-alert-network-test", memoryGB: 2 },
  { id: "stack", script: "test:stack", requires: ["build"], stack: "openclaw-stack-test", memoryGB: 2 },
];
const IDS = CASES.map((c) => c.id);
const JOURNAL = resolve(process.env.REGRESSION_JOURNAL?.trim() || "build/regression.json");
const LOCK = `${JOURNAL}.lock`;
const WORKERS = process.env.CI === "true" ? 1 : Math.min(2, Math.max(1, Number(process.env.REGRESSION_WORKERS || 2) || 2));
const RESERVE_GB = Number(process.env.REGRESSION_MEMORY_RESERVE_GB || 8) || 8;
// the memory of a running stack is sampled this often; a sample costs one docker call
const SAMPLE_MS = 30_000;

function fail(message) {
  console.error(`regression: ${message}`);
  process.exit(2);
}

function option(name) {
  const at = process.argv.indexOf(name);
  if (at === -1) return undefined;
  const value = process.argv[at + 1];
  if (value === undefined || value.startsWith("--")) fail(`${name} needs a test id or a position`);
  return value;
}

function position(value, fallback) {
  if (value === undefined) return fallback;
  if (IDS.includes(value)) return IDS.indexOf(value);
  if (/^\d+$/.test(value) && Number(value) >= 1 && Number(value) <= IDS.length) return Number(value) - 1;
  fail(`unknown test id or position «${value}»; known: ${IDS.map((id, i) => `${i + 1} ${id}`).join(", ")}`);
}

/**
 * The identity of the files a test reads: every tracked and every new, not
 * ignored file, with its content and its modification time, so a file that was
 * changed and written back byte for byte counts as changed too. Returns
 * { identity } or, when git cannot list the files or a file cannot be read,
 * { error } with the cause: files that were not observed have no identity.
 */
function sourceIdentity() {
  const listed = spawnSync("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard"], { encoding: "utf8" });
  if (listed.status !== 0) {
    const cause = listed.error?.code ?? `git ended with ${listed.status ?? listed.signal}: ${(listed.stderr ?? "").trim()}`;
    return { error: `the files of the checkout could not be listed (${cause})` };
  }
  const hash = createHash("sha256");
  for (const file of [...new Set(listed.stdout.split("\0").filter(Boolean))].sort()) {
    hash.update(`${file}\0`);
    try {
      hash.update(readFileSync(file));
      hash.update(`\0${statSync(file, { bigint: true }).mtimeNs}`);
    } catch (error) {
      if (error.code !== "ENOENT") return { error: `the file ${file} could not be read (${error.code ?? error.message})` };
      hash.update("deleted");
    }
    hash.update("\0");
  }
  return { identity: hash.digest("hex") };
}

function save(state) {
  mkdirSync(dirname(JOURNAL), { recursive: true });
  const temporary = `${JOURNAL}.${process.pid}.tmp`;
  writeFileSync(temporary, `${JSON.stringify(state, null, 2)}\n`);
  renameSync(temporary, JOURNAL);
}

// the descriptor of the locked file; every group inherits it, so the lock lasts as long as any of them lives
let lockFd;

/**
 * One run at a time: this process opens the lock file and `flock` (util-linux)
 * takes an exclusive lock on that open file. The lock belongs to the open file,
 * which the main process and every group hold, so the kernel keeps it until the
 * last of them ends, also after the main process died; no age, content or
 * process number decides who owns it, and the release closes only this
 * process's descriptor, never the lock of another run.
 */
function takeLock() {
  mkdirSync(dirname(LOCK), { recursive: true });
  lockFd = openSync(LOCK, "a");
  const taken = spawnSync("flock", ["-n", "-x", "3"], { stdio: ["ignore", "inherit", "inherit", lockFd] });
  if (taken.status === 1) fail(`another regression of this project runs (${LOCK})`);
  if (taken.status !== 0) fail(`the lock ${LOCK} could not be taken: ${taken.error?.code === "ENOENT" ? "flock of util-linux is required" : `flock ended with ${taken.status ?? taken.signal}`}`);
  return () => {
    try {
      closeSync(lockFd);
    } catch (error) {
      fail(`the lock ${LOCK} could not be released: ${error.code ?? error.message}`);
    }
  };
}

/** GB the machine has available now, from /proc/meminfo */
function availableGB() {
  const line = readFileSync("/proc/meminfo", "utf8").split("\n").find((l) => l.startsWith("MemAvailable:"));
  return line ? Number(line.split(/\s+/)[1]) / 1024 / 1024 : 0;
}

/** GB the containers of a compose project use now, from `docker stats --no-stream` */
function stackGB(stack) {
  let lines = [];
  try {
    lines = execFileSync("docker", ["stats", "--no-stream", "--format", "{{.Name}}\t{{.MemUsage}}"], { encoding: "utf8", timeout: 120_000 }).split("\n");
  } catch {
    return 0;
  }
  const units = { B: 1 / 1024 ** 3, KiB: 1 / 1024 ** 2, MiB: 1 / 1024, GiB: 1, kB: 1e3 / 1024 ** 3, MB: 1e6 / 1024 ** 3, GB: 1e9 / 1024 ** 3 };
  let total = 0;
  for (const line of lines) {
    const [name, usage] = line.split("\t");
    if (!name || !usage || !name.startsWith(`${stack}-`)) continue;
    const match = usage.trim().match(/^([\d.]+)\s*([A-Za-z]+)/);
    if (match) total += Number(match[1]) * (units[match[2]] ?? 0);
  }
  return total;
}

if (process.argv.includes("--list")) {
  CASES.forEach((c, i) => console.log(`${i + 1} ${c.id} (npm run ${c.script}; requires: ${c.requires.join(", ") || "none"}; stack: ${c.stack ?? "none"})`));
  process.exit(0);
}

const first = position(option("--from"), 0);
const last = position(option("--to"), IDS.length - 1);
if (first > last) fail("--from lies after --to");
const requested = new Set(IDS.slice(first, last + 1));
const selected = new Set(requested);
const expand = (id) => CASES.find((c) => c.id === id).requires.forEach((r) => { selected.add(r); expand(r); });
[...requested].forEach(expand);
const expanded = [...selected].filter((id) => !requested.has(id));
const inventory = CASES.map(({ id, script, requires, stack }) => ({ id, script, requires, stack }));

const release = takeLock();
// the files as last measured: at the start, before and after every group, and
// at the end, where the verdict counts only passes on the ending files; files
// that could not be observed start no group and leave no pass
const start = sourceIdentity();
if (start.error) fail(`${start.error}, so no group starts`);
const startSource = start.identity;
let current = startSource;
// the first observation of the files that failed in this run
let unobserved;
/** the identity of the files now, or undefined after a failed observation */
function observe() {
  const seen = sourceIdentity();
  if (seen.error) {
    unobserved ??= seen.error;
    return undefined;
  }
  current = seen.identity;
  return current;
}
let state = existsSync(JOURNAL) ? JSON.parse(readFileSync(JOURNAL, "utf8")) : undefined;
const memory = state?.memory ?? {};
// a journal of another inventory or of the earlier format starts afresh; the
// measured memory of the groups stays
if (!state || state.version !== 2 || JSON.stringify(state.inventory) !== JSON.stringify(inventory)) {
  state = { version: 2, inventory, last: {}, running: [], attempts: [], memory };
}
if (process.argv.includes("--again")) state.last = {};
const interrupted = [state.running ?? []].flat().filter(Boolean);
if (interrupted.length) console.log(`regression: resuming, interrupted: ${interrupted.join(", ")}`);
state.running = [];
state.memory = memory;
save(state);

const greenNow = (id) => state.last[id]?.outcome === "passed" && state.last[id].source === current;
const neverGreen = (id) => state.last[id]?.outcome !== "passed";

/** runs one group, its output prefixed with its id; resolves with its exit code */
function runCase(c) {
  return new Promise((done) => {
    // the locked file as descriptor 3 keeps the lock while the group runs
    const child = spawn("npm", ["run", c.script], { stdio: ["ignore", "pipe", "pipe", lockFd] });
    const prefix = (stream, out) => {
      let rest = "";
      stream.on("data", (chunk) => {
        const lines = (rest + chunk).split("\n");
        rest = lines.pop();
        for (const line of lines) out.write(`[${c.id}] ${line}\n`);
      });
      stream.on("end", () => rest && out.write(`[${c.id}] ${rest}\n`));
    };
    prefix(child.stdout, process.stdout);
    prefix(child.stderr, process.stderr);
    let peak = 0;
    const sample = () => { if (c.stack) peak = Math.max(peak, stackGB(c.stack)); };
    const timer = c.stack ? setInterval(sample, SAMPLE_MS) : undefined;
    child.on("close", (code) => {
      if (timer) clearInterval(timer);
      if (peak > 0) state.memory[c.id] = Number(peak.toFixed(2));
      done(code ?? 1);
    });
  });
}

// first what never passed or failed last, then the catch-up of what passed on
// other files; a group green on the current files does not run again
const ended = new Map();
const blocked = new Map();
const kind = (id) => (neverGreen(id) ? "repair" : "catch-up");
const due = () => CASES
  .filter((c) => selected.has(c.id) && !greenNow(c.id) && !ended.has(c.id) && !blocked.has(c.id))
  .sort((a, b) => Number(kind(a.id) === "catch-up") - Number(kind(b.id) === "catch-up"));
const running = new Map();
for (;;) {
  for (const c of unobserved ? [] : due()) {
    if (running.has(c.id)) continue;
    if (running.size >= WORKERS) break;
    // the files the group would start on: its prerequisites count only when
    // they passed on these same files
    const before = observe();
    if (before === undefined) {
      console.log(`regression: ${unobserved}, so ${c.id} and every group after it do not start`);
      break;
    }
    const missing = c.requires.filter((r) => !greenNow(r));
    if (missing.some((r) => ended.get(r) === "failed" || blocked.has(r) || !selected.has(r))) {
      // a failed, blocked or unselected prerequisite: the group stays blocked in this run
      blocked.set(c.id, missing);
      console.log(`regression: ${c.id} blocked by ${missing.join(", ")}`);
      continue;
    }
    if (missing.length) continue;
    const lock = c.lock ?? c.stack;
    if (lock && [...running.values()].some((r) => (r.case.lock ?? r.case.stack) === lock)) continue;
    const need = state.memory[c.id] ?? c.memoryGB;
    const free = availableGB();
    if (running.size > 0 && free - need < RESERVE_GB) {
      console.log(`regression: ${c.id} waits, ${free.toFixed(1)}GB available, it needs ${need}GB and ${RESERVE_GB}GB stay free`);
      continue;
    }
    const startedAt = Date.now();
    const runKind = kind(c.id);
    state.running.push(c.id);
    save(state);
    console.log(`\n=== regression ${runKind}: ${c.id} (npm run ${c.script}), ${free.toFixed(1)}GB available`);
    running.set(c.id, { case: c, promise: runCase(c).then((code) => ({ c, code, startedAt, runKind, before })) });
  }
  if (running.size === 0) break;
  // the next start waits for a group to end: its slot, its stack or its memory
  const { c, code, startedAt, runKind, before } = await Promise.race([...running.values()].map((r) => r.promise));
  running.delete(c.id);
  // a group passes only on files that did not change while it ran; a change,
  // also one written back byte for byte, leaves no pass to reuse, and files
  // that could not be observed after it leave none either
  const after = observe();
  const outcome = code !== 0 ? "failed" : after === undefined ? "unobserved" : before === after ? "passed" : "invalidated";
  const record = { id: c.id, kind: runKind, source: before, ...(after === undefined ? { observation: unobserved } : before === after ? {} : { sourceAfter: after }), seconds: Math.round((Date.now() - startedAt) / 1000), exit: code, outcome, memoryGB: state.memory[c.id] ?? null };
  state.attempts.push(record);
  state.last[c.id] = record;
  ended.set(c.id, outcome === "passed" ? "passed" : "failed");
  state.running = state.running.filter((id) => id !== c.id);
  save(state);
  console.log(`=== regression: ${c.id} ${outcome} in ${record.seconds}s${record.memoryGB ? `, peak ${record.memoryGB}GB` : ""}${outcome === "invalidated" ? `; the files changed while it ran (${before.slice(0, 12)} → ${after.slice(0, 12)})` : ""}${outcome === "unobserved" ? `; ${unobserved}` : ""}`);
}
release();

// the verdict counts only passes on the files the run ends with, and none
// when the files could not be observed in this run
observe();
const green = unobserved ? [] : IDS.filter(greenNow);
const failed = IDS.filter((id) => ["failed", "invalidated", "unobserved"].includes(state.last[id]?.outcome));
const approved = !unobserved && green.length === IDS.length;
const pct = (n) => `${((100 * n) / IDS.length).toFixed(0)}%`;
if (unobserved) console.log(`\nregression: ${unobserved}, so no group counts as passed`);
console.log(`\nregression: files ${current.slice(0, 12)}${current === startSource ? "" : `, changed during the run from ${startSource.slice(0, 12)}`}`);
console.log(`regression: ${green.length}/${IDS.length} passed on the current files (${pct(green.length)}), ${failed.length} failed or invalidated (${pct(failed.length)})${failed.length ? `: ${failed.join(", ")}` : ""}, ${IDS.length - green.length - failed.length} pending or blocked; selected ${selected.size}${expanded.length ? `, added as prerequisite: ${expanded.join(", ")}` : ""}; journal ${JOURNAL}`);
console.log(approved ? "regression: APPROVED, every group passed on the current files" : "regression: NOT approved yet");
process.exit(!unobserved && [...selected].every(greenNow) ? 0 : 1);
