#!/usr/bin/env bash
# Download, validate and install the CN address lists (nft) and CN domain list (dnsmasq).
# A list that looks wrong is rejected and the installed one stays in use.
# Settings: /etc/default/spaceship-update-lists
set -uo pipefail

CONFIG="${CONFIG:-/etc/default/spaceship-update-lists}"
# shellcheck source=/dev/null
[ ! -r "$CONFIG" ] || . "$CONFIG"

UPDATE_CIDRS="${UPDATE_CIDRS:-yes}"
UPDATE_DOMAINS="${UPDATE_DOMAINS:-no}"
# Space-separated mirrors, tried in order
# Official registry data. A mirror must also serve <url>.md5.
URLS_APNIC="${URLS_APNIC:-https://ftp.apnic.net/stats/apnic/delegated-apnic-latest https://ftp.ripe.net/pub/stats/apnic/delegated-apnic-latest}"
# Used in China but registered elsewhere, so not in the APNIC data. Default: Alibaba Cloud
# China, as announced by AS37963 on 2026-12-28. Set to "" to leave them out.
EXTRA_V4="${EXTRA_V4-8.128.4.0/22 8.128.32.0/19 8.128.64.0/19 8.128.96.0/20 8.129.0.0/16 8.130.0.0/15 8.132.0.0/14 8.136.0.0/13 8.144.0.0/14 8.148.0.0/19 8.148.36.0/22 8.148.41.0/24 8.148.43.0/24 8.148.64.0/18 8.148.128.0/17 8.149.0.0/16 8.150.0.0/19 8.150.32.0/21 8.150.64.0/23 8.152.0.0/13 8.160.0.0/15 8.162.0.0/17 8.163.0.0/16 8.164.0.0/14 8.168.0.0/14 8.176.0.0/17 8.176.128.0/19}"
EXTRA_V6="${EXTRA_V6-}"
URLS_DOMAINS="${URLS_DOMAINS:-https://raw.githubusercontent.com/felixonmars/dnsmasq-china-list/master/accelerated-domains.china.conf https://cdn.jsdelivr.net/gh/felixonmars/dnsmasq-china-list@master/accelerated-domains.china.conf}"
MIN_V4="${MIN_V4:-5000}"
MIN_V6="${MIN_V6:-1000}"
MIN_DOMAINS="${MIN_DOMAINS:-10000}"
DOMAIN_DNS="${DOMAIN_DNS:-223.5.5.5}"
CN_SETS="${CN_SETS:-/var/lib/spaceship/cn-sets.nft}"
DOMAINS_FILE="${DOMAINS_FILE:-/etc/dnsmasq.d/20-china-domains.conf}"
LIFECYCLE="${LIFECYCLE:-/usr/local/sbin/spaceship-tproxy.sh}"
DNSMASQ_APPLY="${DNSMASQ_APPLY:-/usr/local/sbin/spaceship-dnsmasq-apply.sh}"

log() { echo "update-lists: $*" >&2; }

exec 7> "${LOCK_LISTS:-/run/spaceship-update-lists.lock}" || exit 1
flock -n 7 || { log "another update is running"; exit 1; }
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT

# These lists end up in files that root loads, so every line must match exactly.
fetch() { # name minimum line-regex url... -> $work/name, without comments and blank lines
    local name="$1" min="$2" regex="$3" url count bad
    shift 3
    for url in "$@"; do
        if ! curl -fsSL --connect-timeout 10 --max-time 120 --retry 2 -o "$work/raw" "$url"; then
            log "$name: download failed: $url"
            continue
        fi
        tr -d '\r' < "$work/raw" | sed -E 's/[[:space:]]*#.*$//; s/[[:space:]]+$//; /^$/d' | LC_ALL=C sort -u > "$work/$name"
        count=$(wc -l < "$work/$name")
        bad=$(grep -vEc "$regex" "$work/$name")
        if [ "$bad" -gt 0 ]; then
            log "$name: rejected, $bad unexpected line(s): $url"
        elif [ "$count" -lt "$min" ]; then
            log "$name: rejected, $count entries, expected at least $min: $url"
        else
            log "$name: $count entries"
            return 0
        fi
    done
    return 1
}

fetch_apnic() { # url... -> $work/v4 and $work/v6
    local url want
    for url in "$@"; do
        # The file is 4 MB: allow a slow line, but give up on one that stalls
        if ! curl -fsSL --connect-timeout 10 --max-time 20 --retry 2 -o "$work/md5" "$url.md5" ||
            ! curl -fsSL --connect-timeout 10 --max-time 900 --speed-limit 2000 --speed-time 30 --retry 2 -o "$work/apnic" "$url"; then
            log "apnic: download failed: $url"
            continue
        fi
        want=$(grep -oE '[0-9a-f]{32}' "$work/md5" | tail -n 1)
        if [ "$(md5sum < "$work/apnic" | cut -d' ' -f1)" != "$want" ]; then
            log "apnic: rejected, checksum does not match: $url"
            continue
        fi
        parse_apnic && return 0
        log "apnic: rejected: $url"
    done
    return 1
}

