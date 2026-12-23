"""Make small independent rigs and a legal cross-tree skin from rig_25.glb."""
import copy
import json
from pathlib import Path
import struct
import sys


def build(source, out, count, cross):
    data=source.read_bytes()
    size,kind=struct.unpack_from('<I4s',data,12)
    assert kind==b'JSON'
    src=json.loads(data[20:20+size])
    dst=dict(src,skins=[],nodes=[],scenes=[dict(nodes=[])],
             animations=[dict(clip,channels=[]) for clip in src['animations']])
    for i in range(count):
        base=len(dst['nodes'])
        dst['scenes'][0]['nodes'].append(base)
        skin=src['skins'][0]
        dst['skins'].append(dict(skin,skeleton=base+skin['skeleton'],
                                 joints=[base+j for j in skin['joints']]))
        for node in copy.deepcopy(src['nodes']):
            if 'children' in node:
                node['children']=[base+j for j in node['children']]
            if 'skin' in node:
                node['skin']=1 if cross and i==0 else i
            dst['nodes'].append(node)
        for a,b in zip(src['animations'],dst['animations']):
            for c in copy.deepcopy(a['channels']):
                c['target']['node']+=base
                b['channels'].append(c)
    header=json.dumps(dst,separators=(',',':')).encode()
    header+=b' '*(-len(header)%4)
    tail=data[20+size:]
    out.write_bytes(struct.pack('<4sIII4s',b'glTF',2,20+len(header)+len(tail),len(header),kind)+header+tail)


if __name__=='__main__':
    src,packed,cross=map(Path,sys.argv[1:])
    build(src,packed,13,False)
    build(src,cross,13,True)
