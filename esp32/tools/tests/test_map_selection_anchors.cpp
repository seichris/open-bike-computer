#define main map_stream_install_fixture_main
#include "test_map_stream_install.cpp"
#undef main
#include "../../lib/map_transfer/map_selection_anchor.hpp"
#include "../../lib/map_transfer/map_file_io.hpp"
#include <cstring>

#if defined(MAP_RECOVERY_INSTRUMENT_FUNCTIONS)
namespace {
void *recoveryEntry = nullptr;
bool observeRecovery = false;
unsigned recoveryDepth = 0;
unsigned maximumRecoveryDepth = 0;
}
extern "C" __attribute__((no_instrument_function))
void __cyg_profile_func_enter(void *function, void *) {
  if (observeRecovery && function == recoveryEntry) {
    ++recoveryDepth;
    if (recoveryDepth > maximumRecoveryDepth)
      maximumRecoveryDepth = recoveryDepth;
  }
}
extern "C" __attribute__((no_instrument_function))
void __cyg_profile_func_exit(void *function, void *) {
  if (observeRecovery && function == recoveryEntry)
    --recoveryDepth;
}
#endif

namespace {
namespace anchor = map_transfer::selection_anchor;
class TornSelectionWriteInstaller : public MapTransferInstaller {
public:
  explicit TornSelectionWriteInstaller(const std::string &root)
      : MapTransferInstaller(root), root_(root) {}
protected:
  bool writeTextFileAtomic(const std::string &path,
                           const std::string &text) const override {
    if (failNextSelection_ && path == root_ + "/VECTMAP/active-map.json") {
      failNextSelection_ = false;
      ::unlink(path.c_str());
      writeFile(root_ + "/VECTMAP/.activation-transaction.json", "{torn");
      return false;
    }
    return MapTransferInstaller::writeTextFileAtomic(path, text);
  }
private:
  std::string root_;
  mutable bool failNextSelection_ = true;
};

void testFailedCanonicalWriteRecoversVerifiedPredecessor() {
  const auto root = tempRoot();
  MapTransferInstaller initial(root);
  prepareReadyRoot(root, "previous");
  assert(initial.activateReadyStreamMap("previous").ok);
  prepareReadyRoot(root, "candidate");
  TornSelectionWriteInstaller installer(root);
#if defined(MAP_RECOVERY_INSTRUMENT_FUNCTIONS)
  const auto member = &MapTransferInstaller::recoverInterruptedActivation;
  std::memcpy(&recoveryEntry, &member, sizeof(recoveryEntry));
  recoveryDepth = maximumRecoveryDepth = 0;
  observeRecovery = true;
#endif
  std::string firstRecovery;
  const auto result = installer.recoverPendingStreamActivation({},
      [](void *context, const char *code) { *static_cast<std::string *>(context) = code; }, &firstRecovery);
  assert(firstRecovery == "stream_active_write");
#if defined(MAP_RECOVERY_INSTRUMENT_FUNCTIONS)
  observeRecovery = false;
  assert(recoveryDepth == 0 && maximumRecoveryDepth == 1);
#endif
  // Recovery restores availability, and cannot turn the failed replacement
  // into an installed result or destroy the still-verifiable candidate.
  assert(!result.ok && result.code == "stream_active_write");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == "previous");
  assert(readFile(root + selected.root + "/+0000+0000/0.fmb") == kPayload0);
  assert(exists(root + "/VECTMAP/.maps/candidate/.ready"));
  std::filesystem::remove_all(root);
}

void testInvalidJournalAndMissingSelectionRecoverWithoutRecursion() {
  const auto root = tempRoot();
  MapTransferInstaller installer(root);
  prepareReadyRoot(root, "previous");
  assert(installer.activateReadyStreamMap("previous").ok);
  prepareReadyRoot(root, "candidate");
  assert(installer.activateReadyStreamMap("candidate").ok);
  assert(::unlink((root + "/VECTMAP/active-map.json").c_str()) == 0);
  writeFile(root + "/VECTMAP/.activation-transaction.json", "{torn");

#if defined(MAP_RECOVERY_INSTRUMENT_FUNCTIONS)
  // Clang/GCC on the supported Darwin/Linux hosts use the Itanium member
  // pointer ABI: a nonvirtual entry address followed by a this adjustment.
  // Instrument the actual production call, rather than an imitation of it.
  const auto member = &MapTransferInstaller::recoverInterruptedActivation;
  static_assert(sizeof(member) == 2 * sizeof(void *));
  std::memcpy(&recoveryEntry, &member, sizeof(recoveryEntry));
  recoveryDepth = maximumRecoveryDepth = 0;
  observeRecovery = true;
#endif
  const auto result = installer.recoverInterruptedActivation();
#if defined(MAP_RECOVERY_INSTRUMENT_FUNCTIONS)
  observeRecovery = false;
  assert(recoveryDepth == 0);
  assert(maximumRecoveryDepth == 1);
#endif
  assert(result.ok);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == "previous");
  assert(selected.previousSessionId.empty());
  assert(readFile(root + selected.root + "/+0000+0000/0.fmb") == kPayload0);
  assert(!exists(root + "/VECTMAP/.activation-transaction.json"));
  std::filesystem::remove_all(root);
}
void testAnchorEnvelopeRejectsCorruptionAndUnknownSchemas() {
  anchor::Record record{1,"device-a","operation-a","{\"mapId\":\"known\"}\n"}, restored;
  auto bytes=anchor::encode(record);
  assert(anchor::decode(bytes,restored)==anchor::Decode::Valid);
  assert(restored.sequence==1 && restored.selection==record.selection);
  for(size_t i=0;i<bytes.size();++i) {
    auto damaged=bytes; damaged[i]^=1;
    assert(anchor::decode(damaged,restored)!=anchor::Decode::Valid);
  }
  auto future=bytes; future[future.find("/1")+1]='2';
  assert(anchor::decode(future,restored)==anchor::Decode::Unsupported);
  record.sequence=UINT64_MAX; assert(anchor::decode(anchor::encode(record),restored)==anchor::Decode::Valid);
  record.device="bad\nheader"; assert(anchor::encode(record).empty());
}

