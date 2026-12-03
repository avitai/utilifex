#!/usr/bin/env bash
#
# Purpose: audit sshd_config against a hardening allow-list
# Tags: ssh, sshd, hardening, audit, security
# Deps-Required:
# Deps-Optional: sshd ssh-keygen
# OS: linux
# Status: released
#
# Description:
#   Read-only auditor for /etc/ssh/sshd_config (or --config PATH).
#   Where sshd is installed, every value judged is one sshd itself
#   prints: the global settings from `sshd -G -f FILE`, compiled-in
#   defaults included, and for each Match block the settings `sshd -T
#   -f FILE -C SPEC` prints for a connection that block matches (a
#   throwaway host key from ssh-keygen lets -T run unprivileged). SPEC
#   is taken from the block's criteria when each is a plain user, host,
#   address, local address, local port or routing domain; a block whose
#   criteria name a group, a pattern or a negation is not judged unless
#   --connection gives a connection for it. Compares against an
#   allow-list:
#
#     KexAlgorithms       sntrup761x25519-sha512 (post-quantum hybrid),
#                         curve25519-sha256,
#                         diffie-hellman-group{16,18}-sha512
#     Ciphers             chacha20-poly1305@openssh.com,
#                         aes256-gcm@openssh.com, aes256-ctr,
#                         aes128-gcm@openssh.com, aes128-ctr
#     MACs                hmac-sha2-256-etm@openssh.com,
#                         hmac-sha2-512-etm@openssh.com,
#                         umac-128-etm@openssh.com (ETM == encrypt-
#                         then-MAC; safer than MAC-then-encrypt)
#     HostKeyAlgorithms   ssh-ed25519, rsa-sha2-512, rsa-sha2-256
#                         (NOT ssh-rsa with SHA-1)
#
#   Plus policy-grade settings (documented default in brackets):
#     PermitRootLogin           must be 'no' or 'prohibit-password'
#                               (its alias 'without-password') [prohibit-password]
#     PasswordAuthentication    must be 'no' [yes]
#     KbdInteractiveAuthentication  must be 'no' [yes] (ChallengeResponseAuthentication
#                               is its deprecated alias)
#     X11Forwarding             must be 'no' [no]
#     PermitEmptyPasswords      must be 'no' [no]
#     Protocol                  must NOT contain '1' (SSHv1)
#
#   sshd prints every keyword, so an answer from sshd (-G, or -T for a
#   connection) that lacks a keyword this script judges is one it could
#   not read: the keyword is named and not judged (exit 2), never given
#   its documented default.
#
#   Without sshd, or with --no-sshd, the file is read by this script's
#   own reader, and the output says so. It is not sshd: a line it cannot
#   read with certainty (a quoted keyword, a line ending in a
#   backslash, a keyword sshd_config(5) of OpenSSH 9.6 does not list) is
#   named and not judged (exit 2), and an algorithm list left to sshd's
#   compiled-in default, or written relative to it (+, -, ^), cannot be
#   judged from the file.
#
#   This script does not modify the config; it only reports findings
#   and emits a schema-v1 JSON report.
#
# Examples:
#   sshd-config-auditor.sh
#   sshd-config-auditor.sh --config /etc/ssh/sshd_config \
#       --json-report=/var/log/sshd-audit.json
#   sshd-config-auditor.sh --connection user=deploy,addr=10.0.0.5
#   sshd-config-auditor.sh --config ./sshd_config --no-sshd
#
set -Eeuo pipefail

