#!/usr/bin/env bash
# Runs inside the booted image, with no credentials seeded.
set -eo pipefail
trap 'echo "💥 Error on line $LINENO (exit $?): last cmd: $BASH_COMMAND"' ERR

echo "== System testing (github-runner-bootc) =="
id

echo "--- tools ---"
for c in podman skopeo xfs_quota nft nsenter jq curl openssl bootc github-runner-seed-app github-runner-encrypt-key systemd-creds python3; do
    command -v "$c" >/dev/null || { echo "missing: $c"; exit 1; }
done
for f in mint-jitconfig prepare-instance update-and-drain prune docker-nat container-entrypoint; do
    test -x "/usr/libexec/github-runner/$f" || { echo "missing or not executable: $f"; exit 1; }
done

echo "--- units ---"
systemctl cat 'github-runner@.service' >/dev/null
systemctl is-enabled --quiet github-runner-update.timer
systemctl is-enabled --quiet github-runner-prune.timer
systemctl is-enabled --quiet fstrim.timer
[ "$(systemctl is-enabled bootc-fetch-apply-updates.timer 2>/dev/null || true)" = "masked" ]
[ "$(systemctl is-enabled rpm-ostree-countme.timer 2>/dev/null || true)" = "masked" ]
if systemctl is-active --quiet 'github-runner@1.service'; then
    echo "github-runner@1 is running but nothing was seeded"
    exit 1
fi

echo "--- serial console ---"
grep -qw 'console=ttyS0,115200n8' /proc/cmdline || { echo "the kernel is not logging to the serial port: $(cat /proc/cmdline)"; exit 1; }

echo "--- first-login hint ---"
test -r /etc/profile.d/github-runner-hint.sh

echo "--- signature policy ---"
# our OS images must be signed by the key in the image; everything else is accepted
for img in github-runner-bootc offline-github-runner-bootc; do
    jq -e --arg i "ghcr.io/casperthygesen/$img" '.transports.docker[$i][0] | .type == "sigstoreSigned" and .keyPath == "/usr/share/github-runner/cosign.pub" and .signedIdentity.type == "matchRepository"' /etc/containers/policy.json >/dev/null \
        || { echo "no signature requirement for $img in /etc/containers/policy.json"; exit 1; }
done
grep -q 'BEGIN PUBLIC KEY' /usr/share/github-runner/cosign.pub
grep -q 'use-sigstore-attachments: true' /etc/containers/registries.d/github-runner.yaml

echo "--- runner image ---"
ref="$(sed -n 's/^Image=//p' '/usr/share/containers/systemd/github-runner@.container')"
echo "runner image: $ref"
if [ -e /usr/share/github-runner/offline ]; then
    echo "variant: offline"
    test -d /usr/share/github-runner/runner-image
else
    echo "variant: default"
fi
grep -qx 'Pull=never' '/usr/share/containers/systemd/github-runner@.container'
systemctl is-enabled --quiet github-runner-image-load.service
systemctl start github-runner-image-load.service
podman image exists "$ref" || {
    echo "the runner image was not loaded into the container storage"
    journalctl -u github-runner-image-load.service --no-pager | tail -20
    exit 1
}

echo "--- the generated unit never pulls ---"
unit="$(systemctl cat 'github-runner@1.service')"
grep -qE -- "--pull[= ]never" <<<"$unit" || { echo "generated unit does not pass --pull=never"; echo "$unit"; exit 1; }

echo "--- the container starts from the local storage with the registry unreachable ---"
# no JIT config: it must fail on that, not on a pull
out="$(podman run --rm --pull=never --user 1001 "$ref" /home/runner/run.sh 2>&1 || true)"
echo "$out" | head -20
if grep -qiE 'unable to pull|pinging container registry|no such host|lookup .* on|dial tcp' <<<"$out"; then
    echo "the runner tried to use the network"
    exit 1
fi

