#!/bin/sh
set -eu
umask 077
TMPDIR_SYNC=$(mktemp -d)
trap 'rm -rf "$TMPDIR_SYNC"' EXIT
timeout() {
    [ "$2" = nslookup ] && [ "$5" = 223.5.5.5 ] || return 1
    echo 'Server: test'
    echo 'Address: 223.5.5.5#53'
    case "$4" in
        ok.test) echo 'Name: ok.test'; echo 'Address: 192.0.2.6'; return 0;;
    esac
    case "$caseid" in
        timeout) return 124;;
        blank) return 0;;
        nxdomain) echo NXDOMAIN; return 1;;
        servfail) echo SERVFAIL; return 0;;
    esac
    echo 'Non-authoritative answer:'
    if [ "$3" = -type=A ]; then
        case "$caseid" in
            private) echo 'Name: test';echo 'Address: 192.168.0.9';;
            bogus) echo 'Name: test';echo 'Address: 999.10.0.2';;
            alias) echo 'test canonical name = alias';;
            v4) echo 'Name: test';echo 'Address: 192.0.2.10';;
        esac
    else
        [ "$3" = -type=AAAA ] || return 1
        case "$caseid" in
            v6timeout) return 124;;
            nodata) return 0;;
        esac
        echo 'Name: test'
        case "$caseid" in
            full) echo 'Address: 2001:db8:0:0:0:0:0:2';;
            malformed) echo 'Address: 2001::1::2';;
            ulalocal) echo 'Address: fd00::1';;
            *) echo 'Address: 2001:db8::1';;
        esac
    fi
}
test_one() (
    TMPDIR_SYNC="$TMPDIR_SYNC/$caseid"
    mkdir -p "$TMPDIR_SYNC"
    : > "$TMPDIR_SYNC/all_v4.txt"
    [ "$caseid" = emptyset ] || echo ok.test > "$TMPDIR_SYNC/dom.txt"
    echo other.test >> "$TMPDIR_SYNC/dom.txt"
    batch=0
    idx=0
    while IFS= read -r dom; do
        [ -n "$dom" ] || continue
        idx=$((idx + 1))
        (
            # Query the address family this nft set actually stores. A clean
            # negative A answer requires positive AAAA confirmation before skip.
            a="$TMPDIR_SYNC/a.$idx"
            timeout 4 nslookup -type=A "$dom" 223.5.5.5 > "$a" 2>/dev/null || exit 1
            awk '
                /NXDOMAIN|SERVFAIL|REFUSED|FORMERR|[Tt]imed out|[Ss]erver failure|[Nn]o servers/ { bad=1 }
                /^Non-authoritative answer:|^Authoritative answers can be found/ { reply=1 }
                /^Name:/ { in_ans=1; next }
                in_ans && /^Address/ { saw=1 }
                in_ans && /^Address/ {
                    ip=$NF
                    if (ip !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
                    split(ip,o,".")
                    for (n=1;n<=4;n++) if (o[n]>255 || o[n] ~ /^0[0-9]/) next
                    if (o[1]==0 || o[1]==10 || o[1]==127 || o[1]>=224) next
                    if (o[1]==100 && o[2]>=64 && o[2]<=127) next
                    if (o[1]==169 && o[2]==254) next
                    if (o[1]==172 && o[2]>=16 && o[2]<=31) next
                    if (o[1]==192 && o[2]==168) next
                    if (o[1]==198 && (o[2]==18 || o[2]==19)) next
                    ok=1; print ip
                }
                END {
                    if (bad || (saw && !ok)) exit 1
                    if (!ok && (!reply || in_ans)) exit 1
                }
            ' "$a" > "$TMPDIR_SYNC/answer.$idx" || exit 1
            if [ -s "$TMPDIR_SYNC/answer.$idx" ]; then
                mv "$TMPDIR_SYNC/answer.$idx" "$TMPDIR_SYNC/r.$idx" || exit 1
            else
                v6="$TMPDIR_SYNC/aaaa.$idx"
                timeout 4 nslookup -type=AAAA "$dom" 223.5.5.5 > "$v6" 2>/dev/null || exit 1
                awk '
                    /NXDOMAIN|SERVFAIL|REFUSED|FORMERR|[Tt]imed out|[Ss]erver failure|[Nn]o servers/ { bad=1 }
                    /^Name:/ { in_ans=1; next }
                    in_ans && /^Address/ {
                        x=tolower($NF)
                        if (x !~ /^[23][0-9a-f][0-9a-f][0-9a-f]:/ || x ~ /[^0-9a-f:]|:::|::.*::|[^:]:$/) next
                        n=split(x,g,":"); count=0; invalid=0
                        for (j=1;j<=n;j++) {
                            if (!length(g[j])) continue
                            if (length(g[j])>4) invalid=1
                            count++
                        }
                        if (!invalid && (index(x,"::") ? count<8 : count==8)) valid=1
                    }
                    END { if (bad || !valid) exit 1 }
                ' "$v6" || exit 1
                : > "$TMPDIR_SYNC/v6only.$idx" || exit 1
            fi
        ) &
        batch=$((batch + 1))
        if [ "$batch" -ge 10 ]; then
            wait
            batch=0
        fi
    done < "$TMPDIR_SYNC/dom.txt"
    wait

    # A failed lookup must not silently evict peers from an otherwise valid set.
    local only6=0
    i=1
    while [ "$i" -le "$idx" ]; do
        if [ -s "$TMPDIR_SYNC/r.$i" ]; then
            cat "$TMPDIR_SYNC/r.$i" >> "$TMPDIR_SYNC/all_v4.txt" || return 1
        elif [ -f "$TMPDIR_SYNC/v6only.$i" ]; then
            only6=$((only6+1))
        else
            return 1
        fi
        i=$((i + 1))
    done
    sort -u "$TMPDIR_SYNC/all_v4.txt" > "$TMPDIR_SYNC/uniq_v4.txt" || return 1
    COUNT=$(awk 'NF {n++} END {print n+0}' "$TMPDIR_SYNC/uniq_v4.txt") || return 1
    [ "$COUNT" -gt 0 ] || return 1

    if [ "$caseid" = v4 ];then [ "$COUNT:$only6" = 2:0 ];else [ "$COUNT:$only6" = 1:1 ];fi
)
for caseid in compressed full alias v4 timeout blank nxdomain servfail private bogus v6timeout nodata malformed ulalocal emptyset; do
    rc=0
    test_one || rc=$?
    case "$caseid" in compressed|full|alias|v4) [ "$rc" = 0 ];; *) [ "$rc" != 0 ];; esac || { echo "FAIL $caseid";exit 1; }
    echo "ok $caseid"
done
