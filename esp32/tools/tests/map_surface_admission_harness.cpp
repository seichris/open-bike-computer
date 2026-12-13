// Controlled PSRAM, LVGL and worker boundaries around the production UI owner.
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <set>
#define ESP_LOGI(...) ((void)0)
#define ESP_LOGE(...) ((void)0)
constexpr int MALLOC_CAP_SPIRAM=1, MAP_RENDER_OVERSCAN_PIXELS=16;
constexpr int LV_COLOR_FORMAT_RGB565=1, LV_COLOR_FORMAT_RGB565A8=2;
constexpr int LV_OBJ_FLAG_CLICKABLE=1, LV_OBJ_FLAG_HIDDEN=2, LV_OBJ_FLAG_EVENT_BUBBLE=4;
constexpr int LV_OBJ_FLAG_SCROLLABLE=8, LV_EVENT_DRAW_MAIN=1, drawCurrentPositionMarker=0;
using lv_obj_flag_t=int;
uint32_t nowMs=UINT32_MAX-30;
uint32_t millis(){return nowMs;}
int operation=0, failAt=0, workers=0;
std::set<void*> buffers;
int objects=0;
void *heap_caps_malloc(size_t bytes,int) {
  if(++operation==failAt) return nullptr;
  void *p=std::malloc(bytes);
  assert(p && buffers.insert(p).second);
  return p;
}
void heap_caps_free(void *p) {assert(buffers.erase(p)==1); std::free(p);}
struct lv_obj_t {void *buffer=nullptr; lv_obj_t *child=nullptr;};
lv_obj_t root, *mapTile=&root;
lv_obj_t *lv_obj_create(lv_obj_t *parent) {
  if(++operation==failAt) return nullptr;
  ++objects;
  auto *obj=new lv_obj_t;
  if(parent!=mapTile) parent->child=obj;
  return obj;
}
lv_obj_t *lv_canvas_create(lv_obj_t *parent) {return lv_obj_create(parent);}
void lv_obj_delete(lv_obj_t *obj) {
  assert(!obj->buffer || buffers.count(obj->buffer));
  if(obj->child) lv_obj_delete(obj->child);
  --objects; delete obj;
}
int lv_draw_buf_width_to_stride(int w,int){return w*2;}
void lv_canvas_set_buffer(lv_obj_t *obj,void *p,int,int,int) {
  assert(buffers.count(p)); obj->buffer=p;
}
void lv_obj_add_flag(lv_obj_t*,int){}
void lv_obj_remove_flag(lv_obj_t*,int){}
void lv_obj_remove_style_all(lv_obj_t*){}
void lv_obj_set_size(lv_obj_t*,int,int){}
void lv_obj_center(lv_obj_t*){}
int lv_pct(int v){return v;}
void lv_obj_add_event_cb(lv_obj_t*,int,int,void*){}
void updateCurrentPositionMarker(lv_obj_t*,double,bool){}
void raiseMapLayer(lv_obj_t*){}
void *bufMapScreen=nullptr, *bufMapTemp=nullptr, *bufMapForeground=nullptr;
size_t bufMapScreenSize=0, bufMapTempSize=0, bufMapForegroundSize=0;
void bindMapForegroundCanvas(lv_obj_t *obj,int w,int h) {
  lv_canvas_set_buffer(obj,bufMapForeground,w,h,LV_COLOR_FORMAT_RGB565A8);
}
struct Maps {
  bool viewPresentationApplied_=false,viewPanSettling_=false,viewExhaustionReported_=false;
  bool publishedMapFrame=false,publishedMapFound=false,framePublicationPending=false;
  bool hasVisibleProjection=false,recoveryPending_=false,isPosMoved=false,redrawMap=false;
  int visibleFrameAcceptedAtMs_=0, framePublication_=0, lastFramePresentationSignature=0;
  int lastForegroundPresentationSignature=0, projectionEpoch=0;
  struct {void reset(){}} viewPresenter;
  void invalidateRollingRasterWindow(){}
  void invalidatePinchZoomOutBackdrop(){}
  std::atomic<bool> shutdownAdmissionClosed_{false};
  uint32_t surfaceAttemptMs_=0,surfaceRetryMs_=0;
  uint16_t mapScrWidth=100,mapScrFull=100;
  lv_obj_t *canvasMap=nullptr,*canvasMapTemp=nullptr,*canvasForeground=nullptr;
  lv_obj_t *canvasArrow=nullptr,*positionOverlay=nullptr;
  void *renderWorkerTaskHandle=nullptr;
  bool startRenderWorker() {
    if(renderWorkerTaskHandle) return true;
    if(++operation==failAt) return false;
    assert(++workers==1);
    renderWorkerTaskHandle=this; return true;
  }
  bool stopRenderWorker() {
    assert(--workers==0); renderWorkerTaskHandle=nullptr; return true;
  }
  void deleteMapScrSprites() {
    lv_obj_delete(canvasMap); lv_obj_delete(canvasMapTemp);
    lv_obj_delete(canvasForeground); lv_obj_delete(positionOverlay);
    canvasMap=canvasMapTemp=canvasForeground=canvasArrow=positionOverlay=nullptr;
  }
  void createMapScrSprites();
};
// PRODUCTION
int main() {
  for(int refusal=1;refusal<=9;++refusal) {
    Maps m;
    failAt=refusal;
    for(int repeat=0;repeat<8;++repeat) {
      operation=0;
      m.createMapScrSprites();
      assert(operation==refusal && buffers.empty() && !workers && !objects);
      assert(!m.canvasMap && !m.redrawMap && !bufMapScreen && !bufMapTemp);
      assert(m.surfaceRetryMs_==(500U << (repeat<5 ? repeat : 5)));
      nowMs+=m.surfaceRetryMs_-1;
      m.createMapScrSprites();
      assert(operation==refusal);
      ++nowMs;
    }
    operation=failAt=0;
    m.shutdownAdmissionClosed_=true;
    m.createMapScrSprites();
    assert(!operation);
    m.shutdownAdmissionClosed_=false;
    m.createMapScrSprites();
    assert(m.isPosMoved && m.redrawMap && !m.surfaceRetryMs_ && workers==1);
    assert(objects==5 && buffers.size()==3);
    assert(m.canvasMap->buffer==bufMapScreen && m.canvasMapTemp->buffer==bufMapTemp);
    assert(m.canvasForeground->buffer==bufMapForeground);
    // A failed enlargement must leave the original bindings intact.
    m.mapScrWidth+=20;
    auto *old=m.canvasMap;
    operation=0; failAt=3;
    m.createMapScrSprites();
    assert(m.canvasMap==old && old->buffer==bufMapScreen && buffers.size()==3);
    assert(workers==1 && objects==5);
    nowMs+=m.surfaceRetryMs_;
    failAt=operation=0;
    m.createMapScrSprites();
    assert(m.canvasMap->buffer==bufMapScreen && buffers.size()==3);
    assert(workers==1 && objects==5);
    m.stopRenderWorker(); m.deleteMapScrSprites();
    heap_caps_free(bufMapScreen); heap_caps_free(bufMapTemp); heap_caps_free(bufMapForeground);
    bufMapScreen=bufMapTemp=bufMapForeground=nullptr;
    assert(!workers && !objects && buffers.empty());
  }
}
