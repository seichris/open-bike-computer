#pragma once

#include "map_activation_status.hpp"
#include "map_activation_workspace.hpp"
#include "map_root_state.hpp"
#include <array>
#include <cstddef>
#include <cstdint>
#include <dirent.h>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <sys/stat.h>
#include <vector>

#include "../maps/src/mapNearbyCoverage.hpp"

namespace map_transfer {

struct ManifestFile {
  std::string path;
  std::string publishPath;
  std::string sha256;
  uint64_t bytes = 0;
};

struct MapPresentationMetadata {
  std::string displayName;
  std::array<int32_t, 4> boundsE7 = {};
  bool hasBoundsE7 = false;
  std::vector<map_nearby_coverage::Block> nearbyCoverageBlocks;
};

struct MapPresentationRevision {
  uint64_t bytes = 0;
  int64_t modifiedSeconds = 0;
  uint64_t inode = 0;
  long modifiedNanos = 0;

  bool operator==(const MapPresentationRevision &other) const {
    return bytes == other.bytes && inode == other.inode &&
           modifiedSeconds == other.modifiedSeconds && modifiedNanos == other.modifiedNanos;
  }
};

struct MapManifest {
  uint32_t schemaVersion = 0;
  std::string mapId;
  std::string displayName;
  std::array<int32_t, 4> boundsE7 = {};
  bool hasBoundsE7 = false;
  std::vector<map_nearby_coverage::Block> nearbyCoverageBlocks;
  std::string renderer;
  uint32_t formatVersion = 0;
  uint32_t labelProfileVersion = 0;
  std::vector<std::string> labelLanguages;
  std::string internationalFallback;
  uint32_t buildingProfileVersion = 0;
  uint32_t topographyProfileVersion = 0;
  uint32_t buildingRecordCount = 0;
  uint32_t buildingProvenanceCounts[5] = {0, 0, 0, 0, 0};
  uint32_t poiProfileVersion = 0;
  uint32_t poiIndexProfileVersion = 0;
  std::vector<std::string> requestedFeatures;
  bool contoursIncluded = false;
  uint32_t poiRecordCount = 0;
  uint32_t poiCategoryCounts[5] = {0, 0, 0, 0, 0};
  uint32_t contourRecordCount = 0;
  uint32_t contourPointCount = 0;
  uint32_t contourMinorIntervalM = 0;
  uint32_t contourIndexIntervalM = 0;
  uint32_t contourNoDataMillionths = 0;
  std::string contourQualityMode;
  std::string topographySourcePolicySha256;
  std::string topographyIntermediateSha256;
  std::string topographyAttributionSha256;
  std::string minimumFirmwareVersion;
  std::vector<ManifestFile> files;
};

struct InstallStatus {
  bool ok = false;
  std::string code;
  std::string message;
};

struct ActivationProgress {
  uint8_t step = 1;
  uint8_t totalSteps = 5;
  uint64_t completed = 0;
  uint64_t total = 0;
};

using ActivationProgressCallback =
    std::function<void(const ActivationProgress &progress)>;

struct MapTargetMetadata {
  std::string renderer;
  uint32_t formatVersion = 0;
  uint32_t labelProfileVersion = 0;
  std::vector<std::string> labelLanguages;
  std::string internationalFallback;
  uint32_t buildingProfileVersion = 0;
  uint32_t poiProfileVersion = 0;
  uint32_t poiIndexProfileVersion = 0;
  uint32_t poiRecordCount = 0;
  bool contoursIncluded = false;
  std::string poiIndexSha256;
  uint32_t topographyProfileVersion = 0;
  std::string topographyQualityMode;
  uint32_t contourMinorIntervalM = 0;
  uint32_t contourIndexIntervalM = 0;
  uint32_t contourRecordCount = 0;
  uint32_t contourNoDataMillionths = 0;
  std::string topographySourcePolicySha256;
};

struct ActiveMapSelection {
  std::string mapId;
  std::string sessionId;
  std::string root;
  MapTargetMetadata target;
  std::string previousMapId;
  std::string previousSessionId;
  std::string previousRoot;
  MapTargetMetadata previousTarget;
  std::string previousManifestReceipt;
  std::string previousSignedManifestReceipt;
  std::string manifestReceipt;
  std::string signedManifestReceipt;
};

struct ReadyStreamMap {
  std::string operationID;
  std::string sessionId;
  std::string mapId;
  std::string root;
  std::string manifestReceipt;
  std::string signedManifestReceipt;
  uint32_t fileCount = 0;
  uint64_t payloadBytes = 0;
};

// A completed installation, independently of the current renderer selection.
// The bound keeps authenticated BLE inventory snapshots below the chunk limit.
constexpr size_t kMaximumLibraryMaps = 32;
struct InstalledMap {
  std::string sessionId, mapId, root, manifestReceipt, signedManifestReceipt;
  MapPresentationMetadata presentation;
  uint64_t payloadBytes = 0;
  // False only once a check found a missing, truncated or damaged payload file.
  bool available = true;
  // False until this boot has compared every payload file with the manifest.
  bool filesChecked = false;
  root_state::ContentsState contents = root_state::ContentsState::Settled;
  bool contains(int32_t latitudeE7, int32_t longitudeE7) const;
  // Everything but the file verdict, which is not part of the installation.
  bool sameInstallation(const InstalledMap &other) const;
};
uint64_t libraryPositionBlockKey(int32_t latitudeE7, int32_t longitudeE7);
const InstalledMap *coveringLibraryMap(const std::vector<InstalledMap> &maps,
    const std::string &currentRoot, int32_t latitudeE7, int32_t longitudeE7,
    const std::vector<std::string> &rejectedSessions = {});

class Sha256Hasher {
public:
  void update(const uint8_t *data, size_t len);
  std::string finalHex();

private:
  std::array<uint8_t, 64> block_ = {};
  size_t blockLen_ = 0;
  uint64_t totalLen_ = 0;
  uint32_t h_[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};