# The script's own directory and name by parameter expansion: no command runs before the
# library loads, so a system without coreutils on PATH meets the library's own message.
SCRIPT_DIR=.
[[ ${BASH_SOURCE[0]} != */* ]] || SCRIPT_DIR="${BASH_SOURCE[0]%/*}/"
[[ $SCRIPT_DIR == /* ]] || SCRIPT_DIR="./$SCRIPT_DIR"
SCRIPT_DIR="$(cd -- "$SCRIPT_DIR" && pwd)"
SCRIPT_NAME="${0##*/}"
SCRIPT_NAME="${SCRIPT_NAME%.sh}"

LIB_BASH="${UTILIFEX_LIB_BASH:-}"
if [[ -z $LIB_BASH ]]; then
  d="$SCRIPT_DIR"
  while [[ -n $d && $d != "/" ]]; do
    if [[ -d "$d/lib/bash" ]]; then
      LIB_BASH="$d/lib/bash"
      break
    fi
    d="${d%/*}"
  done
fi
[[ -d $LIB_BASH ]] || {
  printf '[ERROR] cannot locate lib/bash/; set UTILIFEX_LIB_BASH\n' >&2
  exit 2
}

# shellcheck source=/dev/null
. "$LIB_BASH/portable.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/log.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/traps.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/dryrun.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/json.sh"
# shellcheck source=/dev/null
. "$LIB_BASH/args.sh"

CONFIG_PATH="/etc/ssh/sshd_config"
USE_SSHD=1
WORK=""
N_WEAK=0
N_UNJUDGED=0
KW=""
ARGS=()
UNCLOSED=0
UNCERTAIN=""
CONNECTIONS=()
HOST_KEY=""
# The label of each connection sshd -T was asked about (connection_settings).
MATCH_WHERES=()

# The keywords sshd_config(5) of OpenSSH 9.6 lists, in lower case, plus Protocol and
# ChallengeResponseAuthentication, which sshd 9.6 still reads (the first as deprecated, the
# second as KbdInteractiveAuthentication's alias). The file reader refuses any other.
readonly KNOWN_KEYWORDS=" acceptenv addressfamily allowagentforwarding allowgroups
allowstreamlocalforwarding allowtcpforwarding allowusers authenticationmethods
authorizedkeyscommand authorizedkeyscommanduser authorizedkeysfile authorizedprincipalscommand
authorizedprincipalscommanduser authorizedprincipalsfile banner casignaturealgorithms
challengeresponseauthentication channeltimeout chrootdirectory ciphers clientalivecountmax
clientaliveinterval compression debianbanner denygroups denyusers disableforwarding
exposeauthinfo fingerprinthash forcecommand gatewayports gssapiauthentication
gssapicleanupcredentials gssapikexalgorithms gssapikeyexchange gssapistorecredentialsonrekey
gssapistrictacceptorcheck hostbasedacceptedalgorithms hostbasedauthentication
hostbasedusesnamefrompacketonly hostcertificate hostkey hostkeyagent hostkeyalgorithms
ignorerhosts ignoreuserknownhosts include ipqos kbdinteractiveauthentication
kerberosauthentication kerberosgetafstoken kerberosorlocalpasswd kerberosticketcleanup
kexalgorithms listenaddress logingracetime loglevel logverbose macs match maxauthtries
maxsessions maxstartups modulifile passwordauthentication permitemptypasswords permitlisten
permitopen permitrootlogin permittty permittunnel permituserenvironment permituserrc
persourcemaxstartups persourcenetblocksize pidfile port printlastlog printmotd protocol
pubkeyacceptedalgorithms pubkeyauthentication pubkeyauthoptions rekeylimit requiredrsasize
revokedkeys securitykeyprovider setenv streamlocalbindmask streamlocalbindunlink strictmodes
subsystem syslogfacility tcpkeepalive trustedusercakeys unusedconnectiontimeout usedns usepam
versionaddendum x11displayoffset x11forwarding x11uselocalhost xauthlocation "

# Allow-lists. Consumed via the `local -n` name-ref
# in `audit_algorithms`: shellcheck doesn't trace that path.
# shellcheck disable=SC2034
ALLOWED_KEX=(
  "sntrup761x25519-sha512"
  "sntrup761x25519-sha512@openssh.com"
  "curve25519-sha256"
  "curve25519-sha256@libssh.org"
  "diffie-hellman-group16-sha512"
  "diffie-hellman-group18-sha512"
  "diffie-hellman-group-exchange-sha256"
)
# shellcheck disable=SC2034 # read through a name reference in audit_algorithms
ALLOWED_CIPHER=(
  "chacha20-poly1305@openssh.com"
  "aes256-gcm@openssh.com"
  "aes128-gcm@openssh.com"
  "aes256-ctr"
  "aes192-ctr"
  "aes128-ctr"
)
# shellcheck disable=SC2034 # read through a name reference in audit_algorithms
ALLOWED_MAC=(
  "hmac-sha2-256-etm@openssh.com"
  "hmac-sha2-512-etm@openssh.com"
  "umac-128-etm@openssh.com"
)
# shellcheck disable=SC2034 # read through a name reference in audit_algorithms
ALLOWED_HOSTKEY=(
  "ssh-ed25519"
  "ssh-ed25519-cert-v01@openssh.com"
  "rsa-sha2-512"
  "rsa-sha2-512-cert-v01@openssh.com"
  "rsa-sha2-256"
  "rsa-sha2-256-cert-v01@openssh.com"
  "ecdsa-sha2-nistp256"
  "ecdsa-sha2-nistp384"
  "ecdsa-sha2-nistp521"
)

# shellcheck disable=SC2317 # called by args_parse_common (lib/bash/args.sh) for --help
# shellcheck disable=SC2329 # args_parse_common calls usage for -h and --help
usage() {
  cat <<USAGE
$SCRIPT_NAME: audit sshd_config against a hardening allow-list.

Usage:
  $SCRIPT_NAME [--config PATH] [--connection SPEC]... [--no-sshd] [OPTIONS]

Options:
  --config PATH       sshd_config to read (default: /etc/ssh/sshd_config).
  --connection SPEC   Also judge the settings sshd applies to this connection,
                      given as sshd -C takes it: user=,host=,addr=,laddr=,
                      lport=,rdomain= pairs, comma-separated. Repeatable.
                      Needs sshd.
  --no-sshd           Read the file with this script's own reader, even where
                      sshd is installed.

Universal options:
  -h, --help, --version, -n / --dry-run, --json-report=PATH, --log-level=LEVEL

Notes:
  Read-only. Reports each weak Kex/Cipher/MAC/HostKeyAlgorithm,
  plus policy-grade settings (PermitRootLogin, PasswordAuthentication,
  KbdInteractiveAuthentication, X11Forwarding, PermitEmptyPasswords,
  Protocol), globally and in Match blocks.

  Where sshd is installed every value judged is one sshd prints: the
  global settings from sshd -G -f FILE (sshd -T on an sshd without -G),
  compiled-in defaults included; for each Match block, the settings
  sshd -T -f FILE -C SPEC prints for a connection the block matches.
  sshd prints every keyword: an answer that lacks one this script judges
  is named and not judged (exit 2), never given its documented default.
  SPEC comes from the block's criteria when each names one plain user,
  host, address, local address, local port or routing domain; a block
  naming a group, a pattern or a negation is not judged (exit 2) unless
  a --connection SPEC is given for it. A throwaway host key, made with
  ssh-keygen, lets sshd -T run without root.

  Without sshd, and with --no-sshd, the file is read by this script's
  own reader, and the output says so. The first value of a keyword wins,
  Include files are read in place, "Keyword=value", double-quoted values
  and a trailing '#' comment are read, and an unset policy keyword is
  judged by its documented default (PasswordAuthentication and
  KbdInteractiveAuthentication default to yes). A line it cannot read
  with certainty (a quoted keyword, a line ending in a backslash, a
  keyword sshd_config(5) of OpenSSH 9.6 does not list) is named and not
  judged. An algorithm list left to sshd's compiled-in default, or
  written relative to it (+, -, ^), cannot be judged from the file.

Exit status:
  0  nothing weak
  1  a weak setting is in force
  2  the configuration could not be read, sshd refused it, or a setting
     could not be judged
USAGE
}

# The options that take their value as the next word: args_parse_common never reads that
# value as a universal flag.
args_value_options --config --connection

parse_local_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --config)
        require_value "$@"
        CONFIG_PATH="$2"
        shift 2
        ;;
      --config=*)
        CONFIG_PATH="${1#*=}"
        shift
        ;;
      --connection)
        require_value "$@"
        CONNECTIONS+=("$2")
        shift 2
        ;;
      --connection=*)
        CONNECTIONS+=("${1#*=}")
        shift
        ;;
      --no-sshd)
        USE_SSHD=0
        shift
        ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  [[ -n $CONFIG_PATH ]] || die "option --config: empty path"
}

