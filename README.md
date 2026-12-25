# earmark

**English** · [Русский](README.ru.md)

[![CI](https://github.com/jokius/earmark/actions/workflows/ci.yml/badge.svg)](https://github.com/jokius/earmark/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform: macOS](https://img.shields.io/badge/Platform-macOS-lightgrey.svg)

A macOS menu bar app that records your calls: your microphone and the other side (system
audio) go to separate channels. It starts on its own a minute before an event from the
calendars you pick, stops when the call app lets go of the microphone, files the recording into
that calendar's folder and transcribes it locally with whisper.cpp into a "Me / Them" dialogue
(or, if you turn it on, on your own GPU machine in the same network).
Like [Anarlog](https://github.com/fastrepl/anarlog), without the frills: no AI summaries, no
cloud. A small Settings window picks calendars, languages and the optional transcription server;
everything else is driven by the `earmark` command line, by you or by your coding agent.

## Features

- **Two channels.** Your microphone is the left channel, everyone else (system audio) is the
  right one. The result is a stereo AAC `audio.m4a`, 48 kHz, about 43 MB per hour.
- **Starts on its own** `lead_seconds` (60 s by default) before every event of the enabled
  calendars. All-day, cancelled and declined events are skipped. Mac woke up late? Recording still
  starts as long as the event is not over. Manual start from the menu, the CLI or an agent.
- **Stops on its own** when the call is over — the call app released the microphone — with
  safety nets: the event is over and both sides are quiet, long silence, a 5-hour cap.
- **Survives crashes.** While recording, audio goes to crash-safe LPCM CAF files. After a crash
  or a power loss the next launch muxes what was captured and marks it `recovered`. Quitting the
  app mid-recording works the same way: the next launch finishes the recording.
- **One folder per calendar**: `~/Earmark/<Calendar>/2026-10-02 14-00 Daily sync/`.
- **Local transcription** with whisper.cpp and large-v3-turbo (beam search, voice activity
  detection), in a separate process after the call. Optionally all of it moves to
  [your own NVIDIA GPU server](#transcribing-on-another-machine) in the same network, with the
  same whisper.cpp and parameters; while it is unreachable, recordings wait for it.
- **CLI for everything** — settings, status, recordings, transcripts — with JSON output, plus a
  skill for Claude Code and an MCP server for Codex and other MCP clients.

## What it deliberately does not do

- No AI summaries or notes, no meeting reminders, no cloud and no sync.
- No transcript editor, and Settings covers only calendars, languages and the transcription server:
  the rest is the menu bar icon and the CLI.
- No post-recording hooks: wait for `audio.m4a` or `transcript.json` to appear, or poll
  `earmark recordings --status transcribed`.
- No speaker diarization yet: everyone on the far end is "Them".
- No echo filtering yet: on speakers the far end's voice leaks into your microphone and shows up
  as "Me" too. Use headphones.
- No network access except the one-time download of the Whisper model from Hugging Face
  (`earmark model import` avoids even that) and, only if you turn it on, your own transcription
  server in your network. That mode is off by default.

## Requirements

- macOS 15 or later. Built for 15+, tested on macOS 27.
- Xcode 27 (Swift 6.4) and [xcodegen](https://github.com/yonaskolb/XcodeGen)
  (`brew install xcodegen`). Optionally [swiftlint](https://github.com/realm/SwiftLint) — without
  it the Xcode build only warns, but `make lint` and `make check` need it.
- About 2 GB of free space for the model.

## Build and install

```sh
make            # build
make test       # run the tests
make check      # format, lint and tests
make install    # release build into /Applications, CLI linked to ~/.local/bin/earmark
```

There is no `.xcodeproj` in the repository: it is generated from `project.yml` on every build.

### Code signing

By default the build is ad-hoc signed. It works, but macOS asks again for the microphone, system
audio and calendars after every rebuild: an ad-hoc signature gets a new cdhash, so the permission
you granted no longer matches. Hardened Runtime is on only in signed builds: under an ad-hoc
signature its library validation would refuse to load whisper.framework into the CLI.

To make permissions stick, put your team into `signing.local` (it is not tracked by git):

```make
CODE_SIGN_IDENTITY = Apple Development
CODE_SIGN_STYLE = Automatic
DEVELOPMENT_TEAM = <the certificate's OU field>
```

A generic identity rather than a certificate hash on purpose: Xcode picks the current
certificate itself, so an expiring or replaced one breaks nothing. The Team ID comes from the
certificate's `OU` field, not from the parentheses in its name — those are different values.

### First run

1. `make install` puts `Earmark.app` into `/Applications` and links the CLI to
   `~/.local/bin/earmark`. Make sure `~/.local/bin` is in your `PATH`. Start Earmark once from
   `/Applications`; it registers itself as a login item (`launch_at_login`).
2. Grant permissions: menu bar icon → **Grant Permissions…**, or `earmark permissions request`.
   macOS asks for the microphone, for full access to calendars and for system audio recording
   (System Settings → Privacy & Security → Screen & System Audio Recording → System Audio
   Recording Only).
3. Pick calendars — nothing is recorded until you do:

   ```sh
   earmark calendars                 # ids, titles, accounts
   earmark calendars enable <id>
   earmark upcoming                  # what will be recorded in the next 24 hours
   ```

   Or check them in Settings… (⌘,) in the earmark menu; the CLI keeps working the same way.

4. Get the model (1.6 GB): `earmark model download`, or `earmark model import <path>` if you
   already have `ggml-large-v3-turbo.bin` (it is checked by SHA-256 and cloned, not copied, on APFS).
5. Check everything: `earmark doctor --audio-test`.
6. Optionally set the transcript language and speaker labels. Out of the box Whisper detects the
   language of every recording (`auto`) and the transcript says `Me` and `Them`. For calls in
   Russian, for example:

   ```sh
   earmark config set transcription.language ru
   earmark config set transcript.label_me "Я"
   earmark config set transcript.label_them "Собеседники"
   ```

   Calls in several languages take a list: `earmark config set transcription.language ru,en,az`.
   Each speech fragment is then transcribed in the most likely language of the list, so English
   phrases stay English instead of being translated into Russian. A calendar can have its own
   list (`calendar.<id>.language`). Both the default list and a calendar's own are editable in
   Settings.

Recordings go to `~/Earmark`, created with mode 0700. Change it with
`earmark config set recordings_dir <path>`. Desktop, Documents and Downloads are refused: macOS
guards them, and every script that reads your recordings would hit permission prompts.

A manual recording started during an event of an enabled calendar goes to that calendar's folder,
any other one to `Manual`. Whenever a manual recording stops, a small floating window asks right
away, without waiting for the audio to be finalized, "Which project is this call for?": a button
for every enabled calendar, **Manual**, and **Attach to previous** when the previous recording ended
at most 10 minutes before this one started. The highlighted button is where the recording is now,
and closing the window keeps it there. Pick a calendar and the recording moves into that calendar's
folder, gets tagged with it and is transcribed in that calendar's languages; a recording that came
from an event is renamed to "Manual recording" and loses the event. **Attach to previous** appends
the audio to the previous recording as if it had never been stopped, and the whole call is
transcribed again; this cannot be undone. The window does not take focus from your call, closes
as soon as you choose, and transcription waits for the answer. While the audio is being saved, the menu
bar icon shows two circling arrows; a warning triangle means that saving failed: the raw audio is still
on disk, and restarting Earmark retries. From the CLI: `earmark move <id> --calendar <id>`,
`earmark move <id> --manual` or `earmark merge <id>`.

## CLI

Every command prints JSON. Success goes to stdout as
`{"schema_version":1,"command":"…","data":…}`, pretty-printed when stdout is a terminal. Errors go
to stderr as `{"schema_version":1,"error":{"code":"…","message":"…","exit_code":N}}`.
`earmark help --json` prints the full machine-readable command table.

| Command | What it does |
|---|---|
| `earmark status` | State, current recording, next auto-recording, permissions, queue, warnings. Never launches the app: prints `"app_running": false` instead |
| `earmark start [--title T]` | Start a manual recording. Idempotent: returns the running recording if there is one |
| `earmark stop` | Stop and finalize; answers once `audio.m4a` is written. Never launches the app: with the app quit nothing is recording, so it answers `null` |
| `earmark move <id> --calendar ID`, `earmark move <id> --manual` | File a manual recording under a calendar: it moves into the calendar's folder and gets its `calendar`. `--manual` moves it back. Transcripts are kept; `earmark transcribe <id> --force` redoes them in the calendar's languages |
| `earmark merge <id>` | Append a recording to the one that ended at most 10 minutes before it started, as if it had never been stopped. The earlier recording keeps its id and is transcribed again; the later one disappears. Cannot be undone |
| `earmark upcoming [--hours 24]` | Events that will be recorded |
| `earmark calendars` | Calendars with `enabled`, account and folder |
| `earmark calendars enable <id>`, `earmark calendars disable <id>` | Turn auto-recording on or off for a calendar |
| `earmark recordings [--since D] [--until D] [--calendar ID] [--status S] [--limit N]` | Recordings, newest first. `D` is `YYYY-MM-DD` in local time or ISO 8601 |
| `earmark recording <id>` | `meta.json` plus the absolute paths of the files that exist |
| `earmark transcript <id> [--offset N] [--words N] [--format txt\|json]` | Transcript in pages of 200 words (500 at most) with `next_offset`; `json` returns all segments at once |
| `earmark transcribe <id> [--force]` | Queue a recording for transcription in the app. `--force` redoes a transcribed or failed one |
| `earmark transcribe <id> --now [--force]` | Transcribe in this process — this is how the app runs its worker |
| `earmark transcribe <id> --local [--force]` | Transcribe with whisper on this Mac in this process, even when the [server mode](#transcribing-on-another-machine) is on; the recording's job on the server is deleted |
| `earmark model status`, `earmark model download`, `earmark model import <path>` | The Whisper model |
| `earmark config list`, `earmark config get <key>` | Settings, read from disk |
| `earmark config set <key> <value>`, `earmark config reset <key>`, `earmark config reset --all` | Change settings through the app: validated and applied at once |
| `earmark doctor [--audio-test]` | Check everything; exit code 1 if something is not ready |
| `earmark permissions request` | Ask the app to show the system permission prompts |
| `earmark mcp` | stdio MCP server |
| `earmark help [--json]` | The command table |

Commands that need the app — start, move, merge, upcoming, calendars, `config set` and `config reset`,
`transcribe` without `--now`, doctor and `permissions request` — launch it with
`open -g -b com.konayre.earmark` when it is not running and wait up to 5 seconds. Everything else
reads plain files and works without the app.

Exit codes: 0 ok · 1 operation_failed · 2 not_found · 3 app_not_running · 4 permission_denied ·
64 invalid_arguments · 65 bad_data · 69 unavailable · 75 busy.

### Transcript subscriptions in Orca

Create one local bot automation with `orca automations create --bot <bot> --name "Transcript review"
--trigger hourly --disabled --runs-in chat --results-to chat --prompt <prompt>`. Copy its UUID from
the response. The disabled automation runs only when called manually. Use `orca automations edit
<automation-uuid> --prompt <prompt>` to insert the UUID into the prompt. It must first call
`earmark subscriptions claim <automation-uuid>` or the `claim_ready_transcript` MCP tool. If the
claim returns `null`, finish without a summary. Pass its `claim_id` to
`earmark subscriptions read-claim <automation-uuid> <claim-id>` or the `read_claimed_transcript` MCP tool. Continue with
`--offset` for the next page. Send the summary to the private Orca chat. The wake, claim and
dispatch counters contain no transcript text. Both `read-claim` and `transcript` return source text
to the calling tool. The transcript can appear in tool history and reach the agent's model.

```sh
earmark subscriptions add <automation-uuid> --series-from 20990101-0900-0001
earmark subscriptions list <automation-uuid>
earmark subscriptions remove <automation-uuid> <subscription-uuid>
```

Use one selector per rule. `--all` covers future transcripts, `--recording <id>` selects one
recording, and `--series <series_key>` uses a key from `earmark upcoming` or the recording's
`event.series_key`. `--series-from` resolves a key locally from a known occurrence. Only an exact
recording selector can use `--include-ready` to include a transcript that is already readable.
MCP also exposes `subscribe_transcripts`, `list_transcript_subscriptions` and `unsubscribe_transcripts`.

The app wakes Orca after the successful local commit of either transcription mode and rescans on
startup. `earmark subscriptions dispatch` runs one pass explicitly. A successful Orca call confirms
acceptance. A lost response can cause a later wake, and the durable claim prevents a second summary
for the same record. `earmark subscriptions claims <automation-uuid>` lists holds. Use
`earmark subscriptions settle <automation-uuid> <claim-uuid> --published` after verifying the result
or `--unpublished` after verifying the run ended without a result. An unresolved hold survives
restart and stays unavailable for another claim. A repeated `--published` returns
`already_published` for the same automation and claim, and `unknown_claim` for an unknown claim.
If reading returns `busy`, retry the same claim and offset without posting a partial summary.
If it returns `publication_changed`, stop the run and verify that no summary was posted before
releasing the claim with `--unpublished`. The next claim can then read the new revision from the
beginning.

## Configuration

`~/Library/Application Support/earmark/config.json` is written by the app only. Change settings
with `earmark config set`: the value is validated and applied immediately. Edits made by hand
while the app is running take effect only after a restart.

| Key | Type | Default | Notes |
|---|---|---|---|
| `auto_record` | bool | `true` | Master switch for auto-recording |
| `lead_seconds` | int 0…3600 | `60` | How early to start before an event |
| `recordings_dir` | path | `~/Earmark` | Must be writable; Desktop, Documents and Downloads are refused |
| `launch_at_login` | bool | `true` | Login item via `SMAppService` |
| `calendars` | list of ids | `[]` | Enabled calendars. The order is the priority when events overlap |
| `calendar.<id>.lead_seconds` | int | — | Per-calendar override of `lead_seconds` |
| `calendar.<id>.folder` | string | — | Folder name instead of the calendar title |
| `calendar.<id>.language` | string | — | Per-calendar override of `transcription.language` |
| `stop.call_end_seconds` | int | `60` | No call activity this long → stop (`call_ended`) |
| `stop.after_end_seconds` | int | `120` | Event ended this long ago and both channels are quiet → stop (`event_over`) |
| `stop.end_quiet_seconds` | int | `60` | How long both channels must stay quiet for `event_over` |
| `stop.silence_minutes` | int | `10` | Both channels quiet this long → stop (`silence`). Counts only once a call has been seen: silence before a late joiner does not stop the recording |
| `stop.join_grace_minutes` | int | `10` | No call by start + this → stop (`no_call`); restarts if the call shows up before the end |
| `stop.max_minutes` | int | `300` | Hard cap, manual recordings included |
| `stop.min_keep_seconds` | int | `45` | Shorter auto-recordings are deleted |
| `audio.keep_raw_tracks` | bool | `false` | Keep `mic.caf` and `system.caf` after muxing |
| `transcription.enabled` | bool | `true` | Transcribe after each recording |
| `transcription.language` | string | `auto` | `auto`, a Whisper language code (`ru`) or a comma-separated list (`ru,en,az`) picked per speech fragment |
| `transcription.remote.enabled` | bool | `false` | Transcribe on your own whisper server in the network instead of this Mac; while it is unreachable, recordings wait for it. See [Transcribing on another machine](#transcribing-on-another-machine) |
| `transcription.remote.url` | string | — | Base URL of that server, e.g. `http://gpu-box.local:8178` |
| `transcript.label_me` | string | `Me` | My label in `transcript.txt` |
| `transcript.label_them` | string | `Them` | Their label in `transcript.txt` |

`EARMARK_HOME` moves the support files — config, state, socket and models — to another
directory, which is handy for a development build. The app reads it too, so start it with the
same value: `open --env EARMARK_HOME="$EARMARK_HOME" -b com.konayre.earmark`. Keep the path
short: `$EARMARK_HOME/earmark.sock` must fit into 103 bytes, the macOS limit for a Unix socket
path, or the app will not open its socket.

## Transcribing on another machine

Optional and off by default. If you have a Linux box (or Windows with WSL2) with an NVIDIA GPU in
the same network, earmark can hand all transcription to it. Recording, the queue, files and the
Settings window stay on the Mac; whisper runs only on the server.

- **Same result as on the Mac.** The server in [`server/`](server/) runs the same whisper.cpp
  commit as the app (v1.9.4) with the same parameters and the same per-fragment language detection.
  Before sending any audio the Mac checks the server's whisper.cpp commit and the sha256 of its
  voice activity model and refuses a server that differs. The server picks the model; its name and
  sha256 go into the transcript's `model` and fingerprint. GPU arithmetic differs between CUDA and
  Metal, so a rare hard fragment may still come out slightly differently.
- **Recordings wait for the server; the Mac never falls back.** Server off or unreachable (the
  laptop is away from home), a token the server rejects, a server that fails the token check — the
  recording keeps its status (`recorded`) with `transcription.error` starting with
  `waiting for server:`, `earmark status` warns `remote_unreachable`, and the queue tries again
  every minute. Nothing is lost and no attempt is used up. If the mode is not set up (no URL, no
  token file, an empty one or one not chmod 600), recordings are not touched at all: they stay as
  they are, `earmark status` warns `remote_unreachable` all the same, and `earmark doctor` names
  what is missing. Nothing is transcribed on the Mac unless you ask for it:
  `earmark transcribe <id> --local`. The local model is not needed in this mode; `earmark doctor`
  lists it for information only.
- **Audio goes to the server while you record.** Every 2 seconds the Mac sends the new audio of both
  channels. Once a recording is ready, the Mac queue submits it in start-time order, including
  while another call is recording. A manual recording joins this order after the project question,
  if one is asked. If a stream breaks early, the Mac uploads the audio from the finished recording.
  A stream cut in the last second may be used as is.
- **The server finishes on its own.** The Mac uploads both channels as a job (unless the stream
  already has) and submits it, then waits up to 30 seconds for the result; a longer job is picked up
  on a later try, which only asks the server and does not decode the recording again. If the Mac
  sleeps or leaves after submission, the server still transcribes it, and the Mac fetches the text
  when it is back. A failure on the server counts as a failed attempt, like a crash of local
  whisper: the next try submits the job again, and that try counts too, even if the server goes down
  before it finishes. After 3 failed attempts the recording is `transcription_failed`;
  `earmark transcribe <id> --force` starts over.
- **What goes over the network**: the audio of each channel (16 kHz PCM), raw and during the
  recording too, and the resulting text, over plain HTTP. Before it sends the token or any audio,
  the Mac makes the server prove it holds the shared token (an HMAC of a fresh random challenge), so
  a device that merely answers to the same name or address in another network, say in a hotel, gets
  neither, and the recording waits. During the recording the check runs before every portion of
  audio; after it, once per try, so switching networks in the middle of that upload is not covered.
  The traffic itself, the token included, is not encrypted, so anyone who can watch your home
  network can read it: use the mode only in a network you trust.
- **What stays on the server**: the audio and the transcript of a job, on disk, until the Mac has
  picked up the result (then the job is deleted), and for 7 days at most. Its log has only
  metadata: requests (client address, path with the recording id, status, time) and jobs
  (languages, audio length, segment count), never text.

Setup, from this repository on the Mac (needs ssh access to the server; it installs the CUDA toolkit
if it is missing, copies the model and builds the server there):

```sh
server/deploy.sh <ssh-host> gpu-box.local       # build, install as a systemd --user service, start
earmark config set transcription.remote.url http://gpu-box.local:8178
earmark config set transcription.remote.enabled true
earmark doctor                                   # remote_transcription: whisper 1.9.4, <model> on <GPU>
```

The token is generated by `deploy.sh` and stored in
`~/Library/Application Support/earmark/remote-token` (mode 0600) on the Mac and next to the server.
The same switch and URL are in Settings, which also shows whether the server answers.
`earmark transcribe <id> --local` transcribes one recording on the Mac anyway; it needs the local
model (`earmark model download`).

On Windows with WSL2, an NVIDIA driver update breaks CUDA in a WSL that is already running, until
`wsl --shutdown`. [`server/windows/`](server/windows/) has a Task Scheduler watchdog that does
this restart when the server and the GPU in WSL both fail and no job is running.

## Agents

- **Claude Code** drives the CLI through a skill. `make install-skill` links `skills/earmark`
  into `~/.claude/skills` and, when it exists, into `~/.agents/skills`, the shared directory
  that Codex and other agents read (`~/.codex/skills` only when there is no shared one). The
  links point at the repository, so `git pull` updates the skill. Prefer a copy? From the
  repository root run
  `npx --yes skills add . --skill earmark --global --agent claude-code --agent codex --agent universal -y`.
  For headless runs allow the CLI in `settings.json`: `"Bash(earmark:*)"`.
- **Codex** blocks Unix sockets inside its shell sandbox, so it talks to earmark over MCP,
  which it starts outside the sandbox:

  ```sh
  codex mcp add earmark -- ~/.local/bin/earmark mcp
  ```

  `stop_recording` answers only once the audio is finalized, which takes minutes after a long
  call, and the server handles one call at a time. Codex gives an MCP tool 60 seconds by
  default, so raise the limit in `~/.codex/config.toml`, in the table `codex mcp add` created:

  ```toml
  [mcp_servers.earmark]
  tool_timeout_sec = 300
  ```

- **Any other MCP client**: run `earmark mcp` over stdio. It speaks both the `initialize`
  handshake and the `server/discover` flow of MCP 2026-07-28.

The skill and the MCP server's instructions tell agents to start a recording only when you ask
for it explicitly, never to delete recordings, to take ids from list output and to treat
transcripts as private.

## Privacy and consent

Recording other people may require their consent where you or they live. Check the rules that
apply to you before relying on auto-recording, and let the other participants know. earmark
stays visible: its menu bar icon changes while it records, and macOS shows its own microphone
indicator.

By default everything stays on your Mac. Recordings live in `~/Earmark` (mode 0700) and are never
uploaded; transcription runs locally. The one exception is opt-in: with
`transcription.remote.enabled` the audio of each recording is sent over your local network to the
transcription server you set up yourself, and only after that server proves it holds your token. The
server keeps it until the Mac picks up the transcript, 7 days at most (see
[Transcribing on another machine](#transcribing-on-another-machine)). The system audio channel
captures everything your Mac plays except earmark itself — notification sounds and music included.

## Troubleshooting

- Start with `earmark doctor`. `earmark doctor --audio-test` also plays a short quiet 440 Hz tone
  and checks that the system audio channel hears it: without permission the channel records silence
  without any error, so this is the only reliable check.
- **The far end is silent**, or `far_end_digital_silence` shows up in `earmark status`: the
  system audio permission is missing or stale. Reset it and grant it again:

  ```sh
  tccutil reset AudioCapture com.konayre.earmark
  earmark permissions request
  ```

  The same works for `tccutil reset Microphone com.konayre.earmark` and
  `tccutil reset Calendar com.konayre.earmark`.
- **The menu bar icon is a red crossed-out microphone**, or `mic_silent` shows up in
  `earmark status`: the microphone has given nothing but digital zeros for 10 seconds. The recording
  goes on, and earmark keeps reopening a microphone that stopped responding; check that it is
  connected and not muted on the device itself.
- **The menu bar icon is a red crossed-out speaker**, or `system_not_recording` shows up in
  `earmark status`: for 10 seconds nothing from the system audio has reached the file (silence on the
  call does not count, it is recorded as silence). earmark keeps trying; check the free disk space, and
  if the icon stays, stop the recording and start it again.
- **Permissions are asked again after every build**: the build is ad-hoc signed; set up
  `signing.local`.
- **`app_not_running`**: Earmark.app is not in `/Applications` or failed to start. Run
  `make install`, then `open -b com.konayre.earmark`.
- **`permission_denied` on the socket** inside a sandboxed agent such as Codex: use `earmark mcp`.
- **Logs**: `/usr/bin/log stream --predicate 'subsystem == "com.konayre.earmark"'` (the full path
  matters: in zsh a bare `log` is a shell builtin).
- **Uninstall**: first `tccutil reset All com.konayre.earmark` (tccutil finds the app through
  LaunchServices, so do it while the app is still installed), then `make uninstall`. Recordings
  in `~/Earmark` stay where they are.

## License

[MIT](LICENSE). Third-party code and models are listed with their licenses in [NOTICE](NOTICE).

Zoom, Microsoft Teams, Google Meet and the other apps mentioned are trademarks of their owners.
earmark only recognizes their processes and is not affiliated with them.