void testAnchorsRestoreOnlyExactVerifiedPredecessors() {
  const auto root=tempRoot();
  const auto active=root+"/VECTMAP/active-map.json";
  const auto slot0=root+"/VECTMAP/.selection-anchor-0";
  const auto slot1=root+"/VECTMAP/.selection-anchor-1";
  prepareReadyRoot(root,"previous"); MapTransferInstaller installer(root);
  size_t progress=0;
  installer.setStorageProgressCallback([](void *context) { ++*static_cast<size_t*>(context); }, &progress);
  assert(installer.activateReadyStreamMap("previous").ok);
  const auto previousJson=readFile(active);
  prepareReadyRoot(root,"candidate"); assert(installer.activateReadyStreamMap("candidate").ok);
  const auto candidateJson=readFile(active);
  assert(progress>0); // Actual hash IO, not request/status polling, reports progress.
  anchor::Record first;
  assert(anchor::decode(readFile(slot0),first)==anchor::Decode::Valid);
  assert(first.sequence==1 && first.selection==previousJson);
  assert(!exists(slot1));
  assert(::unlink(active.c_str())==0);
  for(unsigned pass=0;pass<3;++pass) assert(installer.recoverInterruptedActivation().ok);
  assert(readFile(active)==previousJson); // Full canonical bytes, including all previous/target fields.

  // One corrupt slot can never hide the independently valid alternate.
  anchor::Record second=first; second.sequence=2;
  writeFile(slot1,anchor::encode(second)); writeFile(slot0,"torn");
  assert(::unlink(active.c_str())==0);
  assert(installer.recoverInterruptedActivation().ok && readFile(active)==previousJson);

  // Unknown schema rejects recovery even beside a valid old slot; preserve evidence.
  auto future=anchor::encode(first); future[future.find("/1")+1]='2'; writeFile(slot0,future);
  assert(::unlink(active.c_str())==0);
  assert(installer.recoverInterruptedActivation().code=="selection_anchor_schema");
  assert(installer.recoverPendingStreamActivation().code=="selection_anchor_schema");
  assert(!exists(active) && readFile(slot0)==future);

  // A future oversized slot cannot be silently ignored beside a valid slot.
  writeFile(slot0,std::string(anchor::kMaximumBytes+1,'x'));
  assert(installer.recoverInterruptedActivation().code=="selection_anchor_read");
  assert(!exists(active));

  // Conflicting same-sequence records are not an invitation to choose a root.
  first.sequence=second.sequence;
  writeFile(slot0,anchor::encode(first)); second.selection=candidateJson;
  writeFile(slot1,anchor::encode(second));
  assert(installer.recoverInterruptedActivation().code=="selection_anchor_conflict");
  assert(!exists(active));

  // A moved card cannot supply another device's recovery authority, and its
  // anchor refuses recovery while it is at least as new as this board's own.
  second=first; second.device="different-device";
  writeFile(slot1,anchor::encode(second));
  assert(installer.recoverInterruptedActivation().code=="selection_anchor_device");
  assert(!exists(active));
  second.sequence=first.sequence-1; writeFile(slot1,anchor::encode(second));
  assert(installer.recoverInterruptedActivation().ok && readFile(active)==previousJson);
  assert(::unlink(active.c_str())==0);

  // A checksum authenticates metadata consistency, not map bytes. Rehash the
  // exact referenced payload; never restore a corrupt root just because the
  // marker/receipt files and unrelated ready candidates look plausible. The
  // card then has no selection, which must not block the next one.
  writeFile(slot1,anchor::encode(first));
  writeFile(root+"/VECTMAP/.maps/previous/+0000+0000/0.fmb","damaged");
  const auto unusable=installer.recoverInterruptedActivation();
  assert(unusable.ok && unusable.code=="selection_anchor_unusable");
  assert(readFile(slot1)==anchor::encode(first)); // Kept for a later attempt.
  assert(!exists(active));
  std::filesystem::remove_all(root);
}

// The background check that follows a switch, without its pauses.
std::string checkContents(const MapTransferInstaller &installer, const std::string &session) {
  MapTransferInstaller::ContentsCheck check;
  check.sessionId = session;
  return installer.resumeContentsCheck(check, nullptr).code;
}

// A card keeps its anchors when it moves to another board. That board's
// anchors are not this board's evidence: they keep no map from removal and
// block no selection. This board's anchors replace them one slot at a time and
// are numbered above them, so its first selection is already recoverable.
// Recovery never restores another board's anchor and refuses while one is the
// newest, and the original board keeps working after the move.
void testMovedCardSelectsOnAnotherBoard() {
  const auto root=tempRoot();
  const auto active=root+"/VECTMAP/active-map.json";
  const auto slot0=root+"/VECTMAP/.selection-anchor-0";
  const auto slot1=root+"/VECTMAP/.selection-anchor-1";
  const std::string deviceA(32,'a'), deviceB(32,'b');
  const auto anchorRecord=[&](const std::string &slot) {
    anchor::Record record;
    assert(anchor::decode(readFile(slot),record)==anchor::Decode::Valid);
    return record;
  };
  MapTransferInstaller boardA(root); boardA.setOperationDeviceID(deviceA);
  for(const auto *session:{"a-one","a-two","a-three"}) {
    prepareReadyRoot(root,session); assert(boardA.activateReadyStreamMap(session).ok);
  }
  assert(anchorRecord(slot0).device==deviceA && anchorRecord(slot1).device==deviceA);
  map_transfer::InstalledMap aOne;
  assert(boardA.readInstalledMap("a-one",aOne).ok);
  // Board A's own anchor still keeps its predecessor.
  assert(boardA.removeInstalledMap("a-one",aOne.manifestReceipt).code=="library_in_use");

  MapTransferInstaller boardB(root); boardB.setOperationDeviceID(deviceB);
  assert(boardB.removeInstalledMap("a-one",aOne.manifestReceipt).ok);
  // Before board B selects anything, a lost pointer is not recovered from
  // board A's anchors. Board B's next selection names no predecessor.
  auto predecessor=readFile(active);
  assert(::unlink(active.c_str())==0);
  assert(boardB.recoverInterruptedActivation().code=="selection_anchor_device");
  assert(!exists(active));
  writeFile(active,predecessor);

  prepareReadyRoot(root,"b-one");
  const auto installed=boardB.activateReadyStreamMap("b-one");
  if(!installed.ok) std::cerr << installed.code << ": " << installed.message << "\n";
  assert(installed.ok);
  ActiveMapSelection selected;
  assert(boardB.readActiveMap(selected).ok && selected.sessionId=="b-one");
  auto newer=anchorRecord(slot0), older=anchorRecord(slot1);
  assert(newer.device==deviceB && older.device==deviceA && newer.sequence>older.sequence);

  // Board B's first anchor outranks board A's other one, so a lost pointer
  // recovers board B's exact predecessor.
  assert(::unlink(active.c_str())==0);
  assert(boardB.recoverInterruptedActivation().code=="recovered_anchor");
  assert(readFile(active)==predecessor);
  // Later selections replace board A's last anchor.
  map_transfer::InstalledMap bOne, aTwo;
  assert(boardB.readInstalledMap("b-one",bOne).ok);
  assert(boardB.selectInstalledMap("b-one",bOne.manifestReceipt).ok);
  assert(checkContents(boardB,"b-one")=="library_contents_proven");
  assert(boardB.readInstalledMap("a-two",aTwo).ok);
  assert(boardB.selectInstalledMap("a-two",aTwo.manifestReceipt).ok);
  assert(boardB.readActiveMap(selected).ok && selected.sessionId=="a-two" &&
         selected.previousSessionId=="b-one");
  assert(anchorRecord(slot0).device==deviceB && anchorRecord(slot1).device==deviceB);

  // Back on board A, board B's anchors are the foreign ones.
  predecessor=readFile(active);
  prepareReadyRoot(root,"a-four");
  assert(boardA.activateReadyStreamMap("a-four").ok);
  assert(boardA.readActiveMap(selected).ok && selected.sessionId=="a-four");
  newer=anchorRecord(slot0); older=anchorRecord(slot1);
  assert(newer.device==deviceA && older.device==deviceB && newer.sequence>older.sequence);
  assert(::unlink(active.c_str())==0);
  // Board B's own anchor is older than board A's, so board B refuses it.
  assert(boardB.recoverInterruptedActivation().code=="selection_anchor_device");
  assert(!exists(active));
  assert(boardA.recoverInterruptedActivation().code=="recovered_anchor");
  assert(readFile(active)==predecessor);
  std::filesystem::remove_all(root);
}