  void transform(const uint8_t *chunk);
};

// Own the bytes and hash between storage turns. No open descriptor survives
// a pause. The caller drops this state on a new operation or installation.
struct ManifestInput {
  std::string source, text, digest;
  MapPresentationRevision revision;
  Sha256Hasher sha;
  size_t read = 0;
};

enum class ActivationBeginResult {
  Started,
  AlreadyRunning,
  AlreadyInstalled,
  Busy,
};

struct MapActivationSnapshot {
  bool running = false;
  uint32_t sequence = 0;
  std::string status = "idle";
  std::string sessionId;
  std::string mapId;
  uint8_t step = 0;
  uint8_t totalSteps = 5;
  uint8_t progress = 0;
  std::string errorCode;
  std::string errorMessage;
  std::array<char, 64> ownerRecoveryCode{};
  std::array<char, 64> terminalCode{};
};

class MapActivationState {
public:
  ActivationBeginResult begin(const std::string &sessionId,
                              uint8_t totalSteps = 5,
                              uint32_t minimumSequence = 0);
  void updateProgress(const ActivationProgress &progress);
  void finish(ActivationStatus status, std::string mapId,
              std::string errorCode, std::string errorMessage);
  ActivationStatus status() const { return status_; }
  void rememberOwnerRecovery(const char *code) noexcept;
  bool acceptsUploads() const;
  bool runningFor(const std::string &sessionId) const {
    return state_.running && state_.sessionId == sessionId;
  }
  MapActivationSnapshot snapshot() const;
  std::string json(bool compact = false) const;
  const std::array<char, 64> &ownerRecoveryCode() const { return state_.ownerRecoveryCode; }
  const std::array<char, 64> &terminalCode() const { return state_.terminalCode; }

private:
  // state_.status always holds activationStatusName(status_).
  void setStatus(ActivationStatus status);
  MapActivationSnapshot state_;
  ActivationStatus status_ = ActivationStatus::Idle;
};

class MapTransferInstaller {
public:
  // Firmware passes Storage::mapStorageRoot(): removable SD only, never FFat.
  explicit MapTransferInstaller(std::string storageRoot);
  virtual ~MapTransferInstaller() = default;
  InstallStatus readReadyStreamMap(const std::string &sessionId,
                                   ReadyStreamMap &ready) const;
  InstallStatus readPreparedOperation(const std::string &sessionId,
                                      ReadyStreamMap &prepared) const;
  InstallStatus cancelOperationStaging(const std::string &sessionId,
                                       const std::string &operationID) const;
  InstallStatus finalizeOperation(const std::string &sessionId,
                                  const std::string &operationID) const;
  InstallStatus promotePreparedOperation(const std::string &sessionId,
                                         const std::string &operationID) const;
  void setOperationDeviceID(std::string device) { operationDeviceID_ = std::move(device); }
  using StorageProgressCallback = void (*)(void *);
  void setStorageProgressCallback(StorageProgressCallback callback, void *context) {
    storageProgressCallback_ = callback; storageProgressContext_ = context;
  }
  // The deepest and the outermost failed step of metadata writes since the
  // last clear. firstError is errno of the first step's failed call, or 0
  // when that step failed a check (a mismatch or invalid input) instead: a
  // successful call can leave errno set, e.g. mkdir's EEXIST. Diagnostics only.
  struct StorageWriteFailure {
    const char *first = nullptr;
    const char *last = nullptr;
    int firstError = 0;
  };
  StorageWriteFailure storageWriteFailure() const { return storageWriteFailure_; }
  void clearStorageWriteFailure() const { storageWriteFailure_ = {}; }

