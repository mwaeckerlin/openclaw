// The cron agent turn of tests/stack-security.sh, run inside the gateway
// container: the CLI of the gateway calls its Gateway RPC on loopback with the
// token the container holds in OPENCLAW_GATEWAY_TOKEN.
//
//   add [<tool>]
//            creates a one-shot job that fires 15s from now and delivers
//            nowhere: an agent turn in an isolated session that may call the
//            tool <tool> only, exec by default. The scripted model of
//            tests/scripted-model calls it with the arguments of its
//            tool-arguments.json: exec runs a command that writes a new UUID
//            to /tmp/openclaw-cron-tool in the sandbox and prints it, write
//            writes a file into the workspace. Then the model replies with
//            «cron tool turn done» and the tool result; prints
//            `JOB <id> <time in ms>`
//   check <id> <time in ms>
//            reads the run history of the job every 2s until it has a finished
//            run, for at most 300s, and prints `RUN <run record>` and
//            `SUMMARY <summary on one line>`; exit 0 when the run ended with
//            status ok and started at the time of the job
//
// Started with `node --input-type=module -e "$(cat cron-tool-turn.mjs)" <args>`.
import { execFileSync } from "node:child_process"

const [action, ...args] = process.argv.slice(1)
// the scheduler arms its timer for 60s at most, and a loaded machine adds to it
const LATEST_START_MS = 120_000
const CHECK_MS = 300_000

function rpc(method, params) {
  if (!process.env.OPENCLAW_GATEWAY_TOKEN) throw new Error("the gateway container holds no OPENCLAW_GATEWAY_TOKEN")
  const output = execFileSync("node", ["openclaw.mjs", "gateway", "call", method, "--params", JSON.stringify(params),
    "--url", "ws://127.0.0.1:18789", "--token", process.env.OPENCLAW_GATEWAY_TOKEN, "--json"], { encoding: "utf8", timeout: 60_000 })
  // the CLI can print log lines before the JSON document
  return JSON.parse(output.slice(output.indexOf("{"), output.lastIndexOf("}") + 1))
}

function add(tool = "exec") {
  if (!/^\w+$/.test(tool)) throw new Error(`the tool must be a name: ${JSON.stringify(tool)}`)
  const atMs = Date.now() + 15_000
  const job = rpc("cron.add", {
    name: `stack-security cron tool turn ${tool}`,
    schedule: { kind: "at", at: new Date(atMs).toISOString() },
    sessionTarget: "isolated",
    wakeMode: "now",
    delivery: { mode: "none" },
    payload: {
      kind: "agentTurn",
      message: `Use the ${tool} tool once. Then reply with exactly: cron tool turn done {tool result}`,
      lightContext: true,
      toolsAllow: [tool],
    },
  })
  if (!job?.id) throw new Error(`cron.add returned no job id: ${JSON.stringify(job)}`)
  console.log(`JOB ${job.id} ${atMs}`)
}

async function check(id, atMs) {
  const deadline = Date.now() + CHECK_MS
  let run
  let lastError = ""
  while (!run && Date.now() < deadline) {
    try {
      run = (rpc("cron.runs", { id, limit: 10 })?.entries ?? []).find((entry) => entry.action === "finished")
    } catch (error) {
      lastError = `cron.runs of ${id}: ${error?.message ?? error}`
    }
    if (!run) await new Promise((resolve) => setTimeout(resolve, 2_000))
  }
  if (!run) {
    console.log(`FAIL no finished run within ${CHECK_MS / 1000}s of the check, for the job time ${new Date(Number(atMs)).toISOString()}${lastError ? `; last error: ${lastError}` : ""}`)
    process.exit(1)
  }
  console.log(`RUN ${JSON.stringify(run).slice(0, 1200)}`)
  console.log(`SUMMARY ${String(run.summary ?? "").replace(/\s+/g, " ").trim()}`)
  // runAtMs of a finished run is its start, at most 1s before the time of the
  // job as the clocks of the gateway and of this process are read apart
  const onTime = typeof run.runAtMs === "number" && run.runAtMs >= Number(atMs) - 1_000 && run.runAtMs <= Number(atMs) + LATEST_START_MS
  process.exit(run.status === "ok" && onTime ? 0 : 1)
}

try {
  if (action === "add" && args.length <= 1) add(...args)
  else if (action === "check" && args.length === 2) await check(...args)
  else throw new Error(`usage: add [<tool>] | check <id> <time in ms>; got ${JSON.stringify(process.argv.slice(1))}`)
  process.exit(0)
} catch (error) {
  console.log(`FAIL ${action ?? "call"}: ${error?.message ?? error}`)
  process.exit(1)
}