// Every power cut in the first Use or install on a moved card, and in its
// recovery, leaves a pointer that the new board recovers: the old selection
// or the new one. A Use has no activation journal and relies on the anchor.
void testMovedCardFirstSelectionCrashCuts() {
  const std::string deviceA(32,'a'), deviceB(32,'b');
  const auto baseline=tempRoot(); MapTransferInstaller boardA(baseline);
  boardA.setOperationDeviceID(deviceA);
  for(const auto *session:{"one","two","three"}) {
    prepareReadyRoot(baseline,session); assert(boardA.activateReadyStreamMap(session).ok);
  }
  prepareReadyRoot(baseline,"four");
  map_transfer::InstalledMap one;
  assert(boardA.readInstalledMap("one",one).ok);
  const auto clone=[&]() {
    const auto root=tempRoot();
    std::filesystem::copy(baseline,root,std::filesystem::copy_options::recursive |
                          std::filesystem::copy_options::overwrite_existing);
    return root;
  };
  const auto cuts=[&](const std::string &target,
                      const std::function<map_transfer::InstallStatus(MapTransferInstaller &)> &select) {
    const auto probeRoot=clone(); MutationCrashInstaller probe(probeRoot);
    probe.setOperationDeviceID(deviceB);
    assert(select(probe).ok);
    for(size_t cut=0;cut<probe.mutations;++cut) {
      const auto root=clone(); MutationCrashInstaller interrupted(root,cut);
      interrupted.setOperationDeviceID(deviceB);
      bool reached=false;
      try { (void)select(interrupted); }
      catch(const SimulatedInstallerPowerCut &) { interrupted.restoreCutImage(); reached=true; }
      assert(reached);
      for(size_t pass=0;pass<3;++pass) {
        MutationCrashInstaller recovery(root,pass); recovery.setOperationDeviceID(deviceB);
        try { (void)recovery.recoverInterruptedActivation(); }
        catch(const SimulatedInstallerPowerCut &) { recovery.restoreCutImage(); }
      }
      MapTransferInstaller boardB(root); boardB.setOperationDeviceID(deviceB);
      for(unsigned pass=0;pass<3;++pass) (void)boardB.recoverInterruptedActivation();
      ActiveMapSelection active; assert(boardB.readActiveMap(active).ok);
      assert(active.sessionId=="three" || active.sessionId==target);
      assert(readFile(root+active.root+"/+0000+0000/0.fmb")==kPayload0);
      std::filesystem::remove_all(root);
    }
    std::filesystem::remove_all(probeRoot);
    return probe.mutations;
  };
  const auto use=cuts("one",[&](MapTransferInstaller &board) {
    return board.selectInstalledMap("one",one.manifestReceipt);
  });
  const auto install=cuts("four",[](MapTransferInstaller &board) {
    return board.activateReadyStreamMap("four");
  });
  std::cout << "moved-card first selection cuts: use=" << use << " install=" << install << "\n";
  std::filesystem::remove_all(baseline);
}

// This board's newest anchor may already hold the current predecessor while
// another board's anchor is newer. A new anchor is still numbered above it,
// or recovery could not use it for this selection.
void testOwnAnchorBehindAnotherBoardIsRenumbered() {
  const auto root=tempRoot();
  const auto active=root+"/VECTMAP/active-map.json";
  const auto slot0=root+"/VECTMAP/.selection-anchor-0";
  const auto slot1=root+"/VECTMAP/.selection-anchor-1";
  const std::string device(32,'a');
  MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
  prepareReadyRoot(root,"previous"); assert(installer.activateReadyStreamMap("previous").ok);
  const auto previousJson=readFile(active);
  writeFile(slot0,anchor::encode({1,device,"",previousJson}));
  writeFile(slot1,anchor::encode({5,std::string(32,'b'),"",previousJson}));
  prepareReadyRoot(root,"candidate"); assert(installer.activateReadyStreamMap("candidate").ok);
  anchor::Record renumbered;
  assert(anchor::decode(readFile(slot1),renumbered)==anchor::Decode::Valid);
  assert(renumbered.device==device && renumbered.sequence==6 && renumbered.selection==previousJson);
  assert(::unlink(active.c_str())==0);
  assert(installer.recoverInterruptedActivation().code=="recovered_anchor");
  assert(readFile(active)==previousJson);
  std::filesystem::remove_all(root);
}

void testAlternationRetainsFullRollbackRoots() {
  const auto root=tempRoot(); MapTransferInstaller installer(root);
  for(const auto *session:{"one","two","three","four"}) {
    prepareReadyRoot(root,session); assert(installer.activateReadyStreamMap(session).ok);
    assert(installer.pruneObsoleteInstalledMaps());
  }
  anchor::Record a,b;
  assert(anchor::decode(readFile(root+"/VECTMAP/.selection-anchor-0"),a)==anchor::Decode::Valid);
  assert(anchor::decode(readFile(root+"/VECTMAP/.selection-anchor-1"),b)==anchor::Decode::Valid);
  assert(a.sequence==3 && b.sequence==2);
  assert(a.selection.find("\"sessionId\":\"three\"")!=std::string::npos);
  assert(a.selection.find("\"previousSessionId\":\"two\"")!=std::string::npos);
  assert(exists(root+"/VECTMAP/.maps/one/+0000+0000/0.fmb"));
  assert(::unlink((root+"/VECTMAP/active-map.json").c_str())==0);
  assert(installer.recoverInterruptedActivation().ok);
  ActiveMapSelection selected; assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId=="three" && selected.previousSessionId=="two");
  std::filesystem::remove_all(root);
}
void testAlternatingSlotOverwriteCrashCuts() {
  const auto baseline=tempRoot(); MapTransferInstaller initial(baseline);
  for(const auto *session:{"one","two","three"}) {
    prepareReadyRoot(baseline,session); assert(initial.activateReadyStreamMap(session).ok);
  }
  prepareReadyRoot(baseline,"four");
  const auto clone=[&]() {
    const auto root=tempRoot();
    std::filesystem::copy(baseline,root,std::filesystem::copy_options::recursive |
                          std::filesystem::copy_options::overwrite_existing);
    return root;
  };
  const auto probeRoot=clone(); MutationCrashInstaller probe(probeRoot);
  assert(probe.activateReadyStreamMap("four").ok);
  for(size_t cut=0;cut<probe.mutations;++cut) {
    const auto root=clone(); MutationCrashInstaller interrupted(root,cut);
    bool reached=false;
    try { (void)interrupted.activateReadyStreamMap("four"); }
    catch(const SimulatedInstallerPowerCut &) { interrupted.restoreCutImage(); reached=true; }
    assert(reached);
    for(size_t pass=0;pass<3;++pass) {
      MutationCrashInstaller recovery(root,pass);
      try { (void)recovery.recoverInterruptedActivation(); }
      catch(const SimulatedInstallerPowerCut &) { recovery.restoreCutImage(); }
    }
    MapTransferInstaller recovery(root);
    for(unsigned pass=0;pass<3;++pass) (void)recovery.recoverInterruptedActivation();
    ActiveMapSelection active; assert(recovery.readActiveMap(active).ok);
    assert(active.sessionId=="three" || active.sessionId=="four");
    assert(readFile(root+active.root+"/+0000+0000/0.fmb")==kPayload0);
    std::filesystem::remove_all(root);
  }
  std::cout << "anchor alternating-slot overwrite cuts=" << probe.mutations << "\n";
  std::filesystem::remove_all(probeRoot); std::filesystem::remove_all(baseline);
}

// Fails the first predecessor anchor write once, either in a call or in the
// post-write check, and leaves recovery's retry of that write alone.
class AnchorWriteFaultInstaller : public MapTransferInstaller {
public:
  enum class Fault { ChangedAfterClose, DirectoryAtOpen };
  AnchorWriteFaultInstaller(const std::string &root, Fault fault)
      : MapTransferInstaller(root), slot_(root+"/VECTMAP/.selection-anchor-0"), fault_(fault) {}
protected:
  void storageMutationBoundary(const char *operation, const std::string &path,
                               bool after) const override {
    if (done_ || path!=slot_) return;
    const std::string step=operation;
    if (fault_==Fault::DirectoryAtOpen && step=="open_truncate") {
      const int error=errno;
      if (!after) assert(::mkdir(path.c_str(),0755)==0);
      else { assert(::rmdir(path.c_str())==0); done_=true; }
      errno=error;
    } else if (fault_==Fault::ChangedAfterClose && step=="close" && after) {
      writeFile(path,"changed after a successful write");
      // A successful mkdir of an existing directory leaves this behind.
      errno=EEXIST;
      done_=true;
    }
  }
private:
  std::string slot_;
  Fault fault_;
  mutable bool done_=false;
};

void testMetadataAvoidsDirectSectorWrites() {
  for (size_t length : {0, 1, 255, 256, 257, 511, 512, 513, 1536, 1564, 2560, 4097}) {
    std::string source;
    for (size_t i = 0; i < length; ++i) source.push_back(static_cast<char>(i % 251));
    std::string received;
    assert(map_transfer::forEachMapMetadataChunk(source.size(), [&](size_t offset, size_t size) {
      assert(size > 0 && size < 512);
      received.append(source.data() + offset, size);
      return true;
    }));
    assert(received == source);
  }
  unsigned calls = 0;
  assert(!map_transfer::forEachMapMetadataChunk(1564,
      [&](size_t, size_t) { return ++calls != 2; }));
  assert(calls == 2);
}

