#!/usr/bin/env python3
"""Convert an Apple `container image save` OCI tar to a `docker save` tar.

RouterOS imports the tar shape that modern `docker save` (Docker >= 25)
emits — an OCI layout with the image manifest referenced directly from
index.json and **uncompressed** layer blobs (stored by diff_id), plus the
legacy manifest.json/repositories files. Apple's `container image save`
differs in two ways this fixes: index.json points at a *nested* index, and
layers are gzip-compressed.
"""

from __future__ import annotations

import gzip
import hashlib
import io
import json
import pathlib
import shutil
import sys
import tarfile
import tempfile


def add_bytes(tf: tarfile.TarFile, name: str, data: bytes) -> None:
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = 0o644
    tf.addfile(info, io.BytesIO(data))


def read_blob(root: pathlib.Path, digest: str) -> bytes:
    algo, value = digest.split(":", 1)
    if algo != "sha256":
        raise ValueError(f"unsupported digest algorithm: {algo}")
    return (root / "blobs" / "sha256" / value).read_bytes()


def read_json_blob(root: pathlib.Path, digest: str) -> dict:
    return json.loads(read_blob(root, digest))


def pick_manifest(root: pathlib.Path, digest: str | None = None) -> dict:
    obj = read_json_blob(root, digest) if digest else json.loads((root / "index.json").read_text())
    media = obj.get("mediaType", "")
    if media.endswith("image.manifest.v1+json") or "image.manifest" in media:
        return obj
    manifests = obj.get("manifests") or []
    if not manifests:
        raise ValueError("OCI index has no manifests")
    arm64 = [
        m
        for m in manifests
        if (m.get("platform") or {}).get("os") == "linux"
        and (m.get("platform") or {}).get("architecture") == "arm64"
    ]
    return pick_manifest(root, (arm64[0] if arm64 else manifests[0])["digest"])


def convert(src: pathlib.Path, dst: pathlib.Path, tag: str) -> None:
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td) / "oci"
        root.mkdir()
        with tarfile.open(src) as tf:
            tf.extractall(root)

        manifest = pick_manifest(root)
        config_digest = manifest["config"]["digest"]
        config_blob = read_blob(root, config_digest)
        config_hex = config_digest.split(":", 1)[1]

        layers = []  # (diff_id_hex, uncompressed_bytes)
        for layer in manifest["layers"]:
            blob = read_blob(root, layer["digest"])
            if "gzip" in layer.get("mediaType", "") or blob.startswith(b"\x1f\x8b"):
                blob = gzip.decompress(blob)
            layers.append((hashlib.sha256(blob).hexdigest(), blob))

        diff_ids = [f"sha256:{hex}" for hex, _ in layers]
        if json.loads(config_blob)["rootfs"]["diff_ids"] != diff_ids:
            raise ValueError("uncompressed layer digests do not match config diff_ids")

        new_manifest = {
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": {
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": config_digest,
                "size": len(config_blob),
            },
            "layers": [
                {
                    "mediaType": "application/vnd.oci.image.layer.v1.tar",
                    "digest": f"sha256:{hex}",
                    "size": len(blob),
                }
                for hex, blob in layers
            ],
        }
        manifest_blob = json.dumps(new_manifest).encode()
        manifest_hex = hashlib.sha256(manifest_blob).hexdigest()

        repo, image_tag = tag.rsplit(":", 1) if ":" in tag else (tag, "latest")
        index = {
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.index.v1+json",
            "manifests": [
                {
                    "mediaType": "application/vnd.oci.image.manifest.v1+json",
                    "digest": f"sha256:{manifest_hex}",
                    "size": len(manifest_blob),
                    "annotations": {
                        "io.containerd.image.name": f"docker.io/library/{tag}",
                        "org.opencontainers.image.ref.name": image_tag,
                    },
                }
            ],
        }
        docker_manifest = [
            {
                "Config": f"blobs/sha256/{config_hex}",
                "RepoTags": [tag],
                "Layers": [f"blobs/sha256/{hex}" for hex, _ in layers],
            }
        ]
        repositories = {repo: {image_tag: layers[-1][0]}}

        with tarfile.open(dst, "w") as out:
            add_bytes(out, "oci-layout", json.dumps({"imageLayoutVersion": "1.0.0"}).encode())
            add_bytes(out, "index.json", json.dumps(index).encode())
            add_bytes(out, f"blobs/sha256/{config_hex}", config_blob)
            add_bytes(out, f"blobs/sha256/{manifest_hex}", manifest_blob)
            for hex, blob in layers:
                add_bytes(out, f"blobs/sha256/{hex}", blob)
            add_bytes(out, "manifest.json", json.dumps(docker_manifest).encode() + b"\n")
            add_bytes(out, "repositories", json.dumps(repositories).encode() + b"\n")


def main() -> int:
    if len(sys.argv) != 4:
        print(f"usage: {sys.argv[0]} OCI_TAR DOCKER_TAR TAG", file=sys.stderr)
        return 2
    src = pathlib.Path(sys.argv[1])
    dst = pathlib.Path(sys.argv[2])
    tmp = dst.with_suffix(dst.suffix + ".tmp")
    convert(src, tmp, sys.argv[3])
    shutil.move(tmp, dst)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
