#!/bin/bash -e
. /umask.sh
apply_umask || exit 1
# OPENCLAW_WORKSPACE_GID: a group id that no group of the image has, or the
# group the entrypoint created for it on an earlier start; the agent's user
# joins it, and openclaw-workspace-modes gives it the workspace folders
workspace_group=""
if [ -n "${OPENCLAW_WORKSPACE_GID:-}" ]; then
  if [[ "${OPENCLAW_WORKSPACE_GID}" == *[!0-9]* ]]; then
    workspace_group="invalid"
  else
    workspace_group="$(getent group "${OPENCLAW_WORKSPACE_GID}" || true)"
    workspace_group="${workspace_group%%:*}"
    [ -n "${workspace_group}" ] || workspace_group="workspace"
  fi
  if [ "${workspace_group}" != "workspace" ]; then
    echo "ERROR: OPENCLAW_WORKSPACE_GID must be a group id, such as 500, that no group of the image has, or empty." >&2
    exit 1
  fi
fi
echo "==== Setting SSH Authorized Key ===="
key="${OPENCLAW_SANDBOX_SSH_PUBLIC_KEY:-$(</run/secrets/openclaw_sandbox_ssh_public_key)}"
if [ -z "$key" ]; then
  echo "ERROR: No SSH public key provided for sandbox. Please set OPENCLAW_SANDBOX_SSH_PUBLIC_KEY variable or provide a secret named openclaw_sandbox_ssh_public_key." >&2
  exit 1
fi
# sshd reads it from /etc/ssh/authorized_keys/<user> (files/sshd-openclaw.conf),
# outside the home: the agent can neither replace it nor add a key
install -d -m 0755 -o root -g root /etc/ssh/authorized_keys
printf '%s\n' "$key" > "/etc/ssh/authorized_keys/${RUN_USER}"
chown root:root "/etc/ssh/authorized_keys/${RUN_USER}"
chmod 0644 "/etc/ssh/authorized_keys/${RUN_USER}"
# rewrite /etc/environment from scratch: appending would accumulate duplicates
# across container restarts (the file is created empty at build time)
: > /etc/environment
if [ -n "${DOCKER_HOST}" ]; then
  echo "==== Enabling Docker Host ===="
  echo "DOCKER_HOST=${DOCKER_HOST}" >> /etc/environment
fi
if [ -n "${OPENCLAW_MCP_GATEWAY_URL}" ]; then
  echo "==== Setting MCP Gateway URL ===="
  echo "OPENCLAW_MCP_GATEWAY_URL=${OPENCLAW_MCP_GATEWAY_URL}" >> /etc/environment
fi
if [ -n "${MCP_GITHUB_URL}" ]; then
  echo "==== Setting MCP GitHub URL ===="
  echo "MCP_GITHUB_URL=${MCP_GITHUB_URL}" >> /etc/environment
fi
if [ -n "${MCP_GITEA_URL}" ]; then
  echo "==== Setting MCP Gitea URL ===="
  echo "MCP_GITEA_URL=${MCP_GITEA_URL}" >> /etc/environment
fi
if [ -n "${MCP_GITLAB_URL}" ]; then
  echo "==== Setting MCP GitLab URL ===="
  echo "MCP_GITLAB_URL=${MCP_GITLAB_URL}" >> /etc/environment
fi
if [ -n "${OPENCLAW_OPENCODE_URL}" ]; then
  echo "==== Setting OpenCode URL ===="
  echo "OPENCLAW_OPENCODE_URL=${OPENCLAW_OPENCODE_URL}" >> /etc/environment
fi
if [ -n "${OPENCLAW_OPENCODE_TIMEOUT}" ]; then
  echo "OPENCLAW_OPENCODE_TIMEOUT=${OPENCLAW_OPENCODE_TIMEOUT}" >> /etc/environment
fi
# OpenCode in the sandbox reaches the model and the memory through its gateway,
# which adds the keys; the sandbox gets the address and the names, never a key
for name in OPENCODE_GATEWAY_URL OPENCODE_MODELS OPENCODE_SMALL_MODEL HINDSIGHT_SHARED_BANK HINDSIGHT_OWN_BANK; do
  if [ -n "${!name:-}" ]; then
    echo "${name}=${!name}" >> /etc/environment
  fi
done
if [ -n "${workspace_group}" ]; then
  echo "==== Sharing the Workspace Folders with Group ${OPENCLAW_WORKSPACE_GID} ===="
  getent group "${OPENCLAW_WORKSPACE_GID}" > /dev/null || groupadd -g "${OPENCLAW_WORKSPACE_GID}" "${workspace_group}"
  usermod -a -G "${workspace_group}" "${RUN_USER}"
  # for openclaw-workspace-modes in every SSH session (/etc/ssh/sshrc)
  echo "OPENCLAW_WORKSPACE_GID=${OPENCLAW_WORKSPACE_GID}" >> /etc/environment
