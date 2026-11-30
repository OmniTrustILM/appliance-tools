#!/bin/bash
#
# ilm-collect-support-info.sh
#
# Collects diagnostic information from an ILM appliance into one archive
# to be sent to support. Read-only: besides the archive it writes, it
# changes nothing on the system.
#
# It is shipped in ilm-appliance-tools since 2.20.0, but it depends on
# nothing else from that package, so the file alone can be copied to any
# appliance from 2.17.0 on and run there. The czertainly layout of
# appliances up to 2.16.0 is understood as well, including boxes that are
# half migrated or manually tweaked.
#
# Run as root:   ilm-collect-support-info.sh
#
# Result: /root/ilm-support-info-<host>-<timestamp>.tar.gz
#
# Passwords, secrets, tokens and keys are masked before anything is
# written into the archive, see "redaction" below. Private key files are
# never read at all.

# Deliberately no `set -e`: the state of the box is unknown and every
# probe is expected to be allowed to fail. Failures are recorded in the
# archive instead of aborting the collection.
set -u
umask 077

usage() {
    cat <<'EOF'
Usage: ilm-collect-support-info.sh [-o DIR] [--no-pod-logs]

Collects diagnostic information about this ILM appliance into
DIR/ilm-support-info-<host>-<timestamp>.tar.gz, to be sent to support.
Has to be run as root. Changes nothing on the system.

  -o, --output-dir DIR  where to write the archive, default /root. When
                        started through sudo, the archive is handed over
                        to the user who did so, e.g. -o /home/ilm
      --no-pod-logs     leave out the current logs of the ILM pods; logs
                        of containers that restarted are always included
  -h, --help            this text

Passwords, secrets, tokens and keys found in configuration files and in
command outputs are masked, private key files are not read at all. Logs
are included as they are, apart from that masking - have a look into
the archive before sending it if in doubt.
EOF
}

OUTDIR="/root"
POD_LOGS=1
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage; exit 0 ;;
        -o|--output-dir)
            [ $# -ge 2 ] || { echo "$1 needs a directory" >&2; exit 2; }
            OUTDIR="$2"; shift ;;
        --no-pod-logs)
            POD_LOGS=0 ;;
        *)
            echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    echo "This script must be run as root." >&2
    exit 1
fi
if ! OUTDIR=$(cd "$OUTDIR" 2>/dev/null && pwd); then
    echo "output directory does not exist" >&2
    exit 1
fi

SELF=$(readlink -f "$0" 2>/dev/null || echo "$0")
HOST=$(hostname -s 2>/dev/null || echo unknown)
TS=$(date +%Y%m%d-%H%M%S)
NAME="ilm-support-info-${HOST}-${TS}"
DIR="${OUTDIR}/${NAME}"
TARBALL="${OUTDIR}/${NAME}.tar.gz"

# scratch space outside of the archive: stderr of the probes, split
# certificates and the list of secret values for the final scrub
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ilm-support-info.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
trap 'rm -rf "$DIR"; exit 130' INT TERM
SECRETS="$WORK/secrets"
: > "$SECRETS"

mkdir -p "$DIR" || { echo "cannot create $DIR" >&2; exit 1; }
ERRLOG="$DIR/00-errors.txt"
: > "$ERRLOG"

# psql is run as postgres, which cannot enter /root
cd /

# kubectl/helm live outside the default root PATH on the appliance
export PATH="$PATH:/var/lib/rancher/rke2/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
[ -f /etc/rancher/rke2/rke2.yaml ] && export KUBECONFIG=/etc/rancher/rke2/rke2.yaml

# No probe may block the collection: a box that needs support is likely
# to have an API server or a database which does not answer.
TIMEOUT=60

