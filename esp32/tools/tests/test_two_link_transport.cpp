#include "ble_link_outbox.hpp"
#include "ble_session_policy.hpp"
#include "music_bond_policy.hpp"
#include <cassert>
#include <iostream>

using namespace ble_link_snapshot;

static void radioAndTransport() {
  using namespace ble_session_policy;
  using namespace ble_link_outbox;
  Registry registry;
  assert(advertising(registry, false, false, false) == Advertising::Fast);
  const auto phone = registry.admit(0, 5, 100, true);
  assert(advertising(registry, false, false, false) == Advertising::Off);
  assert(advertising(registry, true, false, false) == Advertising::Slow);
  registry.setSession(phone, Role::Owner, 101, 6);
  assert(advertising(registry, true, false, false) == Advertising::Off);
  assert(advertising(registry, true, true, false) == Advertising::Slow);
  assert(advertising(registry, true, true, true) == Advertising::Fast);
  const auto watch = registry.admit(1, 7, 200, true);
  registry.setSession(watch, Role::Watch, 201, 8);
  assert(advertising(registry, true, true, true) == Advertising::Off);
  auto first = registry.find(phone);
  auto second = registry.find(watch);
  Queues<int, 2> queues;
  int characteristic = 1;
  uint8_t bytes[] = {3, 4};
  auto send = [&](const Link &target, Kind kind, bool final = false) {
    return queues.enqueue(target, &characteristic, 1, bytes, 2, kind, final);
  };
  for (size_t i = 0; i < capacity - 1; ++i) assert(send(first, Kind::Bulk));
  assert(!send(first, Kind::Bulk));
  assert(queues.available(second, Kind::Bulk) == 7);
  assert(send(first, Kind::Control));
  assert(!send(first, Kind::Control));
  assert(send(second, Kind::Control));
  decltype(queues)::Frame next;
  assert(queues.next(next) && next.recipient.link == phone);
  const auto original = next;
  queues.complete(next, false, false);
  assert(queues.next(next) && next.recipient.link == watch);
  queues.complete(next, true, false);
  assert(queues.next(next) && next.ticket == original.ticket);
  assert(queues.counters(0).retries == 1 && queues.counters(0).drops == 1);
  assert(!queues.counters(1).drops && !queues.counters(1).retries);
  assert(registry.setSession(phone, Role::Owner, 102, 9));
  assert(!registry.owns(next.recipient));
  first = registry.find(phone);
  assert(send(first, Kind::Control));
  queues.complete(original, true, true);
  assert(queues.depth() == 1);
  assert(queues.next(next) && next.recipient.session == 102);
  assert(send(first, Kind::Control, true));
  assert(registry.setSession(phone, Role::Unknown, 0, 10));
  assert(queues.next(next) && registry.owns(next.recipient));
  registry.remove(phone);
  assert(advertising(registry, true, true, false) == Advertising::Slow);
  assert(registry.admit(0, 11, 100, true).valid());
  assert(!registry.owns(next.recipient));
  queues.complete(next, true, true);
  assert(!queues.depth());
}

static void classification() {
  using namespace ble_session_policy;
  using C = AuthenticatedChannel;
  using K = WriteKind;
  const std::string plain(18, '\0'), totals(22, '\0');
  assert(classify(C::Gps, plain, false).kind == K::MapPosition);
  assert(classify(C::Navigation, "GPSP" + totals, false).kind == K::RidePosition);
  assert(classify(C::Navigation, "GPSP" + plain, false).kind == K::MapPosition);
  auto quality = plain;
  quality.resize(36, 0);
  quality[30] = gps_position_protocol::QUALITY_V1_SCHEMA;
  quality[31] = gps_position_protocol::QUALITY_ACCURACY_AVAILABLE;
  quality.replace(18, 12, 12, char(0xff));
  assert(classify(C::Gps, quality, false).valid);
  assert(classify(C::Gps, quality, false).kind == K::MapPosition);
  quality[22] = 0;
  assert(classify(C::Gps, quality, false).kind == K::RidePosition);
  assert(!classify(C::Gps, "invalid", false).valid);
  assert(!classify(C::Settings, "MSET", true).valid);
  for (const char *prefix : {"DTRN", "MTRN"}) {
    for (auto channel : {C::Settings, C::Navigation}) {
      const auto x = classify(channel, prefix, false);
      assert(x.valid && x.kind == K::OwnerOperation);
      assert(!classify(channel, prefix, true).valid);
    }
  }
  assert(classify(C::Navigation, "CAPS*", true).kind == K::Capabilities);
  assert(classify(C::Navigation, "MSET", false).kind == K::OwnerControl);
  assert(classify(C::Settings, "RAUT", false).effective == C::RideAutomation);
  assert(classify(C::Navigation, "1|2|turn", true).valid);
  assert(classify(C::Navigation, "1|2|turn", false).kind == K::RideState);
  assert(!classify(C::ScreenConfiguration, "request", true).valid);
}

