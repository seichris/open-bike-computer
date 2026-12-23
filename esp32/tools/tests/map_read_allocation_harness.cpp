#include "maps/src/mapProbeDiagnostics.hpp"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <new>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>
#include "maps/src/mapBlockFormat.cpp"
#include "maps/src/mapBlockStream.hpp"
#include "maps/src/mapPoiBlock.hpp"

static bool failNextAllocation=false, failFilename=false;
static bool failBuffer=false, failBinary=false, failValidation=false, cancelled=false;
static bool failReplacementOnCancel=false, failPoiReplacement=false;
static bool failGrid=false;
// Nonzero: the allocation this many from now fails.
static unsigned failCountdown=0;
static bool rejectPoi=false, throwPoi=false, gridSucceeds=false;
static unsigned poiCalls=0;
static unsigned liveBlocks=0, liveBuffers=0;
void *operator new(size_t count) {
  if (failCountdown!=0 && --failCountdown==0) throw std::bad_alloc();
  if (failNextAllocation) { failNextAllocation=false; throw std::bad_alloc(); }
  if (void *value=std::malloc(count)) return value;
  throw std::bad_alloc();
}
void operator delete(void *value) noexcept { std::free(value); }
void operator delete(void *value,size_t) noexcept { std::free(value); }
void *heap_caps_malloc(size_t count,unsigned) {
  if (failBuffer) return nullptr;
  void *value=std::malloc(count);
  if (value) ++liveBuffers;
  return value;
}
void trackedFree(void *value) { if (value) --liveBuffers; std::free(value); }
#define free trackedFree
#define BOARD_HAS_PSRAM 1
#define FIRMWARE_DIAGNOSTICS 0
#define ESP_LOGI(...) ((void)0)
#define ESP_LOGE(...) ((void)0)
#define ESP_LOGW(...) ((void)0)
#define MAPIO_LOG(...) ((void)0)
#define MAPIO_TIME_MS() 0U
constexpr unsigned MALLOC_CAP_SPIRAM=1;
constexpr unsigned MAX_ZOOM=18;
using String=std::string;
template<class T> using PsramAllocator=std::allocator<T>;
struct Point16 { int16_t x=0,y=0; };
struct Box { Point16 min,max; };
struct Polygon { uint16_t color=0; uint8_t maxZoom=0,typeId=0; Box bbox; std::vector<Point16> points; };
struct Polyline:Polygon { uint8_t width=1; };
// Layer decoding is a fault-injection boundary; validation and the streaming
// reader are production code.
namespace map_label_block { bool decode(const map_block_format::ValidatedBlock &,uint16_t,int &,std::string *) { return true; } }
namespace map_contour_block { bool decode(const map_block_format::ValidatedBlock &,int &,bool (*)()) { return true; } }

