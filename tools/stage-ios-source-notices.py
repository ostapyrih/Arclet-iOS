#!/usr/bin/env python3
"""Stage digest-pinned source archives and unchanged notices, entirely runner-local."""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile

NOTICE = re.compile(r"^(?:LICENSES(?:/[^/]+)?|GPL|BSD-[123]-Clause|README[.]license|(?:AUTHORS|COPYING|COPYRIGHT|LICENSE|NOTICE)(?:[._-][^/]+)?)$", re.I)
MAX_ARCHIVE = 64 << 20
MAX_NOTICE = 1 << 20

def extract_notices(archive, dest, required):
    found = set()
    with tarfile.open(archive, "r:*") as files:
        for member in files:
            parts = PurePosixPath(member.name).parts
            if len(parts) < 2 or not member.isfile() or any(v in (".", "..", "/") for v in parts):
                continue
            name = "/".join(parts[1:])
            if not NOTICE.fullmatch(name):
                continue
            if member.size == 0 and name not in required:
                continue
            if name in found or not 1 <= member.size <= MAX_NOTICE:
                raise ValueError(f"duplicate or invalid source notice: {name}")
            destfile = dest/name
            destfile.parent.mkdir(parents=True, exist_ok=True)
            data = files.extractfile(member).read(MAX_NOTICE+1)
            if len(data) != member.size:
                raise ValueError("truncated source notice")
            destfile.write_bytes(data)
            found.add(name)
    if not found or not set(required) <= found:
        raise ValueError(f"source notice incomplete: {archive.name}, missing {sorted(set(required)-found)}")
    return sorted(found)

def sha(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()

if __name__ == "__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--pins", type=Path, required=True)
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--gcrypt-build-dir", type=Path)
    p.add_argument("--local-by-digest", type=Path)
    a=p.parse_args()
    sources=a.output/"sources"
    sources.mkdir(parents=True,exist_ok=True)
    mapping=json.loads(a.pins.read_bytes())
    allowed={
        "glib":["LICENSES/LGPL-2.1-only.txt","LICENSES/LGPL-2.1-or-later.txt"],
        "libslirp":["COPYRIGHT"],
        "libgcrypt":["COPYING.LIB","AUTHORS"],
        "libgpg-error":["COPYING.LIB"],
    }
    receipt={}
    for name,pin in mapping.items():
        if not re.fullmatch(r"[a-z0-9-]+",name) or not re.fullmatch(r"[a-f0-9]{64}",pin["sha256"]):
            raise ValueError("malformed source pin")
        if not re.match(r"^https://(?:codeload[.]github[.]com|gnupg[.]org|ftp[.]gnu[.]org|www[.]cairographics[.]org)/",pin["url"]):
            raise ValueError("unexpected source URL protocol or origin")
        file=sources/(name+(".tar.bz2" if pin.get("file","").endswith(".bz2") else ".tar.gz"))
        if a.local_by_digest:
            shutil.copyfile(a.local_by_digest/pin["sha256"],file)
        elif a.gcrypt_build_dir and "file" in pin:
            shutil.copyfile(a.gcrypt_build_dir/pin["file"],file)
        else:
            subprocess.run(["curl","-fsSL","--retry","2","--max-filesize",str(MAX_ARCHIVE),pin["url"],"-o",file],check=True)
        if not 0 < file.stat().st_size <= MAX_ARCHIVE or ("bytes" in pin and file.stat().st_size != pin["bytes"]) or sha(file)!=pin["sha256"]:
            raise ValueError(f"{name} source archive does not match the reviewed pin")
        receipt[name]={"sha256":pin["sha256"],"url":pin["url"],"archive":file.name,
                       "notices":extract_notices(file,a.output/"notices"/name,allowed.get(name,[]))}
    (a.output/"sources.json").write_text(json.dumps(receipt,sort_keys=True,indent=2)+"\n")
