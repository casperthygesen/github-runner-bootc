#!/usr/bin/env bash
# Adds a row to the job summary and the job log: what the guest wrote to its disks since the previous call and since the first one, and
# the used and free space of the container storage. A second argument "detail" also lists the filesystems and `podman system df`;
# use it on the last call of a job only, because the block ends the table of the summary.
# Self-hosted runners only (a VM whose sparse disk file grows with every block the guest touches).
set -uo pipefail
[[ "${RUNNER_ENVIRONMENT:-}" == self-hosted ]] || exit 0

label=$1
detail=${2:-}
state="${RUNNER_TEMP}/disk-report"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
gib() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 2^30 }'; }

written=$(( $(awk '$3 ~ /^vd[a-z]+$/ { s += $10 } END { print s + 0 }' /proc/diskstats) * 512 ))
read -r used avail < <(df --output=used,avail -B1 /var/lib/containers/storage | tail -1)

[[ -f "${state}.start" ]] || { echo "${written}" > "${state}.start"; echo "${written}" > "${state}.prev"; }
# every step has its own summary file: each one gets the table header
if [[ "$(cat "${state}.header" 2>/dev/null)" != "${summary}" ]]; then
  echo "${summary}" > "${state}.header"
  {
    echo ""
    echo "### Disk writes of the guest: ${GITHUB_JOB}"
    echo ""
    echo "| Step | Written since previous (GiB) | Written since start (GiB) | Container storage used (GiB) | Free (GiB) |"
    echo "| --- | ---: | ---: | ---: | ---: |"
  } >> "${summary}"
fi
start=$(<"${state}.start")
prev=$(<"${state}.prev")
echo "${written}" > "${state}.prev"

row="| ${label} | $(gib $(( written - prev ))) | $(gib $(( written - start ))) | $(gib "${used}") | $(gib "${avail}") |"
echo "${row}" >> "${summary}"
echo "disk-report ${GITHUB_JOB}: ${row}"

if [[ "${detail}" == detail ]]; then
  {
    echo ""
    echo "<details><summary>${label}: filesystems and container storage</summary>"
    echo ""
    echo '```'
    df -h / /var/lib/containers/storage /var/cache/bib "${RUNNER_TEMP}" 2>&1
    echo ""
    echo "bib cache:"
    sudo du -sh /var/cache/bib/store /var/cache/bib/rpmmd 2>&1
    echo ""
    sudo podman system df 2>&1
    echo '```'
    echo "</details>"
    echo ""
  } >> "${summary}"
fi
exit 0