  InstallStatus validateManifestText(const std::string &manifestText,
                                     MapManifest &manifest) const;
  InstallStatus readStagedManifest(const std::string &sessionId,
                                   MapManifest &manifest) const;
  InstallStatus
  validateStagedMap(const std::string &sessionId, MapManifest &manifest,
                    const ActivationProgressCallback &onProgress = {}) const;
  InstallStatus
  prepareStagedArchive(const std::string &sessionId,
                       const ActivationProgressCallback &onProgress = {}) const;
  InstallStatus expectedStagedFile(const std::string &sessionId,
                                   const std::string &path,
                                   ManifestFile &file) const;
  bool stagedFileVerified(const std::string &sessionId,
                          const ManifestFile &file) const;
  bool markStagedFileVerified(const std::string &sessionId,
                              const ManifestFile &file) const;
  void clearStagedFileVerification(const std::string &sessionId,
                                   const ManifestFile &file) const;
  InstallStatus
  activateStagedMap(const std::string &sessionId, const MapManifest &manifest,
                    const ActivationProgressCallback &onProgress = {}) const;
  InstallStatus recoverInterruptedActivation() const;
  using ActivationRecoveryCallback = void (*)(void *, const char *);
  InstallStatus activateReadyStreamMap(
      const std::string &sessionId,
      const ActivationProgressCallback &onProgress = {},
      ActivationRecoveryCallback onRecovery = nullptr, void *recoveryContext = nullptr) const;
  InstallStatus recoverPendingStreamActivation(
      const ActivationProgressCallback &onProgress = {},
      ActivationRecoveryCallback onRecovery = nullptr, void *recoveryContext = nullptr) const;
  // A legacy root whose consumed marker failed after its pointer switch is
  // installed, not pending, as selected map and later as previous map.
  // Finishes that cleanup for both; never activates anything. A failure on
  // the previous map returns stream_settle_previous, ahead of the selected
  // map's stream_settle_cleanup: moving the pointer would push that root out.
  InstallStatus settleSelectionStreamMaps() const;
  bool hasInterruptedActivation() const;
  bool hasPendingSelectionActivation(const ActiveMapSelection &selection) const;
  InstallStatus readActiveMap(ActiveMapSelection &selection) const;
  // Signed streams persist their manifest receipt in the active pointer.
  // Legacy archives predate that pointer field, so use the bounded canonical
  // receipt that activation persisted after verifying their manifest.
  InstallStatus readActiveMapContentReceipt(ActiveMapSelection &selection,
                                            std::string &receipt) const;
  InstallStatus readActiveManifest(MapManifest &manifest) const;
  InstallStatus readActiveMapPresentation(
      ActiveMapSelection &selection,
      MapPresentationMetadata &presentation) const;
  bool readActiveMapPresentationRevision(
      const ActiveMapSelection &selection,
      MapPresentationRevision &revision) const;
  InstallStatus readActiveMapId(std::string &mapId) const;
  // Card readers that can pause before the next read and resume later.
  using InventoryYield = std::function<bool()>;
private:
  struct ManifestSummary {
    bool languagesValid = false, featuresValid = false, hasTopography = false;
    std::string layers, contours, pois;
  };
  struct FileCounts {
    uint32_t fonts = 0, indexes = 0, legacy = 0;
  };
  // No descriptor, pointers into the filesystem or borrowed JSON survive a
  // pause. These allocations live with the inventory operation and are freed
  // when the operation is invalidated or parked for a transfer.
  struct MetadataRead : ManifestInput {
    size_t scan = 0, start = 0, fileCount = 0, batch = 0;
    int depth = 0;
    bool quoted = false, escaped = false, stream = false;
    std::vector<uint32_t> boundaries;
    std::string envelope;
    MapManifest parsed;
    ManifestSummary fields;
    FileCounts counts;
  };
  struct MetadataCursor {
    std::unique_ptr<MetadataRead, ActivationWorkspaceDeleter> pending;
  };

public:
  // Lists the completed maps. A directory whose metadata is already in `known`
  // (this boot's list, or the saved index after a restart) costs no further
  // reads; any other one has its metadata read. So the list is a hint about
  // the card: resumeInstalledMapCheck() re-reads every map afterwards, and
  // selection and removal always re-read the map they act on.
  struct LibraryScan {
    MetadataCursor metadata;
    // One read-only directory cursor, closed before a map root can change.
    std::unique_ptr<DIR, int (*)(DIR *)> directory{nullptr, ::closedir};
    bool opened = false;
    std::vector<InstalledMap> known;
    std::vector<InstalledMap> maps;
    std::string pendingSession;
    MapManifest manifest;
  };
  InstallStatus resumeMapLibrary(LibraryScan &scan, const InventoryYield &shouldYield) const;
  InstallStatus readMapLibrary(std::vector<InstalledMap> &maps,
                              std::vector<InstalledMap> known = {}) const;
  // Re-reads one listed map and compares its payload files with its manifest.
  // An error other than library_deferred means it is no installed map.
  struct LibraryFileCheck {
    MetadataCursor metadata;
    std::string sessionId;
    bool opened = false;
    InstalledMap map;
    MapManifest manifest;
    size_t nextFile = 0;
  };
  InstallStatus resumeInstalledMapCheck(LibraryFileCheck &check,
                                        const InventoryYield &shouldYield) const;
  // Reads every payload byte of one installed map against its manifest and
  // settles the map's contents marker: library_contents_proven removes it,
  // library_contents_damaged makes it say so. Any other result is no verdict.
  struct ContentsCheck {
    MetadataCursor metadata;
    std::string sessionId;
    // Frees the file list. The files read so far stay proven for this receipt.
    void park();
    bool opened = false;
    std::string root, receipt, confirmingReceipt;
    // What the check needs of the manifest, in two blocks instead of several
    // small strings per file: it lives for minutes beside a map that is drawn.
    struct File { uint32_t text; uint64_t bytes; };
    std::vector<File> files;
    std::string text; // Per file: relative path, NUL, SHA-256 in hex, NUL.
    size_t nextFile = 0;
    // The position inside nextFile, so that a large file needs no long slice.
    uint64_t offset = 0;
    Sha256Hasher sha;
    // A file that differs is read a second time before it counts as damaged.
    bool secondRead = false;
  };
  InstallStatus resumeContentsCheck(ContentsCheck &check,
                                    const InventoryYield &shouldYield) const;
  root_state::ContentsState contentsState(const std::string &root) const;
  bool readLibraryIndex(std::vector<InstalledMap> &maps) const;
  bool writeLibraryIndex(const std::vector<InstalledMap> &maps) const;
  // One installed map with all its payload files present.
  InstallStatus readInstalledMap(const std::string &sessionId, InstalledMap &map) const;
  bool mapRootHasBlock(const std::string &root, int32_t latitudeE7, int32_t longitudeE7) const;
  bool installedMapCovers(const InstalledMap &map, int32_t latitudeE7, int32_t longitudeE7) const;
  // Moves the pointer after the cheap checks: identity, receipts, markers and
  // file sizes. The contents are owed to resumeContentsCheck() from then on,
  // unless this boot has proven them. Only without an intact map to go back to
  // are they read here, before the pointer moves.
  // On success, return the verified pointer for renderer handoff, including
  // a retry that finds the target already selected.
  InstallStatus selectInstalledMap(const std::string &sessionId,
                                   const std::string &receipt,
                                   bool contentsProven = false,
                                   ActiveMapSelection *selected = nullptr) const;
  // Leaves the selected map after its contents turned out damaged. The map
  // before it is selected again if its files are complete and not known to be
  // damaged; otherwise library_no_fallback, and the selection stays. `shown` is
  // what the pointer names afterwards.
  InstallStatus leaveDamagedMap(const std::string &sessionId,
                                ActiveMapSelection &shown) const;
  // A map kept for recovery is released only while the selection is proven:
  // shownRoot names the map the renderer shows without errors, or is empty.
  InstallStatus removeInstalledMap(const std::string &sessionId,
                                   const std::string &receipt,
                                   const std::string &shownRoot = std::string()) const;
  bool automaticMapSelection() const;
  bool setAutomaticMapSelection(bool enabled) const;
  // A manual Use journals its exact target before the canonical pointer moves.
  // Reconciliation pins manual selection only when that pointer survived
  // (renderer rollback/recovery included); otherwise the journal is dropped and
  // the previous automatic/manual policy remains untouched.
  bool writeManualSelectionIntent(const std::string &sessionId,
                                  const std::string &root,
                                  const std::string &receipt) const;
  bool manualSelectionIntentPending() const;
  bool discardManualSelectionIntent() const;
  InstallStatus reconcileManualSelectionIntent() const;
  InstallStatus rollbackActiveMap(const std::string &sessionId) const;
  InstallStatus discardIncompleteStreamMap(
      const std::string &sessionId) const;
  InstallStatus discardUnselectedStreamMap(
      const std::string &sessionId) const;
  // For a root discard refuses as selected or rollback: keeps the completed
  // version a failed reactivation reused, without deleting anything. Fails
  // when the root holds no completed version.
  InstallStatus keepSelectedStreamMap(const std::string &sessionId) const;
  InstallStatus discardAllUnselectedStreamMaps() const;
  bool pruneStagingSessions(const std::string &keepSessionId) const;
  bool pruneObsoleteInstalledMaps(
      const std::string &keepInstallingSessionId = "",
      InventoryYield shouldYield = nullptr) const;
  bool markPendingArchiveActivation(const std::string &sessionId) const;
  bool readPendingArchiveActivation(std::string &sessionId) const;
  bool clearPendingArchiveActivation() const;
  bool discardStagedSession(const std::string &sessionId) const;
  // Ready selection can hash FMB bytes during validation. Other callers verify separately.
  enum class BlockDigest { Separate, DuringValidation };
  InstallStatus validateLabelContracts(const std::string &root,
                                       const MapManifest &manifest,
                                       bool useManifestPaths,
                                       const ActivationProgressCallback &onProgress = {},
                                       BlockDigest blockDigest = BlockDigest::Separate) const;

