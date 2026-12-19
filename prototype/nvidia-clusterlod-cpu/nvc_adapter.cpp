// SPDX-License-Identifier: MIT
// PrismBounce scratch CPU-only adapter. Third-party implementation used verbatim.
#include "meshoptimizer.h"
#include "meshopt_clusterlod.h"
#include <algorithm>
#include <array>
#include <bit>
#include <cfloat>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <map>
#include <stdexcept>
#include <vector>
#include <string>

struct InputHeader {
  char tag[4]; uint32_t n; std::array<int32_t,3> owner;
  uint32_t material; int8_t axis, orientation; uint16_t reserved; std::array<int32_t,4> matrix; uint32_t tint;
};
struct InputTriangle { std::array<std::array<float,3>,3> p; std::array<std::array<float,2>,3> uv; uint32_t material, primitive, rank; };
using Vertex=std::array<float,5>;
struct Cluster { int source; clodBounds bounds; std::vector<unsigned> indices; size_t vertices; };
struct Group { clodGroup sdk; std::vector<Cluster> clusters; };
static_assert(sizeof(InputHeader)==48 && sizeof(InputTriangle)==72 && std::endian::native==std::endian::little);

template<class T> void read(std::ifstream& f,T& a) {
  if(!f.read(reinterpret_cast<char*>(&a),sizeof(T))) throw std::runtime_error("short NVC1 read");
}
void check(bool ok,const char* why) { if(!ok) throw std::runtime_error(why); }
template<class T> void arr(std::ostream& out,const T& x) {out<<'['; size_t i=0; for(auto v:x){if(i++)out<<',';out<<v;} out<<']';}
void sb(std::ostream& out,clodBounds b) {
  out<<"{\"center\":";arr(out,b.center);out<<",\"radius\":"<<b.radius<<",\"error\":"<<b.error<<"}";
}

