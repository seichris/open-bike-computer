#pragma once
#include "music_bond_policy.hpp"

namespace music_bond {
// All methods below execute on the NimBLE host, except boot before advertising.
enum class Proof : uint8_t { None, Restored, AwaitKeys, Reject };
using Resolve = Link (*)(uint16_t);
using Commit = void (*)(const Link &, bool);
void configure(Resolve resolve, Commit commit, bool maintenance);
bool request(const Link &owner, bool watchLeads);
void expire(const Link &owner);
void cancel();
Proof observe(const Link &link, bool encrypted, uint64_t identity);
State state();
bool pairing();
Result change(Action action, bool anyEncrypted);
void forget();
} // namespace music_bond
