#pragma once

#include "map_stream_parser.hpp"
#include "map_stream_write_buffer.hpp"

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>

namespace map_renderer_format {
class StreamValidator;
}

namespace map_transfer {

enum class MapStreamInstallState {
  Idle,
  Receiving,
  Paused,
  Finalizing,
  Prepared,
  Ready,
  Failed,
};

const char *mapStreamInstallStateCode(MapStreamInstallState state);

struct MapStreamCheckpointPolicy {
  uint64_t maximumReworkBytes = 8ULL * 1024ULL * 1024ULL;
  uint64_t maximumReworkMilliseconds = 15000;
};

// The transport owner's share of an upload's time split.
struct MapStreamTransportTimings {
  uint64_t streamMilliseconds = 0;
  uint64_t networkWaitMilliseconds = 0;
  uint64_t longestNetworkWaitMilliseconds = 0;
  uint64_t networkReads = 0;
  uint64_t decryptMilliseconds = 0;
  // Everything after decryption, including the installer's own timings.
  uint64_t feedMilliseconds = 0;
};

struct MapStreamInstallSnapshot {
  MapStreamInstallState state = MapStreamInstallState::Idle;
  uint32_t sequence = 0;
  std::string sessionId;
  std::string mapId;
  std::string manifestReceipt;
  std::string signedManifestReceipt;
  uint64_t receivedPayloadBytes = 0;
  uint64_t totalPayloadBytes = 0;
  uint64_t completedPayloadBytes = 0;
  uint64_t bytesWritten = 0;
  uint64_t bytesSkipped = 0;
  MapStreamTransportTimings transport;
  uint64_t validationMilliseconds = 0;
  uint64_t sdWriteMilliseconds = 0;
  uint32_t sdWrites = 0;
  uint32_t writeBufferBytes = 0;
  uint64_t fileCommitMilliseconds = 0;
  uint32_t committedFiles = 0; // By this upload, without resumed ones.
  uint64_t checkpointMilliseconds = 0;
  uint64_t finalizationMilliseconds = 0;
  uint32_t completedFiles = 0;
  uint32_t totalFiles = 0;
  uint32_t durableFilePrefix = 0;
  uint8_t currentStep = 1;
  uint8_t finalizationCompleted = 0;
  uint8_t finalizationTotal = 6;
  std::string errorCode;
  std::string errorMessage;

  // SHA-256, manifest parsing, copies and, on a resume, reading back installed
  // files: what feeding the parser took beyond the separately timed steps.
  uint64_t hashMilliseconds() const;
  uint8_t step() const;
  uint8_t totalSteps() const;
  uint8_t progress() const;
  std::string json(bool compact = false) const;
};

enum class MapStreamRecoveryResult { None, Found, Ambiguous, Invalid };

// skipReady drops a Ready root the caller knows is not pending, such as the
// selected map whose consumed marker failed. Other states are never skipped.
MapStreamRecoveryResult
readRecoverableMapStreamInstall(
    const std::string &storageRoot, MapStreamInstallSnapshot &snapshot,
    const std::function<bool(const MapStreamInstallSnapshot &)> &skipReady = {});

using MapStreamNowCallback = std::function<uint64_t()>;
using MapStreamFreeSpaceProbe = std::function<std::optional<uint64_t>()>;
using MapStreamStatusCallback =
    std::function<void(const MapStreamInstallSnapshot &)>;

struct MapStreamDirectoryEntry {
  std::string name;
  bool directory = false;
};

// Filesystem boundary for stream installation. The production implementation
// uses the ESP-IDF/POSIX VFS, while host tests can fail individual write,
// flush, close, rename, directory-sync, and metadata operations at exact crash
// boundaries.
class MapStreamStorage {
public:
  virtual ~MapStreamStorage() = default;
  virtual bool createDirectories(const std::string &path) = 0;
  virtual bool removeTree(const std::string &path) = 0;
  virtual bool regularFileSize(const std::string &path, uint64_t &bytes) = 0;
  virtual bool readText(const std::string &path, std::string &value,
                        size_t maximumBytes) = 0;
  virtual bool forEachDirectoryEntry(
      const std::string &path,
      const std::function<bool(const MapStreamDirectoryEntry &)> &callback) = 0;
  virtual int openWrite(const std::string &path) = 0;
  virtual int openRead(const std::string &path) = 0;
  virtual bool read(int descriptor, uint8_t *data, size_t size) = 0;
  virtual bool write(int descriptor, const uint8_t *data, size_t size) = 0;
  virtual bool syncFile(int descriptor) = 0;
  virtual bool closeFile(int descriptor) = 0;
  virtual bool renamePath(const std::string &from, const std::string &to) = 0;
  virtual bool syncDirectory(const std::string &path) = 0;
};

std::shared_ptr<MapStreamStorage> makeDefaultMapStreamStorage();

// Consumes an authenticated map stream directly into an inactive installed-map
// root. Final files are written once through `.part`, checkpoints are one
// atomic compact journal, and the active-map pointer is never touched here.
class MapStreamInstallSession final : public MapStreamConsumer {
public:
  MapStreamInstallSession(std::string storageRoot, std::string sessionId,
                          MapStreamCheckpointPolicy checkpointPolicy = {},
                          MapStreamNowCallback now = {},
                          std::shared_ptr<MapStreamStorage> storage = {},
                          MapStreamStatusCallback onStatus = {},
                          std::string operationID = {});
  ~MapStreamInstallSession() override;
  void setFreeSpaceProbe(MapStreamFreeSpaceProbe probe) { freeSpaceProbe_ = std::move(probe); }
  // Set before the manifest. 0 writes every received slice directly.
  void setMaximumWriteBufferBytes(size_t bytes) { maximumWriteBufferBytes_ = bytes; }
  void setWriteMemoryLoan(const MapStreamWriteMemoryLoan &loan) { writeMemoryLoan_ = loan; }

