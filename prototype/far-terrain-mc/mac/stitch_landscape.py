"""Morph a PFL1 landscape's upload copy towards its surrounding coarse mesh."""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np


class Grid:
    def __init__(self, words):
        self.words = words
        self.x,self.z = map(int,words[4:6].view('<i4'))
        self.width,self.depth,self.pitch,self.nx,self.nz = map(int,words[6:11])
        self.cells = words[int(words[11]):int(words[18])].reshape(self.nz,self.nx,4)

    def height(self, x, z, canopy=False, virtual=None):
        # Positions are absolute World X/Z. Interpolate directly in signed 1/64-block units.
        fx=(x-self.x)/self.pitch-.5
        fz=(z-self.z)/self.pitch-.5
        i=np.floor(fx).astype(np.int64); j=np.floor(fz).astype(np.int64)
        u=fx-i; v=fz-j
        corners=[]
        for dx,dz in ((0,0),(1,0),(0,1),(1,1)):
            word=self.cells[np.clip(j+dz,0,self.nz-1),np.clip(i+dx,0,self.nx-1),0]
            packed=word>>16 if canopy else word&65535
            q=packed.astype('<u2').view('<i2').astype('f8')
            if virtual is not None:
                outside=(i+dx<0)|(i+dx>=self.nx)|(j+dz<0)|(j+dz>=self.nz)
                if np.any(outside):
                    vx=self.x+(i+dx+.5)*self.pitch
                    vz=self.z+(j+dz+.5)*self.pitch
                    q=np.where(outside,virtual.height(vx,vz),q)
            corners.append(q)
        a,b,c,d=corners
        return np.where(u+v<1.,a+u*(b-a)+v*(c-a),d+(1.-u)*(c-d)+(1.-v)*(b-d))

    def canopy_allowed(self,x,z):
        i=np.clip(np.floor((x-self.x)/self.pitch).astype(np.int64),0,self.nx-1)
        j=np.clip(np.floor((z-self.z)/self.pitch).astype(np.int64),0,self.nz-1)
        w=self.cells[j,i,0]
        g=(w&65535).astype('<u2').view('<i2')
        t=(w>>16).astype('<u2').view('<i2')
        return ((self.cells[j,i,3]&255)!=0)&(t>g)