# glob_sorted PATTERN: the paths PATTERN matches, one per line, in C-locale
# lexical order; nothing when it matches nothing.
glob_sorted() {
  (
    shopt -s nullglob
    LC_ALL=C
    IFS=
    # shellcheck disable=SC2206 # the pattern is meant to be globbed
    local matches=($1)
    printf '%s\n' "${matches[@]+"${matches[@]}"}"
  )
}

# tokenize TEXT: split TEXT into ARGS as sshd does: whitespace separates arguments,
# double quotes enclose one with spaces, and an unquoted argument that starts with '#'
# begins a comment that runs to the end of the line. Sets UNCLOSED to 1 for an unclosed
# quote.
tokenize() {
  local text="$1" token="" ch i in_token=0 quoted=0
  ARGS=()
  for ((i = 0; i < ${#text}; i++)); do
    ch="${text:i:1}"
    if ((quoted)); then
      if [[ $ch == '"' ]]; then
        quoted=0
      else
        token+="$ch"
      fi
      continue
    fi
    case "$ch" in
      '"')
        quoted=1
        in_token=1
        ;;
      [[:space:]])
        if ((in_token)); then
          ARGS+=("$token")
          token=""
          in_token=0
        fi
        ;;
      '#')
        ((in_token)) || break
        token+="$ch"
        ;;
      *)
        token+="$ch"
        in_token=1
        ;;
    esac
  done
  UNCLOSED="$quoted"
  if ((in_token)); then
    ARGS+=("$token")
  fi
}

