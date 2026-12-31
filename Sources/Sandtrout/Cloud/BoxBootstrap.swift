import CryptoKit
import Foundation

/// Runs before the pane attaches. The dedicated relay accepts the script and its
/// environment over SSH stdin, keeping credentials out of command arguments.
/// Every step checks before it acts:
/// - the bridge's files (RemoteAgentConfig: the `ht` shim, the agent wrappers, their settings),
///   and Sandtrout's server in agy's MCP config when agy is set up;
/// - every time: how the agent signs in (BoxSignIn), so one that runs gets the newest token;
/// - for an agent that already runs: nothing more;
/// - once per box (marker `~/.tako/bootstrap-v<version>`): tmux.conf, git's GitHub credential
///   helper (it reads `GH_TOKEN` from the agent's env), and sshd: keepalives (so a bridge tunnel
///   left by a Mac that went away frees its port within a minute) and room for many panes;
/// - once per boot (markers in /dev/shm): the firewall opening for mosh, and mosh itself on a box
///   that has none, by a job of its own that nobody waits for. Without either ssh still works, so
///   they are noted, not fatal;
/// - every time: who commits are by, where git on the box doesn't know (GitAuthor);
/// - once per project: the clone at ~/work/<repo>, made beside it and moved into place whole;
///   later starts fetch the branch they begin from, unless another did within the minute, and all
///   the rest once the agent runs (`catchUp`). Without an answer from GitHub an
///   agent starts from what the box has and is told how old that is, but never from other code
///   than the commit it was asked for or the one its carried work builds on;
/// - once per agent: its git worktree, what travels from the Mac (BoxCarry) and its tmux
///   session, whose launcher reads the secrets and the bridge variables from a RAM file it
///   deletes.
///
/// It comes in two forms. The full one writes the files. The light one carries none, and only
/// goes on where a full one with the same files has been since the box started: elsewhere it
/// leaves with `notReady`. One agent per box runs the full one and the rest wait for it
/// (`SetupGate`), then run light ones side by side.
///
/// What belongs to the box runs under one lock per box, what belongs to the agent under the
/// agent's own, so ten agents check their worktrees out at the same time. The kernel drops a
/// lock with its holder, so a killed setup blocks nobody.
///
/// Output lines: what was done, one word each; "step: <text>" for what it is busy with, which the
/// pane shows; "note: <text>" for what the user should know; "base: <ref> <commit>" for what a new
/// worktree began from; and for `ht doctor` "took: <step> <ms>"
/// and "clone-tries: <n>".
enum BoxBootstrap {
    /// Bump when the once-per-box part changes; boxes rerun it on their next attach.
    static let version = 4
    /// The light script's exit when the box needs the full one (sysexits' "try again").
    static let notReady = 75
    /// A fetch this recent is good enough for the next agent.
    static let fetchedSeconds = 60
    /// How long one agent waits for another's setup.
    static let lockSeconds = 2400
    static let moshPorts = "60000:60100"
    /// A clone or fetch that has heard nothing from the server by then is ended and tried again.
    static let connectSeconds = 10
    static let cloneTries = 4
    /// For what the script does as root beside its real work: the firewall, and sshd's settings.
    static let rootSeconds = 10

    /// The parts of the script, by the names `ht doctor` shows. One begins where the last one ended.
    enum Part: String, CaseIterable {
        /// Files, sign-in; then the wait for another agent's setup.
        case prepare, queue
        case basics, ssh, clone, fetch, firewall, worktree, carry, launch
    }

    static let tmuxConf = """
    set -sg escape-time 0
    set -g status off
    set -g mouse on
    set -g default-terminal "tmux-256color"
    """

    /// sshd's defaults drop new connections at random from the eleventh one that hasn't signed in
    /// yet: agents started together would lose theirs.
    static let sshdConf = """
    ClientAliveInterval 15
    ClientAliveCountMax 3
    MaxSessions 40
    MaxStartups 60:30:200
    """

    /// Secrets passed to the agent's session, in this order, when present.
    static let secretNames = ["CLAUDE_CODE_OAUTH_TOKEN", "GH_TOKEN"]

    /// The session's bridge variables (see `bridgeEnvironment`), also passed in its env file.
    static let bridgeNames = ["HT_SESSION_ID", "HT_HOOK_TOKEN", "HT_LABEL", "TAKO_BRIDGE_PORT", "HT_CHANNELS"]

    /// What the env file carries into the agent's session.
    static var exportedNames: [String] { secretNames + bridgeNames + BoxSignIn.sessionNames }

    static var script: String { script(files: []) }

