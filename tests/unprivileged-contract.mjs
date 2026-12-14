// Contract: every container of the compose files of this project and every
// image its Dockerfiles build runs unprivileged, unless ROOT_REQUIRED names it
// with its reason.
//
// Each compose configuration is rendered with `docker compose config`, so the
// overrides and anchors count; nothing is built or started. An explicit `user:`
// decides; `0`, `0:<group>`, `root` and `root:<group>` are root. Without it, a
// built service runs as the last USER of the final stage of its Dockerfile,
// following the stages it derives from, and a service or stage without a USER
// runs as its base image does: a tag of this project as its Dockerfile here, a
// base of BASE_USERS as listed there, any other mwaeckerlin image as its own
// project asserts, and any other image fails. The controls at the end render
// fixtures that must fail or pass.
//
// Usage: node tests/unprivileged-contract.mjs
import { execFileSync } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");

// what may run as root, and why; a service by its name, a Dockerfile by its path
const ROOT_REQUIRED = {
  "openclaw-sandbox": "sshd of mwaeckerlin/sandbox-base starts the SSH sessions of the agent user somebody, which needs root",
  "Dockerfile.sandbox": "the sandbox image runs sshd as mwaeckerlin/sandbox-base does, see openclaw-sandbox",
};

// the user of a base image that sets none in this project, from its own Dockerfile
const BASE_USERS = {
  "openclaw/openclaw:latest": "node",
  "mwaeckerlin/sandbox-base:latest": "root",
};

// the images this project builds, by their Dockerfile
const PRODUCTS = {
  "mwaeckerlin/openclaw:gateway": "Dockerfile.gateway",
  "mwaeckerlin/openclaw:sandbox": "Dockerfile.sandbox",
  "mwaeckerlin/openclaw:alert-relay": "Dockerfile.alert-relay",
};
// the private tags of a test stack (tests/stack.sh), each built from the Dockerfile of its product
const PRIVATE_PRODUCTS = {
  OPENCLAW_E2E_GATEWAY_IMAGE: "mwaeckerlin/openclaw:gateway",
  OPENCLAW_E2E_SANDBOX_IMAGE: "mwaeckerlin/openclaw:sandbox",
  OPENCLAW_E2E_ALERT_RELAY_IMAGE: "mwaeckerlin/openclaw:alert-relay",
};

// the compose configurations: the files rendered together, the first one names the configuration
const CONFIGURATIONS = [
  ["docker-compose.yml"],
  ["docker-compose.yml", "tests/stack-override.yml"],
  ["docker-compose.yml", "tests/private-image.yml"],
  ["tests/opencode-local.yml"],
  ["tests/mcp-servers.yml"],
  ["tests/oidc/docker-compose.yml"],
  ["tests/forward-auth/docker-compose.yml"],
  ["tests/subscription/docker-compose.yml"],
];

let passed = 0;
let failed = 0;
const failedNames = [];
const pass = (name) => { passed += 1; console.log(`  PASS  ${name}`); };
const fail = (name, reason) => { failed += 1; failedNames.push(name); console.log(`  FAIL  ${name}: ${reason}`); };

const isRoot = (user) => {
  const name = String(user).trim().split(":")[0];
  return name === "" || name === "root" || name === "0";
};
const withTag = (image) => (/:[^/]+$/.test(image) ? image : `${image}:latest`);

/** the files below the project with a name the test accepts; build output and dependencies are pruned */
function walk(directory, accept, found = []) {
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    if ([".git", "node_modules", "build"].includes(entry.name)) continue;
    const path = join(directory, entry.name);
    if (entry.isDirectory()) walk(path, accept, found);
    else if (accept(entry.name, path)) found.push(path);
  }
  return found;
}

/** the stages of a Dockerfile: base, name and the USER lines of each */
function stages(text) {
  const result = [];
  for (const line of text.split("\n")) {
    const words = line.trim().split(/\s+/);
    const keyword = words[0]?.toUpperCase();
    if (keyword === "FROM") {
      const rest = words.slice(1).filter((word) => !word.startsWith("--"));
      result.push({ from: rest[0], name: rest[1]?.toUpperCase() === "AS" ? rest[2] : undefined, users: [] });
    } else if (keyword === "USER" && result.length) {
      result.at(-1).users.push(words[1]);
    }
  }
  return result;
}