  std::string stagingRoot(const std::string &sessionId) const;
  std::string stagedArchivePath(const std::string &sessionId) const;

  struct PresentationCursor {
    std::unique_ptr<ManifestInput, ActivationWorkspaceDeleter> primary, backup;
  };
  InstallStatus resumeActiveMapPresentation(
      const ActiveMapSelection &selection, MapPresentationMetadata &presentation,
      PresentationCursor &cursor, const InventoryYield &shouldYield) const;

protected:
  virtual bool recoveryMemoryAvailable() const;
  virtual int statStoragePath(const char *path, struct stat *info) const;
  virtual int renameStoragePath(const char *from, const char *to) const;
  // Exact mutation boundary seam for crash qualification. Production is a
  // no-op; host faults can interrupt before or after the real IO operation.
  virtual void storageMutationBoundary(const char *operation,
                                       const std::string &path,
                                       bool after) const {
    (void)operation; (void)path; (void)after;
  }
  virtual bool writeTextFileAtomic(const std::string &path,
                                   const std::string &text) const;

private:
  // These phases run on the fixed internal owner stack. Keep the selection
  // locals out of recovery and unwind pending resolution before activation.
  __attribute__((noinline)) InstallStatus recoverStreamSelection() const;
  __attribute__((noinline)) InstallStatus selectReadyStreamMap(
      const std::string &sessionId, const ActivationProgressCallback &onProgress,
      bool &needsSelectionRecovery) const;
  __attribute__((noinline)) InstallStatus resolvePendingStreamActivation(
      std::string &sessionId) const;
  __attribute__((noinline)) InstallStatus recoverActiveSelection() const;
  __attribute__((noinline)) InstallStatus recoverTerminalSelection() const;
  __attribute__((noinline)) InstallStatus dispatchActivationRecovery(const std::string &transaction) const;
  bool journalNeedsOwner(const std::string &transaction) const;
  bool journalVersionsNeedOwner() const;
  bool quarantineTransaction(const std::string &path, const std::string &bytes,
                             const std::string &operationID) const;
  bool preparationBlocksActivation(const ReadyStreamMap &ready) const;
  InstallStatus readStreamMapMetadata(const std::string &sessionId,
                                      ReadyStreamMap &ready, bool prepared,
                                      std::string *validatedMarker = nullptr,
                                      const std::string *observedDigest = nullptr) const;
  InstallStatus resumeManifestInput(const std::string &path, ManifestInput &cursor,
                                    const InventoryYield &shouldYield,
                                    bool retainText = true) const;
  std::string storageRoot_;
  std::string operationDeviceID_;
  StorageProgressCallback storageProgressCallback_ = nullptr;
  void *storageProgressContext_ = nullptr;
  mutable StorageWriteFailure storageWriteFailure_;
  void noteStorageWriteFailure(const char *step, int error) const;

