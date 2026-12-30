#!/usr/bin/env bash
# Checks tasks/broam.yml and Codex's part of it (docs/broam.md) in a temporary directory instead of / and with a small
# package instead of the published one. It never runs the real playbook. Needs ansible.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; [ ! -f "$tmp/log" ] || tail -40 "$tmp/log" >&2; exit 1; }

# The real tasks, with every absolute path moved into $tmp/root and without the change of owner.
mkdir -p "$tmp/play" "$tmp/root"
move() { sed -E "s#(^|[\" ])(/usr/local|/etc)/#\1$tmp/root\2/#g" "$1"; }
move "$root/tasks/broam.yml" | grep -vE '^ +(owner: root|group: root)$' > "$tmp/play/broam.yml"
cp -r "$root/templates" "$tmp/play/templates"
cat > "$tmp/play/play.yml" <<EOF
- hosts: localhost
  connection: local
  gather_facts: false
  vars_files: [$root/vars/broam.yml]
  vars:
    ansible_python_interpreter: "{{ ansible_playbook_python }}"
    agent_marketplace_dir: /marketplace
    xolotl_url: https://xolotl.example.com
  tasks:
    - ansible.builtin.import_tasks: broam.yml
    - ansible.builtin.template: {src: templates/etc/codex/config.toml.j2, dest: $tmp/root/etc/codex/config.toml}
EOF
run() { ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
  ansible-playbook "$tmp/play/play.yml" -e "$(printf '{"broam_url": "%s", "broam_hook_version": "%s", "broam_hook_package": "%s"}' "$1" "$2" "$tmp/$2.tgz")" >"$tmp/log" 2>&1 \
  || fail "the playbook failed"; }
files() { (cd "$tmp/root" && find . -type f -o -type l | sort); }

pack() { mkdir -p "$tmp/pack/package/dist"; echo "// hook $1" > "$tmp/pack/package/dist/hook.mjs"; echo "// cli $1" > "$tmp/pack/package/dist/cli.mjs"; tar czf "$tmp/$1.tgz" -C "$tmp/pack" package; }
pack 1.0.0; first=$(sha256sum "$tmp/pack/package/dist/hook.mjs" | cut -c1-16)
pack 1.0.1; second=$(sha256sum "$tmp/pack/package/dist/hook.mjs" | cut -c1-16)
hooks=$tmp/root/usr/local/lib/broam
mkdir -p "$tmp/root/etc/codex"

# 1. Without the address: nothing but Codex's own file, and that as it was before Broam. Broam that somebody installed here by hand stays.
byhand="$hooks/broam-hook-0123456789abcdef.mjs $hooks/mine $tmp/root/etc/broam/hook.yml $tmp/root/etc/claude-code/managed-settings.d/broam.json"
mkdir -p "$hooks" "$tmp/root/etc/broam" "$tmp/root/etc/claude-code/managed-settings.d"; for f in $byhand; do echo mine > "$f"; done
run '' 1.0.0; run '' 9.9.9
for f in $byhand; do [ "$(cat "$f")" = mine ] || fail "no address: $f is not as it was"; done
[ "$(files | wc -l)" = 5 ] || fail "no address: $(files)"
! grep -qi broam "$tmp/root/etc/codex/config.toml" || fail "no address: Codex's file names Broam"
cp "$tmp/root/etc/codex/config.toml" "$tmp/codex-without"
rm -rf "$tmp/root/usr" "$tmp/root/etc/broam" "$tmp/root/etc/claude-code"

# While no version is set, the address changes nothing
run https://broam.example.com ''
[ "$(files)" = ./etc/codex/config.toml ] || fail "no version: $(files)"
cmp "$tmp/root/etc/codex/config.toml" "$tmp/codex-without" || fail "no version: Codex's file is not as it was"

