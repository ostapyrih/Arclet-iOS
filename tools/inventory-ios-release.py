#!/usr/bin/env python3
"""Verify same-run source/notice and packaged component inventory before GitHub Release."""
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import sys
import zipfile

BASE = "Payload/ArcletPad.app/"
FRAMEWORKS = {
    "ArcletQemu":"qemu", "libglib_2_0_0":"glib", "libgio_2_0_0":"glib",
    "libgmodule_2_0_0":"glib", "libgobject_2_0_0":"glib", "libffi_8":"libffi",
    "libiconv_2":"libiconv", "libintl_8":"gettext-libintl", "libpixman_1_0":"pixman",
    "libslirp_0":"libslirp", "libzstd_1":"zstd", "libgcrypt_20":"libgcrypt",
    "libgpg_error_0":"libgpg-error",
}
REQUIRED = {"ArcletQemu", "libslirp_0", "libgcrypt_20", "libgpg_error_0"}
MAGICS = {"cffaedfe","cefaedfe","feedfacf","feedface","cafebabe","bebafeca","cafebabf","bfbafeca","7f454c46"}

def check(ok, text):
    if not ok:
        raise ValueError(text)

def sha(file):
    return hashlib.file_digest(file,"sha256").hexdigest()

def inventory(ipa, src, pin):
    receipt = json.loads((src/"sources.json").read_bytes())
    for name in ("arclet-ios-host-source.tar.gz","qemu-base-source-no-bios.tar.gz",
                 "arclet-qemu-build-patches.patch","QEMU-REBUILD.txt","generated-qemu-source"):
        check((src/name).exists(),f"missing corresponding source: {name}")
    root = src.resolve()
    for comp,r in receipt.items():
        relative=PurePosixPath(r["archive"])
        check(len(relative.parts)==1 and comp==re.sub(r"[^a-z0-9-]", "",comp),"unsafe source receipt name")
        source=(src/"sources"/r["archive"]).resolve(strict=True)
        check(source.is_relative_to(root),"unsafe source path")
        with source.open("rb") as f:
            check(sha(f)==r["sha256"],f"corresponding source digest mismatch: {comp}")
    images={}
    with zipfile.ZipFile(ipa) as z:
        names=z.namelist()
        check(len(names)==len(set(names)), "duplicate IPA entry")
        names_set=set(names)
        for n in names:
            parts=PurePosixPath(n).parts
            check(parts and parts[0]=="Payload" and not any(p in (".","..") for p in parts), "unsafe IPA entry")
            check(not re.search(r"[.](?:mobileprovision|p12|pfx|key)$|esp32s3.*_rom[.]bin$|diagnostic-factory",n,re.I), "forbidden payload member")
            check((z.getinfo(n).external_attr>>16)&0o170000 != 0o120000,"unexpected IPA symlink")
            if n.endswith("/"):
                continue
            with z.open(n) as stream:
                magic=stream.read(4).hex()
            if magic not in MAGICS:
                continue
            tag=PurePosixPath(n).name
            check(n in (BASE+"ArcletPad",BASE+f"Frameworks/{tag}.framework/{tag}"),f"unexpected Mach-O path: {n}")
            if tag!="ArcletPad":
                check(tag in FRAMEWORKS, f"unreviewed framework: {tag}")
                name=FRAMEWORKS[tag]
                if name!="qemu":
                    check(name in receipt, f"missing framework source: {tag}")
                    for item in receipt[name]["notices"]:
                        check(BASE+f"DependencyNotices/Upstream/{name}/{item}" in names_set, f"missing notice: {name}/{item}")
            with z.open(n) as stream: images[tag]=sha(stream)
        check(REQUIRED|{"ArcletPad"}<=images.keys(),"required runtime components absent")
        for name in ("QEMU-LICENSE","QEMU-COPYING","QEMU-COPYING.LIB","Arclet-iOS-LICENSE"):
            check(BASE+"DependencyNotices/"+name in names_set, f"missing notice: {name}")
        with z.open(BASE+"studio-s3-factory.bin") as f:
            factory=sha(f)
        check(factory==pin["factory_sha256"],"packaged guest differs from the verified producer pin")
    with ipa.open("rb") as f: ipa_hash=sha(f)
    return {"ipa_sha256":ipa_hash,"factory_sha256":factory,"guest_producer_run":pin["run"],"guest_source_commit":pin["commit"],"native_image_sha256":images,"dependency_sources":receipt}

if __name__=="__main__":
    ipa,src,pin=map(Path,sys.argv[1:])
    print(json.dumps(inventory(ipa,src,json.loads(pin.read_bytes())),sort_keys=True,indent=2))