  // Share error-result construction across the many validation exits. Owning
  // parameters move into the result rather than allocating a second copy.
  __attribute__((noinline)) InstallStatus fail(const char *code,
                                              std::string message) const;
  __attribute__((noinline)) InstallStatus fail(const char *code,
                                              const char *message) const;
  bool safeId(const std::string &value) const;
  bool safeMapId(const std::string &value) const;
  bool safeActiveRoot(const std::string &value) const;
  bool safeRelativePath(const std::string &path) const;
  bool mkdirs(const std::string &path) const;
  bool copyFile(const std::string &from, const std::string &to) const;
  bool copyTree(const std::string &from, const std::string &to) const;
  bool movePath(const std::string &from, const std::string &to) const;
  bool removeTree(const std::string &path) const;

  std::string verificationPath(const std::string &sessionId,
                               const ManifestFile &file) const;
  bool publishStagedFiles(const std::string &sessionId,
                          const MapManifest &manifest,
                          const std::string &destinationRoot,
                          const ActivationProgressCallback &onProgress) const;
  bool publishInstalledMetadata(const std::string &sessionId,
                                const MapManifest &manifest,
                                const std::string &destinationRoot) const;
  std::string manifestReceipt(const MapManifest &manifest) const;
  InstallStatus readInstalledManifest(const std::string &root,
                                      MapManifest &manifest,
                                      const std::string *expectedReceipt = nullptr,
                                      const ReadyStreamMap *observed = nullptr) const;
  __attribute__((noinline)) bool streamPayloadMatches(
      const std::string &root, const MapManifest &manifest,
      const ActivationProgressCallback &onProgress = {}) const;
  InstallStatus appendManifestFiles(const std::string &text, MapManifest &manifest,
                                    FileCounts &counts) const;
  InstallStatus readManifestFields(const std::string &text, MapManifest &manifest,
                                   ManifestSummary &fields) const;
  InstallStatus finishManifest(const std::string &text, MapManifest &manifest,
                               const ManifestSummary &fields, const FileCounts &counts) const;
  InstallStatus resumeManifestRead(const std::string &path, MetadataRead &cursor,
                                   const InventoryYield &shouldYield) const;
  InstallStatus readInstalledMapMetadata(const std::string &sessionId,
                                         InstalledMap &map, MapManifest &manifest,
                                         MetadataCursor *progress = nullptr,
                                         const InventoryYield &shouldYield = {}) const;
  bool finishInstalledMapAvailability(InstalledMap &map, const MapManifest &manifest,
                                      size_t &nextFile, const InventoryYield &shouldYield) const;
  __attribute__((noinline)) InstallStatus openContentsCheck(ContentsCheck &check,
      const InventoryYield &shouldYield = {}) const;
  enum class FileContents { Deferred, Match, Differs };
  FileContents readFileContents(ContentsCheck &check, const InventoryYield &shouldYield) const;
  bool writeContentsMarker(const std::string &root, const char *text) const;
  bool clearContentsMarker(const std::string &root) const;
  __attribute__((noinline)) InstallStatus recordContentsCheck(
      const InstalledMap &map, bool contentsProven) const;
  bool canReturnTo(const ActiveMapSelection &selection) const;
  __attribute__((noinline)) InstallStatus readSelectionTarget(
      const std::string &sessionId, InstalledMap &map, MapTargetMetadata &target) const;
  __attribute__((noinline)) InstallStatus switchToInstalledMap(
      const InstalledMap &map, MapTargetMetadata &&target,
      ActiveMapSelection &selection) const;
  InstallStatus readCompleteMap(const std::string &sessionId, InstalledMap &map,
                                MapManifest &manifest) const;
  bool installedMapReceiptMatches(const std::string &root,
                                  const MapManifest &manifest) const;
  bool installedMapContentsMatch(const std::string &root,
                                 const MapManifest &manifest) const;
  __attribute__((noinline)) bool writeActiveMap(const ActiveMapSelection &selection) const;
  __attribute__((noinline)) bool writeCanonicalActiveMap(
      const ActiveMapSelection &selection, const std::string &anchorStamp) const;
  __attribute__((noinline)) bool clearActiveMapSelection() const;
  InstallStatus parseActiveMapText(const std::string &text, ActiveMapSelection &selection) const;
  __attribute__((noinline)) bool persistPredecessorAnchor(
      const ActiveMapSelection &incoming, std::string &anchorStamp) const;
  struct AnchorSlots;
  struct AnchorEvaluation;
  __attribute__((noinline)) bool readAnchorSlots(AnchorSlots &slots) const;
  __attribute__((noinline)) bool writeSelectionAnchor(
      unsigned slot, uint64_t sequence, const std::string &sessionId,
      const std::string &selection) const;
  // Rewrites the recovery records without this kept map, so that its files can
  // go. The selected map stays selected and the other kept maps stay kept.
  __attribute__((noinline)) InstallStatus releaseRetainedMap(const std::string &root) const;
  __attribute__((noinline)) void evaluateSelectionAnchors(AnchorEvaluation &eval) const;
  __attribute__((noinline)) InstallStatus commitSelectionAnchor(
      const std::string &selectedText) const;
  InstallStatus recoverSelectionAnchor() const;
  bool selectionAnchorProtectsRoot(const std::string &root) const;
  enum class ReadFailureKind : uint8_t {
    ActivePointer,
    ActiveRoot,
    RollbackRoot,
    ActiveBackup,
    AnchorTarget,
    TransactionNewPayload,
  };
  __attribute__((noinline)) bool noteSustainedReadFailure(
      ReadFailureKind kind, const std::string &target, int errorNumber) const;
  __attribute__((noinline)) void clearSustainedReadFailure(
      ReadFailureKind kind, const std::string &target) const;
  __attribute__((noinline)) void clearRootRecoveryFailures() const;
  __attribute__((noinline)) bool isSustainedReadFailure(
      ReadFailureKind kind, const std::string &target) const;
  __attribute__((noinline)) bool moveToQuarantine(
      const std::string &path, const std::string &prefix) const;
  __attribute__((noinline)) bool quarantineUnreadableFileByRename(
      const std::string &path) const;
  __attribute__((noinline)) bool quarantineUnreadableBytes(
      const std::string &path, const std::string &bytes) const;
  __attribute__((noinline)) bool quarantineUnreadableStreamRoot(
      const std::string &sessionId) const;
  __attribute__((noinline)) bool hasQuarantinedActivePointer() const;
  // Whether recovery could restore this selection with its predecessor. Sizes
  // skips reading the payload and rejects only maps that are known to be
  // damaged. Recovery itself always reads the contents.
  enum class AnchorPayload { Contents, Sizes };
  enum class TextRead : uint8_t { Complete, Missing, Oversized, Error };
  enum class PathProbe : uint8_t { Present, Missing, WrongType, IoError };
  enum class MarkerProbe : uint8_t { Present, Missing, IoError };
  enum class RootCheck : uint8_t { Ready, MissingOrInvalid, IoError };
  enum class FileHash : uint8_t { Ok, Missing, IoError };
  __attribute__((noinline)) RootCheck checkAnchorSelection(
      const ActiveMapSelection &selection,
      AnchorPayload payload = AnchorPayload::Contents,
      std::string *failedRoot = nullptr) const;
  __attribute__((noinline)) bool anchorSelectionVerified(
      const ActiveMapSelection &selection,
      AnchorPayload payload = AnchorPayload::Contents) const;
  RootCheck checkStreamPayload(
      const std::string &root, const MapManifest &manifest,
      const ActivationProgressCallback &onProgress = {},
      BlockDigest blockDigest = BlockDigest::Separate) const;
  RootCheck checkInstalledMapReceipt(const std::string &root,
                                     const MapManifest &manifest,
                                     bool verifyInstalledManifest = true) const;
  RootCheck checkInstalledMapContents(const std::string &root,
                                      const MapManifest &manifest,
                                      bool verifyInstalledManifest = true) const;
  RootCheck checkActiveRoot(const std::string &root,
                            const std::string *observedDigest = nullptr) const;
  __attribute__((noinline)) RootCheck checkRecoveryPredecessor(
      const std::string &root, const std::string &mapId,
      const std::string &receipt, const std::string &signedReceipt,
      bool &persistentReadError, bool allowSustainedRollback = true) const;
  RootCheck checkRollbackRoot(const std::string &root, const std::string &mapId,
                              const std::string &manifestReceipt,
                              const std::string &signedManifestReceipt) const;
  __attribute__((noinline)) RootCheck checkBackupSelection(
      const ActiveMapSelection &candidate, bool requireFullStreamPayload) const;
  __attribute__((noinline)) InstallStatus restoreActiveMapBackup(
      const std::string &activePath, const std::string &activeBackup,
      const std::string &backup) const;
  __attribute__((noinline)) InstallStatus
  recoverStreamActivationTransaction(const std::string &transaction) const;
  __attribute__((noinline)) InstallStatus recoverLegacyActivationTransaction(
      const std::string &transaction) const;
  bool clearPendingStreamActivation(const std::string &sessionId) const;
  bool markStreamActivationConsumed(const ReadyStreamMap &ready) const;
  bool restoreRetainedLibraryVersion(const std::string &sessionId) const;
  bool rollbackRootMatches(const std::string &root, const std::string &mapId,
                           const std::string &manifestReceipt,
                           const std::string &signedManifestReceipt) const;
  bool activeRootExists(const std::string &root) const;
  bool fileExists(const std::string &path) const;
  // A root's lifecycle markers on this card, read through fileExists.
  struct RegularFileCheck {
    const MapTransferInstaller *installer;
    bool operator()(const std::string &path) const { return installer->fileExists(path); }
  };
  root_state::Markers<RegularFileCheck> rootMarkers(const std::string &root) const {
    return root_state::Markers<RegularFileCheck>(RegularFileCheck{this}, root);
  }
  bool rootMarkerPresent(const std::string &root, root_state::Marker marker) const {
    return root_state::present(RegularFileCheck{this}, root, marker);
  }
  bool dirExists(const std::string &path) const;
  bool fileSize(const std::string &path, uint64_t &size) const;
  PathProbe probePath(const std::string &path, bool wantDir,
                      struct stat *out = nullptr) const;
  MarkerProbe probeMarker(const std::string &root,
                          root_state::Marker marker) const;
  bool selectionFileMissing(const std::string &path) const;
  TextRead readBoundedText(const std::string &path, std::string &text,
                           size_t maxBytes) const;
  enum class HashSource { Metadata, Payload };
  FileHash hashFileSha256(const std::string &path, std::string &hex,
                          HashSource source) const;
  bool fileSha256Hex(const std::string &path, std::string &hex,
                     HashSource source) const;
  bool writeTextFile(const std::string &path, const std::string &text) const;
  bool readTextFile(const std::string &path, std::string &text,
                    size_t maxBytes) const;
};

std::string sha256Hex(const uint8_t *data, size_t len);

} // namespace map_transfer