    /// Names one state of the files and the box's setup, so the light script can tell in one look
    /// whether the box has it.
    static func stamp(_ files: [RemoteAgentConfig.File]) -> String {
        let all = files.map { "\($0.path)\n\($0.executable)\n\($0.contents)" }.joined(separator: "\n")
        return SHA256.hash(data: Data("\(version)\n\(all)".utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Reads SANDTROUT_* variables (see `environment`) and the launcher on stdin; writes `files` first,
    /// or, when `light`, leaves unless they are there. `boxOnly` ends once the box has its clone:
    /// what is the agent's own comes later.
    static func script(files: [RemoteAgentConfig.File], light: Bool = false, boxOnly: Bool = false) -> String {
        """
        #!/bin/sh
        \(prelude)
        # Out of the environment at once: nothing this script starts needs to know them.
        git_name="${TAKO_GIT_NAME:-}"; git_email="${TAKO_GIT_EMAIL:-}"
        unset TAKO_GIT_NAME TAKO_GIT_EMAIL
        if [ -n "${TAKO_HOME:-}" ] && [ "$HOME" != "$TAKO_HOME" ]; then fail "the box's home is $HOME, not $TAKO_HOME"; fi
        written="$shm/tako-files-\(stamp(files))"
        ready="$shm/tako-ready-\(stamp(files))-$TAKO_REPO_NAME"
        \(light ? "[ -f \"$written\" ] || exit \(notReady)" : install(files) + "\ntouch \"$written\"")
        gem="$HOME/.gemini/config/mcp_config.json"
        if [ -d "$HOME/.gemini" ] && [ -f "$HOME/.tako/agy-mcp.json" ] && ! { grep -q '"tako"' "$gem" && grep -q '"browser"' "$gem"; } 2>/dev/null; then
          if [ ! -s "$gem" ]; then
            mkdir -p "$HOME/.gemini/config" && cp "$HOME/.tako/agy-mcp.json" "$gem"
          elif command -v python3 >/dev/null 2>&1; then
            python3 -c 'import json,sys; p,o=sys.argv[1:]; c=json.load(open(p)); s=c.setdefault("mcpServers",{}); [s.setdefault(k,v) for k,v in json.load(open(o))["mcpServers"].items()]; json.dump(c,open(p,"w"),indent=2)' "$gem" "$HOME/.tako/agy-mcp.json"
          fi
        fi

        # Agents whose panes were closed while the box was stopped or out of reach.
        \(BoxSignIn.prelude)
        for ended in ${TAKO_END:-}; do
          tmux kill-session -t "=$ended" 2>/dev/null
          if [ -d "$sign_dir" ]; then sign_release "$ended" || fail "could not release the previous sign-in"; fi
          # A move replaces an earlier copy under the same name. Its new upload is already here.
          [ "$ended" = "$TAKO_SESSION" ] || rm -rf "$shm/tako-carry/$ended"
          rm -rf "$HOME/.tako/sessions/$ended.sh" "$HOME/.tako/moves/$ended" "$shm/tako-env-$ended" "$shm/tako-$ended.env"
        done

        s="$TAKO_SESSION"
        # Also written down, for a look while the script still runs (`look`).
        step() { echo "step: $1"; printf 'step: %s\\n' "$1" > "$shm/tako-step-$s"; }
        rm -f "$shm/tako-step-$s"
        \(BoxSignIn.setup)
        runs() { tmux has-session -t "=$s" 2>/dev/null; }
        # For this connection only: Sandtrout asks again each time a pane attaches.
        mosh_or_ssh() {
          command -v mosh-server >/dev/null 2>&1 && return
          if [ -f "$shm/tako-mosh-tried" ]; then
            echo "note: mosh couldn't be installed on the box, so this pane uses ssh: typing will feel slower."
          else
            echo "note: this pane starts over ssh while mosh is being installed on the box. It uses mosh the next time it connects."
          fi
          echo no-mosh
        }
        attached() { cat >/dev/null; echo attached; mosh_or_ssh; exit 0; }
        runs && attached
        \(light ? "[ -f \"$ready\" ] || exit \(notReady)" : "")

        command -v flock >/dev/null 2>&1 || fail "the box has no flock (util-linux), which Sandtrout needs to set it up safely"
        \(took(.prepare))
        exec 8>"$shm/tako-$s.lock"
        flock -w \(lockSeconds) 8 || fail "this maker has been starting for \(lockSeconds / 60) minutes. Try again once it is done"
        # Another request for this same agent may have been first.
        runs && attached
        exec 9>"$shm/tako-setup.lock"
        flock -w \(lockSeconds) 9 || fail "another maker has been setting this box up for \(lockSeconds / 60) minutes. Try again once it is done"
        \(took(.queue))

        \(oncePerBox)

        # A package install takes longer than everything else here, and ssh works without it.
        if [ -z "${TAKO_DEDICATED:-}" ] && ! command -v mosh-server >/dev/null 2>&1 && [ ! -f "$shm/tako-mosh" ]; then
          touch "$shm/tako-mosh"
          env \(unset) "$(command -v setsid || command -v nohup)" sh -c '\(moshInstall); touch "$1/tako-mosh-tried"' sh "$shm" </dev/null >/dev/null 2>&1 8>&- 9>&- &
        fi
        (
          if [ -z "${TAKO_DEDICATED:-}" ] && [ ! -f "$shm/tako-firewall" ]; then
            \(firewall) || echo "note: the box's firewall didn't open for mosh, so this pane may fall back to ssh."
            touch "$shm/tako-firewall"
          fi
        ) &
        firewall=$!

        repo="$HOME/work/$TAKO_REPO_NAME"
        if [ -n "${TAKO_DEDICATED:-}" ] && [ -e "$repo" ]; then
          [ "$(git -C "$repo" config --get remote.origin.url)" = "$TAKO_REPO_URL" ] || fail "Another checkout already uses $repo. Use distinct project names."
        fi
        whole="$repo/.git/tako-complete"
        fetched="$shm/tako-fetched-$TAKO_REPO_NAME"
        # A stalled transfer ends after a minute instead of holding the lock.
        export GIT_TERMINAL_PROMPT=0 GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60
        \(server)
        \(fetch)
        failed="$shm/tako-fetch-failed-$TAKO_REPO_NAME"
        stale=""; made=""; own_branch=""; base=HEAD
        if [ -d "$repo/.git" ] && [ ! -f "$whole" ] && git -C "$repo" rev-parse -q --verify 'HEAD^{tree}' >/dev/null 2>&1 \
          && git -C "$repo" fsck --connectivity-only >/dev/null 2>&1; then
          touch "$whole"
        fi
        if [ ! -f "$whole" ]; then
          if [ -e "$repo" ]; then
            aside="$repo.broken-$(date +%s)"
            mv "$repo" "$aside" || fail "can't move the unfinished clone at $repo aside"
            echo "note: the clone on the box was incomplete. It was moved to $aside and made again."
          fi
          step "Cloning the project"
          new="$repo.tako-clone"
          # A box that has just started can fail its first connections.
          tries=0
          for wait in 1 2 5 0; do
            tries=$((tries + 1))
            rm -rf "$new"
            ask_server clone -q "$TAKO_REPO_URL" "$new" && break
            rm -rf "$new"
            refused && break
            [ $wait -gt 0 ] || break
            step "The clone failed, trying again ($((tries + 1)) of \(cloneTries))"
            sleep $wait
          done
          echo "clone-tries: $tries"
          if [ ! -d "$new/.git" ]; then
            wait "$firewall"
            [ -n "${GH_TOKEN:-}" ] && fail "git clone $TAKO_REPO_URL failed with this Mac's GitHub sign-in: $said"
            fail "git clone $TAKO_REPO_URL failed: $said. If it is private, turn on '\(CloudSettings.githubTitle)' in the Run menu (it uses gh's sign-in on this Mac)"
          fi
          mkdir -p "$new/.git/info"
          printf '.tako/\\n.claude/worktrees/\\n' >> "$new/.git/info/exclude"
          touch "$new/.git/tako-complete" && mv "$new" "$repo" || fail "can't put the clone at $repo"
          have_latest
          echo cloned
          \(took(.clone))
        elif ! is_fresh || { [ ! -d "$repo/${TAKO_WT_PATH:-}" ] && ! carries_work && ! find_base; }; then
          get_latest
          \(took(.fetch))
        fi
        \(author)
        wait "$firewall"
        \(took(.firewall))
        touch "$ready"
        # Reserve the path under the same lock used for project-wide env distribution,
        # before the new worktree can appear in git worktree list.
        if [ -n "${TAKO_SESSION_ENV:-}" ] && [ -n "${TAKO_WT_PATH:-}" ]; then
          printf '%s\\n' "$repo/$TAKO_WT_PATH" >> "$repo/.git/tako-session-env" || fail "can't reserve the maker's env folder"
        fi
        exec 9>&-
        echo box-ready
        \(boxOnly ? "rm -f \"$shm/tako-step-$s\"; exit 0" : "")

        # The checkout is the slow part and needs no lock; the marker says it isn't finished.
        if [ -n "${TAKO_WT_PATH:-}" ]; then
          pending="$repo/.git/tako-pending-$s"
          if [ ! -d "$repo/$TAKO_WT_PATH" ] || [ -f "$pending" ]; then
            step "Making the maker's worktree"
            cd "$repo" || fail "no clone at $repo"
            if [ ! -d "$TAKO_WT_PATH" ]; then
              # An agent that was here before goes on with its branch, whatever it was asked to start from.
              own_branch=$(git rev-parse -q --verify "refs/heads/$TAKO_WT_BRANCH" 2>/dev/null)
              # Carried work brings its own start, or says what it lacks.
              if ! find_base && ! carries_work; then
                [ -z "$stale" ] || fail "the maker wasn't started: it was asked to start from $TAKO_WT_BASE, which the box doesn't have and couldn't get from GitHub: $stale. Try again"
                names_commit && fail "the maker wasn't started: it was asked to start from commit $TAKO_WT_BASE, which isn't on GitHub. Push it and try again"
                if [ -n "$own_branch" ]; then echo "note: branch $TAKO_WT_BASE isn't on GitHub. The maker goes on with its own branch $TAKO_WT_BRANCH."
                else echo "note: branch $TAKO_WT_BASE isn't on GitHub, so the maker starts from $(base_name)."; fi
              elif [ "$base" = HEAD ] && [ -z "$own_branch" ] && [ -z "$stale" ] && ! carries_work; then
                echo "note: the box doesn't know GitHub's default branch, so the maker starts from $(base_name)."
              fi
              made=1
              exec 9>"$shm/tako-worktree.lock"
              flock -w 120 9 || fail "another maker's git worktree add has been running for two minutes. Try again"
              touch "$pending"
              from="$base"
              if git rev-parse -q --verify "refs/heads/$TAKO_WT_BRANCH" >/dev/null 2>&1; then
                from="$TAKO_WT_BRANCH"
                git_said=$(git worktree add -q "$TAKO_WT_PATH" "$TAKO_WT_BRANCH" --no-checkout 2>&1)
              else
                git_said=$(git worktree add -q -b "$TAKO_WT_BRANCH" "$TAKO_WT_PATH" "$base" --no-checkout 2>&1)
              fi || { rm -f "$pending"; fail "git worktree add $TAKO_WT_PATH failed$(why_git "$git_said")"; }
              exec 9>&-
            fi
            git_said=$(git -C "$TAKO_WT_PATH" reset -q --hard 2>&1) || fail "git couldn't check out $TAKO_WT_PATH$(why_git "$git_said")"
            rm -f "$pending"
            echo worktree
            \(took(.worktree))
          fi
        fi
        # It writes what all agents share: the clone's exclude file, every worktree's env files.
        exec 9>"$shm/tako-setup.lock"
        flock -w \(lockSeconds) 9 || fail "another maker has been setting this box up for \(lockSeconds / 60) minutes. Try again once it is done"
        \(BoxCarry.step)
        exec 9>&-
        lacks=$(cat "$shm/tako-carry/$s.lacks" 2>/dev/null); rm -f "$shm/tako-carry/$s.lacks"
        [ -z "$lacks" ] || fail "the maker wasn't started, as it would have older code than this Mac: $lacks"
        say_stale
        say_base
        \(took(.carry))
        mosh_or_ssh
        # An agent on its way here (CloudMove) starts with a second run, once its folder is proven.
        [ -n "${TAKO_HOLD:-}" ] && { cat >/dev/null; echo held; exit 0; }

        # Left by a move (CloudMove) that this Mac's Sandtrout didn't live to finish.
        rm -rf "$HOME/.tako/moves/$s"
        launcher="$HOME/.tako/sessions/$s.sh"
        cat > "$launcher" || fail "can't write the launcher"
        env_file="$shm/tako-$s.env"
        ( umask 077; : > "$env_file" ) || fail "can't write $env_file"
        \(exportedNames.map { "if [ -n \"${\($0):-}\" ]; then printf \"export \($0)='%s'\\n\" \"$(q \"$\($0)\")\" >> \"$env_file\"; fi" }.joined(separator: "\n"))
        env \(unset) tmux new-session -d -s "$s" -x 200 -y 50 "sh $launcher" 8>&- 9>&- || fail "tmux new-session failed"
        echo created
        \(took(.launch))
        rm -f "$shm/tako-step-$s"
        \(catchUp)
        """
    }

    private static func took(_ part: Part) -> String { "took \(part.rawValue)" }

    /// What a script that still runs is busy with, as its last `step: ` line.
    static func look(session: String) -> String { "cat \"${TAKO_SHM_DIR:-/dev/shm}\"/\(shellQuote("tako-step-" + session)) 2>/dev/null; true" }

    /// Gives git the GitHub sign-in the box was sent, in its environment only: no argument, file or
    /// log has it. Without it git is refused first and then starts gh to ask for the same token.
    /// No single quotes: `catchUp` passes it to `sh -c` inside them.
    private static let sign = """
    sign() {
      [ -n "${GH_TOKEN:-}" ] || return 0
      auth=$(printf "x-access-token:%s" "$GH_TOKEN" | base64 | tr -d "\\n")
      export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth"
    }
    """

    /// One git command that needs the server; `$said` is what went wrong. git waits minutes for a
    /// connection that never comes, and has no setting for it. Its packet trace (branch names, no
    /// sign-in) begins with the server's first answer: from there on only the limits above count.
    /// Whoever calls it holds the setup's lock.
    private static let server = """
    # With all it started: git's network helper outlives it otherwise, and would keep the lock.
    end_all() {
      for child in $(ps -eo pid=,ppid= | awk -v of="$1" '$2 == of { print $1 }'); do end_all "$child"; done
      kill "$1" 2>/dev/null
    }
    \(sign)
    unsigned=""
    ask_once() {
      heard="$shm/tako-git-heard"; words="$shm/tako-git-words"; stalled=""
      rm -f "$heard" "$words"
      ends=$(($(date +%s) + \(connectSeconds)))
      ( [ -n "$unsigned" ] || sign; export GIT_TRACE_PACKET="$heard"; exec git "$@" ) >/dev/null 2>"$words" &
      asking=$!
      while [ ! -s "$heard" ] && kill -0 "$asking" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$ends" ]; then stalled=1; end_all "$asking"; break; fi
        sleep 0.1
      done
      wait "$asking" 2>/dev/null
      answered=$?
      said=$(tail -n 1 "$words" 2>/dev/null); said=${said#fatal: }
      # git's own last line only says that it gave up.
      why=$(grep -e "epository not found" -e "not our ref" "$words" 2>/dev/null | tail -n 1); said=${why:-$said}
      [ -z "$stalled" ] || said="no answer within \(connectSeconds) seconds"
      rm -f "$heard" "$words"
      return $answered
    }
    # A token GitHub no longer takes also closes a public project, which anyone can read without one.
    ask_server() {
      ask_once "$@" && return
      [ -n "${GH_TOKEN:-}" ] && [ -z "$unsigned" ] || return 1
      case "$said" in *"not found"*|*"could not read Username"*|*"uthentication failed"*|*"error: 40"*) ;; *) return 1 ;; esac
      first=$said; unsigned=1
      ask_once "$@" && return
      said=$first; unsigned=""
      return 1
    }
    # Asking again would get the same answer.
    refused() { case "$said" in *"not found"*|*"could not read Username"*|*"uthentication failed"*|*"ermission"*|*"No space"*|*"not our ref"*) return 0 ;; esac; return 1; }
    """

    /// The latest code, and what is there without it. `$stale` is why there is none.
    private static let fetch = """
    # Seconds since the time written in file $1. Without one, or with one still to come (the box's
    # clock was set back), that is long ago.
    age() {
      at=$(head -n 1 "$1" 2>/dev/null); past=$(date +%s)
      case "$at" in ""|*[!0-9]*) at=0 ;; esac
      [ "$at" -le "$past" ] || at=0
      echo $((past - at))
    }
    ago() {
      past=$(($(date +%s) - $1))
      if [ $past -lt 120 ]; then echo "a minute"; elif [ $past -lt 7200 ]; then echo "$((past / 60)) minutes"
      elif [ $past -lt 172800 ]; then echo "$((past / 3600)) hours"; else echo "$((past / 86400)) days"; fi
    }
    carries_work() { case " ${TAKO_CARRY:-}" in *" work:"*) return 0 ;; esac; return 1; }
    names_commit() { printf '%s\\n' "${TAKO_WT_BASE:-}" | grep -qE '^[0-9a-f]{7,40}$'; }
    # GitHub's default branch, as far as the clone knows it.
    default_base() {
      of=$(cd "$repo" && git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)
      case "$of" in origin/?*) (cd "$repo" && git rev-parse -q --verify "$of") >/dev/null 2>&1 && echo "$of" ;; esac
    }
    # What a new worktree starts from. When the box doesn't have it, it fails, with the default branch:
    # no fetch ever moves the clone's own HEAD, so that is the last resort.
    find_base() {
      if [ -z "${TAKO_WT_BASE:-}" ]; then base=$(default_base); base=${base:-HEAD}; return 0; fi
      if (cd "$repo" && git rev-parse -q --verify "origin/$TAKO_WT_BASE") >/dev/null 2>&1; then base="origin/$TAKO_WT_BASE"
      elif names_commit && (cd "$repo" && git rev-parse -q --verify "$TAKO_WT_BASE^{commit}") >/dev/null 2>&1; then base="$TAKO_WT_BASE"
      else base=$(default_base); base=${base:-HEAD}; return 1; fi
    }
    # $base in words, for the user.
    base_name() {
      case "$base" in origin/*) echo "${base#origin/}"; return ;; esac
      own=$(cd "$repo" && git rev-parse --abbrev-ref HEAD 2>/dev/null)
      [ "$own" != HEAD ] || own="commit $(cd "$repo" && git rev-parse --short HEAD 2>/dev/null)"
      echo "the box's own copy of $own, which may be old"
    }
    # Whole or not at all: others read these without the lock.
    mark() { { mkdir -p "${1%/*}" && date +%s > "$1.new" && mv -f "$1.new" "$1"; } 2>/dev/null; }
    # Also on disk: a box that comes back has lost its RAM, not its clone.
    have_latest() { mark "$fetched"; mark "$repo/.git/tako-fetched"; rm -f "$failed"; stale=""; }
    all_age() { if [ -f "$fetched" ]; then age "$fetched"; else age "$repo/.git/tako-fetched"; fi; }
    # Of the one branch that was fetched alone.
    base_fetched="$repo/.git/tako-fetched.of/${TAKO_WT_BASE:-}.at"
    # An agent with a worktree of its own needs the branch it starts from. The clone's own folder, a
    # commit, and a move, which compares its commits with GitHub's, may need any.
    needs_all() { [ -z "${TAKO_WT_PATH:-}" ] || [ -z "${TAKO_WT_BASE:-}" ] || [ -n "${TAKO_HOLD:-}" ] || names_commit; }
    is_fresh() {
      [ "$(all_age)" -lt \(fetchedSeconds) ] && return 0
      ! needs_all && [ "$(age "$base_fetched")" -lt \(fetchedSeconds) ]
    }
    # Everything, too, when GitHub has no branch by that name.
    fetch_needed() {
      if ! needs_all; then
        if ask_server -C "$repo" fetch -q --no-tags origin "+refs/heads/$TAKO_WT_BASE:refs/remotes/origin/$TAKO_WT_BASE"; then
          find_base && { mark "$base_fetched"; rm -f "$failed"; stale=""; return 0; }
        else
          case "$said" in *"find remote ref"*) ;; *) return 1 ;; esac
        fi
      fi
      ask_server -C "$repo" fetch -q origin && have_latest || return 1
      # The default branch stands in, and may be another one than when the clone was made.
      if [ -z "${TAKO_WT_BASE:-}" ] || ! find_base; then ask_server -C "$repo" remote set-head origin --auto; fi
      return 0
    }
    get_latest() {
      # Agents that start together don't each wait for a server that doesn't answer.
      if [ "$(age "$failed")" -lt \(fetchedSeconds) ] && { carries_work || find_base; }; then stale=$(tail -n 1 "$failed"); return; fi
      step "Getting the latest code"
      for try in 1 2; do
        fetch_needed && return
        # Short: the note must keep its end, how to update, on the agent's timeline.
        stale=$(printf '%s' "${said:-git gave no reason}" | cut -c1-90)
        refused && break
        [ $try = 2 ] || step "The fetch failed, trying again (2 of 2)"
      done
      { date +%s; printf '%s\\n' "$stale"; } > "$failed"
    }
    # Whether work from the Mac was put in the agent's folder.
    has_carried() { [ -f "$(git -C "$repo${TAKO_WT_PATH:+/$TAKO_WT_PATH}" rev-parse --absolute-git-dir 2>/dev/null)/tako-carried-$s" ]; }
    # For the Mac (`base(in:)`): what a new worktree really began from, after all that could change it.
    say_base() {
      [ -n "$made" ] || return 0
      if has_carried; then from=carried; fi
      if [ "$from" = HEAD ]; then from=$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null); fi
      at=$(git -C "$repo/$TAKO_WT_PATH" rev-parse --short HEAD 2>/dev/null)
      [ -z "$from" ] || [ -z "$at" ] || echo "base: $from $at"
    }
    # git's reason, for the user to read: one line, without addresses or anything like a token.
    why_git() {
      last=$(printf '%s\n' "$1" | grep -E '^(fatal|error):' | tail -n 1)
      last=$(printf '%s\n' "${last:-$1}" | grep . | tail -n 1 | LC_ALL=C tr -cd '[:print:]' | sed -E \
        -e 's#[A-Za-z][A-Za-z0-9+.-]*://[^ ]*#(address)#g' -e 's/[^ ]+@[^ ]+/(address)/g' -e 's/([0-9]{1,3}[.]){3}[0-9]{1,3}/(address)/g' \
        -e 's/(gh[a-z]_|github_pat_|sk-)[A-Za-z0-9_-]+/(token)/g' -e 's/[A-Za-z0-9_+=-]{40,}/(token)/g' | cut -c1-200)
      [ -z "$last" ] || printf ': %s' "$last"
    }
    # Said last: work carried from the Mac, and a commit asked for by name, are what they are.
    say_stale() {
      [ -n "$stale" ] || return 0
      has_carried && return 0
      if [ -z "$made" ] || [ -n "$own_branch" ]; then echo "note: the box couldn't get the latest code from GitHub ($stale). The maker goes on with the code in its folder."; return 0; fi
      case "$base" in
        HEAD) branch=$(cd "$repo" && git rev-parse --abbrev-ref HEAD 2>/dev/null); at="" ;;
        origin/*) branch=${base#origin/}; at=$(cat "$repo/.git/tako-fetched" "$base_fetched" 2>/dev/null | sort -n | tail -n 1) ;;
        *) return 0 ;;
      esac
      if [ -n "$at" ]; then old="from $(ago "$at") ago"; else old="whose newest commit is from $(cd "$repo" && git log -1 --format=%cs "$base" 2>/dev/null)"; fi
      echo "note: the box couldn't get the latest code from GitHub ($stale), so the maker starts from the box's older copy of $branch, $old. To update it, ask the maker to run: git pull --rebase origin $branch"
    }
    """

    /// Who the agents' commits are by (GitAuthor), where git on the box can't tell. Needs `$repo`.
    private static let author = """
    set_author() {
      [ -n "$2" ] && [ -z "$(git -C "$repo" config --get "$1" 2>/dev/null)" ] || return 0
      git -C "$repo" config --local "$1" "$2" >/dev/null 2>&1 || echo "note: git on the box couldn't store who your commits are by, so a maker's first commit may fail."
    }
    set_author user.name "$git_name"
    set_author user.email "$git_email"
    """

    /// The other branches and the tags, once the agent runs, by a job of its own that nobody waits for:
    /// the agent may ask for them, and what counts as pushed is counted against them. It holds no
    /// lock of the setup's. git changes no branch that somebody else has fetched since it looked, so
    /// it can't take one back. It writes down when it began, as that is how new its answer is. Of the
    /// secrets it keeps GitHub's alone, which the agent has as well.
    private static let catchUp = """
    if [ -z "$stale" ] && [ "$(all_age)" -ge \(fetchedSeconds) ]; then
      env \(unsetAll(but: ["GH_TOKEN"])) "$(command -v setsid || command -v nohup)" sh -c '
        \(sign)
        exec 7>"$2.lock"; flock -w 1 7 || exit 0
        began=$(date +%s); sign
        nice git -C "$1" fetch -q origin 7>&- || exit 0
        for at in "$2" "$1/.git/tako-fetched"; do echo "$began" > "$at.job" && mv -f "$at.job" "$at"; done
      ' sh "$repo" "$fetched" </dev/null >/dev/null 2>&1 8>&- 9>&- &
    fi
    """

    /// Takes the secrets and the bridge variables out of a program's environment, for `env`.
    private static var unset: String { unsetAll(but: []) }
    private static func unsetAll(but kept: Set<String>) -> String {
        (exportedNames + [BoxCarry.variable]).filter { !kept.contains($0) }.map { "-u \($0)" }.joined(separator: " ")
    }

    // MARK: - Steps a prepared box shares (GoldenBox)

    static let prelude = #"""
    fail() { echo "$*" >&2; exit 1; }
    q() { printf '%s' "$1" | sed "s/'/'\\\\''/g"; }
    shm="${TAKO_SHM_DIR:-/dev/shm}"
    mkdir -p "$HOME/.tako/sessions" "$HOME/work" || fail "can't create ~/.tako on the box"
    # In milliseconds. The uptime has hundredths, and reading it starts no program.
    clock() { if [ -r /proc/uptime ]; then read -r now idle </proc/uptime; now="${now%.*}${now#*.}0"; else now="$(date +%s)000"; fi; }
    clock; since="$now"
    took() { clock; echo "took: $1 $((now - since))"; since="$now"; }
    # Runs a command as root for \#(rootSeconds) s at most, then answers 124. `timeout` runs as root too, as this
    # user can't end root's programs. A sudo that hangs itself is left behind, without the locks.
    limit=$(command -v timeout) && limit="$limit -k 2 \#(rootSeconds)"
    root() {
      answer="$shm/tako-root-$$-$1"; rm -f "$answer"
      ( sudo -n $limit "$@"; echo $? > "$answer" ) </dev/null >/dev/null 2>&1 8>&- 9>&- &
      root_ends=$(($(date +%s) + \#(rootSeconds + 3)))
      until [ -s "$answer" ]; do
        [ "$(date +%s)" -lt "$root_ends" ] || return 124
        sleep 0.1
      done
      read -r answered < "$answer"; rm -f "$answer"
      return "$answered"
    }
    """#

    static let oncePerBox = """
    mark="$HOME/.tako/bootstrap-v\(version)"
    if [ ! -f "$mark" ]; then
      cat > "$HOME/.tmux.conf" <<'TAKO_TMUX'
    \(tmuxConf)
    TAKO_TMUX
      tmux source-file "$HOME/.tmux.conf" >/dev/null 2>&1
      git config --global credential.https://github.com.helper '!gh auth git-credential' || fail "git config failed"
      \(took(.basics))
      if [ -z "${TAKO_DEDICATED:-}" ] && [ -d /etc/ssh/sshd_config.d ]; then
        root sh -c '\(sshdReload)' sh \(sshdConf.split(separator: "\n").map { "'\($0)'" }.joined(separator: " "))
        case $? in 0) late= ;; 124|137) late=" within \(rootSeconds) seconds" ;; *) late=" (exit $?)" ;; esac
        [ -z "$late" ] || echo "note: the box's ssh didn't load Sandtrout's settings$late, so makers that start together may lose their connection until the box's next start."
        \(took(.ssh))
      fi
      touch "$mark"
      echo bootstrapped
    fi
    """

    /// Its arguments are the settings' lines. An sshd that doesn't run yet reads them when it starts.
    /// No single quotes: it is passed to `sh -c` inside them.
    private static let sshdReload = """
    printf "%s\\n" "$@" > /etc/ssh/sshd_config.d/tako.conf && command -v systemctl >/dev/null || exit 1
          for unit in ssh sshd; do systemctl is-active -q $unit && exec systemctl reload $unit; done; exit 0
    """

    /// No single quotes either.
    static let moshInstall = "sudo -n apt-get -o DPkg::Lock::Timeout=60 update -qq; "
        + "sudo -n env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y -qq mosh"

    /// Nothing to open where there is no ufw. Needs `prelude`.
    static let firewall = "{ ! command -v ufw >/dev/null 2>&1 || root ufw allow \(moshPorts)/udp; }"

    /// Writes each file atomically (base64, so no content can end a heredoc early).
    static func install(_ files: [RemoteAgentConfig.File]) -> String {
        files.map { file in
            let dir = (file.path as NSString).deletingLastPathComponent
            let data = Data(file.contents.utf8).base64EncodedString()
            // Its own temporary name: another agent's setup may write the same file right now.
            let tmp = shellQuote(file.path + ".tako-tmp.") + "$$"
            return "mkdir -p \(shellQuote(dir)) && printf '%s' '\(data)' | base64 -d > \(tmp) && chmod \(file.executable ? "755" : "644") \(tmp)"
                + " && mv -f \(tmp) \(shellQuote(file.path)) || fail \(shellQuote("can't write " + file.path))"
        }.joined(separator: "\n")
    }

    /// The lines of the script's output meant for the user.
    static func notes(in output: String) -> [String] {
        output.split(separator: "\n").filter { $0.hasPrefix("note: ") }.map { String($0.dropFirst("note: ".count)) }
    }

    /// What the script is busy with, from what it has printed so far.
    static func step(in output: String) -> String? {
        output.split(separator: "\n").last { $0.hasPrefix("step: ") }.map { String($0.dropFirst("step: ".count)) }
    }

    /// What the agent's new worktree really began from: a ref and a short commit, as in
    /// "origin/main 1a2b3c4". The ref is "carried" when work from this Mac was put on top, a branch
    /// without "origin/" when it is the box's own. Nil when no worktree was made. The box writes
    /// this line, so anything else in it is refused.
    static func base(in output: String) -> String? {
        guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("base: ") }) else { return nil }
        let words = line.dropFirst("base: ".count).split(separator: " ", omittingEmptySubsequences: false)
        guard words.count == 2, (1...200).contains(words[0].count), (4...40).contains(words[1].count),
              words[0].unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value != 127 }),
              words[1].allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return words.joined(separator: " ")
    }

    /// How long each part took, in milliseconds. Only names Sandtrout knows: the box doesn't choose what
    /// this Mac writes down.
    static func times(in output: String) -> [Part: Int] {
        var times: [Part: Int] = [:]
        for line in output.split(separator: "\n") where line.hasPrefix("took: ") {
            let words = line.split(separator: " ")
            guard words.count == 3, let part = Part(rawValue: String(words[1])), let ms = Int(words[2]), (0...Int(BoxSetup.longest) * 1000).contains(ms) else { continue }
            // The box's own part and the agent's may have been two scripts.
            times[part, default: 0] += ms
        }
        return times
    }

    /// Nil when the script had nothing to clone.
    static func cloneTries(in output: String) -> Int? {
        output.split(separator: "\n").last { $0.hasPrefix("clone-tries: ") }.flatMap { Int($0.dropFirst("clone-tries: ".count)) }
            .flatMap { (1...cloneTries).contains($0) ? $0 : nil }
    }

    /// Whether the script said one of its words ("created", "no-mosh").
    static func said(_ word: String, in output: String) -> Bool {
        output.split(separator: "\n").contains { $0 == word }
    }

    /// The session's bridge variables: who it is to Sandtrout, its token, and where the tunnel ends.
    static func bridgeEnvironment(for plan: CloudSessionPlan, token: String, port: UInt16) -> [String: String] {
        var env = ["HT_SESSION_ID": plan.sessionID, "HT_HOOK_TOKEN": token, "TAKO_BRIDGE_PORT": String(port)]
        if let label = plan.label, !label.isEmpty { env["HT_LABEL"] = label }
        if plan.channels == true { env["HT_CHANNELS"] = "1" }
        return env
    }

    /// The variables the script reads. Secrets are included only when they are plain tokens.
    static func environment(for plan: CloudSessionPlan, secrets: [String: String], signIn: BoxSignIn? = nil, bridge: [String: String] = [:],
                            home: String? = nil, ended: [String] = []) -> [String: String] {
        var env = ["TAKO_REPO_NAME": plan.projectName, "TAKO_REPO_URL": plan.repoURL, "TAKO_SESSION": plan.tmuxSession]
        if plan.sessionEnv == true { env["TAKO_SESSION_ENV"] = "1" }
        if let home { env["TAKO_HOME"] = home }
        if let signIn { env.merge(signIn.environment) { $1 } }
        if let replace = plan.replace { env["TAKO_REPLACE"] = replace }
        let ended = ended.filter { $0 != plan.tmuxSession && CloudTransport.isSafePathPart($0) }
        if !ended.isEmpty { env["TAKO_END"] = ended.joined(separator: " ") }
        for name in bridgeNames { if let value = bridge[name] { env[name] = value } }
        if let path = plan.worktreePath, let branch = plan.worktreeBranch {
            env["TAKO_WT_PATH"] = path
            env["TAKO_WT_BRANCH"] = branch
            if let base = plan.worktreeBase { env["TAKO_WT_BASE"] = base }
        }
        for name in secretNames {
            if let value = secrets[name], Vault.isPlainToken(value) { env[name] = value }
        }
        return env
    }

    /// The tmux session's command, written on the box: picks up the secrets and bridge variables,
    /// deletes their file, waits briefly for the bridge, and runs the agent in its folder. A clean exit of the agent ends the session.
    static func launcher(for plan: CloudSessionPlan) -> String {
        let dir = plan.remoteDir.isEmpty ? "" : "/" + plan.remoteDir
        return """
        #!/bin/sh
        f="${TAKO_SHM_DIR:-/dev/shm}/tako-\(plan.tmuxSession).env"
        [ -f "$f" ] && . "$f"
        rm -f "$f"
        # The bridge tunnel comes up beside the first attach: give it a moment, so the agent's
        # first hooks reach Sandtrout (any HTTP answer, even 401, means it's there).
        if [ -n "${TAKO_BRIDGE_PORT:-}" ]; then
          i=0
          while [ $i -lt 50 ] && ! curl -s -m 1 -o /dev/null "http://127.0.0.1:$TAKO_BRIDGE_PORT/" 2>/dev/null; do sleep 0.2; i=$((i + 1)); done
        fi
        cd "$HOME/work/\(plan.projectName)\(dir)" || { echo "[sandtrout] no folder $HOME/work/\(plan.projectName)\(dir) on the box"; sleep 30; exit 1; }
        \(BoxSignIn.launch(plan.firstCommand ?? plan.command, session: plan.tmuxSession, kind: plan.kind))

        """
    }
}
