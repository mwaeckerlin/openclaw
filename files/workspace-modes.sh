#!/bin/sh
# openclaw-workspace-modes: gives the folders OpenClaw keeps in the agent's
# home, ~/workspaces and the folder of each scope in it (openclaw-ssh-*), the
# group OPENCLAW_WORKSPACE_GID and the mode 2770. Members of that group read
# and write the agent's files beside the agent, new files and folders take the
# group from their folder, and the default ACL of the home applies again,
# because chmod 2770 sets the ACL mask to rwx.
#
# OpenClaw creates the folder of a new scope with mode 0700 and takes the write
# access of the group from ~/workspaces and from the folder of a scope each
# time it starts using that scope. sshd runs this script before every command of
# an SSH session (/etc/ssh/sshrc), so the modes are back before the agent's
# next command runs. The folder of a scope that lacks the group or the mode
# gets the group and its access on everything of the agent's user in it, the
# files OpenClaw copied into it included; the files of another member of the
# group keep their group and mode. OpenClaw's staging folders (<scope>.bootstrap-<id>) and
# everything else in the home, such as ~/.ssh, stay as they are.
#
# Unset or empty OPENCLAW_WORKSPACE_GID: nothing changes. Errors go to stderr;
# stdout stays empty, since it is the output of the agent's command.

gid="${OPENCLAW_WORKSPACE_GID:-}"
[ -n "${gid}" ] || exit 0
uid="$(id -u)"
root="${HOME}/workspaces"
if [ ! -d "${root}" ] || [ -L "${root}" ]; then
  exit 0
fi

# share: <folder> — the group and mode 2770 on the folder itself
share() {
  chgrp "${gid}" "$1" && chmod 2770 "$1"
}

status=0
share "${root}" || status=1
for scope in "${root}"/openclaw-ssh-*; do
  case "${scope}" in *.bootstrap-*) continue ;; esac
  if [ ! -d "${scope}" ] || [ -L "${scope}" ]; then
    continue
  fi
  if [ "$(stat -c '%a %g' "${scope}")" != "2770 ${gid}" ]; then
    # only the agent's own files and folders change: a file another member of
    # the group wrote keeps its group and mode; find follows no link and
    # passes none on, and the agent's user runs this script, so a folder
    # swapped for a link after the test above leads it only to what it may
    # change anyway
    find "${scope}" -user "${uid}" ! -type l -exec chgrp "${gid}" {} + || status=1
    find "${scope}" -user "${uid}" ! -type l -exec chmod g+rwX {} + || status=1
    find "${scope}" -user "${uid}" -type d -exec chmod g+s {} + || status=1
  fi
  share "${scope}" || status=1
done
exit "${status}"