  bool onManifest(const VerifiedMapStreamManifest &manifest,
                  std::string_view canonicalManifest) override;
  MapStreamFileAction onFileBegin(const MapStreamFileView &file,
                                  size_t index) override;
  bool onFileData(const MapStreamFileView &file, const uint8_t *data,
                  size_t size) override;
  bool onFileEnd(const MapStreamFileView &file, size_t index) override;
  bool onComplete(const VerifiedMapStreamManifest &manifest) override;
  void onAbort(MapStreamParserError error) override;

  const MapStreamInstallSnapshot &snapshot() const;
  // Lets the transport owner add its share of the time split.
  void setTransportTimings(const MapStreamTransportTimings &timings) { status_.transport = timings; }
  std::string inactiveRoot() const;
  std::string inactiveRootRelative() const;

private:
  std::string storageRoot_;
  std::string sessionId_;
  std::string operationID_;
  MapStreamCheckpointPolicy checkpointPolicy_;
  MapStreamNowCallback now_;
  std::shared_ptr<MapStreamStorage> storage_;
  MapStreamStatusCallback onStatus_;
  MapStreamFreeSpaceProbe freeSpaceProbe_;
  MapStreamInstallSnapshot status_;
  std::string_view canonicalManifest_;
  int currentFd_ = -1;
  int currentFile_ = -1;
  size_t nextFileIndex_ = 0;
  std::string currentPartPath_;
  bool currentSkipped_ = false;
  // Last directory created for this upload; files arrive grouped by folder.
  std::string preparedDirectory_;
  size_t maximumWriteBufferBytes_ = kMapStreamWriteBufferBytes;
  MapStreamWriteMemoryLoan writeMemoryLoan_;
  MapStreamWriteBuffer writeBuffer_;
  std::unique_ptr<map_renderer_format::StreamValidator> currentMapValidator_;
  uint64_t bytesAtCheckpoint_ = 0;
  uint64_t checkpointAtMilliseconds_ = 0;
  uint32_t checkpointSequence_ = 0;

  bool fail(const std::string &code, const std::string &message);
  bool safeId(const std::string &value) const;
  bool prepareRoot(const VerifiedMapStreamManifest &manifest,
                   std::string_view canonicalManifest);
  bool loadMatchingCheckpoint(const VerifiedMapStreamManifest &manifest,
                              std::string_view canonicalManifest);
  bool validateDurablePrefix(const VerifiedMapStreamManifest &manifest,
                             std::string_view canonicalManifest);
  void advanceFinalization();
  void publishStatus() const;
  bool writeCheckpoint(bool force);
  bool writeFinalMetadata(const VerifiedMapStreamManifest &manifest);
  bool removeStalePartFiles(const std::string &path);
  void closeCurrentFile(bool removePart);
  bool writePayload(const uint8_t *data, size_t size);
  bool flushPayload();
};

} // namespace map_transfer
