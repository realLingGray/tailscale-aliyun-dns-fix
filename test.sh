#!/usr/bin/env bash
# Offline, no sudo, no real iptables or systemd.
set -Eeuo pipefail
cd "$(dirname -- "$0")"
source ./install.sh
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/{in,out,expect,again,table,copy}; rmdir "$tmp"' EXIT

fixture() {
    printf '%s\n' "$2" > "$tmp/in"
    printf '%s\n' "$3" > "$tmp/expect"
    rewrite "$1" "$tmp/in" > "$tmp/out"
    diff -u "$tmp/expect" "$tmp/out"
    rewrite "$1" "$tmp/out" > "$tmp/again"
    cmp "$tmp/out" "$tmp/again"
}
old=http://mirrors.cloud.aliyuncs.com
new=https://mirrors.aliyun.com
fixture list "deb [arch=amd64] $old/ubuntu/ noble main # $old/ubuntu" \
    "deb [arch=amd64] $new/ubuntu/ noble main # $old/ubuntu"
fixture sources "URIs: https://mirrors.cloud.aliyuncs.com/debian
 $old/debian-security/
Suites: bookworm
Signed-By: /usr/share/keyrings/key.gpg" \
    "URIs: $new/debian
 $new/debian-security/
Suites: bookworm
Signed-By: /usr/share/keyrings/key.gpg"
fixture repo "baseurl = $old/alinux/3/os/" "baseurl = $new/alinux/3/os/"
for line in "# deb $old/ubuntu" "deb $old.example/ubuntu" "deb $old/private" "deb https://third.party/ubuntu"; do
    fixture list "$line" "$line"
done
echo "OK: repository formats, comments, idempotence"
mockipt() {
    local action=$1
    shift 2
    case $action in
        -C) grep -Fxq -- "$*" "$tmp/table" ;;
        -I) shift; echo "$*" >> "$tmp/table" ;;
        -D) grep -Fxv -- "$*" "$tmp/table" > "$tmp/copy"; mv "$tmp/copy" "$tmp/table" ;;
        *) exit 1 ;;
    esac
}
ipt=(mockipt)
dev=eth0
echo unrelated > "$tmp/table"
rules add
rules add
[[ $(wc -l < "$tmp/table") -eq 5 ]]
[[ $(grep -c -- '--ctstate ESTABLISHED --ctdir REPLY' "$tmp/table") -eq 4 ]]
sed -i '2d' "$tmp/table"
rules add
[[ $(wc -l < "$tmp/table") -eq 5 ]]
rules remove
[[ $(cat "$tmp/table") == unrelated ]]
echo "OK: tracked replies, repeated apply, missing rule repair, cleanup"
