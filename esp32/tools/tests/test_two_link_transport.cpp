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
  const uint8_t bulkLimit = Queues<int, 2>::limit(Kind::Bulk);
  assert(bulkLimit == capacity - ble_notification_dispatch_policy::kControlReplyReserve);
  for (size_t i = 0; i < bulkLimit; ++i) assert(send(first, Kind::Bulk));
  assert(!send(first, Kind::Bulk));
  assert(queues.available(second, Kind::Bulk) == bulkLimit);
  for (size_t i = 0; i < ble_notification_dispatch_policy::kControlReplyReserve; ++i)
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
  assert(!queues.available(registry.find(phone), Kind::Control));
  assert(!send(registry.find(phone), Kind::Control));
  assert(!send(first, Kind::Bulk));
  assert(queues.next(next) && next.recipient.finalReceipt && registry.owns(next.recipient));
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

static void bondAdmission() {
  using namespace music_bond;
  constexpr int kAuthErr = 5;
  constexpr uint64_t kRpaPeer = 0x100000000001ULL;
  constexpr uint64_t kIdentityPeer = 0x100000000002ULL;
  constexpr uint64_t kOtherPeer = 0x100000000003ULL;

  TestStore store;
  const Owner owner{7};
  Registry registry;
  const auto ownerKey = registry.admit(1, 0, kRpaPeer, true);
  registry.setSession(ownerKey, Role::Owner, 10, 0);
  const auto watchKey = registry.admit(2, 0, kOtherPeer, true);
  registry.setSession(watchKey, Role::Watch, 20, 0);
  auto phone = registry.find(ownerKey);
  auto watch = registry.find(watchKey);

  Admission admission;
  assert(admission.configure(store, owner, false));
  assert(admission.state() == State::None);

  // Store writes outside an authorized fresh pairing event are always denied.
  int writeCalls = 0;
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(admission.writePeerSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(writeCalls == 0);

  // Closed window: NimBLE 1.4.3 (status=0, restore=0, bonded=0, desc.bonded=1) rejects.
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 100) == Proof::Reject);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(writeCalls == 0);

  // Open owner pairing window: non-bonding encryption (desc.bonded=0) still rejects,
  // even if a caller erroneously passes bondedArg=true.
  assert(admission.begin(phone, false, 100));
  assert(admission.allowRepeatPairing(phone, 101));
  assert(!admission.allowRepeatPairing(watch, 101));
  admission.enterEncEvent({phone.handle, 0, false, true, true, true, false});
  assert(admission.observe(store, phone, true, kRpaPeer, 102) == Proof::Reject);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(writeCalls == 0);

  // conn_find failure fails closed.
  admission.enterEncEvent({phone.handle, 0, false, false, false, false, false});
  assert(admission.observe(store, phone, true, kRpaPeer, 103) == Proof::Reject);
  admission.exitEncEvent();

  // Watch link cannot hijack an open owner pairing window, nor mismatched handle.
  admission.enterEncEvent({watch.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, watch, true, kOtherPeer, 104) == Proof::Reject);
  assert(admission.observe(store, phone, true, kRpaPeer, 104) == Proof::Reject);
  admission.exitEncEvent();

  // F7 regression: NimBLE-Arduino 1.4.3 fresh pairing calls ble_gap_enc_event
  // with status=0, restore=0, bonded=0 while desc.sec_state.encrypted=1 and
  // desc.sec_state.bonded=1, before resolving peer_id_addr and persisting keys.
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 105) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.pending());
  assert(!admission.allowRepeatPairing(phone, 105));
  assert(admission.change(store, Action::Retire, false) == Result::Denied);

  // NimBLE persists our_sec then peer_sec with the resolved identity address.
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    store.keys = kIdentityPeer;
    return 0;
  }) == 0);
  // One-shot: a second our_sec write is denied.
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  // Mismatched peer_sec identity is denied without invoking the store write.
  Admission mismatch = admission;
  assert(mismatch.writePeerSec(kOtherPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(admission.writePeerSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == 0);
  // One-shot: a second peer_sec write is denied.
  assert(admission.writePeerSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(writeCalls == 2);

  // Next host event resolves identity and commits the bond.
  auto completedLink = phone;
  const auto ok = admission.finish(
      store, completedLink, {true, true, true, kIdentityPeer}, owner, 106);
  assert(ok.current && ok.accepted);
  assert(!admission.pending() && !admission.pairing());
  assert(admission.state() == State::Active);
  assert(admission.peer() == kIdentityPeer);
  assert(completedLink.encrypted && completedLink.peerKey == kIdentityPeer);
  assert(store.stored.state == State::Active && store.stored.peer == kIdentityPeer);

  // Reconnect restore (status=0, restore=1, bonded=1) proves the stored bond
  // without authorizing new key writes.
  admission.enterEncEvent({phone.handle, 0, true, true, true, true, true});
  assert(admission.observe(store, phone, true, kIdentityPeer, 200) == Proof::Restored);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(writeCalls == 2);

  // Missing key writes (e.g., SM did not persist keys) fail closed in finish(),
  // preserving the previously active bond's keys.
  assert(admission.begin(phone, false, 300));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 301) == Proof::AwaitKeys);
  admission.exitEncEvent();
  auto noWritesLink = phone;
  noWritesLink.encrypted = false;
  const auto noWrites = admission.finish(
      store, noWritesLink, {true, true, true, kIdentityPeer}, owner, 302);
  assert(noWrites.current && !noWrites.accepted && noWritesLink.encrypted);
  assert(admission.state() == State::Active && store.keys == kIdentityPeer);

  // Store write error fails closed and cleans up the unapproved peer's keys.
  assert(admission.begin(phone, false, 400));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 401) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kOtherPeer, true, kAuthErr, [&] {
    store.keys = kOtherPeer;
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kOtherPeer, true, kAuthErr, [] { return 1; }) == 1);
  auto writeErrLink = phone;
  const auto writeErr = admission.finish(
      store, writeErrLink, {true, true, true, kOtherPeer}, owner, 402);
  assert(writeErr.current && !writeErr.accepted);
  assert(store.keys == 0 && admission.state() == State::Active);

  // Resolved identity mismatch at finish fails closed and wipes unauthorized keys.
  store.keys = kIdentityPeer;
  assert(admission.begin(phone, false, 500));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 501) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kOtherPeer, true, kAuthErr, [&] {
    store.keys = kOtherPeer;
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kOtherPeer, true, kAuthErr, [] { return 0; }) == 0);
  auto wrongIdLink = phone;
  const auto wrongId = admission.finish(
      store, wrongIdLink, {true, true, true, kIdentityPeer}, owner, 502);
  assert(wrongId.current && !wrongId.accepted);
  assert(store.keys == 0);

  // forget() while finishEvent is queued still lets finish() report current=true,
  // accepted=false so the caller disconnects the link, and leaves no keys stored.
  assert(admission.configure(store, owner, false));
  assert(admission.state() == State::None);
  assert(admission.begin(phone, false, 600));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 601) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    store.keys = kIdentityPeer;
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kIdentityPeer, true, kAuthErr, [] { return 0; }) == 0);
  admission.forget(store);
  auto forgottenLink = phone;
  const auto forgotten = admission.finish(
      store, forgottenLink, {true, true, true, kIdentityPeer}, owner, 602);
  assert(forgotten.current && !forgotten.accepted);
  assert(store.keys == 0 && admission.state() == State::None);

  // Same-link session takeover between ENC_CHANGE and finish() fails closed:
  // keys are wiped, bond stays inactive, and current=true + encrypted=true
  // lets commitProof disconnect the unapproved encrypted transport.
  assert(admission.begin(phone, false, 700));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 701) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    store.keys = kIdentityPeer;
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kIdentityPeer, true, kAuthErr, [] { return 0; }) == 0);
  auto takeoverLink = phone;
  takeoverLink.session += 1;
  takeoverLink.encrypted = false;
  const auto takeover = admission.finish(
      store, takeoverLink, {true, true, true, kIdentityPeer}, owner, 702);
  assert(takeover.current && !takeover.accepted);
  assert(takeoverLink.encrypted);
  assert(store.keys == 0 && admission.state() == State::None);
  assert(!admission.pending() && !admission.pairing());

  // A new physical generation on the same handle must never be marked current
  // or mutated, so a stale finishEvent never disconnects a newer link.
  assert(admission.begin(phone, false, 800));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 801) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    store.keys = kIdentityPeer;
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kIdentityPeer, true, kAuthErr, [] { return 0; }) == 0);
  auto newGenLink = phone;
  newGenLink.generation += 1;
  newGenLink.encrypted = false;
  const auto staleGen = admission.finish(
      store, newGenLink, {true, true, true, kIdentityPeer}, owner, 802);
  assert(!staleGen.current && !staleGen.accepted);
  assert(!newGenLink.encrypted);
  assert(store.keys == 0 && admission.state() == State::None);
  assert(!admission.pending() && !admission.pairing());
}

int main() {
  radioAndTransport();
  classification();
  bondLifecycle();
  bondAdmission();
  std::cout << "Two-link transport and bond lifecycle checks passed\n";
}