echo "--- the runner user can write its home ---"
# no volume below the home but _work: podman would create the parents of a deeper one as root
home_vols="$(grep -oE ':/home/runner/[^ :]+' <<<"$(systemctl show -p ExecStart --value 'github-runner@1.service')" | sort -u)"
[ "$home_vols" = ":/home/runner/_work" ] || { echo "volumes in the home besides _work: $home_vols"; exit 1; }
# the unit's volumes, on the directories prepare-instance makes; MIN_FREE_GB=0 because the test disk is small
test ! -e /etc/github-runner/config
echo MIN_FREE_GB=0 >/etc/github-runner/config
/usr/libexec/github-runner/prepare-instance 8
rm /etc/github-runner/config
vols=()
while read -r v; do vols+=(-v "${v//%i/8}"); done < <(sed -n 's|^Volume=\(/var/lib/github-runner/.*\)|\1|p' '/usr/share/containers/systemd/github-runner@.container')
out="$(podman run --rm --pull=never --security-opt label=disable --user runner "${vols[@]}" "$ref" \
    bash -c 'mkdir -p ~/.local/share/mise ~/.local/bin ~/.cache/mise && touch ~/_work/x && echo writable' 2>&1 || true)"
echo "$out"
grep -qx writable <<<"$out" || { echo "the runner user cannot write its home"; exit 1; }
rm -rf /var/lib/github-runner/8

echo "--- nested podman ---"
bash -n /usr/libexec/github-runner/container-entrypoint
unit_exec="$(systemctl show -p ExecStart --value 'github-runner@1.service')"
grep -q -- '/etc/containers/containers.conf.d/50-nested-network.conf' <<<"$unit_exec" || { echo "the unit does not mount the nested network drop-in"; exit 1; }
# the range of the nested default network is not the host's 10.88.0.0/16, where the runner container sits
grep -q '^default_subnet = ' /usr/share/github-runner/nested-network.conf || { echo "no default_subnet"; exit 1; }
# the setting itself, not the comments, which name the host's range
! grep -v '^#' /usr/share/github-runner/nested-network.conf | grep -q '10\.88\.' || { echo "the nested range overlaps 10.88.0.0/16"; exit 1; }

echo "--- the unprivileged profile ---"
profile=/usr/share/github-runner/profiles/unprivileged.conf
dropin_dir=/etc/containers/systemd/github-runner@.container.d
test -r "$profile"
# the privileged unit is the default
grep -q -- '--privileged' <<<"$(systemctl show -p ExecStart --value 'github-runner@1.service')" || { echo "the default unit is not privileged"; exit 1; }
install -D -m 0644 "$profile" "$dropin_dir/05-profile.conf"
systemctl daemon-reload
# judge the effective ExecStart: `systemctl cat` also shows the generated [X-Container] section, which keeps the original values
exec_start="$(systemctl show -p ExecStart --value 'github-runner@1.service')"
# the drop-in replaces the lists of the unit instead of adding to them
for gone in '--privileged' '/host-dev' '/run/udev'; do
    if grep -q -- "$gone" <<<"$exec_start"; then
        echo "the unprivileged unit still has $gone"; echo "$exec_start"; exit 1
    fi
done
for kept in 'GITHUB_RUNNER_PROFILE=unprivileged' '--pids-limit=8192' '/home/runner/_work:Z'; do
    grep -q -- "$kept" <<<"$exec_start" || { echo "the unprivileged unit lacks $kept"; echo "$exec_start"; exit 1; }
