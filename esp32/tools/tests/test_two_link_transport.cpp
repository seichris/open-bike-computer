#include "ble_connection_policy.hpp"
#include "ble_link_outbox.hpp"
#include "ble_session_policy.hpp"
#include "music_bond_policy.hpp"
#include <algorithm>
#include <cassert>
#include <cstring>
#include <initializer_list>
#include <iostream>
#include <vector>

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
  for (bool watch : {false, true}) {
    const std::string partial(29, '\0');
    assert(!classify(C::Gps, partial, watch).valid);
    assert(!classify(C::Navigation, "GPSP" + partial, watch).valid);
  }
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
  bool hasV2 = false;
  std::vector<uint8_t> v2Bytes;
  bool hasV1 = false;
  std::vector<uint8_t> v1Bytes;
  std::vector<uint64_t> keyPeers;
  bool failLoad = false;
  bool failList = false;
  bool failKeyRead = false;
  bool failSave = false;
  bool failErase = false;
  int failSaveAfter = -1;

  bool readKeys(uint64_t peer, bool &present) const {
    if (failKeyRead) return false;
    present = hasKeys(peer);
    return true;
  }

  bool hasKeys(uint64_t peer) const {
    if (!music_bond::validPeer(peer)) return false;
    return std::find(keyPeers.begin(), keyPeers.end(), peer) != keyPeers.end();
  }

  void addKey(uint64_t peer) {
    if (!hasKeys(peer)) keyPeers.push_back(peer);
  }

  void setKeys(std::initializer_list<uint64_t> peers) {
    keyPeers.assign(peers.begin(), peers.end());
  }

  void writeV1(music_bond::State state, const music_bond::Owner &owner,
               uint64_t peer) {
    v1Bytes.assign(music_bond::kRecordV1Size, 0);
    v1Bytes[0] = static_cast<uint8_t>(state);
    std::memcpy(v1Bytes.data() + 1, owner.data(), owner.size());
    music_bond::writePeer7(v1Bytes.data() + 17, peer);
    hasV1 = true;
  }

  void writeV2(const music_bond::Record &record) {
    std::array<uint8_t, music_bond::kRecordV2Size> encoded{};
    assert(music_bond::encodeV2(record, encoded));
    v2Bytes.assign(encoded.begin(), encoded.end());
    hasV2 = true;
  }

  music_bond::Record decodedV2() const {
    assert(hasV2);
    music_bond::Record record{};
    assert(music_bond::decodeV2(v2Bytes.data(), v2Bytes.size(), record));
    return record;
  }

  bool listBondedPeers(music_bond::PeerSet &out) {
    out = {};
    if (failList) return false;
    for (uint64_t p : keyPeers) {
      if (!music_bond::validPeer(p) || !hasKeys(p)) continue;
      if (!out.add(p)) return false;
    }
    return true;
  }

  bool keepOnly(const music_bond::PeerSet &keep) {
    if (failErase) return false;
    keyPeers.erase(
        std::remove_if(keyPeers.begin(), keyPeers.end(),
                       [&](uint64_t p) { return !keep.contains(p); }),
        keyPeers.end());
    return true;
  }

  bool save(const music_bond::Record &record) {
    if (failSave) return false;
    if (failSaveAfter == 0) return false;
    if (failSaveAfter > 0) --failSaveAfter;
    std::array<uint8_t, music_bond::kRecordV2Size> encoded{};
    if (!music_bond::encodeV2(record, encoded)) return false;
    v2Bytes.assign(encoded.begin(), encoded.end());
    hasV2 = true;
    hasV1 = false;
    v1Bytes.clear();
    return true;
  }

  music_bond::LoadStatus load(music_bond::Record &out) {
    out = {};
    if (failLoad) return music_bond::LoadStatus::Error;
    if (hasV2) {
      return music_bond::decodeV2(v2Bytes.data(), v2Bytes.size(), out)
                 ? music_bond::LoadStatus::Found
                 : music_bond::LoadStatus::Error;
    }
    if (hasV1) {
      return music_bond::decodeV1(v1Bytes.data(), v1Bytes.size(), out)
                 ? music_bond::LoadStatus::FoundV1
                 : music_bond::LoadStatus::Error;
    }
    return music_bond::LoadStatus::NotFound;
  }
};

