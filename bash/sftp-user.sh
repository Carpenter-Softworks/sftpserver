#!/bin/sh
# Manages the users in /etc/sftpserver/users and renders the account files from
# it. Installed as sftp-user; runs under BusyBox sh.
set -e

users=/etc/sftpserver/users
run=/run/sftpserver
# The account files of the image, without any SFTP user
pristine=/usr/share/sftpserver
newline='
'

# The parser gets these through its environment: SFTP_TEXT can hold a hash, and
# other users could see that in an argument
export SFTP_UID="${CARPENTER_SFTP_UID:-1000}" SFTP_GID="${CARPENTER_SFTP_GID:-1000}"
export SFTP_TARGET='' SFTP_TEXT=''

usage() {
    cat >&2 <<'EOF'
Usage: sftp-user list
       sftp-user add NAME [--uid N]           password on stdin
       sftp-user password NAME                password on stdin
       sftp-user disable|enable|remove NAME
       sftp-user apply                        after editing the users file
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
function report(problem) {
    print (where == "" ? "sftp-user: " : where ":" FNR ": ") problem >"/dev/stderr"
    bad = 1
}
function uid_problem(uid) {
    if (uid !~ /^[0-9]+$/ || uid + 0 < 1 || uid + 0 > 4294967294)
        return " must be a number from 1 to 4294967294"
    return (uid + 0) in image_uid ? " is the UID of a user of the image" : ""
}
function is_hash(hash) {
    return hash ~ /^\$5\$(rounds=[0-9]+\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{43}$/ ||
        hash ~ /^\$6\$(rounds=[0-9]+\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{86}$/ ||
        hash ~ /^\$2[aby]\$(0[4-9]|[12][0-9]|3[01])\$[.\/0-9A-Za-z]{53}$/
}
function uid_of(i) {
    return sprintf("%.0f", seen[i, "uid"] ? value[i, "uid"] : ENVIRON["SFTP_UID"])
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
    if (!words || word[1] ~ /^#/)
        next
    name = word[1]
    if (name == "user")
        count++
    if (name != "user" && name != "uid" && name != "password" && name != "disabled")
        report("unknown directive") # which could be a password, so it is not shown
    else if (!count)
        report(name " before the first user")
    else if (words != (name == "disabled" ? 1 : 2))
        report(name ": missing or extra value")
    else if (seen[count, name])
        report(name " is repeated")
    else {
        seen[count, name] = lines
        value[count, name] = word[2]
        if (name == "user") {
            if (word[2] !~ /^[A-Za-z0-9_][A-Za-z0-9._-]*$/ || length(word[2]) > 32)
                report("invalid user name")
            # sshd shows logins with a wrong name as logins of "unknown", so
            # anyone could keep sessions of such a user open
            else if (word[2] in image_name || word[2] == "unknown")
                report("user name " word[2] " is reserved")
            else if (word[2] in taken)
                report("user " word[2] " is repeated")
            taken[word[2]] = count
        } else if (name == "uid" && uid_problem(word[2]) != "")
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
    where = ""
    if (uid_problem(ENVIRON["SFTP_UID"]) != "")
        report("CARPENTER_SFTP_UID" uid_problem(ENVIRON["SFTP_UID"]))
    if (ENVIRON["SFTP_GID"] !~ /^[0-9]+$/ || ENVIRON["SFTP_GID"] + 0 > 4294967294)
        report("CARPENTER_SFTP_GID must be a number from 0 to 4294967294")
    # Without this, an unknown mode would print an empty users file
    if (mode !~ /^(check|state|list|homes|passwd|shadow|members|add|set|delete)$/)
        report("unknown mode " mode)
    if (bad)
        exit 1

    target = ENVIRON["SFTP_TARGET"]
    k = (target in taken) ? taken[target] : 0

    if (mode == "list") {
        name_width = 4
        uid_width = 3
        for (i = 1; i <= count; i++) {
            if (length(value[i, "user"]) > name_width)
                name_width = length(value[i, "user"])
            if (length(uid_of(i)) > uid_width)
                uid_width = length(uid_of(i))
        }
        format = "%-" name_width "s  %-" uid_width "s  %-8s  %s\n"
        printf format, "NAME", "UID", "PASSWORD", "STATUS"
    }
    for (i = 1; i <= count; i++) {
        user = value[i, "user"]
        if (mode == "list")
            printf format, user, uid_of(i), seen[i, "password"] ? "yes" : "no",
                seen[i, "disabled"] ? "disabled" : "enabled"
        else if (mode == "homes")
            print user, uid_of(i)
        else if (mode == "passwd")
            print user ":x:" uid_of(i) ":" ENVIRON["SFTP_GID"] "::/home/" user ":/sbin/nologin"
        else if (mode == "shadow")
            print user ":" (seen[i, "disabled"] ? "!" : seen[i, "password"] ? value[i, "password"] : "*") ":::::::"
        else if (mode == "members")
            printf ",%s", user
    }
    if (mode == "state" && k)
        print seen[k, "disabled"] ? "disabled" : "enabled"

    # These print the changed file: add appends SFTP_TEXT, delete drops the user,
    # and set puts SFTP_TEXT in place of the directive or drops it without a text
    if (mode !~ /^(add|set|delete)$/)
        exit 0
    at = seen[k, directive] ? seen[k, directive] : last[k]
    for (j = 1; j <= lines; j++) {
        if (!(mode == "delete" && owner[j] == k) && !(mode == "set" && j == seen[k, directive]))
            print text[j]
        if (mode == "set" && j == at && ENVIRON["SFTP_TEXT"] != "")
            print ENVIRON["SFTP_TEXT"]
    }
    if (mode == "add")
        print (lines ? "\n" : "") ENVIRON["SFTP_TEXT"]
}
'

# parse MODE FILE [WHERE [DIRECTIVE]]: WHERE names the file in messages about its
# lines; a changed file has none, since its problems come from the arguments.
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

# prepare_home NAME UID, for a name that the parser has accepted: sshd requires
# that the chroot belongs to root, so users write to data/ only. Nothing inside
# data/ is touched, because its user may be logged in: see the entrypoint.
prepare_home() {
    own_folder /home 0:0
    own_folder "/home/$1" 0:0
    own_folder "/home/$1/data" "$2:$SFTP_GID"
}

# render FILE: builds a complete set of account files in a new directory, and a
# link to it
render() {
    generation=$(mktemp -d "$run/new.XXXXXX")
    chmod 755 "$generation"
    cp -p "$pristine/passwd" "$pristine/shadow" "$pristine/group" "$generation/"
    text=$(parse passwd "$1")
    append "$generation/passwd" "$text"
    text=$(parse shadow "$1")
    append "$generation/shadow" "$text"
    # An image built on this one may have put a user of its own into the group
    members=$(parse members "$1")
    text=$(sed "s/^sftpusers:.*/&$members/; s/^\(sftpusers:.*:\),/\1/" "$pristine/group")
    printf '%s\n' "$text" >"$generation/group"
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

# change [MODE [DIRECTIVE]]: saves the file that MODE prints and applies it;
# without a MODE applies the file as it is. Call it as a plain command: in a
# condition or a && list, set -e would not stop it at a failure.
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
    [ "${1-}" != add ] || prepare_home "$SFTP_TARGET" "${new_uid:-$SFTP_UID}"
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
add) [ $# -eq 2 ] || { [ $# -eq 4 ] && [ "$3" = --uid ]; } || usage ;;
password | disable | enable | remove) [ $# -eq 2 ] || usage ;;
*) usage ;;
esac
SFTP_TARGET=${2-}

case $verb in
list)
    parse list "$users" "$users"
    ;;
apply)
    lock
    [ -f "$users" ] || die "there is no file $users"
    homes=$(parse homes "$users" "$users")
    while read -r name user_uid; do
        [ -z "$name" ] || prepare_home "$name" "$user_uid"
    done <<EOF
$homes
EOF
    change
    ;;
add)
    new_uid=${4-}
    hash_password
    SFTP_TEXT="user $SFTP_TARGET${new_uid:+$newline  uid $new_uid}$newline  password $hash"
    lock
    # Assigned first: inside [ ] a failing parser would read as "no such user"
    state=$(parse state "$users" "$users")
    [ -z "$state" ] || die "user $SFTP_TARGET exists already"
    change add
    ;;
password)
    refuse_variables_user
    hash_password
    SFTP_TEXT="  password $hash"
    lock
    require_user
    change set password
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
    # Disabled first: no new session starts, su still finds the user, and a
    # failure leaves a user that is still listed
    disable_user
    change delete
    echo "Removed $SFTP_TARGET. Its files are still in /home/$SFTP_TARGET/data."
    ;;
esac