void testSavedMapSelectionVerifiesRollbackBeforeSwitching() {
  const auto root = tempRoot();
  MapTransferInstaller initial(root);
  for (const auto *session : {"dubai", "another", "wadi"}) {
    prepareReadyRoot(root, session);
    assert(initial.activateReadyStreamMap(session).ok);
  }
  map_transfer::InstalledMap dubai;
  assert(initial.readInstalledMap("dubai", dubai).ok);
  const auto pointer = root + "/VECTMAP/active-map.json";
  const auto before = readFile(pointer);
  const auto latest = root + "/VECTMAP/.selection-anchor-1";
  const auto recovery = readFile(latest);
  for (int attempt = 0; attempt < 2; ++attempt) {
    AnchorWriteFaultInstaller installer(root, AnchorWriteFaultInstaller::Fault::ChangedAfterClose);
    const auto result = installer.selectInstalledMap("dubai", dubai.manifestReceipt);
    assert(!result.ok && result.code == "library_selection");
    const auto fault = installer.storageWriteFailure();
    assert(fault.first && std::string(fault.first) == "file_verify" && fault.firstError == 0);
    assert(fault.last && std::string(fault.last) == "pointer_anchor");
    assert(readFile(pointer) == before && readFile(latest) == recovery);
    MapTransferInstaller reboot(root);
    assert(reboot.recoverInterruptedActivation().ok);
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).ok && selected.sessionId == "wadi");
    for (const auto *session : {"dubai", "another", "wadi"}) {
      map_transfer::InstalledMap saved;
      assert(reboot.readInstalledMap(session, saved).ok);
    }
  }
  MapTransferInstaller retry(root);
  assert(retry.selectInstalledMap("dubai", dubai.manifestReceipt).ok);
  MapTransferInstaller reboot(root);
  assert(reboot.recoverInterruptedActivation().ok);
  ActiveMapSelection selected;
  assert(reboot.readActiveMap(selected).ok && selected.sessionId == "dubai" &&
         selected.previousSessionId == "wadi");
  std::filesystem::remove_all(root);
}

void testWriteFailureKeepsCallErrorsOnly() {
  using Fault=AnchorWriteFaultInstaller::Fault;
  for (const auto fault : {Fault::ChangedAfterClose, Fault::DirectoryAtOpen}) {
    const auto root=tempRoot();
    prepareReadyRoot(root,"previous");
    { MapTransferInstaller initial(root); assert(initial.activateReadyStreamMap("previous").ok); }
    prepareReadyRoot(root,"candidate");
    AnchorWriteFaultInstaller installer(root,fault);
    const auto result=installer.activateReadyStreamMap("candidate");
    assert(!result.ok && result.code=="stream_active_write");
    const auto failure=installer.storageWriteFailure();
    assert(failure.first!=nullptr && failure.last!=nullptr);
    assert(std::string(failure.last)=="pointer_anchor");
    if (fault==Fault::ChangedAfterClose) {
      // Different bytes after a write that succeeded is a check, not a call.
      assert(std::string(failure.first)=="file_verify" && failure.firstError==0);
    } else {
      assert(std::string(failure.first)=="file_open" && failure.firstError==EISDIR);
    }
    installer.clearStorageWriteFailure();
    assert(installer.storageWriteFailure().first==nullptr);
    std::filesystem::remove_all(root);
  }
}

// A rider may remove any map but the shown one. The recovery records drop the
// removed map before its files go, and every other kept map stays a fallback.
struct RetainedLibrary {
  std::string root = tempRoot();
  std::vector<map_transfer::InstalledMap> maps;
  RetainedLibrary(std::initializer_list<const char *> sessions, const std::string &device = "") {
    MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
    for (const auto *session : sessions) {
      prepareReadyRoot(root, session); assert(installer.activateReadyStreamMap(session).ok);
      maps.emplace_back(); assert(installer.readInstalledMap(session, maps.back()).ok);
    }
  }
  ~RetainedLibrary() { std::filesystem::remove_all(root); }
  const map_transfer::InstalledMap &map(const std::string &session) const {
    for (const auto &map : maps) if (map.sessionId == session) return map;
    assert(!"unknown map"); return maps.front();
  }
  map_transfer::InstallStatus remove(const MapTransferInstaller &installer,
                                     const std::string &session) const {
    return installer.removeInstalledMap(session, map(session).manifestReceipt, maps.back().root);
  }
};

// The selection and its fallback, written "current<previous".
std::string selectionNames(const std::string &json) {
  const auto root = tempRoot();
  assert(::system(("mkdir -p " + root + "/VECTMAP").c_str()) == 0);
  writeFile(root + "/VECTMAP/active-map.json", json);
  ActiveMapSelection selection;
  assert(MapTransferInstaller(root).readActiveMap(selection).ok);
  std::filesystem::remove_all(root);
  return selection.sessionId + "<" + selection.previousSessionId;
}
std::string anchorNames(const std::string &root, unsigned slot) {
  anchor::Record record;
  assert(anchor::decode(readFile(root + "/VECTMAP/.selection-anchor-" + std::to_string(slot)), record) ==
         anchor::Decode::Valid);
  return selectionNames(record.selection);
}

void testRemovingKeptMapsPromotesTheNextFallback() {
  const RetainedLibrary library{"one", "two", "three", "four"};
  const auto &root = library.root;
  const auto pointer = root + "/VECTMAP/active-map.json";
  MapTransferInstaller installer(root);
  assert(selectionNames(readFile(pointer)) == "four<three");
  // Newest anchor in slot 0. The shown map itself is never removable.
  assert(anchorNames(root, 0) == "three<two" && anchorNames(root, 1) == "two<one");
  assert(library.remove(installer, "four").code == "library_in_use");

  assert(library.remove(installer, "three").ok);
  assert(!exists(root + "/VECTMAP/.maps/three") && !exists(root + "/VECTMAP/.maps/.removing-three"));
  // One map per record: the shown one is the newest.
  assert(anchorNames(root, 1) == "four<" && anchorNames(root, 0) == "two<");
  assert(selectionNames(readFile(pointer)) == "four<two");
  assert(library.remove(installer, "two").ok);
  assert(selectionNames(readFile(pointer)) == "four<");
  // "one" was older than both records, so nothing kept it any more. It stays
  // installed until the rider removes it as well.
  assert(exists(root + "/VECTMAP/.maps/one"));
  assert(library.remove(installer, "one").ok);
  assert(anchorNames(root, 0) == "four<" && anchorNames(root, 1) == "four<");
  // A read error then has no other map to return to, but loses nothing.
  assert(installer.rollbackActiveMap("four").code == "active_cleared" && !exists(pointer));
  assert(installer.recoverInterruptedActivation().code == "recovered_anchor");
  assert(selectionNames(readFile(pointer)) == "four<");
  assert(readFile(root + library.map("four").root + "/+0000+0000/0.fmb") == kPayload0);

  // Later installs build their recovery on the rewritten records.
  prepareReadyRoot(root, "five"); assert(installer.activateReadyStreamMap("five").ok);
  assert(selectionNames(readFile(pointer)) == "five<four");
  assert(installer.rollbackActiveMap("five").ok);
  assert(selectionNames(readFile(pointer)) == "four<");
}