static void bondCodec() {
  using namespace music_bond;
  const Owner owner{1, 2, 3, 4};
  const uint64_t p1 = 0x100000000001ULL;
  const uint64_t p2 = 0x100000000002ULL;
  const uint64_t p3 = 0x100000000003ULL;
  std::array<uint8_t, kRecordV2Size> bytes{};
  Record decoded{};

  // Round-trip all valid states.
  PeerSet three{};
  assert(three.add(p1) && three.add(p2) && three.add(p3));
  assert(!three.add(0x100000000004ULL));
  Record retiring = Record::active(owner, p1);
  retiring.state = State::Retiring;
  Record legacyRetiring = Record::legacy(owner, three);
  legacyRetiring.state = State::LegacyRetiring;
  const Record validRecords[] = {
      Record::none(),
      Record::erasing(),
      Record::active(owner, p1),
      retiring,
      Record::legacy(owner, PeerSet::single(p1)),
      legacyRetiring,
  };
  for (const auto &record : validRecords) {
    assert(encodeV2(record, bytes));
    assert(decodeV2(bytes.data(), bytes.size(), decoded));
    assert(decoded.state == record.state && decoded.owner == record.owner &&
           decoded.peer == record.peer &&
           decoded.legacyPeers == record.legacyPeers);
  }

  // Reject malformed V2 encodings.
  assert(encodeV2(Record::legacy(owner, PeerSet::single(p1)), bytes));
  assert(!decodeV2(bytes.data(), bytes.size() - 1, decoded));
  auto bad = bytes;
  bad[0] = 1; // wrong version
  assert(!decodeV2(bad.data(), bad.size(), decoded));
  bad = bytes;
  bad[1] = 6; // unknown state
  assert(!decodeV2(bad.data(), bad.size(), decoded));
  bad = bytes;
  bad[25] = 4; // legacyCount > kMaxLegacyPeers
  assert(!decodeV2(bad.data(), bad.size(), decoded));
  bad = bytes;
  bad[25] = 2; // duplicate legacy peer
  writePeer7(bad.data() + 33, p1);
  assert(!decodeV2(bad.data(), bad.size(), decoded));
  bad = bytes;
  bad[32] = 0x02; // bit 49 set on peer
  assert(!decodeV2(bad.data(), bad.size(), decoded));
  bad = bytes;
  bad[33] = 0x01; // nonzero trailing legacy slot
  assert(!decodeV2(bad.data(), bad.size(), decoded));
  bad = bytes;
  writePeer7(bad.data() + 18, p2); // Legacy with nonzero active peer
  assert(!decodeV2(bad.data(), bad.size(), decoded));

  // Reject malformed V1 encodings.
  std::array<uint8_t, kRecordV1Size> v1{};
  v1[0] = static_cast<uint8_t>(State::Active);
  std::memcpy(v1.data() + 1, owner.data(), owner.size());
  writePeer7(v1.data() + 17, p1);
  assert(decodeV1(v1.data(), v1.size(), decoded));
  assert(decoded.state == State::Active && decoded.owner == owner &&
         decoded.peer == p1);
  assert(!decodeV1(v1.data(), v1.size() - 1, decoded));
  v1[0] = static_cast<uint8_t>(State::Legacy);
  assert(!decodeV1(v1.data(), v1.size(), decoded));
}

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
  assert(store.hasV2 && store.decodedV2().state == State::None);
  assert(!lifecycle.begin(other, false, false, 1));
  assert(!lifecycle.begin(phone, true, false, 1));
  assert(!lifecycle.begin(phone, false, true, 1));
  assert(lifecycle.begin(phone, false, false, 1));
  store.setKeys({111});
  other.encrypted = true;
  assert(!lifecycle.complete(store, other, owner, 111, 2));
  assert(!lifecycle.complete(store, phone, owner, 111, 3));
  phone.encrypted = true;
  const auto session = phone.session;
  ++phone.session;
  assert(!lifecycle.complete(store, phone, owner, 111, 4));
  phone.session = session;
  assert(!lifecycle.complete(store, phone, owner, 111, Window::durationMs + 1));
  lifecycle.close();
  // Save failure in complete() fails closed before touching keys.
  store.failSave = true;
  assert(lifecycle.begin(phone, false, false, 1));
  assert(!lifecycle.complete(store, phone, owner, 111, 5));
  assert(!lifecycle.proven(111, true, true) &&
         store.decodedV2().state == State::None);
  store.failSave = false;
  // Save precedes keepOnly in complete(): an erase error leaves Active durable
  // on flash and in RAM so the next boot reconciles cleanly without losing keys.
  store.addKey(112);
  store.failErase = true;
  assert(lifecycle.begin(phone, false, false, 1));
  assert(!lifecycle.complete(store, phone, owner, 111, 5));
  assert(store.decodedV2().state == State::Active &&
         lifecycle.state() == State::Active && store.hasKeys(111));
  store.failErase = false;
  const auto boot = [&] {
    lifecycle = {};
    assert(lifecycle.restore(store, owner));
  };
  boot();
  assert(lifecycle.state() == State::Active && store.hasKeys(111) &&
         !store.hasKeys(112));
  // Fresh complete across millis() wraparound.
  store.writeV2(Record::none());
  boot();
  store.setKeys({111});
  assert(lifecycle.begin(phone, false, false, 0xfffffff0));
  assert(lifecycle.complete(store, phone, owner, 111, 5));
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
  // Interrupted Erase: Erasing is saved before keepOnly; erase failure leaves
  // Erasing on flash and reboot completes the wipe to None.
  store.failErase = true;
  assert(lifecycle.change(store, Action::Erase, false) == Result::StorageError);
  assert(store.decodedV2().state == State::Erasing &&
         lifecycle.state() == State::Erasing);
  assert(lifecycle.change(store, Action::Cancel, false) == Result::Denied);
  store.failErase = false;
  // Retry Erase when save(None) fails after keys are wiped: reboot finishes.
  store.failSave = true;
  assert(lifecycle.change(store, Action::Erase, false) == Result::StorageError);
  assert(store.keyPeers.empty() && store.decodedV2().state == State::Erasing);
  store.failSave = false;
  boot();
  assert(store.keyPeers.empty() && lifecycle.state() == State::None &&
         store.decodedV2().state == State::None);
  // Owner mismatch wipes keys and stores explicit None.
  store.writeV2(Record::active(Owner{2}, 112));
  store.setKeys({112});
  boot();
  assert(store.keyPeers.empty() && lifecycle.state() == State::None &&
         store.decodedV2().state == State::None);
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
  assert(admission.observe(store, phone, true, kRpaPeer, 100, true) == Proof::Reject);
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
  assert(admission.observe(store, phone, true, kRpaPeer, 102, true) == Proof::Reject);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    return 0;
  }) == kAuthErr);
  assert(writeCalls == 0);

  // conn_find failure fails closed.
  admission.enterEncEvent({phone.handle, 0, false, false, false, false, false});
  assert(admission.observe(store, phone, true, kRpaPeer, 103, true) == Proof::Reject);
  admission.exitEncEvent();

  // Watch link cannot hijack an open owner pairing window, nor mismatched handle.
  admission.enterEncEvent({watch.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, watch, true, kOtherPeer, 104, true) == Proof::Reject);
  assert(admission.observe(store, phone, true, kRpaPeer, 104, true) == Proof::Reject);
  admission.exitEncEvent();

  // F7 regression: NimBLE-Arduino 1.4.3 fresh pairing calls ble_gap_enc_event
  // with status=0, restore=0, bonded=0 while desc.sec_state.encrypted=1 and
  // desc.sec_state.bonded=1, before resolving peer_id_addr and persisting keys.
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 105, true) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.pending());
  assert(!admission.allowRepeatPairing(phone, 105));
  assert(admission.change(store, Action::Retire, false) == Result::Denied);

  // NimBLE persists our_sec then peer_sec with the resolved identity address.
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    ++writeCalls;
    store.addKey(kIdentityPeer);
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
  assert(store.decodedV2().state == State::Active &&
         store.decodedV2().peer == kIdentityPeer);

  // Reconnect restore (status=0, restore=1, bonded=1) proves the stored bond
  // without authorizing new key writes.
  admission.enterEncEvent({phone.handle, 0, true, true, true, true, true});
  assert(admission.observe(store, phone, true, kIdentityPeer, 200, true) == Proof::Restored);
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
  assert(admission.observe(store, phone, true, kRpaPeer, 301, true) == Proof::AwaitKeys);
  admission.exitEncEvent();
  auto noWritesLink = phone;
  noWritesLink.encrypted = false;
  const auto noWrites = admission.finish(
      store, noWritesLink, {true, true, true, kIdentityPeer}, owner, 302);
  assert(noWrites.current && !noWrites.accepted && noWritesLink.encrypted);
  assert(admission.state() == State::Active && store.hasKeys(kIdentityPeer));

  // Store write error fails closed and cleans up the unapproved peer's keys
  // while preserving the active bond's keys.
  assert(admission.begin(phone, false, 400));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 401, true) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kOtherPeer, true, kAuthErr, [&] {
    store.addKey(kOtherPeer);
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kOtherPeer, true, kAuthErr, [] { return 1; }) == 1);
  auto writeErrLink = phone;
  const auto writeErr = admission.finish(
      store, writeErrLink, {true, true, true, kOtherPeer}, owner, 402);
  assert(writeErr.current && !writeErr.accepted);
  assert(!store.hasKeys(kOtherPeer) && store.hasKeys(kIdentityPeer) &&
         admission.state() == State::Active);

  // Resolved identity mismatch at finish fails closed and wipes unauthorized keys
  // while preserving the active bond's keys.
  assert(admission.begin(phone, false, 500));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 501, true) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kOtherPeer, true, kAuthErr, [&] {
    store.addKey(kOtherPeer);
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kOtherPeer, true, kAuthErr, [] { return 0; }) == 0);
  auto wrongIdLink = phone;
  const auto wrongId = admission.finish(
      store, wrongIdLink, {true, true, true, kIdentityPeer}, owner, 502);
  assert(wrongId.current && !wrongId.accepted);
  assert(!store.hasKeys(kOtherPeer) && store.hasKeys(kIdentityPeer));

  // forget() while finishEvent is queued still lets finish() report current=true,
  // accepted=false so the caller disconnects the link, and leaves no keys stored.
  store.keyPeers.clear();
  assert(admission.configure(store, owner, false));
  assert(admission.state() == State::None);
  assert(admission.begin(phone, false, 600));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 601, true) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    store.addKey(kIdentityPeer);
    return 0;
  }) == 0);
  assert(admission.writePeerSec(kIdentityPeer, true, kAuthErr, [] { return 0; }) == 0);
  admission.forget(store);
  auto forgottenLink = phone;
  const auto forgotten = admission.finish(
      store, forgottenLink, {true, true, true, kIdentityPeer}, owner, 602);
  assert(forgotten.current && !forgotten.accepted);
  assert(store.keyPeers.empty() && admission.state() == State::None);

  // Same-link session takeover between ENC_CHANGE and finish() fails closed:
  // keys are wiped, bond stays inactive, and current=true + encrypted=true
  // lets commitProof disconnect the unapproved encrypted transport.
  assert(admission.begin(phone, false, 700));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 701, true) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    store.addKey(kIdentityPeer);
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
  assert(store.keyPeers.empty() && admission.state() == State::None);
  assert(!admission.pending() && !admission.pairing());

  // A new physical generation on the same handle must never be marked current
  // or mutated, so a stale finishEvent never disconnects a newer link.
  assert(admission.begin(phone, false, 800));
  admission.enterEncEvent({phone.handle, 0, false, false, true, true, true});
  assert(admission.observe(store, phone, true, kRpaPeer, 801, true) == Proof::AwaitKeys);
  admission.exitEncEvent();
  assert(admission.writeOurSec(kIdentityPeer, true, kAuthErr, [&] {
    store.addKey(kIdentityPeer);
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
  assert(store.keyPeers.empty() && admission.state() == State::None);
  assert(!admission.pending() && !admission.pairing());
}

static void bondUpgradeAndRecovery() {
  using namespace music_bond;
  constexpr int kAuthErr = 5;
  const Owner owner{9, 8, 7, 6};
  const Owner otherOwner{4, 3, 2, 1};
  constexpr uint64_t kPeer1 = 0x100000000011ULL;
  constexpr uint64_t kPeer2 = 0x100000000022ULL;
  constexpr uint64_t kPeer3 = 0x100000000033ULL;
  constexpr uint64_t kUnknownPeer = 0x100000000044ULL;
  constexpr uint64_t kFreshPeer = 0x100000000055ULL;

  // On a transient NimBLE lookup error, neither an established record nor
  // quarantined upgrade keys can be treated as missing and purged.
  for (const auto &record : {Record::active(owner, kPeer1),
                             Record::legacy(owner, PeerSet::single(kPeer1))}) {
    TestStore store;
    store.setKeys({kPeer1});
    assert(store.save(record));
    store.failKeyRead = true;
    Admission admission;
    assert(!admission.configure(store, owner, false));
    assert(!admission.enabled() && store.hasKeys(kPeer1));
    assert(store.decodedV2().state == record.state);
    store.failKeyRead = false;
    assert(admission.configure(store, owner, false));
    assert(admission.state() == record.state);
  }

  // 1. Storage errors and corrupt records fail closed without erasing keys.
  {
    TestStore store;
    store.setKeys({kPeer1});
    Admission admission;

    store.failLoad = true;
    assert(!admission.configure(store, owner, false));
    assert(!admission.enabled() && admission.state() == State::None);
    assert(store.hasKeys(kPeer1));
    store.failLoad = false;

    store.failList = true;
    assert(!admission.configure(store, owner, false));
    assert(!admission.enabled() && store.hasKeys(kPeer1));
    store.failList = false;

    store.failSave = true;
    assert(!admission.configure(store, owner, false));
    assert(!admission.enabled() && !store.hasV2 && store.hasKeys(kPeer1));
    store.failSave = false;

    // Corrupt V2 blob fails closed without erasing keys.
    store.hasV2 = true;
    store.v2Bytes = {0xff, 0x01};
    assert(!admission.configure(store, owner, false));
    assert(!admission.enabled() && store.hasKeys(kPeer1));
    store.hasV2 = false;
    store.v2Bytes.clear();

    // Corrupt V1 blob fails closed without erasing keys.
    store.hasV1 = true;
    store.v1Bytes = {0x99, 0x00};
    assert(!admission.configure(store, owner, false));
    assert(!admission.enabled() && store.hasKeys(kPeer1));
    store.hasV1 = false;
    store.v1Bytes.clear();

    // Unclaimed board with pre-record bonds wipes them and stores explicit None.
    assert(admission.configure(store, Owner{}, false));
    assert(admission.state() == State::None && store.keyPeers.empty() &&
           store.hasV2 && store.decodedV2().state == State::None);
  }

  // 2. V1 -> V2 migration preserves Active and Retiring, and wipes mismatched owner.
  {
    TestStore store;
    store.writeV1(State::Active, owner, kPeer1);
    store.setKeys({kPeer1, kUnknownPeer});
    Admission admission;
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Active && admission.peer() == kPeer1);
    assert(store.hasV2 && !store.hasV1 && store.decodedV2().state == State::Active);
    assert(store.hasKeys(kPeer1) && !store.hasKeys(kUnknownPeer));

    store.hasV2 = false;
    store.v2Bytes.clear();
    store.writeV1(State::Retiring, owner, kPeer1);
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Retiring && store.hasV2 && !store.hasV1);

    store.hasV2 = false;
    store.v2Bytes.clear();
    store.writeV1(State::Active, otherOwner, kPeer1);
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::None && store.keyPeers.empty() &&
           store.hasV2 && !store.hasV1 && store.decodedV2().state == State::None);
  }

  // 3. First-boot upgrade with 1 historical peer: transport-only LegacyRestored,
  //    no unauthorized media/writer/pairing, unknown deadline enforced, and
  //    explicit single-peer user Pair promotion on the same authenticated owner.
  {
    TestStore store;
    store.setKeys({kPeer1});
    Admission admission;
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Legacy);
    assert(admission.legacyPeers().count == 1 &&
           admission.legacyPeers().contains(kPeer1));
    assert(store.hasKeys(kPeer1) && store.hasV2 &&
           store.decodedV2().state == State::Legacy);

    Registry registry;
    const uint32_t connectMs = 1000;
    const auto linkKey = registry.admit(1, connectMs, kPeer1, true);
    auto link = registry.find(linkKey);

    // Restored encryption for the recorded legacy peer returns LegacyRestored,
    // never Restored and never authorizes key writes.
    admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, link, true, kPeer1, connectMs + 100, true) ==
           Proof::LegacyRestored);
    admission.exitEncEvent();
    int writes = 0;
    assert(admission.writeOurSec(kPeer1, true, kAuthErr, [&] {
      ++writes;
      return 0;
    }) == kAuthErr);
    assert(writes == 0);

    // Apply transport-only flags as ble_navigation does: media stays false,
    // writer stays empty, and unauthenticated deadline still fires after 12 s.
    registry.update(link, [&](Link &s) {
      s.peerKey = kPeer1;
      s.encrypted = true;
      s.bondProven = false;
      s.legacyBond = true;
      s.media = false;
    });
    link = registry.find(linkKey);
    assert(!registry.media().connected);
    assert(!registry.writer().connected);
    assert(!link.signedIn() && !link.media && link.windowStartMs == connectMs);
    assert(!ble_connection_policy::unauthenticatedDeadlinePassed(
        connectMs + ble_connection_policy::unauthenticatedLimitMs,
        link.windowStartMs, false));
    assert(ble_connection_policy::unauthenticatedDeadlinePassed(
        connectMs + ble_connection_policy::unauthenticatedLimitMs + 1,
        link.windowStartMs, false));
    // Advertising still admits a second link because unsigned LegacyRestored
    // does not own the device or hold media.
    assert(ble_session_policy::advertising(registry, true, false, false) ==
           ble_session_policy::Advertising::Slow);

    // Unproven/fresh encryption or unknown peer in Legacy is rejected.
    admission.enterEncEvent({link.handle, 0, false, false, true, true, true});
    assert(admission.observe(store, link, true, kPeer1, connectMs + 200, true) ==
           Proof::Reject);
    admission.exitEncEvent();
    admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, link, true, kUnknownPeer, connectMs + 200, true) ==
           Proof::Reject);
    admission.exitEncEvent();
    // Non-bonded encryption also rejects.
    admission.enterEncEvent({link.handle, 0, true, true, true, true, false});
    assert(admission.observe(store, link, true, kPeer1, connectMs + 200, true) ==
           Proof::Reject);
    admission.exitEncEvent();

    // Re-establish live LegacyRestored proof on link.
    admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, link, true, kPeer1, connectMs + 250, true) ==
           Proof::LegacyRestored);
    admission.exitEncEvent();

    // Promotion requires signed-in live Owner, not unsigned client or Watch.
    assert(!admission.canPair(link));
    assert(!admission.promoteLegacy(store, link, owner, false));

    const auto watchKey = registry.admit(2, connectMs + 300, kPeer1, true);
    registry.setSession(watchKey, Role::Watch, 99, connectMs + 301);
    auto watchLink = registry.find(watchKey);
    watchLink.encrypted = true;
    watchLink.legacyBond = true;
    assert(!admission.canPair(watchLink));
    assert(!admission.promoteLegacy(store, watchLink, owner, false));
    registry.remove(watchKey);

    // Sign in as authenticated Owner on that same link.
    registry.setSession(linkKey, Role::Owner, 42, connectMs + 400);
    auto ownerLink = registry.find(linkKey);
    assert(admission.canPair(ownerLink));
    // Watch-leading or wrong owner cannot promote.
    assert(!admission.promoteLegacy(store, ownerLink, owner, true));
    assert(!admission.promoteLegacy(store, ownerLink, otherOwner, false));
    // Different link generation with spoofed legacyBond cannot promote.
    auto forged = ownerLink;
    forged.generation += 1;
    assert(!admission.canPair(forged));
    assert(!admission.promoteLegacy(store, forged, owner, false));

    // Storage failure during promotion fails closed without losing legacy key.
    store.failSave = true;
    assert(!admission.promoteLegacy(store, ownerLink, owner, false));
    assert(admission.state() == State::Legacy && store.hasKeys(kPeer1));
    store.failSave = false;

    // Retire -> Cancel returns to Legacy (never Active), blocking promotion while retiring.
    assert(admission.change(store, Action::Retire, true) == Result::Ok);
    assert(admission.state() == State::LegacyRetiring);
    assert(!admission.canPair(ownerLink));
    assert(!admission.promoteLegacy(store, ownerLink, owner, false));
    assert(admission.change(store, Action::Erase, true) == Result::Encrypted);
    assert(admission.change(store, Action::Cancel, true) == Result::Ok);
    assert(admission.state() == State::Legacy);

    // Explicit user Pair on that same live authenticated owner promotes to Active.
    assert(admission.canPair(ownerLink));
    assert(admission.promoteLegacy(store, ownerLink, owner, false));
    assert(admission.state() == State::Active && admission.peer() == kPeer1);
    assert(store.decodedV2().state == State::Active &&
           store.decodedV2().peer == kPeer1 && store.hasKeys(kPeer1));

    // Reboot retains Active and proves Restored on reconnect.
    Admission rebooted;
    assert(rebooted.configure(store, owner, false));
    assert(rebooted.state() == State::Active && rebooted.peer() == kPeer1);
    rebooted.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(rebooted.observe(store, ownerLink, true, kPeer1, 2000, true) ==
           Proof::Restored);
    rebooted.exitEncEvent();
  }

  // 4. Single legacy peer when owner forgot on iOS (unencrypted): fresh Pair works,
  //    and failed finish() / save failure preserves legacy peer instead of wiping it.
  {
    TestStore store;
    store.setKeys({kPeer1});
    Admission admission;
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Legacy);

    Registry registry;
    const auto linkKey = registry.admit(1, 0, kFreshPeer, true);
    registry.setSession(linkKey, Role::Owner, 50, 1);
    auto ownerLink = registry.find(linkKey);
    assert(!ownerLink.encrypted && admission.canPair(ownerLink));

    // Failed fresh pairing preserves kPeer1 and removes unapproved kFreshPeer.
    assert(admission.begin(ownerLink, false, 10));
    admission.enterEncEvent({ownerLink.handle, 0, false, false, true, true, true});
    assert(admission.observe(store, ownerLink, true, kFreshPeer, 11, true) ==
           Proof::AwaitKeys);
    admission.exitEncEvent();
    assert(admission.writeOurSec(kFreshPeer, true, kAuthErr, [&] {
      store.addKey(kFreshPeer);
      return 0;
    }) == 0);
    assert(admission.writePeerSec(kFreshPeer, true, kAuthErr, [] { return 1; }) ==
           1);
    auto failedLink = ownerLink;
    const auto failed = admission.finish(
        store, failedLink, {true, true, true, kFreshPeer}, owner, 12);
    assert(failed.current && !failed.accepted);
    assert(admission.state() == State::Legacy && store.hasKeys(kPeer1) &&
           !store.hasKeys(kFreshPeer));

    // Save error during complete() preserves Legacy and cleans up unapproved key.
    assert(admission.begin(ownerLink, false, 20));
    admission.enterEncEvent({ownerLink.handle, 0, false, false, true, true, true});
    assert(admission.observe(store, ownerLink, true, kFreshPeer, 21, true) ==
           Proof::AwaitKeys);
    admission.exitEncEvent();
    assert(admission.writeOurSec(kFreshPeer, true, kAuthErr, [&] {
      store.addKey(kFreshPeer);
      return 0;
    }) == 0);
    assert(admission.writePeerSec(kFreshPeer, true, kAuthErr, [] { return 0; }) ==
           0);
    store.failSave = true;
    auto saveErrLink = ownerLink;
    const auto saveErr = admission.finish(
        store, saveErrLink, {true, true, true, kFreshPeer}, owner, 22);
    store.failSave = false;
    assert(saveErr.current && !saveErr.accepted);
    assert(admission.state() == State::Legacy && store.hasKeys(kPeer1) &&
           !store.hasKeys(kFreshPeer));

    // Successful fresh pairing transitions Legacy -> Active and drops old kPeer1.
    assert(admission.begin(ownerLink, false, 30));
    admission.enterEncEvent({ownerLink.handle, 0, false, false, true, true, true});
    assert(admission.observe(store, ownerLink, true, kFreshPeer, 31, true) ==
           Proof::AwaitKeys);
    admission.exitEncEvent();
    assert(admission.writeOurSec(kFreshPeer, true, kAuthErr, [&] {
      store.addKey(kFreshPeer);
      return 0;
    }) == 0);
    assert(admission.writePeerSec(kFreshPeer, true, kAuthErr, [] { return 0; }) ==
           0);
    auto okLink = ownerLink;
    const auto ok = admission.finish(
        store, okLink, {true, true, true, kFreshPeer}, owner, 32);
    assert(ok.current && ok.accepted);
    assert(admission.state() == State::Active && admission.peer() == kFreshPeer);
    assert(store.hasKeys(kFreshPeer) && !store.hasKeys(kPeer1));
  }

  // 5. Multiple historical peers (2 and 3) are handled conservatively:
  //    preserved on boot, transport-only, no direct promotion or implicit Pair,
  //    retired -> erased -> fresh Pair, and maintenance boot still keeps transport.
  for (int count : {2, 3}) {
    TestStore store;
    if (count == 2)
      store.setKeys({kPeer1, kPeer2});
    else
      store.setKeys({kPeer1, kPeer2, kPeer3});

    // Maintenance boot in Legacy keeps keys and LegacyRestored transport while
    // disabling pairing and lifecycle mutations.
    Admission maint;
    assert(!maint.configure(store, owner, true));
    assert(!maint.enabled() && maint.state() == State::Legacy);
    assert(maint.legacyPeers().count == static_cast<uint8_t>(count));
    Registry registry;
    const auto linkKey = registry.admit(1, 0, kPeer2, true);
    registry.setSession(linkKey, Role::Owner, 60, 1);
    auto ownerLink = registry.find(linkKey);
    maint.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(maint.observe(store, ownerLink, true, kPeer2, 2, true) ==
           Proof::LegacyRestored);
    maint.exitEncEvent();
    assert(!maint.canPair(ownerLink));
    assert(maint.change(store, Action::Retire, true) == Result::Denied);

    // Normal boot preserves all historical peers conservatively.
    Admission admission;
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Legacy);
    assert(admission.legacyPeers().count == static_cast<uint8_t>(count));
    admission.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, ownerLink, true, kPeer2, 10, true) ==
           Proof::LegacyRestored);
    admission.exitEncEvent();
    ownerLink.encrypted = true;
    ownerLink.legacyBond = true;
    ownerLink.peerKey = kPeer2;
    assert(!admission.canPair(ownerLink));
    assert(!admission.promoteLegacy(store, ownerLink, owner, false));
    assert(!admission.begin(ownerLink, false, 11));
    // Even unencrypted, multi-peer Legacy refuses direct Pair until retired/erased.
    auto unenc = ownerLink;
    unenc.encrypted = false;
    unenc.legacyBond = false;
    assert(!admission.canPair(unenc));
    assert(!admission.begin(unenc, false, 12));

    // Retire -> reboot -> Cancel -> Legacy (never Active) -> Retire -> Erase.
    assert(admission.change(store, Action::Retire, true) == Result::Ok);
    assert(admission.state() == State::LegacyRetiring);
    Admission afterRetireReboot;
    assert(afterRetireReboot.configure(store, owner, false));
    assert(afterRetireReboot.state() == State::LegacyRetiring);
    // LegacyRestored still works in LegacyRetiring so Erase stays blocked while encrypted.
    afterRetireReboot.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(afterRetireReboot.observe(store, ownerLink, true, kPeer1, 20, true) ==
           Proof::LegacyRestored);
    afterRetireReboot.exitEncEvent();
    assert(afterRetireReboot.change(store, Action::Erase, true) ==
           Result::Encrypted);
    assert(afterRetireReboot.change(store, Action::Cancel, true) == Result::Ok);
    assert(afterRetireReboot.state() == State::Legacy);
    assert(afterRetireReboot.change(store, Action::Retire, false) == Result::Ok);

    // Interrupted Erase (failErase, then failSave on None) never resurrects keys.
    store.failErase = true;
    assert(afterRetireReboot.change(store, Action::Erase, false) ==
           Result::StorageError);
    assert(store.decodedV2().state == State::Erasing);
    store.failErase = false;
    store.failSave = true;
    assert(afterRetireReboot.change(store, Action::Erase, false) ==
           Result::StorageError);
    assert(store.keyPeers.empty() && store.decodedV2().state == State::Erasing);
    store.failSave = false;

    Admission afterEraseReboot;
    assert(afterEraseReboot.configure(store, owner, false));
    assert(afterEraseReboot.state() == State::None && store.keyPeers.empty() &&
           store.decodedV2().state == State::None);
    // Stray NimBLE key after explicit None is wiped on boot, never resurrected.
    store.addKey(kPeer1);
    assert(afterEraseReboot.configure(store, owner, false));
    assert(afterEraseReboot.state() == State::None && store.keyPeers.empty());
  }

  // 6. Unclaim / forget() (including interrupted writes) must not resurrect keys.
  {
    TestStore store;
    store.setKeys({kPeer1, kPeer2});
    Admission admission;
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Legacy);

    // Interrupted forget() after save(Erasing) before keepOnly().
    store.failErase = true;
    admission.forget(store);
    assert(store.decodedV2().state == State::Erasing && store.hasKeys(kPeer1));
    store.failErase = false;

    // Reboot even with the same owner finishes wiping keys -> None.
    Admission rebooted;
    assert(rebooted.configure(store, owner, false));
    assert(rebooted.state() == State::None && store.keyPeers.empty() &&
           store.decodedV2().state == State::None);

    // Interrupted forget() after keepOnly() before save(None).
    store.hasV2 = false;
    store.v2Bytes.clear();
    store.setKeys({kPeer1});
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Legacy);
    store.failSaveAfter = 1; // save(Erasing) succeeds, save(None) fails
    admission.forget(store);
    assert(store.keyPeers.empty() && store.decodedV2().state == State::Erasing);
    store.failSaveAfter = -1;
    assert(rebooted.configure(store, owner, false));
    assert(rebooted.state() == State::None && store.decodedV2().state == State::None);

    // Owner cleared in NVS before forget() ran: reboot sees owner mismatch and wipes.
    store.hasV2 = false;
    store.v2Bytes.clear();
    store.setKeys({kPeer1});
    assert(admission.configure(store, owner, false));
    assert(admission.state() == State::Legacy);
    assert(rebooted.configure(store, Owner{}, false));
    assert(rebooted.state() == State::None && store.keyPeers.empty() &&
           store.decodedV2().state == State::None);
  }

  // 7. linkClosed() clears legacy proof and cancels an open pairing window.
  {
    TestStore store;
    store.setKeys({kPeer1});
    Admission admission;
    assert(admission.configure(store, owner, false));
    Registry registry;
    const auto linkKey = registry.admit(1, 0, kPeer1, true);
    registry.setSession(linkKey, Role::Owner, 70, 1);
    auto ownerLink = registry.find(linkKey);
    admission.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, ownerLink, true, kPeer1, 2, true) ==
           Proof::LegacyRestored);
    admission.exitEncEvent();
    ownerLink.encrypted = true;
    ownerLink.legacyBond = true;
    assert(admission.canPair(ownerLink));
    // Stale generation cannot clear live proof.
    auto staleKey = linkKey;
    staleKey.generation += 99;
    assert(!admission.linkClosed(staleKey));
    assert(admission.canPair(ownerLink));
    // Closing the actual link clears the proof.
    assert(!admission.linkClosed(linkKey));
    assert(!admission.canPair(ownerLink));
    assert(!admission.promoteLegacy(store, ownerLink, owner, false));
  }
}