# split_setting LINE: set KW (lower case: keywords are case-insensitive) and ARGS from
# one configuration line; KW is empty for a blank or comment line. A keyword and its
# arguments are separated by whitespace or by one '=' with optional whitespace, as
# ssh_config(5) states and OpenSSH 9.6's sshd -G reads. Sets UNCLOSED as tokenize does, and
# UNCERTAIN to why the file reader cannot be sure it reads the line as sshd does (a quoted
# keyword, a trailing backslash, a keyword sshd_config(5) does not list), else empty.
split_setting() {
  local line="$1" rest
  KW=""
  ARGS=()
  UNCLOSED=0
  UNCERTAIN=""
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [[ -n $line && $line != \#* ]] || return 0
  [[ $line != *\\ ]] || UNCERTAIN="the line ends in a backslash"
  if [[ $line == \"* ]]; then
    tokenize "$line"
    KW="${ARGS[0]:-}"
    KW="${KW,,}"
    ARGS=("${ARGS[@]:1}")
    UNCERTAIN="the keyword is quoted"
    return 0
  fi
  KW="${line%%[[:space:]=]*}"
  rest="${line:${#KW}}"
  rest="${rest#"${rest%%[![:space:]]*}"}"
  [[ $rest != =* ]] || rest="${rest#=}"
  KW="${KW,,}"
  [[ -n $UNCERTAIN || $KNOWN_KEYWORDS == *[[:space:]]"$KW"[[:space:]]* ]] ||
    UNCERTAIN="sshd_config(5) of OpenSSH 9.6 does not list the keyword"
  tokenize "$rest"
}

# config_settings FILE SCOPE DEPTH MODE: read FILE as the file reader does. MODE "file":
# print each setting as "SCOPE<TAB>keyword<TAB>first argument<TAB>where", SCOPE "global" or
# "match" and where the Match line that opened the block, and report each line it cannot
# read with certainty as not judged. MODE "sshd": print only each Match line, as
# "matchline<TAB>FILE:LINE<TAB>criteria" (sshd reads the settings). sshd_config(5): Include
# names files that "will be expanded and processed in lexical order" and "Files without
# absolute paths are assumed to be in /etc/ssh"; a Match block lasts "until either another
# Match line or the end of the file".
config_settings() {
  local file="$1" scope="$2" depth="$3" mode="$4" where=""
  local line number=0 pattern included matches
  local -a patterns
  ((depth <= 16)) || fail "Include nesting deeper than 16 levels at $file"
  [[ -f $file && -r $file ]] || fail "config not readable: $file"
  while IFS= read -r line || [[ -n $line ]]; do
    number=$((number + 1))
    split_setting "$line"
    ((UNCLOSED == 0)) || fail "$file: line $number: unclosed quote"
    [[ -n $KW ]] || continue
    if [[ $mode == file && -n $UNCERTAIN ]]; then
      unjudged "$file:$number not judged without sshd ($UNCERTAIN): $line"
      continue
    fi
    case "$KW" in
      match)
        scope="match"
        where="the Match block at $file:$number"
        [[ $mode == file ]] || printf 'matchline\t%s\t%s\n' "$where" "${ARGS[*]}"
        ;;
      include)
        patterns=("${ARGS[@]+"${ARGS[@]}"}")
        for pattern in "${patterns[@]+"${patterns[@]}"}"; do
          [[ $pattern == /* ]] || pattern="/etc/ssh/$pattern"
          matches="$(glob_sorted "$pattern")"
          while IFS= read -r included; do
            [[ -z $included ]] || config_settings "$included" "$scope" $((depth + 1)) "$mode"
          done <<<"$matches"
        done
        ;;
      *) [[ $mode != file ]] || printf '%s\t%s\t%s\t%s\n' "$scope" "$KW" "${ARGS[0]:-}" "$where" ;;
    esac
  done <"$file"
}

# run_sshd OUT ARG...: run sshd ARG... on the config into OUT; fail with sshd's message when
# it refuses.
run_sshd() {
  local out="$1" rc=0 message
  shift
  sshd "$@" </dev/null >"$out" 2>"$WORK/sshd.err" || rc=$?
  if ((rc != 0)); then
    message="$(<"$WORK/sshd.err")"
    fail "sshd could not read $CONFIG_PATH (status $rc): ${message##*$'\n'}"
  fi
}

# sshd_lines FILE SCOPE WHERE: sshd's "keyword value" lines in FILE as settings lines.
sshd_lines() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    split_setting "$line"
    ((UNCLOSED == 0)) || fail "sshd printed an unclosed quote: $line"
    [[ -z $KW ]] || printf '%s\t%s\t%s\t%s\n' "$2" "$KW" "${ARGS[0]:-}" "$3"
  done <"$1"
}

# host_key: a throwaway host key for sshd -T, which loads the host keys (sshd(8): -T
# includes "the additional testing performed by the -t flag", the "sanity of the keys"), so
# it runs without root. Sets HOST_KEY, or leaves it empty when ssh-keygen is missing or
# fails.
host_key() {
  [[ -z $HOST_KEY && ! -e $WORK/hostkey ]] || return 0
  have ssh-keygen || return 0
  local rc=0
  ssh-keygen -q -t ed25519 -N '' -C utilifex-audit -f "$WORK/hostkey" </dev/null \
    >"$WORK/keygen.err" 2>&1 || rc=$?
  ((rc != 0)) || HOST_KEY="$WORK/hostkey"
}

# sshd_settings OUT: the global settings sshd itself derives from the config, in OUT.
# sshd(8): -G "Parse and print configuration file ... output the effective configuration to
# stdout and then exit"; -T does the same with the testing of -t, so it is the fallback for
# an sshd that predates -G.
sshd_settings() {
  local out="$1" rc=0 message
  sshd -G -f "$CONFIG_PATH" </dev/null >"$WORK/effective" 2>"$WORK/sshd.err" || rc=$?
  if ((rc != 0)); then
    message="$(<"$WORK/sshd.err")"
    [[ $message == *option*G* ]] ||
      fail "sshd could not read $CONFIG_PATH (status $rc): ${message##*$'\n'}"
    host_key
    [[ -n $HOST_KEY ]] || fail "sshd has no -G, and -T needs a host key: ssh-keygen could not make one"
    run_sshd "$WORK/effective" -T -f "$CONFIG_PATH" -h "$HOST_KEY"
  fi
  sshd_lines "$WORK/effective" global "" >"$out"
}

# match_spec CRITERIA...: print "spec SPEC", SPEC the sshd -C spec of a connection the
# Match criteria match, or "none REASON", REASON the criterion it cannot turn into one.
# sshd(8): -C takes "addr", "user", "host", "laddr", "lport" and "rdomain".
match_spec() {
  local -A spec=([user]="utilifex-audit" [host]="unmatched.invalid" [addr]="192.0.2.1")
  local kw value key out=""
  while (($# > 0)); do
    kw="${1,,}"
    shift
    [[ $kw != all ]] || continue
    value="${1:-}"
    (($# == 0)) || shift
    case "$kw" in
      user | host | rdomain) key="$kw" ;;
      address) key=addr ;;
      localaddress) key=laddr ;;
      localport) key=lport ;;
      *)
        printf 'none criterion %s' "$kw"
        return 0
        ;;
    esac
    [[ $key == addr || $key == laddr ]] && value="${value%/*}"
    if [[ ! $value =~ ^[A-Za-z0-9._:@-]+$ ]]; then
      printf 'none criterion %s %s (a pattern, a list or a negation)' "$kw" "$value"
      return 0
    fi
    spec[$key]="$value"
  done
  for key in "${!spec[@]}"; do
    out+="${out:+,}$key=${spec[$key]}"
  done
  printf 'spec %s' "$out"
}

# connection_settings SPEC WHERE: add the policy settings sshd -T prints for the connection
# SPEC to $WORK/settings, as "match" lines labelled WHERE.
connection_settings() {
  run_sshd "$WORK/connection" -T -f "$CONFIG_PATH" -h "$HOST_KEY" -C "$1"
  sshd_lines "$WORK/connection" match "$2" >>"$WORK/settings"
  MATCH_WHERES+=("$2")
}

# match_settings: sshd's settings for a connection each Match block matches, and for each
# --connection.
match_settings() {
  local kind where criteria spec spec_args
  config_settings "$CONFIG_PATH" global 0 sshd >"$WORK/matches"
  if [[ ! -s $WORK/matches && ${#CONNECTIONS[@]} -eq 0 ]]; then
    return 0
  fi
  host_key
  if [[ -z $HOST_KEY ]]; then
    unjudged "Match blocks and connections not judged: sshd -T needs a host key, and ssh-keygen could not make one"
    return 0
  fi
  while IFS=$'\t' read -r kind where criteria; do
    [[ $kind == matchline ]] || continue
    read -r -a spec_args <<<"$criteria"
    spec="$(match_spec "${spec_args[@]+"${spec_args[@]}"}")"
    if [[ $spec == spec\ * ]]; then
      spec="${spec#spec }"
      connection_settings "$spec" "$where (connection $spec)"
    else
      unjudged "${where^} not judged: no connection can be made from its ${spec#none } (--connection judges a connection you name, not this block)"
    fi
  done <"$WORK/matches"
  for spec in "${CONNECTIONS[@]+"${CONNECTIONS[@]}"}"; do
    connection_settings "$spec" "the connection $spec"
  done
}

# load_settings: write every setting judged to $WORK/settings.
load_settings() {
  if ((USE_SSHD)); then
    sshd_settings "$WORK/settings"
    match_settings
  else
    note "reading $CONFIG_PATH without sshd: values are this script's reading of the file, not sshd's"
    config_settings "$CONFIG_PATH" global 0 file >"$WORK/settings"
  fi
}

# config_get KEYWORD [ALIAS ...]: "=VALUE", VALUE the global value sshd uses, which is the
# first one obtained (sshd_config(5)). Prints nothing when the keyword is unset in the file, or
# when sshd printed no line for it, so a caller tells that from a set but empty value.
config_get() {
  local scope keyword value where name
  while IFS=$'\t' read -r scope keyword value where; do
    [[ $scope == "global" ]] || continue
    for name in "$@"; do
      if [[ $keyword == "${name,,}" ]]; then
        printf '=%s\n' "$value"
        return 0
      fi
    done
  done <"$WORK/settings"
}

# not_printed KEYWORD [WHERE]: count KEYWORD as not judged because sshd's answer has no line
# for it. sshd -G and sshd -T print every keyword, compiled-in defaults included, so an answer
# without one is output this script could not read; the documented default is never put in
# its place.
not_printed() {
  unjudged "$1 not judged${2:+ for $2}: sshd printed no ${1,,}"
}

# config_match_values KEYWORD [ALIAS ...]: "value<TAB>where" for each value set inside a
# Match block, or printed by sshd for a Match connection.
config_match_values() {
  local scope keyword value where name
  while IFS=$'\t' read -r scope keyword value where; do
    [[ $scope == "match" ]] || continue
    for name in "$@"; do
      if [[ $keyword == "${name,,}" ]]; then
        printf '%s\t%s\n' "$value" "$where"
      fi
    done
  done <"$WORK/settings"
}

# weak MESSAGE: count and report one weak setting.
weak() {
  N_WEAK=$((N_WEAK + 1))
  warn "WEAK $1"
  report_add_error "$1"
}

# unjudged MESSAGE: count and report one setting that could not be judged.
unjudged() {
  N_UNJUDGED=$((N_UNJUDGED + 1))
  record_error "$1"
}

# audit_algorithms KEYWORD ALLOW_VAR: check a comma-separated algorithm list.
audit_algorithms() {
  local key="$1" value item listed=1 allowed present=1
  local -n allow_list="$2"
  printf -v allowed ',%s' "${allow_list[@]}"
  allowed+=","
  value="$(config_get "$key")"
  [[ -n $value ]] || present=0
  value="${value#=}"
  if ((USE_SSHD && !present)); then
    not_printed "$key"
    return 0
  fi
  if [[ -z $value ]]; then
    unjudged "$key not judged: unset, so sshd's compiled-in default applies (run where sshd is installed, without --no-sshd)"
    return 0
  fi
  case "$value" in
    -*)
      unjudged "$key not judged: \"$value\" removes from sshd's compiled-in default"
      return 0
      ;;
    [+^]*)
      unjudged "$key not judged in full: \"$value\" adds to sshd's compiled-in default"
      value="${value:1}"
      ;;
  esac
  local -a items
  IFS=',' read -r -a items <<<"$value"
  for item in "${items[@]+"${items[@]}"}"; do
    [[ -n $item ]] || continue
    if [[ $allowed != *",$item,"* ]]; then
      weak "$key weak entry: $item"
      listed=0
    fi
  done
  ((listed == 0)) || note "OK   $key uses allow-listed values"
}

# audit_policy WANT DEFAULT KEYWORD [ALIAS ...]: WANT is a comma list of good values;
# DEFAULT is the value sshd_config(5) documents for an unset KEYWORD. A value in force for a
# Match block or connection is reported when it differs from the global one.
audit_policy() {
  local want="$1" default="$2" key="$3" cur suffix="" present=1
  shift 2
  cur="$(config_get "$@")"
  [[ -n $cur ]] || present=0
  cur="${cur#=}"
  cur="${cur,,}"
  if ((USE_SSHD && !present)); then
    not_printed "$key"
  else
    if [[ -z $cur ]]; then
      cur="$default"
      suffix=" (unset; the default)"
    fi
    if [[ ",$want," == *",$cur,"* ]]; then
      note "OK   $key=$cur$suffix"
    else
      weak "$key=$cur$suffix (expected one of: $want)"
    fi
  fi
  audit_match_policy "$want" "$cur" "$@"
}

# audit_match_policy WANT GLOBAL KEYWORD [ALIAS ...]: report each value in force for a Match
# block or connection that differs from GLOBAL and is not in WANT, and each connection sshd
# -T was asked about whose answer has no line for KEYWORD.
audit_match_policy() {
  local want="$1" cur="$2" key="$3" value where in_match
  local -A seen=()
  shift 2
  in_match="$(config_match_values "$@")"
  while IFS=$'\t' read -r value where; do
    [[ -n $value ]] || continue
    seen["x$where"]=1
    value="${value,,}"
    [[ $value != "$cur" ]] || continue
    [[ ",$want," == *",$value,"* ]] ||
      weak "$key=$value for ${where:-a Match block} (expected one of: $want)"
  done <<<"$in_match"
  for where in "${MATCH_WHERES[@]+"${MATCH_WHERES[@]}"}"; do
    [[ -n ${seen["x$where"]:-} ]] || not_printed "$key" "$where"
  done
}

# audit_protocol: Protocol must not include 1 (SSHv1).
audit_protocol() {
  local value
  # An absent Protocol is the normal state, not a value that could not be read: sshd_config(5)
  # of OpenSSH 9.6 no longer lists it and its sshd -G prints no protocol line.
  value="$(config_get Protocol)"
  value="${value#=}"
  [[ -z $value || $value != *1* ]] || weak "Protocol allows SSHv1 ($value)"
}

main() {
  args_parse_common "$@"
  parse_local_flags "${ARGS_REMAINING[@]+"${ARGS_REMAINING[@]}"}"

  trap_init
  log_init "$SCRIPT_NAME"
  report_init "$SCRIPT_NAME" "security"
  report_set_param config "$CONFIG_PATH"
  report_set_param dry_run "$DRY_RUN"

  dry_run_banner
  [[ -f $CONFIG_PATH && -r $CONFIG_PATH ]] || fail "config not readable: $CONFIG_PATH"
  [[ $CONFIG_PATH == /* ]] || CONFIG_PATH="./$CONFIG_PATH"
  if ((USE_SSHD)) && ! have sshd; then
    USE_SSHD=0
    note "sshd is not installed: reading the file without it"
  fi
  ((USE_SSHD || ${#CONNECTIONS[@]} == 0)) || fail "--connection needs sshd: it asks sshd -T for the connection's settings"
  report_set_param source "$( ((USE_SSHD)) && printf 'sshd' || printf 'file')"

  if would_run; then
    note "DRY-RUN: would audit $CONFIG_PATH"
    report_finalize "dry-run" 0
    [[ -z $JSON_REPORT_PATH ]] || report_emit "$JSON_REPORT_PATH"
    exit 0
  fi

  WORK="$(mktemp -d)"
  cleanup_push rm -rf -- "$WORK"
  load_settings

  audit_algorithms KexAlgorithms ALLOWED_KEX
  audit_algorithms Ciphers ALLOWED_CIPHER
  audit_algorithms MACs ALLOWED_MAC
  audit_algorithms HostKeyAlgorithms ALLOWED_HOSTKEY
  # sshd_config(5): "The default is prohibit-password", "yes", "yes", "no", "no".
  audit_policy "no,prohibit-password,without-password" prohibit-password PermitRootLogin
  audit_policy "no" yes PasswordAuthentication
  audit_policy "no" yes KbdInteractiveAuthentication ChallengeResponseAuthentication
  audit_policy "no" no PermitEmptyPasswords
  audit_policy "no" no X11Forwarding
  audit_protocol

  report_set_count errors "$N_WEAK"
  report_set_count unjudged "$N_UNJUDGED"
  local rc=0 status="success"
  if ((N_UNJUDGED > 0)); then
    rc=2
  elif ((N_WEAK > 0)); then
    rc=1
  fi
  ((rc == 0)) || status="failure"
  report_finalize "$status" "$rc"
  if [[ -n $JSON_REPORT_PATH ]]; then
    report_emit "$JSON_REPORT_PATH"
    note "wrote report to $JSON_REPORT_PATH"
  fi
  note "summary: weak=$N_WEAK not judged=$N_UNJUDGED"
  exit "$rc"
}

main "$@"
