#!/bin/sh
# Manages the users in /etc/sftpserver/users and renders the account files and
# the authorized keys from it. Installed as sftp-user; runs under BusyBox sh.
set -e
umask 022

users=/etc/sftpserver/users
run=/run/sftpserver
# The account files of the image, without any SFTP user
pristine=/usr/share/sftpserver
newline='
'

# The parser gets these through its environment: SFTP_TEXT can hold a hash or
# keys, and other users could see that in an argument
export SFTP_UID="${CARPENTER_SFTP_UID:-1000}" SFTP_GID="${CARPENTER_SFTP_GID:-1000}"
export SFTP_TARGET='' SFTP_TEXT=''

usage() {
    cat >&2 <<'EOF'
Usage: sftp-user list
       sftp-user add NAME [OPTION...]         password on stdin
       sftp-user set NAME OPTION...
       sftp-user password NAME                password on stdin
       sftp-user add-key NAME                 public keys on stdin, one per line
       sftp-user list-keys NAME
       sftp-user remove-key NAME FINGERPRINT
       sftp-user disable|enable|remove NAME
       sftp-user apply                        after editing the users file
Options of add and set: --home HOME, --read-only, --no-password
Only of add: --uid N. Only of set: --read-write.
EOF
    exit 2
}

die() {
    echo "sftp-user: $*" >&2
    exit 1
}

