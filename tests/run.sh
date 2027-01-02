#!/usr/bin/env bash
# Integration tests of the image: tests/run.sh [CASE...]
# IMAGE selects the image. Everything a run creates carries its run id.
set -euo pipefail
shopt -s inherit_errexit

IMAGE=${IMAGE:-ghcr.io/carpenter-softworks/sftpserver:dev}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RUN_ID=sftptest-$$-$RANDOM
LABEL=sftpserver.test=$RUN_ID
# What every client gets
COMMON_OPTS=(-F /dev/null -o StrictHostKeyChecking=yes -o NumberOfPasswordPrompts=1 -o ConnectTimeout=20)
SSH_OPTS=("${COMMON_OPTS[@]}" -o PubkeyAuthentication=no -o PreferredAuthentications=password)
# For key logins: no password, and no key of the caller's agent or home. The
# key comes with -i.
KEY_OPTS=("${COMMON_OPTS[@]}" -o PreferredAuthentications=publickey -o IdentitiesOnly=yes -o IdentityAgent=none)
# A case runs in its own subshell, so it may change these for itself
LOGIN=carpenter
PASSWORD=test-secret
CLIENT_TIMEOUT=30
# The capabilities of both Compose files: without KILL, ending sessions is hard
CAPABILITIES=(CHOWN DAC_OVERRIDE FOWNER SETGID SETUID SYS_CHROOT)
HARDENED=(--cap-drop ALL "${CAPABILITIES[@]/#/--cap-add=}" --security-opt no-new-privileges)
# The process limit of deploy/compose.production.yml
PROCESS_LIMIT=512
# What run_production gives a volume, which a case may change for itself
VOLUMES=(/etc/sftpserver /home /etc/ssh/keys)
# Lines of the start log
TEST_MODE='Test mode: failed logins are not rate-limited. CARPENTER_SFTP_MODE=production limits them.'
PRODUCTION_MODE='Production mode: too many failed logins block an address for a while.'
NO_USERS='Starting sshd, but no user is enabled. Add one with: docker exec -it CONTAINER sftp-user add NAME'
# The held sessions of a case, by their name
declare -A SESSION_PIDS=() SESSION_FDS=()

# Timing and load sensitive cases run alone, after the parallel batch
SERIAL=(parallel_logins healthy_fast)
CASES=(login_ok login_wrong login_special no_shell no_forward_local
    no_forward_tcp no_forward_unix files_roundtrip image_group readonly_gid root_readonly
    ownership ownership_running long_path home_names host_folder defaults_only password_required refused_users uid_in_use restart
    host_keys quiet_log log_no_config log_no_password compose_data
    compose_hardening user_add user_add_refused user_password user_disable
    user_remove user_parallel user_secrets users_kept users_env_password
    users_readonly users_full users_folder users_edited users_format
    users_invalid group_member sessions_end sessions_idle sessions_pending
    sessions_root sessions_stuck compose_users key_login key_only key_disabled
    key_refused key_format shared_home read_only user_set shared_folder
    test_mode_no_limit test_mode_many_keys mode_config production_login
    production_refused production_users_file production_penalty compose_production
    compose_production_hardening compose_shared_folder compose_upgrade compose_shipped
    "${SERIAL[@]}")

# --- helpers ----------------------------------------------------------------

# Every assertion ends in this explicitly: "! cmd" would not trigger set -e
fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# Prints a random port that is free, and reserves it within this run. With ports
# that Docker picks (127.0.0.1::22), Docker Desktop never connects some of the
# containers when many start at once.
free_port() {
    local port
    while port=$((20000 + RANDOM % 10000)); do
        mkdir "$TMP/port.$port" 2>/dev/null || continue
        (: <>"/dev/tcp/127.0.0.1/$port") 2>/dev/null || break
    done
    echo "$port"
}

# run_bare NAME [OPTION...]: starts a server with these settings only
run_bare() {
    local name=$RUN_ID-$1 port
    port=$(free_port)
    shift
    docker run -d --name "$name" --label "$LABEL" -p "127.0.0.1:$port:22" "$@" "$IMAGE" >/dev/null
}

# Like run_bare, but with the usual settings; the later arguments win
run_server() {
    local name=$1
    shift
    CARPENTER_SFTP_PASSWORD=$PASSWORD run_bare "$name" -e CARPENTER_SFTP_PASSWORD \
        -e CARPENTER_SFTP_USER="$LOGIN" -e CARPENTER_SFTP_UID=1000 -e CARPENTER_SFTP_GID=1000 "$@"
}

server() {
    run_server "$@"
    wait_ready "$RUN_ID-$1"
}

# run_production NAME [OPTION...]: a server in production mode, with the
# restrictions of deploy/compose.production.yml. The volumes are anonymous, so
# they go away with the container.
run_production() {
    local name=$1
    shift
    run_bare "$name" "${HARDENED[@]}" --read-only --tmpfs /run:mode=755 --pids-limit "$PROCESS_LIMIT" \
        "${VOLUMES[@]/#/--volume=}" -e CARPENTER_SFTP_MODE=production "$@"
}

production() {
    run_production "$@"
    wait_ready "$RUN_ID-$1"
}

# Prints "listening" or "exited", looking at the current start only.
# Polls the log: connecting would add lines to it.
wait_state() {
    local running started logs deadline=$((SECONDS + 60))
    while ((SECONDS < deadline)); do
        read -r running started < <(docker inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$1")
        logs=$(docker logs --since "$started" "$1" 2>&1)
        if [[ $logs == *"Server listening on"* ]]; then
            echo listening
            return
        elif [[ $running == false ]]; then
            echo exited
            return
        fi
        sleep 0.2
    done
    docker logs "$1" >&2
    fail "$1 neither listens nor exited within 60 s"
}

wait_ready() {
    local state
    state=$(wait_state "$1")
    [[ $state == listening ]] || {
        docker logs "$1"
        fail "$1 exited during startup"
    }
    wait_reachable "$1"
}

# After a restart under load, Docker Desktop forwards the port late, or for a
# moment to another container. So wait until this server's own host key answers.
wait_reachable() {
    local key port answer deadline=$((SECONDS + 60))
    key=$(docker exec "$1" cut -d ' ' -f 1,2 /etc/ssh/keys/ssh_host_ed25519_key.pub)
    while ((SECONDS < deadline)); do
        port=$(port_of "$1") || true
        answer=$(timeout 10 ssh-keyscan -T 5 -t ed25519 -p "$port" 127.0.0.1 2>&1) || true
        if [[ $answer == *"$key"* ]]; then
            # Clients accept this key only, so no case can test another server
            echo "[127.0.0.1]:$port $key" >>"$TMP/known_hosts"
            return
        fi
        echo "port $port does not lead to $1 yet: $answer"
        sleep 0.2
    done
    fail "$1 is not reachable on port $port after 60 s"
}

wait_healthy() {
    local status deadline=$((SECONDS + 60))
    while ((SECONDS < deadline)); do
        status=$(docker inspect -f '{{.State.Health.Status}}' "$1")
        [[ $status != healthy ]] || return 0
        sleep 0.2
    done
    docker logs "$1"
    fail "$1 is not healthy after 60 s, but $status"
}

# start_logged CONTAINER MODE_LINE START_LINE: the current start logged the two,
# in this order. Lines of sshd can come in between: it logs to stderr, and Docker
# mixes the two streams only roughly.
start_logged() {
    local started logs
    started=$(docker inspect -f '{{.State.StartedAt}}' "$1")
    logs=$(docker logs --since "$started" "$1" 2>&1)
    [[ $'\n'$logs$'\n' == *$'\n'"$3"$'\n'* && $'\n'${logs%%"$3"*} == *$'\n'"$2"$'\n'* ]] ||
        fail "expected the lines '$2' and '$3', but the log is:"$'\n'"$logs"
}

port_of() {
    local address
    address=$(docker port "$1" 22/tcp)
    echo "${address##*:}"
}

# An OpenSSH client that gets the password from askpass and cannot hang
client() {
    SFTP_TEST_PASSWORD=$PASSWORD SSH_ASKPASS=$ASKPASS SSH_ASKPASS_REQUIRE=force \
        timeout --foreground -k 5 "$CLIENT_TIMEOUT" \
        "$1" -o UserKnownHostsFile="$TMP/known_hosts" "${SSH_OPTS[@]}" "${@:2}"
}

# sftp_to CONTAINER, batch on stdin. BatchMode=no must precede -b for askpass.
sftp_to() {
    local port
    port=$(port_of "$1")
    client sftp -o BatchMode=no -b - -P "$port" "$LOGIN@127.0.0.1"
}

# ssh_to CONTAINER [OPTION...] 127.0.0.1 [COMMAND]
ssh_to() {
    local port
    port=$(port_of "$1")
    shift
    client ssh -p "$port" -l "$LOGIN" "$@"
}

# sftp_ls CONTAINER: one login, which may fail
sftp_ls() {
    echo ls | sftp_to "$1"
}

owner_of() {
    docker exec "$1" stat -c %u:%g "$2"
}

# Uploads random bytes to data/ in container $1, downloads and compares them
roundtrip() {
    head -c 100000 /dev/urandom >"$TMP/$1.up"
    sftp_to "$1" <<EOF
put $TMP/$1.up data/file
get data/file $TMP/$1.down
EOF
    cmp "$TMP/$1.up" "$TMP/$1.down" || fail "download differs from upload"
}

# wait_for WHAT COMMAND...: polls until the command succeeds, for 60 s at most
wait_for() {
    local what=$1 deadline=$((SECONDS + 60))
    shift
    until "$@"; do
        ((SECONDS < deadline)) || fail "no $what after 60 s"
        sleep 0.1
    done
}

# repeat TEXT COUNT
repeat() {
    local spaces
    printf -v spaces "%$2s" ''
    printf %s "${spaces// /$1}"
}

# --- users ------------------------------------------------------------------

# Made by other tools than the image's, both of the password zoe-secret
# shellcheck disable=SC2016 # no $ here is the shell's
SHA256='$5$saltsalt$.3zqvvw/yHPCK6w42NkV07DOSCtr.aG.y6TMop3QBJ2'
# shellcheck disable=SC2016
BCRYPT='$2b$05$CCCCCCCCCCCCCCCCCCCCC.xg/cjxCD0dZ6zem4MrQbDppOdCEeNli'

# A public key of a security key, made up of random bytes
SK='sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIBltAtZXhy+vy771LbmZIMBCNBzRFfcoS9nP3Owprc3/AAAABHNzaDo= made up'

# users_volume VOLUME: a new volume with the users file from stdin
users_volume() {
    docker volume create --label "$LABEL" "$1" >/dev/null
    docker run --rm -i --name "$1-prepare" --label "$LABEL" -v "$1:/v" \
        --entrypoint sh "$IMAGE" -c 'umask 077 && cat >/v/users'
}

# sftp_user STATUS CONTAINER ARG..., stdin is passed on: runs sftp-user, which
# must exit with STATUS. Sets OUTPUT and ERRORS to what it printed. Call it with
# a redirection and not in a pipeline, which would lose the two.
sftp_user() {
    local want=$1 c=$2 rc=0 errors interactive=(-i)
    shift 2
    # Now and then docker exec -i does not pass on the end of an empty stdin, and
    # the command waits for ever. Without -i, its stdin is empty anyway.
    [[ ! /dev/stdin -ef /dev/null ]] || interactive=()
    errors=$(mktemp "$TMP/errors.XXXXXX")
    OUTPUT=$(timeout --foreground 30 docker exec "${interactive[@]}" "$c" sftp-user "$@" 2>"$errors") || rc=$?
    ERRORS=$(<"$errors")
    printf 'sftp-user %s: exit %s\n%s\n%s\n' "${*@Q}" "$rc" "$OUTPUT" "$ERRORS"
    ((rc == want)) || fail "sftp-user $* exited with $rc, not $want"
    # Also tells a refusal of the command from one of Docker
    ((want != 1)) || grep -Eq '^(sftp-user|/etc/sftpserver/users:[0-9]+): ' <<<"$ERRORS" ||
        fail "no error of sftp-user on stderr"
}

# add_user CONTAINER NAME [OPTION...]: the password is NAME-secret
add_user() {
    sftp_user 0 "$1" add "${@:2}" <<<"$2-secret"
}

# The first line of list
HEADER='^NAME +UID +HOME +ACCESS +PASSWORD +KEYS +STATUS *'

# listed NAME [COLUMN=REGEX...]: the last output has the row of NAME. A column
# that is not named must be what a plain add gives.
listed() {
    local uid=1000 home=$1 access=read-write password=yes keys=0 status=enabled column
    for column in "${@:2}"; do
        case $column in
        uid=* | home=* | access=* | password=* | keys=* | status=*) local "$column" ;;
        *) fail "list has no column '$column'" ;;
        esac
    done
    grep -Eq "^$1 +$uid +$home +$access +$password +$keys +$status *\$" <<<"$OUTPUT" ||
        fail "list has no row '$*':"$'\n'"$OUTPUT"
}

# logs_in CONTAINER NAME PASSWORD
logs_in() {
    local LOGIN=$2 PASSWORD=$3
    echo ls | sftp_to "$1" || fail "$2 cannot log in"
}

# denied CONTAINER NAME PASSWORD: the server refuses the authentication
denied() {
    local LOGIN=$2 PASSWORD=$3 out rc=0
    out=$(echo ls | sftp_to "$1" 2>&1) || rc=$?
    echo "$out"
    ((rc != 0)) || fail "$2 can log in"
    grep -q 'Permission denied (.*password' <<<"$out" ||
        fail "$2: not an authentication failure"
}

# sftp_refused CONTAINER REASON COMMAND: LOGIN gets in, but COMMAND fails with
# REASON, a regex for the end of the client's message about the path
sftp_refused() {
    local out rc=0
    out=$(echo "$3" | sftp_to "$1" 2>&1) || rc=$?
    echo "$out"
    ((rc != 0)) || fail "$LOGIN is allowed: $3"
    grep -Eq "$2"$'\r?$' <<<"$out" || fail "$LOGIN: failed for another reason: $3"
}

# closed_unasked OUTPUT: sshd closed the connection without an answer to a
# password
closed_unasked() {
    [[ $1 != *'Permission denied'* ]] &&
        grep -Eq 'kex_exchange_identification|Connection (closed|reset) by' <<<"$1"
}

