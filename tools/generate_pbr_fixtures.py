#!/usr/bin/env python3
"""Small analytic fixtures for metallic channels and linear/sRGB emission."""
import json,struct,zlib
from pathlib import Path
from generate_material_fixtures import generate

def fixture(kind):
    data=generate('single_sided');n=struct.unpack_from('<I',data,12)[0]
    d=json.loads(data[20:20+n]);b=bytearray(data[28+n:]);m=d['materials'][0];p=m['pbrMetallicRoughness']
    def texture(rgba):
        def chunk(name,raw):return struct.pack('>I',len(raw))+name+raw+struct.pack('>I',zlib.crc32(name+raw))
        png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',1,1,8,6,0,0,0))+chunk(b'IDAT',zlib.compress(b'\0'+bytes(rgba)))+chunk(b'IEND',b'')
        idx=len(d['bufferViews']);d['bufferViews'].append(dict(buffer=0,byteOffset=len(b),byteLength=len(png)));b.extend(png);b.extend(b'\0'*(-len(b)%4))
        d['images']=[dict(bufferView=idx,mimeType='image/png')];d['textures']=[dict(source=0)];return dict(index=0)
    if kind=='packed':
        p['metallicFactor']=.8;p['roughnessFactor']=.6;p['metallicRoughnessTexture']=texture([17,64,192,255])
    elif kind=='defaults':
        del p['metallicFactor'];del p['roughnessFactor']
    elif kind in ('metal','rough_metal','dielectric'):
        p['baseColorFactor']=[.4,.2,.05,1];p['metallicFactor']=0 if kind=='dielectric' else 1;p['roughnessFactor']=.9 if kind=='rough_metal' else .5
    elif kind in ('emission','emission_texture','shared_texture','unlit_emission','emission_no_normals','emission_hdr'):
        p['baseColorFactor']=[0,0,0,1];m['emissiveFactor']=[.4,.2,.1]
        m['extensions']=dict(KHR_materials_emissive_strength=dict(emissiveStrength=2));d['extensionsUsed']=['KHR_materials_emissive_strength']
        if kind in ('emission_texture','shared_texture'):
            t=texture([128,64,192,255]);m['emissiveTexture']=t
            if kind=='shared_texture':p['baseColorTexture']=t;p['metallicRoughnessTexture']=t
        if kind=='emission_no_normals':del d['meshes'][0]['primitives'][0]['attributes']['NORMAL']
        if kind=='emission_hdr':m['emissiveFactor']=[1,.5,.25];m['extensions']['KHR_materials_emissive_strength']['emissiveStrength']=128
        if kind=='unlit_emission':m['extensions']['KHR_materials_unlit']={};d['extensionsUsed'].append('KHR_materials_unlit')
    d['buffers'][0]['byteLength']=len(b);j=json.dumps(d,separators=(',',':')).encode();j+=b' '*(-len(j)%4)
    return struct.pack('<III',0x46546c67,2,28+len(j)+len(b))+struct.pack('<I4s',len(j),b'JSON')+j+struct.pack('<I4s',len(b),b'BIN\0')+b

if __name__=='__main__':
    import argparse
    a=argparse.ArgumentParser();a.add_argument('--check',action='store_true');args=a.parse_args()
    root=Path(__file__).resolve().parents[1]/'assets/tests/pbr'
    for k in ['packed','defaults','metal','rough_metal','dielectric','emission','emission_texture','shared_texture','unlit_emission','emission_no_normals','emission_hdr']:
        path=root/(k+'.glb');data=fixture(k)
        if args.check:assert path.read_bytes()==data,k
        else:root.mkdir(parents=True,exist_ok=True);path.write_bytes(data)