# The only reader of the users file: every mode validates all of it first
# shellcheck disable=SC2016 # awk code: its $ is not the shell's
parser='
function report(problem, line) {
    print (where == "" ? "sftp-user: " : where ":" (line ? line : FNR) ": ") problem >"/dev/stderr"
    bad = 1
}
function uid_problem(uid) {
    if (uid !~ /^[0-9]+$/ || uid + 0 < 1 || uid + 0 > 4294967294)
        return " must be a number from 1 to 4294967294"
    return (uid + 0) in image_uid ? " is the UID of a user of the image" : ""
}
function is_name(name) {
    return name ~ /^[A-Za-z0-9_][A-Za-z0-9._-]*$/ && length(name) <= 32
}
# The type comes first, so that no option can stand in front of a key
function key_problem(i, type, base64, comment) {
    if (type !~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)$/)
        return "key must start with a supported type"
    if (base64 !~ /^[A-Za-z0-9+\/]+=?=?$/ || length(base64) % 4)
        return "key is not valid base64"
    # Written in this direction: a match stops at a byte that is not UTF-8, so
    # comment ~ /[[:cntrl:]]/ would let the escape sequences after one through
    if (comment !~ /^[^[:cntrl:]]*$/)
        return "the comment of the key holds a control character or is not UTF-8"
    return seen[i, "key=" base64]++ ? "key is repeated" : ""
}
# What follows the first words of a line: the comment of a key
function after(line, words) {
    while (words--)
        sub(/^[ \t]*[^ \t]+/, "", line)
    sub(/^[ \t]+/, "", line)
    sub(/[ \t]+$/, "", line)
    return line
}
function is_hash(hash) {
    return hash ~ /^\$5\$(rounds=[0-9]+\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{43}$/ ||
        hash ~ /^\$6\$(rounds=[0-9]+\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{86}$/ ||
        hash ~ /^\$2[aby]\$(0[4-9]|[12][0-9]|3[01])\$[.\/0-9A-Za-z]{53}$/
}
function uid_of(i) {
    return sprintf("%.0f", seen[i, "uid"] ? value[i, "uid"] : ENVIRON["SFTP_UID"])
}
function home_of(i) {
    return value[i, seen[i, "home"] ? "home" : "user"]
}

FILENAME == ARGV[1] {
    split($0, field, ":")
    image_name[field[1]] = 1
    image_uid[field[3] + 0] = 1
    next
}

{
    text[++lines] = $0
    sub(/\r$/, "")
    words = split($0, word)
    # Not a regex: it would miss a comment line that is not UTF-8
    if (!words || index(word[1], "#") == 1)
        next
    name = word[1]
    if (name == "user")
        count++
    if (name !~ /^(user|uid|password|disabled|home|readonly|key)$/)
        report("unknown directive") # which could be a password, so it is not shown
    else if (!count)
        report(name " before the first user")
    else if (name == "key") {
        comment = after($0, 3)
        problem = key_problem(count, word[2], word[3], comment)
        if (problem != "")
            report(problem)
        else {
            key_line[count, ++keys[count]] = lines
            key[count, keys[count]] = word[2] " " word[3] (comment == "" ? "" : " " comment)
        }
    } else if (words != (name ~ /^(disabled|readonly)$/ ? 1 : 2))
        report(name ": missing or extra value")
    else if (seen[count, name])
        report(name " is repeated")
    else {
        seen[count, name] = lines
        value[count, name] = word[2]
        if (name == "user") {
            if (!is_name(word[2]))
                report("invalid user name")
            # sshd shows logins with a wrong name as logins of "unknown", so
            # anyone could keep sessions of such a user open
            else if (word[2] in image_name || word[2] == "unknown")
                report("user name " word[2] " is reserved")
            else if (word[2] in taken)
                report("user " word[2] " is repeated")
            taken[word[2]] = count
        } else if (name == "home" && !is_name(word[2]))
            report("invalid home name")
        else if (name == "uid" && uid_problem(word[2]) != "")
            report("uid" uid_problem(word[2]))
        else if (name == "password" && !is_hash(word[2]))
            report("password is not a sha256, sha512 or bcrypt hash")
    }
    # Blank and comment lines belong to the user of the next directive
    while (owned < lines)
        owner[++owned] = count
    last[count] = lines
}

END {
    file = where
    where = ""
    if (uid_problem(ENVIRON["SFTP_UID"]) != "")
        report("CARPENTER_SFTP_UID" uid_problem(ENVIRON["SFTP_UID"]))
    if (ENVIRON["SFTP_GID"] !~ /^[0-9]+$/ || ENVIRON["SFTP_GID"] + 0 > 4294967294)
        report("CARPENTER_SFTP_GID must be a number from 0 to 4294967294")
    # Without this, an unknown mode would print an empty users file
    if (mode !~ /^(check|state|list|homes|passwd|shadow|members|authorized|keys|input|add|set|delete)$/)
        report("unknown mode " mode)
    # Users of one home need one ID, read-only ones too: the start gives all of
    # data to that ID, and writers with different ones would lock each other out.
    # Only without other mistakes, which would show up here a second time.
    where = file
    if (!bad)
        for (i = 1; i <= count; i++) {
            home = home_of(i)
            if (!(home in resident))
                resident[home] = i
            else if (uid_of(i) != uid_of(resident[home]))
                report("users " value[resident[home], "user"] " and " value[i, "user"] \
                    " share the home " home ", but not the user ID", seen[i, "user"])
        }
    if (bad)
        exit 1

    target = ENVIRON["SFTP_TARGET"]
    k = (target in taken) ? taken[target] : 0

    if (mode == "list") {
        name_width = 4
        uid_width = 3
        home_width = 4
        for (i = 1; i <= count; i++) {
            if (length(value[i, "user"]) > name_width)
                name_width = length(value[i, "user"])
            if (length(uid_of(i)) > uid_width)
                uid_width = length(uid_of(i))
            if (length(home_of(i)) > home_width)
                home_width = length(home_of(i))
        }
        format = "%-" name_width "s  %-" uid_width "s  %-" home_width "s  %-10s  %-8s  %-4s  %s\n"
        printf format, "NAME", "UID", "HOME", "ACCESS", "PASSWORD", "KEYS", "STATUS"
    }
    for (i = 1; i <= count; i++) {
        user = value[i, "user"]
        if (mode == "list")
            printf format, user, uid_of(i), home_of(i), seen[i, "readonly"] ? "read-only" : "read-write",
                seen[i, "password"] ? "yes" : "no", keys[i] + 0, seen[i, "disabled"] ? "disabled" : "enabled"
        # The home of the target, or without one every home once
        else if (mode == "homes" && (target == "" || i == k) && !listed[home_of(i)]++)
            print home_of(i), uid_of(i)
        else if (mode == "passwd")
            print user ":x:" uid_of(i) ":" ENVIRON["SFTP_GID"] "::/home/" home_of(i) ":/sbin/nologin"
        # "!" locks the account, also for keys, so it is only for a disabled user
        else if (mode == "shadow")
            print user ":" (seen[i, "disabled"] ? "!" : seen[i, "password"] ? value[i, "password"] : "*") ":::::::"
        else if (mode == "members" && (directive == "" || seen[i, directive]))
            printf ",%s", user
        # No keys of a disabled user: a login that is waiting would still use them
        else if (mode == "authorized" && !seen[i, "disabled"])
            for (n = 1; n <= keys[i]; n++)
                print user, key[i, n]
    }
    if (mode == "state" && k)
        print seen[k, "disabled"] ? "disabled" : "enabled"
    if (mode == "keys")
        for (n = 1; n <= keys[k]; n++)
            print key_line[k, n], key[k, n]
    # The lines that add-key got, each with its number
    if (mode == "input") {
        inputs = split(ENVIRON["SFTP_TEXT"], input, "\n")
        for (n = 1; n <= inputs; n++) {
            line = input[n]
            sub(/\r$/, "", line)
            if (!split(line, word) || index(word[1], "#") == 1)
                continue
            comment = after(line, 2)
            problem = key_problem(k, word[1], word[2], comment)
            if (problem != "")
                report("line " n " of the input: " problem)
            else
                print n, word[1], word[2], comment
        }
        exit bad
    }

    # These print the changed file: add appends SFTP_TEXT and delete drops the
    # user. set drops what it is told to, by directive or line number, and puts
    # SFTP_TEXT where the first of these was, or else after the last directive.
    if (mode !~ /^(add|set|delete)$/)
        exit 0
    at = last[k]
    items = split(directive, item, " ")
    for (n = 1; n <= items; n++) {
        j = item[n] ~ /^[0-9]+$/ ? item[n] + 0 : seen[k, item[n]]
        if (!j)
            continue
        drop[j] = 1
        if (j < at)
            at = j
    }
    for (j = 1; j <= lines; j++) {
        if (!(mode == "delete" && owner[j] == k) && !(j in drop))
            print text[j]
        if (mode == "set" && j == at && ENVIRON["SFTP_TEXT"] != "")
            print ENVIRON["SFTP_TEXT"]
    }
    if (mode == "add")
        print (lines ? "\n" : "") ENVIRON["SFTP_TEXT"]
}
'

# parse MODE FILE [WHERE [DIRECTIVES]]: WHERE names the file in messages about
# its lines; a changed file has none, since its problems come from the arguments.
# DIRECTIVES are what set drops, names or line numbers, or what members must have.
# awk exits with 0 even when the disk is full, so nothing it prints may go
# straight to a file.
parse() {
    source=$2
    [ -f "$source" ] || source=/dev/null
    awk -v mode="$1" -v where="${3-}" -v directive="${4-}" "$parser" "$pristine/passwd" "$source"
}

# append FILE TEXT: printf does fail when the disk is full
append() {
    [ -z "$2" ] || printf '%s\n' "$2" >>"$1"
}

# Sets password from stdin
read_password() {
    if [ -t 0 ]; then
        terminal=$(stty -g)
        trap 'stty "$terminal"; exit 130' INT TERM HUP
        stty -echo
        printf 'Password: ' >&2
        IFS= read -r password || true
        stty "$terminal"
        trap - INT TERM HUP
        echo >&2
    else
        # Enough to see that it is too long. The dot keeps trailing newlines.
        password=$(head -c 258 && echo .)
        password=${password%.}
        password=${password%"$newline"}
        # Windows ends the line with CR LF
        password=${password%"$(printf '\r')"}
    fi
    case $password in
    '') die "the password is empty; pass it on stdin, with docker exec -i" ;;
    *"$newline"*) die "the password must be a single line" ;;
    esac
    # mkpasswd would cut it silently. wc counts bytes, ${#password} may not.
    [ "$(printf '%s' "$password" | wc -c)" -le 256 ] || die "the password is longer than 256 bytes"
}

