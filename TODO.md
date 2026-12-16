# Open tasks

Each task records its date, status and requester, newest first. Remove an entry when its implementation is complete, its feature is listed in [FEATURES.md](FEATURES.md), and its tests pass and are listed in [TESTS.md](TESTS.md).

## Maintainer orders

- 2026-12-16, open, after 1.1.21 is released, Marc through development/coder/ai (per-user homes, «ALLE USER haben seggregierte Daten», «jeder nur seins»): every process of `mwaeckerlin/openclaw:sandbox` and of the gateway that writes the agent's workspace runs with umask 0007, so that a file the agent writes in `/homes/<owner>/ai/agents/<agent>` is group rw for Nextcloud, Jellyfin and Immich through the group ACL. Default or switch, whichever is proven harmless for the existing users. A test shows that a file the sandbox writes is group rw. Diff to development/coder/ai before the commit.

## Other tasks

- 2026-12-14, open, development/coder/ai: at machine-queue priority 1, measure which hop of Traefik, Authentik outpost and gateway ends the chunked body of the gateway's 401 to a forged user header (BUGS.md F18, arm64 Firefox job of run 49206688656), because production serves the same path.
- 2026-12-13, not done by the maintainer's decision for hermes of 2026-12-15, applied to openclaw because a small model answers unreliably, development/coder/ai: replace the simulated model provider `tests/openai-stub.cjs` in `tests/gateway-image.sh`, `tests/hindsight-banks.sh`, `tests/opencode-local.sh`, `tests/state-migration.sh` and `tests/stack-ownership.sh` with the real Ollama model qwen3:0.6b with a fixed seed, as the forward-auth stack does. These tests keep `tests/openai-stub.cjs`; `tests/opencode-delegation.sh` uses the scripted model of `tests/scripted-model` since 1.1.21.