int main(int argc,char** argv) try {
  check(argc==5,"usage: nvc_adapter INPUT.nvc OUTPUT.json raw|repeat|strict-repeat <maxTriangles>");
  const std::string profile(argv[3]);check(profile=="raw" || profile=="repeat" || profile=="strict-repeat","unknown UV profile");bool guarded=profile=="strict-repeat";bool repeat=profile!="raw";
  const unsigned tmax=static_cast<unsigned>(std::stoul(argv[4]));check(tmax>=8&&tmax<=256,"triangle cap outside validated range");
  std::ifstream f(argv[1],std::ios::binary);InputHeader h{};read(f,h);
  check(std::string(h.tag,4)=="NVC1" && h.n>0 && h.n<1000000 && h.axis>=0 && h.axis<3 && (h.orientation==-1 || h.orientation==1),"NVC1 header");
  std::vector<InputTriangle> triangles(h.n);for(auto& t:triangles)read(f,t);
  check(f.peek()==EOF,"NVC1 unexpected trailing bytes");
  std::vector<unsigned> indices;std::vector<Vertex> verts;
  std::map<Vertex,unsigned> remap;std::map<uint32_t,unsigned> sourceId;
  int a=0,b=1;if(h.axis==0){a=1;b=2;}else if(h.axis==1){a=0;b=2;}
  std::array<float,3> origin{};
  for(int j=0;j<3;++j)origin[j]=float(h.owner[j])*16;
  for(const auto& t:triangles){
    check(t.material==h.material && sourceId.emplace(t.primitive, t.rank).second,"material or primitive mismatch");
    check(t.p[0][int(h.axis)]==t.p[1][int(h.axis)] && t.p[1][int(h.axis)]==t.p[2][int(h.axis)],"non-planar partition");
    const auto cross=(t.p[1][a]-t.p[0][a])*(t.p[2][b]-t.p[0][b])-(t.p[2][a]-t.p[0][a])*(t.p[1][b]-t.p[0][b]);
    check(std::isfinite(cross) && (h.axis==1?-cross:cross)*h.orientation>0,"partition winding or degeneracy");
    std::array<float,2> offset{};
    for(int i=0;i<3;++i){
      const auto& p=t.p[i];const auto& q=t.uv[i];check(std::all_of(p.begin(),p.end(),[](auto v){return std::isfinite(v);}) && std::all_of(q.begin(),q.end(),[](auto v){return std::isfinite(v);}),"nonfinite triangle");
      float x=p[a]-origin[a], y=p[b]-origin[b];
      std::array<float,2> chart{x*h.matrix[0]+y*h.matrix[2],x*h.matrix[1]+y*h.matrix[3]};
      for(int j=0;j<2;++j){
        float d=chart[j]-q[j];check(std::abs(d-std::round(d))<=1e-5,"raw UV not integer-equivalent to chart");
        if(i==0)offset[j]=std::round(d); else check(std::abs(d-offset[j])<=1e-5,"chart offset not per triangle");
      }
      Vertex key{p[0]-origin[0],p[1]-origin[1],p[2]-origin[2],repeat?chart[0]:q[0],repeat?chart[1]:q[1]};
      auto w=remap.try_emplace(key,static_cast<unsigned>(verts.size()));
      if(w.second)verts.push_back(key); indices.push_back(w.first->second);
    }
  }
  const float weight[2]={1.f,1.f};std::vector<Group> groups;
  clodConfig config=clodDefaultConfigRT(tmax);
  std::vector<unsigned char> locks(verts.size());
  std::size_t boundaryCount=0;
  if(guarded){
    // This independent profile takes ONE true plane, with exact face and loop boundaries.
    // Ray direction/material/owner were split and authenticated by the NVC1 producer.
    for(auto& v:verts)check(v[h.axis]==verts.front()[h.axis],"guarded input spans more than one plane");
    std::map<std::pair<unsigned,unsigned>,int> edgeUses;
    for(std::size_t k=0;k<indices.size();k+=3)
      for(int i=0;i<3;++i){const unsigned j=indices[k+i],m=indices[k+(i+1)%3];auto key=std::pair{std::min(j,m),std::max(j,m)};edgeUses[key]++;}
    for(auto [uv,c]:edgeUses){
      check(c<=2,"nonmanifold edge, keep native");
      if(c==1){locks[uv.first]=locks[uv.second]=meshopt_SimplifyVertex_Lock|meshopt_SimplifyVertex_Protect;++boundaryCount;}
    }
    check(boundaryCount>0,"closed/non-plane mesh must remain native");
    config.simplify_permissive=false;
    config.simplify_fallback_permissive=false;
    config.simplify_fallback_sloppy=false;
    config.simplify_preserve_folds=true;
    config.simplify_dilate_borders=false;
  }

  // Do not alter the NVIDIA configuration: this is a candidate producer, never a rendering admission.
  clodMesh m{indices.data(),indices.size(),verts.size(),verts[0].data(),sizeof(Vertex),verts[0].data()+3,sizeof(Vertex),guarded?locks.data():nullptr,weight,2,0};
  clodBuild(config,m,[&](clodGroup group,const clodCluster* values,size_t count)->int {
    Group g{group,{}}; check(count>0,"callback without clusters");
    for(size_t c=0;c<count;++c) {
      const auto& v=values[c]; check(v.refined < static_cast<int>(groups.size()),"generating group not yet emitted");
      check(v.index_count>0 && v.index_count%3==0,"output cluster shape");
      Cluster x{v.refined,v.bounds,{v.indices,v.indices+v.index_count},v.vertex_count};
      check(std::all_of(x.indices.begin(),x.indices.end(),[&](unsigned i){return i<verts.size();}),"upstream cluster index out of range");
      g.clusters.push_back(std::move(x));
    }
    const auto id=static_cast<int>(groups.size());groups.push_back(std::move(g));return id;
  });
  check(!groups.empty(),"zero groups");
  std::map<int, std::array<size_t,4>> levels;
  std::ofstream o(argv[2]);check(bool(o),"could not write candidate receipt");
  o<<std::setprecision(9)<<"{\"schema\":\"prism-nvidia-clod-candidate-v1\",\"source\":\"vk_lod_clusters 5da505b45074243de8656f8f05ae63b64cec2211\",\"meshoptimizer\":"<<MESHOPTIMIZER_VERSION<<",\"profile\":\""<<profile<<"\",\"renderer_admitted\":false,\"max_triangles\":"<<tmax<<",\"owner\":";arr(o,h.owner);
  o<<",\"owner_world_origin\":";arr(o,origin);o<<",\"mtl\":"<<h.material<<",\"tint\":"<<h.tint<<",\"axis\":"<<int(h.axis)<<",\"orientation\":"<<int(h.orientation)<<",\"uv_integer_chart_matrix\":";arr(o,h.matrix);o<<",\"boundary_locked_edges\":"<<boundaryCount<<",\"input_triangles\":"<<triangles.size()<<",\"vertices_local_pos_uv\":[";
  for(size_t i=0;i<verts.size();++i){if(i)o<<',';arr(o,verts[i]);}
  o<<"],\"input_indices\":";arr(o,indices);o<<",\"input_primitive_ranks\":[";
  for(size_t i=0;i<triangles.size();++i){if(i)o<<',';o<<'['<<triangles[i].primitive<<','<<triangles[i].rank<<']';}
  o<<"],\"groups\":[";
  for(size_t gi=0;gi<groups.size();++gi) {
    if(gi)o<<','; const Group& g=groups[gi];auto& L=levels[g.sdk.depth];bool terminal=g.sdk.simplified.error==FLT_MAX;
    ++L[0];L[1]+=g.clusters.size();L[2]+=terminal;
    o<<"{\"id\":"<<gi<<",\"depth\":"<<g.sdk.depth<<",\"terminal\":"<<(terminal?"true":"false")<<",\"simplified\":";sb(o,g.sdk.simplified);o<<",\"clusters\":[";
    for(size_t ci=0;ci<g.clusters.size();++ci) {
      if(ci)o<<',';const auto& cl=g.clusters[ci]; L[3]+=cl.indices.size()/3;
      o<<"{\"refined\":"<<cl.source<<",\"triangles\":"<<cl.indices.size()/3<<",\"vertex_count\":"<<cl.vertices<<",\"sphere\":";sb(o,cl.bounds);
      std::array<float,3> b0{FLT_MAX,FLT_MAX,FLT_MAX},b1{-FLT_MAX,-FLT_MAX,-FLT_MAX};
      for(unsigned ix:cl.indices)for(int j=0;j<3;++j){
        const float t=verts[ix][j]+origin[j];b0[j]=std::min(b0[j],t);b1[j]=std::max(b1[j],t);
      }
      o<<",\"aabb_world_lo\":";arr(o,b0);o<<",\"aabb_world_hi\":";arr(o,b1);o<<",\"indices\":";arr(o,cl.indices);o<<'}';
    }
    o<<"]}";
  }
  o<<"],\"levels\":[";size_t l=0;
  for(auto [i,x]:levels){if(l++)o<<',';o<<"{\"depth\":"<<i<<",\"groups\":"<<x[0]<<",\"clusters\":"<<x[1]<<",\"terminal_groups\":"<<x[2]<<",\"triangles\":"<<x[3]<<'}';}
  o<<"],\"input_bytes\":"<<sizeof(InputHeader)+sizeof(InputTriangle)*triangles.size()<<"}\n";
  check(bool(o),"candidate write failed");return 0;
} catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}