# 2. With the address: the files are, byte for byte, those of `broam-hook setup`
run ' https://broam.example.com ' 1.0.0
[ "$(cat "$tmp/root/etc/broam/hook.yml")" = 'broam-url: "https://broam.example.com"' ] || fail "the address is wrong"
[ "$(sha256sum "$hooks/broam-hook-$first.mjs" | cut -c1-16)" = "$first" ] || fail "the hook file is not named by its content"
python3 - "$tmp/root" "$hooks/broam-hook-$first.mjs" <<'PY' || fail "the entries are wrong"
import json, sys, tomllib
root, hook = sys.argv[1:]
def expected(agent):
    entry = lambda moment: [{"hooks": [{"type": "command", "command": f"node {hook} {moment} {agent}", "timeout": 10}]}]
    return {"UserPromptSubmit": entry("begin"), "Stop": entry("end")}
assert open(f"{root}/etc/claude-code/managed-settings.d/broam.json").read() == json.dumps({"hooks": expected("claude-code")}, indent=2) + "\n"
hooks = tomllib.load(open(f"{root}/etc/codex/config.toml", "rb"))["hooks"]
assert len(hooks.pop("SessionStart")) == 1 and hooks == expected("codex"), hooks
PY
run https://broam.example.com 1.0.0
grep -qE 'changed=0 ' "$tmp/log" || fail "a second run changed something"

# 3. An upgrade: every entry names the new file, and the old one stays for the threads that are open
run https://broam.example.com 1.0.1
[ -f "$hooks/broam-hook-$first.mjs" ] || fail "upgrade: the earlier hook file is gone"
[ "$(grep -hoE 'broam-hook-[0-9a-f]+' "$tmp/root/etc/codex/config.toml" "$tmp/root/etc/claude-code/managed-settings.d/broam.json" | sort -u)" = "broam-hook-$second" ] || fail "upgrade: an entry does not name the new file"

# 4. A package that cannot be fetched stops nothing, and what was there stays in use
run https://broam.example.com 9.9.9
grep -q 'Could not install @wyrd-company/broam-hook 9.9.9' "$tmp/log" || fail "no package: nothing said so"
grep -q "broam-hook-$second.mjs begin codex" "$tmp/root/etc/codex/config.toml" || fail "no package: the version from before is not in use"

# 5. Nor does one that was unpacked in part, by a run that was interrupted. The next run unpacks it again
pack 1.0.2; third=$(sha256sum "$tmp/pack/package/dist/hook.mjs" | cut -c1-16); mv "$tmp/1.0.2.tgz" "$tmp/whole.tgz"
part=$tmp/root/usr/local/share/broam-hook/1.0.2/package/dist; mkdir -p "$part"; echo "// cli" > "$part/cli.mjs"
tar czf "$tmp/1.0.2.tgz" -C "$tmp/pack" package/dist/cli.mjs
run https://broam.example.com 1.0.2
grep -q 'Could not install @wyrd-company/broam-hook 1.0.2' "$tmp/log" || fail "in part: nothing said so"
grep -q "broam-hook-$second.mjs begin codex" "$tmp/root/etc/codex/config.toml" || fail "in part: the version from before is not in use"
mv "$tmp/whole.tgz" "$tmp/1.0.2.tgz"
run https://broam.example.com 1.0.2
grep -q "broam-hook-$third.mjs begin codex" "$tmp/root/etc/codex/config.toml" || fail "in part: the next run did not finish it"

# 6. The address is taken away: all that was installed goes, every version of it, and a file of somebody else stays
echo mine > "$hooks/mine"
run '' 1.0.2
[ "$(files)" = "$(printf './etc/codex/config.toml\n./usr/local/lib/broam/mine')" ] || fail "address gone: $(files)"
[ ! -e "$tmp/root/etc/broam" ] || fail "address gone: an empty directory is left"
cmp "$tmp/root/etc/codex/config.toml" "$tmp/codex-without" || fail "address gone: Codex's file is not as it was"

# 7. After a rebuild with a package that cannot be fetched, the address is there, so that the dotfiles do not take Broam out
rm -rf "$tmp/root/usr"
run https://broam.example.com 9.9.9
[ "$(files)" = "$(printf './etc/broam/hook.yml\n./etc/codex/config.toml')" ] || fail "address without a package: $(files)"
! grep -qi broam "$tmp/root/etc/codex/config.toml" || fail "address without a package: Codex's file names Broam"
run '' 9.9.9
[ "$(files)" = ./etc/codex/config.toml ] || fail "address without a package, then gone: $(files)"
echo ok
