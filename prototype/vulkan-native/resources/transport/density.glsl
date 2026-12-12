#ifdef PRISM_MEDIA
// Measure optical length in blocks at unit density. A free flight stops
// when it reaches 'target'. Visibility uses the same integral to the end.
// Density modulates particle concentration. The host medium's IOR is fixed.
float densityLength(uint region,vec3 origin,vec3 direction,float span,float target,out float travel){
#ifdef PRISM_DENSITY_GRID
    uint grid=mediumGrid(region);
    if(grid!=0u){
        travel=span;
        ivec3 size=ivec3(material[grid],material[grid+1u],material[grid+2u]);
        float cellSize=uintBitsToFloat(material[grid+6u]);
        vec3 p=(origin-scenePoint(grid+3u))/cellSize,d=direction/cellSize;
        float first=0.,last=span;
        for(int i=0;i<3;i++){
            if(d[i]==0.){
                if(p[i]<0. || p[i]>=float(size[i]))return 0.;
                continue;
            }
            float a=-p[i]/d[i],b=(float(size[i])-p[i])/d[i];
            first=max(first,min(a,b));
            last=min(last,max(a,b));
        }
        if(first>=last)return 0.;

        // Piecewise constant voxels allow exact integration without
        // stochastic shadow transmittance or a fixed ray-marching step.
        ivec3 cell=clamp(ivec3(floor(p+first*d)),ivec3(0),size-1);
        ivec3 stride=ivec3(sign(d));
        vec3 face=vec3(1.e30),stepSize=vec3(0);
        for(int i=0;i<3;i++){
            if(stride[i]==0)continue;
            float edge=float(cell[i]+max(stride[i],0));
            face[i]=(edge-p[i])/d[i];
            stepSize[i]=1./abs(d[i]);
        }
        float total=0.;
        while(first<last){
            int axis=face.x<=face.y && face.x<=face.z?0:face.y<=face.z?1:2;
            float next=clamp(face[axis],first,last);
            uint address=uint(cell.x+size.x*(cell.y+size.y*cell.z));
            uint word=material[grid+7u+address/4u];
            float density=float((word>>(8u*(address&3u)))&255u)/255.;
            float amount=density*(next-first);
            if(total+amount>target){
                travel=first+(target-total)/density;
                return target;
            }
            total+=amount;
            if(next>=last)break;
            cell[axis]+=stride[axis];
            if(cell[axis]<0 || cell[axis]>=size[axis])break;
            first=next;
            face[axis]+=stepSize[axis];
        }
        return total;
    }
#endif
    travel=min(span,target);
    return travel;
}

float densityLength(uint region,vec3 origin,vec3 direction,float span){
    float travel;
    return densityLength(region,origin,direction,span,1.e30,travel);
}
#endif