// Faithful 3-store NimBLE double (OUR_SEC, PEER_SEC, CCCD) wired through the
// shared PeerStoreOps template used by music_bond.cpp.
struct NimbleStoreDouble {
  struct SecEntry {
    music_bond::StoreAddr addr{};
    music_bond::SecPresence presence{};
  };
  struct CccdEntry {
    music_bond::StoreAddr addr{};
    uint16_t handle = 0;
  };

  std::vector<SecEntry> ourSecs;
  std::vector<SecEntry> peerSecs;
  std::vector<CccdEntry> cccds;

  bool failReadOurSec = false;
  bool failReadPeerSec = false;
  bool failIterateOurSec = false;
  bool failIteratePeerSec = false;
  bool failIterateCccd = false;
  bool failDeleteOurSec = false;
  bool failDeletePeerSec = false;
  bool failDeleteCccd = false;
  bool failClearOurSec = false;
  bool failClearPeerSec = false;
  bool failClearCccd = false;
  int clearAllCalls = 0;
  int deletePeerCalls = 0;

  static music_bond::StoreAddr addrFor(uint64_t peer) {
    return music_bond::addrFromPeerKey(peer);
  }

  void addOurSec(uint64_t peer, music_bond::SecPresence p = {true, false, false}) {
    ourSecs.push_back({addrFor(peer), p});
  }
  void addPeerSec(uint64_t peer, music_bond::SecPresence p = {true, true, false}) {
    peerSecs.push_back({addrFor(peer), p});
  }
  void addCccd(uint64_t peer, uint16_t handle = 1) {
    cccds.push_back({addrFor(peer), handle});
  }
  void addFullBond(uint64_t peer) {
    addOurSec(peer, {true, false, false});
    addPeerSec(peer, {true, true, false});
    addCccd(peer, 1);
    addCccd(peer, 2);
  }

