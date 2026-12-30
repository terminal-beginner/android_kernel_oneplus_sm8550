from pathlib import Path
p=Path(__file__).with_name("publish.py")
s=p.read_text()
old='    tree=git("write-tree",env=e)'
new='''    manifest=zlib.decompress(base64.b64decode(pathlib.Path(__file__).with_name("manifest.b64").read_text()))
    for extra in pathlib.Path(__file__).parent.glob("extra-*.json"):
        for sha,content in json.loads(extra.read_text()).items():
            assert git("hash-object","-w","--stdin",data=zlib.decompress(base64.b64decode(content)))==sha
    objects=sorted({line.split()[1] for line in manifest.decode().splitlines() if not line.startswith("000000 ")})
    check=git("cat-file","--batch-check=%(objectname) %(objecttype)",data=("\\n".join(objects)+"\\n").encode())
    missing=[line for line in check.splitlines() if line.endswith(" missing")]
    if missing:
        print("MISSING EXPECTED BLOBS:",*missing,sep="\\n",flush=True)
        raise RuntimeError("Missing exact audited blobs; no ref changed")
    git("read-tree",PARENT,env=e)
    git("update-index","--index-info",data=manifest,env=e)
    tree=git("write-tree",env=e)'''
assert s.count(old)==1
exec(compile(s.replace(old,new),str(p),"exec"))
