"""openclaw-ssh-file-tool: runs the write or create command of OpenClaw's file
tools for openclaw-ssh-session and gives the file it created the mode of
OPENCLAW_UMASK, such as 660 under 0007, since the tools create a new file with
mode 600 whatever the umask.

Usage: python3 -I openclaw-ssh-file-tool.py <shell> <command>

The command has the words /bin/sh -c <script> openclaw-sandbox-fs write|create
<root> <folders below it> <name> <mkdir>. As OpenClaw does, the file is reached
through file descriptors: the root and every folder below it are opened without
following a link, each relative to the one before. Only a file that did not
exist before the command, and after it is a regular file of the agent with one
link and mode 600, gets the new mode; a file the command overwrote keeps its
mode. Any other command runs unchanged. The exit status, or the signal that
ended the command, is passed on.
"""

import os
import shlex
import signal
import stat
import subprocess
import sys

DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
FILE_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def target_of(command):
    """(root, folders, name) of a write or create command, or None."""
    try:
        words = shlex.split(command)
    except ValueError:
        return None
    if len(words) < 9 or words[:2] != ["/bin/sh", "-c"] or words[3] != "openclaw-sandbox-fs":
        return None
    if words[4] not in ("write", "create"):
        return None
    root, folders, name = words[5:8]
    if not name or name in (".", "..") or "/" in name or "\0" in name:
        return None
    segments = [segment for segment in folders.split("/") if segment not in ("", ".")]
    if ".." in segments:
        return None
    return root, segments, name


def open_parent(root, segments):
    """The folder of the file, opened without following a link on the way."""
    current = os.open(root, DIR_FLAGS)
    try:
        for segment in segments:
            following = os.open(segment, DIR_FLAGS, dir_fd=current)
            os.close(current)
            current = following
        return current
    except BaseException:
        os.close(current)
        raise


def absent(root, segments, name):
    """True when the file does not exist yet; False when it does or is unclear."""
    try:
        parent = open_parent(root, segments)
    except FileNotFoundError:
        return True
    except OSError:
        return False
    try:
        os.stat(name, dir_fd=parent, follow_symlinks=False)
        return False
    except FileNotFoundError:
        return True
    except OSError:
        return False
    finally:
        os.close(parent)


def share(root, segments, name, mode):
    """Gives the created file the mode, if it still is the agent's new file."""
    try:
        parent = open_parent(root, segments)
    except OSError:
        return
    try:
        try:
            fd = os.open(name, FILE_FLAGS, dir_fd=parent)
        except OSError:
            return
        try:
            info = os.fstat(fd)
            if (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
                    and info.st_nlink == 1 and stat.S_IMODE(info.st_mode) == 0o600):
                os.fchmod(fd, mode)
        finally:
            os.close(fd)
    finally:
        os.close(parent)


def run_unchanged(shell, argv):
    """Replaces this process with the command, with the signal dispositions
    sshd gives it: Python ignores SIGPIPE and SIGXFSZ, and an ignored signal
    stays ignored across exec."""
    for name in ("SIGPIPE", "SIGXFSZ"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), signal.SIG_DFL)
    os.execv(shell, argv)


def main():
    shell, command = sys.argv[1], sys.argv[2]
    argv = [os.path.basename(shell), "-c", command]
    try:
        mode = 0o666 & ~int(os.environ.get("OPENCLAW_UMASK", ""), 8)
    except ValueError:
        run_unchanged(shell, argv)
    target = target_of(command)
    if target is None or not absent(*target):
        run_unchanged(shell, argv)
    # SIGINT as for a shell that waits for its command, not as KeyboardInterrupt,
    # which would make subprocess end the command
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    returncode = subprocess.call(argv, executable=shell)
    if returncode == 0:
        try:
            share(*target, mode)
        except OSError as error:
            print(f"openclaw-ssh-session: the file {target[2]} keeps mode 600: {error.strerror}", file=sys.stderr)
            returncode = 1
    if returncode < 0:
        # ends this process with the signal that ended the command, so sshd
        # reports the signal as it would without this wrapper
        signal.signal(-returncode, signal.SIG_DFL)
        signal.raise_signal(-returncode)
        returncode = 128 - returncode
    sys.exit(returncode)


main()
