#!/bin/bash
# Makes the browser's image for one kind of computer, and publishes nothing:
#   release/browser/build.sh amd64|arm64
#
# It lands in release/out as browser-<name>.oci.tar, and its one layer beside
# it as browser-<name>.tar.gz, which is the file rv downloads. It prints that
# file's hash and size, for BROWSER in crates/rv-box/src/fetch.rs.
# SOURCE in the environment takes the place of the image it starts from.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$here/../out
case "${1:-}" in
  amd64 | arm64) name=browser-$1 ;;
  *) echo "build: say amd64 or arm64" >&2; exit 2 ;;
esac

mkdir -p "$out"
docker buildx build ${SOURCE:+--build-arg "SOURCE=$SOURCE"} --platform "linux/$1" --provenance=false \
  --file "$here/Containerfile" --output "type=oci,dest=$out/$name.oci.tar" "$here" >&2

python3 -I - "$out/$name.oci.tar" "$out/$name.tar.gz" <<'PY'
import hashlib, json, shutil, sys, tarfile

with tarfile.open(sys.argv[1]) as image:
    def blob(digest):
        return image.extractfile("blobs/" + digest.replace(":", "/"))
    found = json.load(image.extractfile("index.json"))
    while "manifests" in found:
        [only] = found["manifests"]
        found = json.load(blob(only["digest"]))
    [layer] = found["layers"]
    assert layer["mediaType"].endswith("tar+gzip"), layer["mediaType"]
    with blob(layer["digest"]) as packed, open(sys.argv[2], "wb") as file:
        shutil.copyfileobj(packed, file)
with open(sys.argv[2], "rb") as file:
    sha256 = hashlib.sha256(file.read()).hexdigest()
assert layer["digest"] == "sha256:" + sha256
print(f'sha256: "{sha256}",\nsize: {layer["size"]:_},')
PY
