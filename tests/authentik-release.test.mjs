// tests/authentik-release.py, which names the release of Authentik the stacks
// of tests/oidc.sh and tests/forward-auth.sh run, against a local HTTP server
// in place of the GitHub API: the version it prints, the answers it refuses,
// and the token it sends to GitHub only and not on to a redirect.
import { test, before, after } from "node:test"
import assert from "node:assert/strict"
import { execFile } from "node:child_process"
import { createServer } from "node:http"
import { promisify } from "node:util"
import { fileURLToPath } from "node:url"

const HELPER = fileURLToPath(new URL("authentik-release.py", import.meta.url))
const ANSWERS = {
  "/release": { tag_name: "version/2026.11.0" },
  "/candidate": { tag_name: "version/2026.11.0-rc1" },
  "/untagged": { name: "2026.11.0" },
}
// the helper with its GitHub address set to the one in argv[2], so that the
// local server takes the place of GitHub itself
const AS_GITHUB = [
  "import importlib.util, sys",
  "spec = importlib.util.spec_from_file_location('release', sys.argv[1])",
  "release = importlib.util.module_from_spec(spec)",
  "spec.loader.exec_module(release)",
  "release.GITHUB = release.RELEASES = sys.argv[2]",
  "release.main()",
].join("\n")
const requests = []
let server
let port
let base

before(async () => {
  server = createServer((request, response) => {
    requests.push({ url: request.url, host: request.headers.host, authorization: request.headers.authorization })
    // /redirect sends the client on to another host name of the same server
    if (request.url === "/redirect") {
      response.writeHead(302, { Location: `http://localhost:${port}/release` })
      response.end()
      return
    }
    const answer = ANSWERS[request.url]
    response.writeHead(answer ? 200 : 404, { "Content-Type": "application/json" })
    response.end(JSON.stringify(answer ?? { message: "Not Found" }))
  })
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  port = server.address().port
  base = `http://127.0.0.1:${port}`
})

after(() => new Promise((resolve) => server.close(resolve)))

// runs the helper with the releases address and, if given, a token; with
// asGitHub the address also stands for GitHub
const lookup = async (address, token, { asGitHub = false } = {}) => {
  const env = { ...process.env, OPENCLAW_E2E_AUTHENTIK_RELEASES_URL: address }
  // the request goes to the local server, never through a proxy of the workstation
  for (const name of ["GITHUB_TOKEN", "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"]) delete env[name]
  if (token !== undefined) env.GITHUB_TOKEN = token
  const args = asGitHub ? ["-c", AS_GITHUB, HELPER, address] : [HELPER]
  requests.length = 0
  try {
    const { stdout, stderr } = await promisify(execFile)("python3", args, { env })
    return { status: 0, stdout, stderr }
  } catch (error) {
    return { status: error.code, stdout: error.stdout, stderr: error.stderr }
  }
}

test("prints the version of the release and sends the token to no address other than GitHub", async () => {
  const { status, stdout } = await lookup(`${base}/release`, "token-of-the-ci-job")
  assert.equal(status, 0)
  assert.equal(stdout, "2026.11.0\n")
  assert.deepEqual(requests.map(({ authorization }) => authorization), [undefined])
})

test("sends the token to GitHub and not on to the host of a redirect", async () => {
  const { status, stdout, stderr } = await lookup(`${base}/redirect`, "token-of-the-ci-job", { asGitHub: true })
  assert.equal(status, 0, stderr)
  assert.equal(stdout, "2026.11.0\n")
  assert.deepEqual(requests, [
    { url: "/redirect", host: `127.0.0.1:${port}`, authorization: "Bearer token-of-the-ci-job" },
    { url: "/release", host: `localhost:${port}`, authorization: undefined },
  ])
})

test("reads the release without a token", async () => {
  const { status, stdout } = await lookup(`${base}/release`)
  assert.equal(status, 0)
  assert.equal(stdout, "2026.11.0\n")
})

test("stops on a tag that names no version of the form year.month.patch", async () => {
  const { status, stdout, stderr } = await lookup(`${base}/candidate`)
  assert.notEqual(status, 0)
  assert.equal(stdout, "")
  assert.match(stderr, /carries the tag version\/2026\.11\.0-rc1, which names no version/)
})

test("stops on an answer without a tag and names the address", async () => {
  const { status, stderr } = await lookup(`${base}/untagged`)
  assert.notEqual(status, 0)
  assert.ok(stderr.includes(`could not be read from ${base}/untagged`), stderr)
})

test("stops on an address that refuses the request and names it", async () => {
  const { status, stderr } = await lookup(`${base}/missing`)
  assert.notEqual(status, 0)
  assert.ok(stderr.includes(`could not be read from ${base}/missing: HTTP Error 404`), stderr)
})
