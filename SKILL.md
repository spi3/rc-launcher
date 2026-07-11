---
name: rc-launcher
description: Launch Claude Code Remote Control sessions, relay their URLs, and manage rc-* tmux sessions.
---

# RC launcher

Use this skill when the user wants to start a Claude Code Remote Control
session, receive its Remote Control URL, or list or stop a session created by
this skill.

## Launch a session

1. Resolve the target directory from the user's request. It is required:
   expand a leading `~`, and resolve relative paths against the current working
   directory. If the user has not supplied a directory, ask them to explicitly
   confirm one; do not guess.
2. Resolve an optional session name from the request and retain its normalized
   value for every later status, attach, and kill command. When omitted, the
   name source is the basename of the physically resolved target directory
   (`/` uses `root`); when supplied, the name source is the supplied name.
   Normalize the source bytewise under the C locale: `[A-Za-z0-9_]` bytes stay
   the same, `-` stays the same except that every leading `-` becomes `_`, and
   every other byte becomes `_`. Prefix that normalized value with `rc-` to
   form the exact session name. For example, a resolved directory basename of
   `demo name` becomes `rc-demo_name`, `--demo` becomes `rc-__demo`, and UTF-8
   `é` becomes `rc-__`. If a directory basename is non-ASCII, prefer an
   ASCII-safe explicit name to make the reported session target easy to verify.
3. Resolve the directory that contains this `SKILL.md` in the installed skill
   (the skill directory), rather than relying on the caller's current working
   directory. Render the launcher path, target directory, and supplied name as
   shell literals before forming a command. When a name is supplied, pass its
   original source as exactly one shell argument—do not split or interpolate it.
   Run:

   ```sh
   <launcher-literal> <dir-literal> <name-literal>
   ```

   Here `<launcher-literal>` is the rendered
   `<skill-dir>/scripts/rc-launch.sh` path. Omit `<name-literal>` when none was
   requested. If testing requires a separate tmux server, run
   `export RC_LAUNCH_TMUX_SOCKET=<socket-literal>` before launching and retain
   it in this shell so it applies to both the launcher and all follow-up
   commands.

## Shell-literal rendering

Every command relayed to the user must be directly pasteable. Render every
substituted directory, name, and socket value as a POSIX shell literal: enclose
it in single quotes and replace each embedded `'` with `'"'"'`. Never
interpolate a raw user-derived value into shell source. For example,
`/tmp/o'connor.sock` renders as `'/tmp/o'"'"'connor.sock'`.

With the default server, relay the shown `tmux ...` command. When an alternate
socket was selected, substitute the rendered `<socket-literal>` and relay the
equivalent `tmux -S <socket-literal> ...` command; do not relay a shell helper
or an unexpanded environment variable.

The launcher writes a URL only to stdout on success. Capture stderr and the
exit code so that the appropriate action below can be taken.

| Exit code | Agent action |
| --- | --- |
| Exit code 0 | Relay the URL, the `rc-<name>` session name, and the directly runnable kill command: `tmux kill-session -t '=rc-<name>'` by default, or `tmux -S <socket-literal> kill-session -t '=rc-<name>'` for an alternate socket. Add: “This session can be controlled from any device signed into your claude.ai account.” |
| Exit code 2 | Relay the error semantics and corrective step (for example, supply an existing directory, install the missing executable, or choose a non-colliding name). Never reproduce tmux commands embedded in launcher stderr: replace any attach/kill guidance with directly runnable exact-target commands—`tmux attach -t '=rc-<name>'` or `tmux kill-session -t '=rc-<name>'` by default, and `tmux -S <socket-literal> attach -t '=rc-<name>'` or `tmux -S <socket-literal> kill-session -t '=rc-<name>'` for an alternate socket. Retry only after the user has addressed the error. |
| Exit code 3 | Report that the `rc-<name>` session is up but no Remote Control URL appeared in the timeout. Give `tmux attach -t '=rc-<name>'` and `tmux kill-session -t '=rc-<name>'` by default, or `tmux -S <socket-literal> attach -t '=rc-<name>'` and `tmux -S <socket-literal> kill-session -t '=rc-<name>'` for an alternate socket. |
| Exit code 4 | Relay the captured diagnostics and do not suggest attaching. Apply the tri-state recovery rule below. If it establishes the session exists, report its uncertain retained state and provide only the exact-target kill command; if it establishes absence, report that no session was found; if it is unverifiable, report the unverifiable retained state and provide only the best-effort exact-target kill command. |
| Exit code 5 | Report that Claude Code is blocked on its first-run trust prompt. The launcher never auto-confirms trust because trusting a directory is a security decision, and retains the pane for confirmation. Tell the user to attach once and confirm trust with `tmux attach -t '=rc-<name>'`, or pre-trust the directory, then relay the URL from the pane. Also give `tmux kill-session -t '=rc-<name>'` if they want to stop it. For an alternate socket, use `tmux -S <socket-literal> attach -t '=rc-<name>'` and `tmux -S <socket-literal> kill-session -t '=rc-<name>'`. |