  bool hasOurSec(uint64_t peer) const {
    const auto a = addrFor(peer);
    for (const auto &e : ourSecs)
      if (e.addr == a) return true;
    return false;
  }
  bool hasPeerSec(uint64_t peer) const {
    const auto a = addrFor(peer);
    for (const auto &e : peerSecs)
      if (e.addr == a) return true;
    return false;
  }
  bool hasCccd(uint64_t peer) const {
    const auto a = addrFor(peer);
    for (const auto &e : cccds)
      if (e.addr == a) return true;
    return false;
  }

  music_bond::KeyReadResult readSec(music_bond::StoreObject obj,
                                    const music_bond::StoreAddr &addr,
                                    music_bond::SecPresence &out) {
    out = {};
    if (obj == music_bond::StoreObject::OurSec) {
      if (failReadOurSec) return music_bond::KeyReadResult::Error;
      for (const auto &e : ourSecs) {
        if (e.addr == addr) {
          out = e.presence;
          return music_bond::KeyReadResult::Found;
        }
      }
      return music_bond::KeyReadResult::NotFound;
    }
    if (obj == music_bond::StoreObject::PeerSec) {
      if (failReadPeerSec) return music_bond::KeyReadResult::Error;
      for (const auto &e : peerSecs) {
        if (e.addr == addr) {
          out = e.presence;
          return music_bond::KeyReadResult::Found;
        }
      }
      return music_bond::KeyReadResult::NotFound;
    }
    return music_bond::KeyReadResult::Error;
  }