fi
# the umask of every SSH session of the agent: pam_umask, given the value as
# the last session module of sshd, sets it after the one of common-session
sed -i '/pam_umask\.so umask=/d' /etc/pam.d/sshd
if [ -n "${OPENCLAW_UMASK}" ]; then
  echo "==== Setting Umask ${OPENCLAW_UMASK} of the SSH Sessions ===="
  echo "session required pam_umask.so umask=${OPENCLAW_UMASK}" >> /etc/pam.d/sshd
  # for openclaw-ssh-session, which gives the files of the file tools this umask
  echo "OPENCLAW_UMASK=${OPENCLAW_UMASK}" >> /etc/environment
fi
# The agent's user changes its home: the group of OPENCLAW_WORKSPACE_GID writes
# in the workspace folders and can swap a folder for a link between a test and
# a change, and the agent's user following it changes only what it may change
# anyway. Root gives the agent's user only the entries the entrypoint needs,
# each entry itself (chown -h) and only when another user owns it, such as a
# folder Docker created for a mount; a file another program of the group wrote
# keeps its owner.
as_agent() {
  setpriv --reuid="${RUN_USER}" --regid="${RUN_GROUP}" --init-groups -- "$@"
}
# give_to_agent: <entry> [<stat format> <value>] — chown -h to the agent's user
# and group when stat of the entry differs from the value, by default when
# another user owns it; ~/.ssh also needs the agent's group
give_to_agent() {
  if [ "$(stat -c "${2:-%U}" "$1")" != "${3:-${RUN_USER}}" ]; then
    chown -h "${RUN_USER}:${RUN_GROUP}" "$1"
  fi
}
give_to_agent "${RUN_HOME}"
# ~/.ssh holds the agent's own SSH files, such as known_hosts, closed to the group
if [ -L "${RUN_HOME}/.ssh" ] || { [ -e "${RUN_HOME}/.ssh" ] && [ ! -d "${RUN_HOME}/.ssh" ]; }; then
  echo "ERROR: ${RUN_HOME}/.ssh is no folder; the agent keeps its SSH files there, so remove or rename it" >&2
  exit 1
fi
[ ! -e "${RUN_HOME}/.ssh" ] || give_to_agent "${RUN_HOME}/.ssh" '%U:%G' "${RUN_USER}:${RUN_GROUP}"
as_agent mkdir -p "${RUN_HOME}/.ssh"
# 00700 also clears a setgid bit, which a home with the setgid bit passes on
as_agent chmod 00700 "${RUN_HOME}/.ssh"
if [ -d "${RUN_HOME}/workspaces" ] && [ ! -L "${RUN_HOME}/workspaces" ]; then
  give_to_agent "${RUN_HOME}/workspaces"
fi
echo "==== Installing Skills to Existing Workspaces ===="
home_real="$(realpath "${RUN_HOME}")"
for workspace_skills in "${RUN_HOME}/workspaces" "${RUN_HOME}"/workspaces/*/workspace; do
  [ -d "$workspace_skills" ] || continue
  # skills are only written into the volume: a skills directory that is a link
  # out of it (to the image's /app/skills) becomes a real directory, because
  # copying through the link deletes the image's skills and copies each one
  # onto itself; a workspace that leads out of the volume is left alone
  if [ -L "$workspace_skills"/skills ] && [[ "$(realpath -m "$workspace_skills"/skills)/" != "$home_real"/* ]]; then
    echo "replacing the link $workspace_skills/skills -> $(readlink "$workspace_skills"/skills) by a directory"
    if ! as_agent rm "$workspace_skills"/skills; then
      echo "WARN: the agent's user may not replace $workspace_skills/skills, no skills installed there" >&2
      continue
    fi
  fi
  if [[ "$(realpath "$workspace_skills")/" != "$home_real"/* ]]; then
    echo "WARN: $workspace_skills leads out of ${RUN_HOME}, no skills installed there" >&2
    continue
  fi
  if ! { [ -d "$workspace_skills"/skills ] || as_agent mkdir -p "$workspace_skills"/skills; }; then
    echo "WARN: the agent's user may not create $workspace_skills/skills, no skills installed there" >&2
    continue
  fi
  for source_dir in /app/skills/*; do
    [ -d "$source_dir" ] || continue
    skill_name="$(basename "$source_dir")"
    target_dir="${workspace_skills}/skills/${skill_name}"
    # the files of another owner in a skill folder stay, and the start goes on
    if ! { as_agent rm -rf "$target_dir" && as_agent mkdir -p "$target_dir" && as_agent cp -a "$source_dir"/. "$target_dir"/; }; then
      echo "WARN: the agent's user may not replace everything in $target_dir, the skill ${skill_name} may be incomplete there" >&2
    fi
  done
done
# sshd does not run yet; a folder of a scope that holds files of another owner
# keeps their group until that owner changes it, and the start goes on
if ! as_agent env HOME="${RUN_HOME}" OPENCLAW_WORKSPACE_GID="${OPENCLAW_WORKSPACE_GID:-}" /usr/local/bin/openclaw-workspace-modes; then
  echo "WARN: openclaw-workspace-modes could not give every workspace folder the group ${OPENCLAW_WORKSPACE_GID:-}" >&2
fi
echo "==== Starting SSH Daemon ===="
exec /usr/sbin/sshd -D -e