void testRemovalKeepsTheFallbackWhileItIsNeeded() {
  const RetainedLibrary library{"one", "two", "three"};
  const auto &root = library.root;
  const auto pointer = root + "/VECTMAP/active-map.json";
  const auto before = readFile(pointer);
  const auto slot0 = readFile(root + "/VECTMAP/.selection-anchor-0");
  const auto slot1 = readFile(root + "/VECTMAP/.selection-anchor-1");
  const auto refused = [&](const map_transfer::InstallStatus &status, const char *code) {
    assert(!status.ok && status.code == code);
    assert(readFile(pointer) == before && readFile(root + "/VECTMAP/.selection-anchor-0") == slot0 &&
           readFile(root + "/VECTMAP/.selection-anchor-1") == slot1);
    for (const auto &map : library.maps) assert(exists(root + map.root + "/+0000+0000/0.fmb"));
  };
  MapTransferInstaller installer(root);
  // No map is shown, or another one than the selection names.
  for (const auto *session : {"one", "two"}) {
    const auto &receipt = library.map(session).manifestReceipt;
    refused(installer.removeInstalledMap(session, receipt), "library_in_use");
    refused(installer.removeInstalledMap(session, receipt, library.map("one").root), "library_in_use");
  }
  // An open activation may still need its predecessor.
  const auto journal = root + "/VECTMAP/.activation-transaction.json";
  writeFile(journal, "{");
  refused(library.remove(installer, "two"), "library_busy");
  assert(::unlink(journal.c_str()) == 0);
  // Evidence this firmware cannot read is never rewritten.
  auto future = slot1; future[future.find("/1") + 1] = '2';
  writeFile(root + "/VECTMAP/.selection-anchor-1", future);
  assert(library.remove(installer, "two").code == "library_in_use");
  assert(readFile(pointer) == before && readFile(root + "/VECTMAP/.selection-anchor-1") == future);
  writeFile(root + "/VECTMAP/.selection-anchor-1", slot1);
  // The selected map lost a file: its fallback is about to be needed.
  const auto payload = root + library.map("three").root + "/+0000+0000/0.fmb";
  writeFile(payload, "damaged");
  refused(library.remove(installer, "two"), "library_in_use");
  writeFile(payload, kPayload0);
  assert(library.remove(installer, "two").ok);
}

void testRemovalSkipsDamagedFallbacks() {
  const RetainedLibrary library{"one", "two", "three", "four"};
  writeFile(library.root + library.map("two").root + "/+0000+0000/0.fmb", "damaged");
  MapTransferInstaller installer(library.root);
  assert(library.remove(installer, "three").ok);
  assert(selectionNames(readFile(library.root + "/VECTMAP/active-map.json")) == "four<one");
  // The damaged map no longer backs anything up, so it can go as well.
  assert(library.remove(installer, "two").ok);
  assert(library.remove(installer, "one").ok);
}

// The one map left is damaged after its last fallback went. The card must take
// a new map, the same one again, and the removal of the damaged one.
void testDamageAfterTheLastFallbackWentStaysRepairable() {
  for (const bool sameSize : {false, true})
  for (const bool removeFirst : {false, true}) {
    const RetainedLibrary library{"one", "two"};
    const auto &root = library.root;
    const auto &two = library.map("two");
    MapTransferInstaller installer(root);
    assert(library.remove(installer, "one").ok);
    writeFile(root + two.root + "/+0000+0000/0.fmb",
              sameSize ? std::string(kPayload0.size(), 'x') : "damaged");
    assert(installer.rollbackActiveMap("two").code == "active_cleared");
    const auto recovered = installer.recoverInterruptedActivation();
    assert(recovered.ok && recovered.code == "selection_anchor_unusable");
    assert(!exists(root + "/VECTMAP/active-map.json"));
    ActiveMapSelection active;
    if (removeFirst) {
      assert(installer.removeInstalledMap("two", two.manifestReceipt).ok);
      assert(!exists(root + two.root));
      prepareReadyRoot(root, "two");
      assert(installer.activateReadyStreamMap("two").ok);
      assert(installer.readActiveMap(active).ok && active.sessionId == "two");
    } else {
      prepareReadyRoot(root, "fresh");
      assert(installer.activateReadyStreamMap("fresh").ok);
      assert(installer.readActiveMap(active).ok && active.sessionId == "fresh");
      assert(installer.removeInstalledMap("two", two.manifestReceipt, active.root).ok);
    }
    const auto selected = active.sessionId;
    assert(MapTransferInstaller(root).recoverInterruptedActivation().ok);
    assert(installer.readActiveMap(active).ok && active.sessionId == selected);
  }
  // With nothing selected, a good kept map is the way back and stays.
  const RetainedLibrary library{"one", "two"};
  MapTransferInstaller installer(library.root);
  writeFile(library.root + library.map("two").root + "/+0000+0000/0.fmb", "damaged");
  assert(::unlink((library.root + "/VECTMAP/active-map.json").c_str()) == 0);
  assert(installer.removeInstalledMap("one", library.map("one").manifestReceipt).code == "library_in_use");
}

// After any order of removals, each record works on its own: a lost pointer
// brings the shown map back whatever happened to the others, and a damaged
// shown map leaves the next kept one recoverable.
void testRecordsWorkAloneAfterAnyRemovals() {
  std::vector<std::string> order = {"one", "three", "two"};
  do {
    const RetainedLibrary library{"one", "two", "three", "four"};
    const auto &root = library.root;
    const auto pointer = root + "/VECTMAP/active-map.json";
    const auto payload = [&](const std::string &session) {
      return root + library.map(session).root + "/+0000+0000/0.fmb";
    };
    MapTransferInstaller installer(root);
    for (const auto &session : order) {
      assert(library.remove(installer, session).ok);
      ActiveMapSelection before, after;
      assert(installer.readActiveMap(before).ok && before.sessionId == "four");
      const auto saved = readFile(pointer);
      const auto recovered = [&]() {
        assert(::unlink(pointer.c_str()) == 0);
        assert(installer.recoverInterruptedActivation().ok);
        return installer.readActiveMap(after).ok ? after.sessionId : std::string();
      };
      // Damage that a size check cannot see, in every other map at once.
      for (const auto &map : library.maps)
        if (map.sessionId != "four" && exists(payload(map.sessionId)))
          writeFile(payload(map.sessionId), std::string(kPayload0.size(), 'x'));
      assert(recovered() == "four");
      for (const auto &map : library.maps)
        if (exists(payload(map.sessionId))) writeFile(payload(map.sessionId), kPayload0);
      writeFile(payload("four"), "damaged");
      writeFile(pointer, saved);
      const auto fallback = recovered();
      if (!before.previousSessionId.empty()) assert(fallback == before.previousSessionId);
      writeFile(payload("four"), kPayload0);
      writeFile(pointer, saved);
    }
  } while (std::next_permutation(order.begin(), order.end()));
}

// A reinstalled map that the renderer rejects is cleaned up like any other,
// although records named its folder while the damaged copy was there.
void testDamagedMapLeavesNoRecordBehind() {
  const std::string own(32, 'a'), other(32, 'b');
  for (const auto *foreign : {"", "older", "newer"}) {
    const RetainedLibrary library({"one", "two"}, own);
    const auto &root = library.root;
    MapTransferInstaller installer(root); installer.setOperationDeviceID(own);
    assert(library.remove(installer, "one").ok);
    const auto slot0 = root + "/VECTMAP/.selection-anchor-0", slot1 = root + "/VECTMAP/.selection-anchor-1";
    anchor::Record record; assert(anchor::decode(readFile(slot0), record) == anchor::Decode::Valid);
    const std::string kind = foreign;
    if (!kind.empty()) {
      record.device = other; record.sequence = kind == "older" ? 1 : 99;
      writeFile(slot0, anchor::encode(record));
    }
    writeFile(root + library.map("two").root + "/+0000+0000/0.fmb", "damaged");
    assert(installer.rollbackActiveMap("two").code == "active_cleared");
    assert(installer.removeInstalledMap("two", library.map("two").manifestReceipt).ok);
    assert(!exists(slot1) && exists(slot0) == (kind == "newer"));
    const auto status = installer.recoverInterruptedActivation();
    // Another board's newest record was refused before, and still is.
    if (kind == "newer") { assert(status.code == "selection_anchor_device"); continue; }
    assert(status.ok);
    prepareReadyRoot(root, "two"); assert(installer.activateReadyStreamMap("two").ok);
    assert(installer.rollbackActiveMap("two").code == "active_cleared");
    prepareReadyRoot(root, "fresh"); assert(installer.activateReadyStreamMap("fresh").ok);
  }
  // A good map that only a mixed record named is recoverable again.
  const RetainedLibrary library{"one", "two", "three"};
  MapTransferInstaller installer(library.root);
  writeFile(library.root + library.map("two").root + "/+0000+0000/0.fmb", "damaged");
  writeFile(library.root + library.map("three").root + "/+0000+0000/0.fmb", "damaged");
  assert(::unlink((library.root + "/VECTMAP/active-map.json").c_str()) == 0);
  ::unlink((library.root + "/VECTMAP/.selection-anchor-0").c_str());
  assert(anchorNames(library.root, 1) == "two<one");
  assert(installer.recoverInterruptedActivation().code == "selection_anchor_unusable");
  assert(installer.removeInstalledMap("two", library.map("two").manifestReceipt).ok);
  assert(installer.recoverInterruptedActivation().code == "recovered_anchor");
  ActiveMapSelection active;
  assert(installer.readActiveMap(active).ok && active.sessionId == "one");
}