log() { echo "== $*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }
# note <outfile> <text> - a remark instead of a probe, e.g. about
# something that is not there and is not expected to be
note() { { echo "### $2"; echo; } >> "$DIR/$1"; }

############################################################
# redaction
############################################################
# Everything written into the archive passes this filter:
#   - private key blocks
#   - user:password@ in URLs (proxy settings)
#   - the value of anything that looks like "key: value", "key=value" or
#     "key": "value" with password, secret, token or access/api key in
#     the name of the key. Keys without a value on the line (a YAML
#     block) and plain switches are left alone.
#   - both values of "password 'old' => 'new'", which is how ilm-tui
#     logs a changed setting
# It errs on the side of masking too much.
SENSITIVE='password|passwd|secret|token|access_?key|api_?key'
cat > "$WORK/redact.sed" <<EOF
/-----BEGIN [A-Z ]*PRIVATE KEY-----/,/-----END [A-Z ]*PRIVATE KEY-----/c\\
***REDACTED PRIVATE KEY BLOCK***
s#([A-Za-z][A-Za-z0-9+.-]*://)[^/@:[:space:]"']+:[^/@[:space:]"']+@#\\1***REDACTED***@#g
s/(($SENSITIVE)[A-Za-z0-9_]*[[:space:]]+)'[^']*'([[:space:]]*=>[[:space:]]*)'[^']*'/\\1'***REDACTED***'\\3'***REDACTED***'/I
/NOPASSWD:/ b
/(^|[[:space:],;{("'?&-])[A-Za-z0-9_.]*($SENSITIVE)[A-Za-z0-9_.]*["']?[[:space:]]*[:=][[:space:]]*["']?(true|false|null|~|\\{\\}|\\[\\]|[|>][+-]?)?["']?,?[[:space:]]*\$/I b
s/((^|[[:space:],;{("'?&-])[A-Za-z0-9_.]*($SENSITIVE)[A-Za-z0-9_.]*["']?[[:space:]]*[:=][[:space:]]*).*\$/\\1***REDACTED***/I
EOF
redact() { sed -E -f "$WORK/redact.sed"; }

# The values masked in the configuration files are remembered as well,
# and at the very end every other occurrence of them is scrubbed from
# the archive - a log that prints a password seldom does it behind a
# key the filter above would recognise. Stricter than the filter: only keys
# which end in one of the words below, so that the name of a kubernetes
# secret or a switch is not taken for a secret value.
cat > "$WORK/remember.sed" <<'EOF'
s/^[[:space:]]*-?[[:space:]]*["']?[A-Za-z0-9_.-]*(password|passwd|secret_?key|access_?key|client_?secret|token)["']?[[:space:]]*[:=][[:space:]]*(.*)$/\2/Ip
EOF
# The value as a YAML parser sees it: a quoted one without its quotes and
# escapes (ilm-tui writes '...' with a doubled ', the generated helm values
# hold "..." with \" and \\), a bare one without its trailing comment.
cat > "$WORK/unquote.sed" <<'EOF'
s/^!unsafe[[:space:]]+//
/^'/{
s/^'(([^']|'')*)'.*$/\1/
s/''/'/g
b
}
/^"/{
s/^"(([^"\\]|\\.)*)".*$/\1/
s/\\(["\\])/\1/g
b
}
s/[[:space:]]+#.*$//
s/[[:space:]]*,?[[:space:]]*$//
EOF
remember_secrets() {
    [ -r "$1" ] || return 0
    {
        sed -nE -f "$WORK/remember.sed" "$1" | sed -E -f "$WORK/unquote.sed"
        grep -oE "://[^/@:[:space:]\"']+:[^/@[:space:]\"']+@" "$1" \
            | sed -E 's#^://[^:]+:(.*)@$#\1#'
    } 2>/dev/null \
        | grep -vE '^(.{0,7}|.*\{\{.*|<.*>|.*\*\*\*REDACTED\*\*\*.*)$' >> "$SECRETS"
}

# _run <record errors: 1|0> <outfile> <command string> [timeout]
# Appends the command, its output and its exit code to <outfile>; never
# fails the script.
_run() {
    local record="$1" out="$DIR/$2" cmd="$3" t="${4:-$TIMEOUT}"
    local err="$WORK/stderr" rc
    {
        echo "############################################################"
        echo "### \$ $cmd"
        echo "############################################################"
    } >> "$out"
    timeout -k 5 "$t" bash -c "$cmd" 2> "$err" < /dev/null | redact >> "$out"
    rc=${PIPESTATUS[0]}
    [ -s "$err" ] && redact < "$err" | sed 's/^/STDERR: /' >> "$out"
    if [ "$rc" -eq 124 ]; then
        echo "### TIMED OUT after ${t}s" >> "$out"
    fi
    if [ "$rc" -ne 0 ] && [ "$record" -eq 1 ]; then
        {
            echo "[$2] $cmd (exit code $rc)"
            redact < "$err" | sed 's/^/    /'
        } >> "$ERRLOG"
    fi
    { echo "### exit code: $rc"; echo; } >> "$out"
    return "$rc"
}
# run - a probe that is expected to work, its failure goes to 00-errors.txt
run() { _run 1 "$@"; }
# try - a probe that may fail for a good reason (nothing found by grep,
# a feature this version does not have), the failure is only visible in
# its output
try() { _run 0 "$@"; }

# save_log <dest relative to $DIR> <command string> - like run, but the
# output is the whole file
save_log() {
    local dst="$DIR/$1" cmd="$2" rc
    mkdir -p "$(dirname "$dst")"
    timeout -k 5 "$TIMEOUT" bash -c "$cmd" 2> "$WORK/stderr" < /dev/null | redact > "$dst"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ]; then
        {
            echo "[$1] $cmd (exit code $rc)"
            redact < "$WORK/stderr" | sed 's/^/    /'
        } >> "$ERRLOG"
    fi
    return "$rc"
}

# copy_redacted <source file> <dest relative to $DIR> - the copy is
# noted in the current section file $F
copy_redacted() {
    local src="$1" dst="$DIR/$2"
    if [ ! -e "$src" ]; then
        note "$F" "$src: NOT PRESENT"
        return 1
    fi
    if [ ! -r "$src" ]; then
        note "$F" "$src: NOT READABLE"
        echo "[$F] $src is not readable" >> "$ERRLOG"
        return 1
    fi
    mkdir -p "$(dirname "$dst")"
    remember_secrets "$src"
    redact < "$src" > "$dst"
    note "$F" "$src: copied as $2"
}

# yaml_get <file> <key> - crude scalar lookup: last "key: value" line,
# good enough for the flat vars files the appliance uses.
yaml_get() {
    [ -r "$1" ] || return 1
    grep -E "^[[:space:]]*$2:" "$1" 2>/dev/null | tail -1 \
        | sed -E "s/^[[:space:]]*$2:[[:space:]]*//; s/^!unsafe[[:space:]]+//; s/[\"']//g; s/[[:space:]]*(#.*)?$//"
}

# pkg_version <package> - empty unless the package is really installed;
# dpkg-query exits 0 with an empty version for packages it merely knows
# about (Conflicts/Replaces bookkeeping), so test the output, not the rc
pkg_version() {
    dpkg-query -W -f'${db:Status-Status} ${Version}' "$1" 2>/dev/null \
        | sed -n 's/^installed //p'
}

# host_procs <user> - processes of the user which run on the host.
# Containers share the PID namespace of the host, so ps -u lists what
# runs with the same uid inside of the pods too, command line arguments
# and all. They always have a mount namespace of their own though.
host_procs() {
    local uid hostns pid
    uid=$(id -u "$1" 2>/dev/null) || { echo "no user $1"; return 0; }
    hostns=$(readlink /proc/1/ns/mnt)
    for pid in $(pgrep -U "$uid" 2>/dev/null); do
        [ "$(readlink "/proc/$pid/ns/mnt" 2>/dev/null)" = "$hostns" ] || continue
        printf '%7s %s\n' "$pid" "$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
    done
}
export -f host_procs

log "Collecting into $DIR"

############################################################
# what kind of appliance is this
############################################################
ILM_TOOLS=$(pkg_version ilm-appliance-tools)
CZ_TOOLS=$(pkg_version czertainly-appliance-tools)

# the ansible directories which exist, the ilm one first
ADIRS=()
for adir in /etc/ilm-ansible /etc/czertainly-ansible; do
    [ -d "$adir" ] && ADIRS+=("$adir")
done

HAS_ILM=0
{ [ -n "$ILM_TOOLS" ] || [ -d /etc/ilm-ansible ] || getent passwd ilm >/dev/null; } && HAS_ILM=1
# What only an appliance <= 2.16.0 has. The czertainly-* commands and
# /etc/czertainly_appliance_version do not count, 2.17.0 and later keep
# them as symlinks.
CZ_TRACES=""
[ -n "$CZ_TOOLS" ] && CZ_TRACES="$CZ_TRACES package"
[ -d /etc/czertainly-ansible ] && CZ_TRACES="$CZ_TRACES /etc/czertainly-ansible"
getent passwd czertainly >/dev/null && CZ_TRACES="$CZ_TRACES user"
[ -e /etc/sudoers.d/czertainly ] && CZ_TRACES="$CZ_TRACES sudoers"
[ -d /home/czertainly ] && CZ_TRACES="$CZ_TRACES /home/czertainly"

# Is there a cluster to talk to? Asked once, with a short timeout,
# instead of letting every kubectl probe run into its own.
K8S=0
if [ -x /usr/local/bin/rke2 ]; then
    # kubectl is unpacked by the first start of rke2-server
    K8S_WHY="kubectl not found, RKE2 is installed but was never started"
else
    K8S_WHY="RKE2 is not installed"
fi
if have kubectl; then
    if K8S_WHY=$(timeout -k 5 20 kubectl get --raw /version 2>&1 >/dev/null); then
        K8S=1
    else
        K8S_WHY="kubernetes API does not answer: $K8S_WHY"
        echo "[kubernetes] $K8S_WHY" >> "$ERRLOG"
    fi
fi
kc() { timeout -k 5 30 kubectl "$@"; }

# the namespaces ILM can be in: ilm since 2.17.0, czertainly before
NSLIST=()
if [ "$K8S" -eq 1 ]; then
    for ns in ilm czertainly; do
        kc get ns "$ns" >/dev/null 2>&1 && NSLIST+=("$ns")
    done
    [[ " ${NSLIST[*]} " == *" czertainly "* ]] && CZ_TRACES="$CZ_TRACES namespace"
fi

if [ "$HAS_ILM" -eq 1 ] && [ -n "$CZ_TRACES" ]; then
    LAYOUT="mixed - ilm with czertainly leftovers:$CZ_TRACES"
elif [ "$HAS_ILM" -eq 1 ]; then
    LAYOUT="ilm"
elif [ -n "$CZ_TRACES" ]; then
    LAYOUT="czertainly (appliance <= 2.16.0)"
else
    LAYOUT="none - not an ILM appliance?"
fi

HELM_MAJOR=""
have helm && HELM_MAJOR=$(timeout -k 5 20 helm version --short 2>/dev/null | sed -nE 's/^v?([0-9]+)\..*/\1/p')
# "helm list" of Helm 3 hides releases in a failed or pending state
# unless asked, Helm 4 shows everything and no longer knows the option
HELM_ALL=""
[ "$HELM_MAJOR" = "3" ] && HELM_ALL="-a"

############################################################
# 01 - versions and identity
############################################################
log "01 versions"
F=01-versions.txt
try $F "ls -la /etc/appliance_version /etc/czertainly_appliance_version"
try $F "cat /etc/appliance_version || cat /etc/czertainly_appliance_version"
if have ilm-versions; then
    try $F "ilm-versions --detailed"
elif have czertainly-versions; then
    try $F "czertainly-versions --detailed"
else
    note $F "neither ilm-versions nor czertainly-versions found"
fi
try $F "dpkg -l | grep -E 'appliance-tools|postgresql|helm|ansible|python3-kubernetes|jq|dialog'"
run $F "apt-cache policy ilm-appliance-tools czertainly-appliance-tools"
run $F "cat /etc/os-release"
run $F "uname -a"
try $F "hostnamectl"
try $F "hostname -f"
run $F "uptime"

############################################################
# 02 - layout: czertainly (<=2.16) vs ilm (>=2.17), or both
############################################################
log "02 layout"
F=02-layout.txt
note $F "layout: $LAYOUT"
try $F "ls -la /etc/ilm-ansible /etc/czertainly-ansible"
try $F "getent passwd ilm czertainly"
try $F "getent group ilm czertainly"
run $F "ls -la /home/ /home/*/"
run $F "ls -la /etc/sudoers.d/"
for f in /etc/sudoers.d/ilm /etc/sudoers.d/czertainly; do
    [ -e "$f" ] && run $F "cat $f"
done
try $F "ls -la /usr/bin/ilm-* /usr/bin/czertainly-*"
try $F "loginctl list-users"
try $F "ls -la /var/lib/systemd/linger/"
for u in ilm czertainly; do
    getent passwd "$u" >/dev/null && run $F "host_procs $u"
done

############################################################
# 03 - manual tweak detection
############################################################
log "03 manual tweaks (debsums, dpkg -V, apt history)"
F=03-tweaks.txt
for p in ilm-appliance-tools czertainly-appliance-tools; do
    if [ -z "$(pkg_version $p)" ]; then
        note $F "$p: not installed"
        continue
    fi
    # the appliance does not ship debsums, dpkg -V tells the same
    have debsums && try $F "debsums -as $p"
    try $F "dpkg -V $p"
done
run $F "dpkg-statoverride --list"
try $F "find /etc -name '*.dpkg-*' -o -name '*.ucf-*'"
mkdir -p "$DIR/03-apt-history"
cp -a /var/log/apt/history.log* "$DIR/03-apt-history/" 2>>"$ERRLOG"
try $F "ls -la /var/log/apt/"

############################################################
# 04 - configuration (both ansible dirs, redacted)
############################################################
log "04 configuration"
F=04-config.txt
[ ${#ADIRS[@]} -eq 0 ] && note $F "neither /etc/ilm-ansible nor /etc/czertainly-ansible exists"
for adir in "${ADIRS[@]}"; do
    short=$(basename "$adir")
    run $F "ls -laR $adir"
    # *.yml.dpkg-dist and friends too: what the package would have
    # installed, next to what is in use
    for v in "$adir"/vars/*.yml "$adir"/vars/*.yml.*; do
        [ -e "$v" ] || continue
        base=$(basename "$v")
        case "$base" in
            keycloak.yml*|cbom.yml*)
                # generated credentials - only note presence and perms
                remember_secrets "$v"
                {
                    echo "### $v: PRESENT (content withheld, generated credentials)"
                    ls -la "$v"
                    echo
                } >> "$DIR/$F"
                ;;
            *)
                copy_redacted "$v" "04-config/$short/vars/$base"
                ;;
        esac
    done
done
# values the user adds on top of the ones the playbook generates
for u in ilm czertainly; do
    [ -d "/home/$u" ] || continue
    for f in values.custom.yaml czertainly-values.custom.yaml pkcs11-values.custom.yaml; do
        [ -e "/home/$u/$f" ] && copy_redacted "/home/$u/$f" "04-config/home-$u/$f"
    done
done
# what the playbook generated for the last installation. Never
# docker-secret.yaml and ingress-tls.yaml, those are secrets as a whole.
if [ -d /root/install ]; then
    run $F "ls -la /root/install/"
    for f in /root/install/*.yaml; do
        [ -e "$f" ] || continue
        case "$(basename "$f")" in
            docker-secret.yaml|ingress-tls.yaml)
                note $F "$f: PRESENT (content withheld, kubernetes secret)" ;;
            *)
                copy_redacted "$f" "04-config/root-install/$(basename "$f")" ;;
        esac
    done
else
    note $F "/root/install: NOT PRESENT (the installation never ran)"
fi

############################################################
# 05 - certificates (trusted CAs, ingress cert; never keys)
############################################################
log "05 certificates"
F=05-certs.txt
# show_certs <PEM file> <label> - describes every certificate in the file
show_certs() {
    local file="$1" label="$2" c
    if [ ! -r "$file" ]; then
        note $F "$label: NOT PRESENT OR NOT READABLE"
        return
    fi
    echo "### $label" >> "$DIR/$F"
    # split a PEM bundle and describe each certificate in it
    awk -v out="$WORK/cert-" '
        /-----BEGIN CERTIFICATE-----/ {n++; f=out n ".pem"}
        f {print > f}
        /-----END CERTIFICATE-----/ {close(f); f=""}' "$file"
    for c in "$WORK"/cert-*.pem; do
        [ -e "$c" ] || { echo "no certificate found in it" >> "$DIR/$F"; continue; }
        openssl x509 -in "$c" -noout -subject -issuer -dates -fingerprint -sha256 \
            >> "$DIR/$F" 2>>"$ERRLOG"
        # complains when there is none, which is no error
        openssl x509 -in "$c" -noout -ext subjectAltName >> "$DIR/$F" 2>/dev/null
        openssl x509 -in "$c" -noout -checkend 0 >/dev/null 2>&1 \
            || echo "*** EXPIRED ***" >> "$DIR/$F"
        echo "---" >> "$DIR/$F"
        rm -f "$c"
    done
    echo >> "$DIR/$F"
}
CERTS_FOUND=0
for adir in "${ADIRS[@]}"; do
    tca=$(yaml_get "$adir/vars/trustedCA.yml" trustedCA_file)
    [ -n "${tca:-}" ] && { show_certs "$tca" "trustedCA_file from $adir: $tca"; CERTS_FOUND=1; }
    icf=$(yaml_get "$adir/vars/ingress.yml" certificate_file)
    [ -n "${icf:-}" ] && { show_certs "$icf" "ingress certificate_file from $adir: $icf"; CERTS_FOUND=1; }
done
[ "$CERTS_FOUND" -eq 0 ] && note $F "no trustedCA_file/certificate_file configured in the vars"
# What the ingress really serves. Only tls.crt is asked for, the key
# next to it never leaves the cluster.
for ns in "${NSLIST[@]}"; do
    for s in $(kc -n "$ns" get secret --field-selector type=kubernetes.io/tls -o name 2>>"$ERRLOG"); do
        kc -n "$ns" get "$s" -o 'jsonpath={.data.tls\.crt}' 2>>"$ERRLOG" \
            | base64 -d > "$WORK/tls.crt" 2>>"$ERRLOG"
        show_certs "$WORK/tls.crt" "kubernetes $ns/$s (tls.crt)"
        rm -f "$WORK/tls.crt"
    done
done

############################################################
# 06 - apt repositories
############################################################
log "06 apt"
F=06-apt.txt
try $F "cat /etc/apt/sources.list"
try $F "head -100 /etc/apt/sources.list.d/*"
try $F "head -50 /etc/apt/preferences.d/*"
try $F "cat /etc/apt/apt.conf.d/80proxy"
try $F "ls -la /etc/apt/trusted.gpg.d/ /usr/share/keyrings/"
run $F "apt-mark showhold"
run $F "apt-get -s dist-upgrade" 180

############################################################
# 07 - database
############################################################
log "07 database"
F=07-database.txt
PSQL="runuser -u postgres -- psql"
DBNAME=""
if have pg_lsclusters; then
    run $F "pg_lsclusters"
    try $F "dpkg -l 'postgresql*' | grep ^ii"
    try $F "grep -rE '^[[:space:]]*(listen_addresses|max_connections|log_statement|shared_buffers)' /etc/postgresql/*/main/"
    try $F "ls -la /etc/postgresql/*/main/conf.d/"
    for f in /var/lib/postgresql/*/main/postgresql.auto.conf; do
        [ -e "$f" ] && try $F "grep -vE '^[[:space:]]*(#|\$)' $f"
    done
    run $F "$PSQL -c 'select version()'"
    run $F "$PSQL -c '\\l+'"
    run $F "$PSQL -c '\\du'"
    try $F "$PSQL -c '\\drds'"
    run $F "$PSQL -c \"select name, setting, source from pg_settings where name in ('max_connections','log_statement','shared_buffers','listen_addresses')\""
    run $F "$PSQL -c 'select datname, usename, state, count(*) from pg_stat_activity group by 1,2,3 order by 1,2,3'"

    # figure out which database ILM uses
    for adir in "${ADIRS[@]}"; do
        d=$(yaml_get "$adir/vars/database.yml" database)
        [ -n "${d:-}" ] && DBNAME="$d" && break
    done
    DBLIST=$(timeout -k 5 20 $PSQL -lqtA 2>/dev/null | cut -d'|' -f1)
    if [ -z "$DBNAME" ] || ! echo "$DBLIST" | grep -qx "$DBNAME"; then
        [ -n "$DBNAME" ] && note $F "database $DBNAME from database.yml does not exist"
        DBNAME=""
        for cand in ilmdb czertainlydb; do
            echo "$DBLIST" | grep -qx "$cand" && { DBNAME="$cand"; break; }
        done
    fi
    note $F "detected ILM database: ${DBNAME:-NOT FOUND}"
    if [ -n "$DBNAME" ]; then
        run $F "$PSQL -d $DBNAME -c '\\dn+'"
        run $F "$PSQL -d $DBNAME -c \"select schemaname, count(*) as tables, pg_size_pretty(sum(pg_total_relation_size(quote_ident(schemaname)||'.'||quote_ident(tablename)))::bigint) as size from pg_tables where schemaname not in ('pg_catalog','information_schema') group by 1 order by 1\""
        # Flyway migration state of core
        try $F "$PSQL -d $DBNAME -c 'select count(*) as migrations, max(installed_rank) as last_rank, bool_or(not success) as any_failed from core.core_schema_history'"
        try $F "$PSQL -d $DBNAME -c 'select installed_rank, version, description, installed_on, success from core.core_schema_history order by installed_rank desc limit 10'"
        try $F "$PSQL -d $DBNAME -c 'select installed_rank, version, description, installed_on, success from core.core_schema_history where not success'"
    fi
    try $F "du -sh /var/lib/postgresql/*/main /var/log/postgresql"
else
    note $F "PostgreSQL is not installed (pg_lsclusters not found)"
fi

############################################################
# 08 - kubernetes / RKE2 / helm
############################################################
log "08 kubernetes"
F=08-kubernetes.txt
if [ -x /usr/local/bin/rke2 ]; then
    run $F "/usr/local/bin/rke2 --version"
    try $F "systemctl status rke2-server --no-pager -l"
    try $F "cat /etc/rancher/rke2/config.yaml"
    try $F "cat /etc/default/rke2-server"
    try $F "ls -la /var/lib/rancher/rke2/server/manifests/"
else
    note $F "RKE2 is not installed (/usr/local/bin/rke2 not found)"
fi
if [ "$K8S" -eq 1 ]; then
    try $F "kubectl get --raw '/readyz?verbose'"
    run $F "kubectl get nodes -o wide"
    run $F "kubectl describe nodes"
    try $F "kubectl top nodes"
    run $F "kubectl get ns"
    run $F "kubectl get pods -A -o wide"
    try $F "kubectl top pods -A --sort-by=memory"
    for ns in "${NSLIST[@]}"; do
        run $F "kubectl get pods -n $ns -o jsonpath='{range .items[*]}{.metadata.name}{\"\\n\"}{range .spec.initContainers[*]}  init: {.image}{\"\\n\"}{end}{range .spec.containers[*]}  cont: {.image}{\"\\n\"}{end}{end}'"
        run $F "kubectl -n $ns get deploy,sts,ds,job,svc -o wide"
        run $F "kubectl -n $ns get cm,secret"
        # pool_mode and limits of pg-bouncer; its configmap carries no
        # credentials, and the filter is there in case it ever does
        try $F "kubectl -n $ns get cm pg-bouncer-configmap -o yaml"
    done
    run $F "kubectl get events -A --sort-by=.lastTimestamp | tail -n 200"
    run $F "kubectl get ingress -A"
    try $F "kubectl get ingressclass"
    try $F "kubectl get ds,deploy -n kube-system | grep -Ei 'traefik|nginx'"
    try $F "kubectl get pods -n ingress-nginx"
    # traefik, appliance >= 2.19.0
    try $F "kubectl get ingressroute,middleware,tlsoption -A"
    try $F "kubectl get helmchartconfig -A -o yaml"
    try $F "kubectl get certificate,issuer,clusterissuer -A"
    run $F "kubectl get sc,pv,pvc -A"

    # the full story of every pod that is not healthy
    kc get pods -A --no-headers 2>>"$ERRLOG" \
        | awk '{split($3, r, "/")} $4 != "Completed" && ($4 != "Running" || r[1] != r[2]) {print $1, $2}' \
        | head -n 30 > "$WORK/unhealthy"
    while read -r ns pod; do
        save_log "08-describe/$ns-$pod.txt" "kubectl -n $ns describe pod $pod"
    done < "$WORK/unhealthy"
else
    note $F "no kubernetes probes: $K8S_WHY"
fi

F=08-helm.txt
if have helm; then
    run $F "helm version"
    try $F "helm plugin list"
    if [ "$K8S" -eq 1 ]; then
        run $F "helm list -A $HELM_ALL"
        for ns in "${NSLIST[@]}"; do
            for rel in $(timeout -k 5 30 helm -n "$ns" list -q $HELM_ALL 2>>"$ERRLOG"); do
                run $F "helm -n $ns history $rel --max 10"
                if timeout -k 5 30 helm -n "$ns" get values "$rel" > "$WORK/values" 2>>"$ERRLOG"; then
                    remember_secrets "$WORK/values"
                    redact < "$WORK/values" > "$DIR/08-helm-values-$ns-$rel.yaml"
                fi
                rm -f "$WORK/values"
            done
        done
    fi
else
    note $F "helm is not installed"
fi

############################################################
# 09 - keycloak realm (CZERTAINLY or ILM, renamed by 2.18.0)
############################################################
log "09 keycloak"
F=09-keycloak.txt
if [ -n "$DBNAME" ]; then
    try $F "$PSQL -d $DBNAME -c 'select name, enabled from keycloak.realm'"
else
    note $F "ILM database not found, cannot query the keycloak realm"
fi

############################################################
# 10 - system resources and network
############################################################
log "10 system"
F=10-system.txt
run $F "df -h"
run $F "df -i"
try $F "du -xsh /var/log /var/log/postgresql /var/log/pods /var/lib/rancher /var/lib/ilm/cbom-repo /opt/local-path-provisioner"
run $F "free -m"
run $F "nproc"
run $F "cat /proc/loadavg"
run $F "ps -eo pid,user,rss,pcpu,comm --sort=-rss | head -n 20"
try $F "timedatectl"
try $F "timedatectl timesync-status"
try $F "systemctl --failed --no-pager"
try $F "systemctl status postgresql ssh systemd-timesyncd --no-pager -l"
run $F "ip a"
run $F "ip r"
run $F "cat /etc/resolv.conf"
run $F "cat /etc/hosts"
try $F "cat /etc/network/interfaces.d/eth0"
try $F "cat /etc/profile.d/proxy.sh"
remember_secrets /etc/profile.d/proxy.sh
remember_secrets /etc/default/rke2-server

############################################################
# 11 - logs
############################################################
log "11 logs"
mkdir -p "$DIR/11-logs"
[ -r /var/log/ansible.log ] && save_log 11-logs/ansible.log.tail "tail -n 2000 /var/log/ansible.log"
save_log 11-logs/kernel-warnings.journal "journalctl -k -p warning -n 300 --no-pager"
save_log 11-logs/errors-7days.journal "journalctl -p err --since '-7 days' -n 500 --no-pager"
# ilm-tui logs through logger, which tags the lines with the user name
save_log 11-logs/tui.journal "journalctl -t ilm -t czertainly -n 500 --no-pager"
for f in /var/log/syslog /var/log/messages; do
    [ -r "$f" ] && save_log "11-logs/tui-$(basename "$f").tail" "grep -E 'ilm-tui|czertainly-tui' $f | tail -n 200; true"
done
if [ -x /usr/local/bin/rke2 ]; then
    save_log 11-logs/rke2-server.journal "journalctl -u rke2-server -n 500 --no-pager"
    for f in /var/lib/rancher/rke2/agent/logs/kubelet.log /var/lib/rancher/rke2/agent/containerd/containerd.log; do
        [ -r "$f" ] && save_log "11-logs/$(basename "$f").tail" "tail -n 300 $f"
    done
fi
if have pg_lsclusters; then
    save_log 11-logs/postgresql.journal "journalctl -u 'postgresql*' -n 200 --no-pager"
    for f in /var/log/postgresql/*.log; do
        [ -r "$f" ] && save_log "11-logs/$(basename "$f").tail" "tail -n 300 $f"
    done
fi
for ns in "${NSLIST[@]}"; do
    # what a container said before it was restarted
    kc get pods -n "$ns" --no-headers 2>>"$ERRLOG" | awk '$4 > 0 {print $1, $4}' > "$WORK/restarted"
    while read -r pod restarts; do
        echo "pod $pod restarts=$restarts" >> "$DIR/11-logs/restarted-pods-$ns.txt"
        for c in $(kc -n "$ns" get pod "$pod" \
                -o 'jsonpath={range .status.initContainerStatuses[?(@.restartCount>0)]}{.name}{"\n"}{end}{range .status.containerStatuses[?(@.restartCount>0)]}{.name}{"\n"}{end}' 2>>"$ERRLOG"); do
            save_log "11-logs/previous-$ns-$pod-$c.log" \
                "kubectl -n $ns logs $pod -c $c --previous --tail=300 --timestamps"
        done
    done < "$WORK/restarted"
    [ "$POD_LOGS" -eq 1 ] || continue
    for pod in $(kc -n "$ns" get pods -o name 2>>"$ERRLOG"); do
        save_log "11-logs/current-$ns-${pod#pod/}.log" \
            "kubectl -n $ns logs $pod --all-containers --prefix --tail=300 --timestamps"
    done
done

############################################################
# 00 - summary
############################################################
log "00 summary"
SUM="$DIR/00-summary.txt"
summary() { printf '%-28s %s\n' "$1" "$2" >> "$SUM"; }

APPL_VER=$(cat /etc/appliance_version 2>/dev/null || cat /etc/czertainly_appliance_version 2>/dev/null || echo "?")
RKE2V=$(/usr/local/bin/rke2 --version 2>/dev/null | awk '/^rke2 version/{print $3; exit}')
SUITE=$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-?} (${VERSION_ID:-?})")
PGV=$(pg_lsclusters -h 2>/dev/null | awk '{print $1 "/" $2 " " $4}' | paste -sd, -)
RELEASES=""
INGRESS=""
UNHEALTHY=""
if [ "$K8S" -eq 1 ]; then
    for ns in "${NSLIST[@]}"; do
        # NAME NAMESPACE REVISION UPDATED STATUS CHART APP-VERSION, tab separated
        RELEASES="$RELEASES$(timeout -k 5 30 helm -n "$ns" list $HELM_ALL 2>/dev/null \
            | awk -F'\t' 'NR > 1 {gsub(/ +/, "", $5); gsub(/ +/, "", $6); printf "%s(%s) ", $6, $5}')"
    done
    KSYS=$(kc get ds,deploy -n kube-system 2>/dev/null)
    echo "$KSYS" | grep -qi traefik && INGRESS="traefik"
    echo "$KSYS" | grep -qi nginx && INGRESS="${INGRESS:+$INGRESS+}rke2-nginx"
    kc get ns ingress-nginx >/dev/null 2>&1 && INGRESS="${INGRESS:+$INGRESS+}standalone-nginx"
    [ -z "$INGRESS" ] && INGRESS="none detected"
    UNHEALTHY="$(wc -l < "$WORK/unhealthy") of $(kc get pods -A --no-headers 2>/dev/null | wc -l)"
fi
ILM_CONF_VER=$(yaml_get /etc/ilm-ansible/vars/ilm.yml version)
CZ_CONF_VER=$(yaml_get /etc/czertainly-ansible/vars/czertainly.yml version)
REGISTRY=""
DBUSER=""
DBCONF=""
for adir in "${ADIRS[@]}"; do
    [ -z "$REGISTRY" ] && REGISTRY=$(yaml_get "$adir/vars/docker.yml" server)
    [ -z "$DBUSER" ] && DBUSER=$(yaml_get "$adir/vars/database.yml" username)
    [ -z "$DBCONF" ] && DBCONF=$(yaml_get "$adir/vars/database.yml" database)
done
REALM=""
MIGR_FAILED=""
if [ -n "$DBNAME" ]; then
    REALM=$(timeout -k 5 20 $PSQL -d "$DBNAME" -tAc 'select name from keycloak.realm' 2>/dev/null | paste -sd' ' -)
    MIGR_FAILED=$(timeout -k 5 20 $PSQL -d "$DBNAME" -tAc 'select count(*) from core.core_schema_history where not success' 2>/dev/null)
fi
ROOTFS=$(df -P / 2>/dev/null | awk 'NR == 2 {print $5 " used, " int($4 / 1024 / 1024) "G free"}')
CLOCK=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
tweak_count() {
    if [ -z "$(pkg_version "$1")" ]; then
        echo "package not installed"
    else
        echo "$(dpkg -V "$1" 2>/dev/null | grep -c .) files - see 03-tweaks.txt"
    fi
}
if [ -n "$ILM_TOOLS" ] && [ "$(dpkg -S "$SELF" 2>/dev/null | cut -d: -f1)" = "ilm-appliance-tools" ]; then
    PRODUCER="ilm-appliance-tools $ILM_TOOLS"
else
    PRODUCER="standalone copy"
fi
grep -q 'ilm-collect-support-info' "$SELF" 2>/dev/null \
    && PRODUCER="$PRODUCER, sha256 $(sha256sum "$SELF" | cut -c1-16)"

{
    echo "ILM support info - $HOST - $(date -R)"
    echo "ilm-collect-support-info.sh ($PRODUCER)"
    echo "======================================================"
} >> "$SUM"
summary "layout:"                    "$LAYOUT"
summary "appliance base version:"    "$APPL_VER"
summary "ilm-appliance-tools:"       "${ILM_TOOLS:-not installed}"
summary "czertainly-appl.-tools:"    "${CZ_TOOLS:-not installed}"
summary "OS suite:"                  "$SUITE"
summary "configured ilm.version:"    "${ILM_CONF_VER:-n/a}"
summary "configured czertainly.ver:" "${CZ_CONF_VER:-n/a}"
summary "RKE2:"                      "${RKE2V:-not installed}"
summary "kubernetes API:"            "$([ "$K8S" -eq 1 ] && echo answers || echo "$K8S_WHY")"
summary "helm:"                      "$(have helm && echo "v${HELM_MAJOR:-?}" || echo "not installed")"
summary "helm releases:"             "${RELEASES:-none found}"
summary "pods not healthy:"          "${UNHEALTHY:-n/a}"
summary "ingress:"                   "${INGRESS:-n/a}"
summary "registry:"                  "${REGISTRY:-n/a}"
summary "PostgreSQL cluster:"        "${PGV:-none found}"
summary "configured DB / user:"      "${DBCONF:-?} / ${DBUSER:-?}"
summary "ILM database found:"        "${DBNAME:-no}"
summary "failed DB migrations:"      "${MIGR_FAILED:-n/a}"
summary "keycloak realm(s):"         "${REALM:-unknown}"
summary "root filesystem:"           "${ROOTFS:-?}"
summary "clock synchronized:"        "${CLOCK:-unknown}"
summary "changed files (ilm pkg):"   "$(tweak_count ilm-appliance-tools)"
summary "changed files (cz pkg):"    "$(tweak_count czertainly-appliance-tools)"

############################################################
# final scrub and pack
############################################################
# Whatever was masked in a configuration file must not show up anywhere
# else either. Longest first, one secret may contain another.
log "scrubbing"
sort -u "$SECRETS" | awk '{print length($0) "\t" $0}' | sort -rn | cut -f2- > "$WORK/secrets.sorted"
mv "$WORK/secrets.sorted" "$SECRETS"
SCRUBBED=0
if [ -s "$SECRETS" ]; then
    while IFS= read -r -d '' f; do
        # compressed apt history and the like
        grep -Iq . "$f" 2>/dev/null || continue
        hits=$(LC_ALL=C awk -v sf="$SECRETS" '
            BEGIN { while ((getline s < sf) > 0) if (length(s) >= 8) sec[++n] = s }
            {
                line = $0
                for (i = 1; i <= n; i++)
                    while ((p = index(line, sec[i])) > 0) {
                        line = substr(line, 1, p - 1) "***SCRUBBED***" substr(line, p + length(sec[i]))
                        hits++
                    }
                print line
            }
            END { print hits + 0 > "/dev/stderr" }' "$f" 2>&1 > "$WORK/scrubbed")
        if [ "${hits:-0}" -gt 0 ] 2>/dev/null; then
            cat "$WORK/scrubbed" > "$f"
            SCRUBBED=$((SCRUBBED + hits))
            echo "$hits in ${f#"$DIR"/}" >> "$WORK/scrub.report"
        fi
    done < <(find "$DIR" -type f -print0)
fi
ERRORS=$(grep -c '^\[' "$ERRLOG" 2>/dev/null)
{
    echo
    echo "Secrets found outside of their configuration and scrubbed: $SCRUBBED"
    [ -s "$WORK/scrub.report" ] && sed 's/^/    /' "$WORK/scrub.report"
    echo "Errors during collection: ${ERRORS:-0} (see 00-errors.txt)"
} >> "$SUM"

if ! tar -C "$OUTDIR" -czf "$TARBALL" "$NAME"; then
    echo "cannot create $TARBALL, the collected files were left in $DIR" >&2
    exit 1
fi
rm -rf "$DIR"
# Started through sudo: hand the archive to whoever did that, they are
# the one who has to get it off the appliance.
if [ -n "${SUDO_UID:-}" ] && [ "${SUDO_UID}" != "0" ]; then
    chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$TARBALL"
fi

echo
echo "Done. Please send this file to support:"
echo "    $TARBALL"
echo
echo "Passwords, secrets, tokens and keys were masked and private key"
echo "files were not read. The archive does contain configuration, host"
echo "names, addresses and logs of this appliance - have a look into it"
echo "before sending if in doubt."