# wrong_logins CONTAINER COUNT: LOGIN tries that many wrong passwords at once.
# All are waited for before any is judged, so that no client outlives a failing
# case. sshd must refuse each. Sets WRONG to how many got to the password.
wrong_logins() {
    local i out pids=() got_in=()
    for ((i = 1; i <= $2; i++)); do
        PASSWORD=wrong-$i sftp_ls "$1" >"$TMP/$1.wrong$i" 2>&1 &
        pids+=($!)
    done
    for ((i = 1; i <= $2; i++)); do
        ! wait "${pids[i - 1]}" || got_in+=("$i")
    done
    ((${#got_in[@]} == 0)) || fail "logins with a wrong password got in: ${got_in[*]}"
    WRONG=0
    for ((i = 1; i <= $2; i++)); do
        out=$(<"$TMP/$1.wrong$i")
        echo "$out"
        if [[ $out == *'Permission denied ('*password* ]]; then
            WRONG=$((WRONG + 1))
        else
            closed_unasked "$out" || fail "login $i with a wrong password: not refused by sshd"
        fi
    done
}

# --- keys -------------------------------------------------------------------

# make_key FILE COMMENT [OPTION...]: a key pair, without a passphrase
make_key() {
    ssh-keygen -q -t ed25519 -N '' -C "$2" -f "$1" "${@:3}"
}

key_fingerprint() {
    local line
    line=$(ssh-keygen -lf "$1.pub")
    awk '{ print $2 }' <<<"$line"
}

# key_to CONTAINER NAME KEY, batch on stdin
key_to() {
    local LOGIN=$2 SSH_OPTS=("${KEY_OPTS[@]}" -i "$3")
    sftp_to "$1"
}

# key_logs_in CONTAINER NAME KEY
key_logs_in() {
    echo ls | key_to "$@" || fail "$2 cannot log in with ${3##*/}"
}

# key_denied CONTAINER NAME KEY: the server refuses the authentication
key_denied() {
    local out rc=0
    out=$(echo ls | key_to "$@" 2>&1) || rc=$?
    echo "$out"
    ((rc != 0)) || fail "$2 can log in with ${3##*/}"
    grep -q 'Permission denied (publickey' <<<"$out" ||
        fail "$2: not a refusal of the key"
}

# --- sessions ---------------------------------------------------------------

# The processes of the user's sessions and logins, found in the same way as by
# end_sessions in sftp-user
session_pids() {
    local rc=0
    docker exec "$1" pgrep -f "^sshd-session: ${2//./[.]}([ @]|\$)" || rc=$?
    ((rc <= 1)) || fail "pgrep exited with $rc"
}

# no_session CONTAINER NAME VERB: nothing of NAME is left once VERB has returned
no_session() {
    local left
    left=$(session_pids "$1" "$2")
    [[ -z $left ]] || fail "$3 left processes: $left"
}

has_session() {
    local pids
    pids=$(session_pids "$1" "$2")
    [[ -n $pids ]]
}

gone() {
    ! kill -0 "$1" 2>/dev/null
}

# Says goodbye through every held session, so that no client outlives its case
close_sessions() {
    local fd
    for fd in "${SESSION_FDS[@]}"; do
        echo bye >&"$fd"
    done
}

# hold_session CONTAINER NAME SESSION [HOME]: opens an SFTP session of NAME, whose
# password is NAME-secret, and proves that it answers. Its commands come from a
# FIFO that the case keeps open, so the client stays until the server ends it.
hold_session() {
    local LOGIN=$2 PASSWORD=$2-secret CLIENT_TIMEOUT=300 fifo=$TMP/$1.$3 fd
    mkfifo "$fifo"
    exec {fd}<>"$fifo"
    sftp_to "$1" <"$fifo" >"$fifo.log" 2>&1 &
    SESSION_PIDS[$3]=$!
    SESSION_FDS[$3]=$fd
    trap close_sessions EXIT
    probe_session "$1" "${4-$2}" "$3"
}

# probe_session CONTAINER HOME SESSION: a folder made through it appears
probe_session() {
    local dir=$3-$RANDOM$RANDOM
    echo "mkdir data/$dir" >&"${SESSION_FDS[$3]}"
    wait_for "answer of session $3 (see $1.$3.log)" docker exec "$1" test -d "/home/$2/data/$dir"
}

# blocking_askpass FILE: an askpass that holds its client at the prompt until
# FILE.answer appears. FILE.asked says that the client has come that far.
blocking_askpass() {
    cat >"$1" <<'END'
#!/bin/sh
: >"$0.asked"
tries=0
while [ ! -e "$0.answer" ] && [ "$tries" -lt 900 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
printf '%s\n' "$SFTP_TEST_PASSWORD"
END
    chmod +x "$1"
}

# session_ended SESSION: the server has closed the connection
session_ended() {
    local pid=${SESSION_PIDS[$1]} rc=0
    # An idle sftp client may notice only with its next command
    echo ls >&"${SESSION_FDS[$1]}"
    wait_for "end of session $1" gone "$pid"
    wait "$pid" || rc=$?
    ((rc != 124)) || fail "session $1 ran into the client's timeout"
    unset "SESSION_PIDS[$1]" "SESSION_FDS[$1]"
}

# --- login ------------------------------------------------------------------

case_login_ok() {
    server login_ok
    echo ls | sftp_to "$RUN_ID-login_ok"
}

case_login_wrong() {
    server login_wrong
    denied "$RUN_ID-login_wrong" carpenter not-the-password
}

case_login_special() {
    # The backslashes catch a shell that expands escapes on the way to mkpasswd
    IFS= read -r PASSWORD <<'EOF'
a b$c"d'e\tf\ng\\h:i#j%k*lü
EOF
    server login_special
    echo ls | sftp_to "$RUN_ID-login_special"
}

case_no_shell() {
    local tty out
    server no_shell
    for tty in -T -tt; do
        out=$(ssh_to "$RUN_ID-no_shell" -v -E "$TMP/no_shell$tty" "$tty" 127.0.0.1 id 2>&1) || true
        echo "$tty: $out"
        # Without this, a failed login would pass the case
        grep -q 'Authenticated to' "$TMP/no_shell$tty" || fail "login failed"
        [[ $out != *uid=* ]] || fail "$tty ran a command"
    done
}

case_no_forward_local() {
    local out
    server no_forward_local
    # stdin stays open, so that an allowed forwarding has time to answer
    out=$(sleep 3 | ssh_to "$RUN_ID-no_forward_local" -v -E "$TMP/local.log" \
        -W 127.0.0.1:22 127.0.0.1) || true
    grep -v '^debug' "$TMP/local.log" || true
    [[ $out != *SSH-2.0* ]] || fail "the forwarding delivered the SSH banner"
    grep -q 'Authenticated to' "$TMP/local.log" || fail "login failed"
    grep -q 'open failed' "$TMP/local.log" || fail "the server did not refuse the channel"
}

# refuse_remote CASE LISTEN: ssh -N stays connected if the server accepts
refuse_remote() {
    local out rc=0
    server "$1"
    CLIENT_TIMEOUT=10
    out=$(ssh_to "$RUN_ID-$1" -N -R "$2:127.0.0.1:1" -o ExitOnForwardFailure=yes \
        127.0.0.1 2>&1) || rc=$?
    echo "$out"
    ((rc != 124)) || fail "the server accepted the forwarding"
    grep -q 'remote port forwarding failed' <<<"$out" || fail "ssh failed for another reason"
}

case_no_forward_tcp() {
    refuse_remote no_forward_tcp 0
}

case_no_forward_unix() {
    refuse_remote no_forward_unix /data/s
}

# --- files ------------------------------------------------------------------

case_files_roundtrip() {
    local c=$RUN_ID-files_roundtrip owner
    server files_roundtrip -e CARPENTER_SFTP_UID=4242 -e CARPENTER_SFTP_GID=4343
    roundtrip "$c"
    owner=$(owner_of "$c" "/home/$LOGIN/data/file")
    [[ $owner == 4242:4343 ]] || fail "the upload belongs to $owner, not 4242:4343"
}

# sshd counts the primary group too, so with this GID everybody could only read
case_readonly_gid() {
    local c=$RUN_ID-readonly_gid gid name bad=0
    gid=$(docker run --rm --name "$c-group" --label "$LABEL" --entrypoint sh "$IMAGE" \
        -c 'grep "^sftpreadonly:" /etc/group | cut -d : -f 3')
    [[ -n $gid ]] || fail "the image has no group sftpreadonly"
    run_server readonly_gid-number -e CARPENTER_SFTP_GID="$gid"
    run_server readonly_gid-zero -e CARPENTER_SFTP_GID="0$gid"
    users_volume "$c" <<<'user zoe'
    run_bare readonly_gid-file -e CARPENTER_SFTP_GID="$gid" -v "$c:/etc/sftpserver"
    for name in number zero file; do
        refused "readonly_gid-$name" \
            'CARPENTER_SFTP_GID is the group ID of sftpreadonly, whose members can only read' || bad=1
    done
    ((bad == 0)) || fail "see above"
}

# GID 100 is the group "users" of the image
case_image_group() {
    local c=$RUN_ID-image_group owner
    server image_group -e CARPENTER_SFTP_GID=100
    roundtrip "$c"
    owner=$(owner_of "$c" "/home/$LOGIN/data/file")
    [[ $owner == 1000:100 ]] || fail "the upload belongs to $owner, not 1000:100"
}

case_root_readonly() {
    local c=$RUN_ID-root_readonly command
    server root_readonly
    for command in "put $TMP/askpass /probe" "mkdir /probe"; do
        sftp_refused "$c" '/probe.*Permission denied' "$command"
    done
}

case_ownership() {
    local c=$RUN_ID-ownership volume=$RUN_ID-ownership data=/home/$LOGIN/data
    local entries count wrong passwd
    docker volume create --label "$LABEL" "$volume" >/dev/null
    docker run --rm --name "$c-prepare" --label "$LABEL" -v "$volume:/v" \
        --entrypoint sh "$IMAGE" -euc '
        cd /v
        mkdir dir private
        touch file dir/file private/file
        ln -s /etc/passwd link
        ln -s /etc/passwd dir/link
        chown -R 555:555 private
        chmod 700 private'
    server ownership -v "$volume:$data" \
        -e CARPENTER_SFTP_UID=4242 -e CARPENTER_SFTP_GID=4343
    entries=$(docker exec "$c" find "$data" -exec stat -c '%u:%g %N' {} +)
    count=$(wc -l <<<"$entries")
    ((count == 8)) || fail "expected 8 entries, found $count: $entries"
    # /etc/passwd is a symlink, and the file behind it is what counts
    passwd=$(docker exec "$c" stat -L -c %u:%g /etc/passwd)
    [[ $passwd == 0:0 ]] || fail "/etc/passwd belongs to $passwd"
    wrong=$(grep -v '^4242:4343 ' <<<"$entries") || true
    [[ -z $wrong ]] || fail "not owned by 4242:4343:"$'\n'"$wrong"
}

# The start gives files in a home to its user, and nothing else may walk
# through it: while somebody is logged in, root could be led elsewhere through a
# swapped folder
case_ownership_running() {
    local c=$RUN_ID-ownership_running owner
    server ownership_running
    add_user "$c" bob
    docker exec "$c" touch /home/bob/data/file
    sftp_user 0 "$c" apply
    owner=$(owner_of "$c" /home/bob/data/file)
    [[ $owner == 0:0 ]] || fail "apply gave the file to $owner"
    sftp_user 0 "$c" remove bob
    add_user "$c" bob
    owner=$(owner_of "$c" /home/bob/data/file)
    [[ $owner == 0:0 ]] || fail "add gave the file to $owner"
    docker restart "$c" >/dev/null
    wait_ready "$c"
    owner=$(owner_of "$c" /home/bob/data/file)
    [[ $owner == 1000:1000 ]] || fail "the file belongs to $owner after the start, not 1000:1000"
}

# A user can build a path that is too long for root to follow from /
case_long_path() {
    local c=$RUN_ID-long_path owner logs
    server long_path
    add_user "$c" bob
    # After bob in the file, so that the start reaches zoe only if it goes on
    add_user "$c" zoe
    docker exec "$c" su -s /bin/sh -c '
        cd /home/bob/data
        for i in $(seq 30); do
            mkdir "$1" && cd "$1" || break
        done' bob sh "$(repeat d 200)"
    docker exec "$c" touch /home/bob/data/file /home/zoe/data/file
    # Root's and next to data, so the start must get there although the walk
    # through data fails
    docker exec "$c" sh -c 'mkdir -p /home/bob/shared/sub && touch /home/bob/shared/sub/file'
    docker restart "$c" >/dev/null
    wait_ready "$c"
    logs=$(docker logs "$c" 2>&1)
    grep -q 'Some files in /home/bob could not be given to 1000:1000' <<<"$logs" ||
        fail "the path is not too long, or the log does not say so"
    for owner in "$(owner_of "$c" /home/bob/data/file)" "$(owner_of "$c" /home/zoe/data/file)" \
        "$(owner_of "$c" /home/bob/shared/sub/file)"; do
        [[ $owner == 1000:1000 ]] || fail "a file belongs to $owner, not 1000:1000"
    done
    logs_in "$c" bob bob-secret
    logs_in "$c" carpenter "$PASSWORD"
}

# A volume can bring folders with any name into a home. A line break in one must
# not lead the start to another path. One folder is root's, which the user gets,
# and one belongs to somebody else, which keeps its owner.
case_home_names() {
    local c=$RUN_ID-home_names one=$'x\netc' two=$'x\n-print' owners
    docker volume create --label "$LABEL" "$c" >/dev/null
    # shellcheck disable=SC2016 # the container's shell expands these
    docker run --rm --name "$c-prepare" --label "$LABEL" -v "$c:/v" --entrypoint sh "$IMAGE" \
        -c 'cd /v && mkdir "$1" "$2" && chown 555:555 "$2"' sh "$one" "$two"
    server home_names "${HARDENED[@]}" -v "$c:/home/$LOGIN"
    owners=$(docker exec "$c" stat -c %u:%g /etc/ssh/sshd_config /etc/sftpserver/users /entrypoint.sh)
    [[ $owners == $'0:0\n0:0\n0:0' ]] || fail "files of the system were given away:"$'\n'"$owners"
    owners=$(docker exec "$c" stat -c %u:%g "/home/$LOGIN/$one" "/home/$LOGIN/$two")
    [[ $owners == $'1000:1000\n555:555' ]] ||
        fail "expected the folder of root to be the user's and the other one to be kept:"$'\n'"$owners"
}

# Tests mount folders of the host with sample files next to data, and a start
# must leave their owner alone. Root's group alone does not make a file root's.
# data-old is not data: what is root's below it is given away like elsewhere.
case_host_folder() {
    local c=$RUN_ID-host_folder folder start name now logs
    local -A before
    # shellcheck disable=SC2016 # the container's shell expands these
    local list='cd "$1" && find . -exec stat -c "%u:%g %a %Y %N" {} + | sort'
    for folder in samples data-old; do
        docker volume create --label "$LABEL" "$c-$folder" >/dev/null
        name=
        [[ $folder != data-old ]] || name=sub/of-root
        before[$folder]=$(docker run --rm --name "$c-prepare" --label "$LABEL" -v "$c-$folder:/v" \
            --entrypoint sh "$IMAGE" -euc 'cd /v
            mkdir sub
            echo sample >file
            echo sample >sub/file
            echo sample >root-group
            chmod 755 . sub
            chmod 644 file sub/file root-group
            chown 1001:1001 . sub file sub/file
            chown 1001:0 root-group
            [ -z "$2" ] || { echo sample >"$2" && chmod 644 "$2"; }
            '"$list" sh /v "$name")
    done
    # What the start changes: only the owner of the file of root
    folder='data-old'
    before[$folder]=$(awk '{ sub(/^0:0 /, "1000:1000 "); print }' <<<"${before[$folder]}" | sort)
    server host_folder "${HARDENED[@]}" -v "$c-samples:/home/$LOGIN/samples" \
        -v "$c-data-old:/home/$LOGIN/data-old"
    for start in start restart; do
        if [[ $start == restart ]]; then
            docker restart "$c" >/dev/null
            wait_ready "$c"
        fi
        for folder in samples data-old; do
            now=$(docker exec "$c" sh -c "$list" sh "/home/$LOGIN/$folder")
            [[ $now == "${before[$folder]}" ]] ||
                fail "after the $start, $folder should be:"$'\n'"${before[$folder]}"$'\n'"but is:"$'\n'"$now"
        done
    done
    logs=$(docker logs "$c" 2>&1)
    [[ $logs != *'Some files'* ]] || fail "the log reports files that could not be given:"$'\n'"$logs"
    sftp_to "$c" <<EOF
get samples/sub/file $TMP/$c.samples
get data-old/file $TMP/$c.old
EOF
    [[ $(<"$TMP/$c.samples") == sample && $(<"$TMP/$c.old") == sample ]] || fail "the user reads something else"
}

# --- user management --------------------------------------------------------

case_user_add() {
    local c=$RUN_ID-user_add started now owner
    # Not the defaults, so that a fixed 1000 would not pass
    server user_add -e CARPENTER_SFTP_UID=4242 -e CARPENTER_SFTP_GID=4343
    started=$(docker inspect -f '{{.State.StartedAt}}' "$c")
    add_user "$c" bob
    logs_in "$c" bob bob-secret
    LOGIN=bob PASSWORD=bob-secret roundtrip "$c"
    owner=$(owner_of "$c" /home/bob/data/file)
    [[ $owner == 4242:4343 ]] || fail "bob's upload belongs to $owner, not 4242:4343"
    # Windows pipes the password with CR LF at the end
    sftp_user 0 "$c" add dave --uid 2000 <<<$'dave-secret\r'
    LOGIN=dave PASSWORD=dave-secret roundtrip "$c"
    owner=$(owner_of "$c" /home/dave/data/file)
    [[ $owner == 2000:4343 ]] || fail "dave's upload belongs to $owner, not 2000:4343"
    logs_in "$c" carpenter "$PASSWORD"
    now=$(docker inspect -f '{{.State.StartedAt}}' "$c")
    [[ $now == "$started" ]] || fail "the server was restarted"
    sftp_user 0 "$c" list
    [[ ${OUTPUT%%$'\n'*} =~ $HEADER$ ]] || fail "wrong header"
    listed carpenter uid=4242
    listed bob uid=4242
    listed dave uid=2000
    # Without a users file there is the header only
    OUTPUT=$(timeout --foreground 60 docker run --rm --name "$c-bare" --label "$LABEL" \
        --entrypoint sftp-user "$IMAGE" list) || fail "list fails or hangs without a users file"
    [[ $OUTPUT =~ $HEADER$ ]] || fail "not the header only: $OUTPUT"
}

case_user_add_refused() {
    local c=$RUN_ID-user_add_refused before name uid input long max home homes owner
    server user_add_refused
    sftp_user 0 "$c" list
    before=$OUTPUT
    listed carpenter

    long=$(repeat n 33)
    for name in '' carpenter root sshd guest unknown a:b a/b .dot -dash 'bob$' "$long" 'a b' \
        $'bob\nuser eve' $'bob\t'; do
        sftp_user 1 "$c" add "$name" <<<valid-secret
    done
    for uid in 0 22 abc 4294967295 $'2000\n  disabled'; do
        sftp_user 1 "$c" add bob --uid "$uid" <<<valid-secret
    done

    # Empty, then missing
    echo >"$TMP/$c.empty"
    for input in "$TMP/$c.empty" /dev/null; do
        sftp_user 1 "$c" add bob <"$input"
        [[ $ERRORS == *"docker exec -i"* ]] || fail "the error does not name 'docker exec -i'"
    done
    max=$(repeat p 256)
    # 129 characters, but 258 bytes
    long=$(repeat ü 129)
    for input in $'one\ntwo\n' $'one\ntwo' $'one\n\n' "${max}p" "$long"; do
        sftp_user 1 "$c" add bob < <(printf %s "$input")
    done

    for home in a/b .. .dot -dash "$(repeat n 33)"; do
        sftp_user 1 "$c" add bob --home "$home" <<<valid-secret
        [[ $ERRORS == *'invalid home name'* ]] || fail "--home $home: not refused for its name"
    done
    sftp_user 1 "$c" add bob --home '' <<<valid-secret
    [[ $ERRORS == *empty* ]] || fail "the error does not say that the home is empty"

    sftp_user 2 "$c"
    [[ -n $ERRORS ]] || fail "no usage on stderr"
    sftp_user 2 "$c" frobnicate
    sftp_user 2 "$c" add <<<valid-secret

    sftp_user 0 "$c" list
    [[ $OUTPUT == "$before" ]] || fail "list changed from:"$'\n'"$before"
    homes=$(docker exec "$c" ls /home)
    [[ $homes == carpenter ]] || fail "a refused add made a home: $homes"
    logs_in "$c" carpenter "$PASSWORD"

    # A link in place of the folder must not lead root elsewhere
    docker exec "$c" sh -c 'mkdir /home/eve && ln -s /etc /home/eve/data'
    sftp_user 1 "$c" add eve <<<valid-secret
    owner=$(owner_of "$c" /etc)
    [[ $owner == 0:0 ]] || fail "add gave /etc to $owner"

    # The longest name and password are fine, so add does not refuse everything
    name=$(repeat n 32)
    sftp_user 0 "$c" add "$name" <<<"$max"
    logs_in "$c" "$name" "$max"
    denied "$c" "$name" "${max%p}q"
}

case_user_password() {
    local c=$RUN_ID-user_password
    # Not the default name, which the command must not assume
    LOGIN=primary
    server user_password
    add_user "$c" bob
    hold_session "$c" bob open
    sftp_user 0 "$c" password bob < <(printf %s new-secret)
    probe_session "$c" bob open
    logs_in "$c" bob new-secret
    denied "$c" bob bob-secret
    sftp_user 1 "$c" password nobody-here <<<other-secret
    sftp_user 1 "$c" password primary <<<other-secret
    [[ $ERRORS == *CARPENTER_SFTP_PASSWORD* ]] || fail "the error does not name the variable"
    logs_in "$c" primary "$PASSWORD"
    denied "$c" primary other-secret
}

case_user_disable() {
    local c=$RUN_ID-user_disable started
    server user_disable
    add_user "$c" bob
    logs_in "$c" bob bob-secret
    sftp_user 0 "$c" disable bob
    denied "$c" bob bob-secret
    sftp_user 0 "$c" disable bob
    sftp_user 0 "$c" list
    listed bob status=disabled
    listed carpenter
    sftp_user 1 "$c" disable nobody-here
    sftp_user 1 "$c" enable nobody-here
    docker restart "$c" >/dev/null
    wait_ready "$c"
    logs_in "$c" carpenter "$PASSWORD"
    denied "$c" bob bob-secret
    sftp_user 0 "$c" enable bob
    sftp_user 0 "$c" enable bob
    logs_in "$c" bob bob-secret

    # The user of the variables too, although every start writes their password
    sftp_user 0 "$c" disable carpenter
    docker restart "$c" >/dev/null
    wait_ready "$c"
    denied "$c" carpenter "$PASSWORD"
    logs_in "$c" bob bob-secret
    started=$(docker logs "$c" 2>&1 | grep '^Starting sshd' | tail -n 1)
    [[ $started == 'Starting sshd for: bob' ]] || fail "the last start says '$started'"

    sftp_user 0 "$c" disable bob
    docker restart "$c" >/dev/null
    wait_ready "$c"
    start_logged "$c" "$TEST_MODE" "$NO_USERS"
}

case_user_remove() {
    local c=$RUN_ID-user_remove accounts
    server user_remove
    add_user "$c" bob
    add_user "$c" eve
    LOGIN=bob PASSWORD=bob-secret roundtrip "$c"
    sftp_user 0 "$c" remove bob
    [[ $OUTPUT$ERRORS == */home/bob* ]] || fail "remove does not say where the files are"
    denied "$c" bob bob-secret
    docker exec "$c" cat /home/bob/data/file | cmp - "$TMP/$c.up" || fail "bob's file is gone"
    sftp_user 1 "$c" remove bob
    sftp_user 1 "$c" remove carpenter
    [[ $ERRORS == *CARPENTER_SFTP_PASSWORD* ]] || fail "the error does not name the variable"
    sftp_user 0 "$c" list
    ! grep -q '^bob ' <<<"$OUTPUT" || fail "bob is still listed"
    accounts=$(docker exec "$c" cat /etc/passwd /etc/shadow /etc/group)
    grep -q '^eve:' <<<"$accounts" || fail "eve has no account"
    ! grep -Eq '(^|[:,])bob(,|:|$)' <<<"$accounts" || fail "bob still has an account"
    listed carpenter
    listed eve
    logs_in "$c" eve eve-secret
    logs_in "$c" carpenter "$PASSWORD"

    # Such as after a lost volume: apply says so, and nobody is left
    docker exec "$c" rm /etc/sftpserver/users
    sftp_user 0 "$c" apply
    no_file_said
    denied "$c" eve eve-secret
    denied "$c" carpenter "$PASSWORD"
}

# The message of apply without a users file, which is no error
no_file_said() {
    grep -qx 'There is no file /etc/sftpserver/users, and so no users' <<<"$ERRORS" ||
        fail "apply does not say that there is no users file: '$ERRORS'"
}

case_user_parallel() {
    local c=$RUN_ID-user_parallel i pids=() lost=()
    server user_parallel
    for i in {1..10}; do
        add_user "$c" "user$i" >"$TMP/$c.add$i" 2>&1 &
        pids+=($!)
    done
    for i in {1..10}; do
        wait "${pids[i - 1]}" || lost+=("user$i")
        cat "$TMP/$c.add$i"
    done
    ((${#lost[@]} == 0)) || fail "adding failed for: ${lost[*]}"
    sftp_user 0 "$c" list
    for i in {1..10}; do
        listed "user$i"
    done
    # Every one of them, as a render that lost a race would leave some out
    for i in {1..10}; do
        logs_in "$c" "user$i" "user$i-secret"
    done
}

case_user_secrets() {
    local c=$RUN_ID-user_secrets first second third printed="" file logs mode secret names
    first=first-$RANDOM$RANDOM second=second-$RANDOM$RANDOM third=third-$RANDOM$RANDOM
    PASSWORD=$first
    server user_secrets
    sftp_user 0 "$c" add bob <<<"$second"
    printed+=$OUTPUT$ERRORS
    sftp_user 0 "$c" password bob <<<"$third"
    printed+=$OUTPUT$ERRORS
    # Refused input must not come back either
    sftp_user 1 "$c" password bob <<<"$second"$'\n'"$third"
    printed+=$OUTPUT$ERRORS
    logs_in "$c" bob "$third"
    sftp_user 0 "$c" list
    [[ $OUTPUT != *'$'* ]] || fail "list shows a hash"
    file=$(docker exec "$c" cat /etc/sftpserver/users)
    grep -Eq '^[[:space:]]*user[[:space:]]+bob' <<<"$file" || fail "the users file has no bob"
    mode=$(docker exec "$c" stat -c %a /etc/sftpserver/users)
    [[ $mode == 600 ]] || fail "the users file has mode $mode, not 600"
    mode=$(docker exec "$c" stat -L -c %a /etc/shadow)
    [[ $mode == 640 ]] || fail "/etc/shadow has mode $mode, not 640"
    logs=$(docker logs "$c" 2>&1)
    for secret in "$first" "$second" "$third"; do
        [[ $logs != *"$secret"* ]] || fail "the log holds a password"
        [[ $file != *"$secret"* ]] || fail "the users file holds a password"
        [[ $printed != *"$secret"* ]] || fail "sftp-user printed a password"
    done

    # A stand-in for sshd, which overwrites its environment with its title
    printf '#!/bin/sh\nenv | cut -d = -f 1\n' >"$TMP/$c.sshd"
    chmod 755 "$TMP/$c.sshd"
    names=$(CARPENTER_SFTP_PASSWORD=$first docker run --rm --name "$c-env" --label "$LABEL" \
        -e CARPENTER_SFTP_PASSWORD -v "$TMP/$c.sshd:/usr/sbin/sshd:ro" "$IMAGE")
    grep -qx PATH <<<"$names" || fail "no environment: $names"
    ! grep -q CARPENTER_SFTP_PASSWORD <<<"$names" || fail "sshd gets the password"
}

case_users_kept() {
    local c=$RUN_ID-users_kept volume=$RUN_ID-users_kept before owner logs name
    docker volume create --label "$LABEL" "$volume" >/dev/null
    server users_kept-1 -v "$volume:/etc/sftpserver"
    add_user "$c-1" bob
    add_user "$c-1" dave --uid 2000
    add_user "$c-1" eve
    sftp_user 0 "$c-1" disable eve
    sftp_user 0 "$c-1" list
    before=$OUTPUT
    docker rm -f "$c-1" >/dev/null

    run_bare users_kept-2 -v "$volume:/etc/sftpserver"
    wait_ready "$c-2"
    sftp_user 0 "$c-2" list
    [[ $OUTPUT == "$before" ]] || fail "list changed from:"$'\n'"$before"
    logs=$(docker logs "$c-2" 2>&1)
    for name in carpenter bob dave; do
        grep -Eq "^Starting sshd for:.* $name( |\$)" <<<"$logs" || fail "the start does not name $name"
    done
    logs_in "$c-2" carpenter "$PASSWORD"
    denied "$c-2" eve eve-secret
    LOGIN=bob PASSWORD=bob-secret roundtrip "$c-2"
    LOGIN=dave PASSWORD=dave-secret roundtrip "$c-2"
    owner=$(owner_of "$c-2" /home/dave/data/file)
    [[ $owner == 2000:1000 ]] || fail "dave's upload belongs to $owner, not 2000:1000"
    # No variable owns a user here
    sftp_user 0 "$c-2" password carpenter <<<changed-secret
    logs_in "$c-2" carpenter changed-secret
}

case_users_env_password() {
    local c=$RUN_ID-users_env_password volume=$RUN_ID-users_env_password before old
    docker volume create --label "$LABEL" "$volume" >/dev/null
    server users_env_password-1 -v "$volume:/etc/sftpserver"
    add_user "$c-1" bob
    sftp_user 0 "$c-1" list
    before=$OUTPUT
    docker rm -f "$c-1" >/dev/null

    old=$PASSWORD
    PASSWORD=changed-secret
    server users_env_password-2 -v "$volume:/etc/sftpserver"
    logs_in "$c-2" carpenter "$PASSWORD"
    denied "$c-2" carpenter "$old"
    logs_in "$c-2" bob bob-secret
    sftp_user 0 "$c-2" list
    [[ $OUTPUT == "$before" ]] || fail "list changed from:"$'\n'"$before"
    docker rm -f "$c-2" >/dev/null

    # Another name adds a user, and the old one stays
    LOGIN=primary
    server users_env_password-3 -v "$volume:/etc/sftpserver"
    logs_in "$c-3" primary "$PASSWORD"
    logs_in "$c-3" carpenter "$PASSWORD"
    logs_in "$c-3" bob bob-secret
}

# unchanged CONTAINER USERS LIST: add is refused, and nothing is different.
# Leaves the error of add in ERRORS.
unchanged() {
    local refusal
    sftp_user 1 "$1" add eve <<<eve-secret
    refusal=$ERRORS
    sftp_user 0 "$1" list
    [[ $OUTPUT == "$3" ]] || fail "list changed from:"$'\n'"$3"
    expect_users "$1" "$2"
    docker exec "$1" test ! -e /etc/sftpserver/users.new || fail "users.new is left"
    logs_in "$1" carpenter "$PASSWORD"
    logs_in "$1" bob bob-secret
    denied "$1" eve eve-secret
    ERRORS=$refusal
}

case_users_readonly() {
    local c=$RUN_ID-users_readonly volume=$RUN_ID-users_readonly users list logs
    docker volume create --label "$LABEL" "$volume" >/dev/null
    server users_readonly-1 -v "$volume:/etc/sftpserver"
    add_user "$c-1" bob
    add_user "$c-1" dave
    sftp_user 0 "$c-1" disable dave
    sftp_user 0 "$c-1" list
    list=$OUTPUT
    users=$(docker exec "$c-1" cat /etc/sftpserver/users)
    docker cp "$c-1:/etc/sftpserver/users" "$TMP/$c.users"
    docker rm -f "$c-1" >/dev/null

    run_bare users_readonly-folder -v "$volume:/etc/sftpserver:ro"
    wait_ready "$c-folder"
    unchanged "$c-folder" "$users" "$list"
    [[ $ERRORS == *read-only* ]] || fail "the error does not say read-only"
    # There is nothing to save for a user who is disabled already
    sftp_user 0 "$c-folder" disable dave
    sftp_user 1 "$c-folder" disable bob
    sftp_user 1 "$c-folder" add-key bob <<<"$SK"
    [[ -z $OUTPUT ]] || fail "add-key prints a key that it did not add"

    run_bare users_readonly-file -v "$TMP/$c.users:/etc/sftpserver/users"
    wait_ready "$c-file"
    unchanged "$c-file" "$users" "$list"
    [[ $ERRORS == *folder* && $ERRORS == *mount* ]] ||
        fail "the error does not say to mount the folder"

    run_server users_readonly-env -v "$volume:/etc/sftpserver:ro"
    refused users_readonly-env read-only || fail "see above"
    logs=$(docker logs "$c-env" 2>&1)
    [[ $logs == *CARPENTER_SFTP_USER* && $logs == *CARPENTER_SFTP_PASSWORD* ]] ||
        fail "the log does not name CARPENTER_SFTP_USER and CARPENTER_SFTP_PASSWORD"
}

# awk does not notice a full disk, which once replaced the file by an empty one.
# One page holds the file of the first user, but not a second file.
case_users_full() {
    local c=$RUN_ID-users_full
    server users_full --tmpfs /etc/sftpserver:size=4k
    sftp_user 1 "$c" add bob <<<bob-secret
    [[ $ERRORS == *full* ]] || fail "the error does not say that the disk may be full"
    sftp_user 0 "$c" list
    listed carpenter
    logs_in "$c" carpenter "$PASSWORD"
}

# Docker makes a folder of a file that is missing on the host
case_users_folder() {
    run_server users_folder --tmpfs /etc/sftpserver/users
    refused users_folder 'mount the folder /etc/sftpserver' || fail "see above"
}

case_users_edited() {
    local c=$RUN_ID-users_edited
    server users_edited
    add_user "$c" bob
    docker exec -i "$c" sh -c 'cat >>/etc/sftpserver/users' <<EOF
user zoe
  password $SHA256
user yan
  password $BCRYPT
user nopass
EOF
    denied "$c" zoe zoe-secret
    # A user who is added by hand has no home before apply makes it
    sftp_user 0 "$c" apply
    LOGIN=zoe PASSWORD=zoe-secret roundtrip "$c"
    logs_in "$c" yan zoe-secret
    logs_in "$c" bob bob-secret
    sftp_user 0 "$c" list
    listed nopass password=no
    denied "$c" nopass ''
    denied "$c" nopass zoe-secret

    # A mistake keeps everything as it was
    docker exec "$c" sed -i -e '/^user yan/,/password/d' -e '$a nonsense' /etc/sftpserver/users
    sftp_user 1 "$c" apply
    [[ $ERRORS == */etc/sftpserver/users:* ]] || fail "the error does not name the line"
    logs_in "$c" yan zoe-secret
    docker exec "$c" sed -i '/^nonsense/d' /etc/sftpserver/users
    sftp_user 0 "$c" apply
    denied "$c" yan zoe-secret
    logs_in "$c" zoe zoe-secret
}

# expect_users CONTAINER TEXT: the users file is exactly that. In TEXT, HASH may
# stand in place of every new hash.
expect_users() {
    local file
    file=$(docker exec "$1" cat /etc/sftpserver/users)
    [[ $file != "$2" ]] || return 0
    file=$(docker exec "$1" sed 's/\$6\$.*/HASH/' /etc/sftpserver/users)
    diff <(echo "$2") <(echo "$file") || fail "the users file is not as expected"
}

# The command leaves alone what people wrote. The lines of eve end in CR LF.
case_users_format() {
    local c=$RUN_ID-users_format volume=$RUN_ID-users_format cr=$'\r' bob eve
    bob='# The first one
user bob
  # changed every month
  password HASH
  home old
  # only for a while
  readonly
  # the ID of the files
  uid 2000'
    eve="
# About eve
user eve$cr
  password $SHA256$cr
  disabled$cr
# The end"
    users_volume "$volume" <<<"${bob/HASH/"$BCRYPT"}"$'\n'"$eve"
    run_bare users_format -v "$volume:/etc/sftpserver"
    wait_ready "$c"
    logs_in "$c" bob zoe-secret

    sftp_user 0 "$c" password bob <<<new-secret
    expect_users "$c" "$bob"$'\n'"$eve"
    logs_in "$c" bob new-secret
    sftp_user 0 "$c" disable bob
    expect_users "$c" "$bob"$'\n  disabled\n'"$eve"
    sftp_user 0 "$c" enable bob
    expect_users "$c" "$bob"$'\n'"$eve"
    # New directives take the place of the first one that they replace or drop
    sftp_user 0 "$c" set bob --home x --read-only
    bob=${bob/$'home old\n  # only for a while\n  readonly'/$'home x\n  readonly\n  # only for a while'}
    expect_users "$c" "$bob"$'\n'"$eve"
    sftp_user 0 "$c" set bob --read-write --home y
    bob=${bob/$'home x\n  readonly'/home y}
    expect_users "$c" "$bob"$'\n'"$eve"
    sftp_user 0 "$c" enable eve
    expect_users "$c" "$bob"$'\n'"${eve/  disabled$cr$'\n'/}"
    logs_in "$c" eve zoe-secret
    sftp_user 0 "$c" remove bob
    expect_users "$c" "${eve/  disabled$cr$'\n'/}"
}

# users_refused NAME, a users file on stdin: the server reports the lines that
# are marked with " <", once each, and no others. The test removes the marks. A
# message after one is what the server must say about that line.
users_refused() {
    local c=$RUN_ID-$1 file want got logs message
    file=$(cat)
    users_volume "$c" <<<"$(awk -F ' <' '{ print $1 }' <<<"$file")"
    run_bare "$1" -v "$c:/etc/sftpserver"
    refused "$1" '^/etc/sftpserver/users:[0-9]+: .' || fail "see above"
    logs=$(docker logs "$c" 2>&1)
    echo "$logs"
    want=$(grep -n ' <' <<<"$file" | cut -d : -f 1)
    got=$(sed -nE 's|^/etc/sftpserver/users:([0-9]+): .*|\1|p' <<<"$logs" | sort -n)
    [[ $got == "$want" ]] ||
        fail "reported lines ${got//$'\n'/ }, but the bad ones are ${want//$'\n'/ }"
    while read -r message; do
        grep -qxF "/etc/sftpserver/users:$message" <<<"$logs" || fail "the log has no '$message'"
    done < <(awk -F ' <' '$2 != "" { print NR ": " $2 }' <<<"$file")
    [[ $logs != *PlantedSecret* ]] || fail "the log repeats a secret"
}

case_users_invalid() {
    local secret=PlantedSecret sha256 sha512 bcrypt long type i=0 good=""
    local blob=AAAAC3NzaC1lZDI1NTE5 latin=$'\xff' escape=$'\e[31m' bell=$'\a' tab=$'\t'
    local comment='the comment of the key holds a control character or is not UTF-8'
    # Some lines are not UTF-8, and the tools here must take them byte by byte
    local -x LC_ALL=C
    sha256=\$5\$rounds=5000\$saltsalt\$$(repeat a 43)
    sha512=\$6\$saltsalt\$$(repeat b 86)
    bcrypt=\$2b\$10\$$(repeat c 53)
    long=$(repeat n 33)
    # Every type, each with a value of its own. Only the format is checked here.
    for type in ssh-ed25519 ssh-rsa ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 \
        ecdsa-sha2-nistp521 sk-ssh-ed25519@openssh.com sk-ecdsa-sha2-nistp256@openssh.com; do
        i=$((i + 1))
        good+="  key $type AAA$i a comment"$'\n'
    done
    users_refused users_invalid <<EOF
# password $secret
  password $sha512 <
#$latin a comment in another encoding

user good
$(printf '\t')password $sha512
  password $sha512 <
  frobnicate $secret <
user bad:name <
user root <
user good <
  uid 0 <
user second
    # frobnicate
  uid 22 <
  password $sha256$(printf '\r')
user third
  password $secret <
  uid 4294967295 <
user fourth
  password \$y\$j9T\$$secret\$$(repeat d 43) <
  disabled yes <
user fifth
  uid <
  password <
user sixth
  uid 2000 2001 <
  password $bcrypt
  disabled
  disabled <
user $long <
user seventh
  password \$6\$saltsalt\$$secret <
  home /$secret <
user eighth
  uid abc <
  password \$6\$rounds=5000\$saltsalt\$$(repeat b 86)
user ninth extra <
user keys
$good  key ssh-ed25519 $blob
  key ssh-ed25519 AA== Müller
  key ssh-ed25519 AAA=
  key ssh-ed25519 AAAB $latin$escape $secret <$comment
  key ssh-ed25519 AAAC $bell $secret <$comment
  key ssh-ed25519 AAAD a${tab}b $secret <$comment
  key ssh-ed25519 $blob $secret <key is repeated
  key command="$secret" ssh-ed25519 $blob <key must start with a supported type
  key cert-authority ssh-ed25519 $blob <key must start with a supported type
  key ssh-dss $blob $secret <key must start with a supported type
  key $secret <key must start with a supported type
  key ssh-ed25519 AAAAA $secret <key is not valid base64
  key ssh-ed25519 A=== <key is not valid base64
  key ssh-ed25519 AA=A <key is not valid base64
  key ssh-ed25519 AAA- $secret <key is not valid base64
  key ssh-ed25519 <
  key <
  home a/b <invalid home name
user other
  key ssh-ed25519 $blob
  home .. <invalid home name
  readonly yes <
user more
  home $long <invalid home name
  readonly
  readonly <
user last
  home <
  home two words <
user twice
  home one
  home two <
EOF

    # Users of one home with different IDs, which only the whole file shows. The
    # directives come in any order, and a home can be that of the name.
    users_refused users_invalid-homes <<EOF
user one
  home two
user two <users one and two share the home two, but not the user ID
  uid 2000
user three
  home pool
user four
  uid 1000
  home pool
user five <users three and five share the home pool, but not the user ID
  home pool
  uid 2000
EOF

    # With another mistake, no home is compared: that would name lines without
    # one, and repeat what was refused
    users_refused users_invalid-first <<EOF
user one
  home pool
user two
  home pool
  uid 0 <uid must be a number from 1 to 4294967294
user one <user one is repeated
  home pool
  uid 2000
user three
  home /$secret <invalid home name
user four
  home /$secret <invalid home name
  uid 2000
EOF
}

# An image built on this one may put a user of its own into the group
case_group_member() {
    local c=$RUN_ID-group_member group
    server group_member
    docker exec "$c" sed -i 's/^sftpusers:.*:/&root/' /usr/share/sftpserver/group
    add_user "$c" bob
    group=$(docker exec "$c" grep '^sftpusers:' /etc/group)
    [[ $group == *:root,carpenter,bob ]] || fail "wrong members: $group"
    logs_in "$c" bob bob-secret
}

# --- public keys ------------------------------------------------------------

case_key_login() {
    local c=$RUN_ID-key_login one=$TMP/key_login.one two=$TMP/key_login.two
    local eve=$TMP/key_login.eve first second
    make_key "$one" "bob's laptop"
    make_key "$two" second -t ecdsa
    make_key "$eve" eve -t rsa
    server key_login
    add_user "$c" bob
    # There is no password on stdin, and none is asked for
    sftp_user 0 "$c" add eve --no-password </dev/null
    first=$(key_fingerprint "$one")
    second=$(key_fingerprint "$two")
    sftp_user 0 "$c" add-key bob < <(cat "$one.pub" "$two.pub")
    [[ $OUTPUT == "$first ssh-ed25519 bob's laptop"$'\n'"$second ecdsa-sha2-nistp256 second" ]] ||
        fail "add-key does not print what it added"
    sftp_user 0 "$c" add-key eve <"$eve.pub"
    key_logs_in "$c" bob "$one"
    key_logs_in "$c" bob "$two"
    key_logs_in "$c" eve "$eve"
    # Each user has keys of its own
    key_denied "$c" bob "$eve"
    key_denied "$c" eve "$one"
    logs_in "$c" bob bob-secret
    denied "$c" eve eve-secret

    sftp_user 0 "$c" list-keys bob
    [[ $OUTPUT == "$first ssh-ed25519 bob's laptop"$'\n'"$second ecdsa-sha2-nistp256 second" ]] ||
        fail "list-keys does not print the two keys"
    sftp_user 0 "$c" list
    listed bob keys=2
    listed eve password=no keys=1
    listed carpenter

    sftp_user 0 "$c" remove-key bob "$first"
    key_denied "$c" bob "$one"
    key_logs_in "$c" bob "$two"
    sftp_user 0 "$c" list-keys bob
    [[ $OUTPUT == "$second ecdsa-sha2-nistp256 second" ]] ||
        fail "list-keys does not print the key that is left"
    sftp_user 0 "$c" remove-key eve "$(key_fingerprint "$eve")"
    key_denied "$c" eve "$eve"
    sftp_user 0 "$c" list-keys eve
    [[ -z $OUTPUT ]] || fail "list-keys prints something for a user without keys"

    echo "$SK" >"$TMP/$c.sk.pub"
    first=$(key_fingerprint "$TMP/$c.sk")
    sftp_user 0 "$c" add-key eve <"$TMP/$c.sk.pub"
    sftp_user 0 "$c" list-keys eve
    [[ $OUTPUT == "$first sk-ssh-ed25519@openssh.com made up" ]] || fail "list-keys does not print the sk key"
    sftp_user 0 "$c" remove-key eve "$first"
    sftp_user 0 "$c" list-keys eve
    [[ -z $OUTPUT ]] || fail "the sk key is still there"
}

# A users file with a key is all a server needs
case_key_only() {
    local c=$RUN_ID-key_only key=$TMP/key_only.key
    make_key "$key" carpenter
    printf 'user carpenter\n  key %s\n' "$(<"$key.pub")" >"$TMP/$c.users"
    run_bare key_only -v "$TMP/$c.users:/etc/sftpserver/users:ro"
    wait_ready "$c"
    head -c 100000 /dev/urandom >"$TMP/$c.up"
    key_to "$c" carpenter "$key" <<EOF
put $TMP/$c.up data/file
get data/file $TMP/$c.down
EOF
    cmp "$TMP/$c.up" "$TMP/$c.down" || fail "download differs from upload"
    denied "$c" carpenter "$PASSWORD"
    sftp_user 0 "$c" list
    listed carpenter password=no keys=1
}

# hold_key CONTAINER NAME KEY FOLDER: starts a client that connects, but sends
# its key only once the file $ASKPASS.answer appears, and then makes data/FOLDER.
# Sets HELD_PID. The client asks for the passphrase of KEY, which is PASSWORD,
# before it knows what to offer: KEY is in PEM format and has no .pub file.
hold_key() {
    rm -f "$ASKPASS.asked" "$ASKPASS.answer"
    echo "mkdir data/$4" | CLIENT_TIMEOUT=120 key_to "$1" "$2" "$3" >"$TMP/$1.$4" 2>&1 &
    HELD_PID=$!
    wait_for "passphrase prompt" test -e "$ASKPASS.asked"
    wait_for "login of $2 on the server" has_session "$1" "$2"
    ! gone "$HELD_PID" || fail "the client has ended before it sent its key"
}

# release_key CONTAINER FOLDER: lets the client of hold_key go on, and returns
# its exit status
release_key() {
    local rc=0
    : >"$ASKPASS.answer"
    wait_for "end of the client" gone "$HELD_PID"
    wait "$HELD_PID" || rc=$?
    cat "$TMP/$1.$2"
    ((rc != 124)) || fail "the client ran into its timeout"
    return "$rc"
}

case_key_disabled() {
    local c=$RUN_ID-key_disabled key=$TMP/key_disabled.key ASKPASS=$TMP/key_disabled.askpass rc
    blocking_askpass "$ASKPASS"
    # Else a failing case would leave the client behind
    trap ': >"$TMP/key_disabled.askpass.answer"' EXIT
    server key_disabled "${HARDENED[@]}"
    # From here on the passphrase of the key, which askpass answers with
    PASSWORD='key-passphrase'
    make_key "$key" bob -t ecdsa -m PEM -N "$PASSWORD"
    mv "$key.pub" "$TMP/$c.pub"
    add_user "$c" bob
    sftp_user 0 "$c" add-key bob <"$TMP/$c.pub"

    # A held client gets in if nothing happens meanwhile
    hold_key "$c" bob "$key" before
    release_key "$c" before || fail "the held client cannot log in"
    docker exec "$c" test -d /home/bob/data/before || fail "the held client ran no command"

    hold_key "$c" bob "$key" pending
    sftp_user 0 "$c" disable bob
    no_session "$c" bob disable
    rc=0
    release_key "$c" pending || rc=$?
    ((rc != 0)) || fail "the waiting login got in"
    docker exec "$c" test ! -e /home/bob/data/pending || fail "the waiting login ran a command"
    key_denied "$c" bob "$key"
    sftp_user 0 "$c" list
    listed bob keys=1 status=disabled
    sftp_user 0 "$c" enable bob
    key_logs_in "$c" bob "$key"

    # Disabled by hand: nothing ends the login, so the server must refuse the key
    hold_key "$c" bob "$key" by-hand
    docker exec "$c" sed -i '/^user bob$/a disabled' /etc/sftpserver/users
    sftp_user 0 "$c" apply
    has_session "$c" bob || fail "apply ended the waiting login"
    rc=0
    release_key "$c" by-hand || rc=$?
    ((rc != 0)) || fail "the waiting login got in after apply"
    grep -q 'Permission denied (publickey' "$TMP/$c.by-hand" || fail "the key was not refused"
    docker exec "$c" test ! -e /home/bob/data/by-hand || fail "the waiting login ran a command"
}

# add_key_refused CONTAINER USERS LINES INPUT [MESSAGE]: add-key for bob refuses
# INPUT for its lines LINES and no others, with MESSAGE if one is given, and the
# users file is still USERS
add_key_refused() {
    local form='^sftp-user: line ([0-9]+) of the input: ' got
    sftp_user 1 "$1" add-key bob <<<"$4"
    got=$(sed -E "s/$form.*/\1/" <<<"$ERRORS" | paste -sd ' ')
    [[ $got == "$3" ]] || fail "not the errors of line $3, but of: $got"
    [[ -z ${5-} ]] || grep -qxF "sftp-user: line $3 of the input: $5" <<<"$ERRORS" || fail "the error is not '$5'"
    # Every key starts like this
    [[ $ERRORS != *AAAA* && $ERRORS != *PlantedSecret* ]] || fail "the error repeats the line"
    expect_users "$1" "$2"
}

case_key_refused() {
    local c=$RUN_ID-key_refused one=$TMP/key_refused.one two=$TMP/key_refused.two
    local three=$TMP/key_refused.three first second blob before input long call line
    make_key "$one" one
    make_key "$two" two
    make_key "$three" three
    first=$(<"$one.pub")
    second=$(<"$two.pub")
    read -r _ blob _ <"$two.pub"
    server key_refused
    add_user "$c" bob
    sftp_user 0 "$c" add-key bob <<<"$first"
    before=$(docker exec "$c" cat /etc/sftpserver/users)

    # Options, cut off keys, wrong types, no key, and the key that is there
    # already
    for input in "command=\"PlantedSecret\" $second" "cert-authority $second" "restrict $second" \
        "ssh-ed25519 ${blob:0:40} cut off" "ssh-ed25519 ${blob:0:41} cut off" "ssh-rsa $blob" \
        "ssh-dss $blob" PlantedSecret "$first" "${first% *} renamed"; do
        add_key_refused "$c" "$before" 1 "$input"
    done
    # A comment could change the terminal of whoever lists the keys
    for input in $'\xff\e[31m' $'bell\a' $'a\ttab'; do
        add_key_refused "$c" "$before" 1 "ssh-ed25519 $blob $input" \
            'the comment of the key holds a control character or is not UTF-8'
    done
    add_key_refused "$c" "$before" 2 "$second"$'\n'"${second% *} again"
    # A good key is not added when another is refused
    add_key_refused "$c" "$before" 2 "$second"$'\n'"ssh-ed25519 ${blob:0:40}"
    # Blank and comment lines count too
    add_key_refused "$c" "$before" 4 "# new keys"$'\n\n'"$second"$'\n'"restrict $second"$'\n'"$(<"$three.pub")"
    add_key_refused "$c" "$before" '1 3' "restrict $second"$'\n'"$second"$'\n'"cert-authority $second"
    printf '\n# only a comment\n\r' >"$TMP/$c.comments"
    for input in "$TMP/$c.comments" /dev/null; do
        sftp_user 1 "$c" add-key bob <"$input"
        [[ $ERRORS == *'there is no key in the input; pass it on stdin, with docker exec -i'* ]] ||
            fail "the error does not say how to pass the keys"
        expect_users "$c" "$before"
    done
    # More than 64 KiB, also with a line break as the first byte too many, which
    # must not get lost with the keys after it
    long=$(head -c 70000 /dev/zero | tr '\0' p)
    line=$second$'\n#'
    for input in "$line$long" "$line${long:0:65536-${#line}}"$'\n'"$(<"$three.pub")"; do
        sftp_user 1 "$c" add-key bob < <(printf %s "$input")
        [[ $ERRORS == *'the input is longer than 64 KiB'* ]] || fail "not refused for its length"
        expect_users "$c" "$before"
    done

    for call in add-key 'add-key bob more' list-keys 'list-keys bob more' remove-key \
        'remove-key bob' 'remove-key bob SHA256:x more'; do
        # shellcheck disable=SC2086 # the words are the arguments
        sftp_user 2 "$c" $call <<<"$second"
    done
    for call in 'add-key nobody-here' 'list-keys nobody-here' 'remove-key nobody-here SHA256:x'; do
        # shellcheck disable=SC2086 # the words are the arguments
        sftp_user 1 "$c" $call <<<"$second"
    done
    sftp_user 1 "$c" remove-key bob "$(key_fingerprint "$two")"
    expect_users "$c" "$before"
    sftp_user 0 "$c" list
    listed bob keys=1
    key_denied "$c" bob "$two"
    key_denied "$c" bob "$three"
    key_logs_in "$c" bob "$one"

    # What was refused is fine without its fault, and 64 KiB are not too much
    sftp_user 0 "$c" add-key bob < <(printf %s "$line${long:0:65536-${#line}}")
    [[ $OUTPUT == "$(key_fingerprint "$two") ssh-ed25519 two" ]] || fail "add-key does not print the one key it added"
    key_logs_in "$c" bob "$two"

    # A key that ssh-keygen refuses can only be written by hand
    docker exec "$c" sed -i '/^user bob$/a key ssh-ed25519 AAAA' /etc/sftpserver/users
    line=$(docker exec "$c" grep -n '^key ssh-ed25519 AAAA$' /etc/sftpserver/users)
    sftp_user 0 "$c" list-keys bob
    [[ $OUTPUT == "$(key_fingerprint "$one") ssh-ed25519 one"$'\n'"$(key_fingerprint "$two") ssh-ed25519 two" ]] ||
        fail "list-keys does not print the good keys"
    [[ $ERRORS == "sftp-user: /etc/sftpserver/users:${line%%:*}: not a key that ssh-keygen reads" ]] ||
        fail "list-keys does not warn with the line"
}

# add-key and remove-key leave alone what people wrote. The lines of eve end in
# CR LF.
case_key_format() {
    local c=$RUN_ID-key_format volume=$RUN_ID-key_format cr=$'\r' name type blob
    local old spare new bare evekey evenew bob eve comment
    # Nothing on the way to the file may expand this
    # shellcheck disable=SC2016
    comment='C:\new\table $HOME `id` "q" %s * Müller'
    for name in old spare evekey evenew; do
        make_key "$TMP/$c.$name" "$name"
    done
    make_key "$TMP/$c.new" "$comment"
    make_key "$TMP/$c.bare" ''
    read -r type blob _ <"$TMP/$c.old.pub"
    old=$(printf '\tkey  %s   %s   the  old laptop' "$type" "$blob")
    spare="  key $(<"$TMP/$c.spare.pub")"
    new="  key $(<"$TMP/$c.new.pub")"
    read -r type blob _ <"$TMP/$c.bare.pub"
    bare="  key $type $blob"
    evekey="  key $(<"$TMP/$c.evekey.pub")$cr"
    evenew="  key $(<"$TMP/$c.evenew.pub")"
    bob="# The first one
user bob
  # changed every month
  password $SHA256
$old
  # the next one goes
$spare
  uid 2000"
    eve="
# About eve
user eve$cr
$evekey"
    users_volume "$volume" <<<"$bob"$'\n'"$eve"$'\n# The end'
    run_bare key_format -v "$volume:/etc/sftpserver"
    wait_ready "$c"
    key_logs_in "$c" bob "$TMP/$c.old"
    key_logs_in "$c" bob "$TMP/$c.spare"
    key_logs_in "$c" eve "$TMP/$c.evekey"

    # Blank lines, comments and a CR at the end are not part of the keys
    sftp_user 0 "$c" add-key bob < <(printf '# ignored\n\n%s\r\n\n%s\r\n' "${new#  key }" "${bare#  key }")
    expect_users "$c" "$bob"$'\n'"$new"$'\n'"$bare"$'\n'"$eve"$'\n# The end'
    key_logs_in "$c" bob "$TMP/$c.new"
    key_logs_in "$c" bob "$TMP/$c.bare"
    sftp_user 0 "$c" list-keys bob
    (($(wc -l <<<"$OUTPUT") == 4)) || fail "list-keys does not print 4 lines"
    grep -qxF "$(key_fingerprint "$TMP/$c.new") ssh-ed25519 $comment" <<<"$OUTPUT" ||
        fail "list-keys does not print the comment as it is"
    grep -qxF "$(key_fingerprint "$TMP/$c.bare") ssh-ed25519" <<<"$OUTPUT" ||
        fail "list-keys does not print the key without a comment as 'FINGERPRINT TYPE'"

    sftp_user 0 "$c" remove-key bob "$(key_fingerprint "$TMP/$c.spare")"
    bob=${bob/$'\n'"$spare"/}
    expect_users "$c" "$bob"$'\n'"$new"$'\n'"$bare"$'\n'"$eve"$'\n# The end'
    key_denied "$c" bob "$TMP/$c.spare"
    key_logs_in "$c" bob "$TMP/$c.old"

    sftp_user 0 "$c" add-key eve <"$TMP/$c.evenew.pub"
    expect_users "$c" "$bob"$'\n'"$new"$'\n'"$bare"$'\n'"$eve"$'\n'"$evenew"$'\n# The end'
    # Only a key of that user
    sftp_user 1 "$c" remove-key eve "$(key_fingerprint "$TMP/$c.old")"
    sftp_user 0 "$c" remove-key eve "$(key_fingerprint "$TMP/$c.evekey")"
    eve=${eve/$'\n'"$evekey"/}
    expect_users "$c" "$bob"$'\n'"$new"$'\n'"$bare"$'\n'"$eve"$'\n'"$evenew"$'\n# The end'
    key_denied "$c" eve "$TMP/$c.evekey"
    key_logs_in "$c" eve "$TMP/$c.evenew"
}

# --- homes and access -------------------------------------------------------

# bob and dave share the home of alice. Removing bob ends the sessions of bob
# and of nobody else there.
case_shared_home() {
    local c=$RUN_ID-shared_home file before homes
    server shared_home "${HARDENED[@]}"
    add_user "$c" alice
    add_user "$c" bob --home alice
    # The default ID, given as a number
    add_user "$c" dave --uid 1000 --home alice
    head -c 100000 /dev/urandom >"$TMP/$c.alice"
    head -c 100000 /dev/urandom >"$TMP/$c.bob"
    LOGIN=alice PASSWORD=alice-secret sftp_to "$c" <<EOF
put $TMP/$c.alice data/file
EOF
    LOGIN=bob PASSWORD=bob-secret sftp_to "$c" <<EOF
get data/file $TMP/$c.1
put $TMP/$c.bob data/file
put $TMP/$c.bob data/of-bob
EOF
    cmp "$TMP/$c.alice" "$TMP/$c.1" || fail "bob does not read alice's file"
    LOGIN=alice PASSWORD=alice-secret sftp_to "$c" <<EOF
get data/file $TMP/$c.2
put $TMP/$c.alice data/of-bob
EOF
    cmp "$TMP/$c.bob" "$TMP/$c.2" || fail "bob did not overwrite alice's file"
    LOGIN=bob PASSWORD=bob-secret sftp_to "$c" <<EOF
get data/of-bob $TMP/$c.3
EOF
    cmp "$TMP/$c.alice" "$TMP/$c.3" || fail "alice did not overwrite bob's file"
    homes=$(docker exec "$c" ls /home)
    [[ $homes == $'alice\ncarpenter' ]] || fail "not the homes of alice and carpenter: $homes"

    add_user "$c" carol --uid 2000
    sftp_user 0 "$c" list
    listed alice
    listed bob home=alice
    listed dave home=alice
    before=$OUTPUT
    file=$(docker exec "$c" cat /etc/sftpserver/users)
    sftp_user 1 "$c" add eve --uid 2000 --home alice <<<eve-secret
    grep -Eq '^sftp-user: users [a-z]+ and eve share the home alice, but not the user ID$' <<<"$ERRORS" ||
        fail "add: not refused for the user ID"
    sftp_user 1 "$c" set carol --home alice
    grep -Eq '^sftp-user: users [a-z]+ and [a-z]+ share the home alice, but not the user ID$' <<<"$ERRORS" ||
        fail "set: not refused for the user ID"
    sftp_user 0 "$c" list
    [[ $OUTPUT == "$before" ]] || fail "list changed from:"$'\n'"$before"
    expect_users "$c" "$file"

    # The same in a file that says it
    docker exec "$c" sed -i '/^user carol$/a home alice' /etc/sftpserver/users
    sftp_user 1 "$c" apply
    grep -Eq '^/etc/sftpserver/users:[0-9]+: users [a-z]+ and carol share the home alice, but not the user ID$' \
        <<<"$ERRORS" || fail "apply: not refused for the user ID"
    logs_in "$c" carol carol-secret
    docker exec "$c" sed -i '/^user carol$/{n;d;}' /etc/sftpserver/users

    hold_session "$c" alice open
    hold_session "$c" bob bobs alice
    sftp_user 0 "$c" remove bob
    [[ $OUTPUT == *'Their files are still in /home/alice/data.'* ]] || fail "remove does not name the home"
    no_session "$c" bob remove
    session_ended bobs
    probe_session "$c" alice open
    denied "$c" bob bob-secret
    docker exec "$c" cat /home/alice/data/file | cmp - "$TMP/$c.bob" || fail "the shared file is gone"
    logs_in "$c" dave dave-secret
}

# bob only reads in the home of alice, who writes there
case_read_only() {
    local c=$RUN_ID-read_only data=/home/alice/data before after group command commands out
    server read_only
    # As an image built on this one may do
    docker exec "$c" sed -i 's/^sftpreadonly:.*:/&root/' /usr/share/sftpserver/group
    add_user "$c" alice
    add_user "$c" bob --home alice --read-only
    group=$(docker exec "$c" grep '^sftpreadonly:' /etc/group)
    [[ $group == *:root,bob ]] || fail "wrong members: $group"
    sftp_user 0 "$c" list
    listed alice
    listed bob home=alice access=read-only

    head -c 100000 /dev/urandom >"$TMP/$c.up"
    LOGIN=alice PASSWORD=alice-secret sftp_to "$c" <<EOF
put $TMP/$c.up data/file
put $TMP/$c.up data/other
mkdir data/dir
EOF
    # In an order in which all of them work for somebody who may write
    commands=("put $TMP/askpass data/new" "put $TMP/askpass data/file"
        "chmod 600 data/other" "rename data/other data/renamed" "rm data/file"
        "mkdir data/made" "rmdir data/dir" "ln -s new data/link")
    before=$(docker exec "$c" find "$data" -exec stat -c '%a %s %Y %N' {} +)
    for command in "${commands[@]}"; do
        LOGIN=bob PASSWORD=bob-secret sftp_refused "$c" '/data/.*: Permission denied' "$command"
    done
    after=$(docker exec "$c" find "$data" -exec stat -c '%a %s %Y %N' {} +)
    [[ $after == "$before" ]] || fail "the files changed from:"$'\n'"$before"$'\n'"to:"$'\n'"$after"
    LOGIN=bob PASSWORD=bob-secret sftp_to "$c" <<EOF
ls data
get data/file $TMP/$c.down
EOF
    cmp "$TMP/$c.up" "$TMP/$c.down" || fail "bob's download differs"
    printf '%s\n' "${commands[@]}" | LOGIN=alice PASSWORD=alice-secret sftp_to "$c" ||
        fail "alice cannot do what bob was refused"

    sftp_user 0 "$c" set bob --read-write
    sftp_user 0 "$c" list
    listed bob home=alice
    LOGIN=bob PASSWORD=bob-secret sftp_to "$c" <<EOF
put $TMP/$c.up data/of-bob
EOF
    sftp_user 0 "$c" set bob --read-only
    LOGIN=bob PASSWORD=bob-secret sftp_refused "$c" '/data/.*: Permission denied' "rm data/of-bob"

    # Who is in neither group, or not yet known to be, can only read
    out=$(docker exec "$c" /usr/sbin/sshd -T -C user=nobody-here,host=x,addr=127.0.0.1)
    grep -qix 'forcecommand internal-sftp -R' <<<"$out" || fail "read-only is not the default"

    # An exec request, and a shell request
    for command in id ''; do
        out=$(echo id | LOGIN=bob PASSWORD=bob-secret ssh_to "$c" -T 127.0.0.1 ${command:+"$command"} 2>&1) || true
        echo "$out"
        [[ $out == *'This service allows sftp connections only.'* ]] || fail "not refused: '$command'"
    done
}

case_user_set() {
    local c=$RUN_ID-user_set key=$TMP/user_set.key before file owner out call
    make_key "$key" bob
    # Not the default name, which the command must not assume
    LOGIN=primary
    server user_set
    add_user "$c" bob
    sftp_user 0 "$c" add-key bob <"$key.pub"
    hold_session "$c" bob open
    docker exec "$c" touch /home/bob/data/stays

    sftp_user 0 "$c" set bob --home other --read-only
    # Still in the old home, and still allowed to write there
    probe_session "$c" bob open
    sftp_user 0 "$c" list
    listed bob home=other access=read-only keys=1
    owner=$(owner_of "$c" /home/other)
    [[ $owner == 0:0 ]] || fail "the new home belongs to $owner"
    owner=$(owner_of "$c" /home/other/data)
    [[ $owner == 1000:1000 ]] || fail "data in the new home belongs to $owner"
    docker exec "$c" test -e /home/bob/data/stays -a ! -e /home/other/data/stays || fail "set moved files"
    docker exec "$c" touch /home/other/data/in-other
    # The password and the key are still there
    out=$(echo 'ls data' | LOGIN=bob PASSWORD=bob-secret sftp_to "$c")
    [[ $out == *in-other* ]] || fail "the next login is not in the new home: $out"
    key_logs_in "$c" bob "$key"
    LOGIN=bob PASSWORD=bob-secret sftp_refused "$c" '/data/.*: Permission denied' "mkdir data/refused"

    # Options in any order
    sftp_user 0 "$c" set bob --read-write --home bob
    sftp_user 0 "$c" list
    listed bob keys=1
    echo 'mkdir data/allowed' | LOGIN=bob PASSWORD=bob-secret sftp_to "$c"
    docker exec "$c" test -d /home/bob/data/allowed || fail "the next login is not in the old home"

    sftp_user 0 "$c" set bob --no-password
    denied "$c" bob bob-secret
    key_logs_in "$c" bob "$key"
    sftp_user 0 "$c" list
    listed bob password=no keys=1
    probe_session "$c" bob open

    sftp_user 1 "$c" set primary --no-password
    [[ $ERRORS == *CARPENTER_SFTP_PASSWORD* ]] || fail "the error does not name the variable"
    # Not with other options either
    sftp_user 1 "$c" set primary --read-only --no-password
    sftp_user 0 "$c" list
    listed primary
    logs_in "$c" primary "$PASSWORD"
    # Everything else is allowed for that user
    sftp_user 0 "$c" set primary --read-only
    sftp_user 0 "$c" list
    listed primary access=read-only
    sftp_user 0 "$c" set primary --read-write

    sftp_user 0 "$c" list
    before=$OUTPUT
    file=$(docker exec "$c" cat /etc/sftpserver/users)
    # One change: a refused option takes the others with it
    sftp_user 1 "$c" set bob --read-only --home a/b
    [[ $ERRORS == *'invalid home name'* ]] || fail "not refused for the home name"
    sftp_user 1 "$c" set nobody-here --read-only
    for call in 'set' 'set bob' 'set bob --frobnicate' 'set bob other' 'set bob --uid 2000' \
        'set bob --home' 'set bob --home one --home two' 'set bob --read-only --read-only' \
        'set bob --read-only --read-write' 'set bob --no-password --no-password' \
        'set --read-only bob' 'add eve --read-write' 'add eve --home' 'add eve --uid' \
        'add eve --uid 2000 --uid 2001' 'add eve --read-only --read-only' \
        'add eve --no-password --no-password'; do
        # shellcheck disable=SC2086 # the words are the arguments
        sftp_user 2 "$c" $call <<<eve-secret
    done
    sftp_user 0 "$c" list
    [[ $OUTPUT == "$before" ]] || fail "list changed from:"$'\n'"$before"
    expect_users "$c" "$file"

    # A new home belongs to the user's own ID
    add_user "$c" dan --uid 2000
    sftp_user 0 "$c" set dan --home dans
    owner=$(owner_of "$c" /home/dans/data)
    [[ $owner == 2000:1000 ]] || fail "data in the home of dan belongs to $owner"

    # What the variables' user got at runtime stays over a restart
    sftp_user 0 "$c" set primary --home prim --read-only
    sftp_user 0 "$c" add-key primary <"$key.pub"
    docker restart "$c" >/dev/null
    session_ended open
    wait_ready "$c"
    sftp_user 0 "$c" list
    listed primary home=prim access=read-only keys=1
    logs_in "$c" primary "$PASSWORD"
    key_logs_in "$c" primary "$key"
}

# One volume in two homes, read-only in the second: the start gives what is
# root's in it to alice, and bob must not keep the server from starting. What
# belongs to somebody else stays theirs, but a file of root in their folder does
# not. A new volume belongs to root, and a user who is added at runtime gets it
# without a restart.
case_shared_folder() {
    local c=$RUN_ID-shared_folder volume=$RUN_ID-shared_folder users=$RUN_ID-shared_folder-users
    local owner command logs name before now
    # shellcheck disable=SC2016 # the container's shell expands these
    local list='cd "$1" && stat -c "%u:%g %a %s %Y %n" foreign foreign-dir'
    docker volume create --label "$LABEL" "$volume" >/dev/null
    before=$(docker run --rm --name "$c-prepare" --label "$LABEL" -v "$volume:/v" --entrypoint sh "$IMAGE" \
        -euc 'cd /v
        echo old >file
        echo old >foreign
        mkdir foreign-dir
        echo old >foreign-dir/of-root
        chmod 600 file foreign foreign-dir/of-root
        chown 555:555 foreign foreign-dir
        '"$list" sh /v)
    # bob first, so that the start meets the read-only mount before alice
    users_volume "$users" <<EOF
user bob
  password $SHA256
user alice
  password $SHA256
EOF
    run_bare shared_folder "${HARDENED[@]}" -v "$users:/etc/sftpserver" \
        -v "$volume:/home/alice/shared" -v "$volume:/home/bob/shared:ro"
    wait_ready "$c"
    for name in file foreign-dir/of-root; do
        owner=$(owner_of "$c" "/home/alice/shared/$name")
        [[ $owner == 1000:1000 ]] || fail "$name of root belongs to $owner, not 1000:1000"
    done
    now=$(docker exec "$c" sh -c "$list" sh /home/alice/shared)
    [[ $now == "$before" ]] || fail "what is not root's changed from:"$'\n'"$before"$'\n'"to:"$'\n'"$now"
    logs=$(docker logs "$c" 2>&1)
    grep -qx 'Some files in /home/bob could not be given to 1000:1000' <<<"$logs" ||
        fail "the log does not name the home of bob"

    echo new >"$TMP/$c.new"
    PASSWORD=zoe-secret
    LOGIN=alice sftp_to "$c" <<EOF
put $TMP/$c.new shared/file
put $TMP/$c.new shared/of-alice
EOF
    LOGIN=bob sftp_to "$c" <<EOF
get shared/file $TMP/$c.down
put $TMP/$c.new data/of-bob
EOF
    cmp "$TMP/$c.new" "$TMP/$c.down" || fail "bob does not read what alice wrote"
    # A read-only file system, which SFTP has no status of its own for
    for command in "put $TMP/askpass shared/file" "put $TMP/askpass shared/of-bob" "rm shared/of-alice"; do
        LOGIN=bob sftp_refused "$c" '/shared/.*: Failure' "$command"
    done
    docker exec "$c" cat /home/alice/shared/file | cmp - "$TMP/$c.new" || fail "bob changed the file"
    docker exec "$c" test ! -e /home/alice/shared/of-bob || fail "bob made a file"
    LOGIN=alice sftp_to "$c" <<EOF
put $TMP/askpass shared/file
put $TMP/askpass shared/of-bob
rm shared/of-alice
EOF

    for name in new new-ro; do
        docker volume create --label "$LABEL" "$volume-$name" >/dev/null
    done
    server shared_folder-added "${HARDENED[@]}" -v "$volume-new:/home/alice/shared" \
        -v "$volume-new:/home/bob/shared" -v "$volume-new-ro:/home/carol/shared:ro"
    c=$c-added
    PASSWORD=alice-secret
    add_user "$c" alice
    echo "put $TMP/askpass shared/first" | LOGIN=alice sftp_to "$c" || fail "alice cannot write to the new volume"
    # It is in use now, and another user must not take it over
    add_user "$c" bob --uid 2000
    owner=$(owner_of "$c" /home/bob/shared)
    [[ $owner == 1000:1000 ]] || fail "the shared folder belongs to $owner after adding bob"
    echo "put $TMP/askpass shared/second" | LOGIN=alice sftp_to "$c" || fail "alice cannot write any more"
    # What cannot be given away does not make add fail
    add_user "$c" carol
}

# --- ending sessions --------------------------------------------------------

# b.b and bxb share the UID, and "b.b" as a regex matches both
case_sessions_end() {
    local c=$RUN_ID-sessions_end
    server sessions_end "${HARDENED[@]}"
    add_user "$c" b.b
    add_user "$c" bxb
    hold_session "$c" bxb other
    hold_session "$c" b.b first
    hold_session "$c" b.b second

    sftp_user 0 "$c" disable b.b
    no_session "$c" b.b disable
    session_ended first
    session_ended second
    probe_session "$c" bxb other
    denied "$c" b.b b.b-secret

    sftp_user 0 "$c" enable b.b
    hold_session "$c" b.b third
    sftp_user 0 "$c" remove b.b
    no_session "$c" b.b remove
    session_ended third
    probe_session "$c" bxb other
    sftp_user 0 "$c" list
    ! grep -q '^b\.b ' <<<"$OUTPUT" || fail "b.b is still listed"
}

# A process of the session runs as the user, so the login is complete
idle_session() {
    local processes
    processes=$(docker exec "$1" ps -o user,args)
    processes=$(grep -v '^root ' <<<"$processes")
    grep -q " sshd-session: $2\$" <<<"$processes"
}

case_sessions_idle() {
    local c=$RUN_ID-sessions_idle pid rc=0
    server sessions_idle "${HARDENED[@]}"
    add_user "$c" bob
    LOGIN=bob PASSWORD=bob-secret CLIENT_TIMEOUT=300 \
        ssh_to "$c" -v -E "$TMP/$c.ssh" -N 127.0.0.1 &
    pid=$!
    wait_for "session of bob" idle_session "$c" bob
    wait_for "login in the log of the client" grep -q 'Authenticated to' "$TMP/$c.ssh"
    ! gone "$pid" || fail "the client has ended by itself"
    sftp_user 0 "$c" disable bob
    no_session "$c" bob disable
    wait_for "end of the client" gone "$pid"
    wait "$pid" || rc=$?
    ((rc != 124)) || fail "the client ran into its timeout"
    logs_in "$c" carpenter "$PASSWORD"
}

case_sessions_pending() {
    local c=$RUN_ID-sessions_pending askpass pid rc=0
    askpass=$TMP/$c.askpass
    blocking_askpass "$askpass"
    # Else a failing case would leave the client behind
    trap ': >"$TMP/$RUN_ID-sessions_pending.askpass.answer"' EXIT
    server sessions_pending "${HARDENED[@]}"
    add_user "$c" bob
    echo 'mkdir data/pending' |
        LOGIN=bob PASSWORD=bob-secret ASKPASS=$askpass CLIENT_TIMEOUT=120 sftp_to "$c" >"$TMP/$c.sftp" 2>&1 &
    pid=$!
    wait_for "password prompt" test -e "$askpass.asked"
    wait_for "login of bob on the server" has_session "$c" bob
    sftp_user 0 "$c" disable bob
    no_session "$c" bob disable
    : >"$askpass.answer"
    wait_for "end of the client" gone "$pid"
    wait "$pid" || rc=$?
    cat "$TMP/$c.sftp"
    ((rc != 0)) || fail "the pending login got in"
    ((rc != 124)) || fail "the client ran into its timeout"
    docker exec "$c" test ! -e /home/bob/data/pending || fail "the pending login ran a command"
    logs_in "$c" carpenter "$PASSWORD"
}

# With the capabilities of a plain "docker run". The name of bob2 starts with the
# name of bob.
case_sessions_root() {
    local c=$RUN_ID-sessions_root
    server sessions_root
    add_user "$c" bob
    add_user "$c" bob2
    hold_session "$c" bob2 other
    hold_session "$c" bob first
    sftp_user 0 "$c" disable bob
    no_session "$c" bob disable
    session_ended first
    probe_session "$c" bob2 other

    # Disabled by hand, or by a call that could not end the session
    sftp_user 0 "$c" enable bob
    hold_session "$c" bob second
    docker exec "$c" sed -i '/^user bob$/a disabled' /etc/sftpserver/users
    sftp_user 0 "$c" disable bob
    no_session "$c" bob disable
    session_ended second
    probe_session "$c" bob2 other
}

# A process that has the title of a session and ignores the signal. BusyBox looks
# at the end of the title for the command to run.
case_sessions_stuck() {
    local c=$RUN_ID-sessions_stuck rc=0
    server sessions_stuck
    add_user "$c" bob
    docker exec -d "$c" sh -c 'trap "" TERM; exec -a "sshd-session: bob @/sleep" /bin/sleep 600'
    wait_for "process of bob" has_session "$c" bob
    docker exec "$c" sh -c 'sftp-user disable bob & sleep 1; kill -TERM $!; wait $!' || rc=$?
    ((rc == 3)) || fail "disable exited with $rc after a signal, not 3"
    sftp_user 3 "$c" remove bob
    [[ $ERRORS == *'bob is disabled'* ]] || fail "the error does not say that bob is disabled"
    sftp_user 0 "$c" list
    listed bob status=disabled
    denied "$c" bob bob-secret
    docker exec "$c" pkill -KILL -f '^sshd-session: bob '
    sftp_user 0 "$c" remove bob
}

# --- load -------------------------------------------------------------------

case_parallel_logins() {
    local i failed=0 pids=()
    server parallel_logins
    for i in {1..60}; do
        echo ls | sftp_to "$RUN_ID-parallel_logins" >"$TMP/parallel.$i" 2>&1 &
        pids+=($!)
    done
    for i in {1..60}; do
        wait "${pids[i - 1]}" || {
            failed=$((failed + 1))
            cp "$TMP/parallel.$i" "$TMP/parallel.failed"
        }
    done
    ((failed == 0)) || {
        cat "$TMP/parallel.failed"
        fail "$failed of 60 logins failed"
    }
}

# --- startup ----------------------------------------------------------------

case_defaults_only() {
    local c=$RUN_ID-defaults_only owner
    CARPENTER_SFTP_PASSWORD=$PASSWORD run_bare defaults_only -e CARPENTER_SFTP_PASSWORD
    wait_ready "$c"
    roundtrip "$c"
    owner=$(owner_of "$c" /home/carpenter/data/file)
    [[ $owner == 1000:1000 ]] || fail "the upload belongs to $owner, not 1000:1000"
}

# refused NAME PATTERN [STATUS]: the server exits with an error, STATUS if given,
# whose log matches PATTERN, without starting sshd. Returns 1, so that a case can
# try them all.
refused() {
    local c=$RUN_ID-$1 state code logs
    state=$(wait_state "$c") || return 1
    logs=$(docker logs "$c" 2>&1)
    code=$(docker inspect -f '{{.State.ExitCode}}' "$c")
    if [[ $state == listening ]]; then
        echo "$1: sshd started"
    elif ((code == 0)); then
        echo "$1: exit status 0"
    elif [[ -n ${3-} ]] && ((code != $3)); then
        echo "$1: exit status $code, not $3:"$'\n'"$logs"
    elif ! grep -Eq "$2" <<<"$logs"; then
        echo "$1: the log does not match $2:"$'\n'"$logs"
    else
        return 0
    fi
    return 1
}

case_password_required() {
    local bad=0
    docker run -d --name "$RUN_ID-unset" --label "$LABEL" "$IMAGE" >/dev/null
    PASSWORD='' run_server empty
    refused unset CARPENTER_SFTP_PASSWORD || bad=1
    refused empty CARPENTER_SFTP_PASSWORD || bad=1
    ((bad == 0)) || fail "see above"
}

case_refused_users() {
    local spec user uid bad=0
    # guest:405 is an image user with exactly that UID
    for spec in root:1000 root:0 carpenter:0 sshd:1000 guest:405; do
        user=${spec%:*} uid=${spec#*:}
        run_server "$user-$uid" -e CARPENTER_SFTP_USER="$user" -e CARPENTER_SFTP_UID="$uid"
        refused "$user-$uid" 'CARPENTER_SFTP_(USER|UID)' || bad=1
    done
    ((bad == 0)) || fail "see above"
}

case_uid_in_use() {
    run_server uid_in_use -e CARPENTER_SFTP_UID=22
    refused uid_in_use . || fail "see above"
}

# --- modes ------------------------------------------------------------------

# Tests log in wrongly on purpose, which must not lock them out. At the same
# time, so that a limit could not run out between them.
case_test_mode_no_limit() {
    local c=$RUN_ID-test_mode_no_limit
    server test_mode_no_limit
    start_logged "$c" "$TEST_MODE" "Starting sshd for: $LOGIN"
    wrong_logins "$c" 20
    ((WRONG == 20)) || fail "only $WRONG of 20 wrong logins got to the password"
    logs_in "$c" "$LOGIN" "$PASSWORD"

    server test_mode_no_limit-named -e CARPENTER_SFTP_MODE=test
    start_logged "$c-named" "$TEST_MODE" "Starting sshd for: $LOGIN"
}

# A client offers all its keys before the password, and they use up the tries
case_test_mode_many_keys() {
    local c=$RUN_ID-test_mode_many_keys key=$TMP/test_mode_many_keys.key i out offered rc=0
    # The first value of an option wins
    local SSH_OPTS=(-v -o "PreferredAuthentications=publickey,password" "${KEY_OPTS[@]}")
    for ((i = 1; i <= 20; i++)); do
        make_key "$key$i" "$i"
        SSH_OPTS+=(-i "$key$i")
    done
    server test_mode_many_keys
    out=$(sftp_ls "$c" 2>&1) || rc=$?
    echo "$out"
    ((rc == 0)) || fail "$LOGIN cannot log in with the password after 20 keys"
    offered=$(grep -c 'Offering public key' <<<"$out") || true
    ((offered == 20)) || fail "the client offered $offered keys, not 20"
}

# Production mode changes seven settings and nothing else, also for the users
# whom the Match block is about
case_mode_config() {
    local c=$RUN_ID-mode_config user options config own in_test in_production differ line want
    server mode_config
    add_user "$c" alice
    add_user "$c" bob --read-only
    # OpenSSH's own values, as an empty configuration gives them
    config=$(docker exec "$c" /usr/sbin/sshd -T -f /dev/null -h /etc/ssh/keys/ssh_host_ed25519_key)
    own=$(grep -i '^persourcepenalties ' <<<"$config" | tr '[:upper:]' '[:lower:]')
    [[ $own == *authfail:* ]] || fail "OpenSSH's own penalties are '$own'"
    for user in '' alice bob; do
        options=()
        [[ -z $user ]] || options=(-C "user=$user,host=localhost,addr=127.0.0.1")
        config=$(docker exec "$c" /usr/sbin/sshd -T -f /etc/ssh/sshd_config "${options[@]}")
        in_test=$(tr '[:upper:]' '[:lower:]' <<<"$config" | sort)
        config=$(docker exec "$c" /usr/sbin/sshd -T -f /etc/ssh/sshd_config.production "${options[@]}")
        in_production=$(tr '[:upper:]' '[:lower:]' <<<"$config" | sort)
        differ=$(diff <(echo "$in_test") <(echo "$in_production")) || true
        differ=$(sed -n 's/^[<>] \([^ ]*\).*/\1/p' <<<"$differ" | sort -u | paste -sd ' ')
        want='clientaliveinterval logingracetime maxauthtries maxstartups persourcemaxstartups persourcenetblocksize persourcepenalties'
        [[ $differ == "$want" ]] ||
            fail "${user:-no user}: the settings that differ are '$differ', not '$want'"
        for line in "$own" 'persourcemaxstartups 20' 'persourcenetblocksize 32:64' 'maxstartups 100:30:100' \
            'maxauthtries 6' 'logingracetime 30' 'clientaliveinterval 60'; do
            grep -qxF "$line" <<<"$in_production" ||
                fail "${user:-no user}: production mode has not '$line', but:"$'\n'"$(
                    grep "^${line%% *} " <<<"$in_production"
                )"
        done
        # Else -C did not reach the Match block
        case $user in
        alice) line='forcecommand internal-sftp' ;;
        bob) line='forcecommand internal-sftp -r' ;;
        *) continue ;;
        esac
        grep -qxF "$line" <<<"$in_production" || fail "$user has not '$line'"
    done
}

# no_users_file CONTAINER
no_users_file() {
    docker exec "$1" test ! -e /etc/sftpserver/users || fail "there is a users file before the first add"
}

# Empty variables count as unset, and the IDs and the time zone stay allowed
case_production_login() {
    local c=$RUN_ID-production_login key=$TMP/production_login.key fingerprint logs owner
    make_key "$key" eve
    production production_login -e CARPENTER_SFTP_PASSWORD= -e CARPENTER_SFTP_USER= \
        -e CARPENTER_SFTP_UID=4242 -e CARPENTER_SFTP_GID=4343 -e TZ=Europe/Berlin
    start_logged "$c" "$PRODUCTION_MODE" "$NO_USERS"
    no_users_file "$c"
    # There is nothing to apply, which is no error
    sftp_user 0 "$c" apply
    no_file_said
    sftp_user 0 "$c" list
    [[ $OUTPUT =~ $HEADER$ ]] || fail "expected no SFTP users:"$'\n'"$OUTPUT"
    no_users_file "$c"

    add_user "$c" bob
    sftp_user 0 "$c" add eve --no-password
    sftp_user 0 "$c" add-key eve <"$key.pub"
    logs_in "$c" bob bob-secret
    key_logs_in "$c" eve "$key"
    owner=$(owner_of "$c" /home/bob/data)
    [[ $owner == 4242:4343 ]] || fail "data of bob belongs to $owner, not 4242:4343"
    fingerprint=$(key_fingerprint "$key")
    logs=$(docker logs "$c" 2>&1)
    grep -Eq "^Accepted publickey for eve .* ${fingerprint//+/[+]}" <<<"$logs" ||
        fail "the log does not name the key $fingerprint of eve:"$'\n'"$logs"

    docker restart "$c" >/dev/null
    wait_ready "$c"
    start_logged "$c" "$PRODUCTION_MODE" 'Starting sshd for: bob eve'
    logs_in "$c" bob bob-secret
    key_logs_in "$c" eve "$key"
}

# production_refusal NAME PATTERN [PATH...]: the server refuses to start with
# status 1 and a line that matches PATTERN. It does not log SECRET, and nothing
# is in its volumes but the PATHs, which the case or Docker put there. Returns 1
# like refused.
production_refusal() {
    local c=$RUN_ID-$1 logs written
    refused "$1" "^$2\$" 1 || return 1
    logs=$(docker logs "$c" 2>&1)
    [[ $logs != *"$SECRET"* ]] || {
        echo "$1: the log holds the password:"$'\n'"$logs"
        return 1
    }
    # shellcheck disable=SC2016 # the container's shell expands these
    written=$(docker run --rm --name "$c-look" --label "$LABEL" --volumes-from "$c" --entrypoint sh "$IMAGE" \
        -c 'for dir in /etc/sftpserver /home /etc/ssh/keys; do [ ! -d "$dir" ] || find "$dir" -mindepth 1; done | sort') || {
            echo "$1: cannot look into the volumes"
            return 1
        }
    [[ $written == "$(printf '%s\n' "${@:3}")" ]] || {
        echo "$1: written before the refusal:"$'\n'"$written"
        return 1
    }
}

case_production_refused() {
    local SECRET=refused-$RANDOM$RANDOM bad=0 name path logs
    local mode='CARPENTER_SFTP_MODE must be test or production, not'
    local way='is refused in production mode. Add users with: docker exec -it CONTAINER sftp-user add NAME'
    local volumes='Production mode needs volumes, or this is lost with the container:'
    local nested='Production mode refuses volumes below data or a shared folder, where users can redirect them with a link. Mount them next to data. Found below:'
    local no_file='sftp-user: /etc/sftpserver/users is not a file' link=$RUN_ID-production_refused-link
    local all=("${VOLUMES[@]}")

    # With a password, so that a mode that counts as test would start
    export CARPENTER_SFTP_PASSWORD=$SECRET
    run_production production_refused-prod -e CARPENTER_SFTP_MODE=prod -e CARPENTER_SFTP_PASSWORD
    run_production production_refused-empty -e CARPENTER_SFTP_MODE= -e CARPENTER_SFTP_PASSWORD
    run_production production_refused-password -e CARPENTER_SFTP_PASSWORD
    unset CARPENTER_SFTP_PASSWORD
    run_production production_refused-user -e CARPENTER_SFTP_USER=bob
    for path in "${all[@]}"; do
        mapfile -t VOLUMES < <(printf '%s\n' "${all[@]}" | grep -vx "$path")
        run_production "production_refused-no${path//\//-}"
    done
    # A volume below, beside or above the path is none for it, nor is a tmpfs
    # that can be written to
    VOLUMES=(/etc/sftpserver /home/carpenter/data /etc/ssh/keys)
    run_production production_refused-below
    VOLUMES=(/etc/sftpserver /home2 /etc/ssh/keys)
    run_production production_refused-beside
    VOLUMES=(/etc/sftpserver /home /etc/ssh)
    run_production production_refused-above
    VOLUMES=(/etc/sftpserver /etc/ssh/keys)
    run_production production_refused-tmpfs --tmpfs /home
    # Docker makes a folder of a file that is missing on the host. It counts as a
    # volume, so that the folder is all that is wrong.
    VOLUMES=(/home /etc/ssh/keys /etc/sftpserver/users)
    run_production production_refused-folder
    docker volume create --label "$LABEL" "$link" >/dev/null
    docker run --rm --name "$link-prepare" --label "$LABEL" -v "$link:/v" --entrypoint ln "$IMAGE" -s /nowhere /v/users
    VOLUMES=(/home /etc/ssh/keys)
    run_production production_refused-link -v "$link:/etc/sftpserver"
    # Next to data is fine, and deeper is not
    VOLUMES=("${all[@]}" /home/alice/data/new /home/alice/data/old /home/bob/shared /home/bob/shared/new)
    run_production production_refused-nested
    VOLUMES=()
    run_production production_refused-none

    production_refusal production_refused-prod "$mode 'prod'" || bad=1
    production_refusal production_refused-empty "$mode ''" || bad=1
    production_refusal production_refused-password "CARPENTER_SFTP_PASSWORD $way" || bad=1
    production_refusal production_refused-user "CARPENTER_SFTP_USER $way" || bad=1
    # The listing finds the folder that the volume of data is mounted in, too
    production_refusal production_refused-below "$volumes /home" /home/carpenter /home/carpenter/data || bad=1
    production_refusal production_refused-beside "$volumes /home" || bad=1
    production_refusal production_refused-above "$volumes /etc/ssh/keys" || bad=1
    production_refusal production_refused-tmpfs "$volumes /home" || bad=1
    production_refusal production_refused-folder "$no_file" /etc/sftpserver/users || bad=1
    production_refusal production_refused-link "$no_file" /etc/sftpserver/users || bad=1
    # Each folder once, in any order
    production_refusal production_refused-nested "$nested( (/home/alice/data|/home/bob/shared)){2}" \
        /home/alice /home/alice/data /home/alice/data/new /home/alice/data/old \
        /home/bob /home/bob/shared /home/bob/shared/new || bad=1
    for path in "${all[@]}"; do
        production_refusal "production_refused-no${path//\//-}" "$volumes $path" || bad=1
    done
    # One message for all of them, in any order
    name=production_refused-none
    if production_refusal "$name" "$volumes( (/home|/etc/sftpserver|/etc/ssh/keys)){3}"; then
        logs=$(docker logs "$RUN_ID-$name" 2>&1)
        for path in "${all[@]}"; do
            grep -Eq "^$volumes.* $path( |\$)" <<<"$logs" || {
                echo "$name: the message does not name $path:"$'\n'"$logs"
                bad=1
            }
        done
    else
        bad=1
    fi
    ((bad == 0)) || fail "see above"
}

# A users file that is mounted alone counts as the volume of its folder, and a
# tmpfs counts if it is read-only, as Kubernetes mounts its secrets
case_production_users_file() {
    local c=$RUN_ID-production_users_file users=$TMP/production_users_file.users
    local VOLUMES=(/home /etc/ssh/keys)
    printf 'user zoe\n  password %s\n' "$SHA256" >"$users"
    production production_users_file -v "$users:/etc/sftpserver/users:ro"
    start_logged "$c" "$PRODUCTION_MODE" 'Starting sshd for: zoe'
    logs_in "$c" zoe zoe-secret

    # A volume in memory keeps its files only while it is mounted, so another
    # container fills it and holds it
    docker volume create --label "$LABEL" --opt type=tmpfs --opt device=tmpfs "$c" >/dev/null
    docker run -d --name "$c-holder" --label "$LABEL" -v "$c:/v" --entrypoint sleep "$IMAGE" 600 >/dev/null
    docker exec -i "$c-holder" sh -c 'cat >/v/users' <"$users"
    production production_users_file-tmpfs -v "$c:/etc/sftpserver:ro"
    logs_in "$c-tmpfs" zoe zoe-secret
}

# The penalty lines of sshd for a connection that it drops
penalty_drops() {
    local logs
    logs=$(docker logs "$1" 2>&1)
    grep -c '^drop connection .* penalty: failed authentication' <<<"$logs" || true
}

# more_penalty_drops CONTAINER COUNT
more_penalty_drops() {
    local drops
    drops=$(penalty_drops "$1")
    ((drops > $2))
}

# Wrong logins until the right password is refused too, in rounds: how much of a
# penalty runs out between two logins depends on the machine
case_production_penalty() {
    local c=$RUN_ID-production_penalty askpass=$TMP/production_penalty.askpass
    local out rc before rounds=0 reached=0 deadline
    production production_penalty
    add_user "$c" bob
    local LOGIN=bob
    logs_in "$c" bob bob-secret
    # Answers at once, and tells whether sshd asked for the password
    blocking_askpass "$askpass"
    : >"$askpass.answer"

    deadline=$((SECONDS + 60))
    while true; do
        wrong_logins "$c" 6
        reached=$((reached + WRONG))
        rounds=$((rounds + 1))
        before=$(penalty_drops "$c")
        rm -f "$askpass.asked"
        rc=0
        out=$(PASSWORD=bob-secret ASKPASS=$askpass sftp_ls "$c" 2>&1) || rc=$?
        echo "$out"
        [[ -e $askpass.asked ]] || break
        ((SECONDS < deadline)) || fail "after $rounds rounds of 6 wrong logins in 60 s, sshd still asks" \
            "for the right password, whose login ended with status $rc"
    done
    ((reached > 0)) || fail "no wrong login got to the password"
    ((rc != 0)) || fail "the login got in without the password"
    closed_unasked "$out" || fail "the connection was not closed by sshd"
    wait_for "penalty line for the login with the right password" more_penalty_drops "$c" "$before"

    PASSWORD=bob-secret wait_for "login after the penalty" sftp_ls "$c"
}

# --- lifecycle --------------------------------------------------------------

# Uploads a file and a 0700 folder with a file, and later compares them
upload_tree() {
    head -c 100000 /dev/urandom >"$TMP/$1.up"
    sftp_to "$1" <<EOF
put $TMP/$1.up data/file
mkdir data/private
put $TMP/$1.up data/private/file
chmod 700 data/private
EOF
}

# Runs after a restart. Docker Desktop cuts live connections while it sets up the
# port again: both ends log that the other one closed. So a lost connection is
# tried again, with a note that also shows for a passing run.
check_tree() {
    local try=1
    until sftp_to "$1" <<EOF
get data/file $TMP/$1.file
get data/private/file $TMP/$1.private
EOF
    do
        ((try < 5)) || fail "$try downloads failed"
        echo "note: download $try after the restart of ${1#"$RUN_ID"-} failed, trying again" >&3
        try=$((try + 1))
        sleep 1
    done
    cmp "$TMP/$1.up" "$TMP/$1.file" || fail "data/file changed"
    cmp "$TMP/$1.up" "$TMP/$1.private" || fail "data/private/file changed"
}

case_restart() {
    local c=$RUN_ID-restart
    server restart
    upload_tree "$c"
    docker restart "$c" >/dev/null
    wait_ready "$c"
    check_tree "$c"
}

# The fingerprints of the keys the server presents
fingerprints() {
    local port keys
    port=$(port_of "$1")
    keys=$(timeout --foreground 30 ssh-keyscan -T 10 -p "$port" 127.0.0.1)
    ssh-keygen -lf - <<<"$keys" | awk '{ print $NF, $2 }' | sort
}

case_host_keys() {
    local volume=$RUN_ID-host_keys name first second shared
    docker volume create --label "$LABEL" "$volume" >/dev/null
    for name in kept1 kept2; do
        server "$name" -v "$volume:/etc/ssh/keys"
    done
    first=$(fingerprints "$RUN_ID-kept1")
    second=$(fingerprints "$RUN_ID-kept2")
    echo "$first"
    [[ -n $first && $first == "$second" ]] || fail "the volume did not keep the keys: $second"
    server new1
    server new2
    first=$(fingerprints "$RUN_ID-new1")
    second=$(fingerprints "$RUN_ID-new2")
    [[ -n $first && -n $second ]] || fail "no host keys"
    shared=$(comm -12 <(echo "$first") <(echo "$second"))
    [[ -z $shared ]] || fail "two containers share a key: $shared"
}

case_healthy_fast() {
    local c=$RUN_ID-healthy_fast started log code end="" ms
    run_server healthy_fast
    wait_healthy "$c"
    started=$(docker inspect -f '{{.State.StartedAt}}' "$c")
    log=$(docker inspect -f '{{range .State.Health.Log}}{{.ExitCode}} {{.End.Format "2006-01-02T15:04:05.999999999Z07:00"}}{{println}}{{end}}' "$c")
    while read -r code end; do
        [[ $code != 0 ]] || break
    done <<<"$log"
    [[ $code == 0 ]] || fail "no successful health check in: $log"
    ms=$((($(date -d "$end" +%s%N) - $(date -d "$started" +%s%N)) / 1000000))
    echo "healthy after $ms ms"
    # fd 3 is the runner's stdout: the value is wanted for passing runs too
    echo "healthy after $ms ms" >&3
    ((ms <= 5000)) || fail "not healthy within 5000 ms"
}

case_quiet_log() {
    local c=$RUN_ID-quiet_log logs lines
    run_server quiet_log
    wait_healthy "$c"
    sleep 2
    logs=$(docker logs "$c" 2>&1)
    # Nothing has connected, so a loopback line comes from the health check
    lines=$(grep -F 127.0.0.1 <<<"$logs") || true
    [[ -z $lines ]] || fail "the health check is logged:"$'\n'"$lines"
}

case_log_no_config() {
    local logs
    server log_no_config
    logs=$(docker logs "$RUN_ID-log_no_config" 2>&1)
    [[ $logs != *ChrootDirectory* ]] || fail "the log holds the sshd configuration"
}

case_log_no_password() {
    local c=$RUN_ID-log_no_password logs
    PASSWORD=logged-nowhere-$RANDOM$RANDOM
    server log_no_password
    echo ls | sftp_to "$c"
    logs=$(docker logs "$c" 2>&1)
    [[ $logs != *"$PASSWORD"* ]] || fail "the log holds the password"
}

# --- compose ----------------------------------------------------------------

# compose_project NAME [FILE...]: a project of its own for these files, which are
# compose.yml if none is named, and "compose" serves them
compose_project() {
    PROJECT=$RUN_ID-$1
    DIR=$TMP/$PROJECT
    mkdir "$DIR"
    # Only the port differs: 2222 may be taken
    local port files=("${@:2}")
    ((${#files[@]})) || files=(compose.yml)
    port=$(free_port)
    # The production file names a released tag, which is not what is tested
    cat >"$DIR/override.yml" <<EOF
services:
  sftpserver:
    image: $IMAGE
    ports: !override
      - 127.0.0.1:$port:22
EOF
    # The caller's environment would win over .env
    unset VERSION TZ "${!CARPENTER_@}" "${!COMPOSE_@}"
    # Recorded before anything exists, so that cleanup finds it
    echo "$PROJECT" >>"$TMP/projects"
    compose_files "${files[@]}"
    # The example's password
    PASSWORD=changeit
}

# compose_files FILE...: what compose serves from now on, each either a file that
# the case wrote into DIR or a shipped one of deploy/
compose_files() {
    local file
    COMPOSE_ARGS=()
    for file in "$@"; do
        [[ -e $DIR/$file ]] || cp "$ROOT/deploy/$file" "$DIR/$file"
        # Only compose.yml needs settings, and the others must do without
        [[ $file != compose.yml ]] || cp "$ROOT/deploy/.env.example" "$DIR/.env"
        COMPOSE_ARGS+=(-f "$DIR/$file")
    done
}

compose() {
    docker compose -p "$PROJECT" --project-directory "$DIR" \
        "${COMPOSE_ARGS[@]}" -f "$DIR/override.yml" "$@"
}

# compose_up [OPTION...]: starts the project, waits for it, and sets CONTAINER to
# its container, which must be another one than before
compose_up() {
    local old=${CONTAINER-}
    compose up -d --wait --wait-timeout 60 --pull never "$@"
    CONTAINER=$(compose ps -q sftpserver)
    [[ $CONTAINER != "$old" ]] || fail "the container was not recreated"
    wait_ready "$CONTAINER"
}

case_compose_data() {
    local c
    compose_project compose_data
    compose_up
    c=$CONTAINER
    upload_tree "$c"
    compose restart sftpserver
    wait_ready "$c"
    check_tree "$c"
}

# hardened CONTAINER: the restrictions that both Compose files give. Returns 1.
hardened() {
    local drop add options want bad=0
    drop=$(docker inspect -f '{{join .HostConfig.CapDrop " "}}' "$1")
    add=$(docker inspect -f '{{range .HostConfig.CapAdd}}{{println .}}{{end}}' "$1")
    add=$(sed 's/^CAP_//; /^$/d' <<<"$add" | sort | paste -sd ' ')
    options=$(docker inspect -f '{{join .HostConfig.SecurityOpt " "}}' "$1")
    want=${CAPABILITIES[*]}
    [[ ${drop#CAP_} == ALL ]] || { echo "CapDrop is '$drop', not ALL" && bad=1; }
    [[ $add == "$want" ]] || { echo "CapAdd is '$add', not '$want'" && bad=1; }
    [[ $options =~ (^| )no-new-privileges(:true)?($| ) ]] ||
        { echo "SecurityOpt is '$options', without no-new-privileges" && bad=1; }
    ((bad == 0))
}

case_compose_hardening() {
    local c
    compose_project compose_hardening
    compose create --pull never
    c=$(compose ps -aq sftpserver)
    hardened "$c" || fail "see above"
}

case_compose_users() {
    local c old before
    compose_project compose_users
    compose_up
    c=$CONTAINER
    add_user "$c" bob
    add_user "$c" eve
    sftp_user 0 "$c" disable eve
    denied "$c" eve eve-secret
    LOGIN=bob PASSWORD=bob-secret upload_tree "$c"
    echo "put $TMP/$c.up data/file" | sftp_to "$c"
    sftp_user 0 "$c" list
    before=$OUTPUT

    # With a users file the password is no longer needed
    sed -i '/^CARPENTER_SFTP_PASSWORD=/d' "$DIR/.env"
    compose_up --force-recreate
    old=$c
    c=$CONTAINER
    # check_tree looks for the upload under the container's name
    cp "$TMP/$old.up" "$TMP/$c.up"
    LOGIN=bob PASSWORD=bob-secret check_tree "$c"
    docker exec "$c" cat /home/carpenter/data/file | cmp - "$TMP/$c.up" ||
        fail "the first user's file changed"
    sftp_user 0 "$c" list
    [[ $OUTPUT == "$before" ]] || fail "list changed from:"$'\n'"$before"
    denied "$c" eve eve-secret
    logs_in "$c" carpenter "$PASSWORD"
}

case_compose_production() {
    local c old keys list now
    compose_project compose_production compose.production.yml
    compose_up
    c=$CONTAINER
    add_user "$c" bob
    LOGIN=bob PASSWORD=bob-secret upload_tree "$c"
    # A new key would be added to known_hosts next to the old one, so the keys
    # have to be compared
    keys=$(fingerprints "$c")
    sftp_user 0 "$c" list
    list=$OUTPUT

    compose_up --force-recreate
    old=$c
    c=$CONTAINER
    sftp_user 0 "$c" list
    [[ $OUTPUT == "$list" ]] || fail "list changed from:"$'\n'"$list"
    cp "$TMP/$old.up" "$TMP/$c.up"
    LOGIN=bob PASSWORD=bob-secret check_tree "$c"
    now=$(fingerprints "$c")
    [[ $now == "$keys" ]] || fail "the host keys changed from:"$'\n'"$keys"$'\n'"to:"$'\n'"$now"
}

case_compose_production_hardening() {
    local c readonly_root limit env passwords log bad=0
    compose_project compose_production_hardening compose.production.yml
    compose create --pull never
    c=$(compose ps -aq sftpserver)
    hardened "$c" || bad=1
    readonly_root=$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$c")
    limit=$(docker inspect -f '{{.HostConfig.PidsLimit}}' "$c")
    env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c")
    passwords=$(grep -E '^[^=]*PASSWORD' <<<"$env" | cut -d = -f 1) || true
    log=$(docker inspect -f '{{.HostConfig.LogConfig.Type}}{{range $key, $value := .HostConfig.LogConfig.Config}} {{$key}}={{$value}}{{end}}' "$c")
    [[ $log == 'json-file max-file=5 max-size=10m' ]] || { echo "the log is not limited: '$log'" && bad=1; }
    [[ $readonly_root == true ]] || { echo "ReadonlyRootfs is '$readonly_root', not true" && bad=1; }
    [[ $limit == "$PROCESS_LIMIT" ]] || { echo "PidsLimit is '$limit', not $PROCESS_LIMIT" && bad=1; }
    grep -qx 'CARPENTER_SFTP_MODE=production' <<<"$env" ||
        { echo "CARPENTER_SFTP_MODE is not production" && bad=1; }
    [[ -z $passwords ]] || { echo "variables with a password: $passwords" && bad=1; }
    ((bad == 0)) || fail "see above"
}

# alice writes into the shared folder, and bob only reads there
case_compose_shared_folder() {
    local c round command new
    compose_project compose_shared_folder compose.production.yml compose.shared-folder.yml
    compose_up
    add_user "$CONTAINER" alice
    add_user "$CONTAINER" bob
    for round in first recreated; do
        [[ $round == first ]] || compose_up --force-recreate
        c=$CONTAINER new=$TMP/$PROJECT.$round
        echo "$round" >"$new"
        LOGIN=alice PASSWORD=alice-secret sftp_to "$c" <<EOF
put $new shared/file
EOF
        LOGIN=bob PASSWORD=bob-secret sftp_to "$c" <<EOF
get shared/file $new.down
put $new data/of-bob
EOF
        cmp "$new" "$new.down" || fail "bob does not read what alice wrote"
        for command in "put $TMP/askpass shared/file" "put $TMP/askpass shared/of-bob" "rm shared/file"; do
            LOGIN=bob PASSWORD=bob-secret sftp_refused "$c" '/shared/.*: Failure' "$command"
        done
        docker exec "$c" cat /home/alice/shared/file | cmp - "$new" || fail "bob changed the file"
    done
}

# From the test setup to the production file, as the README says: the production
# file is a project of its own, which takes over the data and the host keys
case_compose_upgrade() {
    local old old_project keys now
    compose_project compose_upgrade
    compose_up
    old=$CONTAINER old_project=$PROJECT
    upload_tree "$old"
    keys=$(fingerprints "$old")
    # Without -v, which would remove the volumes
    compose down

    compose_project compose_upgrade_new compose.production.yml
    cat >"$DIR/upgrade.yml" <<EOF
services:
  sftpserver:
    volumes:
      - sftp-data:/home/carpenter/data
volumes:
  sftp-data:
    name: ${old_project}_sftp-data
    external: true
  sftp-host-keys:
    name: ${old_project}_sftp-host-keys
    external: true
EOF
    compose_files compose.production.yml upgrade.yml
    compose_up
    start_logged "$CONTAINER" "$PRODUCTION_MODE" "$NO_USERS"
    # The users of the test setup do not come along
    add_user "$CONTAINER" "$LOGIN"
    denied "$CONTAINER" "$LOGIN" "$PASSWORD"
    cp "$TMP/$old.up" "$TMP/$CONTAINER.up"
    PASSWORD=$LOGIN-secret check_tree "$CONTAINER"
    now=$(fingerprints "$CONTAINER")
    [[ $now == "$keys" ]] || fail "the host keys changed from:"$'\n'"$keys"$'\n'"to:"$'\n'"$now"
}

# section KEY, the output of "compose config" on stdin: what is below the
# service's KEY
section() {
    awk -v key="    $1:" '$0 == key { on = 1; next } !/^      / { on = 0 } on'
}

# published CONFIG: address and port of every published port
published() {
    section ports <<<"$1" | awk '$1 == "host_ip:" { ip = $2 } $1 == "published:" { print ip ":" $2 }' | tr -d '"'
}

# What the shipped files say by themselves: without the override of the other
# cases, without -p, and with a .env next to them that says otherwise
case_compose_shipped() {
    local dir=$TMP/shipped config got want bad=0
    mkdir "$dir"
    cp "$ROOT"/deploy/compose*.yml "$dir/"
    printf '%s\n' VERSION=1 CARPENTER_SFTP_MODE=test CARPENTER_SFTP_PASSWORD=not-for-production >"$dir/.env"
    unset VERSION TZ "${!CARPENTER_@}" "${!COMPOSE_@}"
    config=$(docker compose --project-directory "$dir" -f "$dir/compose.production.yml" config)
    echo "$config"
    # check_shipped WHAT GOT WANT
    check_shipped() {
        [[ $2 == "$3" ]] || { echo "$1 is '$2', not '$3'" && bad=1; }
    }
    got=$(grep '^name:' <<<"$config")
    check_shipped "the project" "$got" 'name: sftpserver-production'
    got=$(grep '^    image:' <<<"$config")
    check_shipped "the image" "$got" '    image: ghcr.io/carpenter-softworks/sftpserver:2'
    got=$(section environment <<<"$config")
    check_shipped "the environment" "$got" '      CARPENTER_SFTP_MODE: production'
    got=$(published "$config")
    check_shipped "the port of production" "$got" 0.0.0.0:2222
    got=$(section volumes <<<"$config" | awk '$1 == "source:" { source = $2 } $1 == "target:" { print source ":" $2 }')
    want=$'sftp-users:/etc/sftpserver\nsftp-homes:/home\nsftp-host-keys:/etc/ssh/keys'
    check_shipped "the list of volumes" "$got" "$want"

    config=$(docker compose --project-directory "$dir" -f "$dir/compose.yml" config)
    got=$(grep '^    image:' <<<"$config")
    check_shipped "the image of compose.yml" "$got" '    image: ghcr.io/carpenter-softworks/sftpserver:1'
    got=$(published "$config")
    check_shipped "the port of compose.yml" "$got" 127.0.0.1:2222
    ((bad == 0)) || fail "see above"
}

# --- runner -----------------------------------------------------------------

# Removes what matches the filter; only filters naming this run are passed
sweep() {
    docker ps -aq --filter "$1" | xargs -r docker rm -f -v >/dev/null
    docker volume ls -q --filter "$1" | xargs -r docker volume rm >/dev/null
    docker network ls -q --filter "$1" | xargs -r docker network rm >/dev/null
}

cleanup() {
    local pid project running
    trap '' INT TERM HUP
    set +e
    running=$(jobs -pr)
    # Each case is a process group of its own
    for pid in $running; do
        kill -TERM -- "-$pid" 2>/dev/null
    done
    wait
    # The daemon may still be creating what an interrupted client asked for
    [[ -z $running ]] || sleep 2
    sweep "label=$LABEL"
    if [[ -f $TMP/projects ]]; then
        # All containers first: one can use a volume of an earlier project
        while read -r project; do
            docker ps -aq --filter "label=com.docker.compose.project=$project" | xargs -r docker rm -f -v >/dev/null
        done <"$TMP/projects"
        while read -r project; do
            sweep "label=com.docker.compose.project=$project"
        done <"$TMP/projects"
    fi
    rm -rf -- "${TMP:?}"
}

# Job control puts the case into its own process group, which Ctrl-C does not
# reach: cleanup stops it. Inside the case it is off again.
start_case() {
    set -m
    (
        set +m
        "case_$1"
        : >"$TMP/$1.passed"
    ) 3>&1 >"$TMP/$1.log" 2>&1 </dev/null &
    PIDS[$1]=$!
    set +m
}

# A case passes only if it ran to its end
finish_case() {
    local rc=0 container
    wait "${PIDS[$1]}" || rc=$?
    if ((rc == 0)) && [[ -e $TMP/$1.passed ]]; then
        echo "ok $1"
    else
        echo "FAIL $1"
        # The server's side, as far as the case named its containers after itself
        for container in $(docker ps -aq --filter "name=$RUN_ID-$1"); do
            echo "--- last lines of container $container"
            docker logs --timestamps --tail 20 "$container"
        done >>"$TMP/$1.log" 2>&1
        sed 's/^/    /' "$TMP/$1.log"
        FAILED+=("$1")
    fi
}

main() {
    local name names=() parallel=() serial=()
    for name in "${@:-${CASES[@]}}"; do
        [[ " ${CASES[*]} " == *" $name "* ]] || {
            echo "unknown case '$name'; cases: ${CASES[*]}" >&2
            exit 2
        }
        [[ " ${names[*]} " == *" $name "* ]] || names+=("$name")
    done
    for name in "${names[@]}"; do
        if [[ " ${SERIAL[*]} " == *" $name "* ]]; then
            serial+=("$name")
        else
            parallel+=("$name")
        fi
    done

    TMP=$(mktemp -d)
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    ASKPASS=$TMP/askpass
    cat >"$ASKPASS" <<'END'
#!/bin/sh
printf '%s\n' "$SFTP_TEST_PASSWORD"
END
    chmod +x "$ASKPASS"

    declare -gA PIDS=()
    FAILED=()
    for name in "${parallel[@]}"; do
        start_case "$name"
    done
    for name in "${parallel[@]}"; do
        finish_case "$name"
    done
    for name in "${serial[@]}"; do
        start_case "$name"
        finish_case "$name"
    done

    echo "${#names[@]} cases, ${#FAILED[@]} failed${FAILED:+: ${FAILED[*]}}"
    ((${#FAILED[@]} == 0))
}

main "$@"