// The selected map fails after a removal, and power goes while the pointer
// moves to the one fallback that is left.
void testRollbackPowerCutsAfterARemoval() {
  const RetainedLibrary library{"one", "two", "three"};
  { MapTransferInstaller installer(library.root); assert(library.remove(installer, "one").ok); }
  writeFile(library.root + library.map("three").root + "/+0000+0000/0.fmb", "damaged");
  const auto clone = [&]() {
    const auto root = tempRoot();
    std::filesystem::copy(library.root, root, std::filesystem::copy_options::recursive |
                          std::filesystem::copy_options::overwrite_existing);
    return root;
  };
  const auto probeRoot = clone(); MutationCrashInstaller probe(probeRoot);
  assert(probe.rollbackActiveMap("three").ok && probe.mutations > 0);
  for (size_t cut = 0; cut < probe.mutations; ++cut) {
    const auto root = clone(); MutationCrashInstaller interrupted(root, cut);
    try { (void)interrupted.rollbackActiveMap("three"); assert(!"no cut"); }
    catch (const SimulatedInstallerPowerCut &) { interrupted.restoreCutImage(); }
    MapTransferInstaller installer(root);
    assert(installer.recoverInterruptedActivation().ok);
    ActiveMapSelection active; assert(installer.readActiveMap(active).ok);
    assert(active.sessionId == "two" || (active.sessionId == "three" && active.previousSessionId == "two"));
    std::filesystem::remove_all(root);
  }
  std::filesystem::remove_all(probeRoot);
}

// Runs one operation with power gone at each of its writes, and checks the
// card after the start that follows.
void afterEveryCut(const std::string &baseline,
                   const std::function<map_transfer::InstallStatus(MapTransferInstaller &)> &operation,
                   const std::function<void(MapTransferInstaller &, const std::string &)> &check) {
  const auto clone = [&]() {
    const auto root = tempRoot();
    std::filesystem::copy(baseline, root, std::filesystem::copy_options::recursive |
                          std::filesystem::copy_options::overwrite_existing);
    return root;
  };
  const auto probeRoot = clone(); MutationCrashInstaller probe(probeRoot);
  assert(operation(probe).ok && probe.mutations > 0);
  for (size_t cut = 0; cut < probe.mutations; ++cut) {
    const auto root = clone(); MutationCrashInstaller interrupted(root, cut);
    bool reached = false;
    try { (void)operation(interrupted); }
    catch (const SimulatedInstallerPowerCut &) { interrupted.restoreCutImage(); reached = true; }
    assert(reached);
    MapTransferInstaller installer(root);
    assert(installer.recoverInterruptedActivation().ok);
    ActiveMapSelection active; assert(installer.readActiveMap(active).ok);
    check(installer, active.sessionId);
    std::filesystem::remove_all(root);
  }
  std::filesystem::remove_all(probeRoot);
}

// The first switch after a removal must not tie the two records to one map
// again: that map is damaged, and power goes during the next switch.
void testSwitchAfterARemovalKeepsRecordsIndependent() {
  const RetainedLibrary library{"five", "six", "one", "two", "three"};
  const auto &root = library.root;
  MapTransferInstaller installer(root);
  assert(library.remove(installer, "one").ok);
  assert(anchorNames(root, 0) == "three<" || anchorNames(root, 1) == "three<");
  assert(installer.selectInstalledMap("five", library.map("five").manifestReceipt).ok);
  assert((anchorNames(root, 0) == "three<" && anchorNames(root, 1) == "two<") ||
         (anchorNames(root, 1) == "three<" && anchorNames(root, 0) == "two<"));
  writeFile(root + library.map("three").root + "/+0000+0000/0.fmb", "damaged");
  afterEveryCut(root, [&](MapTransferInstaller &board) {
    return board.selectInstalledMap("six", library.map("six").manifestReceipt);
  }, [&](MapTransferInstaller &, const std::string &selected) {
    assert(selected == "five" || selected == "six" || selected == "two");
  });
}

// Nothing is selected and one record still leads to a good map. Removing the
// damaged one never overwrites that record before a new one is complete.
void testRemovalWithoutSelectionKeepsTheGoodRecord() {
  const RetainedLibrary library{"one", "two", "three"};
  MapTransferInstaller installer(library.root);
  assert(library.remove(installer, "one").ok);
  writeFile(library.root + library.map("three").root + "/+0000+0000/0.fmb", "damaged");
  assert(::unlink((library.root + "/VECTMAP/active-map.json").c_str()) == 0);
  const auto removeDamaged = [&](MapTransferInstaller &board) {
    return board.removeInstalledMap("three", library.map("three").manifestReceipt);
  };
  afterEveryCut(library.root, removeDamaged,
                [&](MapTransferInstaller &board, const std::string &selected) {
    assert(selected == "two");
    if (board.removeInstalledMap("three", library.map("three").manifestReceipt,
                                 library.map("two").root).ok) return;
    // Its files were already gone; the start reclaims what is left of them.
    assert(board.pruneObsoleteInstalledMaps());
    map_transfer::InstalledMap gone; assert(!board.readInstalledMap("three", gone).ok);
  });
}

// Another board's anchors keep nothing and are replaced one slot at a time.
void testRemovalOnMovedCard() {
  const std::string deviceA(32, 'a'), deviceB(32, 'b');
  const RetainedLibrary library({"one", "two", "three"}, deviceA);
  MapTransferInstaller boardB(library.root); boardB.setOperationDeviceID(deviceB);
  // The card's pointer names "two"; both anchors belong to board A.
  assert(library.remove(boardB, "two").ok);
  const auto pointer = library.root + "/VECTMAP/active-map.json";
  const auto saved = readFile(pointer);
  assert(selectionNames(saved) == "three<");
  assert(::unlink(pointer.c_str()) == 0);
  assert(boardB.recoverInterruptedActivation().code == "recovered_anchor");
  assert(readFile(pointer) == saved);
}