def stitched_words(middle, distant):
    words=np.array(middle.words,copy=True)
    result=Grid(words)
    band=min(2.*distant.pitch, .25*min(middle.width,middle.depth))
    for z0 in range(0,middle.nz,64):
        rows=slice(z0,min(z0+64,middle.nz))
        x=(np.arange(middle.nx)+.5)*middle.pitch
        z=(np.arange(rows.start,rows.stop)+.5)*middle.pitch
        edge=np.minimum(np.minimum(x,middle.width-x)[None,:],np.minimum(z,middle.depth-z)[:,None])
        estimated=(middle.cells[rows,:,3]>>30)==3
        iz,ix=np.nonzero((edge<band)&estimated)
        if not iz.size:continue
        alpha=np.clip(edge[iz,ix]/band,0.,1.)
        keep=alpha*alpha*(3.-2.*alpha)
        remote=distant.height(middle.x+x[ix],middle.z+z[iz])
        src=middle.cells[iz+z0,ix,0]
        ground=(src&65535).astype('<u2').view('<i2').astype('f8')
        top=(src>>16).astype('<u2').view('<i2').astype('f8')
        # Match Java half-up rounding for positive and negative heights alike.
        def pack(h):
            return np.floor(h+(1.-keep)*(remote-h)+.5).astype('<i4').astype('<u4')&65535
        result.cells[iz+z0,ix,0]=pack(ground)|(pack(top)<<16)
    gx,gz=(middle.nx+15)//16,(middle.nz+15)//16
    start=int(words[18])+3*int(words[19])
    bounds=words[start:start+gx*gz].reshape(gz,gx)
    for z in range(0,middle.nz,16):
        for x in range(0,middle.nx,16):
            box=result.cells[z:z+17,x:x+17]
            packed=box[:,:,0][box[:,:,3]>>31!=0]
            if not packed.size:
                bounds[z//16,x//16]=0x80007fff
                continue
            ground=(packed&65535).astype('<u2').view('<i2')
            top=(packed>>16).astype('<u2').view('<i2')
            lo=min(int(ground.min()),int(top.min()))
            hi=max(int(ground.max()),int(top.max()))
            bounds[z//16,x//16]=(lo&65535)|((hi&65535)<<16)
    return words


def knots(grid, fixed, along_x, lo, hi):
    # Along one rectangle edge both mesh surfaces are piecewise affine. Include cell ownership
    # edges for canopy flags, grid-center lines and intersections with the u+v=1 diagonals.
    oa,of=(grid.x,grid.z) if along_x else (grid.z,grid.x)
    f=(fixed-of)/grid.pitch-.5
    fraction=f-np.floor(f)
    positions=[]
    for shift in (0.,.5,1.5-fraction):
        i=np.arange(np.floor((lo-oa)/grid.pitch)-2,np.ceil((hi-oa)/grid.pitch)+2)
        x=oa+(i+shift)*grid.pitch
        positions.extend(x[(x>lo)&(x<hi)])
    return positions


def edge_stats(mid, distant, virtual_rim=False):
    sides={}
    for name,along_x,fixed,lo,hi in (
        ('north',True,mid.z,mid.x,mid.x+mid.width),('south',True,mid.z+mid.depth,mid.x,mid.x+mid.width),
        ('west',False,mid.x,mid.z,mid.z+mid.depth),('east',False,mid.x+mid.width,mid.z,mid.z+mid.depth)):
        k=np.unique([lo,hi,*knots(mid,fixed,along_x,lo,hi),*knots(distant,fixed,along_x,lo,hi)])
        def points(t):
            line=np.full_like(t,fixed)
            return (t,line) if along_x else (line,t)
        def differences(t):
            coords=points(t)
            virtual=distant if virtual_rim else None
            g=mid.height(*coords,virtual=virtual); c=mid.height(*coords,canopy=True,virtual=virtual)
            far=distant.height(*coords)
            return g-far,c-far,c-g
        diff_g,diff_c,cg=differences(k)
        mask=mid.canopy_allowed(*points((k[:-1]+k[1:])*.5))
        # If canopy and ground cross, the midpoint of their lines may become the upper surface's minimum.
        roots=(cg[:-1]*cg[1:]<0)&mask
        if np.any(roots):
            r=k[:-1][roots]+np.diff(k)[roots]*(cg[:-1][roots]/(cg[:-1][roots]-cg[1:][roots]))
            k=np.unique(np.r_[k,r])
            diff_g,diff_c,cg=differences(k)
            mask=mid.canopy_allowed(*points((k[:-1]+k[1:])*.5))
        best=np.maximum(diff_g,diff_c)
        left=np.where(mask,best[:-1],diff_g[:-1])/64
        right=np.where(mask,best[1:],diff_g[1:])/64
        # Integral of |a linear function| over each segment, including zero-crossings.
        a,b=np.abs(left),np.abs(right)
        mean=(a+b)/2
        switch=left*right<0
        mean[switch]=(a[switch]**2+b[switch]**2)/(2*(a[switch]+b[switch]))
        pos=int(np.argmax(np.maximum(a,b)))
        worst=k[pos] if a[pos]>=b[pos] else k[pos+1]
        x,z=points(np.asarray(worst))
        sides[name]={'length_blocks':hi-lo,'affine_segments':len(left),
            'ground_max_abs_blocks':float(np.abs(diff_g).max()/64),
            'visible_top_max_abs_blocks':float(np.maximum(a,b).max()),
            'visible_top_mean_abs_blocks':float(np.dot(mean,np.diff(k))/(hi-lo)),
            'witness_world_xz':[float(x),float(z)]}
    return {'sides':sides,'max_abs_blocks':max(v['visible_top_max_abs_blocks'] for v in sides.values()),
            'mean_abs_blocks':sum(v['visible_top_mean_abs_blocks']*v['length_blocks'] for v in sides.values())/
                              sum(v['length_blocks'] for v in sides.values())}


def real_to_apron(real, upload):
    """At the original rectangle, directions share triangles; test both ownership decisions."""
    dx=(real.x-upload.x)//upload.pitch;dz=(real.z-upload.z)//upload.pitch
    if (real.pitch!=upload.pitch or min(dx,dz)<=0 or dx+real.nx>=upload.nx or dz+real.nz>=upload.nz):
        raise ValueError('expected an observed rectangle strictly inside a same-pitch apron')
    core=upload.cells[dz:dz+real.nz,dx:dx+real.nx]
    estimated=(upload.cells[:,:,3] & (1<<30))!=0
    flags_overlap=estimated[dz:dz+real.nz,dx:dx+real.nx]
    sides={}
    for name,along_x,fixed,lo,hi in (
        ('north',True,real.z,real.x,real.x+real.width),('south',True,real.z+real.depth,real.x,real.x+real.width),
        ('west',False,real.x,real.z,real.z+real.depth),('east',False,real.x+real.width,real.z,real.z+real.depth)):
        k=np.unique([lo,hi,*knots(upload,fixed,along_x,lo,hi)])
        m=(k[:-1]+k[1:])*.5
        def points(t,offset=0.):
            f=np.full_like(t,fixed+offset)
            return (t,f) if along_x else (f,t)
        qa=upload.canopy_allowed(*points(m,-.25*upload.pitch))
        qb=upload.canopy_allowed(*points(m,.25*upload.pitch))
        gt=upload.height(*points(k),canopy=True)-upload.height(*points(k))
        delta=np.where(qa!=qb,np.maximum.reduce((np.zeros(len(m)),gt[:-1],gt[1:])),0.)/64
        sides[name]={'max_visible_jump_blocks':float(delta.max()),
                     'segments_with_different_layer_ownership':int(np.count_nonzero(qa!=qb))}
    assets=lambda g:g.words[int(g.words[12]):int(g.words[11])]
    return {'scope':'Same X/Z with both one-sided layer-ownership choices on the original observed rectangle. Both sides use the same triangle vertices.',
            'core_records_matching_raw_native':bool(np.array_equal(core,real.cells)),
            'state_sprites_and_biome_palette_identical':bool(np.array_equal(assets(upload),assets(real))),
            'observed_cells':real.nx*real.nz,'observed_marked_estimated':int(flags_overlap.sum()),
            'apron_cells':upload.nx*upload.nz-real.nx*real.nz,
            'apron_marked_estimated':int(estimated.sum()-flags_overlap.sum()),'sides':sides,
            'max_visible_jump_blocks':max(v['max_visible_jump_blocks'] for v in sides.values())}


def read(path):
    return Grid(np.memmap(path,mode='r',dtype='<u4'))


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--mid',type=Path,required=True);p.add_argument('--far',type=Path,required=True)
    p.add_argument('--report',type=Path,required=True)
    p.add_argument('--native-pfl',type=Path,help='same-pitch observed rectangle before adding an apron')
    p.add_argument('--native-error',type=Path,help='native center accuracy JSON for this exact uploaded pair')
    a=p.parse_args();original=read(a.mid);far=read(a.far)
    stitched=Grid(stitched_words(original,far))
    report={'scope':'Geometry of the proxy-to-proxy join on the four one-sided mathematical boundaries; not an error relative to Minecraft.',
            'method':'Compare affine ground and eligible canopy triangles with the distant ground triangle at identical boundary X/Z. Evaluate both limits at cell-ownership changes, triangle breakpoints and canopy/ground crossings. Virtual vertices outside the center grid take the distant ground plane at their true, unclamped world coordinates for both layers. Mean is the arclength-weighted integral of absolute vertical separation.',
            'band_blocks':min(2.*far.pitch,.25*min(original.width,original.depth)),
            'original_mid_sha256':hashlib.sha256(original.words).hexdigest(),
            'far_sha256':hashlib.sha256(far.words).hexdigest(),
            'uploaded_mid_sha256':hashlib.sha256(stitched.words).hexdigest(),
            'before':edge_stats(original,far),'after_vertex_morph_only':edge_stats(stitched,far),
            'after':edge_stats(stitched,far,virtual_rim=True)}
    if a.native_pfl is not None:
        report['observed_to_apron_join']=real_to_apron(read(a.native_pfl),stitched)
    if a.native_error is not None:
        data=json.loads(a.native_error.read_text())
        if (data['pfl_sha256']!=report['original_mid_sha256'] or
                data['stitched_with_far_sha256']!=report['far_sha256']):
            raise ValueError('native error report is from a different uploaded pair')
        report['observed_column_centers']={'metric':'Native height comparison, separate from mesh-edge separation.',
                                           **data['outside_exact']}
    a.report.parent.mkdir(parents=True,exist_ok=True)
    a.report.write_text(json.dumps(report,indent=2)+'\n')
    print('before max/mean:',report['before']['max_abs_blocks'],report['before']['mean_abs_blocks'],
          'after:',report['after']['max_abs_blocks'],report['after']['mean_abs_blocks'])
