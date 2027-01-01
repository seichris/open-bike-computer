"""Execute the production map-library controller against a real durable ledger."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def between(source, start, end):
    return source[source.index(start):source.index(end, source.index(start))]


class MapLibraryControlTests(unittest.TestCase):
    def test_idle_transfer_activity_and_explicit_status(self):
        import sys
        replay = ROOT / "tools/benchmarks/transfer_activity.py"
        subprocess.run([sys.executable, str(replay)], check=True)

    def test_library_selection_busy_coverage_and_allocation_recovery(self):
        source = (ROOT / "lib/map_transfer_http/map_transfer_http.cpp").read_text()
        core = (ROOT / "lib/map_transfer/map_transfer.cpp").read_text()
        install = between(source, 'bool MapTransferHttpServer::handleInstallStream(',
                          'void MapTransferHttpServer::handleStatus(')
        failure = install[install.index('if (cancelled || !receiver->readyToFinish()) {'):]
        # The HTTP refusal path resolves this request's own operation before replying.
        self.assertLess(failure.index('resolveRejectedStreamOperation(request, receiver->snapshot())'),
                        failure.index('sendError(client, cancelled ? 409 : result.httpStatus'))
        self.assertIn('"\\"},\\"operation\\":" + resolved', failure)
        # The upload has the listed map of its folder read again before it writes.
        self.assertLess(install.index('recheckLibraryMapLocked(sessionId)'), install.index('while (remaining > 0'))
        fixture = r'''
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <functional>
#include <memory>
#include <new>
#include <string>
#include <vector>
#include "map_transfer.hpp"
#include "map_activation_workspace.hpp"
#include "durable_operation.hpp"
#include "map_selection_health.hpp"
constexpr int ESP_OK=0,ESP_ERR_TIMEOUT=1,ESP_ERR_INVALID_STATE=5;
uint32_t clockMs=100;
uint32_t millis(){return clockMs;}
namespace ui_scheduler {enum class WakeReason{Transfer};void notify(WakeReason){}}
struct SerialPort {void println(const char*){} template<typename... T> void printf(const char*,T...){}} Serial;
namespace device_transfer {
struct HttpRequest {std::string mapOperationID,mapStreamSHA256;uint64_t contentLength=0;};
}
namespace map_transfer {
namespace operation = device_transfer::durable_operation;
// The fields of map_stream_install.hpp's snapshot that the resolver reads; the
// real header needs mbedTLS. The stream session's Failed snapshot itself is
// exercised in test_map_stream_install.cpp.
enum class MapStreamInstallState{Idle,Receiving,Finalizing,Failed};
struct MapStreamInstallSnapshot{
  MapStreamInstallState state=MapStreamInstallState::Idle;
  std::string sessionId,mapId,manifestReceipt,signedManifestReceipt,errorCode;
  uint64_t completedPayloadBytes=0,bytesWritten=0;uint32_t durableFilePrefix=0;
};
struct MapOperationStorage:operation::Storage {
  static std::vector<uint8_t> slots[2];
  MapOperationStorage(const std::string&){}
  bool read(unsigned n,std::vector<uint8_t>&out)override{out=slots[n];return true;}
  bool writeDurable(unsigned n,const std::vector<uint8_t>&in)override{slots[n]=in;return true;}
};
std::vector<uint8_t> MapOperationStorage::slots[2];
std::string operationReceiptJson(const operation::Record&r){
  return r.phase==operation::Phase::Failed?"failed":r.phase==operation::Phase::Receiving?"receiving":"other";
}
// Installer seam. The journal follows the production contract (exercised on a
// real filesystem in test_map_transfer.cpp): pin manual only for the exact
// surviving pointer, otherwise drop the journal and keep policy.
struct Installer {
  bool automatic=true,currentCovers=false,candidateCovers=true,throwAfterSelect=false,policyWrite=true;
  bool intentWrite=true,rollbackWorks=true;
  int selected=0,scans=0,selectAttempts=0,removed=0;bool throwRefresh=false;std::string selectionError,intentRoot;
  ActiveMapSelection active,previous;
  bool automaticMapSelection(){return automatic;}
  bool setAutomaticMapSelection(bool value){if(policyWrite){automatic=value;}return policyWrite;}
  bool writeManualSelectionIntent(const std::string&,const std::string&root,const std::string&){
    if(!intentWrite){return false;}
    intentRoot=root;return true;
  }
  bool manualSelectionIntentPending(){return !intentRoot.empty();}
  bool discardManualSelectionIntent(){intentRoot.clear();return true;}
  InstallStatus reconcileManualSelectionIntent(){
    if(intentRoot.empty())return {true,"library_intent_none",""};
    if(active.root==intentRoot&&!setAutomaticMapSelection(false))return {false,"library_policy_write",""};
    intentRoot.clear();return {true,"library_intent_settled",""};
  }
  bool failReadAfterSelection=false;
  InstallStatus readActiveMap(ActiveMapSelection&out){
    if(selected && failReadAfterSelection)return {false,"active_missing",""};
    out=active;return {true,"ok",""};
  }
  bool mapRootHasBlock(const std::string&,int32_t,int32_t){return currentCovers;}
  bool installedMapCovers(const InstalledMap&,int32_t,int32_t){return candidateCovers;}
  int writeFailureClears=0;
  std::string shownRoot;
  void clearStorageWriteFailure(){++writeFailureClears;}
  // Storage order: S settles the selected and previous maps, U moves the
  // pointer, L reads the inventory.
  std::string calls;
  InstallStatus settleResult{true,"stream_settle_none",""};
  InstallStatus settleSelectionStreamMaps(){calls+='S';return settleResult;}
  // Contents: what a card marker says per session, as in test_map_transfer.cpp.
  std::vector<std::string> pendingMarks,damagedMarks;std::vector<bool> provenArguments;
  static bool has(const std::vector<std::string>&v,const std::string&s){return std::find(v.begin(),v.end(),s)!=v.end();}
  root_state::ContentsState contentsState(const std::string&root)const{
    const auto s=root.substr(root.rfind('/')+1);
    return has(damagedMarks,s)?root_state::ContentsState::Damaged:has(pendingMarks,s)?root_state::ContentsState::Pending:root_state::ContentsState::Settled;
  }
  // A map's contents take `contentSteps` card reads; `rotten` maps differ.
  std::vector<std::string> rotten;int contentSteps=3,contentReads=0,contentOpens=0,unreadable=0;uint32_t stepMs=0;
  std::function<void()> onRead;
  InstallStatus resumeContentsCheck(MapTransferInstaller::ContentsCheck&check,const MapTransferInstaller::InventoryYield&shouldYield){
    if(throwCheck){throwCheck=false;throw std::bad_alloc();}
    if(shouldYield())return {false,"library_deferred",""};
    if(!check.opened){++contentOpens;check.opened=true;}
    if(unreadable){--unreadable;check.park();return {false,"library_contents_read",""};}
    for(;check.nextFile<size_t(contentSteps);++check.nextFile){
      if(shouldYield())return {false,"library_deferred",""};
      ++contentReads;clockMs+=stepMs;if(onRead)onRead();
    }
    pendingMarks.erase(std::remove(pendingMarks.begin(),pendingMarks.end(),check.sessionId),pendingMarks.end());
    if(!has(rotten,check.sessionId))return {true,"library_contents_proven",""};
    damagedMarks.push_back(check.sessionId);return {true,"library_contents_damaged",""};
  }
  int leaveAttempts=0;std::string leaveError;
  InstallStatus leaveDamagedMap(const std::string&s,ActiveMapSelection&shown){
    ++leaveAttempts;shown=active;
    if(!leaveError.empty())return {false,leaveError,""};
    if(active.sessionId!=s)return {true,"selected",""};
    if(previous.sessionId.empty()||has(damagedMarks,previous.sessionId))return {false,"library_no_fallback",""};
    std::swap(active,previous);pendingMarks.push_back(active.sessionId);shown=active;return {true,"selected",""};
  }
  InstallStatus selectInstalledMap(const std::string&s,const std::string&,bool contentsProven,ActiveMapSelection*out){
    provenArguments.push_back(contentsProven);
    assert(writeFailureClears==selectAttempts+removeAttempts+1); // Each Use records only its own writes.
    calls+='U';++selectAttempts;
    if(!selectionError.empty())return {false,selectionError,""};
    if(!contentsProven&&!has(pendingMarks,s))pendingMarks.push_back(s);
    ++selected;previous=active;active.root="/VECTMAP/.maps/"+s;active.sessionId=s;active.mapId="city";
    if(throwAfterSelect){throwAfterSelect=false;throw std::bad_alloc();}
    *out=active;
    return {true,"selected",""};
  }
  InstallStatus rollbackActiveMap(const std::string&){
    if(!rollbackWorks)return {false,"active_rollback_unavailable",""};
    active=previous;return {true,"active_rolled_back",""};
  }
  int removeAttempts=0;
  InstallStatus removeInstalledMap(const std::string&s,const std::string&,const std::string&shown){
    ++removeAttempts;shownRoot=shown;
    assert(writeFailureClears==selectAttempts+removeAttempts); // So does each removal.
    // Production refuses the canonical selection, and releases the rollback
    // root only while the renderer shows that selection.
    if(active.root=="/VECTMAP/.maps/"+s||(previous.root=="/VECTMAP/.maps/"+s&&(shown.empty()||shown!=active.root)))
      return {false,"library_in_use",""};
    ++removed;gone.push_back(s);return {true,"ok",""};
  }
  bool pruneObsoleteInstalledMaps(const std::string& = "", const MapTransferInstaller::InventoryYield& = nullptr){return true;}
  // Known maps are listed as they are, minus what left the card; the real scan
  // is exercised in test_map_transfer.cpp.
  std::vector<std::string> gone;std::vector<InstalledMap> added,card;
  std::vector<InstalledMap> list(const std::vector<InstalledMap>&known){
    std::vector<InstalledMap> out;
    for(const auto&m:known)if(std::find(gone.begin(),gone.end(),m.sessionId)==gone.end())out.push_back(m);
    for(const auto&m:added)if(std::none_of(out.begin(),out.end(),[&](const auto&o){return o.sessionId==m.sessionId;}))out.push_back(m);
    return out;
  }
  InstallStatus resumeMapLibrary(MapTransferInstaller::LibraryScan&scan, const MapTransferInstaller::InventoryYield&shouldYield){
    calls+='L';++scans;
    if(shouldYield&&shouldYield())return {false,"library_deferred",""};
    if(throwRefresh){throwRefresh=false;throw std::bad_alloc();}
    scan.maps=list(scan.known);return {true,"ok",""};
  }
  InstallStatus readMapLibrary(std::vector<InstalledMap>&maps,std::vector<InstalledMap> known){
    calls+='L';++scans;
    if(throwRefresh){throwRefresh=false;throw std::bad_alloc();}
    maps=list(known);return {true,"ok",""};
  }
  bool indexSaved=false,indexWrites=true,throwIndexWrite=false;int indexReads=0,indexWriteAttempts=0;std::vector<InstalledMap> index;
  bool readLibraryIndex(std::vector<InstalledMap>&maps)const{
    ++const_cast<Installer*>(this)->indexReads;maps=indexSaved?index:std::vector<InstalledMap>{};return indexSaved;
  }
  bool writeLibraryIndex(const std::vector<InstalledMap>&maps){
    ++indexWriteAttempts;if(throwIndexWrite){throwIndexWrite=false;throw std::bad_alloc();}
    if(!indexWrites)return false;
    index=maps;for(auto&m:index){m.available=true;m.filesChecked=false;}
    return indexSaved=true;
  }
  // Every map has three payload files; a file costs `fileMs`.
  std::vector<std::string> damaged;uint32_t fileMs=0;int filesRead=0,checksOpened=0;bool throwCheck=false;
  std::function<void()> onFile;
  InstallStatus resumeInstalledMapCheck(MapTransferInstaller::LibraryFileCheck&check,const MapTransferInstaller::InventoryYield&shouldYield);
};
struct Activation {
  struct Snapshot { bool running=false; };
  bool running=false,throwBegin=false;
  Snapshot snapshot()const{return {running};}
  bool acceptsUploads()const{return !running;}
  void finish(ActivationStatus,std::string,std::string,std::string){running=false;}
  void begin(const std::string&,int){running=true;if(throwBegin){throwBegin=false;throw std::bad_alloc();}}
};
struct Server {bool enabled=false;bool isSessionEnabled() const{return enabled;}
  bool setEnabled(bool next,const char*){enabled=next;return true;}
};
// Production dispatch runs the callback on the owner before returning ESP_OK.
struct Owner {bool issued=false;int result=ESP_ERR_TIMEOUT;int dispatches=0;
  int runMapActivation(void (*callback)(void*,const char*,bool),void*context,const std::string&,bool,bool*out){
    ++dispatches;*out=issued;
    if(result==ESP_OK){*out=true;callback(context,"library",false);}
    return result;
  }
};
struct Recovery {bool active=false;bool pending()const{return active;}};
struct DeferredActivation {bool active=false;bool pending()const{return active;}};
class MapTransferHttpServer {
public:
  struct StateGuard {StateGuard(const MapTransferHttpServer&){}};
  struct OperationStoreGuard {OperationStoreGuard(const MapTransferHttpServer&){}};
  enum class RollbackKind{None,Transfer,Runtime};
  Server server;Server*transferServer_=&server;Installer installer_;Activation activationState_;
  Owner owner;Owner*operationOwner_=&owner;
  std::string storageRoot_="/sdcard",operationDeviceID_=std::string(32,'a');
  MapSelectionHealth selectionHealth_;
  std::vector<InstalledMap> libraryMaps_;
  std::string libraryAction_,librarySession_,libraryReceipt_,libraryRequestID_,libraryCommandID_,libraryCommandError_,libraryError_;
  std::vector<std::string> libraryRejectedSessions_;
  bool libraryKnown_=true,libraryAutomatic_=true,librarySubmitted_=false,librarySelectionStarted_=false;
  bool libraryManualPending_=false,pendingMapFromLibrary_=false,rollbackFromLibrary_=false;
  uint32_t libraryRevision_=0,libraryRetryAfterMs_=0;
  uint8_t libraryRetryStreak_=0;
  uint64_t libraryAutomaticBlock_=0,pendingCommitGrant_=0;
  bool libraryCoverageKnown_=false,libraryCurrentCovered_=false;
  uint32_t libraryCoverageBoundsMask_=0;
  std::string libraryCoveringSession_,libraryCoverageSelection_;
  bool libraryAutomaticBlockKnown_=false,streamStorageAvailable_=true,operationTaskSubmitted_=false;
  size_t libraryPageOffset_=0;
  int32_t libraryLatitudeE7_=0,libraryLongitudeE7_=0;
  std::string operationQuery_;Recovery commitRecovery_;DeferredActivation deferredActivation_;
  MapStreamInstallSnapshot streamInstallState_;bool streamStatusActive_=false;
  std::function<bool(void(*)(void*),void*,bool)> storageControlSubmit_;
  bool (*firstViewYield_)()=nullptr;
  bool (*inventoryYield_)()=nullptr;
  std::unique_ptr<MapTransferInstaller::LibraryScan> libraryScan_;
  std::unique_ptr<MapTransferInstaller::LibraryFileCheck> libraryFileCheck_;
  bool libraryFileCheckSubmitted_=false,libraryFileCheckStale_=false,libraryRefreshOwed_=false,libraryIndexSaved_=false;
  bool libraryActionSubmittedLocked()const{return librarySubmitted_&&!libraryFileCheckSubmitted_;}
  bool libraryFilesUncheckedLocked()const;
  bool libraryWorkQueuedLocked()const;
  std::unique_ptr<MapTransferInstaller::ContentsCheck> libraryContentsCheck_;
  std::string libraryNoFallbackSession_;
  const InstalledMap*shownLibraryMapLocked()const;
  bool libraryContentsDueLocked()const;
  bool libraryFallbackDueLocked()const;
  void handOffLibrarySelectionLocked(const ActiveMapSelection&,bool,const std::string&);
  void clearLibraryHandoffLocked();
  void releaseLibraryChecks();
  void resumeLibraryContentsCheck(const MapTransferInstaller::InventoryYield&);
  void executeLibraryFallback();
  void executeLibraryFileCheck();
  void finishLibraryFileCheck(const std::string&,InstalledMap*);
  void dropLibraryFileCheckLocked();
  void recheckLibraryMapLocked(const std::string&);
  std::vector<InstalledMap> knownLibraryMaps(bool*saved=nullptr)const;
  bool requestMapLibraryPage(size_t);
  std::string libraryScanPolicyError_;
  bool libraryNeedsNextSlice_=false,queuedDeferrable_=false,libraryShuttingDown_=false;
  std::function<bool()> streamStorageProbe_;
  void(*queuedWork_)(void*)=nullptr;void*queuedContext_=nullptr;
  std::string pendingMapRoot_,pendingMapSessionId_,pendingMapId_,pendingMapOperationID_,pendingMapLibraryCommandID_;
  std::string terminalOperationID_,terminalSessionID_,terminalMapID_,rollbackOperationID_,rollbackSession_;
  bool terminalAutomaticExit_=false,terminalFailed_=false,rollbackAutomaticExit_=false,rollbackSubmitted_=false;
  bool rollbackSucceeded_=false,rollbackComplete_=false;ActiveMapSelection rollbackRestored_;
  bool pendingMapRootTaken_=false,pendingRendererAcknowledgement_=false,pendingRendererAutomaticExit_=false,operationStatusNotification_=false;
  RollbackKind rollbackKind_=RollbackKind::None;
  MapTransferHttpServer(){
    // Production storage control runs later on the render worker.
    storageControlSubmit_=[this](void(*work)(void*),void*context,bool deferrable){
      queuedWork_=work;queuedContext_=context;queuedDeferrable_=deferrable;return true;
    };
  }
  bool runQueued(){
    if(!queuedWork_){return false;}
    auto work=queuedWork_;queuedWork_=nullptr;work(queuedContext_);return true;
  }
  bool requestMapLibrary(const std::string&,const std::string&="",const std::string&="",const std::string&="");
  bool setEnabled(bool);
  void setLastError(const std::string&,const std::string&){}
  void beginShutdown();
  bool hasActiveSleepHoldWork() const;
  void discardIdleLibraryRefreshLocked(const char*);
  void queueLibraryRefreshLocked();
  bool libraryRetryPending();
  void scheduleLibraryRetry(uint32_t);
  void considerAutomaticMap(int32_t,int32_t,bool);
  void considerMapSuggestion(int32_t,int32_t,bool);
  void submitLibraryTask();
  void lockState(){} void unlockState(){}
  void finishActivation(ActivationStatus a,std::string b,std::string c,std::string d){activationState_.finish(a,b,c,d);}
  std::vector<std::string> storageWriteCodes;
  void recordStorageWriteFailure(const char*code){storageWriteCodes.push_back(code);}
  void releaseCommitGrant(){} void requestAutomaticExit(){}
  std::string selectionOperationID(const ActiveMapSelection&){return "";}
  bool observeOperationRevision(uint64_t){return true;}
  void acknowledgeActivatedMapRoot(const std::string&,bool);
  void executeRollback();
  void executeLibraryTask();
  void recoverLibraryTask(const char*);
  std::string resolveRejectedStreamOperation(const device_transfer::HttpRequest&,const MapStreamInstallSnapshot&);
  static void libraryTask(void*);
  static void ownedLibraryTask(void*,const char*,bool);
  std::string mapLibraryJson(bool paged) const;
};
'''.replace('const std::string&=', 'const std::string & =')
        fixture += between(core, 'const InstalledMap *coveringLibraryMap(', 'InstallStatus MapTransferInstaller::readInstalledMap(')
        fixture += between(core, 'bool InstalledMap::contains(', 'const InstalledMap *coveringLibraryMap(').split('uint64_t libraryPositionBlockKey')[0] if 'bool InstalledMap::contains(' in core else ''
        fixture += between(core, 'void MapTransferInstaller::ContentsCheck::park()',
                           'InstallStatus MapTransferInstaller::openContentsCheck(')
        fixture += between(core, 'uint64_t libraryPositionBlockKey(', 'bool MapTransferInstaller::mapRootHasBlock(')
        fixture += between(source, 'static std::string jsonEscape(', 'void MapTransferHttpServer::configure(').split('} // namespace')[0]
        fixture += between(source, 'std::string MapTransferHttpServer::mapLibraryJson(', 'void MapTransferHttpServer::considerAutomaticMap(')
        fixture += between(source, 'bool MapTransferHttpServer::setEnabled(', 'void MapTransferHttpServer::setLastError(')
        fixture += between(source, 'void MapTransferHttpServer::discardIdleLibraryRefreshLocked(', 'bool MapTransferHttpServer::shutdownQuiescent(')
        fixture += between(source, 'bool MapTransferHttpServer::hasActiveSleepHoldWork(', 'bool MapTransferHttpServer::requestMapLibrary(')
        fixture += between(source, 'bool MapTransferHttpServer::requestMapLibrary(', 'std::string MapTransferHttpServer::mapLibraryJson(')
        fixture += between(source, 'void MapTransferHttpServer::considerAutomaticMap(', 'void MapTransferHttpServer::libraryTask(')
        fixture += between(source, 'void MapTransferHttpServer::libraryTask(', 'void MapTransferHttpServer::executeLibraryTask()')
        fixture += between(source, 'void MapTransferHttpServer::executeLibraryTask()', 'void MapTransferHttpServer::releaseCommitGrant(')
        fixture += between(source, 'void MapTransferHttpServer::acknowledgeActivatedMapRoot(', 'std::string MapTransferHttpServer::selectionOperationID(')
        fixture += between(source, 'void MapTransferHttpServer::executeRollback() {', 'bool MapTransferHttpServer::takeAutomaticExitRequest(')
        fixture += between(core, 'bool InstalledMap::sameInstallation(', '// One JSON object per line')
        fixture += between(source, 'std::string MapTransferHttpServer::resolveRejectedStreamOperation(', 'bool MapTransferHttpServer::handleOperationControl(')
        fixture += r'''
InstallStatus Installer::resumeInstalledMapCheck(MapTransferInstaller::LibraryFileCheck&check,
    const MapTransferInstaller::InventoryYield&shouldYield){
  if(throwCheck){throwCheck=false;throw std::bad_alloc();}
  if(!check.opened){
    if(shouldYield())return {false,"library_deferred",""};
    ++checksOpened;
    const auto held=list(card);
    const auto found=std::find_if(held.begin(),held.end(),[&](const auto&m){return m.sessionId==check.sessionId;});
    if(found==held.end())return {false,"library_missing",""};
    check.map=*found;check.opened=true;
  }
  for(;check.nextFile<3;++check.nextFile){
    if(shouldYield())return {false,"library_deferred",""};
    ++filesRead;clockMs+=fileMs;if(onFile)onFile();
  }
  check.map.contents=contentsState(check.map.root);
  check.map.available=!has(damaged,check.sessionId)&&check.map.contents!=root_state::ContentsState::Damaged;
  check.map.filesChecked=true;return {true,"library_checked",""};
}
InstalledMap city(){InstalledMap m;m.sessionId="city";m.mapId="city";m.root="/VECTMAP/.maps/city";m.manifestReceipt=std::string(64,'b');m.presentation.hasBoundsE7=true;m.presentation.boundsE7={-1000000,-1000000,1000000,1000000};return m;}
InstalledMap home(){auto m=city();m.sessionId="home";m.mapId="home";m.root="/VECTMAP/.maps/home";return m;}
void reset(){for(auto&s:MapOperationStorage::slots)s.clear();clockMs=100;}
operation::Identity id(const std::string&session="paused",const std::string&operation=std::string(32,'1')){
  return {std::string(32,'a'),operation,std::string(64,'b'),std::string(64,'c'),std::string(64,'d'),100,session,"map"};
}
operation::Phase phaseOf(const operation::Identity&identity){
  MapOperationStorage disk("");operation::Store store(disk,std::string(32,'a'));operation::Record record;
  assert(store.restore()==operation::Result::Ok&&store.query(identity,record)==operation::Result::Ok);return record.phase;
}
void admitReceiving(const operation::Identity&identity){
  MapOperationStorage disk("");operation::Store store(disk,std::string(32,'a'));
  assert(store.restore()==operation::Result::Ok);
  if(store.admissionRevision()==0)assert(store.initializeAdmission(99)==operation::Result::Ok);
  assert(store.admit(identity,store.admissionRevision())==operation::Result::Ok);
}
// The live map is home, rendered and acknowledged; city is the switch target.
void liveHome(MapTransferHttpServer&s){
  s.libraryMaps_={city(),home()};s.installer_.active.root=home().root;s.installer_.active.sessionId="home";
  s.selectionHealth_.select(home().root,"","home","home",true);
}
void failRendererAndRollback(MapTransferHttpServer&s,const std::string&root){
  assert(s.pendingRendererAcknowledgement_&&s.pendingMapRoot_==root);
  s.pendingMapRootTaken_=true;s.acknowledgeActivatedMapRoot(root,false);
  assert(s.rollbackKind_==MapTransferHttpServer::RollbackKind::Transfer&&s.rollbackFromLibrary_);
  s.executeRollback();
}
}
int main(){using namespace map_transfer;
  {
    // The pointer is already verified. Losing SD access on the next read
    // must not silently complete Use without handing the target to the GUI.
    reset();MapTransferHttpServer s;liveHome(s);s.installer_.failReadAfterSelection=true;
    const auto request=std::string(32,'e');
    assert(s.requestMapLibrary("select","city",std::string(64,'b'),request));
    s.executeLibraryTask();
    assert(s.installer_.active.root==city().root);
    assert(s.libraryCommandID_==request&&s.libraryCommandError_.empty());
    assert(s.pendingRendererAcknowledgement_&&s.pendingMapRoot_==city().root);
    assert(s.libraryManualPending_);
  }
  for(bool currentCovers:{false,true})for(bool candidateCovers:{false,true}){
    reset();MapTransferHttpServer suggestion;suggestion.libraryMaps_={city()};
    suggestion.libraryAutomatic_=false;suggestion.installer_.automatic=false;
    suggestion.installer_.currentCovers=currentCovers;suggestion.installer_.candidateCovers=candidateCovers;
    suggestion.considerMapSuggestion(0,0,false);
    assert(suggestion.libraryAction_=="suggest");suggestion.executeLibraryTask();
    assert(suggestion.libraryCoverageKnown_&&suggestion.libraryCurrentCovered_==currentCovers);
    assert((suggestion.libraryCoveringSession_=="city")==(!currentCovers&&candidateCovers));
    assert(suggestion.installer_.selected==0&&!suggestion.pendingRendererAcknowledgement_);
    // A suggestion moves nothing, so this GPS-driven task settles nothing either.
    assert(suggestion.installer_.calls.empty());
    assert(!suggestion.installer_.manualSelectionIntentPending());
    assert(!suggestion.installer_.automatic);
    auto json=suggestion.mapLibraryJson(false);assert(json.find("\"coverage\":{\"known\":true")!=std::string::npos);
    clockMs+=5000;suggestion.considerMapSuggestion(0,0,false);assert(suggestion.libraryAction_.empty());
  }
  {
    reset();MapTransferHttpServer small;auto narrow=city();
    narrow.presentation.boundsE7={10000,10000,100000,100000};small.libraryMaps_={narrow};
    small.installer_.currentCovers=false;small.installer_.candidateCovers=true;
    small.considerMapSuggestion(0,0,false);small.executeLibraryTask();
    assert(small.libraryCoveringSession_.empty());
    small.considerMapSuggestion(20000,20000,false);assert(small.libraryAction_=="suggest");
    small.executeLibraryTask();assert(small.libraryCoveringSession_=="city");
    assert(small.installer_.selected==0);
  }
  for(int phase=0;phase<5;++phase){
    reset();MapOperationStorage disk("");operation::Store store(disk,std::string(32,'a'));
    assert(store.restore()==operation::Result::Ok);assert(store.initializeAdmission(99)==operation::Result::Ok);
    const auto identity=id();
    if(phase){assert(store.admit(identity,store.admissionRevision())==operation::Result::Ok);}
    if(phase>=2)assert(store.prepare(identity)==operation::Result::Ok);
    if(phase>=3)assert(store.accept(identity)==operation::Result::Ok);
    if(phase==4)assert(store.rendererAcknowledged(identity,identity.manifest,identity.signedManifest)==operation::Result::Ok);
    MapTransferHttpServer s;s.libraryMaps_={city()};
    assert(s.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'f')));s.executeLibraryTask();
    const bool pending=phase>0&&phase<4;
    assert((s.installer_.selected==0)==pending);
    // Use settles the selected and previous maps before the pointer moves: a
    // finished map whose consumed marker failed cannot leave the pointer as
    // pending work. A refused Use touches no map.
    assert(s.installer_.calls==(pending?"":"SU"));
    assert(s.pendingRendererAcknowledgement_==!pending);
    // Use is journaled; the manual policy waits for the renderer ACK.
    assert(s.installer_.automatic&&s.libraryManualPending_==!pending);
    assert(s.libraryCommandID_==std::string(32,'f'));
    assert((s.libraryCommandError_=="library_operation_pending")==pending);
    // A completed Use still reports a write step that failed on the way.
    if(pending)assert(s.storageWriteCodes.empty());
    else assert(s.storageWriteCodes.size()==1&&s.storageWriteCodes[0]=="library_selected");
    if(!pending){
      assert(s.mapLibraryJson(true).find("\"automatic\":false")!=std::string::npos);
      s.pendingMapRootTaken_=true;s.acknowledgeActivatedMapRoot(city().root,true);
      assert(s.libraryAction_=="refresh");s.executeLibraryTask();
      assert(!s.installer_.automatic&&!s.libraryManualPending_&&s.libraryCommandError_.empty());
      // Refresh settles before it lists, so such a map is listed again.
      assert(s.installer_.calls=="SUSL");
    }
    if(pending){
      MapTransferHttpServer covered;covered.libraryMaps_={city()};covered.installer_.currentCovers=true;
      covered.considerAutomaticMap(0,0,false);covered.executeLibraryTask();
      assert(covered.libraryAutomaticBlockKnown_&&covered.libraryError_.empty());
      clockMs+=30000;covered.considerAutomaticMap(0,0,false);assert(covered.libraryAction_.empty());
    }
  }
  // A card moved from another board carries that board's ledger. Even its
  // unresolved operation gates nothing here: Use and removal both proceed.
  for(const std::string action:{"select","remove"}){
    reset();MapOperationStorage disk("");operation::Store other(disk,std::string(32,'b'));
    assert(other.restore()==operation::Result::Ok&&other.initializeAdmission(99)==operation::Result::Ok);
    auto identity=id();identity.device=std::string(32,'b');
    assert(other.admit(identity,other.admissionRevision())==operation::Result::Ok);
    assert(other.prepare(identity)==operation::Result::Ok&&other.accept(identity)==operation::Result::Ok);
    operation::Store local(disk,std::string(32,'a'));assert(local.restore()==operation::Result::ForeignDevice);
    MapTransferHttpServer s;s.libraryMaps_={city()};
    assert(s.requestMapLibrary(action,"city",std::string(64,'b'),std::string(32,'e')));s.executeLibraryTask();
    assert(s.libraryCommandID_==std::string(32,'e')&&s.libraryCommandError_.empty()&&s.libraryError_.empty());
    if(action=="select") assert(s.installer_.selected==1&&s.pendingRendererAcknowledgement_);
    else assert(s.installer_.removed==1);
  }
  reset();
  for(bool covers:{false,true}){
    MapTransferHttpServer s;s.libraryMaps_={city()};s.installer_.candidateCovers=false;s.installer_.currentCovers=covers;
    s.installer_.active.root="/VECTMAP";s.considerAutomaticMap(0,0,false);assert(!s.libraryAction_.empty());s.executeLibraryTask();
    assert(s.installer_.selected==0&&s.installer_.scans==0&&s.libraryRevision_==0);
    for(int tick=0;tick<100;++tick){clockMs+=5000;s.considerAutomaticMap(0,0,false);assert(s.libraryAction_.empty());}
    // The upload/renderer ACK path schedules refresh directly, without a BLE request.
    s.libraryAction_="refresh";s.executeLibraryTask();assert(!s.libraryAutomaticBlockKnown_);
  }
  for(bool throwInBegin:{false,true})for(bool unsettledPrevious:{false,true}){
    reset();MapTransferHttpServer s;s.libraryMaps_={city()};s.installer_.throwAfterSelect=!throwInBegin;s.activationState_.throwBegin=throwInBegin;
    s.considerAutomaticMap(0,0,false);s.executeLibraryTask();
    assert(s.libraryError_=="library_memory"&&s.librarySelectionStarted_&&!s.activationState_.running);
    // The pointer has already moved, so the map it pushed into the previous
    // slot may now fail its settle. The retry still owes the renderer the map.
    if(unsettledPrevious)s.installer_.settleResult={false,"stream_settle_previous",""};
    assert(s.libraryRetryAfterMs_>clockMs);clockMs+=5000;s.executeLibraryTask();
    assert(s.pendingRendererAcknowledgement_&&s.pendingMapRoot_==city().root&&s.libraryAction_.empty());
    assert(s.installer_.calls=="SUSU"&&s.libraryError_.empty());
  }
  reset();
  for(const std::string error:{"label_block_contract","label_font_missing","label_languages"}) {
    MapTransferHttpServer bad;bad.libraryMaps_={city()};bad.installer_.selectionError=error;
    bad.considerAutomaticMap(0,0,false);bad.executeLibraryTask();
    assert(bad.libraryRejectedSessions_.size()==1);
    for(int tick=0;tick<10;++tick){clockMs+=30000;bad.considerAutomaticMap(0,0,false);assert(bad.libraryAction_.empty());}
    assert(bad.installer_.selectAttempts==1);
  }
  MapTransferHttpServer fallback;auto second=city();second.sessionId="city-2";second.root+="-2";
  fallback.libraryMaps_={city(),second};fallback.libraryCommandID_=std::string(32,'a');
  fallback.considerAutomaticMap(0,0,false);fallback.executeLibraryTask();
  assert(fallback.libraryAutomaticBlockKnown_);
  fallback.pendingMapRootTaken_=true;fallback.acknowledgeActivatedMapRoot(city().root,false);
  assert(!fallback.libraryAutomaticBlockKnown_&&fallback.libraryCommandError_.empty());
  assert(fallback.libraryCommandID_==std::string(32,'a')); // Automatic failure cannot rewrite a client result.
  fallback.installer_.active={};fallback.rollbackKind_=MapTransferHttpServer::RollbackKind::None;fallback.activationState_.running=false;
  fallback.libraryAction_.clear();
  fallback.considerAutomaticMap(0,0,false);assert(fallback.librarySession_=="city-2");fallback.executeLibraryTask();
  assert(fallback.pendingRendererAcknowledgement_&&fallback.pendingMapRoot_==second.root);
  MapTransferHttpServer refresh;refresh.libraryAction_="remove";refresh.libraryRequestID_=std::string(32,'b');refresh.installer_.throwRefresh=true;
  refresh.executeLibraryTask();assert(!refresh.libraryKnown_&&refresh.libraryAction_=="refresh"&&refresh.libraryRequestID_.empty());
  assert(refresh.libraryCommandError_=="library_memory");clockMs+=5000;refresh.executeLibraryTask();assert(refresh.libraryKnown_);
  MapTransferHttpServer expired;expired.libraryMaps_={city()};expired.libraryRetryAfterMs_=clockMs-1;
  expired.considerAutomaticMap(0,0,false);assert(expired.libraryRetryAfterMs_==0);
  expired.libraryAction_.clear();expired.libraryRetryAfterMs_=100;clockMs=0x80000100U;
  expired.considerAutomaticMap(0,0,false);assert(expired.libraryRetryAfterMs_==0);
  reset();MapTransferHttpServer s;s.libraryMaps_={city()};s.installer_.selectionError="library_integrity";
  assert(s.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'e')));s.executeLibraryTask();
  assert(s.installer_.automatic&&!s.pendingRendererAcknowledgement_&&!s.libraryManualPending_);
  assert(s.storageWriteCodes.size()==1&&s.storageWriteCodes[0]=="library_integrity");
  s.librarySubmitted_=true;assert(!s.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'f')));
  assert(s.libraryCommandID_==std::string(32,'f')&&s.libraryCommandError_=="library_busy");
  for(bool issued:{false,true}) {
    MapTransferHttpServer pending;pending.librarySubmitted_=true;pending.libraryAction_="select";pending.libraryRequestID_=std::string(32,'a');pending.owner.issued=issued;
    MapTransferHttpServer::libraryTask(&pending);
    assert(pending.librarySubmitted_==issued);
    if(!issued)assert(pending.libraryCommandError_=="library_owner"&&pending.libraryRevision_==1);
  }

  // The library runs on this boot's card. Storage pins its backend at startup,
  // so a Bicino whose card was missing or failed has none until it restarts.
  // It answers every queued action instead of holding it: a list that only
  // reports busy never ends, hides the cause and holds back the app's prompts.
  for(const bool probed:{false,true}){
    reset();MapTransferHttpServer bare;
    if(probed)bare.streamStorageProbe_=[]{return false;};else bare.streamStorageAvailable_=false;
    bare.libraryKnown_=false;bare.libraryAction_="refresh"; // Production's state at boot.
    assert(bare.mapLibraryJson(true).find("\"busy\":true")!=std::string::npos);
    bare.submitLibraryTask();
    assert(!bare.queuedWork_&&bare.owner.dispatches==0&&bare.installer_.scans==0);
    const auto json=bare.mapLibraryJson(true);
    assert(json.find("\"known\":false")!=std::string::npos&&json.find("\"busy\":false")!=std::string::npos);
    assert(json.find("\"error\":\"library_storage_unavailable\"")!=std::string::npos);
    assert(bare.libraryRevision_==1&&bare.operationStatusNotification_);
    // Settled: later ticks and GPS fixes change nothing and notify nobody.
    bare.operationStatusNotification_=false;
    for(int tick=0;tick<10;++tick){
      clockMs+=5000;bare.considerMapSuggestion(0,0,false);bare.considerAutomaticMap(0,0,false);bare.submitLibraryTask();
    }
    assert(bare.libraryAction_.empty()&&bare.libraryRevision_==1&&!bare.operationStatusNotification_);
    // The rider's Refresh is answered the same way, once per request.
    assert(bare.requestMapLibrary("refresh"));bare.submitLibraryTask();
    assert(bare.libraryAction_.empty()&&bare.libraryError_=="library_storage_unavailable"&&bare.libraryRevision_==2);
    // A command gets its own result and touches nothing.
    assert(bare.requestMapLibrary("remove","city",std::string(64,'b'),std::string(32,'9')));bare.submitLibraryTask();
    assert(bare.libraryCommandID_==std::string(32,'9')&&bare.libraryCommandError_=="library_storage_unavailable");
    assert(bare.libraryRequestID_.empty()&&bare.installer_.removed==0&&!bare.queuedWork_);
  }
  {
    // A card lost while the Bicino runs is gone for the boot as well: the
    // list it showed is dropped with the same answer.
    reset();MapTransferHttpServer lost;bool card=true;lost.streamStorageProbe_=[&card]{return card;};
    lost.owner.result=ESP_OK;lost.libraryMaps_={city()};
    lost.libraryAction_="refresh";lost.submitLibraryTask();assert(lost.runQueued()&&lost.libraryKnown_);
    card=false;assert(lost.requestMapLibrary("refresh"));lost.submitLibraryTask();
    assert(!lost.queuedWork_&&!lost.libraryKnown_&&lost.libraryMaps_.empty());
    assert(lost.mapLibraryJson(true).find("\"busy\":false")!=std::string::npos);
    // A card that only failed a write check (full or locked) is still this
    // boot's card. Its list keeps working, and removal, the remedy for a full
    // card, runs instead of waiting for a write check that cannot pass.
    reset();MapTransferHttpServer full;full.streamStorageProbe_=[]{return true;};
    full.streamStorageAvailable_=false;full.owner.result=ESP_OK;full.libraryMaps_={city()};
    assert(full.requestMapLibrary("remove","city",std::string(64,'b'),std::string(32,'8')));
    full.submitLibraryTask();assert(full.runQueued());
    assert(full.installer_.removed==1&&full.libraryCommandID_==std::string(32,'8')&&full.libraryCommandError_.empty());
    assert(full.libraryAction_.empty()&&full.libraryError_.empty());
    // Transfer mode only postpones a queued action; it ends by itself.
    MapTransferHttpServer transferring;transferring.server.enabled=true;transferring.libraryAction_="refresh";
    transferring.submitLibraryTask();
    assert(!transferring.queuedWork_&&transferring.libraryAction_=="refresh"&&transferring.libraryError_.empty());
    transferring.server.enabled=false;transferring.submitLibraryTask();
    assert(transferring.queuedWork_&&transferring.librarySubmitted_);
  }

  // N1: a full-card refusal before payload writes resolves only its own Receiving
  // operation, so removing a map (the remedy) is no longer blocked.
  reset();{
    const auto rejected=id("full-card",std::string(32,'2'));admitReceiving(rejected);
    const auto unrelated=id("paused-other",std::string(32,'3'));admitReceiving(unrelated);
    MapTransferHttpServer server;liveHome(server);
    device_transfer::HttpRequest request;request.mapOperationID=rejected.operation;
    request.mapStreamSHA256=rejected.stream;request.contentLength=rejected.streamBytes;
    MapStreamInstallSnapshot snapshot;snapshot.state=MapStreamInstallState::Failed;snapshot.errorCode="stream_sd_full";
    snapshot.sessionId=rejected.session;snapshot.mapId=rejected.map;
    snapshot.manifestReceipt=rejected.manifest;snapshot.signedManifestReceipt=rejected.signedManifest;
    assert(server.resolveRejectedStreamOperation(request,snapshot)=="failed");
    assert(phaseOf(rejected)==operation::Phase::Failed&&phaseOf(unrelated)==operation::Phase::Receiving);
    // A different paused upload no longer blocks removal of another map ...
    assert(server.requestMapLibrary("remove","city",std::string(64,'b'),std::string(32,'4')));server.executeLibraryTask();
    assert(server.libraryCommandError_.empty()&&server.installer_.removed==1);
    // ... but still blocks its own map, Use and policy changes.
    auto paused=city();paused.sessionId="paused-other";server.libraryMaps_.push_back(paused);
    assert(server.requestMapLibrary("remove","paused-other",std::string(64,'b'),std::string(32,'5')));server.executeLibraryTask();
    assert(server.libraryCommandError_=="library_operation_pending");
    assert(server.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'6')));server.executeLibraryTask();
    assert(server.libraryCommandError_=="library_operation_pending"&&server.installer_.selected==0&&!server.libraryManualPending_);
    // Interrupted uploads with durable progress stay resumable unless the card is full.
    request.mapOperationID=unrelated.operation;snapshot.sessionId=unrelated.session;
    snapshot.completedPayloadBytes=4096;snapshot.durableFilePrefix=1;snapshot.errorCode="stream_storage_unavailable";
    assert(server.resolveRejectedStreamOperation(request,snapshot).empty()&&phaseOf(unrelated)==operation::Phase::Receiving);
    snapshot.bytesWritten=1;snapshot.errorCode="stream_sd_full";
    assert(server.resolveRejectedStreamOperation(request,snapshot).empty()); // payload already written
    snapshot.bytesWritten=0;
    assert(server.resolveRejectedStreamOperation(request,snapshot)=="failed"&&phaseOf(unrelated)==operation::Phase::Failed);
    // Another request's identity can never resolve an operation it does not own.
    const auto foreign=id("foreign",std::string(32,'7'));admitReceiving(foreign);
    request.mapOperationID=std::string(32,'8');snapshot.sessionId="foreign";snapshot.completedPayloadBytes=0;snapshot.durableFilePrefix=0;
    assert(server.resolveRejectedStreamOperation(request,snapshot).empty()&&phaseOf(foreign)==operation::Phase::Receiving);
  }

  // N4: a refused owner dispatch backs off exponentially without revision churn,
  // then recovers once dispatch is available again.
  reset();{
    MapTransferHttpServer probe;probe.libraryMaps_={city()};probe.owner.result=ESP_ERR_INVALID_STATE;probe.owner.issued=false;
    std::vector<uint32_t> attempts;
    for(int tick=0;tick<240;++tick){ // 20 minutes of five-second GPS ticks
      clockMs+=5000;probe.considerAutomaticMap(0,0,false);probe.submitLibraryTask();
      if(probe.runQueued())attempts.push_back(clockMs);
    }
    assert(attempts.size()>=5&&attempts.size()<=9);
    for(size_t i=2;i<attempts.size();++i)assert(attempts[i]-attempts[i-1]>=attempts[i-1]-attempts[i-2]);
    assert(attempts.back()-attempts[attempts.size()-2]<=300000U+5000U);
    assert(probe.libraryRevision_==0&&probe.libraryError_.empty()&&!probe.operationStatusNotification_);
    probe.owner.result=ESP_OK;probe.installer_.currentCovers=true;
    bool recovered=false;
    for(int tick=0;tick<70&&!recovered;++tick){
      clockMs+=5000;probe.considerAutomaticMap(0,0,false);probe.submitLibraryTask();recovered=probe.runQueued();
    }
    assert(recovered&&probe.libraryAutomaticBlockKnown_&&probe.libraryRetryStreak_==0&&probe.libraryRetryAfterMs_==0);
    // A refused internal refresh stays queued for the later retry.
    MapTransferHttpServer refreshing;refreshing.libraryAction_="refresh";refreshing.owner.result=ESP_ERR_INVALID_STATE;
    refreshing.submitLibraryTask();assert(refreshing.runQueued());
    assert(refreshing.libraryAction_=="refresh"&&refreshing.libraryRetryPending()&&refreshing.libraryRevision_==1);
    refreshing.libraryRetryAfterMs_=0;refreshing.submitLibraryTask();assert(refreshing.runQueued());
    assert(refreshing.libraryRevision_==1); // identical owner failure: no repaging
  }

  // A first-map request interrupts the inventory without losing the cached
  // library or command. The uninterrupted retry publishes exactly once.
  {
    reset();MapTransferHttpServer refresh;liveHome(refresh);
    refresh.owner.result=ESP_OK;
    refresh.inventoryYield_=[] {return true;};
    const std::string request(32,'9');
    assert(refresh.requestMapLibrary("refresh","","",request));
    refresh.submitLibraryTask();
    assert(refresh.queuedDeferrable_&&refresh.runQueued());
    assert(refresh.installer_.scans==1&&refresh.libraryAction_=="refresh");
    assert(refresh.librarySubmitted_&&refresh.libraryNeedsNextSlice_&&refresh.libraryScan_);
    assert(refresh.libraryKnown_&&refresh.libraryMaps_.size()==2&&refresh.libraryRevision_==0);
    assert(refresh.libraryRequestID_==request&&refresh.libraryCommandID_.empty());
    refresh.inventoryYield_=[] {return false;};
    refresh.submitLibraryTask();assert(refresh.runQueued());
    assert(refresh.installer_.scans==2&&refresh.libraryAction_.empty()&&refresh.libraryRevision_==1);
    assert(refresh.libraryCommandID_==request&&refresh.libraryCommandError_.empty());
  }

  // Transfer entry and shutdown may retire a parked refresh while preserving the snapshot.
  for (bool shutdown : {false,true}) {
    reset();MapTransferHttpServer refresh;liveHome(refresh);
    refresh.owner.result=ESP_OK;
    refresh.inventoryYield_=[] {return true;};
    const std::string request(32,'9');
    assert(refresh.requestMapLibrary("refresh","","",request));
    refresh.submitLibraryTask();assert(refresh.runQueued());
    assert(refresh.librarySubmitted_&&refresh.libraryNeedsNextSlice_&&refresh.libraryScan_);
    if (shutdown) refresh.beginShutdown();
    else assert(refresh.setEnabled(true));
    assert(!refresh.librarySubmitted_&&!refresh.libraryNeedsNextSlice_&&!refresh.libraryScan_);
    assert(refresh.libraryCommandID_==request&&refresh.libraryMaps_.size()==2);
    assert(refresh.libraryCommandError_==(shutdown?"library_shutdown":"library_busy"));
    refresh.submitLibraryTask();assert(!refresh.runQueued());
  }

  // A callback already owned by the worker drains through its safe checkpoint.
  {
    reset();MapTransferHttpServer refresh;liveHome(refresh);
    refresh.owner.result=ESP_OK;
    assert(refresh.requestMapLibrary("refresh"));
    refresh.submitLibraryTask();
    assert(!refresh.setEnabled(true) && refresh.librarySubmitted_);
    refresh.beginShutdown();assert(refresh.librarySubmitted_);
    assert(refresh.runQueued() && !refresh.librarySubmitted_ && refresh.installer_.scans==0);
  }

  // A foreground removal can replace a parked refresh and release its cursor.
  {
    reset();MapTransferHttpServer refresh;liveHome(refresh);
    refresh.owner.result=ESP_OK;
    refresh.inventoryYield_=[] {return true;};
    const std::string listRequest(32,'9'), removeRequest(32,'a');
    assert(refresh.requestMapLibrary("refresh","","",listRequest));
    refresh.submitLibraryTask();assert(refresh.runQueued());
    assert(refresh.libraryNeedsNextSlice_&&refresh.libraryScan_);
    assert(refresh.requestMapLibrary("remove","city",std::string(64,'b'),removeRequest));
    assert(!refresh.libraryNeedsNextSlice_&&!refresh.libraryScan_);
    assert(refresh.libraryCommandID_==listRequest&&refresh.libraryCommandError_=="library_busy");
    refresh.submitLibraryTask();assert(!refresh.queuedDeferrable_&&refresh.runQueued());
    assert(refresh.installer_.removed==1&&refresh.libraryCommandID_==removeRequest);
  }

  // After a restart the list comes from the saved index at once. The payload
  // files are compared behind it, and only a difference changes the list.
  const auto field=[](MapTransferHttpServer&s,const std::string&text){return s.mapLibraryJson(true).find(text)!=std::string::npos;};
  {
    reset();MapTransferHttpServer boot;boot.owner.result=ESP_OK;
    boot.libraryKnown_=false;boot.libraryAction_="refresh"; // Production's state at boot.
    boot.installer_.index=boot.installer_.card={city(),home()};boot.installer_.indexSaved=true;boot.installer_.fileMs=10;
    assert(field(boot,"\"known\":false,")&&field(boot,"\"filesChecked\":false,\"busy\":true"));
    boot.submitLibraryTask();assert(boot.queuedDeferrable_&&boot.runQueued());
    assert(boot.libraryKnown_&&boot.libraryMaps_.size()==2&&boot.libraryRevision_==1);
    assert(boot.installer_.filesRead==0&&boot.installer_.indexWriteAttempts==0);
    assert(field(boot,"\"known\":true,")&&field(boot,"\"filesChecked\":false,\"busy\":false"));
    boot.operationStatusNotification_=false;
    // A moving map takes the worker back within its own limit: one file here.
    boot.inventoryYield_=[] {static int calls=0;return ++calls%4==0;};
    int slices=0;
    for(;!field(boot,"\"filesChecked\":true");++slices){
      assert(slices<20&&!boot.operationStatusNotification_);
      boot.submitLibraryTask();assert(boot.queuedDeferrable_&&field(boot,"\"busy\":false"));
      assert(boot.requestMapLibraryPage(0));boot.operationStatusNotification_=false;
      assert(boot.runQueued()&&!boot.librarySubmitted_);
    }
    assert(slices>2&&boot.installer_.filesRead==6&&boot.installer_.checksOpened==2);
    assert(boot.libraryRevision_==1&&boot.operationStatusNotification_&&boot.installer_.indexWriteAttempts==0);
    boot.submitLibraryTask();assert(!boot.queuedWork_); // Nothing left to do.
    // The next refresh in this boot, such as after an installation, reads only
    // the new map and saves the longer list.
    auto fresh=city();fresh.sessionId="new";boot.installer_.added={fresh};boot.inventoryYield_=nullptr;
    boot.libraryAction_="refresh";boot.submitLibraryTask();assert(boot.runQueued());
    assert(boot.libraryMaps_.size()==3&&boot.installer_.index.size()==3&&boot.installer_.indexReads==1);
    boot.submitLibraryTask();assert(boot.runQueued());
    assert(boot.installer_.checksOpened==3&&field(boot,"\"filesChecked\":true"));
    // The rider's Refresh compares every map again, behind the list on show.
    assert(boot.requestMapLibrary("refresh")&&field(boot,"\"filesChecked\":false"));
    boot.submitLibraryTask();assert(boot.runQueued()&&field(boot,"\"busy\":false"));
    boot.submitLibraryTask();assert(boot.runQueued()&&boot.installer_.checksOpened==6);
  }
  {
    // A damaged map, a map that is gone and one with other content than the
    // index says: each corrects the list, its revision and its saved copy.
    reset();MapTransferHttpServer boot;boot.owner.result=ESP_OK;boot.libraryMaps_={city(),home()};
    auto stale=home();stale.sessionId="stale";boot.libraryMaps_.push_back(stale);
    auto lost=home();lost.sessionId="lost";boot.libraryMaps_.push_back(lost);
    auto real=stale;real.manifestReceipt=std::string(64,'d');
    boot.installer_.index=boot.installer_.card={city(),home(),real};boot.installer_.indexSaved=boot.libraryIndexSaved_=true;
    boot.installer_.damaged={"home"};boot.libraryCoverageKnown_=boot.libraryAutomaticBlockKnown_=true;
    boot.submitLibraryTask();assert(boot.runQueued());
    assert(boot.libraryMaps_.size()==3&&boot.libraryRevision_==3&&boot.installer_.indexWriteAttempts==2);
    assert(boot.libraryMaps_[0].available&&!boot.libraryMaps_[1].available&&boot.libraryMaps_[2].available);
    assert(boot.libraryMaps_[2].manifestReceipt==real.manifestReceipt&&boot.installer_.index.size()==3);
    assert(!boot.libraryCoverageKnown_&&!boot.libraryAutomaticBlockKnown_);
    // The verdict stays on show while an explicit Refresh compares it again.
    assert(boot.requestMapLibrary("refresh"));boot.submitLibraryTask();assert(boot.runQueued());
    assert(!boot.libraryMaps_[1].available&&!boot.libraryMaps_[1].filesChecked);
  }
  {
    // A check slice never holds back an action, a transfer or a shutdown, even
    // with no map to draw: it ends after the file it is at.
    const std::string request(32,'c');
    reset();MapTransferHttpServer idle;liveHome(idle);idle.owner.result=ESP_OK;
    idle.installer_.index=idle.installer_.card=idle.libraryMaps_;idle.installer_.fileMs=100;
    idle.submitLibraryTask();
    idle.installer_.onFile=[&]{
      if(idle.installer_.filesRead!=1)return;
      assert(idle.librarySubmitted_&&idle.requestMapLibrary("remove","city",std::string(64,'b'),request));
      assert(field(idle,"\"busy\":true"));
    };
    assert(idle.runQueued()&&!idle.librarySubmitted_&&idle.installer_.filesRead==1);
    assert(idle.libraryCommandError_.empty()&&idle.installer_.removed==0);
    idle.submitLibraryTask();assert(!idle.queuedDeferrable_&&idle.runQueued());
    assert(idle.installer_.removed==1&&idle.libraryCommandID_==request&&idle.libraryMaps_.size()==1);
    assert(idle.installer_.index.size()==1); // Saved before the app sees it.
    // GPS suggestions are not held back either.
    idle.submitLibraryTask();idle.considerMapSuggestion(0,0,false);assert(idle.libraryAction_=="suggest");
    assert(idle.runQueued());idle.submitLibraryTask();assert(idle.runQueued()&&idle.libraryCoverageKnown_);
    // Transfer mode starts at once, drops the parked map and resumes later.
    assert(idle.requestMapLibrary("refresh"));idle.submitLibraryTask();assert(idle.runQueued());
    idle.submitLibraryTask();
    idle.installer_.onFile=[&]{assert(idle.setEnabled(true)&&idle.librarySubmitted_);idle.installer_.onFile=nullptr;};
    assert(idle.runQueued()&&!idle.librarySubmitted_);
    idle.submitLibraryTask();assert(!idle.queuedWork_&&!idle.libraryFileCheck_);
    idle.server.enabled=false;
    for(int slice=0;slice<4;++slice){idle.submitLibraryTask();idle.runQueued();}
    assert(field(idle,"\"filesChecked\":true"));
    // Shutdown admits no further slice.
    assert(idle.requestMapLibrary("refresh"));idle.submitLibraryTask();assert(idle.runQueued());
    idle.submitLibraryTask();idle.beginShutdown();assert(idle.runQueued()&&!idle.librarySubmitted_);
    idle.submitLibraryTask();assert(!idle.queuedWork_);
  }
  // A parked check keeps what it read only until something may have changed
  // the card or asked for a new comparison.
  const auto parked=[](MapTransferHttpServer&s){
    liveHome(s);s.owner.result=ESP_OK;s.installer_.index=s.installer_.card=s.libraryMaps_;s.installer_.fileMs=200;
    s.submitLibraryTask();assert(s.runQueued()&&s.libraryFileCheck_&&s.libraryFileCheck_->nextFile==2);
    s.installer_.filesRead=s.installer_.checksOpened=0;s.installer_.fileMs=0;
  };
  const auto settle=[](MapTransferHttpServer&s){for(int tick=0;tick<6;++tick){s.submitLibraryTask();s.runQueued();}};
  {
    reset();MapTransferHttpServer s;parked(s); // The rider's Refresh reads every file again.
    assert(s.requestMapLibrary("refresh")&&!s.libraryFileCheck_);settle(s);
    assert(s.installer_.checksOpened==2&&s.installer_.filesRead==6&&field(s,"\"filesChecked\":true"));
    // Also the map whose last file was read while the Refresh arrived.
    assert(s.requestMapLibrary("refresh"));s.submitLibraryTask();assert(s.runQueued());
    s.installer_.checksOpened=s.installer_.filesRead=0;
    s.installer_.onFile=[&]{if(s.installer_.filesRead==3)assert(s.requestMapLibrary("refresh"));};
    s.submitLibraryTask();assert(s.runQueued()&&!s.libraryMaps_[0].filesChecked&&!s.libraryFileCheck_);
    s.installer_.onFile=nullptr;settle(s);
    assert(s.installer_.checksOpened==3&&s.installer_.filesRead==9&&field(s,"\"filesChecked\":true"));
  }
  {
    // A Use that finds a damaged map starts its comparison over. No action
    // that reads a whole map shares the memory with a parked one.
    reset();MapTransferHttpServer s;parked(s);s.installer_.selectionError="library_file";s.installer_.damaged={"city"};
    assert(s.requestMapLibrary("select","city",std::string(64,'b')));s.submitLibraryTask();
    assert(s.runQueued()&&!s.libraryFileCheck_&&s.installer_.filesRead==0);settle(s);
    assert(s.installer_.checksOpened==2&&!s.libraryMaps_[0].available&&s.libraryMaps_[1].available);
    // A GPS suggestion reads no payload: the comparison goes on where it was.
    reset();MapTransferHttpServer ride;parked(ride);ride.considerMapSuggestion(0,0,false);
    assert(ride.libraryAction_=="suggest");
    ride.submitLibraryTask();assert(ride.queuedDeferrable_&&ride.runQueued());settle(ride);
    assert(ride.libraryCoverageKnown_&&ride.installer_.filesRead==4&&ride.installer_.checksOpened==1);
  }
  {
    // A first frame or camera capture can refuse a suggestion. The next
    // foreground command must not be blocked by that unsubmitted probe.
    for(bool transfer:{false,true}){
      reset();MapTransferHttpServer s;liveHome(s);
      s.storageControlSubmit_=[](void(*)(void*),void*,bool deferrable){
        assert(deferrable);return false;
      };
      s.considerMapSuggestion(0,0,false);assert(s.libraryAction_=="suggest");
      s.submitLibraryTask();
      assert(s.libraryAction_.empty()&&!s.librarySubmitted_&&!s.libraryCoverageKnown_);
      s.considerMapSuggestion(0,0,false);assert(s.libraryAction_=="suggest");
      s.submitLibraryTask();
      if(transfer)assert(s.setEnabled(true));
      else assert(s.requestMapLibrary("refresh","","",""));
    }
  }
  {
    // A queued action, a shutdown and a transfer stop a submitted slice before
    // its next read. The transfer gets the memory at once.
    for(int stop=0;stop<3;++stop){
      reset();MapTransferHttpServer s;parked(s);s.submitLibraryTask();
      if(stop==0)assert(s.requestMapLibrary("remove","city",std::string(64,'b')));
      else if(stop==1)s.beginShutdown();
      else assert(s.setEnabled(true));
      assert(s.runQueued()&&!s.librarySubmitted_&&s.installer_.filesRead==0);
      assert(bool(s.libraryFileCheck_)==(stop!=2));
    }
    reset();MapTransferHttpServer s;parked(s);assert(s.setEnabled(true)&&!s.libraryFileCheck_);
    s.server.enabled=false;settle(s);assert(s.installer_.checksOpened==2&&field(s,"\"filesChecked\":true"));
    // A transfer that another owner of the server started gets it too.
    reset();MapTransferHttpServer update;parked(update);update.server.enabled=true;
    update.submitLibraryTask();assert(!update.queuedWork_&&!update.libraryFileCheck_);
  }
  {
    // A GPS suggestion right after a transfer does not lose the refresh that
    // the transfer interrupted.
    reset();MapTransferHttpServer s;liveHome(s);s.owner.result=ESP_OK;s.libraryAction_="refresh";
    assert(s.setEnabled(true)&&s.libraryAction_.empty());s.server.enabled=false;
    auto fresh=city();fresh.sessionId="new";s.installer_.added={fresh};s.installer_.card=s.libraryMaps_;
    s.considerMapSuggestion(0,0,false);assert(s.libraryAction_=="suggest");settle(s);
    assert(s.libraryMaps_.size()==3&&s.installer_.scans==1);
  }
  // The renderer shows a freshly installed map that the list does not hold yet.
  const auto fresh=[]{auto m=city();m.sessionId=m.mapId="new";m.root="/VECTMAP/.maps/new";return m;};
  const auto installFresh=[&](MapTransferHttpServer&s){
    s.installer_.added={fresh()};s.installer_.card=s.libraryMaps_;
    s.installer_.active.root=fresh().root;s.installer_.active.sessionId="new";
    s.pendingMapRoot_=fresh().root;s.pendingMapSessionId_=s.pendingMapId_="new";
    s.pendingRendererAcknowledgement_=s.pendingMapRootTaken_=true;
    s.acknowledgeActivatedMapRoot(fresh().root,true);
  };
  const auto lists=[](const MapTransferHttpServer&s,const std::string&session){
    return std::any_of(s.libraryMaps_.begin(),s.libraryMaps_.end(),[&](const auto&m){return m.sessionId==session;});
  };
  // A position check queued while the transfer runs waits for its end. It does
  // not cost the installed map its place in the list, even if it then fails.
  for(const bool automatic:{false,true})for(const bool refused:{false,true}){
    reset();MapTransferHttpServer s;liveHome(s);s.owner.result=ESP_OK;s.installer_.currentCovers=true;
    s.server.enabled=true;
    if(automatic)s.considerAutomaticMap(0,0,false);else s.considerMapSuggestion(0,0,false);
    assert(s.libraryAction_==(automatic?"automatic-select":"suggest"));
    s.submitLibraryTask();assert(!s.queuedWork_);
    installFresh(s);assert(!lists(s,"new"));
    s.server.enabled=false;
    if(refused){
      s.owner.result=ESP_ERR_INVALID_STATE;s.submitLibraryTask();assert(s.runQueued()&&!lists(s,"new"));
      s.owner.result=ESP_OK;clockMs+=30000;
    }
    settle(s);assert(lists(s,"new")&&s.libraryMaps_.size()==3&&s.installer_.scans==1);
    assert(s.libraryAction_.empty()&&field(s,"\"busy\":false"));
    settle(s);assert(s.installer_.scans==1); // Owed once, read once.
  }
  {
    // The same check does not lose the refresh after a failed switch either.
    reset();MapTransferHttpServer s;liveHome(s);s.owner.result=ESP_OK;s.installer_.currentCovers=true;
    assert(s.requestMapLibrary("select","city",std::string(64,'b')));s.executeLibraryTask();
    s.installer_.added={fresh()};s.installer_.card=s.libraryMaps_;s.libraryAction_="suggest";
    failRendererAndRollback(s,city().root);s.rollbackKind_=MapTransferHttpServer::RollbackKind::None;
    settle(s);assert(lists(s,"new")&&s.installer_.scans==1);
  }
  // A command that replaces a refresh before or while it reads leaves it owed.
  // A removal reads the list itself, so each command costs one reading.
  for(const char*command:{"manual","auto","select","remove"})for(const bool started:{false,true}){
    reset();MapTransferHttpServer s;liveHome(s);s.owner.result=ESP_OK;installFresh(s);
    assert(s.libraryAction_=="refresh");
    if(started){
      s.inventoryYield_=[]{return true;};s.submitLibraryTask();
      assert(s.runQueued()&&s.libraryScan_&&!lists(s,"new"));s.inventoryYield_=nullptr;
    }
    const int before=s.installer_.scans;
    s.installer_.selectionError="library_missing";
    assert(s.requestMapLibrary(command,"city",std::string(64,'b')));
    settle(s);assert(lists(s,"new")&&s.libraryAction_.empty());
    assert(s.installer_.scans==before+1);
  }
  {
    // An upload into a listed map's folder has that map read again, so an
    // unfinished one leaves the list.
    reset();MapTransferHttpServer s;liveHome(s);s.owner.result=ESP_OK;s.installer_.card={home()};
    for(auto&m:s.libraryMaps_)m.filesChecked=true;
    {MapTransferHttpServer::StateGuard guard(s);s.recheckLibraryMapLocked("city");}
    assert(!s.libraryMaps_[0].filesChecked&&s.libraryMaps_[1].filesChecked);settle(s);
    assert(s.libraryMaps_.size()==1&&s.libraryMaps_[0].sessionId=="home");
  }
  {
    // Memory that runs out while a corrected list is saved: the app still gets
    // the list, and the next refresh writes the index.
    reset();MapTransferHttpServer s;liveHome(s);s.owner.result=ESP_OK;
    s.installer_.index=s.libraryMaps_;s.installer_.indexSaved=s.libraryIndexSaved_=true;
    s.installer_.card={home()};s.installer_.throwIndexWrite=true;
    s.submitLibraryTask();assert(s.runQueued()&&s.libraryMaps_.size()==1&&s.operationStatusNotification_);
    assert(!s.libraryIndexSaved_&&s.installer_.index.size()==2);
    s.libraryAction_="refresh";s.libraryRetryAfterMs_=0;settle(s);
    assert(s.installer_.index.size()==1&&s.libraryIndexSaved_);
  }
  {
    // Failures keep the list: they only postpone the check.
    reset();MapTransferHttpServer failing;liveHome(failing);failing.installer_.index=failing.installer_.card=failing.libraryMaps_;
    failing.owner.result=ESP_ERR_INVALID_STATE;failing.submitLibraryTask();assert(failing.runQueued());
    assert(!failing.librarySubmitted_&&failing.libraryKnown_&&failing.libraryRevision_==0&&failing.libraryError_.empty());
    failing.submitLibraryTask();assert(!failing.queuedWork_);clockMs+=30000;
    failing.owner.result=ESP_OK;failing.installer_.throwCheck=true;
    failing.submitLibraryTask();assert(failing.runQueued());
    assert(failing.libraryKnown_&&failing.libraryMaps_.size()==2&&!failing.libraryFileCheck_&&failing.libraryRetryAfterMs_);
    // An action does not wait for that retry.
    assert(failing.requestMapLibrary("remove","city",std::string(64,'b')));
    failing.submitLibraryTask();assert(failing.runQueued()&&failing.installer_.removed==1);
    // An index that cannot be written costs the next restart time only.
    reset();MapTransferHttpServer full;full.owner.result=ESP_OK;full.libraryKnown_=false;
    full.installer_.added={city()};full.installer_.indexWrites=false;
    for(int attempt=1;attempt<=2;++attempt){
      full.libraryAction_="refresh";full.submitLibraryTask();assert(full.runQueued());
      assert(full.libraryKnown_&&full.libraryMaps_.size()==1&&full.installer_.indexWriteAttempts==attempt);
    }
    // A selection that the card contradicts has the map read again.
    reset();MapTransferHttpServer contradicted;liveHome(contradicted);
    for(auto&m:contradicted.libraryMaps_)m.filesChecked=true;
    contradicted.installer_.selectionError="library_file";
    assert(contradicted.requestMapLibrary("select","city",std::string(64,'b')));contradicted.executeLibraryTask();
    assert(!contradicted.libraryMaps_[0].filesChecked&&contradicted.libraryMaps_[1].filesChecked);
  }
  // A switch leaves the full read of the map to the background. It waits for
  // the renderer and the size check, runs in slices beside the list and
  // commands, and is owed again only by a map this boot has not read.
  const auto acknowledge=[](MapTransferHttpServer&s,const std::string&root,bool loaded){
    assert(s.pendingRendererAcknowledgement_&&s.pendingMapRoot_==root);
    s.pendingMapRootTaken_=true;s.acknowledgeActivatedMapRoot(root,loaded);
  };
  const auto switched=[&](MapTransferHttpServer&s,const std::string&session){
    if(s.libraryMaps_.empty()){
      liveHome(s);s.owner.result=ESP_OK;s.installer_.card=s.libraryMaps_;s.installer_.active.mapId="home";
      for(auto&m:s.libraryMaps_)m.filesChecked=true;
    }
    s.installer_.contentReads=s.installer_.contentOpens=0;
    assert(s.requestMapLibrary("select",session,std::string(64,'b')));s.submitLibraryTask();assert(s.runQueued());
    assert(s.libraryError_.empty()&&s.installer_.contentReads==0);
    s.submitLibraryTask();assert(!s.queuedWork_); // Nothing before the renderer shows it.
    acknowledge(s,"/VECTMAP/.maps/"+session,true);
    s.submitLibraryTask();assert(s.runQueued()&&s.libraryAction_.empty());
  };
  const auto contentsOf=[](MapTransferHttpServer&s,const std::string&session){
    for(const auto&m:s.libraryMaps_)if(m.sessionId==session)return m.contents;
    assert(!"not listed");return root_state::ContentsState::Settled;
  };
  using root_state::ContentsState;
  {
    reset();MapTransferHttpServer s;switched(s,"city");
    assert(contentsOf(s,"city")==ContentsState::Pending&&contentsOf(s,"home")==ContentsState::Settled);
    const auto revision=s.libraryRevision_;s.operationStatusNotification_=false;
    s.installer_.stepMs=200;s.submitLibraryTask();
    assert(s.queuedDeferrable_&&field(s,"\"busy\":false")&&field(s,"\"selectedSessionID\":\"city\""));
    assert(s.runQueued()&&s.installer_.contentReads==2);
    // A refresh frees its memory and keeps what was read.
    assert(s.requestMapLibrary("refresh")&&!s.libraryContentsCheck_->opened&&s.libraryContentsCheck_->nextFile==2);
    settle(s);assert(s.installer_.contentReads==3&&s.installer_.contentOpens==2);
    assert(contentsOf(s,"city")==ContentsState::Proven&&s.installer_.pendingMarks.empty()&&!s.libraryContentsCheck_);
    assert(s.libraryRevision_==revision+1&&s.libraryError_.empty()); // The refresh alone.
    s.submitLibraryTask();assert(!s.queuedWork_);
    // Back and forth: the map that this boot has read is not read again, also
    // not after a rider's Refresh. The other one is, once.
    switched(s,"home");settle(s);assert(s.installer_.contentReads==3);
    assert(s.requestMapLibrary("refresh"));settle(s);
    switched(s,"city");settle(s);assert(s.installer_.contentReads==0);
    switched(s,"home");settle(s);assert(s.installer_.contentReads==0);
    assert((s.installer_.provenArguments==std::vector<bool>{false,false,true,true}));
    // An upload into its folder ends that.
    {MapTransferHttpServer::StateGuard guard(s);s.recheckLibraryMapLocked("city");}
    settle(s);switched(s,"city");settle(s);assert(s.installer_.contentReads==3);
  }
  {
    // An action, a shutdown and a transfer stop a slice before its next read.
    for(int stop=0;stop<3;++stop){
      reset();MapTransferHttpServer s;switched(s,"city");s.submitLibraryTask();
      s.installer_.onRead=[&]{
        s.installer_.onRead=nullptr;
        if(stop==0)assert(s.requestMapLibrary("remove","home",std::string(64,'b')));
        else if(stop==1)s.beginShutdown();
        else assert(s.setEnabled(true));
      };
      assert(s.runQueued()&&!s.librarySubmitted_&&s.installer_.contentReads==1);
      assert(s.libraryContentsCheck_->opened==(stop!=2)&&contentsOf(s,"city")==ContentsState::Pending);
      s.submitLibraryTask();
      if(stop==0){assert(!s.queuedDeferrable_&&s.runQueued()&&s.installer_.removeAttempts==1);continue;}
      assert(!s.queuedWork_);
      if(stop==1)continue;
      s.server.enabled=false;settle(s);
      assert(contentsOf(s,"city")==ContentsState::Proven&&s.installer_.contentReads==3);
    }
    // Leaving the map ends its check. The debt stays on the card.
    reset();MapTransferHttpServer s;switched(s,"city");s.installer_.stepMs=200;
    s.submitLibraryTask();assert(s.runQueued()&&s.libraryContentsCheck_);s.installer_.stepMs=0;
    switched(s,"home");settle(s);
    assert(contentsOf(s,"home")==ContentsState::Proven&&Installer::has(s.installer_.pendingMarks,"city"));
  }
  {
    // A damaged map gives way to the one before it, like any library switch.
    reset();MapTransferHttpServer s;s.installer_.rotten={"city"};switched(s,"city");
    const auto revision=s.libraryRevision_;
    s.submitLibraryTask();assert(s.runQueued());
    assert(field(s,"\"available\":false")&&s.libraryRevision_==revision+1&&s.libraryError_=="library_integrity");
    assert(s.installer_.leaveAttempts==0&&field(s,"\"selectedSessionID\":\"city\""));
    s.submitLibraryTask();assert(!s.queuedDeferrable_&&field(s,"\"busy\":true")&&s.runQueued());
    assert(s.pendingMapFromLibrary_&&s.installer_.active.sessionId=="home");
    acknowledge(s,home().root,true);settle(s);
    assert(field(s,"\"selectedSessionID\":\"home\"")&&field(s,"\"busy\":false")&&s.installer_.leaveAttempts==1);
    assert(contentsOf(s,"home")==ContentsState::Proven&&contentsOf(s,"city")==ContentsState::Damaged);
    assert(s.libraryError_=="library_integrity"); // The rider learns why.
  }
  {
    // Nothing to go back to: the selection stays, and that is settled once.
    reset();MapTransferHttpServer s;s.installer_.rotten={"city"};s.installer_.damagedMarks={"home"};switched(s,"city");
    for(int i=0;i<4;++i)settle(s);
    assert(s.installer_.leaveAttempts==1&&field(s,"\"selectedSessionID\":\"city\"")&&field(s,"\"busy\":false"));
    assert(!s.pendingRendererAcknowledgement_&&s.installer_.active.sessionId=="city"&&s.libraryRetryAfterMs_==0);
  }
  {
    // A renderer that refuses the way back keeps what it shows, without a loop.
    reset();MapTransferHttpServer s;s.installer_.rotten={"city"};switched(s,"city");settle(s);
    failRendererAndRollback(s,home().root);
    for(int i=0;i<4;++i)settle(s);
    assert(s.installer_.leaveAttempts==2&&s.installer_.active.sessionId=="city"&&!s.pendingRendererAcknowledgement_);
    assert(field(s,"\"selectedSessionID\":\"city\"")&&field(s,"\"busy\":false"));
  }
  {
    // A switch back that cannot run yet is retried and blocks nothing meanwhile.
    reset();MapTransferHttpServer s;s.installer_.rotten={"city"};switched(s,"city");
    s.installer_.leaveError="library_busy";settle(s);
    assert(s.installer_.leaveAttempts==1&&s.libraryRetryAfterMs_&&field(s,"\"busy\":false"));
    s.installer_.leaveError.clear();s.activationState_.throwBegin=true;clockMs+=60000;settle(s);
    assert(s.installer_.leaveAttempts==2&&!s.pendingRendererAcknowledgement_&&s.installer_.active.sessionId=="home");
    s.owner.result=ESP_ERR_INVALID_STATE;clockMs+=300000;settle(s); // A refused owner is no answer either.
    assert(s.installer_.leaveAttempts==2&&s.libraryAction_.empty()&&s.libraryRetryAfterMs_);
    s.owner.result=ESP_OK;clockMs+=300000;settle(s);
    assert(s.installer_.leaveAttempts==3);acknowledge(s,home().root,true);settle(s);
    assert(field(s,"\"selectedSessionID\":\"home\""));
  }
  {
    // A card that cannot be read gives no verdict. The check goes on later.
    reset();MapTransferHttpServer s;switched(s,"city");s.installer_.unreadable=1;settle(s);
    assert(contentsOf(s,"city")!=ContentsState::Damaged&&s.installer_.contentReads==0&&s.libraryRetryAfterMs_);
    clockMs+=60000;settle(s);settle(s);assert(contentsOf(s,"city")==ContentsState::Proven);
    reset();MapTransferHttpServer low;switched(low,"city");low.installer_.throwCheck=true;settle(low);
    assert(low.libraryKnown_&&contentsOf(low,"city")==ContentsState::Pending&&low.libraryRetryAfterMs_);
    clockMs+=60000;settle(low);assert(contentsOf(low,"city")==ContentsState::Proven);
  }
  // After a restart the card says what is owed: the read, or the way back.
  for(const bool found:{false,true}){
    reset();MapTransferHttpServer boot;boot.owner.result=ESP_OK;boot.libraryKnown_=false;boot.libraryAction_="refresh";
    boot.installer_.index=boot.installer_.card={city(),home()};boot.installer_.indexSaved=true;
    (found?boot.installer_.damagedMarks:boot.installer_.pendingMarks)={"city"};
    boot.installer_.active.root=city().root;boot.installer_.active.sessionId="city";
    boot.installer_.previous.root=home().root;boot.installer_.previous.sessionId="home";
    settle(boot);assert(boot.installer_.contentReads==0); // The first map has not drawn yet.
    boot.selectionHealth_.select(city().root,"","city","city",true);settle(boot);
    assert(boot.installer_.contentReads==(found?0:3)&&boot.pendingRendererAcknowledgement_==found);
    assert(contentsOf(boot,"city")==(found?ContentsState::Damaged:ContentsState::Proven));
  }

  // Transfer mode interrupts a first list that was never read; it is read
  // afterwards instead of staying unknown.
  {
    reset();MapTransferHttpServer first;first.owner.result=ESP_OK;first.libraryKnown_=false;
    first.libraryAction_="refresh";assert(first.setEnabled(true)&&first.libraryAction_.empty());
    first.submitLibraryTask();assert(!first.queuedWork_);
    first.server.enabled=false;first.submitLibraryTask();
    assert(first.queuedWork_&&first.runQueued()&&first.libraryKnown_);
  }

  // N5 and N6: failed manual/automatic switches keep the live renderer map as In
  // use, let the never-loaded version be removed, and keep the automatic policy.
  for(bool manual:{true,false}){
    reset();MapTransferHttpServer sw;liveHome(sw);
    if(manual){assert(sw.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'9')));}
    else{sw.considerAutomaticMap(0,0,false);assert(sw.libraryAction_=="automatic-select");}
    sw.executeLibraryTask();
    assert(sw.libraryManualPending_==manual);
    failRendererAndRollback(sw,city().root);
    assert(sw.rollbackSucceeded_&&sw.installer_.active.root==home().root);
    assert(sw.selectionHealth_.state=="ready"&&sw.selectionHealth_.root==home().root);
    assert(sw.mapLibraryJson(true).find("\"selectedSessionID\":\"home\"")!=std::string::npos);
    assert(manual?sw.libraryCommandError_=="library_renderer":sw.libraryCommandError_.empty());
    assert(sw.libraryAction_=="refresh");sw.executeLibraryTask();
    assert(sw.installer_.automatic&&!sw.libraryManualPending_); // failed Use keeps automatic mode
    assert(sw.requestMapLibrary("remove","city",std::string(64,'b'),std::string(32,'a')));sw.executeLibraryTask();
    assert(sw.libraryCommandError_.empty()&&sw.installer_.removed==1);
    assert(sw.requestMapLibrary("remove","home",std::string(64,'b'),std::string(32,'b')));sw.executeLibraryTask();
    assert(sw.libraryCommandError_=="library_in_use");
  }
  {
    // Rollback failure: pointer stays on the failed map while the renderer keeps
    // home. Health reports the divergence and neither root can be removed.
    reset();MapTransferHttpServer stuck;liveHome(stuck);stuck.installer_.rollbackWorks=false;
    assert(stuck.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'c')));stuck.executeLibraryTask();
    failRendererAndRollback(stuck,city().root);
    assert(!stuck.rollbackSucceeded_&&stuck.selectionHealth_.state=="rollback_failed"&&stuck.selectionHealth_.root==home().root);
    assert(stuck.mapLibraryJson(true).find("\"selectedSessionID\":\"\"")!=std::string::npos);
    stuck.executeLibraryTask(); // journal settles against the durable pointer
    for(const std::string session:{"city","home"}){
      assert(stuck.requestMapLibrary("remove",session,std::string(64,'b'),std::string(32,'d')));stuck.executeLibraryTask();
      assert(stuck.libraryCommandError_=="library_in_use");
    }
    assert(stuck.installer_.shownRoot.empty());
    {
      // The previous map is released once the renderer shows the selected one,
      // not while its acknowledgement is open or after a read error.
      reset();MapTransferHttpServer kept;liveHome(kept);
      kept.installer_.previous.root=city().root;
      const auto removeCity=[&](char id){
        assert(kept.requestMapLibrary("remove","city",std::string(64,'b'),std::string(32,id)));kept.executeLibraryTask();
        return kept.libraryCommandError_;
      };
      assert(kept.selectionHealth_.degrade(home().root));
      assert(removeCity('1')=="library_in_use"&&kept.installer_.shownRoot.empty());
      kept.selectionHealth_.select(home().root,"","home","home",true);
      assert(removeCity('2').empty()&&kept.installer_.shownRoot==home().root&&kept.installer_.removed==1);
      assert(kept.storageWriteCodes.back()=="library_removed");
    }
    // Unknown renderer state is not promoted by a failed switch.
    reset();MapTransferHttpServer unknown;liveHome(unknown);unknown.selectionHealth_.select(home().root,"","home","home",false);
    assert(unknown.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'e')));unknown.executeLibraryTask();
    failRendererAndRollback(unknown,city().root);
    assert(unknown.selectionHealth_.state=="unknown"&&unknown.selectionHealth_.root==home().root);
  }
  {
    // N6: a failed journal write selects nothing and keeps automatic mode.
    reset();MapTransferHttpServer journal;liveHome(journal);journal.installer_.intentWrite=false;
    assert(journal.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'f')));journal.executeLibraryTask();
    assert(journal.libraryCommandError_=="library_policy_write"&&journal.installer_.selected==0&&journal.installer_.automatic);
    // A policy-file failure after the ACK keeps the journal as the durable pin,
    // suppresses automatic switching and retries on the next library task.
    journal.installer_.intentWrite=true;journal.installer_.policyWrite=false;
    assert(journal.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'0')));journal.executeLibraryTask();
    journal.pendingMapRootTaken_=true;journal.acknowledgeActivatedMapRoot(city().root,true);journal.executeLibraryTask();
    assert(journal.libraryError_=="library_policy_write"&&journal.libraryManualPending_&&journal.libraryCommandError_.empty());
    assert(journal.mapLibraryJson(true).find("\"automatic\":false")!=std::string::npos);
    journal.libraryAutomaticBlockKnown_=false;journal.considerAutomaticMap(0,0,false);assert(journal.libraryAction_.empty());
    journal.installer_.policyWrite=true;journal.libraryAction_="refresh";journal.executeLibraryTask();
    assert(!journal.installer_.automatic&&!journal.libraryManualPending_&&journal.libraryError_.empty());
    // An explicit automatic toggle supersedes an unsettled journal.
    journal.installer_.intentRoot=city().root;journal.installer_.policyWrite=false;journal.libraryAction_="refresh";journal.executeLibraryTask();
    journal.installer_.policyWrite=true;
    assert(journal.requestMapLibrary("auto"));journal.executeLibraryTask();
    assert(journal.installer_.automatic&&!journal.libraryManualPending_&&journal.installer_.intentRoot.empty());
  }
  // A switch pushes the previous map out of the pointer, where a marker that
  // its failed cleanup left is pending work: boot would select that map again.
  // So a Use moves nothing, keeps the policy and fails with the settle's code.
  // A failure on the selected map does not refuse, since that map stays in the
  // pointer as the previous one.
  for(const std::string code:{"stream_settle_previous","stream_settle_cleanup"}){
    reset();MapTransferHttpServer use;liveHome(use);use.installer_.settleResult={false,code,"cleanup will retry"};
    assert(use.requestMapLibrary("select","city",std::string(64,'b'),std::string(32,'1')));use.executeLibraryTask();
    const bool refused=code=="stream_settle_previous";
    assert(use.installer_.calls==(refused?"S":"SU")&&use.installer_.selected==(refused?0:1));
    assert(use.installer_.active.root==(refused?home().root:city().root));
    assert(use.pendingRendererAcknowledgement_==!refused&&use.libraryManualPending_==!refused);
    assert(use.installer_.automatic&&use.libraryCommandID_==std::string(32,'1'));
    assert(use.libraryCommandError_==(refused?code:"")&&use.libraryError_==(refused?code:""));
    if(refused)assert(use.storageWriteCodes.empty()&&!use.librarySelectionStarted_&&use.libraryRetryAfterMs_==0);
  }
  // A Use of the map the pointer already names writes nothing, and a switch
  // back to the previous map keeps both maps in the pointer: neither pushes
  // the unsettled map out, so neither is refused. Switching back is also what
  // lets uploads resume.
  for(const bool switchBack:{false,true}){
    reset();MapTransferHttpServer keep;liveHome(keep);
    if(switchBack){keep.installer_.active.previousRoot=city().root;keep.installer_.active.previousSessionId="city";}
    keep.installer_.settleResult={false,"stream_settle_previous","previous map cleanup will retry"};
    assert(keep.requestMapLibrary("select",switchBack?"city":"home",std::string(64,'b'),std::string(32,'2')));
    keep.executeLibraryTask();
    assert(keep.installer_.calls=="SU"&&keep.installer_.selected==1);
    assert(keep.installer_.active.root==(switchBack?city().root:home().root));
    assert(keep.libraryCommandError_.empty()&&keep.libraryError_.empty());
  }
  {
    // An automatic switch is refused the same way and retries later; the
    // covering map is not rejected as a bad candidate.
    reset();MapTransferHttpServer automatic;liveHome(automatic);
    automatic.installer_.settleResult={false,"stream_settle_previous",""};
    automatic.considerAutomaticMap(0,0,false);assert(automatic.libraryAction_=="automatic-select");automatic.executeLibraryTask();
    assert(automatic.installer_.calls=="S"&&automatic.installer_.active.root==home().root&&!automatic.pendingRendererAcknowledgement_);
    assert(automatic.libraryError_=="stream_settle_previous"&&automatic.libraryRejectedSessions_.empty());
    assert(automatic.libraryRetryAfterMs_>clockMs);
    // Refresh moves nothing, so it lists the library whatever the settle says.
    reset();MapTransferHttpServer refreshing;liveHome(refreshing);
    refreshing.installer_.settleResult={false,"stream_settle_previous",""};
    refreshing.libraryAction_="refresh";refreshing.executeLibraryTask();
    assert(refreshing.installer_.calls=="SL"&&refreshing.libraryKnown_&&refreshing.libraryError_.empty());
  }

  {
    // Sleep-hold classification: user map-library mutations and rollbacks hold
    // off idle sleep; routine refreshes, coverage suggestions, and MOPS/MSTS
    // status queries do not.
    reset();MapTransferHttpServer hold;liveHome(hold);
    assert(!hold.hasActiveSleepHoldWork());
    hold.libraryAction_="refresh";
    assert(!hold.hasActiveSleepHoldWork());
    hold.libraryAction_="suggest";
    assert(!hold.hasActiveSleepHoldWork());
    hold.libraryAction_.clear();
    hold.operationQuery_=std::string(32,'f');
    assert(!hold.hasActiveSleepHoldWork());
    hold.operationQuery_.clear();
    assert(hold.requestMapLibrary("select","city",std::string(64,'b')));
    assert(hold.hasActiveSleepHoldWork());
    hold.executeLibraryTask();
    // Stays held across the handoff until the renderer acknowledges the switch.
    assert(hold.libraryAction_.empty()&&hold.pendingRendererAcknowledgement_);
    assert(hold.hasActiveSleepHoldWork());
    hold.pendingMapRootTaken_=true;
    hold.acknowledgeActivatedMapRoot(city().root,true);
    assert(hold.libraryAction_=="refresh"&&!hold.hasActiveSleepHoldWork());
    assert(hold.requestMapLibrary("remove","home",std::string(64,'b')));
    assert(hold.hasActiveSleepHoldWork());
    hold.libraryAction_.clear();
    assert(!hold.hasActiveSleepHoldWork());
    hold.rollbackKind_=MapTransferHttpServer::RollbackKind::Runtime;
    assert(hold.hasActiveSleepHoldWork());
    hold.rollbackKind_=MapTransferHttpServer::RollbackKind::None;
    assert(!hold.hasActiveSleepHoldWork());
  }

  MapTransferHttpServer maximum;
  for(int index=0;index<32;++index){auto m=city();m.sessionId=std::string(77,'s')+std::to_string(index);m.mapId=std::string(64,'m');m.signedManifestReceipt=std::string(64,'c');m.presentation.displayName=std::string(240,'"');m.payloadBytes=512*1024*1024;maximum.libraryMaps_.push_back(m);}
  const auto paged=maximum.mapLibraryJson(true);
  assert(paged.size()+8192 < 255*128); // Conservative maximal ordinary MSTS envelope.
  assert(paged.find("\"offset\":0,\"total\":32")!=std::string::npos);
  assert(maximum.mapLibraryJson(false).size()>paged.size());
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'test.cpp'
            path.write_text(fixture)
            binary = Path(directory) / 'test'
            subprocess.run([shutil.which('g++'), '-std=c++17', '-O2', '-fstack-usage', '-Wall', '-Wextra', '-Werror',
                            '-I'+str(ROOT/'lib/map_transfer'), '-I'+str(ROOT/'lib/device_transfer'),
                            '-c', str(path), '-o', str(Path(directory) / 'controller.o')], check=True)
            subprocess.run([shutil.which('g++'), '-std=c++17', str(Path(directory) / 'controller.o'),
                            str(ROOT/'lib/device_transfer/durable_operation.cpp'), '-o', str(binary)], check=True)
            # The device operation owner runs these on its small internal stack.
            names = ('executeLibraryTask', 'executeLibraryFileCheck', 'finishLibraryFileCheck',
                     'resumeLibraryContentsCheck', 'executeLibraryFallback')
            frames = {name: [] for name in names}
            for usage in Path(directory).glob('*.su'):
                for line in usage.read_text().splitlines():
                    if all(marker not in line for marker in ('$_', 'lambda', 'clE', 'Workspace', '.cold')):
                        for name in names:
                            if name in line:
                                frames[name].append(int(line.split('\t')[-2]))
            self.assertEqual([len(frames[name]) for name in names], [1] * len(names))
            self.assertLessEqual(frames['executeLibraryTask'][0], 2048)
            self.assertLessEqual(frames['executeLibraryFallback'][0], 2048)
            for nested in ('finishLibraryFileCheck', 'resumeLibraryContentsCheck'):
                self.assertLessEqual(frames['executeLibraryFileCheck'][0] + frames[nested][0], 2048)
            subprocess.run([str(binary)], check=True)


if __name__ == '__main__':
    unittest.main()
