# Open tasks

Each task records its date, status and requester, newest first. Remove an entry when its implementation is complete, its feature is listed in [FEATURES.md](FEATURES.md), and its tests pass and are listed in [TESTS.md](TESTS.md).

## Maintainer orders

## Other tasks

- 2026-12-14, open, development/coder/ai: after the 1.1.18 release, at machine-queue priority 1 and together with hermes 1.0.18, replace the simulated OpenCode servers `tests/opencode-busy-server.cjs` and `tests/opencode-slow-wait.cjs` of `tests/opencode-delegation.sh` with the cases a real OpenCode 2 server can stage.
- 2026-12-13, open, development/coder/ai: after the 1.1.18 release, at machine-queue priority 1, replace the simulated model provider `tests/openai-stub.cjs` in `tests/gateway-image.sh`, `tests/hindsight-banks.sh`, `tests/opencode-delegation.sh`, `tests/opencode-local.sh`, `tests/state-migration.sh` and `tests/stack-ownership.sh` with the real Ollama model qwen3:0.6b with a fixed seed, as the forward-auth stack does.