  template <typename Fn>
  bool iteratePeers(music_bond::StoreObject obj, Fn &&onPeer) {
    if (obj == music_bond::StoreObject::OurSec) {
      if (failIterateOurSec) return false;
      for (size_t i = 0; i < ourSecs.size(); ++i)
        if (!onPeer(ourSecs[i].addr)) return true;
      return true;
    }
    if (obj == music_bond::StoreObject::PeerSec) {
      if (failIteratePeerSec) return false;
      for (size_t i = 0; i < peerSecs.size(); ++i)
        if (!onPeer(peerSecs[i].addr)) return true;
      return true;
    }
    if (failIterateCccd) return false;
    for (size_t i = 0; i < cccds.size(); ++i)
      if (!onPeer(cccds[i].addr)) return true;
    return true;
  }

  bool deletePeer(const music_bond::StoreAddr &addr) {
    ++deletePeerCalls;
    const auto matches = [&](const music_bond::StoreAddr &entry) {
      return addr.isAny() || entry == addr;
    };
    if (failDeleteOurSec) return false;
    ourSecs.erase(std::remove_if(ourSecs.begin(), ourSecs.end(),
                                 [&](const SecEntry &e) { return matches(e.addr); }),
                  ourSecs.end());
    if (failDeletePeerSec) return false;
    peerSecs.erase(std::remove_if(peerSecs.begin(), peerSecs.end(),
                                  [&](const SecEntry &e) { return matches(e.addr); }),
                   peerSecs.end());
    if (failDeleteCccd) return false;
    cccds.erase(std::remove_if(cccds.begin(), cccds.end(),
                               [&](const CccdEntry &e) { return matches(e.addr); }),
                cccds.end());
    return true;
  }

