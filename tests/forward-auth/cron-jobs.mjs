// The cron jobs of tests/forward-auth.sh, and the call that shows a removed
// device refused, run inside the container of the MCP
// gateway: its address is a trusted proxy of the gateway, its user
// openclaw-mcp-gateway gets operator.admin, and its own Gateway RPC client
// with its device identity calls the gateway, as the MCP gateway does. The
// MCP tools take no command payload, and OpenClaw creates command jobs through
// its CLI or its Gateway API only.
//
//   add      creates two one-shot jobs that fire 15s from now and deliver
//            nowhere: an agent turn in an isolated session and a command job
//            that runs node in the gateway; prints `JOBS <agent id> <command
//            id> <time in ms>`
//   check <agent id> <command id> <time in ms>
//            reads the run history of both jobs every 2s until each has a
//            finished run, for at most 300s from the start of the check, and
//            prints one line per job, `PASS <name>` or `FAIL <name>: <cause>`,
//            with the run record; exit 0 when both passed
//   list     reads the job list, as any call of the MCP gateway does; prints
//            `LISTED <number of jobs>`, or `FAIL cron_jobs_list: <error>` with
//            exit 1 when the gateway refuses the call
//
// Started with `node --input-type=module -e "$(cat cron-jobs.mjs)" <args>`.
import { callGatewayRpc } from "/app/dist/gateway-rpc.js"
import { loadGatewayConfig } from "/app/dist/commands.js"
import { loadDeviceIdentityFromEnv } from "/app/dist/device-identity.js"

// the gateway refuses a request of a trusted proxy with 403 when it names no
// client, or one on loopback or a trusted proxy; the MCP gateway names the
// address of its MCP client, and this script names an address of TEST-NET-1
const gateway = { ...loadGatewayConfig(), clientAddress: "192.0.2.10" }
const identity = loadDeviceIdentityFromEnv()
const rpc = (method, params) => callGatewayRpc(gateway, method, params, 30_000, identity)
const [action, ...args] = process.argv.slice(1)
// what the command job prints; it does not stand in what the job sends, so an
// echo of the job passes nothing
const COMMAND_OUTPUT = "cron-command-ran"
// the scheduler arms its timer for 60s at most, and a loaded machine adds to it
const LATEST_START_MS = 120_000
// qwen3:0.6b on the CPU of a loaded runner can need minutes for the turn
const CHECK_MS = 300_000

async function add() {
  const atMs = Date.now() + 15_000
  const at = new Date(atMs).toISOString()
  const common = { schedule: { kind: "at", at }, sessionTarget: "isolated", wakeMode: "now", delivery: { mode: "none" } }
  // the light context, no tools (toolsAllow: [], so the prompt carries no tool
  // schemas) and /no_think, which qwen3 answers without thinking first, keep
  // the turn short on the CPU
  const agent = await rpc("cron.add", {
    ...common,
    name: "forward-auth cron agent turn",
    payload: { kind: "agentTurn", message: "Report the scheduled check in one sentence. /no_think", lightContext: true, toolsAllow: [] },
  })
  const command = await rpc("cron.add", {
    ...common,
    name: "forward-auth cron command",
    payload: { kind: "command", argv: ["node", "-e", 'console.log(["cron", "command", "ran"].join("-"))'] },
  })
  if (!agent?.id || !command?.id) throw new Error(`cron.add returned no job id: ${JSON.stringify({ agent, command })}`)
  console.log(`JOBS ${agent.id} ${command.id} ${atMs}`)
}

// the finished run of a job, or undefined while it has none; a failed read
// is kept in lastError and asked again at the next poll
let lastError = ""
async function finished(id) {
  try {
    const page = await rpc("cron.runs", { id, limit: 10 })
    return (page?.entries ?? []).find((entry) => entry.action === "finished")
  } catch (error) {
    lastError = `cron.runs of ${id}: ${error?.message ?? error}`
    return undefined
  }
}

async function check(agentId, commandId, atMs) {
  const runs = {}
  const deadline = Date.now() + CHECK_MS
  while (!(runs.agent && runs.command) && Date.now() < deadline) {
    runs.agent ??= await finished(agentId)
    runs.command ??= await finished(commandId)
    if (!(runs.agent && runs.command)) await new Promise((resolve) => setTimeout(resolve, 2_000))
  }
  // a run of the scheduler starts at the time of the job, at most 1s before it
  // as the clocks of the gateway and of this container are read apart, and
  // within LATEST_START_MS after it. runAtMs of a finished run is its start:
  // OpenClaw 2026.12.10 writes runAtMs: startedAt beside durationMs: endedAt -
  // startedAt (/app/dist/run-result-*.mjs)
  const onTime = (run) => typeof run.runAtMs === "number" && run.runAtMs >= Number(atMs) - 1_000
    && run.runAtMs <= Number(atMs) + LATEST_START_MS
  const verdicts = [
    // the answer of the model is its last text, which the run keeps as summary
    ["cron_agent_turn_runs_at_its_time", runs.agent, (run) => run.status === "ok" && onTime(run) && String(run.summary ?? "").trim().length > 0],
    ["cron_command_runs_at_its_time", runs.command, (run) => run.status === "ok" && onTime(run) && String(run.summary ?? "").includes(COMMAND_OUTPUT)
      && (run.diagnostics?.entries ?? []).some((entry) => entry.exitCode === 0)],
  ]
  let failed = 0
  for (const [name, run, ok] of verdicts) {
    if (run && ok(run)) {
      console.log(`PASS ${name}: ${JSON.stringify(run).slice(0, 600)}`)
    } else {
      failed += 1
      console.log(`FAIL ${name}: ${run ? JSON.stringify(run).slice(0, 1200) : `no finished run within ${CHECK_MS / 1000}s of the check, for the job time ${new Date(Number(atMs)).toISOString()}${lastError ? `; last error: ${lastError}` : ""}`}`)
    }
  }
  process.exit(failed ? 1 : 0)
}

try {
  if (action === "add" && args.length === 0) await add()
  else if (action === "check" && args.length === 3) await check(...args)
  else if (action === "list" && args.length === 0) console.log(`LISTED ${(await rpc("cron.list", {}))?.jobs?.length ?? 0}`)
  else throw new Error(`usage: add | check <agent id> <command id> <time in ms> | list; got ${JSON.stringify(process.argv.slice(1))}`)
  process.exit(0)
} catch (error) {
  console.log(`FAIL cron_jobs_${action ?? "call"}: ${error?.message ?? error}`)
  process.exit(1)
}