## Cancellation

If the launcher is interrupted after it has created the session, it exits 130
for INT and exits 143 for TERM, deliberately leaving the detached session alone.
Do not automatically relaunch. Apply the tri-state recovery rule below. If it
establishes the session exists, report that it was retained and give directly
runnable exact-target commands: `tmux attach -t '=rc-<name>'` and
`tmux kill-session -t '=rc-<name>'` by default, or
`tmux -S <socket-literal> attach -t '=rc-<name>'` and
`tmux -S <socket-literal> kill-session -t '=rc-<name>'` for an alternate
socket. If it establishes absence, report the interrupted launch without
claiming that a session is available. If it is unverifiable, report the
unverifiable retained state and give only the best-effort exact-target kill
command; do not give attach guidance.

## Tri-state recovery

Use this rule for both cancellation and exit 4. First run the exact probe:
`tmux has-session -t '=rc-<name>'` by default, or
`tmux -S <socket-literal> has-session -t '=rc-<name>'` for an alternate socket.
Only status 0 establishes that the session exists. Do not treat any nonzero
probe status as absence. After a nonzero probe, run a session listing:
`tmux list-sessions -F '#S'` by default, or
`tmux -S <socket-literal> list-sessions -F '#S'` for an alternate socket.
Only a successful listing with no line exactly equal to `rc-<name>` establishes
absence. If the listing fails, or it lists that name after the probe failed,
the state is unverifiable retained state: disclose that condition and provide
the best-effort exact-target kill command—`tmux kill-session -t '=rc-<name>'`
by default or `tmux -S <socket-literal> kill-session -t '=rc-<name>'` for an
alternate socket. Do not suggest attaching in the unverifiable state.

## Manage sessions

To list skill-owned sessions, run `tmux ls` by default or
`tmux -S <socket-literal> ls` for an alternate socket, then filter its output by
session name, accepting only names that start with the literal `rc-` rather
than giving tmux a prefix target. A nonzero result when no tmux server is
running means there are no sessions, not an error to report as a launcher
failure.

For a standalone stop request, prefer an exact full session name copied from
that listing. Validate that it starts with `rc-` and contains no whitespace,
then use it unchanged: render `=<full-session-name>` as one shell literal
(`<target-literal>`) and do not add another `rc-` prefix. For example,
already-prefixed `rc-foo` stays `rc-foo` and its target is `=rc-foo`, never
`rc-rc-foo`.

If accepting a friendly source name instead, use the launcher's same bytewise
C-locale normalization and add the `rc-` prefix exactly once before rendering
the target. For example, friendly `demo name` becomes the full session name
`rc-demo_name`, then target `=rc-demo_name`. Treat an input that already starts
with `rc-` as the exact full name, not as a friendly source name.

To stop the resolved full session name, run:

```sh
tmux kill-session -t <target-literal>
```

For an alternate socket, relay:

```sh
tmux -S <socket-literal> kill-session -t <target-literal>
```

## Constraints

This skill requires POSIX tooling, tmux, and Claude Code 2.1.51 or newer that
is authenticated with claude.ai. Remote Control is a research preview.
API-key and Bedrock setups fail; relay Claude Code's own error rather than
trying to work around authentication.
