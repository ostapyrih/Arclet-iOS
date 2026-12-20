#!/usr/bin/env python3
"""Sign only the enclosing simulator fixture using throwaway keys."""
import argparse, hashlib, os, subprocess, sys, tempfile, zipfile
from pathlib import Path
p=argparse.ArgumentParser()
p.add_argument('--guest-source',required=True,type=Path)
p.add_argument('--out',required=True,type=Path)
a=p.parse_args()
root=a.guest_source.resolve(strict=True)
out=a.out.resolve()
out.mkdir(parents=True,exist_ok=True)
build=root/'.pio/studio-build/studio-s3'
factory=build/'firmware.factory.bin'
ota=build/'firmware.bin'
marker=b'arclet-studio-simulator-sntp-fixture-v1'
for image in (factory,ota):
 if marker not in image.read_bytes():raise SystemExit('Not a simulator-only guest build')
sys.path.insert(0,str(root/'os/tools'))
import arckeys
import ed25519
os.umask(0o077)
with tempfile.TemporaryDirectory(prefix='arclet-simulator-keys-') as td:
 tmp=Path(td)
 root_key=tmp/'root.seed'; system_key=tmp/'system.seed'; cert=tmp/'system.cert'
 root_seed=os.urandom(32); system_seed=os.urandom(32)
 root_key.write_text(root_seed.hex()+"\n",encoding="ascii"); system_key.write_text(system_seed.hex()+"\n",encoding="ascii")
 system_pub=tmp/'system.pub'; system_pub.write_text(ed25519.public_key(system_seed).hex()+"\n",encoding="ascii")
 arckeys.cert(str(root_key),str(system_pub),'system',str(cert))
 pack=tmp/'package'
 subprocess.run([sys.executable,str(root/'os/tools/studiorelease.py'),'--out',str(pack),'--ota',str(ota),'--factory',str(factory),'--key',str(system_key),'--cert',str(cert),'--changes-en','Isolated iPhone Simulator Store and SNTP test only'],cwd=root,check=True,env={**os.environ,'ARCLET_SIMULATOR_PACKAGE_ONLY':'1'})
 (out/'simulator-studio-root.pub').write_text(ed25519.public_key(root_seed).hex()+"\n",encoding="ascii")
 with zipfile.ZipFile(out/'simulator-studio-s3.zip','w',zipfile.ZIP_DEFLATED) as z:
  for name in ('firmware.json','firmware.json.sig','factory-studio-s3.bin','firmware-studio-s3.bin'):
   z.write(pack/name,name)
 (out/'simulator-manifest.sha256').write_text(hashlib.sha256((pack/'firmware.json').read_bytes()).hexdigest()+'\n',encoding='ascii')