  bool clearAll() {
    ++clearAllCalls;
    if (failClearOurSec) return false;
    ourSecs.clear();
    if (failClearPeerSec) return false;
    peerSecs.clear();
    if (failClearCccd) return false;
    cccds.clear();
    return true;
  }
};

struct SharedPeerStore {
  NimbleStoreDouble backend;
  music_bond::PeerStoreOps<NimbleStoreDouble, 3, 8> ops{backend};
  bool hasV2 = false;
  std::vector<uint8_t> v2Bytes;
  bool failLoad = false;
  bool failSave = false;

  music_bond::Record decodedV2() const {
    assert(hasV2);
    music_bond::Record record{};
    assert(music_bond::decodeV2(v2Bytes.data(), v2Bytes.size(), record));
    return record;
  }

  music_bond::LoadStatus load(music_bond::Record &out) {
    out = {};
    if (failLoad) return music_bond::LoadStatus::Error;
    if (!hasV2) return music_bond::LoadStatus::NotFound;
    return music_bond::decodeV2(v2Bytes.data(), v2Bytes.size(), out)
               ? music_bond::LoadStatus::Found
               : music_bond::LoadStatus::Error;
  }

  bool save(const music_bond::Record &record) {
    if (failSave) return false;
    std::array<uint8_t, music_bond::kRecordV2Size> encoded{};
    if (!music_bond::encodeV2(record, encoded)) return false;
    v2Bytes.assign(encoded.begin(), encoded.end());
    hasV2 = true;
    return true;
  }

  bool readKeys(uint64_t peer, bool &present) {
    return ops.readKeys(peer, present);
  }
  bool hasKeys(uint64_t peer) { return ops.hasKeys(peer); }
  bool listBondedPeers(music_bond::PeerSet &out) {
    return ops.listBondedPeers(out);
  }
  bool keepOnly(const music_bond::PeerSet &keep) { return ops.keepOnly(keep); }
};

