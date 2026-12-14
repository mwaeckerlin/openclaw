# Sourced by /entrypoint.sh and by the openclaw command of the gateway image,
# so that both see the same variables. Each function takes `verbose` to name
# what it sets.
#
# load_secrets exports each Docker secret of /run/secrets as the variable of
# its name in upper case, `-` as `_`, with each newline of the file written as
# \n; a file whose name gives no variable name is skipped with a message on
# stderr.
load_secrets() {
  for secret in /run/secrets/*; do
    test -e "$secret" || continue
    varname=$(basename "$secret" | tr '[:lower:]-' '[:upper:]_')
    case "$varname" in
      ''|[0-9]*|*[!A-Z0-9_]*)
        echo "WARN: Docker secret $secret gives no variable name, skipped" >&2
        continue
        ;;
    esac
    if [ "$1" = verbose ]; then
      echo "Setting $varname from $secret"
    fi
    export "$varname=$(sed -z 's/\n/\\n/g' "$secret")"
  done
}

# derive_api_keys sets the keys openclaw.json names from the ones a deployment
# gives: OPENCLAW_WHISPER_API_KEY from OPENAI_API_KEY and GEMINI_API_KEY from
# GOOGLE_API_KEY, each only where it is unset
derive_api_keys() {
  if [ -z "$OPENCLAW_WHISPER_API_KEY" ] && [ -n "$OPENAI_API_KEY" ]; then
    export OPENCLAW_WHISPER_API_KEY="$OPENAI_API_KEY"
    if [ "$1" = verbose ]; then
      echo "OPENCLAW_WHISPER_API_KEY set from OPENAI_API_KEY"
    fi
  fi
  if [ -z "$GEMINI_API_KEY" ] && [ -n "$GOOGLE_API_KEY" ]; then
    export GEMINI_API_KEY="$GOOGLE_API_KEY"
    if [ "$1" = verbose ]; then
      echo "GEMINI_API_KEY set from GOOGLE_API_KEY"
    fi
  fi
}
