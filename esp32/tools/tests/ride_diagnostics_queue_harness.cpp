// Run the production enqueue path with deterministic RTOS failure injection.
#include "../../lib/ride_diagnostics/ride_diagnostics.hpp"
#include "../../lib/ride_diagnostics/ride_diagnostics_queue_policy.hpp"
#include <atomic>
#include <cassert>
#include <deque>
#include <functional>

using namespace ride_diagnostics;
using queue_policy::DropReason;
struct QueuedEvent { uint32_t sequence; bool critical; };
struct Queue { unsigned capacity; std::deque<QueuedEvent> events; };
using QueueHandle_t = Queue *;
using BaseType_t = int;
using UBaseType_t = unsigned;
constexpr int pdTRUE = 1, pdFALSE = 0;
Queue normal{kNormalQueueCapacity, {}}, critical{kCriticalQueueCapacity, {}};
QueueHandle_t normalQueue = &normal, criticalQueue = &critical;
bool mutexAvailable = true;
unsigned mutationLockAttempts = 0;
int mutexStorage = 1;
int *queueMutationMutex = &mutexStorage;
std::atomic<uint32_t> enqueued{0}, dropped{0};
std::atomic<bool> recorderWriterReady{true};
std::atomic<uint16_t> normalQueueCriticalCount{0}, maxQueueDepth{0};
constexpr std::size_t kDropReasonCount = static_cast<std::size_t>(DropReason::Count);
std::atomic<uint32_t> dropsByReason[kDropReasonCount]{};
std::function<void()> afterNormalPeek;
std::function<void()> duringLockWait;
unsigned wakes=0;
int task=1; int *writerTaskHandle=&task;
void xTaskNotifyGive(int *) { ++wakes; }
int xSemaphoreTake(int *, int timeout) { assert(timeout >= 0 && timeout <= 1); ++mutationLockAttempts; if (!mutexAvailable && timeout && duringLockWait) duringLockWait(); return mutexAvailable ? pdTRUE : pdFALSE; }
void xSemaphoreGive(int *) { assert(mutexAvailable); }
UBaseType_t uxQueueMessagesWaiting(QueueHandle_t q) { return q->events.size(); }
UBaseType_t uxQueueSpacesAvailable(QueueHandle_t q) { return q->capacity - q->events.size(); }
BaseType_t xQueueSend(QueueHandle_t q, const QueuedEvent *e, int timeout) {
  assert(timeout == 0);
  if (q->events.size() == q->capacity) return pdFALSE;
  q->events.push_back(*e); return pdTRUE;
}
BaseType_t xQueueReceive(QueueHandle_t q, QueuedEvent *e, int) {
  if (q->events.empty()) return pdFALSE;
  *e = q->events.front(); q->events.pop_front(); return pdTRUE;
}
BaseType_t xQueuePeek(QueueHandle_t q, QueuedEvent *e, int) {
  const bool found = !q->events.empty();
  if (found) *e = q->events.front();
  if (q == normalQueue && afterNormalPeek) {
    auto hook = std::move(afterNormalPeek); afterNormalPeek = {};
    hook();
  }
  return found ? pdTRUE : pdFALSE;
}
UBaseType_t queuedDepth() { return normal.events.size() + critical.events.size(); }
// The production writer reports its phases to the runtime watchdog; the host
// harness only needs those calls to compile.
namespace runtime_watchdog_diagnostics {
enum class Role { RideDiagnosticsWriter };
enum class Phase { Waiting, DiagnosticsWrite, DiagnosticsFlush, DiagnosticsRecovery };
inline void registerCurrentTask(Role, Phase) {}
inline void notePhase(Role, Phase, uint32_t = 0) {}
inline void heartbeat(Role, uint32_t = 0) {}
} // namespace runtime_watchdog_diagnostics

// PRODUCTION_FUNCTIONS

