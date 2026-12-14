// Source contract of tests/regression.mjs, with the real command line in a
// temporary git checkout and a fake `npm` first in PATH that records which
// group runs and, on demand, writes a file while a group runs: a pass counts
// only for the files the group started and ended on, a group starts only on
// prerequisites that passed on its own files, the verdict counts only for
// the files the run ends with, files that git cannot list start nothing and
// pass nothing, one invocation at a time holds the lock of the journal, and a
// CI runner (CI=true) runs one group at a time. No test group of the project
// runs.
//
// Usage: node tests/regression-source.mjs
import { spawn, spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const REGRESSION = resolve(dirname(fileURLToPath(import.meta.url)), "regression.mjs");
const ROOT = mkdtempSync(join(tmpdir(), "regression-source-"));
const WORK = join(ROOT, "checkout");
const BIN = join(ROOT, "bin");
const RECORD = join(ROOT, "record.log");
const CONTROL = join(ROOT, "control.json");
const JOURNAL = join(ROOT, "journal", "regression.json");
let passed = 0;
const failed = [];

mkdirSync(WORK);
mkdirSync(BIN);
spawnSync("git", ["init", "-q"], { cwd: WORK });
writeFileSync(join(WORK, "source.txt"), "state A\n");
// the fake npm: `npm run <script>` appends the script to the record; for the
// script control.json names under `write`, it writes the given text into
// source.txt while the group runs; for the script it names under `hold`, it
// waits, at most 60s, until the file named there exists
writeFileSync(join(BIN, "npm"), `#!/usr/bin/env node
const { appendFileSync, existsSync, readFileSync, writeFileSync } = require("node:fs");
const script = process.argv[3];
appendFileSync(${JSON.stringify(RECORD)}, script + "\\n");
const control = JSON.parse(readFileSync(${JSON.stringify(CONTROL)}, "utf8"));
if (control.write && control.write.script === script) writeFileSync("source.txt", control.write.text);
if (control.hold && control.hold.script === script) {
  const pause = new Int32Array(new SharedArrayBuffer(4));
  for (let waited = 0; waited < 60000 && !existsSync(control.hold.until); waited += 50) Atomics.wait(pause, 0, 0, 50);
}
`);
chmodSync(join(BIN, "npm"), 0o755);
const env = { ...process.env, PATH: `${BIN}:${process.env.PATH}`, REGRESSION_JOURNAL: JOURNAL, REGRESSION_WORKERS: "1", REGRESSION_MEMORY_RESERVE_GB: "0" };
const groups = spawnSync("node", [REGRESSION, "--list"], { encoding: "utf8" }).stdout
  .split("\n").filter(Boolean).map((line) => line.match(/^\d+ (\S+) \(npm run (\S+);/)).map((m) => ({ id: m[1], script: m[2] }));
const scriptOf = (id) => groups.find((g) => g.id === id).script;
const all = groups.map((g) => g.script);

/** one real invocation with the given control: its status, output, the scripts it ran and the journal */
function invoke(control) {
  writeFileSync(CONTROL, JSON.stringify(control));
  writeFileSync(RECORD, "");
  const result = spawnSync("node", [REGRESSION], { cwd: WORK, env, encoding: "utf8" });
  return { status: result.status, output: `${result.stdout}${result.stderr}`, ran: readFileSync(RECORD, "utf8").split("\n").filter(Boolean),
    journal: JSON.parse(readFileSync(JOURNAL, "utf8")) };
}

function check(name, ok, detail) {
  if (ok) {
    passed += 1;
    console.log(`  PASS  ${name}`);
  } else {
    failed.push(name);
    console.log(`  FAIL  ${name}: ${detail}`);
  }
}

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const approved = (run) => run.output.includes("regression: APPROVED");

console.log("==> Source contract: tests/regression.mjs");
try {
  const docs = scriptOf("docs");
  const unit = scriptOf("unit");

  // unchanged files: every group passes, the run is approved, and the next run
  // has nothing left to do
  const firstRun = invoke({});
  check("unchanged_files_are_approved", firstRun.status === 0 && approved(firstRun) && same([...firstRun.ran].sort(), [...all].sort()), `exit ${firstRun.status}, ran ${firstRun.ran.join(" ")}`);
  const again = invoke({});
  check("unchanged_files_run_nothing_again", again.status === 0 && approved(again) && same(again.ran, []), `exit ${again.status}, ran ${again.ran.join(" ")}`);

  // a change while docs runs: docs leaves no pass, and the run is not approved
  // for files that no longer exist; the change before the run makes every group due again
  writeFileSync(join(WORK, "source.txt"), "state A2\n");
  const changed = invoke({ write: { script: docs, text: "state B\n" } });
  const docsRecord = changed.journal.last.docs;
  check("change_during_a_group_is_not_approved", changed.status !== 0 && !approved(changed) && docsRecord.outcome === "invalidated" && docsRecord.source !== docsRecord.sourceAfter,
    `exit ${changed.status}, docs ${JSON.stringify(docsRecord)}`);
  // the next run measures again: everything passes on state B
  const settled = invoke({});
  check("next_run_reruns_only_the_invalidated_group", settled.status === 0 && approved(settled) && same(settled.ran, [docs]), `exit ${settled.status}, ran ${settled.ran.join(" ")}`);

  // the same content written back while unit runs: the modification time
  // changed, so unit leaves no pass, and the next run starts with it; the groups
  // before it passed on the files before the write and run in the catch-up after it
  writeFileSync(join(WORK, "source.txt"), "state C\n");
  const restored = invoke({ write: { script: unit, text: "state C\n" } });
  const unitRecord = restored.journal.last.unit;
  check("byte_identical_restore_invalidates_the_group", restored.status !== 0 && !approved(restored) && unitRecord.outcome === "invalidated",
    `exit ${restored.status}, unit ${JSON.stringify(unitRecord)}`);
  const resumed = invoke({});
  check("resume_reruns_the_invalidated_group_first", resumed.status === 0 && approved(resumed) && resumed.ran[0] === unit,
    `exit ${resumed.status}, ran ${resumed.ran.join(" ")}`);

  // a file edited and written back between two runs: its modification time
  // changed, so every group runs again, and the run is approved
  writeFileSync(join(WORK, "source.txt"), "state D\n");
  writeFileSync(join(WORK, "source.txt"), "state C\n");
  const edited = invoke({});
  check("edit_and_restore_between_runs_runs_the_groups_again", edited.status === 0 && approved(edited) && same([...edited.ran].sort(), [...all].sort()),
    `exit ${edited.status}, ran ${edited.ran.join(" ")}`);

  // a change after build passed and before image is admitted: a fake git first
  // in PATH changes source.txt on the first listing of the files after the
  // journal shows build passed, which is the measurement image is admitted on;
  // image must not start on the pass of other files, and the resumed run builds
  // again before image
  const build = scriptOf("build");
  const image = scriptOf("image");
  const SECOND = join(ROOT, "second");
  const GIT_BIN = join(ROOT, "git-bin");
  const ARMED = join(ROOT, "armed");
  const CHANGED = join(ROOT, "changed");
  const realGit = spawnSync("bash", ["-c", "command -v git"], { encoding: "utf8" }).stdout.trim();
  mkdirSync(SECOND);
  mkdirSync(GIT_BIN);
  spawnSync("git", ["init", "-q"], { cwd: SECOND });
  writeFileSync(join(SECOND, "source.txt"), "state A\n");
  writeFileSync(join(GIT_BIN, "git"), `#!/usr/bin/env node
const { existsSync, readFileSync, writeFileSync } = require("node:fs");
const { spawnSync } = require("node:child_process");
if (process.argv[2] === "ls-files" && existsSync(${JSON.stringify(ARMED)}) && !existsSync(${JSON.stringify(CHANGED)})) {
  try {
    const journal = JSON.parse(readFileSync(process.env.REGRESSION_JOURNAL, "utf8"));
    if (journal.last && journal.last.build && journal.last.build.outcome === "passed") {
      writeFileSync("source.txt", "state B\\n");
      writeFileSync(${JSON.stringify(CHANGED)}, "1");
    }
  } catch {}
}
const result = spawnSync(${JSON.stringify(realGit)}, process.argv.slice(2), { stdio: "inherit" });
process.exit(result.status ?? 1);
`);
  chmodSync(join(GIT_BIN, "git"), 0o755);
  const secondEnv = { ...env, PATH: `${GIT_BIN}:${env.PATH}`, REGRESSION_JOURNAL: join(ROOT, "second-journal", "regression.json") };
  const second = (armed) => {
    writeFileSync(CONTROL, "{}");
    writeFileSync(RECORD, "");
    if (armed) writeFileSync(ARMED, "1"); else rmSync(ARMED, { force: true });
    const result = spawnSync("node", [REGRESSION, "--from", "image", "--to", "image"], { cwd: SECOND, env: secondEnv, encoding: "utf8" });
    return { status: result.status, ran: readFileSync(RECORD, "utf8").split("\n").filter(Boolean),
      journal: JSON.parse(readFileSync(secondEnv.REGRESSION_JOURNAL, "utf8")) };
  };
  const gap = second(true);
  check("dependent_does_not_start_on_a_prerequisite_of_other_files",
    existsSync(CHANGED) && gap.status !== 0 && same(gap.ran, [build]) && gap.journal.last.image === undefined,
    `exit ${gap.status}, ran ${gap.ran.join(" ")}, image ${JSON.stringify(gap.journal.last.image)}`);
  const rebuilt = second(false);
  check("resume_builds_again_before_the_dependent",
    rebuilt.status === 0 && same(rebuilt.ran, [build, image]) && rebuilt.journal.last.image.source === rebuilt.journal.last.build.source,
    `exit ${rebuilt.status}, ran ${rebuilt.ran.join(" ")}`);

  // the observation of the files fails: a fake git first in PATH ends `git
  // ls-files` with 128 always, or once the record shows that a group ran, which
  // is the measurement after that group; mode "off" passes every call to git
  const THIRD = join(ROOT, "third");
  const OBSERVE_BIN = join(ROOT, "observe-bin");
  const MODE = join(ROOT, "observe-mode");
  mkdirSync(THIRD);
  mkdirSync(OBSERVE_BIN);
  spawnSync("git", ["init", "-q"], { cwd: THIRD });
  writeFileSync(join(THIRD, "source.txt"), "state A\n");
  writeFileSync(join(OBSERVE_BIN, "git"), `#!/usr/bin/env node
const { readFileSync } = require("node:fs");
const { spawnSync } = require("node:child_process");
const mode = readFileSync(${JSON.stringify(MODE)}, "utf8");
const ran = readFileSync(${JSON.stringify(RECORD)}, "utf8").trim() !== "";
if (process.argv[2] === "ls-files" && (mode === "always" || (mode === "after-a-group" && ran))) {
  process.stderr.write("fatal: not a git repository\\n");
  process.exit(128);
}
const result = spawnSync(${JSON.stringify(realGit)}, process.argv.slice(2), { stdio: "inherit" });
process.exit(result.status ?? 1);
`);
  chmodSync(join(OBSERVE_BIN, "git"), 0o755);
  const thirdEnv = { ...env, PATH: `${OBSERVE_BIN}:${env.PATH}`, REGRESSION_JOURNAL: join(ROOT, "third-journal", "regression.json") };
  const third = (mode, ...args) => {
    writeFileSync(MODE, mode);
    writeFileSync(CONTROL, "{}");
    writeFileSync(RECORD, "");
    const result = spawnSync("node", [REGRESSION, ...args], { cwd: THIRD, env: thirdEnv, encoding: "utf8" });
    return { status: result.status, output: `${result.stdout}${result.stderr}`, ran: readFileSync(RECORD, "utf8").split("\n").filter(Boolean),
      journal: existsSync(thirdEnv.REGRESSION_JOURNAL) ? JSON.parse(readFileSync(thirdEnv.REGRESSION_JOURNAL, "utf8")) : undefined };
  };
  const blind = third("always");
  check("failed_git_observation_starts_nothing_and_approves_nothing",
    blind.status !== 0 && same(blind.ran, []) && !approved(blind) && blind.output.includes("could not be listed") && blind.journal === undefined,
    `exit ${blind.status}, ran ${blind.ran.join(" ")}: ${blind.output.trim().split("\n").slice(-3).join(" | ")}`);
  const cut = third("after-a-group", "--from", "docs", "--to", "docs");
  check("failed_git_observation_after_a_group_leaves_no_pass",
    cut.status !== 0 && same(cut.ran, [docs]) && !approved(cut) && cut.journal?.last.docs?.outcome === "unobserved",
    `exit ${cut.status}, ran ${cut.ran.join(" ")}, docs ${JSON.stringify(cut.journal?.last.docs)}`);
  const seen = third("off", "--from", "docs", "--to", "docs");
  check("successful_git_observation_through_the_same_fake_passes",
    seen.status === 0 && same(seen.ran, [docs]) && seen.journal?.last.docs?.outcome === "passed",
    `exit ${seen.status}, ran ${seen.ran.join(" ")}, docs ${JSON.stringify(seen.journal?.last.docs)}`);

  // one run at a time, by an exclusive flock on <journal>.lock: a second
  // invocation while the first holds it, and an invocation while another
  // process holds it under an old timestamp, are refused before they change
  // anything; a lock file that nobody holds is taken whatever it contains
  const FOURTH = join(ROOT, "fourth");
  const RELEASE = join(ROOT, "release");
  mkdirSync(FOURTH);
  spawnSync("git", ["init", "-q"], { cwd: FOURTH });
  writeFileSync(join(FOURTH, "source.txt"), "state A\n");
  const fourthEnv = { ...env, REGRESSION_JOURNAL: join(ROOT, "fourth-journal", "regression.json") };
  const LOCK_FILE = `${fourthEnv.REGRESSION_JOURNAL}.lock`;
  const fourth = (...args) => {
    const result = spawnSync("node", [REGRESSION, ...args], { cwd: FOURTH, env: fourthEnv, encoding: "utf8" });
    return { status: result.status, output: `${result.stdout}${result.stderr}`, ran: readFileSync(RECORD, "utf8").split("\n").filter(Boolean) };
  };
  const pause = (ms) => new Promise((done) => setTimeout(done, ms));
  const until = async (ok) => { for (let waited = 0; waited < 30000 && !ok(); waited += 50) await pause(50); return ok(); };
  const ended = (child) => new Promise((done) => child.on("close", (code) => done(code)));

  writeFileSync(CONTROL, JSON.stringify({ hold: { script: docs, until: RELEASE } }));
  writeFileSync(RECORD, "");
  const holder = spawn("node", [REGRESSION, "--from", "docs", "--to", "docs"], { cwd: FOURTH, env: fourthEnv, stdio: ["ignore", "pipe", "pipe"] });
  let holderOutput = "";
  holder.stdout.on("data", (chunk) => { holderOutput += chunk; });
  holder.stderr.on("data", (chunk) => { holderOutput += chunk; });
  const holderEnded = ended(holder);
  const started = await until(() => readFileSync(RECORD, "utf8").includes(docs));
  const journalBefore = readFileSync(fourthEnv.REGRESSION_JOURNAL, "utf8");
  const overlap = fourth("--from", "unit", "--to", "unit");
  const journalUnchanged = readFileSync(fourthEnv.REGRESSION_JOURNAL, "utf8") === journalBefore;
  writeFileSync(RELEASE, "1");
  const holderStatus = await holderEnded;
  check("overlapping_invocation_is_refused_while_the_first_runs",
    started && overlap.status === 2 && overlap.output.includes("another regression of this project runs") && same(overlap.ran, [docs]) && journalUnchanged,
    `started ${started}, second exit ${overlap.status}, ran ${overlap.ran.join(" ")}, journal unchanged ${journalUnchanged}: ${overlap.output.trim()}`);
  check("first_invocation_passes_after_the_refused_overlap",
    holderStatus === 0 && holderOutput.includes("=== regression: docs passed"),
    `exit ${holderStatus}: ${holderOutput.trim().split("\n").slice(-3).join(" | ")}`);

  // a live holder under a timestamp of ten minutes ago
  writeFileSync(CONTROL, "{}");
  writeFileSync(RECORD, "");
  writeFileSync(LOCK_FILE, String(Date.now() - 600_000));
  // the holder is one process that takes the flock on its own descriptor and
  // ends, which frees the lock, once the file LET_GO exists, after 60s at most
  const LET_GO = join(ROOT, "let-go");
  const live = spawn("node", ["-e", `const { existsSync, openSync } = require("node:fs");
const fd = openSync(process.argv[1], "a");
require("node:child_process").spawnSync("flock", ["-x", "3"], { stdio: ["ignore", "inherit", "inherit", fd] });
const started = Date.now();
const timer = setInterval(() => { if (existsSync(process.argv[2]) || Date.now() - started > 60000) clearInterval(timer); }, 50);`, LOCK_FILE, LET_GO], { stdio: "ignore" });
  const liveEnded = ended(live);
  const held = await until(() => spawnSync("flock", ["-n", LOCK_FILE, "true"]).status === 1);
  const aged = fourth("--from", "unit", "--to", "unit");
  writeFileSync(LET_GO, "1");
  await liveEnded;
  check("held_lock_with_an_aged_timestamp_is_refused",
    held && aged.status === 2 && aged.output.includes("another regression of this project runs") && same(aged.ran, []),
    `held ${held}, exit ${aged.status}, ran ${aged.ran.join(" ")}: ${aged.output.trim()}`);

  // a lock file nobody holds, written a moment ago
  writeFileSync(RECORD, "");
  writeFileSync(LOCK_FILE, String(Date.now()));
  const free = fourth("--from", "unit", "--to", "unit");
  check("free_lock_file_with_a_fresh_timestamp_is_taken",
    free.status === 0 && same(free.ran, [unit]) && existsSync(LOCK_FILE),
    `exit ${free.status}, ran ${free.ran.join(" ")}: ${free.output.trim().split("\n").slice(-3).join(" | ")}`);

  // two workers: outside CI the second group starts while the first one holds;
  // on a CI runner (CI=true) it waits for the first to end, also with
  // REGRESSION_WORKERS=2
  for (const ci of [false, true]) {
    const FIFTH = join(ROOT, `fifth-${ci}`);
    const LET_DOCS_GO = join(ROOT, `let-docs-go-${ci}`);
    mkdirSync(FIFTH);
    spawnSync("git", ["init", "-q"], { cwd: FIFTH });
    writeFileSync(join(FIFTH, "source.txt"), "state A\n");
    const fifthEnv = { ...env, REGRESSION_WORKERS: "2", REGRESSION_JOURNAL: join(ROOT, `fifth-journal-${ci}`, "regression.json") };
    delete fifthEnv.CI;
    if (ci) fifthEnv.CI = "true";
    writeFileSync(CONTROL, JSON.stringify({ hold: { script: docs, until: LET_DOCS_GO } }));
    writeFileSync(RECORD, "");
    const run = spawn("node", [REGRESSION, "--from", "docs", "--to", "unit"], { cwd: FIFTH, env: fifthEnv, stdio: ["ignore", "pipe", "pipe"] });
    let output = "";
    run.stdout.on("data", (chunk) => { output += chunk; });
    run.stderr.on("data", (chunk) => { output += chunk; });
    const runEnded = ended(run);
    const ran = () => readFileSync(RECORD, "utf8").split("\n").filter(Boolean);
    const docsStarted = await until(() => ran().includes(docs));
    // the second group starts in the same pass as the first, so 2s is ample
    if (!ci) await until(() => ran().includes(unit));
    else await pause(2000);
    const whileDocsHeld = ran();
    writeFileSync(LET_DOCS_GO, "1");
    const status = await runEnded;
    const name = ci ? "ci_runner_runs_one_group_at_a_time" : "two_workers_run_groups_together_outside_ci";
    // two groups started together may write the record in either order
    const sorted = (list) => [...list].sort();
    const want = ci ? [docs] : sorted([docs, unit]);
    const ranAll = ci ? ran() : sorted(ran());
    check(name, docsStarted && same(ci ? whileDocsHeld : sorted(whileDocsHeld), want) && status === 0
      && same(ranAll, ci ? [docs, unit] : sorted([docs, unit])),
      `while ${docs} held: ${whileDocsHeld.join(" ")}; exit ${status}, ran ${ran().join(" ")}: ${output.trim().split("\n").slice(-3).join(" | ")}`);
  }
} finally {
  rmSync(ROOT, { recursive: true, force: true });
}

console.log(`\n==> Source contract results: ${passed} passed, ${failed.length} failed`);
if (failed.length) {
  console.log(`==> Failed contracts: ${failed.join(" ")}`);
  process.exit(1);
}