// Power can go at every write of the records and of the files. The shown map
// stays selected, no record that recovery reads needs the removed files, and
// the same removal then completes.
void testRemovalPowerCuts() {
  size_t total = 0;
  for (const bool rejectReplace : {false, true})
  for (const bool pair : {false, true}) {
    const auto baseline = pair ? std::unique_ptr<RetainedLibrary>(new RetainedLibrary{"three", "four"})
        : std::unique_ptr<RetainedLibrary>(new RetainedLibrary{"one", "two", "three", "four"});
    const auto clone = [&]() {
      const auto root = tempRoot();
      std::filesystem::copy(baseline->root, root, std::filesystem::copy_options::recursive |
                            std::filesystem::copy_options::overwrite_existing);
      return root;
    };
    for (const auto &target : baseline->maps) {
      if (target.sessionId == "four") continue;
      const auto probeRoot = clone(); MutationCrashInstaller probe(probeRoot, SIZE_MAX, rejectReplace);
      assert(baseline->remove(probe, target.sessionId).ok);
      total += probe.mutations;
      for (size_t cut = 0; cut < probe.mutations; ++cut) {
        const auto root = clone(); MutationCrashInstaller interrupted(root, cut, rejectReplace);
        bool reached = false;
        try { (void)baseline->remove(interrupted, target.sessionId); }
        catch (const SimulatedInstallerPowerCut &) { interrupted.restoreCutImage(); reached = true; }
        assert(reached);
        // Power can also go again during the recovery that follows.
        for (size_t pass = 0; pass < 3; ++pass) {
          MutationCrashInstaller recovery(root, pass, rejectReplace);
          try { (void)recovery.recoverInterruptedActivation(); }
          catch (const SimulatedInstallerPowerCut &) { recovery.restoreCutImage(); }
        }
        MapTransferInstaller installer(root);
        const auto pointer = root + "/VECTMAP/active-map.json";
        const auto intact = [&]() {
          assert(installer.recoverInterruptedActivation().ok);
          ActiveMapSelection active; assert(installer.readActiveMap(active).ok);
          assert(active.sessionId == "four");
          assert(readFile(root + active.root + "/+0000+0000/0.fmb") == kPayload0);
          assert(active.previousRoot.empty() || exists(root + active.previousRoot + "/+0000+0000/0.fmb"));
        };
        intact();
        const bool filesPresent = exists(root + target.root);
        if (!filesPresent) {
          // The files went, so both ways to recover work without them.
          assert(::unlink(pointer.c_str()) == 0);
          intact();
        }
        assert(installer.pruneObsoleteInstalledMaps());
        if (filesPresent) assert(baseline->remove(installer, target.sessionId).ok);
        intact();
        assert(!exists(root + target.root) && !exists(root + "/VECTMAP/.maps/.removing-" + target.sessionId));
        for (const auto &map : baseline->maps)
          assert(map.sessionId == target.sessionId || exists(root + map.root + "/+0000+0000/0.fmb"));
        std::filesystem::remove_all(root);
      }
      std::filesystem::remove_all(probeRoot);
    }
  }
  std::cout << "kept-map removal cuts=" << total << "\n";
}

}
// A switch checks identity, receipts and sizes, and leaves the full read to
// the background. The marker in the map's folder says what is still owed.
using map_transfer::root_state::ContentsState;
const std::string kBlock = "/+0000+0000/0.fmb";
void corrupt(const RetainedLibrary &library, const std::string &session, const std::string &root) {
  writeFile(root + library.map(session).root + kBlock, std::string(kPayload0.size(), 'x'));
}
map_transfer::InstallStatus use(MapTransferInstaller &installer, const RetainedLibrary &library,
                                const std::string &session, bool proven = false) {
  return installer.selectInstalledMap(session, library.map(session).manifestReceipt, proven);
}
std::string selectedNames(const std::string &root) {
  return selectionNames(readFile(root + "/VECTMAP/active-map.json"));
}

void testSwitchReadsNoPayload() {
  const RetainedLibrary library{"one", "two", "three"};
  MapTransferInstaller installer(library.root);
  // The size of an unreadable file is still visible; reading it would fail.
  for (const auto &map : library.maps)
    assert(::chmod((library.root + map.root + kBlock).c_str(), 0) == 0);
  assert(use(installer, library, "one").ok && selectedNames(library.root) == "one<three");
  assert(installer.contentsState(library.map("one").root) == ContentsState::Pending);
  assert(installer.contentsState(library.map("three").root) == ContentsState::Settled);
  for (const auto &map : library.maps)
    assert(::chmod((library.root + map.root + kBlock).c_str(), 0644) == 0);
  // The full read settles the debt, and a map read in this boot owes nothing.
  assert(checkContents(installer, "one") == "library_contents_proven");
  assert(installer.contentsState(library.map("one").root) == ContentsState::Settled);
  assert(use(installer, library, "two", true).ok);
  assert(installer.contentsState(library.map("two").root) == ContentsState::Settled);
  // Truncation shows in the sizes and never gets as far as the pointer.
  writeFile(library.root + library.map("three").root + kBlock, "short");
  assert(use(installer, library, "three").code == "library_file");
  assert(selectedNames(library.root) == "two<one");
}

// Power can go at every write of a switch to a damaged map, of the verdict and
// of the way back. The debt or the verdict always survives beside the pointer.
void testDamagedSwitchPowerCuts() {
  const RetainedLibrary library{"one", "two", "three"};
  const auto &root = library.root;
  const auto &one = library.map("one");
  corrupt(library, "one", root);
  const auto finish = [&](MapTransferInstaller &board) {
    ActiveMapSelection active; assert(board.readActiveMap(active).ok);
    if (active.sessionId != "one") return;
    assert(board.contentsState(one.root) != ContentsState::Settled);
    assert(checkContents(board, "one") == "library_contents_damaged");
    assert(board.leaveDamagedMap("one", active).ok && active.sessionId == "three");
    assert(board.contentsState(one.root) == ContentsState::Damaged);
  };
  afterEveryCut(root, [&](MapTransferInstaller &board) { return use(board, library, "one"); },
                [&](MapTransferInstaller &board, const std::string &selected) {
    assert(selected == "one" || selected == "three");
    finish(board);
  });
  MapTransferInstaller installer(root);
  assert(use(installer, library, "one").ok);
  afterEveryCut(root, [&](MapTransferInstaller &board) {
    MapTransferInstaller::ContentsCheck check; check.sessionId = "one";
    return board.resumeContentsCheck(check, nullptr);
  }, [&](MapTransferInstaller &board, const std::string &selected) {
    assert(selected == "one"); finish(board);
  });
  assert(checkContents(installer, "one") == "library_contents_damaged");
  afterEveryCut(root, [&](MapTransferInstaller &board) {
    ActiveMapSelection shown; return board.leaveDamagedMap("one", shown);
  }, [&](MapTransferInstaller &board, const std::string &selected) {
    assert(selected == "one" || selected == "three");
    assert(board.contentsState(one.root) == ContentsState::Damaged);
    finish(board);
  });
  // Afterwards the damaged map can go and be installed again.
  ActiveMapSelection shown;
  assert(installer.leaveDamagedMap("one", shown).ok && selectedNames(root) == "three<one");
  assert(installer.leaveDamagedMap("one", shown).ok && shown.sessionId == "three"); // Repeated.
  assert(use(installer, library, "one").code == "library_integrity");
  // The next recorded map takes its place as the way back.
  assert(library.remove(installer, "one").ok && selectedNames(root) == "three<two");
  prepareReadyRoot(root, "one");
  assert(installer.activateReadyStreamMap("one").ok);
  assert(installer.contentsState(one.root) == ContentsState::Settled);
}

// An interrupted "proven" costs another read at most.
void testProvenPowerCuts() {
  const RetainedLibrary library{"one", "two", "three"};
  MapTransferInstaller installer(library.root);
  assert(use(installer, library, "one").ok);
  afterEveryCut(library.root, [&](MapTransferInstaller &board) {
    MapTransferInstaller::ContentsCheck check; check.sessionId = "one";
    return board.resumeContentsCheck(check, nullptr);
  }, [&](MapTransferInstaller &board, const std::string &selected) {
    assert(selected == "one" && board.contentsState(library.map("one").root) != ContentsState::Damaged);
    assert(checkContents(board, "one") == "library_contents_proven");
  });
}

// Without an intact map to go back to, the read comes before the switch.
void testSwitchWithoutAFallbackReadsFirst() {
  for (const std::string gone : {"pointer", "damaged", "missing"}) {
    const RetainedLibrary library{"one", "two", "three"};
    const auto &root = library.root;
    MapTransferInstaller installer(root);
    const auto marker = root + library.map("three").root + "/.contents-check";
    if (gone == "pointer") {
      assert(::unlink((root + "/VECTMAP/active-map.json").c_str()) == 0);
    } else if (gone == "damaged") {
      writeFile(marker, "damaged\n");
    } else {
      assert(::unlink((root + library.map("three").root + "/.ready").c_str()) == 0);
    }
    corrupt(library, "one", root);
    const bool pointer = exists(root + "/VECTMAP/active-map.json");
    assert(use(installer, library, "one").code == "library_integrity");
    assert(exists(root + "/VECTMAP/active-map.json") == pointer);
    assert(installer.contentsState(library.map("one").root) == ContentsState::Damaged);
    assert(use(installer, library, "two").ok);
    assert(installer.contentsState(library.map("two").root) == ContentsState::Settled);
  }
}

