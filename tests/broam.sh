#!/usr/bin/env bash
# Checks tasks/broam.yml and Codex's part of it (docs/broam.md) in a temporary directory instead of / and with a small
# package instead of the published one. It never runs the real playbook. Needs ansible.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; [ ! -f "$tmp/log" ] || tail -40 "$tmp/log" >&2; exit 1; }

# The real tasks, with every absolute path moved into $tmp/root and without the change of owner and user.
mkdir -p "$tmp/play" "$tmp/root"
move() { sed -E "s#(^|[\" ])(/usr/local|/etc|/home/vscode)/#\1$tmp/root\2/#g" "$1"; }
move "$root/tasks/broam.yml" | grep -vE '^ +(owner: root|group: root|become_user: vscode)$' > "$tmp/play/broam.yml"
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
mkdir -p "$hooks" "$tmp/root/etc/broam"; echo mine > "$hooks/mine"; echo mine > "$tmp/root/etc/broam/hook.yml"
run '' 1.0.0
[ "$(files)" = "$(printf './etc/broam/hook.yml\n./etc/codex/config.toml\n./usr/local/lib/broam/mine')" ] || fail "no address: $(files)"
! grep -qi broam "$tmp/root/etc/codex/config.toml" || fail "no address: Codex's file names Broam"
cp "$tmp/root/etc/codex/config.toml" "$tmp/codex-without"
rm -rf "$hooks" "$tmp/root/etc/broam"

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

# 5. The address is taken away: all of it goes, but the package, which the dotfiles still run
run '' 1.0.1
[ "$(files | grep -v /usr/local/share/)" = ./etc/codex/config.toml ] || fail "address gone: $(files)"
cmp "$tmp/root/etc/codex/config.toml" "$tmp/codex-without" || fail "address gone: Codex's file is not as it was"

# 6. The same after a rebuild, when only the user's files still name the hook
rm -rf "$tmp/root/usr"
mkdir -p "$tmp/root/home/vscode/.t3/userdata"; echo "$hooks/broam-hook-$second.mjs" > "$tmp/root/home/vscode/.t3/userdata/settings.json"
run '' 1.0.1
[ -f "$tmp/root/usr/local/share/broam-hook/current/dist/cli.mjs" ] || fail "leftovers: no package to take them out with"
[ ! -e "$hooks" ] || fail "leftovers: the hook was installed"

# 7. The same, when the package cannot be fetched
rm -rf "$tmp/root/usr"
run '' 9.9.9
echo ok
