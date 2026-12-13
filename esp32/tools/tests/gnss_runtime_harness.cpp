// Host peripherals for the production receiver + position source.
#include "position_source/gnss_receiver.hpp"
#include "gps/gps_sample_timing.hpp"
#include "power/shutdown_barrier_policy.hpp"
#include <cassert>
#include <initializer_list>
#include <atomic>
#include <cstring>
#include <cstdio>
#include <type_traits>
namespace board {
enum class GnssTransport { uart, i2c, none };
enum class GnssModule { quectelLc76g, none };
namespace gnss {
constexpr auto transport = GnssTransport::i2c;
constexpr auto module = GnssModule::quectelLc76g;
constexpr bool fitted=true, resetViaExpander=true;
constexpr unsigned uart=1, rx=2, tx=3, baud=9600, i2cCommandAddress=4,
                   i2cDataAddress=5, resetExpanderPin=7;
}
}
struct { void printf(const char *, ...) {} void println(const char *) {} } Serial;
constexpr int SERIAL_8N1=1;
struct HardwareSerial {
  explicit HardwareSerial(int) {}
  void setRxBufferSize(int) {} void begin(int,int,int,int) {}
  void updateBaudRate(int) {} int available() {return 0;} int read() {return 0;}
};
using portMUX_TYPE=int;
constexpr int pdPASS=1, pdTRUE=1, portMUX_INITIALIZER_UNLOCKED=0;
void portENTER_CRITICAL(int *) {} void portEXIT_CRITICAL(int *) {}
using TickType_t=uint32_t;
using TaskHandle_t=void*;
uint32_t clockMs=0;
uint32_t millis() {return clockMs;}
int starts=0, wakes=0, transfers=0, releases=0;
enum Mode { Idle, Refused, Busy, Reset, FailedReset };
Mode mode=Idle;
int xTaskCreatePinnedToCore(void(*)(void*),const char*,int,void*,int,void** t,int) {
  if (!starts++) return 0;
  *t=&starts;
  return pdPASS;
}
void xTaskNotifyGive(void *task) {assert(task==&starts); ++wakes;}
struct Parked {};
void vTaskSuspend(void *) {throw Parked{};}
uint32_t pdMS_TO_TICKS(uint32_t t) {return t;}
void stopDuringIO() {assert(!position_source::pollShutdownQuiescence());}
void ulTaskNotifyTake(int, uint32_t ms) {
  clockMs+=ms;
  if (mode==Idle) stopDuringIO();
}
void delay(int ms) {
  clockMs+=ms;
  if(mode==Reset || mode==FailedReset) stopDuringIO();
}
namespace waveshare_board::tca9554 {
bool configureOutput(int){return true;}
bool setPin(int,bool high) {
  if(high) ++releases;
  return !high || mode!=FailedReset;
}
}
namespace waveshare_board::i2c {
constexpr size_t STREAM_BUFFER_BYTES=1024;
bool writeBytes(int,const uint8_t*,size_t,const char*,int) {
  ++transfers;
  if (mode==Refused) {stopDuringIO(); return false;}
  return true;
}
bool readStream(int,uint8_t* data,size_t n,const char*,int) {
  ++transfers;
  if(n==4) data[1]=128; // 32 KB queued
  else {assert(n==1024); stopDuringIO();}
  return true;
}
}
struct gps_fix {
  enum { STATUS_STD=3 };
  int status=3;
  struct {bool speed=true, location=true;} valid;
  int satellites=8;
  double lat=0;
  float speed=36;
  float speed_kph() const {return speed;}
  double latitude() const {return lat;}
  double longitude() const {return 0;}
} fix;
struct NMEAGPS {
  int sat_count=0;
  enum decode_t {DECODE_COMPLETED,DECODE_CHR_INVALID};
  decode_t handle(uint8_t) {return DECODE_COMPLETED;}
  bool pending=false;
  gps_fix parsed;
  bool available() {return pending;}
  gps_fix read() {pending=false; return parsed;}
} GPS;
bool isGpsFixed=false;
struct GpsSatelliteSnapshot {};
void publishHardwareGpsRideObservation(const GpsRideObservation&) {}
struct Gps {
  GpsSampleTiming presentationSample;
  int applied=0;
  void getGPSData(const GpsSatelliteSnapshot&,uint32_t t) {
    ++applied;
    isGpsFixed=true;
    presentationSample={true,true,t,RidePositionSource::HardwareNmea};
  }
} gps;