// The way back needs a complete map that is not known to be damaged. Otherwise
// the selection and its pointer stay exactly as they are.
void testNoFallbackKeepsTheSelection() {
  for (const std::string fault : {"damaged", "truncated", "missing", "none"}) {
    const RetainedLibrary library{"one", "two", "three"};
    const auto &root = library.root;
    const auto pointer = root + "/VECTMAP/active-map.json";
    MapTransferInstaller installer(root);
    corrupt(library, "one", root);
    assert(use(installer, library, "one").ok);
    const auto &three = library.map("three");
    if (fault == "damaged") writeFile(root + three.root + "/.contents-check", "damaged\n");
    if (fault == "truncated") writeFile(root + three.root + kBlock, "");
    if (fault == "missing") std::filesystem::remove_all(root + three.root);
    if (fault == "none") {
      // The rider gives up the way back while the read is still owed.
      for (const auto *session : {"three", "two"})
        assert(installer.removeInstalledMap(session, library.map(session).manifestReceipt,
                                            library.map("one").root).ok);
      assert(selectedNames(root) == "one<");
    }
    assert(checkContents(installer, "one") == "library_contents_damaged");
    const auto before = readFile(pointer);
    ActiveMapSelection shown;
    assert(installer.leaveDamagedMap("one", shown).code == "library_no_fallback");
    assert(readFile(pointer) == before);
    // A damaged selection backs nothing up, so what is left stays.
    if (fault != "none")
      assert(installer.removeInstalledMap("two", library.map("two").manifestReceipt,
                                          library.map("one").root).code == "library_in_use");
  }
}

// A quick series of switches must not fill both records with unread maps.
void testUnreadMapsReplaceNoRecord() {
  const RetainedLibrary library{"one", "two", "three", "four", "five"};
  const auto &root = library.root;
  MapTransferInstaller installer(root);
  for (const auto *session : {"one", "two", "three"}) corrupt(library, session, root);
  assert(use(installer, library, "one").ok); // "five" owes nothing and is recorded.
  const auto records = std::make_pair(anchorNames(root, 0), anchorNames(root, 1));
  assert(records.first == "five<four" || records.second == "five<four");
  for (const auto *session : {"two", "three", "one"}) assert(use(installer, library, session).ok);
  assert(std::make_pair(anchorNames(root, 0), anchorNames(root, 1)) == records);
  assert(::unlink((root + "/VECTMAP/active-map.json").c_str()) == 0);
  assert(installer.recoverInterruptedActivation().code == "recovered_anchor");
  assert(selectedNames(root) == "five<four");
  // A read map that came after an unread one is recorded on its own.
  assert(use(installer, library, "one").ok && use(installer, library, "four").ok);
  assert(checkContents(installer, "four") == "library_contents_proven");
  assert(use(installer, library, "five").ok);
  assert(anchorNames(root, 0) == "four<" || anchorNames(root, 1) == "four<");
}

// Bytes that differ once are read again, and a card that answers nothing at
// all is no verdict about a map.
void testOnlyRepeatedDamageCounts() {
  const RetainedLibrary library{"one", "two", "three"};
  const auto &root = library.root;
  const auto &one = library.map("one");
  MapTransferInstaller installer(root);
  assert(use(installer, library, "one").ok);
  MapTransferInstaller::ContentsCheck check; check.sessionId = "one";
  corrupt(library, "one", root);
  assert(installer.resumeContentsCheck(check, [&] { return check.secondRead; }).code == "library_deferred");
  assert(check.secondRead);
  writeFile(root + one.root + kBlock, kPayload0);
  assert(installer.resumeContentsCheck(check, nullptr).code == "library_contents_proven");
  // The folder disappears in the middle of a check, as with a failing card.
  assert(use(installer, library, "two").ok);
  check = {}; check.sessionId = "two";
  unsigned calls = 0;
  assert(installer.resumeContentsCheck(check, [&] { return ++calls == 2; }).code == "library_deferred");
  const auto folder = root + library.map("two").root;
  assert(check.opened && ::rename(folder.c_str(), (root + "/away").c_str()) == 0);
  assert(installer.resumeContentsCheck(check, nullptr).code == "library_contents_read" && !check.opened);
  assert(!installer.resumeContentsCheck(check, nullptr).ok);
  assert(::rename((root + "/away").c_str(), folder.c_str()) == 0);
  assert(installer.contentsState(library.map("two").root) == ContentsState::Pending);
  assert(installer.resumeContentsCheck(check, nullptr).code == "library_contents_proven");
  // A verdict that cannot be saved holds for this boot; the debt stays.
  assert(use(installer, library, "one").ok);
  corrupt(library, "one", root);
  assert(::mkdir((root + one.root + "/.contents-check.tmp").c_str(), 0755) == 0);
  writeFile(root + one.root + "/.contents-check.tmp/x", "x");
  assert(::chmod((root + one.root + "/.contents-check.tmp").c_str(), 0555) == 0);
  assert(checkContents(installer, "one") == "library_contents_damaged");
  assert(installer.contentsState(one.root) == ContentsState::Pending);
  assert(::chmod((root + one.root + "/.contents-check.tmp").c_str(), 0755) == 0);
}

// Installing the same bytes again reads them all, which settles the marker.
void testInstallSettlesTheContentsMarker() {
  const RetainedLibrary library{"one", "two"};
  const auto marker = library.root + library.map("one").root + "/.contents-check";
  MapTransferInstaller installer(library.root);
  for (const auto *text : {"damaged\n", "pending\n", ""}) {
    writeFile(marker, text);
    assert(installer.contentsState(library.map("one").root) != ContentsState::Settled);
    prepareReadyRoot(library.root, "one");
    assert(installer.activateReadyStreamMap("one").ok);
    assert(!exists(marker));
    prepareReadyRoot(library.root, "two");
    assert(installer.activateReadyStreamMap("two").ok);
  }
}

int main() {
  testInvalidJournalAndMissingSelectionRecoverWithoutRecursion();
  testFailedCanonicalWriteRecoversVerifiedPredecessor();
  testAnchorEnvelopeRejectsCorruptionAndUnknownSchemas();
  testAnchorsRestoreOnlyExactVerifiedPredecessors();
  testMovedCardSelectsOnAnotherBoard();
  testMovedCardFirstSelectionCrashCuts();
  testOwnAnchorBehindAnotherBoardIsRenumbered();
  testAlternationRetainsFullRollbackRoots();
  testAlternatingSlotOverwriteCrashCuts();
  testMetadataAvoidsDirectSectorWrites();
  testSavedMapSelectionVerifiesRollbackBeforeSwitching();
  testWriteFailureKeepsCallErrorsOnly();
  testRemovingKeptMapsPromotesTheNextFallback();
  testRemovalKeepsTheFallbackWhileItIsNeeded();
  testRemovalSkipsDamagedFallbacks();
  testDamageAfterTheLastFallbackWentStaysRepairable();
  testRecordsWorkAloneAfterAnyRemovals();
  testDamagedMapLeavesNoRecordBehind();
  testRollbackPowerCutsAfterARemoval();
  testSwitchAfterARemovalKeepsRecordsIndependent();
  testRemovalWithoutSelectionKeepsTheGoodRecord();
  testRemovalOnMovedCard();
  testRemovalPowerCuts();
  testSwitchReadsNoPayload();
  testDamagedSwitchPowerCuts();
  testProvenPowerCuts();
  testSwitchWithoutAFallbackReadsFirst();
  testNoFallbackKeepsTheSelection();
  testUnreadMapsReplaceNoRecord();
  testOnlyRepeatedDamageCounts();
  testInstallSettlesTheContentsMarker();
  std::cout << "selection anchor validation/recovery tests passed\n";
}
