#!/usr/bin/env python3
"""Fetch an image's layers by digest (L05C: the lean base).

  oci_layer.py REGISTRY/REPO@sha256:INDEX ARCH OUTDIR

Resolves the pinned index to ARCH's manifest, fetches its gzip layers and
checks every digest (index, manifest, layers). Writes OUTDIR/layer-N.tar.gz in
order and OUTDIR/layers.json (the digests). Anonymous pulls only (public images).
"""
import hashlib
import json
import sys
import urllib.request
from pathlib import Path

INDEX_TYPES = "application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json"
MANIFEST_TYPES = "application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"
LIMIT = 1 << 20


def get(url, token=None, accept=None, limit=LIMIT):
    request = urllib.request.Request(url)
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    if accept:
        request.add_header("Accept", accept)
    with urllib.request.urlopen(request, timeout=60) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise SystemExit(f"oci_layer: {url} is larger than {limit} bytes")
    return data


def checked(data, digest, what):
    actual = "sha256:" + hashlib.sha256(data).hexdigest()
    if actual != digest:
        raise SystemExit(f"oci_layer: {what} digest {actual} is not the pinned {digest}")
    return data


def main():
    if len(sys.argv) != 4 or "@sha256:" not in sys.argv[1]:
        raise SystemExit(__doc__)
    reference, arch, out = sys.argv[1], sys.argv[2], Path(sys.argv[3])
    name, index_digest = reference.split("@")
    registry, repository = name.split("/", 1)
    token = json.loads(get(f"https://{registry}/token?scope=repository:{repository}:pull"))["token"]
    base = f"https://{registry}/v2/{repository}"
    index = json.loads(checked(get(f"{base}/manifests/{index_digest}", token, INDEX_TYPES), index_digest, "index"))
    chosen = [m for m in index["manifests"]
              if m.get("platform", {}).get("os") == "linux" and m.get("platform", {}).get("architecture") == arch]
    if len(chosen) != 1:
        raise SystemExit(f"oci_layer: {reference} has {len(chosen)} linux/{arch} manifests")
    manifest_digest = chosen[0]["digest"]
    manifest = json.loads(checked(get(f"{base}/manifests/{manifest_digest}", token, MANIFEST_TYPES),
                                  manifest_digest, "manifest"))
    layers = manifest["layers"]
    if not layers or not all(layer["mediaType"].endswith("gzip") for layer in layers):
        raise SystemExit(f"oci_layer: {reference} for {arch} has a layer that is not gzip")
    out.mkdir(parents=True, exist_ok=True)
    for number, layer in enumerate(layers):
        data = checked(get(f"{base}/blobs/{layer['digest']}", token, limit=layer["size"]), layer["digest"], "layer")
        (out / f"layer-{number}.tar.gz").write_bytes(data)
    (out / "layers.json").write_text(json.dumps({
        "reference": reference, "indexDigest": index_digest, "platform": f"linux/{arch}",
        "manifestDigest": manifest_digest, "layers": [{"digest": l["digest"], "size": l["size"]} for l in layers],
    }, indent=2, sort_keys=True) + "\n")
    print(f"{reference} linux/{arch}: manifest {manifest_digest}, {len(layers)} layers", file=sys.stderr)


if __name__ == "__main__":
    main()