# Sets hash. printf is a builtin, so the password is in no argument list.
hash_password() {
    read_password
    hash=$(printf '%s' "$password" | mkpasswd -P 0 -m sha512)
}

# One writer at a time. What an unfinished change leaves behind is removed.
lock() {
    { mkdir -p "$run" && chmod 755 "$run" && (umask 077 && : >>"$run/lock"); } || die "cannot write $run"
    exec 9>>"$run/lock"
    flock 9
    generation=
    trap 'rm -rf "$users.new" "$run/current.new" ${generation:+"$generation"} 2>/dev/null || true' EXIT
    trap 'exit 1' INT TERM HUP
}

# own_folder PATH OWNER: creates the folder if it is missing. A link, such as from
# a restored backup, would lead chown and chmod elsewhere.
own_folder() {
    { [ ! -L "$1" ] && mkdir -p "$1" && chown "$2" "$1" && chmod 755 "$1"; } || die "cannot prepare $1"
}

# prepare_homes FILE [WHERE]: the homes that the mode homes names. sshd requires
# that a home, the chroot, belongs to root, so users write below it: in data/ and
# in what is mounted next to it. Nothing inside those is touched, because their
# users may be logged in: see the entrypoint.
prepare_homes() {
    homes=$(parse homes "$1" "${2-}")
    [ -n "$homes" ] || return 0
    own_folder /home 0:0
    while read -r home uid; do
        own_folder "/home/$home" 0:0
        own_folder "/home/$home/data" "$uid:$SFTP_GID"
        # A new volume next to data is root's, and a user added at runtime could
        # not write to it. Only what is root's, so that a folder in use keeps its
        # owner; only directly in the home, where no user can swap an entry. A
        # read-only mount fails, which the start reports.
        find "/home/$home" -mindepth 1 -maxdepth 1 -user 0 -exec chown -h "$uid:$SFTP_GID" {} + 2>/dev/null || true
    done <<EOF
$homes
EOF
}