done
grep -qE -- '--pull[= ]never' <<<"$exec_start" || { echo "the unprivileged unit pulls"; echo "$exec_start"; exit 1; }
home_vols="$(grep -oE ':/home/runner/[^ :]+' <<<"$exec_start" | sort -u)"
[ "$home_vols" = ":/home/runner/_work" ] || { echo "the unprivileged unit has volumes in the home besides _work: $home_vols"; exit 1; }
# ExecStartPost is a plain systemd list: judge the effective value, not the text of the generated file
post="$(systemctl show -p ExecStartPost --value 'github-runner@1.service')"
! grep -q docker-nat <<<"$post" || { echo "docker-nat still runs after the container starts: $post"; exit 1; }
grep -q 'RESTART_RESET=1' <<<"$post" || { echo "the restart back-off is not reset: $post"; exit 1; }
# the volumes it keeps are writable for the runner user under SELinux, and the container has no host devices and few capabilities
mkdir -p /var/lib/github-runner/profile-test/work
chown 1001:1001 /var/lib/github-runner/profile-test/work
out="$(podman run --rm --pull=never --user 1001 -v /var/lib/github-runner/profile-test/work:/home/runner/_work:Z "$ref" \
    bash -c 'touch /home/runner/_work/x && echo writable; test -e /dev/loop-control && echo loop-control-visible; grep CapEff /proc/self/status')"
echo "$out"
grep -qx writable <<<"$out" || { echo "the work volume is not writable without privileges"; exit 1; }
! grep -q loop-control-visible <<<"$out" || { echo "the container sees host devices"; exit 1; }
! grep -q 'CapEff:.*1ffffffffff' <<<"$out" || { echo "the container has every capability"; exit 1; }
rm -rf /var/lib/github-runner/profile-test "$dropin_dir/05-profile.conf"
systemctl daemon-reload
grep -q -- '--privileged' <<<"$(systemctl show -p ExecStart --value 'github-runner@1.service')" || { echo "removing the profile did not restore the privileged unit"; exit 1; }

echo "--- the remote JIT source ---"
# a fake signer: answers 200 with a JIT config for the right bearer token, else 401
jt="$(mktemp -d)"
cat >"$jt/signer.py" <<'PY'
import http.server, json
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.headers.get("Authorization") != "Bearer test-token":
            self.send_response(401); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps({"encoded_jit_config": "jit-for-" + body["name"]}).encode())
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 18099), H).serve_forever()
PY
python3 "$jt/signer.py" &
signer=$!
trap 'kill $signer 2>/dev/null || true; rm -rf "$jt"' EXIT
mkdir -p "$jt/cfg" "$jt/cred"
echo 'JIT_URL=http://127.0.0.1:18099/mint' >"$jt/cfg/config"
echo test-token >"$jt/cred/jit-token"
for _ in $(seq 20); do curl -s -o /dev/null http://127.0.0.1:18099/ && break; sleep 0.5; done
GITHUB_RUNNER_DIR="$jt/cfg" CREDENTIALS_DIRECTORY="$jt/cred" /usr/libexec/github-runner/mint-jitconfig 9
grep -q '^ACTIONS_RUNNER_INPUT_JITCONFIG=jit-for-' /run/github-runner/9.env || { echo "the remote JIT config was not written"; exit 1; }
[ "$(stat -c %a /run/github-runner/9.env)" = 600 ] || { echo "the JIT env file is not 0600"; exit 1; }
rm -f /run/github-runner/9.env
echo wrong >"$jt/cred/jit-token"
if GITHUB_RUNNER_DIR="$jt/cfg" CREDENTIALS_DIRECTORY="$jt/cred" /usr/libexec/github-runner/mint-jitconfig 9; then
    echo "a rejected token still produced a runner"; exit 1
fi
test ! -e /run/github-runner/9.env
rm -f "$jt/cred/jit-token"
if GITHUB_RUNNER_DIR="$jt/cfg" CREDENTIALS_DIRECTORY="$jt/cred" /usr/libexec/github-runner/mint-jitconfig 9; then
    echo "a missing token still produced a runner"; exit 1
fi
kill $signer; rm -rf "$jt"; trap - EXIT

echo "--- disk usage (MiB) ---"
df -BM --output=target,used,avail / /var | cat
graphroot="$(podman info --format '{{.Store.GraphRoot}}')"
echo "container storage: $graphroot"
du -xsm /sysroot/ostree/repo /sysroot/ostree/deploy "$graphroot" /var/lib/github-runner /usr/share/github-runner 2>&1 || true
podman system df

echo "== OK =="
