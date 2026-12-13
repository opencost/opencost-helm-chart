#!/usr/bin/env bash
# Writes a CycloneDX SBOM for a published Helm chart to stdout.
#
# The chart, identified by its OCI digest, is the component the SBOM
# describes. Its components are the container images that the chart deploys
# with its default values.
#
# Usage: chart-sbom.sh <chart-dir> <oci-repository> <oci-digest>
# Example: chart-sbom.sh charts/opencost ghcr.io/opencost/charts/opencost sha256:0123...
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <chart-dir> <oci-repository> <oci-digest>" >&2
  exit 2
fi

chart_dir="$1"
oci_repository="$2"
oci_digest="$3"

chart_field() {
  helm show chart "${chart_dir}" | awk -v key="$1:" 'index($0, key) == 1 { gsub(/"/, "", $2); print $2; exit }'
}

name="$(chart_field name)"
version="$(chart_field version)"
images="$(helm template sbom "${chart_dir}" \
  | sed -nE 's/^[[:space:]]*(-[[:space:]]+)?image:[[:space:]]*"?([^"[:space:]]+)"?[[:space:]]*$/\2/p' \
  | sort -u)"

jq -n \
  --arg name "${name}" \
  --arg version "${version}" \
  --arg repository "${oci_repository}" \
  --arg digest "${oci_digest}" \
  --arg images "${images}" \
  --arg serial "urn:uuid:$(cat /proc/sys/kernel/random/uuid)" \
  --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  def purl($repository; $tag; $digest):
    "pkg:oci/\($repository | split("/") | last | ascii_downcase)@\($digest | sub(":"; "%3A"))"
    + "?repository_url=\($repository)"
    + (if $tag != "" then "&tag=\($tag)" else "" end);

  def hashes($digest):
    if ($digest | startswith("sha256:")) then
      {hashes: [{alg: "SHA-256", content: ($digest | ltrimstr("sha256:"))}]}
    else {} end;

  def image_component:
    (split("@") | {ref: .[0], digest: (.[1] // "")}) as $image
    | ($image.ref | capture("^(?<repository>.+?)(:(?<tag>[^:/]+))?$")) as $ref
    | {
        type: "container",
        "bom-ref": .,
        name: $ref.repository,
        version: ($ref.tag // $image.digest)
      }
      + (if $image.digest != "" then
          hashes($image.digest) + {purl: purl($ref.repository; $ref.tag // ""; $image.digest)}
        else {} end);

  "\($repository)@\($digest)" as $chart_ref
  | [$images | split("\n")[] | select(. != "") | image_component] as $components
  | {
      bomFormat: "CycloneDX",
      specVersion: "1.5",
      serialNumber: $serial,
      version: 1,
      metadata: {
        timestamp: $timestamp,
        component: ({
          type: "application",
          "bom-ref": $chart_ref,
          name: $name,
          version: $version,
          purl: purl($repository; $version; $digest)
        } + hashes($digest))
      },
      components: $components,
      dependencies: [
        {ref: $chart_ref, dependsOn: [$components[]."bom-ref"]}
      ]
    }'
