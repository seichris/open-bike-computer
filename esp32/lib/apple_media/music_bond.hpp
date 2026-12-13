#pragma once
#include "music_bond_policy.hpp"

namespace music_bond {
// All methods below execute on the NimBLE host, except boot before advertising.
using Resolve = Link (*)(uint16_t);
using Commit = void (*)(const Link &, bool);
using ReadOwner = bool (*)(Owner &);
void configure(Resolve resolve, Commit commit, ReadOwner readOwner,
               bool maintenance, bool ownershipValid, const Owner &owner);
bool canPair(const Link &owner);
bool request(const Link &owner, bool watchLeads);
void expire(const Link &owner);
void cancel();
void linkClosed(ble_link_snapshot::Key link);
Proof observe(const Link &link, bool encrypted, uint64_t identity,
              bool ownershipValid = true);
State state();
bool pairing();
Result change(Action action, bool anyEncrypted);
void disable();
void forget();
} // namespace music_bond
