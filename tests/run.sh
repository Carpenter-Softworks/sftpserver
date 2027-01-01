#!/usr/bin/env bash
# Integration tests of the image: tests/run.sh [CASE...]
# IMAGE selects the image. Everything a run creates carries its run id.
set -euo pipefail
shopt -s inherit_errexit

IMAGE=${IMAGE:-ghcr.io/carpenter-softworks/sftpserver:dev}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RUN_ID=sftptest-$$-$RANDOM
LABEL=sftpserver.test=$RUN_ID
SSH_OPTS=(-F /dev/null -o StrictHostKeyChecking=yes
    -o PubkeyAuthentication=no -o PreferredAuthentications=password
    -o NumberOfPasswordPrompts=1 -o ConnectTimeout=20)
# A case runs in its own subshell, so it may change these for itself
LOGIN=carpenter
PASSWORD=test-secret
CLIENT_TIMEOUT=30

# Timing and load sensitive cases run alone, after the parallel batch
SERIAL=(parallel_logins healthy_fast)
CASES=(login_ok login_wrong login_special no_shell no_forward_local
    no_forward_tcp no_forward_unix files_roundtrip image_group root_readonly
    ownership defaults_only password_required refused_users uid_in_use restart
    host_keys quiet_log log_no_config log_no_password compose_data
    compose_hardening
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

# Starts a server called $1 with the usual settings; later arguments win
run_server() {
    local name=$RUN_ID-$1 port
    port=$(free_port)
    shift
    CARPENTER_SFTP_PASSWORD=$PASSWORD docker run -d --name "$name" --label "$LABEL" \
        -p "127.0.0.1:$port:22" -e CARPENTER_SFTP_PASSWORD -e CARPENTER_SFTP_USER="$LOGIN" \
        -e CARPENTER_SFTP_UID=1000 -e CARPENTER_SFTP_GID=1000 "$@" "$IMAGE" >/dev/null
}

server() {
    run_server "$@"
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

port_of() {
    local address
    address=$(docker port "$1" 22/tcp)
    echo "${address##*:}"
}

# An OpenSSH client that gets the password from askpass and cannot hang
client() {
    SFTP_TEST_PASSWORD=$PASSWORD SSH_ASKPASS=$TMP/askpass SSH_ASKPASS_REQUIRE=force \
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

# --- login ------------------------------------------------------------------

case_login_ok() {
    server login_ok
    echo ls | sftp_to "$RUN_ID-login_ok"
}

case_login_wrong() {
    local out rc=0
    server login_wrong
    PASSWORD=not-the-password
    out=$(echo ls | sftp_to "$RUN_ID-login_wrong" 2>&1) || rc=$?
    echo "$out"
    ((rc != 0)) || fail "a wrong password was accepted"
    grep -q 'Permission denied (.*password' <<<"$out" || fail "not an authentication failure"
}

case_login_special() {
    # The backslashes catch a shell that expands escapes on the way to chpasswd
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

# GID 100 is the group "users" of the image
case_image_group() {
    local c=$RUN_ID-image_group owner
    server image_group -e CARPENTER_SFTP_GID=100
    roundtrip "$c"
    owner=$(owner_of "$c" "/home/$LOGIN/data/file")
    [[ $owner == 1000:100 ]] || fail "the upload belongs to $owner, not 1000:100"
}

case_root_readonly() {
    local c=$RUN_ID-root_readonly command out rc
    server root_readonly
    for command in "put $TMP/askpass /probe" "mkdir /probe"; do
        rc=0
        out=$(echo "$command" | sftp_to "$c" 2>&1) || rc=$?
        echo "$out"
        ((rc != 0)) || fail "allowed: $command"
        grep -q '/probe.*Permission denied' <<<"$out" || fail "failed for another reason: $command"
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
    passwd=$(owner_of "$c" /etc/passwd)
    [[ $passwd == 0:0 ]] || fail "/etc/passwd belongs to $passwd"
    wrong=$(grep -v '^4242:4343 ' <<<"$entries") || true
    [[ -z $wrong ]] || fail "not owned by 4242:4343:"$'\n'"$wrong"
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
    local c=$RUN_ID-defaults_only owner port
    port=$(free_port)
    CARPENTER_SFTP_PASSWORD=$PASSWORD docker run -d --name "$c" --label "$LABEL" \
        -p "127.0.0.1:$port:22" -e CARPENTER_SFTP_PASSWORD "$IMAGE" >/dev/null
    wait_ready "$c"
    roundtrip "$c"
    owner=$(owner_of "$c" /home/carpenter/data/file)
    [[ $owner == 1000:1000 ]] || fail "the upload belongs to $owner, not 1000:1000"
}

# refused NAME PATTERN: the server exits with an error whose log matches
# PATTERN, without starting sshd. Returns 1, so that a case can try them all.
refused() {
    local c=$RUN_ID-$1 state code logs
    state=$(wait_state "$c") || return 1
    logs=$(docker logs "$c" 2>&1)
    code=$(docker inspect -f '{{.State.ExitCode}}' "$c")
    if [[ $state == listening ]]; then
        echo "$1: sshd started"
    elif ((code == 0)); then
        echo "$1: exit status 0"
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

# Copies the shipped files for a project of its own and defines "compose"
compose_project() {
    PROJECT=$RUN_ID-$1
    DIR=$TMP/$PROJECT
    mkdir "$DIR"
    cp "$ROOT/deploy/compose.yml" "$DIR/compose.yml"
    cp "$ROOT/deploy/.env.example" "$DIR/.env"
    # Only the port differs: 2222 may be taken
    local port images
    port=$(free_port)
    cat >"$DIR/override.yml" <<EOF
services:
  sftpserver:
    ports: !override
      - 127.0.0.1:$port:22
EOF
    # The caller's environment would win over .env
    unset VERSION TZ "${!CARPENTER_@}" "${!COMPOSE_@}"
    export VERSION=${IMAGE##*:}
    # Recorded before anything exists, so that cleanup finds it
    echo "$PROJECT" >>"$TMP/projects"
    images=$(compose config --images)
    [[ $images == "$IMAGE" ]] || fail "Compose would run $images, not $IMAGE"
    # The example's password
    PASSWORD=changeit
}

compose() {
    docker compose -p "$PROJECT" --project-directory "$DIR" \
        -f "$DIR/compose.yml" -f "$DIR/override.yml" "$@"
}

case_compose_data() {
    local c
    compose_project compose_data
    compose up -d --wait --wait-timeout 60 --pull never
    c=$(compose ps -q sftpserver)
    wait_ready "$c"
    upload_tree "$c"
    compose restart sftpserver
    wait_ready "$c"
    check_tree "$c"
}

case_compose_hardening() {
    local c drop add options want bad=0
    compose_project compose_hardening
    compose create --pull never
    c=$(compose ps -aq sftpserver)
    drop=$(docker inspect -f '{{join .HostConfig.CapDrop " "}}' "$c")
    add=$(docker inspect -f '{{range .HostConfig.CapAdd}}{{println .}}{{end}}' "$c")
    add=$(sed 's/^CAP_//; /^$/d' <<<"$add" | sort | paste -sd ' ')
    options=$(docker inspect -f '{{join .HostConfig.SecurityOpt " "}}' "$c")
    want="CHOWN DAC_READ_SEARCH FOWNER SETGID SETUID SYS_CHROOT"
    [[ ${drop#CAP_} == ALL ]] || { echo "CapDrop is '$drop', not ALL" && bad=1; }
    [[ $add == "$want" ]] || { echo "CapAdd is '$add', not '$want'" && bad=1; }
    [[ $options =~ (^| )no-new-privileges(:true)?($| ) ]] ||
        { echo "SecurityOpt is '$options', without no-new-privileges" && bad=1; }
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
    cat >"$TMP/askpass" <<'END'
#!/bin/sh
printf '%s\n' "$SFTP_TEST_PASSWORD"
END
    chmod +x "$TMP/askpass"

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