# add_members GROUP MEMBERS: an image built on this one may have put a user of
# its own into the group, who stays
add_members() {
    text=$(sed "s/^$1:.*/&$2/; s/^\($1:.*:\),/\1/" "$generation/group")
    printf '%s\n' "$text" >"$generation/group"
}

# render FILE: builds a complete set of account files and authorized keys in a
# new directory, and a link to it
render() {
    # sshd counts the primary group of a user as well
    [ "$(sed -n 's/^sftpreadonly:[^:]*:\([0-9]*\):.*/\1/p' "$pristine/group")" -ne "$SFTP_GID" ] ||
        die "CARPENTER_SFTP_GID is the group ID of sftpreadonly, whose members can only read"
    generation=$(mktemp -d "$run/new.XXXXXX")
    chmod 755 "$generation"
    cp -p "$pristine/passwd" "$pristine/shadow" "$pristine/group" "$generation/"
    text=$(parse passwd "$1")
    append "$generation/passwd" "$text"
    text=$(parse shadow "$1")
    append "$generation/shadow" "$text"
    members=$(parse members "$1")
    add_members sftpusers "$members"
    members=$(parse members "$1" '' readonly)
    add_members sftpreadonly "$members"
    # sshd reads these as the user who logs in
    mkdir "$generation/keys"
    text=$(parse authorized "$1")
    while read -r name line; do
        [ -n "$name" ] || continue
        append "$generation/keys/$name" "$line"
    done <<EOF
$text
EOF
    rm -f "$run/current.new"
    ln -s "$generation" "$run/current.new"
}

# Switches to the rendered directory at once. The previous one stays for an sshd
# that is reading it.
activate() {
    previous=$(readlink "$run/current") || previous=
    mv -T "$run/current.new" "$run/current"
    # In use from here on, so the trap must not remove it
    active=$generation
    generation=
    for old in "$run"/new.*; do
        [ "$old" = "$active" ] || [ "$old" = "$previous" ] || rm -rf "$old"
    done
}