# Record: apnic|CN|ipv4|<first address>|<number of addresses>|<date>|<status>
#         apnic|CN|ipv6|<prefix>|<prefix length>|<date>|<status>
parse_apnic() {
    local bad v4 v6
    grep -E '^apnic\|CN\|ipv[46]\|' "$work/apnic" | tr -d '\r' > "$work/cn"
    bad=$(grep -vEc '^apnic\|CN\|ipv(4\|([0-9]{1,3}\.){3}[0-9]{1,3}\|[0-9]{1,8}|6\|[23][0-9a-f]{3}:[0-9a-f:]*\|(1[6-9]|[2-9][0-9]|1[01][0-9]|12[0-8]))\|[0-9]*\|(allocated|assigned)(\|.*)?$' "$work/cn")
    if [ "$bad" -gt 0 ]; then log "apnic: $bad unexpected CN record(s)"; return 1; fi
    # Ranges, because a count need not be a power of two. Over 2^24 addresses (a /8) is an error.
    awk -F'|' '$3 == "ipv4" {
        split($4, o, "."); first = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]; last = first + $5 - 1
        if ($5 < 1 || $5 > 16777216 || last > 4294967295) exit 1
        printf "%s-%d.%d.%d.%d\n", $4, int(last / 16777216), int(last / 65536) % 256, int(last / 256) % 256, last % 256
    }' "$work/cn" > "$work/v4" || { log "apnic: impossible IPv4 range"; return 1; }
    awk -F'|' '$3 == "ipv6" { print $4 "/" $5 }' "$work/cn" > "$work/v6"
    v4=$(wc -l < "$work/v4")
    v6=$(wc -l < "$work/v6")
    log "apnic: $v4 IPv4 and $v6 IPv6 entries"
    [ "$v4" -ge "$MIN_V4" ] && [ "$v6" -ge "$MIN_V6" ]
}

update_cidrs() {
    local -a urls extra
    read -ra urls <<< "$URLS_APNIC"
    fetch_apnic "${urls[@]}" || return 1
    read -ra extra <<< "$EXTRA_V4"
    [ "${#extra[@]}" -eq 0 ] || printf '%s\n' "${extra[@]}" >> "$work/v4"
    read -ra extra <<< "$EXTRA_V6"
    [ "${#extra[@]}" -eq 0 ] || printf '%s\n' "${extra[@]}" >> "$work/v6"

    local new="$CN_SETS.new" old="$CN_SETS.old"
    mkdir -p "$(dirname "$CN_SETS")" || return 1
    {
        echo "# Written by spaceship-update-lists.sh. Do not edit."
        echo "define CN_V4 = {"; sed 's/$/,/' "$work/v4"; echo "}"
        echo "define CN_V6 = {"; sed 's/$/,/' "$work/v6"; echo "}"
    } > "$new" || return 1
    if cmp -s "$new" "$CN_SETS"; then
        rm -f "$new"
        log "address lists unchanged"
        return 0
    fi
    if ! nft -c -f - << EOF
include "$new"
table inet spaceship_list_check {
    set v4 { type ipv4_addr; flags interval; auto-merge; elements = \$CN_V4
    }
    set v6 { type ipv6_addr; flags interval; auto-merge; elements = \$CN_V6
    }
}
EOF
    then
        log "nft rejected the new address lists"
        rm -f "$new"
        return 1
    fi
    rm -f "$old"
    [ ! -e "$CN_SETS" ] || cp "$CN_SETS" "$old" || return 1
    mv "$new" "$CN_SETS" || return 1
    # Does nothing while the rules are not active
    if [ -x "$LIFECYCLE" ] && ! "$LIFECYCLE" reload; then
        log "reload failed, previous address lists restored"
        if [ -e "$old" ]; then mv "$old" "$CN_SETS"; fi
        return 1
    fi
    rm -f "$old"
    log "address lists installed"
}

update_domains() {
    local -a urls_domains
    read -ra urls_domains <<< "$URLS_DOMAINS"
    fetch domains "$MIN_DOMAINS" '^server=/[A-Za-z0-9._-]+/[0-9.]+$' "${urls_domains[@]}" || return 1
    {
        echo "# Written by spaceship-update-lists.sh. Do not edit."
        sed -E "s|/[0-9.]+\$|/$DOMAIN_DNS|" "$work/domains"
    } > "$work/domains.conf" || return 1
    "$DNSMASQ_APPLY" "$work/domains.conf" "$DOMAINS_FILE" || return 1
    log "domain list is current"
}

status=0
# One list failing must not hold back the other
if [ "$UPDATE_CIDRS" = yes ]; then update_cidrs || status=1; fi
if [ "$UPDATE_DOMAINS" = yes ]; then update_domains || status=1; fi
exit "$status"
