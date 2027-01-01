#!/bin/sh
# Manages the users in /etc/sftpserver/users and renders the account files from
# it. Installed as sftp-user; runs under BusyBox sh.
set -e

users=/etc/sftpserver/users
run=/run/sftpserver
# The account files of the image, without any SFTP user
pristine=/usr/share/sftpserver

# The parser gets these through its environment, which unlike its arguments is
# not visible to other users
export SFTP_UID="${CARPENTER_SFTP_UID:-1000}" SFTP_GID="${CARPENTER_SFTP_GID:-1000}"
export SFTP_TARGET='' SFTP_NEW_UID='' SFTP_HASH=''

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
function report(text) {
    print (where == "" ? "sftp-user: " : where ":" FNR ": ") text >"/dev/stderr"
    bad = 1
}
function reject(text) {
    print "sftp-user: " text >"/dev/stderr"
    bad = 1
}
function uid_problem(value) {
    if (value !~ /^[0-9]+$/ || value + 0 < 1 || value + 0 > 4294967294)
        return " must be a number from 1 to 4294967294"
    return (value + 0) in image_uid ? " is the UID of a user of the image" : ""
}
function is_hash(value) {
    return value ~ /^\$5\$(rounds=[0-9]+\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{43}$/ ||
        value ~ /^\$6\$(rounds=[0-9]+\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{86}$/ ||
        value ~ /^\$2[aby]\$[0-9][0-9]\$[.\/0-9A-Za-z]{53}$/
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
    key = word[1]
    if (key == "user")
        count++
    if (key != "user" && key != "uid" && key != "password" && key != "disabled")
        report("unknown directive")
    else if (!count)
        report(key " before the first user")
    else if (words != (key == "disabled" ? 1 : 2))
        report(key ": missing or extra value")
    else if (seen[count, key])
        report(key " is repeated")
    else {
        seen[count, key] = lines
        value[count, key] = word[2]
        if (key == "user") {
            if (word[2] !~ /^[A-Za-z0-9_][A-Za-z0-9._-]*$/ || length(word[2]) > 32)
                report("invalid user name")
            else if (word[2] in image_name)
                report("user name " word[2] " belongs to a user of the image")
            else if (word[2] in taken)
                report("user " word[2] " is repeated")
            taken[word[2]] = count
        } else if (key == "uid" && uid_problem(word[2]) != "")
            report("uid" uid_problem(word[2]))
        else if (key == "password" && !is_hash(word[2]))
            report("password is not a sha256, sha512 or bcrypt hash")
    }
    # Blank and comment lines belong to the user of the next directive
    while (owned < lines)
        owner[++owned] = count
    last[count] = lines
}

END {
    if (uid_problem(ENVIRON["SFTP_UID"]) != "")
        reject("CARPENTER_SFTP_UID" uid_problem(ENVIRON["SFTP_UID"]))
    if (ENVIRON["SFTP_GID"] !~ /^[0-9]+$/ || ENVIRON["SFTP_GID"] + 0 > 4294967294)
        reject("CARPENTER_SFTP_GID must be a number")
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
        name = value[i, "user"]
        if (mode == "list")
            printf format, name, uid_of(i), seen[i, "password"] ? "yes" : "no",
                seen[i, "disabled"] ? "disabled" : "enabled"
        else if (mode == "homes")
            print name, uid_of(i)
        else if (mode == "passwd")
            print name ":x:" uid_of(i) ":" ENVIRON["SFTP_GID"] "::/home/" name ":/sbin/nologin"
        else if (mode == "shadow")
            print name ":" (seen[i, "disabled"] ? "!" : seen[i, "password"] ? value[i, "password"] : "*") ":::::::"
        else if (mode == "members")
            printf "%s%s", (i > 1 ? "," : ""), name
    }
    if (mode == "state" && k)
        print seen[k, "disabled"] ? "disabled" : "enabled"

    # The remaining modes print the changed file
    if (mode !~ /^(add|password|disable|enable|delete)$/)
        exit 0
    new_password = "  password " ENVIRON["SFTP_HASH"]
    for (j = 1; j <= lines; j++) {
        if (mode == "password" && j == seen[k, "password"])
            print new_password
        else if (!(mode == "delete" && owner[j] == k) && !(mode == "enable" && j == seen[k, "disabled"]))
            print text[j]
        if (mode == "password" && !seen[k, "password"] && j == seen[k, "user"])
            print new_password
        if (mode == "disable" && j == last[k])
            print "  disabled"
    }
    if (mode == "add") {
        if (lines)
            print ""
        print "user " target
        if (ENVIRON["SFTP_NEW_UID"] != "")
            print "  uid " ENVIRON["SFTP_NEW_UID"]
        print new_password
    }
}
'

# parse MODE FILE [WHERE]: WHERE names the file in messages about its lines; a
# changed file has none, since its problems come from the arguments
parse() {
    source=$2
    [ -f "$source" ] || source=/dev/null
    awk -v mode="$1" -v where="$3" "$parser" "$pristine/passwd" "$source"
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
        password=${password%"
"}
    fi
    case $password in
    '') die "the password is empty; pass it on stdin, with docker exec -i" ;;
    *"
"*) die "the password must be a single line" ;;
    esac
    # mkpasswd would cut it silently. wc counts bytes, ${#password} may not.
    [ "$(printf '%s' "$password" | wc -c)" -le 256 ] || die "the password is longer than 256 bytes"
}

# Sets SFTP_HASH. printf is a builtin, so the password is in no argument list.
hash_password() {
    read_password
    SFTP_HASH=$(printf '%s' "$password" | mkpasswd -P 0 -m sha512)
}

# One writer at a time. What an unfinished change leaves behind is removed.
lock() {
    { mkdir -p "$run" && chmod 755 "$run" && : >>"$run/lock"; } ||
        die "cannot write $run; a read-only container needs a tmpfs on /run"
    exec 9>>"$run/lock"
    flock 9
    generation=
    trap 'rm -rf "$users.new" ${generation:+"$generation"} 2>/dev/null || true' EXIT
    trap 'exit 1' INT TERM HUP
    parse check "$users" "$users" || exit 1
}

# prepare_home NAME UID: sshd requires that the chroot belongs to root, so users
# write to data/ only
prepare_home() {
    home=/home/$1
    # A mounted volume can hold files of other owners. -h changes a symlink
    # itself and not its target, which could be any file of the container.
    {
        mkdir -p "$home/data" &&
            chown 0:0 /home "$home" &&
            chmod 755 /home "$home" "$home/data" &&
            find "$home/data" \( ! -user "$2" -o ! -group "$SFTP_GID" \) -exec chown -h "$2:$SFTP_GID" {} +
    } || die "cannot prepare $home"
}

# render FILE: builds a complete set of account files in a new directory
render() {
    generation=$(mktemp -d "$run/new.XXXXXX")
    chmod 755 "$generation"
    cp -p "$pristine/passwd" "$pristine/shadow" "$pristine/group" "$generation/"
    parse passwd "$1" >>"$generation/passwd"
    parse shadow "$1" >>"$generation/shadow"
    members=$(parse members "$1")
    sed "s/^sftpusers:.*:\$/&$members/" "$pristine/group" >"$generation/group"
}

# Switches to the rendered directory at once. The previous one stays for an sshd
# that is reading it.
activate() {
    previous=$(readlink "$run/current") || previous=
    rm -f "$run/current.new"
    ln -s "$generation" "$run/current.new"
    mv -T "$run/current.new" "$run/current"
    for old in "$run"/new.*; do
        [ "$old" = "$generation" ] || [ "$old" = "$previous" ] || rm -rf "$old"
    done
    generation=
}

# change [MODE]: saves the file that MODE prints and applies it; without a MODE
# applies the file as it is. Call it as a plain command: in a condition or a
# && list, set -e would not stop it at a failure.
change() {
    candidate=$users
    if [ -n "$1" ]; then
        candidate=$users.new
        # Not left from before: the new file gets its mode from the umask
        { rm -f "$candidate" && (umask 077 && parse "$1" "$users" "$users" >"$candidate"); } ||
            die "cannot write $candidate: /etc/sftpserver is mounted read-only or not owned by root"
        parse check "$candidate" "" || exit 1
    fi
    [ "$1" != add ] || prepare_home "$SFTP_TARGET" "${SFTP_NEW_UID:-$SFTP_UID}"
    render "$candidate"
    [ -z "$1" ] || mv "$candidate" "$users" ||
        die "cannot replace $users: mount the folder /etc/sftpserver instead of the file"
    activate
}

# Ends the sessions of $SFTP_TARGET, waiting up to 5 s. Without the KILL
# capability root cannot signal a user's processes, so what it fails to signal
# is signalled through su, as the user itself: adding KILL to the Compose file
# would fail for everyone who keeps an old one.
end_sessions() {
    # The title sshd gives its processes; dots are the only special characters
    pattern="^sshd-session: $(printf '%s' "$SFTP_TARGET" | sed 's/[.]/[.]/g')([ @]|\$)"
    tries=0
    while pids=$(pgrep -f "$pattern"); do
        [ "$tries" -lt 50 ] || return 1
        others=
        for pid in $pids; do
            kill "$pid" 2>/dev/null || others="$others $pid"
        done
        # Fails for a process that has ended meanwhile; the next look decides
        [ -z "$others" ] || su -s /bin/sh -c "kill $others" "$SFTP_TARGET" 2>/dev/null || true
        sleep 0.1
        tries=$((tries + 1))
    done
}

stop_sessions_or_exit() {
    end_sessions || {
        echo "sftp-user: $SFTP_TARGET is disabled, but its sessions did not end" >&2
        exit 3
    }
}

# Sets state to enabled or disabled, or fails for an unknown user
require_user() {
    state=$(parse state "$users" "$users")
    [ -n "$state" ] || die "there is no user $SFTP_TARGET"
}

disable_user() {
    if [ "$state" = enabled ]; then
        change disable
    else
        change ""
    fi
}

refuse_variables_user() {
    [ -z "${CARPENTER_SFTP_PASSWORD-}" ] || [ "$SFTP_TARGET" != "${CARPENTER_SFTP_USER:-carpenter}" ] ||
        die "$SFTP_TARGET gets its password from CARPENTER_SFTP_PASSWORD; change or unset that variable"
}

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
    homes=$(parse homes "$users" "$users")
    while read -r name user_uid; do
        [ -z "$name" ] || prepare_home "$name" "$user_uid"
    done <<EOF
$homes
EOF
    change ""
    ;;
add)
    SFTP_NEW_UID=${4-}
    hash_password
    lock
    # Assigned first: inside [ ] a failing parser would read as "no such user"
    state=$(parse state "$users" "$users")
    [ -z "$state" ] || die "user $SFTP_TARGET exists already"
    change add
    ;;
password)
    refuse_variables_user
    hash_password
    lock
    require_user
    change password
    ;;
disable)
    lock
    require_user
    disable_user
    stop_sessions_or_exit
    ;;
enable)
    lock
    require_user
    if [ "$state" = disabled ]; then
        change enable
    else
        change ""
    fi
    ;;
remove)
    refuse_variables_user
    lock
    require_user
    # Disabled first: no new session starts, su still finds the user, and a
    # failure leaves a user that is still listed
    disable_user
    stop_sessions_or_exit
    change delete
    echo "Removed $SFTP_TARGET. Its files are still in /home/$SFTP_TARGET/data."
    ;;
esac