struct TestStore {
  music_bond::Record stored{};
  uint64_t keys = 0;
  bool failSave = false;
  bool failErase = false;
  bool hasKeys(uint64_t peer) const { return keys == peer; }
  bool keepOnly(uint64_t peer) {
    if (failErase) return false;
    if (keys != peer) keys = 0;
    return true;
  }
  bool save(const music_bond::Record &record) {
    if (failSave) return false;
    stored = record;
    return true;
  }
  bool load(music_bond::Record &out) { out = stored; return true; }
};

static void bondLifecycle() {
  using namespace music_bond;
  Lifecycle lifecycle;
  TestStore store;
  Owner owner{1};
  Registry registry;
  const auto link = registry.admit(1, 0, 111, true);
  registry.setSession(link, Role::Owner, 10, 0);
  const auto watch = registry.admit(2, 0, 112, true);
  registry.setSession(watch, Role::Watch, 20, 0);
  auto phone = registry.find(link);
  auto other = registry.find(watch);
  assert(lifecycle.restore(store, owner));
  assert(!lifecycle.begin(other, false, false, 1));
  assert(!lifecycle.begin(phone, true, false, 1));
  assert(!lifecycle.begin(phone, false, true, 1));
  assert(lifecycle.begin(phone, false, false, 1));
  store.keys = 111;
  other.encrypted = true;
  assert(!lifecycle.complete(store, other, owner, 111, 2));
  assert(!lifecycle.complete(store, phone, owner, 111, 3));
  phone.encrypted = true;
  const auto session = phone.session;
  ++phone.session;
  assert(!lifecycle.complete(store, phone, owner, 111, 4));
  phone.session = session;
  assert(!lifecycle.complete(store, phone, owner, 111, Window::durationMs+1));
  lifecycle.close();
  store.failErase = true;
  assert(lifecycle.begin(phone, false, false, 1));
  assert(!lifecycle.complete(store, phone, owner, 111, 5));
  assert(!lifecycle.proven(111, true, true) && store.stored.state == State::None);
  store.failErase = false;
  assert(lifecycle.begin(phone, false, false, 0xfffffff0));
  assert(lifecycle.complete(store, phone, owner, 111, 5));
  const auto boot = [&] {
    lifecycle = {};
    assert(lifecycle.restore(store, owner));
  };
  boot();
  assert(lifecycle.state() == State::Active);
  assert(!lifecycle.proven(111, false, true));
  assert(!lifecycle.proven(111, true, false));
  assert(!lifecycle.proven(112, true, true));
  assert(lifecycle.proven(111, true, true));
  assert(lifecycle.change(store, Action::Erase, false) == Result::Denied);
  store.failSave = true;
  assert(lifecycle.change(store, Action::Retire, true) == Result::StorageError);
  store.failSave = false;
  boot();
  assert(lifecycle.state() == State::Active);
  assert(lifecycle.change(store, Action::Retire, true) == Result::Ok);
  boot();
  assert(lifecycle.state() == State::Retiring);
  assert(!lifecycle.begin(phone, false, false, 6));
  assert(lifecycle.change(store, Action::Erase, true) == Result::Encrypted);
  assert(lifecycle.change(store, Action::Cancel, true) == Result::Ok);
  boot();
  assert(lifecycle.state() == State::Active);
  assert(lifecycle.change(store, Action::Retire, false) == Result::Ok);
  store.failErase = true;
  assert(lifecycle.change(store, Action::Erase, false) == Result::StorageError);
  store.failErase = false;
  store.failSave = true;
  assert(lifecycle.change(store, Action::Erase, false) == Result::StorageError);
  store.failSave = false;
  boot();
  assert(!store.keys && lifecycle.state() == State::None);
  store.stored = {State::Active, Owner{2}, 112};
  store.keys = 112;
  boot();
  assert(!store.keys && lifecycle.state() == State::None);
}

int main() {
  radioAndTransport();
  classification();
  bondLifecycle();
  std::cout << "Two-link transport and bond lifecycle checks passed\n";
}
