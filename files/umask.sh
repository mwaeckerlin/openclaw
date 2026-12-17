# OPENCLAW_UMASK: the umask of the processes that write the agent's
# workspace, an octal number from 0 to 0777 such as 0007; unset or empty keeps
# the default of the image. Sourced by the entrypoints and the openclaw command.

# check_umask: fails with a message naming the setting when OPENCLAW_UMASK is
# set to anything but an octal umask from 0 to 0777
check_umask() {
  case "${OPENCLAW_UMASK:-}" in
    *[!0-7]* | ?????* | [1-7]???)
      echo "ERROR: OPENCLAW_UMASK must be an octal umask from 0 to 0777, such as 0007, or empty." >&2
      return 1
      ;;
  esac
}

# apply_umask: check_umask, then sets the umask of this shell and of
# everything it starts
apply_umask() {
  check_umask || return 1
  if [ -n "${OPENCLAW_UMASK:-}" ]; then
    umask "${OPENCLAW_UMASK}"
  fi
}