// RECEIVER

namespace receiver = position_source::gnss_receiver;
void interval(uint32_t t, int quality, float speed=36) {
  clockMs=t;
  GPS.parsed.status=quality;
  GPS.parsed.lat+=0.0001;
  GPS.parsed.speed=speed;
  GPS.pending=true;
  receiver::drainFixes();
}

int main() {
  using namespace position_source;
  assert(pollShutdownQuiescence());
  startTask();
  assert(starts==0);
  receiver::stopRequested=false; // fresh boot
  begin();
  startTask();
  assert(!gnssStatus().readerStarted && gnssStatus().startFailures==1);
  clockMs+=999;
  assert(!applyPendingGnssFix() && starts==1 && acceptsPhonePosition(clockMs));
  ++clockMs;
  assert(!applyPendingGnssFix() && starts==2 && gnssStatus().readerStarted);
  interval(2000,3);
  interval(3000,3);
  interval(4000,2);
  assert(gnssStatus().fixStatus==2 && acceptsPhonePosition(clockMs));
  notePhonePosition(clockMs);
  assert(!applyPendingGnssFix() && !gps.applied && activeSource(clockMs)==Source::Phone);
  interval(5000,3);
  assert(!motion().moving);
  interval(6000,3);
  interval(7000,3,0);
  interval(8000,3);
  assert(!motion().moving);
  interval(9000,3);
  interval(10000,3);
  assert(motion().moving && !gps.applied);
  clockMs=12999;
  assert(applyPendingGnssFix() && gps.presentationSample.capturedAtMs==10000);
  assert(!applyPendingGnssFix());
  interval(13000,3);
  clockMs=16000;
  assert(acceptsPhonePosition(clockMs));
  gps.presentationSample.source=RidePositionSource::AuthenticatedBle;
  assert(!applyPendingGnssFix() && gps.applied==1 && !isGpsFixed);
  assert(gps.presentationSample.source==RidePositionSource::AuthenticatedBle);
  clockMs=23000;
  assert(!motion().moving && motion().lastMovementMs==13000);
  interval(UINT32_MAX-100,3);
  clockMs=5;
  assert(applyPendingGnssFix() && gps.presentationSample.capturedAtMs==UINT32_MAX-100);

  for (Mode scenario : {Idle,Refused,Busy,Reset,FailedReset}) {
    mode=scenario;
    receiver::stopRequested=false;
    receiver::stopped=false;
    transfers=releases=wakes=0;
    if(mode==Reset || mode==FailedReset) receiver::pulseReset("test");
    try {receiver::readerTask(nullptr); assert(false);} catch(Parked&) {}
    assert(wakes==1);
    if(mode==FailedReset) {
      for(int i=0;i<10;++i) assert(!pollShutdownQuiescence());
      assert(releases==4);
    } else {
      assert(pollShutdownQuiescence());
      assert(transfers==(mode==Busy ? 5 : mode==Refused ? 1 : 0));
      assert(releases==(mode==Reset ? 1 : 0));
    }
    startTask();
    assert(starts==2);
  }
  shutdown_barrier::Barrier barrier;
  barrier.request(0);
  barrier.poll(5000,false,false,false,false,false);
  assert(!barrier.permit() && barrier.failedStage()==shutdown_barrier::Stage::Drain);
}