static void bondRegressions() {
  using namespace music_bond;
  const Owner owner{0x11, 0x22, 0x33, 0x44};
  constexpr uint64_t kPeer1 = 0x100000000101ULL;
  constexpr uint64_t kPeer2 = 0x100000000102ULL;
  constexpr uint64_t kPeer3 = 0x100000000103ULL;
  constexpr uint64_t kPeer4 = 0x100000000104ULL;

  // MU-R1 policy gate: invalid ownership disables admission without touching
  // stored NimBLE keys or NVS records and rejects encrypted reconnects.
  {
    SharedPeerStore store;
    store.backend.addFullBond(kPeer1);
    assert(store.save(Record::active(owner, kPeer1)));

    Admission admission;
    assert(!admission.configure(store, false, owner, false));
    assert(!admission.enabled() && admission.state() == State::None);
    assert(store.decodedV2().state == State::Active);
    assert(store.backend.hasOurSec(kPeer1) && store.backend.hasPeerSec(kPeer1) &&
           store.backend.hasCccd(kPeer1));

    Registry registry;
    const auto linkKey = registry.admit(1, 0, kPeer1, true);
    auto link = registry.find(linkKey);
    admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, link, true, kPeer1, 10, true) == Proof::Reject);
    admission.exitEncEvent();
  }

  // MU-R2a: Interrupted deletion after OUR_SEC leaks PEER_SEC and CCCD.
  // Reboot in Erasing must clear all three stores via clearAll() before None,
  // and must stay Erasing if clearAll() fails on PEER_SEC or CCCD.
  {
    SharedPeerStore store;
    store.backend.addFullBond(kPeer1);
    assert(store.save(Record::active(owner, kPeer1)));

    Admission admission;
    assert(admission.configure(store, true, owner, false));
    assert(admission.state() == State::Active);
    assert(admission.change(store, Action::Retire, false) == Result::Ok);

    // Simulate power loss/error after OUR_SEC is erased while PEER_SEC & CCCD remain.
    store.backend.failClearPeerSec = true;
    assert(admission.change(store, Action::Erase, false) == Result::StorageError);
    assert(store.backend.clearAllCalls == 1);
    assert(store.backend.ourSecs.empty());
    assert(!store.backend.peerSecs.empty() && !store.backend.cccds.empty());
    assert(store.decodedV2().state == State::Erasing);

    // Reboot while CCCD clear still fails: stays Erasing, does not commit None.
    store.backend.failClearPeerSec = false;
    store.backend.failClearCccd = true;
    Admission rebootFail;
    assert(!rebootFail.configure(store, true, owner, false));
    assert(store.backend.ourSecs.empty() && store.backend.peerSecs.empty());
    assert(!store.backend.cccds.empty());
    assert(store.decodedV2().state == State::Erasing);

    // Next reboot clears remaining CCCD and commits None.
    store.backend.failClearCccd = false;
    Admission rebootOk;
    assert(rebootOk.configure(store, true, owner, false));
    assert(rebootOk.state() == State::None);
    assert(store.decodedV2().state == State::None);
    assert(store.backend.ourSecs.empty() && store.backend.peerSecs.empty() &&
           store.backend.cccds.empty());
  }

  // MU-R2b: Non-empty keepOnly() enumerates OUR_SEC, PEER_SEC, and CCCD so
  // leaked PEER_SEC-only and CCCD-only peers (up to capacity) are cleaned while
  // preserving the kept peer, and fails closed on store errors or BLE_ADDR_ANY.
  {
    SharedPeerStore store;
    store.backend.addFullBond(kPeer1);
    // Simulate interrupted deletePeer on kPeer2 & kPeer3 (OUR_SEC gone, PEER_SEC + CCCD left)
    // and CCCD-only leftovers for additional distinct peers.
    store.backend.addPeerSec(kPeer2);
    store.backend.addPeerSec(kPeer3);
    store.backend.addCccd(kPeer2, 1);
    store.backend.addCccd(kPeer4, 1);
    store.backend.addCccd(0x100000000105ULL, 1);
    store.backend.addCccd(0x100000000106ULL, 1);
    store.backend.addCccd(0x100000000107ULL, 1);
    store.backend.addCccd(0x100000000108ULL, 1);

    // Read error during PEER_SEC or CCCD enumeration fails closed without deleting.
    store.backend.failIteratePeerSec = true;
    assert(!store.keepOnly(PeerSet::single(kPeer1)));
    store.backend.failIteratePeerSec = false;
    store.backend.failIterateCccd = true;
    assert(!store.keepOnly(PeerSet::single(kPeer1)));
    store.backend.failIterateCccd = false;
    assert(store.backend.deletePeerCalls == 0);

    // Mid-delete fault on PEER_SEC returns false; subsequent retry finishes cleanup.
    store.backend.failDeletePeerSec = true;
    assert(!store.keepOnly(PeerSet::single(kPeer1)));
    store.backend.failDeletePeerSec = false;
    assert(store.keepOnly(PeerSet::single(kPeer1)));
    assert(store.backend.ourSecs.size() == 1 && store.backend.hasOurSec(kPeer1));
    assert(store.backend.peerSecs.size() == 1 && store.backend.hasPeerSec(kPeer1));
    assert(store.backend.cccds.size() == 2 && store.backend.hasCccd(kPeer1));

    // A corrupt BLE_ADDR_ANY entry in non-empty keepOnly fails closed rather
    // than deleting the kept peer.
    store.backend.cccds.push_back({StoreAddr{}, 9});
    assert(!store.keepOnly(PeerSet::single(kPeer1)));
    assert(store.backend.hasOurSec(kPeer1) && store.backend.hasPeerSec(kPeer1));
  }

  // MU-R2c: Partial keys are never promoted to Legacy on first-boot upgrade,
  // and read errors fail closed without discarding keys.
  {
    // PEER_SEC-only (leaked after interrupted OUR_SEC delete) + CCCD on NotFound:
    // not promoted to Legacy; cleared to None.
    SharedPeerStore store;
    store.backend.addPeerSec(kPeer1);
    store.backend.addCccd(kPeer1, 1);
    bool present = true;
    assert(store.readKeys(kPeer1, present) && !present);
    Admission admission;
    assert(admission.configure(store, true, owner, false));
    assert(admission.state() == State::None);
    assert(store.decodedV2().state == State::None);
    assert(store.backend.ourSecs.empty() && store.backend.peerSecs.empty() &&
           store.backend.cccds.empty());

    // OUR_SEC-only (interrupted pairing before PEER_SEC write) on NotFound:
    // not promoted to Legacy; cleared to None.
    SharedPeerStore ourOnly;
    ourOnly.backend.addOurSec(kPeer1);
    assert(ourOnly.readKeys(kPeer1, present) && !present);
    Admission ourOnlyAdmission;
    assert(ourOnlyAdmission.configure(ourOnly, true, owner, false));
    assert(ourOnlyAdmission.state() == State::None);
    assert(ourOnly.backend.ourSecs.empty());

    // Mixed complete bond + partial PEER_SEC + partial OUR_SEC + CCCD-only:
    // only the complete bond is promoted to Legacy, and all partial leftovers
    // are purged from all three stores.
    SharedPeerStore mixed;
    // Non-SC peripheral bond (OUR_SEC LTK + PEER_SEC IRK) is valid and complete.
    mixed.backend.addOurSec(kPeer1, {true, false, false});
    mixed.backend.addPeerSec(kPeer1, {false, true, false});
    mixed.backend.addCccd(kPeer1, 1);
    mixed.backend.addPeerSec(kPeer2, {true, true, false});
    mixed.backend.addOurSec(kPeer3, {true, false, false});
    mixed.backend.addCccd(kPeer4, 1);

    // Transient PEER_SEC read error fails closed without discarding any keys.
    mixed.backend.failReadPeerSec = true;
    Admission errAdmission;
    assert(!errAdmission.configure(mixed, true, owner, false));
    assert(!errAdmission.enabled() && mixed.backend.hasOurSec(kPeer1) &&
           mixed.backend.hasPeerSec(kPeer1) && !mixed.hasV2);
    mixed.backend.failReadPeerSec = false;

    Admission okAdmission;
    assert(okAdmission.configure(mixed, true, owner, false));
    assert(okAdmission.state() == State::Legacy);
    assert(okAdmission.legacyPeers() == PeerSet::single(kPeer1));
    assert(mixed.backend.ourSecs.size() == 1 && mixed.backend.hasOurSec(kPeer1));
    assert(mixed.backend.peerSecs.size() == 1 && mixed.backend.hasPeerSec(kPeer1));
    assert(mixed.backend.cccds.size() == 1 && mixed.backend.hasCccd(kPeer1));
  }

  // MU-R3: observe() cancels an open pairing window on LegacyRestored and
  // Restored so sm_bonding/UI Pairing close immediately and Retire/Erase/Pair
  // are not blocked for 30 s.
  {
    SharedPeerStore store;
    store.backend.addFullBond(kPeer1);
    Admission admission;
    assert(admission.configure(store, true, owner, false));
    assert(admission.state() == State::Legacy);

    Registry registry;
    const auto ownerKey = registry.admit(1, 0, kPeer1, true);
    registry.setSession(ownerKey, Role::Owner, 10, 1);
    auto ownerLink = registry.find(ownerKey);
    assert(!ownerLink.encrypted && admission.canPair(ownerLink));

    // Unencrypted owner opens pairing window, then iOS restores legacy LTK.
    assert(admission.begin(ownerLink, false, 100));
    assert(admission.pairing());
    assert(admission.allowRepeatPairing(ownerLink, 101));
    assert(admission.change(store, Action::Retire, false) == Result::Denied);

    admission.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, ownerLink, true, kPeer1, 105, true) ==
           Proof::LegacyRestored);
    admission.exitEncEvent();

    assert(!admission.pairing());
    assert(!admission.allowRepeatPairing(ownerLink, 105));
    ownerLink.encrypted = true;
    ownerLink.legacyBond = true;
    ownerLink.peerKey = kPeer1;
    assert(admission.canPair(ownerLink));
    assert(admission.change(store, Action::Retire, true) == Result::Ok);
    assert(admission.state() == State::LegacyRetiring);
    assert(admission.change(store, Action::Cancel, true) == Result::Ok);
    assert(admission.state() == State::Legacy);
    assert(admission.promoteLegacy(store, ownerLink, owner, false));
    assert(admission.state() == State::Active);

    // Same for Active bond: unencrypted owner opens pairing window, iOS restores LTK.
    auto unencActive = ownerLink;
    unencActive.encrypted = false;
    unencActive.legacyBond = false;
    unencActive.media = false;
    assert(admission.begin(unencActive, false, 200));
    assert(admission.pairing());
    admission.enterEncEvent({unencActive.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, unencActive, true, kPeer1, 205, true) ==
           Proof::Restored);
    admission.exitEncEvent();
    assert(!admission.pairing());
    assert(!admission.allowRepeatPairing(unencActive, 205));
    assert(admission.change(store, Action::Retire, true) == Result::Ok);
  }

  // MU-R4: promoteLegacy() runs keepOnly() before save(Active), so a keepOnly()
  // failure leaves Legacy durable in RAM/flash with legacy proof intact and
  // allows immediate retry on the same live link without wedging or reconnect.
  {
    SharedPeerStore store;
    store.backend.addFullBond(kPeer1);
    Admission admission;
    assert(admission.configure(store, true, owner, false));
    assert(admission.state() == State::Legacy);

    // Inject a leaked PEER_SEC entry for another peer and fail its deletion.
    store.backend.addPeerSec(kPeer2);
    Registry registry;
    const auto ownerKey = registry.admit(1, 0, kPeer1, true);
    registry.setSession(ownerKey, Role::Owner, 20, 1);
    auto ownerLink = registry.find(ownerKey);
    admission.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(admission.observe(store, ownerLink, true, kPeer1, 10, true) ==
           Proof::LegacyRestored);
    admission.exitEncEvent();
    ownerLink.encrypted = true;
    ownerLink.legacyBond = true;
    ownerLink.peerKey = kPeer1;
    assert(admission.canPair(ownerLink));

    store.backend.failDeletePeerSec = true;
    assert(!admission.promoteLegacy(store, ownerLink, owner, false));
    assert(admission.state() == State::Legacy);
    assert(store.decodedV2().state == State::Legacy);
    assert(admission.canPair(ownerLink));
    assert(store.hasKeys(kPeer1));
    store.backend.failDeletePeerSec = false;

    // Save failure after keepOnly() succeeds also stays cleanly in Legacy.
    store.failSave = true;
    assert(!admission.promoteLegacy(store, ownerLink, owner, false));
    assert(admission.state() == State::Legacy);
    assert(store.decodedV2().state == State::Legacy);
    assert(admission.canPair(ownerLink));
    assert(store.hasKeys(kPeer1) && !store.backend.hasPeerSec(kPeer2));
    store.failSave = false;

    // Retry on the same live link succeeds without reconnect.
    assert(admission.promoteLegacy(store, ownerLink, owner, false));
    assert(admission.state() == State::Active && admission.peer() == kPeer1);
    assert(store.decodedV2().state == State::Active &&
           store.decodedV2().peer == kPeer1);
    assert(store.hasKeys(kPeer1) && !store.backend.hasPeerSec(kPeer2));
  }

  // MU-R5: Post-boot ownership invalidation disables Active/Legacy admission
  // without deleting stored keys, rejects live and future restores/pairing,
  // and keeps racing finish() from wiping stored keys.
  {
    SharedPeerStore activeStore;
    activeStore.backend.addFullBond(kPeer1);
    assert(activeStore.save(Record::active(owner, kPeer1)));
    Admission active;
    assert(active.configure(activeStore, true, owner, false));
    assert(active.state() == State::Active);

    Registry registry;
    const auto linkKey = registry.admit(1, 0, kPeer1, true);
    registry.setSession(linkKey, Role::Owner, 30, 1);
    auto ownerLink = registry.find(linkKey);

    // Healthy control: valid ownership restores Active bond.
    active.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(active.observe(activeStore, ownerLink, true, kPeer1, 10, true) ==
           Proof::Restored);
    active.exitEncEvent();

    // Invalid ownership shuts off restore and future pairing, preserving keys.
    active.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(active.observe(activeStore, ownerLink, true, kPeer1, 11, false) ==
           Proof::Reject);
    active.exitEncEvent();
    assert(!active.enabled() && active.state() == State::None);
    assert(activeStore.hasKeys(kPeer1));
    assert(activeStore.decodedV2().state == State::Active &&
           activeStore.decodedV2().peer == kPeer1);
    assert(!active.canPair(ownerLink));
    assert(!active.begin(ownerLink, false, 12));
    assert(!active.allowRepeatPairing(ownerLink, 12));
    assert(active.change(activeStore, Action::Retire, false) == Result::Denied);
    active.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(active.observe(activeStore, ownerLink, true, kPeer1, 13, true) ==
           Proof::Reject);
    active.exitEncEvent();
    assert(activeStore.hasKeys(kPeer1));

    // Legacy bond disabled on ownership invalidation preserves stored keys.
    SharedPeerStore legacyStore;
    legacyStore.backend.addFullBond(kPeer1);
    Admission legacy;
    assert(legacy.configure(legacyStore, true, owner, false));
    assert(legacy.state() == State::Legacy);
    legacy.enterEncEvent({ownerLink.handle, 0, true, true, true, true, true});
    assert(legacy.observe(legacyStore, ownerLink, true, kPeer1, 20, false) ==
           Proof::Reject);
    legacy.exitEncEvent();
    assert(!legacy.enabled() && legacy.state() == State::None);
    assert(legacyStore.hasKeys(kPeer1));
    assert(!legacy.promoteLegacy(legacyStore, ownerLink, owner, false));

    // Racing finish() after disable() does not complete or wipe stored keys.
    SharedPeerStore raceStore;
    raceStore.backend.addFullBond(kPeer1);
    assert(raceStore.save(Record::active(owner, kPeer1)));
    Admission racing;
    assert(racing.configure(raceStore, true, owner, false));
    assert(racing.begin(ownerLink, false, 30));
    racing.enterEncEvent({ownerLink.handle, 0, false, false, true, true, true});
    assert(racing.observe(raceStore, ownerLink, true, kPeer2, 31, true) ==
           Proof::AwaitKeys);
    racing.exitEncEvent();
    assert(racing.writeOurSec(kPeer2, true, 5, [&] {
             raceStore.backend.addOurSec(kPeer2);
             return 0;
           }) == 0);
    assert(racing.writePeerSec(kPeer2, true, 5, [&] {
             raceStore.backend.addPeerSec(kPeer2);
             return 0;
           }) == 0);
    racing.disable();
    auto finishLink = ownerLink;
    const auto finished = racing.finish(
        raceStore, finishLink, {true, true, true, kPeer2}, owner, 32);
    assert(!finished.current && !finished.accepted);
    assert(!racing.enabled() && racing.state() == State::None);
    assert(raceStore.hasKeys(kPeer1) && raceStore.hasKeys(kPeer2));
  }
}

int main() {
  radioAndTransport();
  classification();
  bondCodec();
  bondLifecycle();
  bondAdmission();
  bondUpgradeAndRecovery();
  bondRegressions();
  std::cout << "Two-link transport and bond lifecycle checks passed\n";
}