# change [MODE [DIRECTIVES]]: saves the file that MODE prints and applies it;
# without a MODE applies the file as it is. With prepare set, it also prepares the
# home of $SFTP_TARGET. Call it as a plain command: in a condition or a && list,
# set -e would not stop it at a failure.
change() {
    candidate=$users
    if [ $# -gt 0 ]; then
        candidate=$users.new
        text=$(parse "$1" "$users" "$users" "${2-}")
        # Not left from before: the new file gets its mode from the umask
        { rm -f "$candidate" && (umask 077 && : >"$candidate") && append "$candidate" "$text"; } ||
            die "cannot write $candidate: /etc/sftpserver is full, mounted read-only or not owned by root"
        parse check "$candidate"
    fi
    [ -z "$prepare" ] || prepare_homes "$candidate"
    render "$candidate"
    # A signal must not separate what is saved from what is active
    trap '' INT TERM HUP
    [ $# -eq 0 ] || mv -fT "$candidate" "$users" ||
        die "cannot replace $users: mount the folder /etc/sftpserver instead of the file"
    activate
    trap 'exit 1' INT TERM HUP
}

# Ends the sessions of $SFTP_TARGET, waiting up to 5 s. Without the KILL
# capability root cannot signal a user's processes, so what it fails to signal
# is signalled through su, as the user itself: adding KILL to the Compose file
# would fail for everyone who keeps an old one.
end_sessions() {
    # The title sshd gives its processes; dots are the only special characters
    pattern="^sshd-session: $(printf '%s' "$SFTP_TARGET" | sed 's/[.]/[.]/g')([ @]|\$)"
    tries=0
    # Status 1 means that none is left. No other failure may look like that.
    while pids=$(pgrep -f "$pattern") || [ $? -ne 1 ]; do
        [ "$tries" -lt 50 ] || return 1
        others=
        for pid in $pids; do
            kill "$pid" 2>/dev/null || others="$others $pid"
        done
        # Fails for a process that has ended meanwhile; the next look decides.
        # Neither the password variable nor the lock is for the user to see.
        [ -z "$others" ] || env -i /bin/su -s /bin/sh -c "kill $others" "$SFTP_TARGET" 9>&- 2>/dev/null || true
        sleep 0.1
        tries=$((tries + 1))
    done
}

sessions_left() {
    echo "sftp-user: $SFTP_TARGET is disabled, but a session did not end; a restart of the container ends it" >&2
    exit 3
}

disable_user() {
    SFTP_TEXT='  disabled'
    if [ "$state" = enabled ]; then
        change set disabled
    else
        # Saves nothing, so that it also ends the sessions of a user who was
        # disabled by hand in a file that is mounted read-only
        change
    fi
    trap sessions_left INT TERM HUP
    end_sessions || sessions_left
    trap 'exit 1' INT TERM HUP
}

# Sets state to enabled or disabled, or fails for an unknown user
require_user() {
    state=$(parse state "$users" "$users")
    [ -n "$state" ] || die "there is no user $SFTP_TARGET"
}

# fingerprint TYPE BASE64: prints SHA256:..., or fails for what is no key. One
# key at a time: among several, ssh-keygen skips a broken one and exits with 0.
fingerprint() {
    answer=$(printf '%s %s\n' "$1" "$2" | ssh-keygen -lf - 2>/dev/null) || return 1
    answer=${answer#* }
    printf '%s\n' "${answer%% *}"
}

# Prints LINE FINGERPRINT TYPE [COMMENT] for every key of $SFTP_TARGET
list_keys() {
    keys=$(parse keys "$users" "$users")
    while read -r number type base64 comment; do
        [ -n "$number" ] || continue
        # Only a file written by hand can hold such a key
        sha=$(fingerprint "$type" "$base64") || {
            echo "sftp-user: $users:$number: not a key that ssh-keygen reads" >&2
            continue
        }
        printf '%s %s %s%s\n' "$number" "$sha" "$type" "${comment:+ $comment}"
    done <<EOF
$keys
EOF
}

# add_line LINE: one more line for SFTP_TEXT
add_line() {
    SFTP_TEXT="${SFTP_TEXT:+$SFTP_TEXT$newline}$1"
}

# Sets SFTP_TEXT to the lines for the keys in $1, which the user does not have
# yet, and added to what list-keys will print for them. One refused line refuses
# all of them, and no message repeats a line.
read_keys() {
    SFTP_TEXT=$1
    accepted=$(parse input "$users")
    SFTP_TEXT=
    added=
    refused=
    while read -r number type base64 comment; do
        [ -n "$number" ] || continue
        if sha=$(fingerprint "$type" "$base64"); then
            add_line "  key $type $base64${comment:+ $comment}"
            added="$added$sha $type${comment:+ $comment}$newline"
        else
            echo "sftp-user: line $number of the input: not a key that ssh-keygen reads" >&2
            refused=yes
        fi
    done <<EOF
$accepted
EOF
    [ -z "$refused" ] || exit 1
    [ -n "$SFTP_TEXT" ] || die "there is no key in the input; pass it on stdin, with docker exec -i"
}

# dropped DIRECTIVE: whether drop names it
dropped() {
    case "$drop " in *" $1 "*) ;; *) return 1 ;; esac
}

# The options of add and set, which follow NAME: adds their lines to SFTP_TEXT,
# and to drop the directives that they stand for. One that is there already is a
# wrong call, which covers repeated and contradicting options.
read_options() {
    while [ $# -gt 0 ]; do
        case $verb$1 in
        add--uid | add--home | set--home)
            # No value starts like an option, so one here means it is missing
            case ${2-} in '' | --*) usage ;; esac
            directive=${1#--}
            add_line "  $directive $2"
            shift
            ;;
        add--read-only | set--read-only)
            directive='readonly'
            add_line '  readonly'
            ;;
        set--read-write) directive='readonly' ;;
        add--no-password | set--no-password) directive=password ;;
        *) usage ;;
        esac
        ! dropped "$directive" || usage
        drop="$drop $directive"
        shift
    done
}

