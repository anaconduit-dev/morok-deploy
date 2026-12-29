#!/usr/bin/env bash
# Unit tests for the pure helpers in lib/common.sh:  bash tests/test-lib.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=../lib/common.sh
source lib/common.sh

pass=0 fail=0
eq() { # eq <name> <expected> <actual>
  if [[ $2 == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); printf 'FAIL %s\n   expected: %q\n   actual:   %q\n' "$1" "$2" "$3"; fi
}
ok() { if "${@:2}"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: $* should succeed"; fi; }
no() { if "${@:2}"; then fail=$((fail + 1)); echo "FAIL $1: $* should fail"; else pass=$((pass + 1)); fi; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# ---- render_template: literal values, nasty characters, missing values
printf 'a=@A@\nb=@B@ and @A@ again\n# @decoy is not a placeholder\n' >"$tmp/t.tpl"
eq render-basic $'a=1\nb=2 and 1 again\n# @decoy is not a placeholder' "$(render_template "$tmp/t.tpl" A 1 B 2)"
nasty='p&ss\1 $HOME `id` /|\ "q" '\''x'\'' @B@'
out=$(render_template "$tmp/t.tpl" A "$nasty" B x)
eq render-nasty-value "a=$nasty" "$(head -n1 <<<"$out")"
eq render-missing "fail" "$( (render_template "$tmp/t.tpl" A 1 >/dev/null 2>&1) && echo ok || echo fail)"
eq render-odd-args "fail" "$( (render_template "$tmp/t.tpl" A >/dev/null 2>&1) && echo ok || echo fail)"
# every shipped template can be rendered with its documented variables
vars=(DOMAINS d IPV6 '' HTTP2_PARAM ' http2' HTTP2_DIRECTIVE '' GRPC_PORT 7444 GRPC_DOMAIN g ADMIN_DOMAIN a SELFSTEAL_DOMAIN s HOST_DOMAIN h REALITY_PORT 8443 YEAR 2026 DOMAIN d)
for f in nginx/common/http-80.conf.tpl nginx/panel/*.tpl nginx/node/*.tpl decoy/*/index.html decoy/*/404.html; do
  eq "template-$f" ok "$( (render_template "$f" "${vars[@]}" >/dev/null 2>&1) && echo ok || echo fail)"
done
penv=(DATABASE_URL u GRPC_PORT 7444 GRPC_DOMAIN g JWT_SECRET j APP_MASTER_KEY k ADMIN_USER admin ADMIN_PASSWORD_HASH '$argon2id$v=19$m=19456,t=2,p=1$abc$def' ADMIN_PATH p ADMIN_DOMAIN a)
eq template-panel-env ok "$( (render_template env/panel.env.tpl "${penv[@]}" >/dev/null 2>&1) && echo ok || echo fail)"
eq hash-kept-verbatim "ADMIN_PASSWORD_HASH='\$argon2id\$v=19\$m=19456,t=2,p=1\$abc\$def'" "$(render_template env/panel.env.tpl "${penv[@]}" | grep '^ADMIN_PASSWORD_HASH')"

# ---- urlencode
eq urlencode-plain 'abcXYZ019._~-' "$(urlencode 'abcXYZ019._~-')"
eq urlencode-special '%40%3A%2F%3F%23%5B%5D%21%24%26%27%28%29%2A%2B%2C%3B%3D%25%20' "$(urlencode '@:/?#[]!$&'\''()*+,;=% ')"
eq urlencode-utf8 '%D0%BF%D0%B0%D1%80%D0%BE%D0%BB%D1%8C' "$(urlencode 'пароль')"

# ---- domains / email
for d in example.com a.b.example.co.uk xn--80ak6aa92e.com node-1.example.org; do ok "domain $d" valid_domain "$d"; done
for d in example 'Example.com' -a.example.com a-.example.com 'a b.com' .example.com example.com. 'a..com' 'exa_mple.com' 1.2.3.4; do no "domain $d" valid_domain "$d"; done
ok email valid_email admin@example.com
for e in 'a@b' 'a b@c.de' '@x.org' 'plain'; do no "email $e" valid_email "$e"; done

# ---- semver
eq sv-eq 0 "$(semver_cmp v1.2.3 1.2.3)"
eq sv-lt -1 "$(semver_cmp 0.1.0 0.2.0)"
eq sv-gt 1 "$(semver_cmp 1.10.0 1.9.9)"
eq sv-rc-before-final -1 "$(semver_cmp 0.1.0-rc.2 0.1.0)"
eq sv-final-after-rc 1 "$(semver_cmp v0.1.0 v0.1.0-rc.9)"
eq sv-rc-order -1 "$(semver_cmp 0.1.0-rc.2 0.1.0-rc.10)"
eq sv-rc-vs-lower-final 1 "$(semver_cmp 0.1.0-rc.1 0.0.9)"
ok sv-ge-min semver_ge v0.1.0-rc.2 0.1.0-rc.2
ok sv-ge-newer semver_ge v0.1.0 0.1.0-rc.2
no sv-ge-older semver_ge v0.1.0-rc.1 0.1.0-rc.2
eq sv-bad fail "$( (semver_cmp foo 1.0.0 >/dev/null 2>&1) && echo ok || echo fail)"

# ---- filter_min_version keeps order and drops older / odd tags
in=$'v0.2.0\tfalse\t2026-02-01\nv0.1.0\tfalse\t2026-01-20\nv0.1.0-rc.2\ttrue\t2026-01-10\nv0.1.0-rc.1\ttrue\t2026-01-01\nnightly\ttrue\t2026-01-01'
eq filter-min $'v0.2.0\tfalse\t2026-02-01\nv0.1.0\tfalse\t2026-01-20\nv0.1.0-rc.2\ttrue\t2026-01-10' "$(filter_min_version 0.1.0-rc.2 <<<"$in")"

# ---- random values
p=$(random_path); eq path-len 18 "${#p}"; [[ $p =~ ^[a-z0-9]{18}$ ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL path-charset: $p"; }
[[ $(random_path) != "$(random_path)" ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL path-random"; }
w=$(random_password 30); eq pw-len 30 "${#w}"; [[ $w =~ ^[A-Za-z0-9]{30}$ ]] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL pw-charset: $w"; }

# ---- nginx version -> http2 syntax
eq nginx-118 param "$(nginx_http2_mode 'nginx version: nginx/1.18.0 (Ubuntu)')"
eq nginx-122 param "$(nginx_http2_mode 'nginx version: nginx/1.22.1')"
eq nginx-1250 param "$(nginx_http2_mode '1.25.0')"
eq nginx-1251 directive "$(nginx_http2_mode '1.25.1')"
eq nginx-126 directive "$(nginx_http2_mode 'nginx version: nginx/1.26.3')"
eq nginx-garbage fail "$( (nginx_http2_mode 'no version here' >/dev/null 2>&1) && echo ok || echo fail)"

# ---- sshd -T parsing
eq ssh-default 22 "$(parse_ssh_ports </dev/null)"
eq ssh-custom $'22\n2222' "$(printf 'port 2222\nport 22\nlistenaddress 0.0.0.0\n' | parse_ssh_ports)"
eq ssh-one 4022 "$(printf 'port 4022\n' | parse_ssh_ports)"

# ---- env_get
printf "A=1\nADMIN_PASSWORD_HASH='\$argon2id\$x'\nB=two words\n" >"$tmp/e.env"
eq env-plain 1 "$(env_get A "$tmp/e.env")"
eq env-quoted '$argon2id$x' "$(env_get ADMIN_PASSWORD_HASH "$tmp/e.env")"
eq env-words 'two words' "$(env_get B "$tmp/e.env")"
eq env-missing '' "$(env_get NOPE "$tmp/e.env")"
eq env-no-file '' "$(env_get A "$tmp/none.env")"

# ---- ask(): preset values are validated, non-interactive runs use defaults or fail
ASSUME_YES=1
X=''; ask X "prompt" fallback; eq ask-default fallback "$X"
X=preset; ask X "prompt" other; eq ask-preset preset "$X"
eq ask-required fail "$( (Y=''; ask Y "prompt" >/dev/null 2>&1) && echo ok || echo fail)"
eq ask-bad-preset fail "$( (Z=bad; ask Z "prompt" '' valid_domain 'nope' >/dev/null 2>&1) && echo ok || echo fail)"
S=''; ask_secret S "pw" 12 1; eq secret-generated 24 "${#S}"
eq secret-short-preset fail "$( (T=short; ask_secret T "pw" 12 >/dev/null 2>&1) && echo ok || echo fail)"
eq secret-required fail "$( (U=''; ask_secret U "pw" 12 >/dev/null 2>&1) && echo ok || echo fail)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
