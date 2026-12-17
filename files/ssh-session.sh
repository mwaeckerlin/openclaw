#!/bin/sh
# openclaw-ssh-session: sshd runs it for every SSH session of the agent
# (ForceCommand). It runs the command of the session as sshd does, with
# <shell> -c <command>, or a login shell without one; a subsystem such as sftp
# arrives as the path of its program and runs the same way.
#
# With OPENCLAW_UMASK set, the write and create commands of OpenClaw's file
# tools run through openclaw-ssh-file-tool, which gives a file they created the
# mode of the umask; unset or empty, every command runs as before.

shell="${SHELL:-/bin/sh}"
command="${SSH_ORIGINAL_COMMAND:-}"
# sshd sets it only because of ForceCommand; the session never had it before
unset SSH_ORIGINAL_COMMAND
[ -n "${command}" ] || exec "${shell}" -l
if [ -n "${OPENCLAW_UMASK:-}" ]; then
  case "${command}" in
    "'/bin/sh' '-c' "*"'openclaw-sandbox-fs' 'write' "* | "'/bin/sh' '-c' "*"'openclaw-sandbox-fs' 'create' "*)
      # -I: no module from the agent's home, which is the working folder
      exec python3 -I /usr/local/lib/openclaw-ssh-file-tool.py "${shell}" "${command}"
      ;;
  esac
fi
exec "${shell}" -c "${command}"