refuse_variables_user() {
    [ -z "${CARPENTER_SFTP_PASSWORD-}" ] || [ "$SFTP_TARGET" != "${CARPENTER_SFTP_USER:-carpenter}" ] ||
        die "$SFTP_TARGET gets its password from CARPENTER_SFTP_PASSWORD; change or unset that variable"
}

# A line break in an argument would add lines to the users file
for arg; do
    case $arg in
    '' | *[[:space:][:cntrl:]]*) die "an argument is empty, or holds whitespace or a control character" ;;
    esac
done

verb=${1-}
case $verb in
list | apply) [ $# -eq 1 ] || usage ;;
add) [ $# -ge 2 ] || usage ;;
set) [ $# -ge 3 ] || usage ;;
add-key | list-keys | password | disable | enable | remove) [ $# -eq 2 ] || usage ;;
remove-key) [ $# -eq 3 ] || usage ;;
*) usage ;;
esac
SFTP_TARGET=${2-}

drop=
# Set if the home of the target has to be prepared
prepare=

case $verb in
list)
    parse list "$users" "$users"
    ;;
apply)
    lock
    # Without a users file there are no users, and sshd still needs the account
    # files. Docker creates a folder there if the file to mount does not exist.
    if [ ! -f "$users" ]; then
        [ ! -e "$users" ] && [ ! -L "$users" ] || die "$users is not a file"
        echo "There is no file $users, and so no users" >&2
    fi
    prepare_homes "$users" "$users"
    change
    ;;
add)
    SFTP_TEXT="user $SFTP_TARGET"
    shift 2
    read_options "$@"
    if ! dropped password; then
        hash_password
        add_line "  password $hash"
    fi
    prepare=yes
    lock
    # Assigned first: inside [ ] a failing parser would read as "no such user"
    state=$(parse state "$users" "$users")
    [ -z "$state" ] || die "user $SFTP_TARGET exists already"
    change add
    ;;
set)
    shift 2
    read_options "$@"
    ! dropped password || refuse_variables_user
    ! dropped home || prepare=yes
    lock
    require_user
    change set "$drop"
    ;;
password)
    refuse_variables_user
    hash_password
    SFTP_TEXT="  password $hash"
    lock
    require_user
    change set password
    ;;
add-key)
    # Read before the lock, which must not wait for a terminal. SFTP_TEXT is one
    # environment variable, which Linux limits to 128 KiB; above that, good keys
    # would be reported as bad. The dot keeps trailing newlines, as for a password.
    input=$(head -c 65537 && echo .)
    input=${input%.}
    [ "$(printf '%s' "$input" | wc -c)" -le 65536 ] || die "the input is longer than 64 KiB"
    lock
    require_user
    read_keys "$input"
    change set
    printf '%s' "$added"
    ;;
list-keys)
    require_user
    table=$(list_keys)
    [ -z "$table" ] || printf '%s\n' "$table" | cut -d ' ' -f 2-
    ;;
remove-key)
    lock
    require_user
    table=$(list_keys)
    numbers=
    while read -r number sha _; do
        [ "$sha" != "$3" ] || numbers="$numbers $number"
    done <<EOF
$table
EOF
    [ -n "$numbers" ] || die "$SFTP_TARGET has no key with this fingerprint"
    change set "$numbers"
    ;;
disable)
    lock
    require_user
    disable_user
    ;;
enable)
    lock
    require_user
    change set disabled
    ;;
remove)
    refuse_variables_user
    lock
    require_user
    home=$(parse homes "$users" "$users")
    home=${home%% *}
    # Disabled first: no new session starts, su still finds the user, and a
    # failure leaves a user that is still listed
    disable_user
    change delete
    echo "Removed $SFTP_TARGET. Their files are still in /home/$home/data."
    ;;
esac
