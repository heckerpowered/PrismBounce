"""Compile immutable atlas/biome attributes. Swamp leaf material uses the proxy's fixed tint."""
import sys,json,struct,zipfile
from pathlib import Path
from io import BytesIO
from PIL import Image
from ctypes import c_float
assets,terrain,output=map(Path,sys.argv[1:])
material=[]
with zipfile.ZipFile(assets) as z:
    palette=Image.open(BytesIO(z.read('assets/minecraft/textures/colormap/grass.png'))).convert('RGB')
    for full in json.loads(terrain.read_text())['biome_names']:
        name=full.split(':')[1];d=json.loads(z.read('data/minecraft/worldgen/biome/'+name+'.json'));fx=d.get('effects',{})
        t=max(0,min(1,c_float(d['temperature']).value));h=max(0,min(1,c_float(d['downfall']).value))
        pixel=palette.getpixel((int((1-t)*255),int((1-h*t)*255)))
        tint=int(fx.get('grass_color','#'+bytes(pixel).hex())[1:],16)
        if fx.get('grass_color_modifier')=='dark_forest':tint=((tint&0xfefefe)+0x28340a)>>1
        canopy,sprite=0,0
        if any(x in name for x in ('forest','taiga','jungle','grove','swamp')):
            canopy=12 if 'old_growth' in name or 'jungle' in name else 7
            sprite=2 if 'taiga' in name or name=='grove' else 1
        elif 'desert' in name or 'beach' in name:sprite=4
        elif 'badlands' in name:sprite=7
        elif any(x in name for x in ('snow','frozen','jagged','ice_spikes')):sprite=5
        elif 'stony' in name:sprite=3
        material.append(struct.pack('<iii',canopy,sprite,tint))
output.write_bytes(b''.join(material))