unsigned count(DropReason reason) { return dropsByReason[static_cast<unsigned>(reason)].load(); }
void reset() {
  normal.events.clear(); critical.events.clear();
  normalQueue = &normal; criticalQueue = &critical;
  queueMutationMutex = &mutexStorage; mutexAvailable = true;
  mutationLockAttempts = 0;
  afterNormalPeek = {};
  duringLockWait = {}; wakes=0; recorderWriterReady=true;
  enqueued = dropped = maxQueueDepth = normalQueueCriticalCount = 0;
  for (auto &counter : dropsByReason) counter = 0;
}
int main() {
  QueuedEvent ordinary{1, false}, important{2, true};
  recorderWriterReady=false;
  assert(enqueue(ordinary) && wakes==0 && dropped==0);
  reset();
  // Release a preempted consumer inside the one-tick admission budget.
  mutexAvailable = false;
  duringLockWait = [] { mutexAvailable = true; };
  assert(enqueue(ordinary) && dropped == 0 && wakes == 1);
  reset();
  mutexAvailable = false;
  assert(enqueue(ordinary) && enqueue(important));
  assert(queuedDepth() == 2 && dropped == 0 && wakes == 2);
  reset();
  // Wi-Fi readiness publishes a five-record lifecycle checkpoint. The
  // reserved lane can already be full when the last stack sample arrives.
  for (uint32_t i=0; i<kCriticalQueueCapacity; ++i) {
    QueuedEvent prior{i, true};
    assert(enqueue(prior));
  }
  for (uint32_t i=48; i<=52; ++i) {
    mutexAvailable = i != 52;
    QueuedEvent point{i, true};
    assert(enqueue(point));
  }
  assert(normalQueueCriticalCount == 5 && normal.events.back().sequence == 52);
  assert(dropped == 0 && wakes == kCriticalQueueCapacity + 5);
  reset();
  // Wake on the 1.75: clock anchor (0), startup (1..10), eleven sleep
  // records (11..21), acceptance, ready (23), health and BLE reconnect.
  // Stall the writer through the entire burst, including the first ACKs.
  for (uint32_t i=0; i<32; ++i) {
    QueuedEvent event{i, i==0 || i==23};
    assert(enqueue(event));
  }
  assert(dropped == 0 && queuedDepth() == 32);
  for (uint32_t i=0; i<32; ++i) {
    QueuedEvent next{};
    QueueHandle_t lane = nullptr;
    assert(peekNextEvent(next, lane) && next.sequence == i);
    assert(xQueueReceive(lane, &next, 0) == pdTRUE);
  }
  reset();
  for (unsigned i=0; i<kNormalQueueCapacity; ++i) assert(enqueue(ordinary));
  for (unsigned i=0; i<kCriticalQueueCapacity; ++i) assert(enqueue(important));
  mutexAvailable = false;
  assert(!enqueue(important) && queuedDepth() == kQueueCapacity);
  assert(dropped == 1 && count(DropReason::QueueBusy) == 1);
  assert(normalQueueCriticalCount == 0);
  assert(count(DropReason::NormalEvicted) == 0 && mutationLockAttempts == kQueueCapacity + 1);
  reset(); normalQueue = nullptr;
  assert(!enqueue(ordinary) && count(DropReason::QueueUnavailable) == 1);
  reset();
  for (unsigned i=0; i<kNormalQueueCapacity; ++i) assert(enqueue(ordinary));
  assert(!enqueue(ordinary) && count(DropReason::QueueFull) == 1);
  reset();
  for (unsigned i=0; i<kCriticalQueueCapacity; ++i) assert(enqueue(important));
  assert(enqueue(important));
  assert(normalQueueCriticalCount == 1);
  assert(enqueue(ordinary));
  assert(normal.events.size() == 2 && normal.events.back().critical == false);
  assert(dropped == 0 && count(DropReason::CriticalSpill) == 0);
  assert(count(DropReason::QueueFull) == 0);
  reset();
  for (unsigned i=0; i<kNormalQueueCapacity; ++i) assert(enqueue(ordinary));
  for (unsigned i=0; i<kCriticalQueueCapacity; ++i) assert(enqueue(important));
  assert(enqueue(important));
  assert(count(DropReason::NormalEvicted) == 1 && normal.events.front().critical == false);
  // Mixed spill records must not suppress normal traffic or make the oldest
  // protected head record an eviction victim. Keep survivor sequence order.
  reset();
  for (unsigned i=0; i<kCriticalQueueCapacity; ++i) {
    QueuedEvent e{i+1, true}; assert(enqueue(e));
  }
  unsigned spilled = 0;
  for (unsigned i=0; i<kNormalQueueCapacity; ++i) {
    QueuedEvent e{i+9, i % 3 != 1}; assert(enqueue(e));
    if (e.critical) ++spilled;
  }
  QueuedEvent replacement{kQueueCapacity + 1, true}; assert(enqueue(replacement));
  assert(normal.events.front().sequence == 9 && normal.events.front().critical);
  assert(normal.events.back().sequence == replacement.sequence && normal.events.back().critical);
  assert(normal.events.size() == kNormalQueueCapacity);
  unsigned previous = 0;
  for (const auto &e : normal.events) {
    assert(e.sequence > previous && e.sequence != 10); previous = e.sequence;
  }
  assert(count(DropReason::NormalEvicted) == 1 && dropped == 1);
  assert(normalQueueCriticalCount == spilled + 1);
  reset();
  for (unsigned i=0; i<kQueueCapacity; ++i) assert(enqueue(important));
  assert(!enqueue(important) && count(DropReason::QueueFull) == 1);
  assert(count(DropReason::NormalEvicted) == 0);
  // The writer was preempted immediately after finding the normal lane
  // empty. A complete pair of appends may occur before its critical peek.
  for (bool criticalFirst : {false, true}) {
    reset();
    mutexAvailable = false;
    afterNormalPeek = [criticalFirst] {
      QueuedEvent a{40, criticalFirst}, b{41, !criticalFirst};
      assert(enqueue(a) && enqueue(b));
    };
    QueuedEvent observed{}; QueueHandle_t selected = nullptr;
    for (unsigned seq : {40U, 41U}) {
      assert(peekNextEvent(observed, selected) && observed.sequence == seq);
      assert(queue_policy::readyToSeal(true, observed.sequence, 41) == (seq == 41));
      assert(xQueueReceive(selected, &observed, 0) == pdTRUE);
      assert(observed.sequence == seq);
    }
    assert(queuedDepth() == 0 && dropped == 0);
  }
  reset();
  for (unsigned i=0; i<kNormalQueueCapacity; ++i) assert(enqueue(ordinary));
  mutexAvailable = false;
  assert(!enqueue(ordinary) && count(DropReason::QueueFull)==1);
  assert(queuedDepth()==kNormalQueueCapacity && dropped==1);
}