/** { user, via } of an image, or { error } where it cannot be told */
function imageUser(image, seen = new Set()) {
  // a FROM line is split at blanks, so the message of ${VAR:?message} is cut off
  const variable = /^\$\{(\w+)/.exec(image)?.[1];
  if (variable && PRIVATE_PRODUCTS[variable]) return imageUser(PRIVATE_PRODUCTS[variable], seen);
  const tagged = withTag(image);
  if (PRODUCTS[tagged]) return dockerfileUser(readFileSync(join(ROOT, PRODUCTS[tagged]), "utf8"), PRODUCTS[tagged], seen);
  if (BASE_USERS[tagged]) return { user: BASE_USERS[tagged], via: tagged };
  if (tagged.startsWith("mwaeckerlin/")) return { user: "its own", via: `${tagged}, whose project asserts its user` };
  return { error: `the image ${image} sets its user outside this project` };
}

/** { user, via } of the final stage of a Dockerfile, or { error } */
function dockerfileUser(text, label, seen = new Set()) {
  if (seen.has(label)) return { error: `${label} derives from itself` };
  seen.add(label);
  const all = stages(text);
  if (!all.length) return { error: `${label} has no FROM` };
  for (let index = all.length - 1; index >= 0;) {
    const stage = all[index];
    if (stage.users.length) {
      const user = stage.users.at(-1);
      if (user.includes("$")) return { error: `${label} sets the user from a variable, ${user}` };
      return { user, via: `USER of ${label}` };
    }
    const parent = all.slice(0, index).findLastIndex((other) => other.name === stage.from);
    if (parent === -1) return imageUser(stage.from, seen);
    index = parent;
  }
  return { error: `${label} has no stage` };
}

/** the rendered configuration of compose files as an object */
function render(files, directory) {
  const environment = join(directory, "empty.env");
  writeFileSync(environment, "");
  const args = ["compose", "--env-file", environment, "--profile", "*"];
  for (const file of files) args.push("-f", file);
  args.push("config", "--format", "json", "--no-interpolate", "--no-env-resolution");
  return JSON.parse(execFileSync("docker", args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }));
}

/** the findings of one rendered configuration: [service, verdict, detail] */
function checkConfiguration(config) {
  const verdicts = [];
  for (const [name, service] of Object.entries(config.services ?? {})) {
    let result;
    if (service.user !== undefined && service.user !== null && String(service.user) !== "") {
      result = { user: String(service.user), via: "user: of the service" };
    } else if (service.build) {
      const text = service.build.dockerfile_inline ?? readFileSync(resolve(service.build.context, service.build.dockerfile ?? "Dockerfile"), "utf8");
      const label = service.build.dockerfile_inline ? `the inline Dockerfile of ${name}` : relative(ROOT, resolve(service.build.context, service.build.dockerfile ?? "Dockerfile"));
      result = dockerfileUser(text, label);
    } else if (service.image) {
      result = imageUser(service.image);
    } else {
      result = { error: "neither user, build nor image" };
    }
    if (result.error) verdicts.push([name, "fail", result.error]);
    else if (!isRoot(result.user)) verdicts.push([name, "pass", `${result.user} (${result.via})`]);
    else if (ROOT_REQUIRED[name]) verdicts.push([name, "root", ROOT_REQUIRED[name]]);
    else verdicts.push([name, "fail", `runs as ${result.user} (${result.via})`]);
  }
  return verdicts;
}

console.log("==> Unprivileged contract: the containers and images of this project");