namespace map_poi_block {
bool decode(const map_block_format::ValidatedBlock &,Block &output,std::string *) {
  ++poiCalls;
  if (throwPoi) throw std::bad_alloc();
  if (rejectPoi) {
    if (failPoiReplacement) failNextAllocation=true;
    return false;
  }
  output.records.push_back({});
  return true;
}
}
namespace runtime_watchdog_diagnostics {
enum class Role { MapRender }; enum class Phase { MapBlockIo,MapBlockParse };
void notePhase(Role,Phase,unsigned) {}
}
std::atomic<unsigned> gMapRenderActiveSequence{0};
bool mapFilesAvailable() { return true; }
bool onMapRenderWorkerTask() { return true; }
bool shouldCancelMapRenderWork() {
  if (cancelled && failReplacementOnCancel) {
    failReplacementOnCancel=false;
    failNextAllocation=true;
  }
  return cancelled;
}
bool validateMapBlockCooperatively(const std::string &,const uint8_t *,size_t,bool &) {
  if (failValidation) throw std::bad_alloc();
  return true;
}
class Maps {
public:
  using MapFile = std::unique_ptr<char, decltype(&free)>;
  struct MapReadBuffer;
  struct MapBlock {
    map_probe_diagnostics::Code readCode = map_probe_diagnostics::Code::BlockInvalid;
    bool inView=false;
    uint8_t formatVersion=1;
    int labelData=0, contourData=0;
    bool binary=false;
    map_block_stream::Geometry geometry;
    MapBuildingVector<map_building_pages::StoredPage> buildingPageDirectory;
    std::string buildingPagesPath;
    map_poi_block::Block poiData;
    std::vector<Polygon> polygons;
    std::vector<Polyline> polylines;
    MapBlock() { ++liveBlocks; if (failFilename) { failFilename=false; failNextAllocation=true; } }
    ~MapBlock() {
      if (liveBlocks==0) { std::fputs("map block deleted twice after replacement allocation failed\n",stderr); std::exit(42); }
      --liveBlocks;
    }
  };
  bool isMapFound=false;
  unsigned idx=0;
  MapBlock *readMapBlock(String);
  // The FMD1 sidecar read has its own host tests (test_map_building_pages).
  void readBuildingPageDirectory(MapBlock *, const std::string &) {}
#ifdef REAL_BINARY_READER
  MapBlock *readMapBlockBinary(int,size_t,const std::string &,uint32_t &);
#else
  MapBlock *readMapBlockBinary(int,size_t,const std::string &,uint32_t &) {
    if (failBinary) throw std::bad_alloc();
    return new MapBlock();
  }
#endif
  void parseStrUntil(char *,char,char *) {}
  int16_t parseInt16(char *) { return 0; }
  bool parseCoords(char *,std::vector<Point16> &) { return false; }
  bool buildPolygonGrid(MapBlock *) {
    if(failGrid) throw std::bad_alloc();
    return gridSucceeds;
  }
};
// PRODUCTION_READER
#undef free
int main(int argc,char **argv) {
  assert(argc==3);
#ifdef REAL_BINARY_READER
  const std::string fault=argv[2];
  const std::string path=std::string(argv[1])+".fmb";
  struct stat info{};
  assert(::stat(path.c_str(), &info)==0);
  const size_t bytes=static_cast<size_t>(info.st_size);
  Maps maps;
  uint32_t readMs=0;
  const auto readBlock=[&](size_t size) {
    struct File { int fd; ~File() { ::close(fd); } } file{::open(path.c_str(), O_RDONLY)};
    assert(file.fd>=0);
    return maps.readMapBlockBinary(file.fd, size, path, readMs);
  };
  gridSucceeds=true;
  if (fault=="sweep") {
    // Whichever allocation fails, the caller sees it and nothing leaks.
    unsigned failures=0;
    for (unsigned allocation=1; ; ++allocation) {
      failCountdown=allocation;
      Maps::MapBlock *block=nullptr;
      try { block=readBlock(bytes); }
      catch (const std::bad_alloc &) { ++failures; assert(!liveBuffers && !liveBlocks); continue; }
      const bool untouched=failCountdown!=0;
      failCountdown=0;
      assert(untouched && block->readCode==map_probe_diagnostics::Code::Ok);
      delete block;
      break;
    }
    assert(failures>=4);
    return 0;
  }
  cancelled=fault=="cancel" || fault=="replacement";
  failReplacementOnCancel=fault=="replacement";
  rejectPoi=fault=="poi-reject" || fault=="poi-replacement";
  throwPoi=fault=="poi-allocation";
  failPoiReplacement=fault=="poi-replacement";
  failGrid=fault=="grid";
  failBuffer=fault=="buffer";
  const bool truncated=fault=="truncated";
  Maps::MapBlock *block=nullptr;
  try {
    block=readBlock(bytes+(truncated ? 1U:0U));
  } catch (const std::bad_alloc &) {
    assert(fault=="poi-allocation" || fault=="poi-replacement" ||
           fault=="replacement" || fault=="grid" || fault=="buffer");
    assert(!liveBuffers && !liveBlocks);
    return 0;
  }
  assert(fault=="poi-reject" || fault=="poi-success" || fault=="cancel" || truncated);
  const bool success=fault=="poi-success";
  assert(block->readCode==(success ? map_probe_diagnostics::Code::Ok
      : cancelled ? map_probe_diagnostics::Code::Cancelled
                  : map_probe_diagnostics::Code::BlockInvalid));
  assert(block->formatVersion==(success ? 6:1));
  assert(block->poiData.records.size()==(success ? 1U:0U));
  assert(block->binary==success);
  assert(block->geometry.polygons().size()==(success ? 1U:0U));
  assert(block->buildingPageDirectory.size()==(success ? 1U:0U));
  assert(block->buildingPagesPath==(success ? path : ""));
  // The staging buffer never outlives the read.
  assert(liveBuffers==0);
  assert(poiCalls==(cancelled || truncated ? 0U:1U));
  delete block;
#else
  String path=argv[1];
  const std::string fault=argv[2];
  failFilename=fault=="filename";
  failBinary=fault=="binary";
  failValidation=fault=="validation";
  failBuffer=fault=="buffer";
  cancelled=fault=="cancel";
  if (fault=="missing") path += "-missing";
  const bool expectException=failFilename || failBinary || failValidation || failBuffer;
  bool threw=false;
  Maps maps;
  try {
    std::unique_ptr<Maps::MapBlock> block(maps.readMapBlock(path));
    if (fault=="missing") assert(block->readCode==map_probe_diagnostics::Code::BlockNotFound);
  }
  catch (const std::bad_alloc &) { threw=true; }
  assert(threw==expectException);
#endif
  if (liveBlocks || liveBuffers) {
    std::fprintf(stderr,"allocation unwind leaked %u blocks and %u file buffers\n",liveBlocks,liveBuffers);
    return 42;
  }
}