const work = mkdtempSync(join(tmpdir(), "openclaw-unprivileged-"));
try {
  // every compose file of the project is part of a configuration
  const composeFiles = walk(ROOT, (name, path) => /\.ya?ml$/.test(name) && !path.includes(`${join(ROOT, ".github")}`) && /^services:/m.test(readFileSync(path, "utf8")))
    .map((path) => relative(ROOT, path)).sort();
  const covered = new Set(CONFIGURATIONS.flat());
  const missing = composeFiles.filter((file) => !covered.has(file));
  if (missing.length) fail("every_compose_file_is_checked", `not in CONFIGURATIONS: ${missing.join(", ")}`);
  else pass("every_compose_file_is_checked");

  for (const files of CONFIGURATIONS) {
    const name = files.join("+").replace(/[/.]/g, "_");
    let config;
    try {
      config = render(files.map((file) => join(ROOT, file)), work);
    } catch (error) {
      fail(`${name}_renders`, String(error.stderr ?? error.message).trim());
      continue;
    }
    for (const [service, verdict, detail] of checkConfiguration(config)) {
      if (verdict === "pass") pass(`${name}_${service}_runs_unprivileged`);
      else if (verdict === "root") pass(`${name}_${service}_runs_as_root_by_exception`);
      else fail(`${name}_${service}_runs_unprivileged`, detail);
    }
  }

  // every Dockerfile of the project ends with an unprivileged user
  for (const path of walk(ROOT, (name) => /^Dockerfile/.test(name) && !name.endsWith(".dockerignore")).sort()) {
    const label = relative(ROOT, path);
    const result = dockerfileUser(readFileSync(path, "utf8"), label);
    const name = `dockerfile_${label.replace(/[/.]/g, "_")}`;
    if (result.error) fail(`${name}_runs_unprivileged`, result.error);
    else if (!isRoot(result.user)) pass(`${name}_runs_unprivileged`);
    else if (ROOT_REQUIRED[label]) pass(`${name}_runs_as_root_by_exception`);
    else fail(`${name}_runs_unprivileged`, `ends with ${result.user} (${result.via})`);
  }

  // controls: rendered fixtures that must fail or pass
  const controls = [
    ["user_0_fails", 'services:\n  helper:\n    image: alpine\n    user: "0"\n', undefined, "fail"],
    ["user_0_group_fails", 'services:\n  helper:\n    image: alpine\n    user: "0:1000"\n', undefined, "fail"],
    ["user_root_fails", "services:\n  helper:\n    image: alpine\n    user: root\n", undefined, "fail"],
    ["user_root_group_fails", 'services:\n  helper:\n    image: alpine\n    user: "root:root"\n', undefined, "fail"],
    ["foreign_image_without_user_fails", "services:\n  helper:\n    image: alpine\n", undefined, "fail"],
    ["last_user_root_after_the_last_from_fails", "services:\n  helper:\n    build: .\n", "FROM alpine AS one\nUSER nobody\nFROM alpine\nUSER nobody\nUSER root\n", "fail"],
    ["stage_with_root_user_fails", "services:\n  helper:\n    build: .\n", "FROM alpine AS one\nUSER root\nFROM one\n", "fail"],
    ["explicit_user_over_a_root_image_passes", 'services:\n  helper:\n    build: .\n    user: "1000:1000"\n', "FROM alpine\nUSER root\n", "pass"],
    ["last_user_after_the_last_from_passes", "services:\n  helper:\n    build: .\n", "FROM alpine AS one\nUSER root\nFROM alpine\nUSER nobody\n", "pass"],
    ["override_user_counts", "services:\n  helper:\n    image: alpine\n    user: root\n", undefined, "pass", 'services:\n  helper:\n    user: "1000"\n'],
  ];
  for (const [name, compose, dockerfile, expected, override] of controls) {
    const directory = mkdtempSync(join(work, "fixture-"));
    writeFileSync(join(directory, "docker-compose.yml"), compose);
    if (dockerfile) writeFileSync(join(directory, "Dockerfile"), dockerfile);
    const files = [join(directory, "docker-compose.yml")];
    if (override) {
      writeFileSync(join(directory, "override.yml"), override);
      files.push(join(directory, "override.yml"));
    }
    let verdict;
    try {
      verdict = checkConfiguration(render(files, directory))[0][1];
    } catch (error) {
      verdict = `not rendered: ${String(error.stderr ?? error.message).trim()}`;
    }
    if (verdict === expected) pass(`control_${name}`);
    else fail(`control_${name}`, `expected ${expected}, got ${verdict}`);
  }
} finally {
  rmSync(work, { recursive: true, force: true });
}

console.log("");
console.log(`==> Unprivileged contract results: ${passed} passed, ${failed} failed`);
if (failed > 0) {
  console.log(`==> Failed contracts: ${failedNames.join(" ")}`);
  process.exit(1);
}
