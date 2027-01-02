#include "../../lib/map_transfer/map_stream_format.hpp"
#include "../../lib/map_transfer/map_stream_install.hpp"
#include "../../lib/map_transfer/map_stream_receiver.hpp"
#include "../../lib/device_transfer/commit_boundary_policy.hpp"
#include "../../lib/map_transfer/map_transfer.hpp"
#include "../../lib/map_transfer/map_operation_journal.hpp"

#include <algorithm>
#include <array>
#include <cassert>
#include <cstdlib>
#include <fstream>
#include <chrono>
#include <filesystem>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

using map_transfer::ActiveMapSelection;
using map_transfer::MapStreamCheckpointPolicy;
using map_transfer::MapStreamFileAction;
using map_transfer::MapStreamFileView;
using map_transfer::MapStreamHeader;
using map_transfer::MapStreamInstallSession;
using map_transfer::MapStreamInstallSnapshot;
using map_transfer::MapStreamInstallState;
using map_transfer::MapStreamRecoveryResult;
using map_transfer::MapStreamReceiver;
using map_transfer::MapStreamStorage;
using map_transfer::MapTransferInstaller;
using map_transfer::ParsedMapStreamManifest;
using map_transfer::VerifiedMapStreamManifest;

namespace {

enum class FaultOperation {
  None,
  Write,
  SyncFile,
  CloseFile,
  Rename,
  Remove,
  SyncDirectory
};

class FaultInjectingStorage final : public MapStreamStorage {
public:
  FaultInjectingStorage(FaultOperation operation, std::string pathNeedle)
      : delegate_(map_transfer::makeDefaultMapStreamStorage()),
        operation_(operation), pathNeedle_(std::move(pathNeedle)) {}

  bool createDirectories(const std::string &path) override {
    createdDirectories.push_back(path);
    return delegate_->createDirectories(path);
  }
  bool removeTree(const std::string &path) override {
    if (fail(FaultOperation::Remove, path))
      return false;
    return delegate_->removeTree(path);
  }
  bool regularFileSize(const std::string &path, uint64_t &bytes) override {
    return delegate_->regularFileSize(path, bytes);
  }
  bool readText(const std::string &path, std::string &value,
                size_t maximumBytes) override {
    return delegate_->readText(path, value, maximumBytes);
  }
  bool forEachDirectoryEntry(
      const std::string &path,
      const std::function<bool(
          const map_transfer::MapStreamDirectoryEntry &)> &callback) override {
    return delegate_->forEachDirectoryEntry(path, callback);
  }
  int openWrite(const std::string &path) override {
    const int descriptor = delegate_->openWrite(path);
    if (descriptor >= 0)
      paths_[descriptor] = path;
    return descriptor;
  }
  int openRead(const std::string &path) override {
    return delegate_->openRead(path);
  }
  bool read(int descriptor, uint8_t *data, size_t size) override {
    return delegate_->read(descriptor, data, size);
  }
  bool write(int descriptor, const uint8_t *data, size_t size) override {
    if (fail(FaultOperation::Write, pathFor(descriptor)))
      return false;
    writes.push_back({pathFor(descriptor), size});
    return delegate_->write(descriptor, data, size);
  }
  bool syncFile(int descriptor) override {
    if (fail(FaultOperation::SyncFile, pathFor(descriptor)))
      return false;
    return delegate_->syncFile(descriptor);
  }
  bool closeFile(int descriptor) override {
    const std::string path = pathFor(descriptor);
    const bool closed = delegate_->closeFile(descriptor);
    paths_.erase(descriptor);
    return fail(FaultOperation::CloseFile, path) ? false : closed;
  }
  bool renamePath(const std::string &from, const std::string &to) override {
    if (fail(FaultOperation::Rename, to))
      return false;
    const bool renamed = delegate_->renamePath(from, to);
    if (renamed)
      lastRenamedPath_ = to;
    return renamed;
  }
  bool syncDirectory(const std::string &path) override {
    if (fail(FaultOperation::SyncDirectory,
             lastRenamedPath_.empty() ? path : lastRenamedPath_))
      return false;
    return delegate_->syncDirectory(path);
  }

  bool fired() const { return fired_; }
  std::vector<std::pair<std::string, size_t>> writes;
  std::vector<std::string> createdDirectories;

private:
  std::shared_ptr<MapStreamStorage> delegate_;
  FaultOperation operation_;
  std::string pathNeedle_;
  std::unordered_map<int, std::string> paths_;
  std::string lastRenamedPath_;
  bool fired_ = false;

  std::string pathFor(int descriptor) const {
    const auto found = paths_.find(descriptor);
    return found == paths_.end() ? std::string() : found->second;
  }
  bool fail(FaultOperation operation, const std::string &path) {
    if (fired_ || operation_ != operation || path.size() < pathNeedle_.size() ||
        path.compare(path.size() - pathNeedle_.size(), pathNeedle_.size(),
                     pathNeedle_) != 0) {
      return false;
    }
    fired_ = true;
    return true;
  }
};

class ActiveWriteFailingInstaller final : public MapTransferInstaller {
public:
  using MapTransferInstaller::MapTransferInstaller;

protected:
  bool writeTextFileAtomic(const std::string &path,
                           const std::string &text) const override {
    if (path.size() >= 24 &&
        path.compare(path.size() - 24, 24, "/VECTMAP/active-map.json") == 0) {
      return false;
    }
    return MapTransferInstaller::writeTextFileAtomic(path, text);
  }
};

class ActiveWriteCorruptingInstaller final : public MapTransferInstaller {
public:
  using MapTransferInstaller::MapTransferInstaller;

protected:
  bool writeTextFileAtomic(const std::string &path,
                           const std::string &text) const override {
    if (!MapTransferInstaller::writeTextFileAtomic(path, text))
      return false;
    if (!corrupted_ && path.size() >= 24 &&
        path.compare(path.size() - 24, 24, "/VECTMAP/active-map.json") == 0) {
      corrupted_ = true;
      std::ofstream output(path, std::ios::binary | std::ios::trunc);
      output << "{not-json}\n";
      output.close();
      assert(output.good());
    }
    return true;
  }

private:
  mutable bool corrupted_ = false;
};

// Refuses the consumed-marker write of the named roots, as a failing card
// would, so the selection settle cannot finish their cleanup.
class ConsumedMarkerFailingInstaller final : public MapTransferInstaller {
public:
  using MapTransferInstaller::MapTransferInstaller;
  std::vector<std::string> failingSessions;

protected:
  bool writeTextFileAtomic(const std::string &path,
                           const std::string &text) const override {
    for (const auto &session : failingSessions) {
      const std::string marker = "/VECTMAP/.maps/" + session + "/.activation-consumed";
      if (path.size() >= marker.size() &&
          path.compare(path.size() - marker.size(), marker.size(), marker) == 0)
        return false;
    }
    return MapTransferInstaller::writeTextFileAtomic(path, text);
  }
};

std::string tempRoot() {
  std::string pattern = "/tmp/open-bike-map-stream-install-XXXXXX";
  char *created = ::mkdtemp(pattern.data());
  assert(created != nullptr);
  return created;
}

bool exists(const std::string &path) {
  struct stat status;
  return ::stat(path.c_str(), &status) == 0;
}

std::string readFile(const std::string &path) {
  std::ifstream input(path, std::ios::binary);
  assert(input.good());
  std::ostringstream value;
  value << input.rdbuf();
  return value.str();
}

std::map<std::string, std::string> readGoldenFixture() {
  std::ifstream input("../map-platform/backend/tests/fixtures/map_stream_v1_golden.txt");
  assert(input.good());
  std::map<std::string, std::string> values;
  std::string line;
  while (std::getline(input, line)) {
    const size_t separator = line.find('=');
    assert(separator != std::string::npos);
    values[line.substr(0, separator)] = line.substr(separator + 1);
  }
  return values;
}

std::vector<uint8_t> decodeHex(const std::string &hex) {
  assert(hex.size() % 2 == 0);
  std::vector<uint8_t> bytes;
  bytes.reserve(hex.size() / 2);
  for (size_t index = 0; index < hex.size(); index += 2) {
    bytes.push_back(
        static_cast<uint8_t>(std::stoul(hex.substr(index, 2), nullptr, 16)));
  }
  return bytes;
}

void writeFile(const std::string &path, const std::string &value) {
  std::ofstream output(path, std::ios::binary | std::ios::trunc);
  assert(output.good());
  output << value;
  output.close();
  assert(output.good());
}

// SD controllers may acknowledge sync while bytes remain volatile. This model
// deliberately offers immediate readback but restores only the cold baseline
// on power loss. It proves host readback is NOT a power-persistence guarantee;
// it does not pretend to emulate every FAT/controller ordering behavior.
class ReadVisibleNotPowerDurableStorage final : public MapStreamStorage {
public:
  explicit ReadVisibleNotPowerDurableStorage(const std::string &root)
      : root_(root), durable_(tempRoot()),
        delegate_(map_transfer::makeDefaultMapStreamStorage()) {
    std::filesystem::copy(root_, durable_, std::filesystem::copy_options::recursive |
                          std::filesystem::copy_options::overwrite_existing);
  }
  ~ReadVisibleNotPowerDurableStorage() override {
    std::filesystem::remove_all(durable_);
  }
  void powerCut() {
    std::filesystem::remove_all(root_);
    std::filesystem::copy(durable_, root_, std::filesystem::copy_options::recursive);
  }
  bool createDirectories(const std::string &p) override { return delegate_->createDirectories(p); }
  bool removeTree(const std::string &p) override { return delegate_->removeTree(p); }
  bool regularFileSize(const std::string &p, uint64_t &n) override { return delegate_->regularFileSize(p, n); }
  bool readText(const std::string &p, std::string &v, size_t n) override { return delegate_->readText(p, v, n); }
  bool forEachDirectoryEntry(const std::string &p, const std::function<bool(const map_transfer::MapStreamDirectoryEntry &)> &f) override { return delegate_->forEachDirectoryEntry(p, f); }
  int openWrite(const std::string &p) override { return delegate_->openWrite(p); }
  int openRead(const std::string &p) override { return delegate_->openRead(p); }
  bool read(int fd, uint8_t *p, size_t n) override { return delegate_->read(fd, p, n); }
  bool write(int fd, const uint8_t *p, size_t n) override { return delegate_->write(fd, p, n); }
  bool syncFile(int fd) override { return delegate_->syncFile(fd); }
  bool closeFile(int fd) override { return delegate_->closeFile(fd); }
  bool renamePath(const std::string &p, const std::string &q) override { return delegate_->renamePath(p, q); }
  bool syncDirectory(const std::string &p) override { return delegate_->syncDirectory(p); }
private:
  std::string root_, durable_;
  std::shared_ptr<MapStreamStorage> delegate_;
};

const std::string kPayload0("FMB\x01\0\0\0\0", 8);
const std::string kPayload1("FMB\x02\0\0\0\0", 8);
const std::string kPayload2 = "Polygons:0\nPolylines:0\n";
const std::array<std::string, 3> kPayloads = {kPayload0, kPayload1,
                                             kPayload2};
constexpr uint64_t kPayloadBytes = 39;

const std::string kManifest =
    "{\"files\":[{\"bytes\":8,\"path\":\"VECTMAP/multi/+0000+0000/0.fmb\","
    "\"sha256\":"
    "\"8b359fbdc6bda4e7f061783a8ed844e7733d6573881cf302b7d2833981848f7b\"},"
    "{\"bytes\":8,\"path\":\"VECTMAP/multi/+0000+0000/1.fmb\","
    "\"sha256\":"
    "\"08f7a315f83149b4d977fcdada8b882ae60d0b5b9ef1fafa05e0f5431154f387\"},"
    "{\"bytes\":23,\"path\":\"VECTMAP/multi/+0000+0000/2.fmp\","
    "\"sha256\":"
    "\"a993c29312adc226b606450ebe82b5108a2302e80c8753648208c2f09231c364\"}],"
    "\"mapId\":\"multi\",\"schemaVersion\":1,\"target\":{\"formatVersion\":1,"
    "\"minFirmwareVersion\":\"0.0.0\",\"renderer\":\"esp32-fmb\"}}";

VerifiedMapStreamManifest
verified(const std::string &signedReceipt = std::string(64, '2')) {
  VerifiedMapStreamManifest value;
  MapStreamHeader header;
  header.fileCount = 3;
  header.payloadBytes = kPayloadBytes;
  assert(
      map_transfer::parseMapStreamManifest(kManifest, header, value.manifest));
  value.manifestReceipt = map_transfer::mapStreamManifestReceipt(
      reinterpret_cast<const uint8_t *>(kManifest.data()), kManifest.size());
  value.signedManifestReceipt = signedReceipt;
  value.signatureKeyId = "test-key";
  value.payloadBytes = kPayloadBytes;
  return value;
}

MapStreamFileView fileView(const VerifiedMapStreamManifest &manifest,
                           size_t index) {
  MapStreamFileView file;
  assert(map_transfer::mapStreamFileView(manifest.manifest, kManifest, index,
                                         file));
  return file;
}

void consumeFile(MapStreamInstallSession &session,
                 const VerifiedMapStreamManifest &manifest, size_t index,
                 const std::string &payload,
                 MapStreamFileAction expectedAction) {
  const MapStreamFileView file = fileView(manifest, index);
  assert(session.onFileBegin(file, index) == expectedAction);
  assert(session.onFileData(
      file, reinterpret_cast<const uint8_t *>(payload.data()), payload.size()));
  assert(session.onFileEnd(file, index));
}

bool consumeAll(MapStreamInstallSession &session,
                const VerifiedMapStreamManifest &manifest) {
  for (size_t index = 0; index < kPayloads.size(); index++) {
    const MapStreamFileView file = fileView(manifest, index);
    const MapStreamFileAction action = session.onFileBegin(file, index);
    if (action == MapStreamFileAction::Reject ||
        !session.onFileData(
            file, reinterpret_cast<const uint8_t *>(kPayloads[index].data()),
            kPayloads[index].size()) ||
        !session.onFileEnd(file, index)) {
      return false;
    }
  }
  return true;
}

VerifiedMapStreamManifest prepareReadyRoot(const std::string &root,
                                           const std::string &sessionId) {
  auto manifest = verified();
  MapStreamInstallSession session(root, sessionId, {1, 10000});
  assert(session.onManifest(manifest, kManifest));
  consumeFile(session, manifest, 0, kPayload0,
              MapStreamFileAction::VerifyAndConsume);
  consumeFile(session, manifest, 1, kPayload1,
              MapStreamFileAction::VerifyAndConsume);
  consumeFile(session, manifest, 2, kPayload2,
              MapStreamFileAction::VerifyAndConsume);
  assert(session.onComplete(manifest));
  return manifest;
}

void testFreeSpacePreflightBeforePayload() {
  const auto manifest = verified();
  // The single status published for a full card is the Failed snapshot that
  // carries the signed identity the HTTP admission uses, with no payload or
  // durable progress: MapTransferHttpServer::resolveRejectedStreamOperation
  // resolves exactly that operation (see test_map_library_control.py).
  std::vector<MapStreamInstallSnapshot> published;
  MapStreamInstallSession full(tempRoot(), "full-card", {1, 10000}, {}, {},
      [&](const MapStreamInstallSnapshot &snapshot) { published.push_back(snapshot); },
      std::string(32, 'a'));
  full.setFreeSpaceProbe([] { return uint64_t(0); });
  assert(!full.onManifest(manifest, kManifest));
  assert(full.snapshot().errorCode == "stream_sd_full" && full.snapshot().bytesWritten == 0);
  assert(published.size() == 1 && published[0].state == MapStreamInstallState::Failed);
  assert(published[0].manifestReceipt.size() == 64 && published[0].signedManifestReceipt.size() == 64 &&
         !published[0].mapId.empty() && published[0].completedPayloadBytes == 0 &&
         published[0].durableFilePrefix == 0 && published[0].bytesWritten == 0);
  MapStreamInstallSession busy(tempRoot(), "busy-card", {1, 10000});
  busy.setFreeSpaceProbe([] { return std::optional<uint64_t>(); });
  assert(!busy.onManifest(manifest, kManifest));
  assert(busy.snapshot().errorCode == "stream_storage_unavailable" && busy.snapshot().bytesWritten == 0);
  MapStreamInstallSession enough(tempRoot(), "room-on-card", {1, 10000});
  enough.setFreeSpaceProbe([] { return uint64_t(16 * 1024 * 1024); });
  assert(enough.onManifest(manifest, kManifest));
  assert(consumeAll(enough, manifest));
  assert(enough.onComplete(manifest));
}

void testDirectWriteCheckpointAndReady() {
  const std::string root = tempRoot();
  uint64_t now = 100;
  const auto manifest = verified();
  MapStreamInstallSession session(root, "session-1", {9, 10000},
                                  [&now] { return now; });
  assert(session.onManifest(manifest, kManifest));
  assert(session.snapshot().state == MapStreamInstallState::Receiving);
  assert(!exists(root + "/VECTMAP/active-map.json"));
  consumeFile(session, manifest, 0, kPayload0,
              MapStreamFileAction::VerifyAndConsume);
  assert(!exists(session.inactiveRoot() + "/.stream-checkpoint"));
  consumeFile(session, manifest, 1, kPayload1,
              MapStreamFileAction::VerifyAndConsume);
  assert(exists(session.inactiveRoot() + "/.stream-checkpoint"));
  assert(session.snapshot().durableFilePrefix == 2);
  now += 10001;
  consumeFile(session, manifest, 2, kPayload2,
              MapStreamFileAction::VerifyAndConsume);
  assert(session.onComplete(manifest));
  assert(session.snapshot().state == MapStreamInstallState::Ready);
  assert(session.snapshot().step() == 2);
  assert(session.snapshot().totalSteps() == 3);
  assert(session.snapshot().progress() == 100);
  assert(readFile(session.inactiveRoot() + "/+0000+0000/0.fmb") ==
         kPayload0);
  assert(readFile(session.inactiveRoot() + "/+0000+0000/1.fmb") ==
         kPayload1);
  assert(readFile(session.inactiveRoot() + "/+0000+0000/2.fmp") ==
         kPayload2);
  assert(readFile(session.inactiveRoot() + "/.manifest.json") == kManifest);
  assert(readFile(session.inactiveRoot() + "/.verified.sha256") ==
         manifest.manifestReceipt);
  assert(exists(session.inactiveRoot() + "/.ready"));
  assert(!exists(session.inactiveRoot() + "/.installing"));
  assert(exists(root + "/VECTMAP/.pending-stream-activation.json"));
  assert(!exists(root + "/VECTMAP/active-map.json"));
  assert(session.snapshot().json(true).size() < 512);
  assert(session.snapshot().json(true).find("\"status\":\"ready\"") !=
         std::string::npos);
  MapStreamInstallSnapshot recoverable;
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Found);
  assert(recoverable.state == MapStreamInstallState::Ready);
  assert(recoverable.sessionId == "session-1");

  MapTransferInstaller installer(root);
  std::vector<map_transfer::ActivationProgress> activationProgress;
  const auto activated = installer.recoverPendingStreamActivation(
      [&](const map_transfer::ActivationProgress &progress) {
        activationProgress.push_back(progress);
      });
  if (!activated.ok)
    std::cerr << activated.code << ": " << activated.message << "\n";
  assert(activated.ok);
  assert(activated.code == "stream_installed");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "multi");
  assert(selected.sessionId == "session-1");
  assert(selected.root == "/VECTMAP/.maps/session-1");
  assert(selected.target.renderer == "esp32-fmb");
  assert(selected.target.formatVersion == 1);
  assert(selected.manifestReceipt == manifest.manifestReceipt);
  assert(selected.signedManifestReceipt == manifest.signedManifestReceipt);
  ActiveMapSelection identified;
  std::string contentReceipt;
  assert(installer.readActiveMapContentReceipt(identified, contentReceipt).ok);
  assert(identified.mapId == selected.mapId);
  assert(contentReceipt == selected.manifestReceipt);
  assert(activationProgress.size() == kPayloads.size() + 3);
  assert(activationProgress.front().step == 3);
  assert(activationProgress.front().totalSteps == 3);
  assert(activationProgress.back().completed == 3);
  assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
  assert(!exists(session.inactiveRoot() + "/.stream-checkpoint"));
  assert(exists(session.inactiveRoot() + "/.ready"));

  MapStreamInstallSession duplicate(root, "session-1", {1, 10000});
  assert(duplicate.onManifest(manifest, kManifest));
  consumeFile(duplicate, manifest, 0, kPayload0,
              MapStreamFileAction::VerifyAndConsume);
  consumeFile(duplicate, manifest, 1, kPayload1,
              MapStreamFileAction::VerifyAndConsume);
  consumeFile(duplicate, manifest, 2, kPayload2,
              MapStreamFileAction::VerifyAndConsume);
  assert(duplicate.onComplete(manifest));
  assert(duplicate.snapshot().bytesWritten == 0);
  assert(duplicate.snapshot().bytesSkipped == kPayloadBytes);
  assert(installer.activateReadyStreamMap("session-1").ok);
}

void testResumeSkipsDurablePrefixWithoutRewriting() {
  const std::string root = tempRoot();
  uint64_t now = 100;
  const auto manifest = verified();
  {
    MapStreamInstallSession first(root, "resume", {1, 10000},
                                  [&now] { return now; });
    assert(first.onManifest(manifest, kManifest));
    consumeFile(first, manifest, 0, kPayload0,
                MapStreamFileAction::VerifyAndConsume);
    assert(first.snapshot().durableFilePrefix == 1);
    first.onAbort(map_transfer::MapStreamParserError::Truncated);
    assert(first.snapshot().state == MapStreamInstallState::Paused);
    MapStreamInstallSnapshot recoverable;
    assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
           MapStreamRecoveryResult::Found);
    assert(recoverable.state == MapStreamInstallState::Paused);
    assert(recoverable.durableFilePrefix == 1);
    assert(recoverable.receivedPayloadBytes == 0);
    assert(recoverable.completedPayloadBytes == kPayload0.size());
    assert(recoverable.progress() == 20);
  }
  const std::string firstPath = root + "/VECTMAP/.maps/resume/+0000+0000/0.fmb";
  const std::string checkpointPath =
      root + "/VECTMAP/.maps/resume/.stream-checkpoint";
  assert(::rename(checkpointPath.c_str(), (checkpointPath + ".bak").c_str()) ==
         0);
  struct stat before;
  assert(::stat(firstPath.c_str(), &before) == 0);
  now += 20000;
  MapStreamInstallSession retry(root, "resume", {1, 10000},
                                [&now] { return now; });
  assert(retry.onManifest(manifest, kManifest));
  assert(retry.snapshot().durableFilePrefix == 1);
  consumeFile(retry, manifest, 0, kPayload0,
              MapStreamFileAction::VerifyAndConsume);
  struct stat after;
  assert(::stat(firstPath.c_str(), &after) == 0);
  assert(before.st_ino == after.st_ino);
  consumeFile(retry, manifest, 1, kPayload1,
              MapStreamFileAction::VerifyAndConsume);
  consumeFile(retry, manifest, 2, kPayload2,
              MapStreamFileAction::VerifyAndConsume);
  assert(retry.onComplete(manifest));
  assert(retry.snapshot().bytesSkipped == kPayload0.size());
  assert(retry.snapshot().bytesWritten == kPayloadBytes - kPayload0.size());
  assert(retry.snapshot().committedFiles == 2 && retry.snapshot().completedFiles == 3);
  assert(retry.snapshot().completedPayloadBytes == kPayloadBytes);
}

void testResumeRejectsSameLengthCheckpointCorruption() {
  const std::string root = tempRoot();
  const auto manifest = verified();
  {
    MapStreamInstallSession first(root, "corrupt", {1, 10000});
    assert(first.onManifest(manifest, kManifest));
    consumeFile(first, manifest, 0, kPayload0, MapStreamFileAction::VerifyAndConsume);
    first.onAbort(map_transfer::MapStreamParserError::Truncated);
  }
  auto damaged = kPayload0;
  damaged[0] ^= 1;
  writeFile(root + "/VECTMAP/.maps/corrupt/+0000+0000/0.fmb", damaged);
  MapStreamInstallSession retry(root, "corrupt", {1, 10000});
  assert(retry.onManifest(manifest, kManifest));
  const auto file = fileView(manifest, 0);
  assert(retry.onFileBegin(file, 0) == MapStreamFileAction::VerifyAndConsume);
  assert(!retry.onFileData(file, reinterpret_cast<const uint8_t *>(kPayload0.data()), kPayload0.size()));
  assert(retry.snapshot().state == MapStreamInstallState::Failed);
  assert(retry.snapshot().errorCode == "stream_checkpoint_corrupt");
  assert(!exists(retry.inactiveRoot() + "/.ready"));
}

void testIncompleteStreamCanBeDiscardedForProtocolArbitration() {
  const std::string root = tempRoot();
  const auto manifest = verified();
  MapStreamInstallSession session(root, "cross-protocol", {1, 10000});
  assert(session.onManifest(manifest, kManifest));
  consumeFile(session, manifest, 0, kPayload0,
              MapStreamFileAction::VerifyAndConsume);
  session.onAbort(map_transfer::MapStreamParserError::Truncated);
  assert(session.snapshot().state == MapStreamInstallState::Paused);

  MapTransferInstaller installer(root);
  const auto discarded =
      installer.discardIncompleteStreamMap("cross-protocol");
  assert(discarded.ok);
  assert(!exists(root + "/VECTMAP/.maps/cross-protocol"));
}

void testUnselectedReadyStreamCanBeSupersededByArchive() {
  const std::string root = tempRoot();
  prepareReadyRoot(root, "stream-fallback");
  assert(exists(root +
                "/VECTMAP/.maps/stream-fallback/.ready"));
  assert(exists(root + "/VECTMAP/.pending-stream-activation.json"));

  MapTransferInstaller installer(root);
  const auto discarded =
      installer.discardUnselectedStreamMap("stream-fallback");
  assert(discarded.ok);
  assert(discarded.code == "stream_superseded");
  assert(!exists(root + "/VECTMAP/.maps/stream-fallback"));
  assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
}

void testInvalidUnselectedStreamCanBeSupersededWithoutRemovingActiveMap() {
  const std::string root = tempRoot();
  prepareReadyRoot(root, "active-stream");
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap("active-stream").ok);

  prepareReadyRoot(root, "invalid-stream");
  const std::string ready =
      root + "/VECTMAP/.maps/invalid-stream/.ready";
  std::string marker = readFile(ready);
  const std::string validation = ",\"validationVersion\":1";
  const size_t validationOffset = marker.find(validation);
  assert(validationOffset != std::string::npos);
  marker.erase(validationOffset, validation.size());
  writeFile(ready, marker);
  MapStreamInstallSnapshot recoverable;
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Invalid);

  const auto discarded = installer.discardAllUnselectedStreamMaps();
  assert(discarded.ok);
  assert(!exists(root + "/VECTMAP/.maps/invalid-stream"));
  assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
  assert(exists(root + "/VECTMAP/.maps/active-stream"));
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == "active-stream");
}

void testMismatchedIdentityCannotReuseCheckpoint() {
  const std::string root = tempRoot();
  uint64_t now = 0;
  const auto firstManifest = verified(std::string(64, '2'));
  {
    MapStreamInstallSession first(root, "same-session", {1, 10000},
                                  [&now] { return now; });
    assert(first.onManifest(firstManifest, kManifest));
    consumeFile(first, firstManifest, 0, kPayload0,
                MapStreamFileAction::VerifyAndConsume);
  }
  const auto secondManifest = verified(std::string(64, '3'));
  MapStreamInstallSession second(root, "same-session", {1, 10000},
                                 [&now] { return now; });
  assert(second.onManifest(secondManifest, kManifest));
  assert(second.snapshot().durableFilePrefix == 0);
  assert(!exists(second.inactiveRoot() + "/+0000+0000/0.fmb"));
  assert(exists(second.inactiveRoot() + "/.installing"));
}

void testCorruptCheckpointAndPartAreDiscarded() {
  const std::string root = tempRoot();
  const auto manifest = verified();
  MapStreamInstallSession first(root, "corrupt", {1, 10000});
  assert(first.onManifest(manifest, kManifest));
  consumeFile(first, manifest, 0, kPayload0,
              MapStreamFileAction::VerifyAndConsume);
  writeFile(first.inactiveRoot() + "/.stream-checkpoint", "{bad}");
  writeFile(first.inactiveRoot() + "/orphan.part", "partial");
  MapStreamInstallSession retry(root, "corrupt", {1, 10000});
  assert(retry.onManifest(manifest, kManifest));
  assert(retry.snapshot().durableFilePrefix == 0);
  assert(!exists(retry.inactiveRoot() + "/orphan.part"));
  assert(!exists(retry.inactiveRoot() + "/+0000+0000/0.fmb"));
}

void testActiveRootConflictFailsClosed() {
  const std::string root = tempRoot();
  assert(::system(("mkdir -p " + root + "/VECTMAP").c_str()) == 0);
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"multi\",\"root\":\"/VECTMAP/.maps/active\","
            "\"sessionId\":\"active\"}\n");
  const auto manifest = verified();
  MapStreamInstallSession session(root, "active");
  assert(!session.onManifest(manifest, kManifest));
  assert(session.snapshot().state == MapStreamInstallState::Failed);
  assert(session.snapshot().errorCode == "stream_session_conflict");
}

void testOutOfOrderConsumerCallbacksFailClosed() {
  const std::string root = tempRoot();
  const auto manifest = verified();
  MapStreamInstallSession session(root, "ordered");
  assert(session.onManifest(manifest, kManifest));
  const MapStreamFileView second = fileView(manifest, 1);
  assert(session.onFileBegin(second, 1) == MapStreamFileAction::Reject);
  assert(session.snapshot().state == MapStreamInstallState::Failed);
  assert(session.snapshot().errorCode == "stream_file_order");
}

void testRecoveryCompletesReadyPointerTransaction() {
  const std::string root = tempRoot();
  const auto manifest = prepareReadyRoot(root, "new-session");
  assert(::system(
             ("mkdir -p " + root + "/VECTMAP/.maps/old-session").c_str()) == 0);
  writeFile(root + "/VECTMAP/.maps/old-session/old.fmb", "old");
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"old-map\",\"root\":\"/VECTMAP/.maps/old-session\","
            "\"sessionId\":\"old-session\"}\n");
  writeFile(root + "/VECTMAP/.activation-transaction.json",
            "{\"manifestReceipt\":\"" + manifest.manifestReceipt +
                "\",\"mapId\":\"multi\",\"phase\":\"ready\","
                "\"previousMapId\":\"old-map\","
                "\"previousRoot\":\"/VECTMAP/.maps/old-session\","
                "\"previousSessionId\":\"old-session\","
                "\"protocolVersion\":2,\"root\":\"/VECTMAP/.maps/new-session\","
                "\"sessionId\":\"new-session\","
                "\"signedManifestReceipt\":\"" +
                manifest.signedManifestReceipt + "\"}\n");
  MapTransferInstaller installer(root);
  const auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_commit");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == "new-session");
  assert(selected.previousSessionId == "old-session");
  assert(selected.target.renderer == "esp32-fmb");
  assert(selected.target.formatVersion == 1);
  assert(selected.signedManifestReceipt == manifest.signedManifestReceipt);
  assert(readFile(root + "/VECTMAP/.maps/old-session/old.fmb") == "old");
  assert(!exists(root + "/VECTMAP/.activation-transaction.json"));
}

void testRecoveryRollsBackCorruptReadySelection() {
  const std::string root = tempRoot();
  const auto manifest = prepareReadyRoot(root, "broken-session");
  assert(::system(
             ("mkdir -p " + root + "/VECTMAP/.maps/old-session").c_str()) == 0);
  writeFile(root + "/VECTMAP/.maps/old-session/old.fmb", "old");
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"manifestReceipt\":\"" + manifest.manifestReceipt +
                "\",\"mapId\":\"multi\","
                "\"previousMapId\":\"old-map\","
                "\"previousRoot\":\"/VECTMAP/.maps/old-session\","
                "\"previousSessionId\":\"old-session\","
                "\"root\":\"/VECTMAP/.maps/broken-session\","
                "\"sessionId\":\"broken-session\","
                "\"signedManifestReceipt\":\"" +
                manifest.signedManifestReceipt + "\"}\n");
  writeFile(
      root + "/VECTMAP/.activation-transaction.json",
      "{\"manifestReceipt\":\"" + manifest.manifestReceipt +
          "\",\"mapId\":\"multi\",\"phase\":\"ready\","
          "\"previousMapId\":\"old-map\","
          "\"previousRoot\":\"/VECTMAP/.maps/old-session\","
          "\"previousSessionId\":\"old-session\","
          "\"protocolVersion\":2,\"root\":\"/VECTMAP/.maps/broken-session\","
          "\"sessionId\":\"broken-session\","
          "\"signedManifestReceipt\":\"" +
          manifest.signedManifestReceipt + "\"}\n");
  writeFile(root + "/VECTMAP/.maps/broken-session/.manifest.json", "corrupt");
  MapTransferInstaller installer(root);
  const auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == "old-session");
  assert(readFile(root + "/VECTMAP/.maps/old-session/old.fmb") == "old");
  assert(!exists(root + "/VECTMAP/.maps/broken-session"));
}

void testBootReconstructsMissingPendingMarker() {
  const std::string root = tempRoot();
  const auto manifest = prepareReadyRoot(root, "ready-without-pending");
  assert(::unlink(
             (root + "/VECTMAP/.pending-stream-activation.json").c_str()) == 0);
  MapTransferInstaller installer(root);
  assert(installer.pruneObsoleteInstalledMaps());
  assert(exists(root + "/VECTMAP/.maps/ready-without-pending/.ready"));
  const auto recovered = installer.recoverPendingStreamActivation();
  assert(recovered.ok);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == "ready-without-pending");
  assert(selected.signedManifestReceipt == manifest.signedManifestReceipt);
}

void testBootDoesNotGuessBetweenMultipleReadyRoots() {
  const std::string root = tempRoot();
  prepareReadyRoot(root, "ready-one");
  prepareReadyRoot(root, "ready-two");
  assert(::unlink(
             (root + "/VECTMAP/.pending-stream-activation.json").c_str()) == 0);
  MapTransferInstaller installer(root);
  const auto recovered = installer.recoverPendingStreamActivation();
  assert(!recovered.ok);
  assert(recovered.code == "stream_ready_ambiguous");
  MapStreamInstallSnapshot recoverable;
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Ambiguous);
  ActiveMapSelection selected;
  assert(!installer.readActiveMap(selected).ok);
  assert(exists(root + "/VECTMAP/.maps/ready-one/.ready"));
  assert(exists(root + "/VECTMAP/.maps/ready-two/.ready"));
}

void testReadyMarkerRequiresStructuralValidationVersion() {
  const std::string root = tempRoot();
  prepareReadyRoot(root, "old-ready-schema");
  const std::string ready =
      root + "/VECTMAP/.maps/old-ready-schema/.ready";
  std::string marker = readFile(ready);
  const std::string field = ",\"validationVersion\":1";
  const size_t fieldOffset = marker.find(field);
  assert(fieldOffset != std::string::npos);
  marker.erase(fieldOffset, field.size());
  writeFile(ready, marker);

  MapStreamInstallSnapshot recoverable;
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Invalid);
  MapTransferInstaller installer(root);
  const auto activation = installer.recoverPendingStreamActivation();
  assert(!activation.ok);
  assert(activation.code == "stream_ready_invalid");
}

void testActivePointerWriteFailureRemainsRecoverable() {
  const std::string root = tempRoot();
  prepareReadyRoot(root, "recover-write");
  assert(::system(
             ("mkdir -p " + root + "/VECTMAP/.maps/old-session").c_str()) == 0);
  writeFile(root + "/VECTMAP/.maps/old-session/old.fmb", "old");
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"old-map\",\"root\":\"/VECTMAP/.maps/old-session\","
            "\"sessionId\":\"old-session\"}\n");
  ActiveWriteFailingInstaller failing(root);
  const auto failed = failing.activateReadyStreamMap("recover-write");
  assert(!failed.ok);
  ActiveMapSelection oldSelection;
  assert(failing.readActiveMap(oldSelection).ok);
  assert(oldSelection.sessionId == "old-session");
  assert(exists(root + "/VECTMAP/.activation-transaction.json"));

  MapTransferInstaller recoveredInstaller(root);
  const auto recovered = recoveredInstaller.recoverInterruptedActivation();
  assert(recovered.ok);
  ActiveMapSelection selected;
  assert(recoveredInstaller.readActiveMap(selected).ok);
  assert(selected.sessionId == "recover-write");
  assert(selected.previousSessionId == "old-session");
}

void testUnreadableActivePointerRestoresPreviousMap() {
  const std::string root = tempRoot();
  prepareReadyRoot(root, "prior-stream");
  MapTransferInstaller original(root);
  assert(original.activateReadyStreamMap("prior-stream").ok);
  prepareReadyRoot(root, "corrupt-pointer");

  ActiveWriteCorruptingInstaller failing(root);
  const auto failed = failing.activateReadyStreamMap("corrupt-pointer");
  assert(!failed.ok);
  assert(failed.code == "stream_active_write");
  ActiveMapSelection restored;
  assert(failing.readActiveMap(restored).ok);
  assert(restored.sessionId == "prior-stream");
  assert(!exists(root + "/VECTMAP/.maps/corrupt-pointer"));
  assert(!exists(root + "/VECTMAP/.activation-transaction.json"));
}

void testInvalidReadyRootAndMissingPointerRestorePreviousMap() {
  const std::string root = tempRoot();
  const auto previous = prepareReadyRoot(root, "prior-stream");
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap("prior-stream").ok);
  const auto candidate = prepareReadyRoot(root, "broken-stream");
  writeFile(root + "/VECTMAP/.activation-transaction.json",
            "{\"manifestReceipt\":\"" + candidate.manifestReceipt +
                "\",\"mapId\":\"multi\",\"phase\":\"ready\","
                "\"previousManifestReceipt\":\"" +
                previous.manifestReceipt +
                "\",\"previousMapId\":\"multi\","
                "\"previousRoot\":\"/VECTMAP/.maps/prior-stream\","
                "\"previousSessionId\":\"prior-stream\","
                "\"previousSignedManifestReceipt\":\"" +
                previous.signedManifestReceipt +
                "\",\"protocolVersion\":2,"
                "\"root\":\"/VECTMAP/.maps/broken-stream\","
                "\"sessionId\":\"broken-stream\","
                "\"signedManifestReceipt\":\"" +
                candidate.signedManifestReceipt + "\"}\n");
  assert(::unlink((root + "/VECTMAP/active-map.json").c_str()) == 0);
  writeFile(root + "/VECTMAP/.maps/broken-stream/.manifest.json", "corrupt");

  const auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection restored;
  assert(installer.readActiveMap(restored).ok);
  assert(restored.sessionId == "prior-stream");
  assert(!exists(root + "/VECTMAP/.maps/broken-stream"));
  assert(!exists(root + "/VECTMAP/.activation-transaction.json"));
}

void testReadyPayloadDamageCannotBeSkippedOrActivated() {
  const std::string root = tempRoot();
  const auto manifest = prepareReadyRoot(root, "damaged-ready");
  const std::string damaged =
      root + "/VECTMAP/.maps/damaged-ready/+0000+0000/1.fmb";
  assert(::unlink(damaged.c_str()) == 0);
  MapStreamInstallSession retry(root, "damaged-ready", {1, 10000});
  assert(retry.onManifest(manifest, kManifest));
  assert(retry.snapshot().durableFilePrefix == 0);
  assert(consumeAll(retry, manifest));
  assert(retry.onComplete(manifest));
  assert(retry.snapshot().bytesWritten == kPayloadBytes);
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap("damaged-ready").ok);
}

void testSemanticBackupRecovery() {
  const std::string root = tempRoot();
  const auto manifest = verified();
  {
    MapStreamInstallSession first(root, "backup-checkpoint", {1, 10000});
    assert(first.onManifest(manifest, kManifest));
    consumeFile(first, manifest, 0, kPayload0,
                MapStreamFileAction::VerifyAndConsume);
  }
  const std::string checkpoint =
      root + "/VECTMAP/.maps/backup-checkpoint/.stream-checkpoint";
  writeFile(checkpoint + ".bak", readFile(checkpoint));
  writeFile(checkpoint, "{bad}");
  MapStreamInstallSnapshot recoverable;
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Found);
  assert(recoverable.durableFilePrefix == 1);
  MapStreamInstallSession resumed(root, "backup-checkpoint", {1, 10000});
  assert(resumed.onManifest(manifest, kManifest));
  assert(resumed.snapshot().durableFilePrefix == 1);

  prepareReadyRoot(root, "backup-ready");
  const std::string ready = root + "/VECTMAP/.maps/backup-ready/.ready";
  writeFile(ready + ".bak", readFile(ready));
  writeFile(ready, "{bad}");
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Ambiguous);
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap("backup-ready").ok);
}

void testPreviousRootIdentityIsProtected() {
  const std::string root = tempRoot();
  const auto original = prepareReadyRoot(root, "previous-a");
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap("previous-a").ok);
  prepareReadyRoot(root, "current-b");
  assert(installer.activateReadyStreamMap("current-b").ok);
  const std::string previousFile =
      root + "/VECTMAP/.maps/previous-a/+0000+0000/0.fmb";
  assert(readFile(previousFile) == kPayload0);

  const auto replacement = verified(std::string(64, '9'));
  MapStreamInstallSession conflicting(root, "previous-a", {1, 10000});
  assert(!conflicting.onManifest(replacement, kManifest));
  assert(conflicting.snapshot().errorCode == "stream_session_conflict");
  assert(readFile(previousFile) == kPayload0);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.previousSignedManifestReceipt ==
         original.signedManifestReceipt);
}

void testRollbackRejectsMismatchedPreviousIdentity() {
  const std::string root = tempRoot();
  const auto previous = prepareReadyRoot(root, "rollback-a");
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap("rollback-a").ok);
  const auto broken = prepareReadyRoot(root, "rollback-b");
  const std::string wrongReceipt(64, 'f');
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"manifestReceipt\":\"" + broken.manifestReceipt +
                "\",\"mapId\":\"multi\",\"previousManifestReceipt\":\"" +
                wrongReceipt +
                "\",\"previousMapId\":\"multi\","
                "\"previousRoot\":\"/VECTMAP/.maps/rollback-a\","
                "\"previousSessionId\":\"rollback-a\","
                "\"previousSignedManifestReceipt\":\"" + wrongReceipt +
                "\",\"root\":\"/VECTMAP/.maps/rollback-b\","
                "\"sessionId\":\"rollback-b\","
                "\"signedManifestReceipt\":\"" +
                broken.signedManifestReceipt + "\"}\n");
  writeFile(root + "/VECTMAP/.activation-transaction.json",
            "{\"manifestReceipt\":\"" + broken.manifestReceipt +
                "\",\"mapId\":\"multi\",\"phase\":\"ready\","
                "\"previousManifestReceipt\":\"" + wrongReceipt +
                "\",\"previousMapId\":\"multi\","
                "\"previousRoot\":\"/VECTMAP/.maps/rollback-a\","
                "\"previousSessionId\":\"rollback-a\","
                "\"previousSignedManifestReceipt\":\"" + wrongReceipt +
                "\",\"protocolVersion\":2,"
                "\"root\":\"/VECTMAP/.maps/rollback-b\","
                "\"sessionId\":\"rollback-b\","
                "\"signedManifestReceipt\":\"" +
                broken.signedManifestReceipt + "\"}\n");
  writeFile(root + "/VECTMAP/.maps/rollback-b/.manifest.json", "corrupt");
  const auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  ActiveMapSelection selected;
  assert(!installer.readActiveMap(selected).ok);
  assert(exists(root + "/VECTMAP/.maps/rollback-a/+0000+0000/0.fmb"));
  assert(previous.signedManifestReceipt != wrongReceipt);
}

void testConsumedReadyRootsAreNotReactivatedAndRemainInLibrary() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  for (const char *session : {"history-a", "history-b", "history-c"}) {
    prepareReadyRoot(root, session);
    assert(installer.activateReadyStreamMap(session).ok);
    assert(
        exists(root + "/VECTMAP/.maps/" + session + "/.activation-consumed"));
  }
  const auto recovered = installer.recoverPendingStreamActivation();
  assert(recovered.ok);
  assert(recovered.code == "stream_pending_none");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == "history-c");
  assert(selected.previousSessionId == "history-b");
  assert(installer.pruneObsoleteInstalledMaps());
  // Completed installations outlive the predecessor anchors as SD library maps.
  assert(exists(root + "/VECTMAP/.maps/history-a"));
  for (const char *session : {"history-d", "history-e"}) {
    prepareReadyRoot(root, session);
    assert(installer.activateReadyStreamMap(session).ok);
    assert(installer.pruneObsoleteInstalledMaps());
  }
  assert(exists(root + "/VECTMAP/.maps/history-a"));
  for (const char *session : {"history-b", "history-c", "history-d", "history-e"})
    assert(exists(root + "/VECTMAP/.maps/" + session));
  assert(installer.recoverPendingStreamActivation().code == "stream_pending_none");
  std::vector<map_transfer::InstalledMap> maps;
  assert(installer.readMapLibrary(maps).ok && maps.size() == 5);
  prepareReadyRoot(root, "uncommitted-library-map");
  map_transfer::InstalledMap uncommitted;
  assert(!installer.readInstalledMap("uncommitted-library-map", uncommitted).ok);
  assert(installer.readMapLibrary(maps).ok && maps.size() == 5);
  // Discard only the newly prepared stream, never completed library entries.
  assert(installer.discardAllUnselectedStreamMaps().ok);
  assert(installer.readMapLibrary(maps).ok && maps.size() == 5);
  const auto old = maps.front();
  assert(installer.discardUnselectedStreamMap(old.sessionId).ok);
  assert(installer.readMapLibrary(maps).ok && maps.size() == 5);
  assert(installer.selectInstalledMap(old.sessionId, old.manifestReceipt).ok);
  assert(installer.readActiveMap(selected).ok && selected.sessionId == old.sessionId);
  assert(installer.recoverPendingStreamActivation().code == "stream_pending_none");
}

// Re-activating the already selected root (the same map uploaded again) has no
// journal. If its consumed marker write fails, the selected map keeps a bare
// ready marker. It is installed, not pending, and must neither refuse other
// uploads nor vanish from the library.
void testSelectedReadyMarkerIsSettledNotPending() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  prepareReadyRoot(root, "selected");
  const std::string pendingPath = root + "/VECTMAP/.pending-stream-activation.json";
  const std::string pending = readFile(pendingPath);
  assert(installer.activateReadyStreamMap("selected").ok);
  const std::string consumed = root + "/VECTMAP/.maps/selected/.activation-consumed";
  assert(::unlink(consumed.c_str()) == 0);
  writeFile(pendingPath, pending);
  MapStreamInstallSnapshot recoverable;
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Found);
  assert(recoverable.state == MapStreamInstallState::Ready &&
         recoverable.sessionId == "selected");
  map_transfer::InstalledMap installed;
  assert(!installer.readInstalledMap("selected", installed).ok);
  const auto skipSelected = [](const MapStreamInstallSnapshot &ready) {
    return ready.sessionId == "selected";
  };
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable, skipSelected) ==
         MapStreamRecoveryResult::None);

  // An interrupted pointer switch belongs to journal recovery.
  const std::string transaction = root + "/VECTMAP/.activation-transaction.json";
  writeFile(transaction, "{}");
  assert(installer.settleSelectionStreamMaps().code == "stream_settle_deferred");
  assert(!exists(consumed));
  assert(::unlink(transaction.c_str()) == 0);

  auto settled = installer.settleSelectionStreamMaps();
  assert(settled.ok && settled.code == "stream_installed");
  assert(exists(consumed) && !exists(pendingPath));
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::None);
  assert(installer.readInstalledMap("selected", installed).ok);
  assert(installer.settleSelectionStreamMaps().code == "stream_settle_none");

  // Beside a real pending upload: only the selected root is settled; the
  // other upload and its pending marker are left for activation.
  assert(::unlink(consumed.c_str()) == 0);
  prepareReadyRoot(root, "other");
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Ambiguous);
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable, skipSelected) ==
         MapStreamRecoveryResult::Found && recoverable.sessionId == "other");
  settled = installer.settleSelectionStreamMaps();
  assert(settled.ok && settled.code == "stream_installed" && exists(consumed));
  assert(readFile(pendingPath).find("\"sessionId\":\"other\"") != std::string::npos);
  assert(!exists(root + "/VECTMAP/.maps/other/.activation-consumed"));
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::Found && recoverable.sessionId == "other");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "selected");
  std::filesystem::remove_all(root);
}

// A selected map with a bare ready marker becomes the previous map once the
// rider chooses another one, and it is just as installed there. Settling it
// returns it to Saved Maps and drops a pending file that still names it, which
// would refuse every other map's cleanup. Once it leaves the pointer it is
// neither pending work nor selected again by activation recovery.
void testPreviousReadyMarkerIsSettledNotPending() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string pendingPath = root + "/VECTMAP/.pending-stream-activation.json";
  prepareReadyRoot(root, "earlier");
  assert(installer.activateReadyStreamMap("earlier").ok);
  prepareReadyRoot(root, "previous");
  const std::string pending = readFile(pendingPath);
  assert(installer.activateReadyStreamMap("previous").ok);
  // Its consumed marker write failed, which also left the pending file; then
  // the rider chose another map in Saved Maps.
  const std::string consumed = root + "/VECTMAP/.maps/previous/.activation-consumed";
  assert(::unlink(consumed.c_str()) == 0);
  writeFile(pendingPath, pending);
  std::vector<map_transfer::InstalledMap> maps;
  assert(installer.readMapLibrary(maps).ok && maps.size() == 1 && maps[0].sessionId == "earlier");
  assert(installer.selectInstalledMap("earlier", maps[0].manifestReceipt).ok);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "earlier" &&
         selected.previousSessionId == "previous");
  map_transfer::InstalledMap installed;
  assert(!installer.readInstalledMap("previous", installed).ok);
  MapStreamInstallSnapshot recoverable;
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
             MapStreamRecoveryResult::Found &&
         recoverable.sessionId == "previous");
  assert(installer.discardUnselectedStreamMap("other").code == "stream_discard_pending_conflict");

  auto settled = installer.settleSelectionStreamMaps();
  assert(settled.ok && settled.code == "stream_installed");
  assert(exists(consumed) && !exists(pendingPath));
  assert(installer.readInstalledMap("previous", installed).ok);
  assert(installer.readMapLibrary(maps).ok && maps.size() == 2);
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::None);
  assert(installer.discardUnselectedStreamMap("other").ok);
  assert(installer.settleSelectionStreamMaps().code == "stream_settle_none");
  // A pending file left behind after the marker itself was written.
  writeFile(pendingPath, pending);
  settled = installer.settleSelectionStreamMaps();
  assert(settled.ok && settled.code == "stream_installed" && !exists(pendingPath));

  prepareReadyRoot(root, "current");
  assert(installer.activateReadyStreamMap("current").ok);
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "current" &&
         selected.previousSessionId == "earlier");
  assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
         MapStreamRecoveryResult::None);
  assert(installer.recoverPendingStreamActivation().code == "stream_pending_none");
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "current");
  assert(installer.readMapLibrary(maps).ok && maps.size() == 3);
  std::filesystem::remove_all(root);
}

// A Use or an upload's activation pushes the previous map out of the pointer,
// where a marker that its failed cleanup left turns into pending work. So that
// failure has its own code, which those callers refuse on, and it takes
// precedence over the selected map's: the selected map only becomes the
// previous one and stays protected.
void testPreviousCleanupFailureHasItsOwnCode() {
  const std::string root = tempRoot();
  ConsumedMarkerFailingInstaller installer(root);
  prepareReadyRoot(root, "previous");
  assert(installer.activateReadyStreamMap("previous").ok);
  prepareReadyRoot(root, "selected");
  assert(installer.activateReadyStreamMap("selected").ok);
  const std::string maps = root + "/VECTMAP/.maps/";
  const auto consumed = [&](const char *session) {
    return exists(maps + session + "/.activation-consumed");
  };
  const auto unsettle = [&](const char *session) {
    assert(::unlink((maps + session + "/.activation-consumed").c_str()) == 0);
  };
  // The settle never moves the pointer, whatever it returns.
  const auto pointerKept = [&] {
    ActiveMapSelection active;
    return installer.readActiveMap(active).ok && active.sessionId == "selected" &&
           active.previousSessionId == "previous";
  };
  assert(pointerKept());

  // Only the previous map fails; the selected map still settles.
  unsettle("selected");
  unsettle("previous");
  installer.failingSessions = {"previous"};
  auto settled = installer.settleSelectionStreamMaps();
  assert(!settled.ok && settled.code == "stream_settle_previous" &&
         settled.message == "previous map cleanup will retry");
  assert(consumed("selected") && !consumed("previous") && pointerKept());

  // Only the selected map fails; the previous map settles in the same pass
  // without hiding that failure.
  unsettle("selected");
  installer.failingSessions = {"selected"};
  settled = installer.settleSelectionStreamMaps();
  assert(!settled.ok && settled.code == "stream_settle_cleanup" &&
         settled.message == "installed map cleanup will retry");
  assert(!consumed("selected") && consumed("previous") && pointerKept());

  // Both fail: the previous map's code wins.
  unsettle("previous");
  installer.failingSessions = {"selected", "previous"};
  settled = installer.settleSelectionStreamMaps();
  assert(!settled.ok && settled.code == "stream_settle_previous");
  assert(!consumed("selected") && !consumed("previous") && pointerKept());

  // The next attempt that succeeds settles both.
  installer.failingSessions.clear();
  settled = installer.settleSelectionStreamMaps();
  assert(settled.ok && settled.code == "stream_installed");
  assert(consumed("selected") && consumed("previous") && pointerKept());
  assert(installer.settleSelectionStreamMaps().code == "stream_settle_none");
  std::filesystem::remove_all(root);
}

void testFrozenMapIdEdgesInstallAndActivate() {
  const std::string root = tempRoot();
  const std::string manifestText =
      "{\"files\":[{\"bytes\":8,\"path\":\"VECTMAP/.shanghai/"
      "+0000+0000/0.fmb\",\"sha256\":\""
      "8b359fbdc6bda4e7f061783a8ed844e7733d6573881cf302b7d2833981848f7b"
      "\"}],\"mapId\":\".shanghai\",\"schemaVersion\":1,\"target\":{"
      "\"formatVersion\":1,\"minFirmwareVersion\":\"0.0.0\","
      "\"renderer\":\"esp32-fmb\"}}";
  VerifiedMapStreamManifest manifest;
  MapStreamHeader header;
  header.fileCount = 1;
  header.payloadBytes = kPayload0.size();
  assert(map_transfer::parseMapStreamManifest(manifestText, header,
                                              manifest.manifest));
  manifest.manifestReceipt = map_transfer::mapStreamManifestReceipt(
      reinterpret_cast<const uint8_t *>(manifestText.data()),
      manifestText.size());
  manifest.signedManifestReceipt = std::string(64, '7');
  manifest.payloadBytes = kPayload0.size();
  MapStreamInstallSession session(root, "edge-map-id", {1, 10000});
  assert(session.onManifest(manifest, manifestText));
  MapStreamFileView file;
  assert(map_transfer::mapStreamFileView(manifest.manifest, manifestText, 0,
                                         file));
  assert(session.onFileBegin(file, 0) == MapStreamFileAction::VerifyAndConsume);
  assert(session.onFileData(
      file, reinterpret_cast<const uint8_t *>(kPayload0.data()),
      kPayload0.size()));
  assert(session.onFileEnd(file, 0));
  assert(session.onComplete(manifest));
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap("edge-map-id").ok);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == ".shanghai");
}

void testCrashBoundariesRemainRetryableWithMonotonicFinalization() {
  const auto manifest = verified();
  struct FinalizationFault {
    FaultOperation operation;
    const char *path;
    uint8_t completed;
  };
  const std::array<FinalizationFault, 11> faults = {{
      {FaultOperation::Rename, ".stream-checkpoint", 0},
      {FaultOperation::SyncDirectory, ".stream-checkpoint", 0},
      {FaultOperation::Rename, ".manifest.json", 1},
      {FaultOperation::SyncDirectory, ".manifest.json", 1},
      {FaultOperation::Rename, ".verified.sha256", 2},
      {FaultOperation::SyncDirectory, ".verified.sha256", 2},
      {FaultOperation::Rename, ".ready", 3},
      {FaultOperation::SyncDirectory, ".ready", 3},
      {FaultOperation::Rename, ".pending-stream-activation.json", 4},
      {FaultOperation::SyncDirectory, ".pending-stream-activation.json", 4},
      {FaultOperation::Remove, ".installing", 5},
  }};
  for (size_t index = 0; index < faults.size(); index++) {
    const std::string root = tempRoot();
    assert(::system(("mkdir -p " + root + "/VECTMAP").c_str()) == 0);
    writeFile(root + "/VECTMAP/active-map.json",
              "{\"mapId\":\"old\",\"root\":\"/VECTMAP\"}\n");
    auto storage = std::make_shared<FaultInjectingStorage>(
        faults[index].operation, faults[index].path);
    MapStreamInstallSession failing(root, "finalize-" + std::to_string(index),
                                    {UINT64_MAX, UINT64_MAX}, {}, storage);
    assert(failing.onManifest(manifest, kManifest));
    assert(consumeAll(failing, manifest));
    assert(!failing.onComplete(manifest));
    assert(storage->fired());
    assert(failing.snapshot().state == MapStreamInstallState::Failed);
    assert(failing.snapshot().step() == 2);
    assert(failing.snapshot().finalizationCompleted == faults[index].completed);
    assert(failing.snapshot().progress() ==
           static_cast<uint8_t>((faults[index].completed * 100U) / 6U));
    assert(readFile(root + "/VECTMAP/active-map.json").find("old") !=
           std::string::npos);

    // Recovery itself is interruptible. Reapply every named fault on three
    // consecutive recovery passes before allowing a successful completion.
    for (unsigned pass = 0; pass != 3; ++pass) {
      auto interruptedStorage = std::make_shared<FaultInjectingStorage>(
          faults[index].operation, faults[index].path);
      MapStreamInstallSession interrupted(
          root, "finalize-" + std::to_string(index),
          {UINT64_MAX, UINT64_MAX}, {}, interruptedStorage);
      assert(interrupted.onManifest(manifest, kManifest));
      assert(consumeAll(interrupted, manifest));
      assert(!interrupted.onComplete(manifest));
      assert(interruptedStorage->fired());
      assert(readFile(root + "/VECTMAP/active-map.json").find("old") !=
             std::string::npos);
    }
    MapStreamInstallSession retry(root, "finalize-" + std::to_string(index),
                                  {1, 10000});
    assert(retry.onManifest(manifest, kManifest));
    assert(consumeAll(retry, manifest));
    assert(retry.onComplete(manifest));
    assert(retry.snapshot().progress() == 100);
  }

  for (const FaultOperation operation :
       {FaultOperation::Write, FaultOperation::SyncFile,
        FaultOperation::CloseFile, FaultOperation::Rename,
        FaultOperation::SyncDirectory}) {
    const std::string root = tempRoot();
    auto storage = std::make_shared<FaultInjectingStorage>(
        operation,
        operation == FaultOperation::Rename ||
                operation == FaultOperation::SyncDirectory
            ? "0.fmb"
            : ".part");
    MapStreamInstallSession failing(root, "file-boundary", {1, 10000}, {},
                                    storage);
    assert(failing.onManifest(manifest, kManifest));
    const MapStreamFileView file = fileView(manifest, 0);
    assert(failing.onFileBegin(file, 0) ==
           MapStreamFileAction::VerifyAndConsume);
    // A file smaller than the write buffer reaches the card at its end.
    assert(failing.onFileData(
        file, reinterpret_cast<const uint8_t *>(kPayload0.data()),
        kPayload0.size()));
    assert(!failing.onFileEnd(file, 0));
    assert(failing.snapshot().errorCode ==
           (operation == FaultOperation::Write ? "stream_file_write"
            : operation == FaultOperation::SyncFile ||
                    operation == FaultOperation::CloseFile
                ? "stream_file_sync"
                : "stream_file_publish"));
    assert(storage->fired());
    assert(failing.snapshot().state == MapStreamInstallState::Failed);
    assert(failing.snapshot().step() == 1);
  }
}

std::string largeTextBlock(size_t polylines) {
  std::string payload =
      "Polygons:0\nPolylines:" + std::to_string(polylines) + "\n";
  for (size_t index = 0; index != polylines; ++index)
    payload += "0x5678\n2\n14\nbbox:0,0,5,6\ncoords:0,0;5,6;\n";
  return payload;
}

// What the TLS adapter delivered per 16 KiB record before and after the read
// size stopped following available().
bool feedInSlices(MapStreamInstallSession &session, const MapStreamFileView &file,
                  const std::string &payload, const std::vector<size_t> &slices) {
  for (size_t offset = 0, slice = 0; offset != payload.size(); ++slice) {
    const size_t count =
        std::min(payload.size() - offset, slices[slice % slices.size()]);
    if (!session.onFileData(
            file, reinterpret_cast<const uint8_t *>(payload.data()) + offset, count))
      return false;
    offset += count;
  }
  return true;
}

void testPayloadReachesTheCardInAlignedBlocks() {
  static_assert(map_transfer::mapStreamWriteBufferBytes(58000, 45000, 8192) == 8192);
  // Too little internal memory lowers the size and finally writes directly.
  static_assert(map_transfer::mapStreamWriteBufferBytes(40000, 45000, 8192) == 4096);
  static_assert(map_transfer::mapStreamWriteBufferBytes(58000, 18500, 8192) == 2048);
  static_assert(map_transfer::mapStreamWriteBufferBytes(34000, 45000, 8192) == 0);
  static_assert(map_transfer::mapStreamWriteBufferBytes(58000, 16384, 8192) == 0);
  static_assert(map_transfer::mapStreamWriteBufferBytes(58000, 45000, 0) == 0);

  const auto manifest = verified();
  const std::string large = largeTextBlock(1500);
  assert(large.size() > 3 * 16384 && large.size() % 512 != 0);
  for (const size_t maximum : {size_t(8192), size_t(4096), size_t(2048), size_t(0)}) {
    const std::string root = tempRoot();
    auto storage = std::make_shared<FaultInjectingStorage>(FaultOperation::Write, "never");
    MapStreamInstallSession session(root, "aligned", {UINT64_MAX, UINT64_MAX}, {}, storage);
    session.setMaximumWriteBufferBytes(maximum);
    assert(session.onManifest(manifest, kManifest));
    assert(session.snapshot().writeBufferBytes == maximum);
    storage->writes.clear();
    storage->createdDirectories.clear();
    consumeFile(session, manifest, 0, kPayload0, MapStreamFileAction::VerifyAndConsume);
    consumeFile(session, manifest, 1, kPayload1, MapStreamFileAction::VerifyAndConsume);
    const auto file = fileView(manifest, 2);
    assert(session.onFileBegin(file, 2) == MapStreamFileAction::VerifyAndConsume);
    const std::vector<size_t> slices = {1, 4096, 4096, 4096, 4095};
    assert(feedInSlices(session, file, large, slices));
    assert(session.onFileEnd(file, 2));

    // The three files share one folder.
    assert(storage->createdDirectories.size() == 1);
    std::vector<size_t> sizes;
    for (const auto &[path, size] : storage->writes)
      if (path.size() > 10 && path.compare(path.size() - 10, 10, "2.fmp.part") == 0)
        sizes.push_back(size);
    if (maximum == 0) {
      assert(sizes.front() == 1);
    } else {
      for (size_t index = 0; index + 1 < sizes.size(); ++index)
        assert(sizes[index] == maximum);
      assert(sizes.size() == (large.size() + maximum - 1) / maximum);
    }
    assert(session.snapshot().sdWrites == sizes.size() + 2);
    assert(session.snapshot().bytesWritten == large.size() + 16);
    const std::string folder = root + "/VECTMAP/.maps/aligned/+0000+0000/";
    assert(readFile(folder + "0.fmb") == kPayload0);
    assert(readFile(folder + "1.fmb") == kPayload1);
    assert(readFile(folder + "2.fmp") == large);
    assert(session.onComplete(manifest));
    std::filesystem::remove_all(root);
  }

  // Borrowed memory is used instead of the heap, holds all of the payload's
  // way to the card, and goes back once: after the last file, after a failed
  // upload, and when an unfinished session is destroyed.
  static int borrowed, returned;
  static bool available;
  static std::vector<uint8_t> spare(map_transfer::kMapStreamWriteBufferBytes);
  borrowed = returned = 0;
  available = true;
  const map_transfer::MapStreamWriteMemoryLoan loan{
      []() -> uint8_t * {
        borrowed += available;
        return available ? spare.data() : nullptr;
      },
      [] { ++returned; }};
  enum class Ending { Complete, Abort, Destroy };
  for (const Ending ending : {Ending::Complete, Ending::Abort, Ending::Destroy}) {
    const std::string root = tempRoot();
    const int before = returned;
    {
      auto storage = std::make_shared<FaultInjectingStorage>(FaultOperation::Write, "never");
      MapStreamInstallSession session(root, "borrowed", {UINT64_MAX, UINT64_MAX}, {}, storage);
      session.setWriteMemoryLoan(loan);
      assert(session.onManifest(manifest, kManifest));
      assert(session.snapshot().writeBufferBytes == spare.size());
      consumeFile(session, manifest, 0, kPayload0, MapStreamFileAction::VerifyAndConsume);
      consumeFile(session, manifest, 1, kPayload1, MapStreamFileAction::VerifyAndConsume);
      assert(std::equal(kPayload1.begin(), kPayload1.end(), spare.begin()));
      const auto file = fileView(manifest, 2);
      assert(session.onFileBegin(file, 2) == MapStreamFileAction::VerifyAndConsume);
      assert(feedInSlices(session, file, large, {4096}));
      assert(returned == before);
      if (ending == Ending::Complete) {
        assert(session.onFileEnd(file, 2));
        assert(readFile(root + "/VECTMAP/.maps/borrowed/+0000+0000/2.fmp") == large);
        assert(session.onComplete(manifest));
        assert(returned == before + 1);
      } else if (ending == Ending::Abort) {
        session.onAbort(map_transfer::MapStreamParserError::Truncated);
        assert(returned == before + 1);
      }
    }
    assert(returned == before + 1);
    std::filesystem::remove_all(root);
  }
  assert(borrowed == 3);
  // Nothing to spare: the heap serves as before, and nothing goes back.
  available = false;
  {
    const std::string root = tempRoot();
    MapStreamInstallSession session(root, "own", {UINT64_MAX, UINT64_MAX});
    session.setWriteMemoryLoan(loan);
    assert(session.onManifest(manifest, kManifest));
    assert(session.snapshot().writeBufferBytes == map_transfer::kMapStreamWriteBufferBytes);
    session.onAbort(map_transfer::MapStreamParserError::Truncated);
    std::filesystem::remove_all(root);
  }
  assert(borrowed == 3 && returned == 3);

  // A failing card ends the upload during the file, publishes nothing, and
  // leaves no payload of the failed attempt to the next one.
  const std::string root = tempRoot();
  auto broken = std::make_shared<FaultInjectingStorage>(FaultOperation::Write, "2.fmp.part");
  MapStreamInstallSession session(root, "broken", {1, UINT64_MAX}, {}, broken);
  assert(session.onManifest(manifest, kManifest));
  consumeFile(session, manifest, 0, kPayload0, MapStreamFileAction::VerifyAndConsume);
  consumeFile(session, manifest, 1, kPayload1, MapStreamFileAction::VerifyAndConsume);
  const auto file = fileView(manifest, 2);
  assert(session.onFileBegin(file, 2) == MapStreamFileAction::VerifyAndConsume);
  assert(!feedInSlices(session, file, large, {4096}));
  assert(session.snapshot().errorCode == "stream_file_write");
  assert(session.snapshot().durableFilePrefix == 2);
  const std::string destination =
      root + "/VECTMAP/.maps/broken/+0000+0000/2.fmp";
  session.onAbort(map_transfer::MapStreamParserError::ConsumerRejected);
  assert(!exists(destination) && !exists(destination + ".part"));

  MapStreamInstallSession partial(root, "broken", {1, UINT64_MAX});
  assert(partial.onManifest(manifest, kManifest));
  consumeFile(partial, manifest, 0, kPayload0, MapStreamFileAction::VerifyAndConsume);
  consumeFile(partial, manifest, 1, kPayload1, MapStreamFileAction::VerifyAndConsume);
  assert(partial.onFileBegin(file, 2) == MapStreamFileAction::VerifyAndConsume);
  assert(partial.onFileData(file, reinterpret_cast<const uint8_t *>(large.data()), 100));
  assert(partial.snapshot().bytesWritten == 0); // Buffered, so not on the card.
  assert(partial.onManifest(manifest, kManifest));
  assert(consumeAll(partial, manifest));
  assert(partial.onComplete(manifest));
  assert(readFile(destination) == kPayload2);
  std::filesystem::remove_all(root);
}

void testTimeSplitIsInTheStatus() {
  uint64_t now = 0;
  const std::string root = tempRoot();
  const auto manifest = verified();
  // Every clock read is one millisecond later, so each timed step counts.
  MapStreamInstallSession session(root, "timing", {1, UINT64_MAX}, [&] { return ++now; });
  assert(session.onManifest(manifest, kManifest));
  assert(consumeAll(session, manifest));
  session.setTransportTimings({5000, 3000, 41, 700, 500, 1200});
  const auto &snapshot = session.snapshot();
  assert(snapshot.validationMilliseconds == 3 && snapshot.sdWriteMilliseconds == 3 &&
         snapshot.sdWrites == 3 && snapshot.fileCommitMilliseconds >= 3 &&
         snapshot.checkpointMilliseconds == 3);
  assert(snapshot.hashMilliseconds() ==
         1200 - 3 - 3 - snapshot.fileCommitMilliseconds - 3);
  const std::string json = snapshot.json();
  for (const char *expected :
       {"\"streamMilliseconds\":5000", "\"networkWaitMilliseconds\":3000",
        "\"networkReads\":700", "\"longestNetworkWaitMilliseconds\":41",
        "\"decryptMilliseconds\":500", "\"validationMilliseconds\":3",
        "\"sdWrites\":3", "\"writeBufferBytes\":8192", "\"sdWriteMilliseconds\":3"})
    assert(json.find(expected) != std::string::npos);
  assert(snapshot.json(true).find("timings") == std::string::npos);
  // Feeding can round below the sum of the separately timed steps.
  session.setTransportTimings({1, 0, 0, 0, 0, 1});
  assert(session.snapshot().hashMilliseconds() == 0);
  std::filesystem::remove_all(root);
}

struct SimulatedInstallerPowerCut {};
class MutationCrashInstaller final : public MapTransferInstaller {
public:
  MutationCrashInstaller(const std::string &root, size_t cut = SIZE_MAX,
                         bool rejectReplace = false)
      : MapTransferInstaller(root), root_(root), image_(tempRoot()), cut_(cut),
        rejectReplace_(rejectReplace) {}
  ~MutationCrashInstaller() { std::filesystem::remove_all(image_); }
  mutable size_t mutations = 0;
  void restoreCutImage() const {
    std::filesystem::remove_all(root_);
    std::filesystem::copy(image_, root_, std::filesystem::copy_options::recursive);
  }
protected:
  int renameStoragePath(const char *from, const char *to) const override {
    // FAT commonly refuses a replacing rename. Force the real backup/restore
    // branch instead of assuming host POSIX replacement covers that branch.
    if (rejectReplace_ && exists(to)) {
      storageMutationBoundary("rename", to, false);
      storageMutationBoundary("rename", to, true);
      return -1;
    }
    return MapTransferInstaller::renameStoragePath(from, to);
  }
  void storageMutationBoundary(const char *, const std::string &, bool) const override {
    if (mutations++ != cut_) return;
    // Snapshot before stack unwinding flushes streams, then restore this
    // image after catching the cut, so destructors cannot mask missing sync.
    std::filesystem::remove_all(image_);
    std::filesystem::copy(root_, image_, std::filesystem::copy_options::recursive);
    throw SimulatedInstallerPowerCut{};
  }
private:
  std::string root_, image_;
  size_t cut_;
  bool rejectReplace_;
};

void testEveryInstallerMutationAndInterruptedRecovery() {
  size_t totalCuts = 0;
  for (const bool rejectReplace : {false, true}) {
  for (const bool replacement : {false, true}) {
    const std::string baseline = tempRoot();
    if (replacement) {
      prepareReadyRoot(baseline, "previous");
      MapTransferInstaller installer(baseline);
      assert(installer.activateReadyStreamMap("previous").ok);
    }
    prepareReadyRoot(baseline, "candidate");
    auto clone = [&]() {
      const auto root = tempRoot();
      std::filesystem::copy(baseline, root, std::filesystem::copy_options::recursive |
                            std::filesystem::copy_options::overwrite_existing);
      return root;
    };
    const std::string completeRoot = clone();
    MutationCrashInstaller complete(completeRoot, SIZE_MAX, rejectReplace);
    assert(complete.activateReadyStreamMap("candidate").ok);
    const size_t mutationCount = complete.mutations;
    assert(mutationCount > 10);
    for (size_t cut = 0; cut != mutationCount; ++cut) {
      const std::string root = clone();
      MutationCrashInstaller interrupted(root, cut, rejectReplace);
      bool cutReached = false;
      try { (void)interrupted.activateReadyStreamMap("candidate"); }
      catch (const SimulatedInstallerPowerCut &) {
        interrupted.restoreCutImage();
        cutReached = true;
      }
      assert(cutReached);
      ++totalCuts;
      for (size_t pass = 0; pass != 3; ++pass) {
        MutationCrashInstaller recovery(root, pass, rejectReplace);
        try { (void)recovery.recoverInterruptedActivation(); }
        catch (const SimulatedInstallerPowerCut &) { recovery.restoreCutImage(); }
      }
      MapTransferInstaller recovered(root);
      for (unsigned pass = 0; pass != 3; ++pass)
        (void)recovered.recoverInterruptedActivation();
      ActiveMapSelection selected;
      const auto selection = recovered.readActiveMap(selected);
      if (replacement) assert(selection.ok);
      if (selection.ok) {
        assert(selected.sessionId == "previous" || selected.sessionId == "candidate");
        assert(readFile(root + selected.root + "/+0000+0000/0.fmb") == kPayload0);
        assert(readFile(root + selected.root + "/+0000+0000/1.fmb") == kPayload1);
      }
      std::filesystem::remove_all(root);
    }
    std::filesystem::remove_all(completeRoot);
    std::filesystem::remove_all(baseline);
  }
  }
  std::cout << "installer mutation cuts exercised=" << totalCuts << "\n";
}

void testSuccessfulReadbackDoesNotProvePowerDurability() {
  for (const bool replacement : {false, true}) {
    const std::string root = tempRoot();
    std::filesystem::create_directories(root + "/VECTMAP");
    const std::string oldPointer = "{\"mapId\":\"old\",\"root\":\"/VECTMAP\"}\n";
    if (replacement) writeFile(root + "/VECTMAP/active-map.json", oldPointer);
    auto storage = std::make_shared<ReadVisibleNotPowerDurableStorage>(root);
    const auto manifest = verified();
    {
      MapStreamInstallSession session(root, "volatile-ready", {1, 10000}, {}, storage);
      assert(session.onManifest(manifest, kManifest));
      assert(consumeAll(session, manifest));
      assert(session.onComplete(manifest));
      assert(exists(session.inactiveRoot() + "/.ready"));
      assert(readFile(session.inactiveRoot() + "/.manifest.json") == kManifest);
    }
    // Three independent cold recoveries must not turn vanished prepared work
    // into an installed result. First install is allowed to retain no map.
    for (unsigned recovery = 0; recovery != 3; ++recovery) {
      storage->powerCut();
      MapStreamInstallSnapshot snapshot;
      assert(map_transfer::readRecoverableMapStreamInstall(root, snapshot) ==
             MapStreamRecoveryResult::None);
      assert(!exists(root + "/VECTMAP/.maps/volatile-ready/.ready"));
      if (replacement) assert(readFile(root + "/VECTMAP/active-map.json") == oldPointer);
      else assert(!exists(root + "/VECTMAP/active-map.json"));
    }
  }
}

void testLargeDirectoryCleanupStreamsEntries() {
  const std::string root = tempRoot();
  const auto manifest = verified();
  MapStreamInstallSession session(root, "large-directory",
                                  {UINT64_MAX, UINT64_MAX});
  assert(session.onManifest(manifest, kManifest));
  assert(consumeAll(session, manifest));
  const std::string tile = session.inactiveRoot() + "/+0000+0000";
  for (size_t index = 0; index < 1024; index++) {
    const std::string suffix = index % 64 == 0 ? ".part" : ".aux";
    writeFile(tile + "/resource-" + std::to_string(index) + suffix, "x");
  }
  assert(session.onComplete(manifest));
  for (size_t index = 0; index < 1024; index += 64) {
    assert(!exists(tile + "/resource-" + std::to_string(index) + ".part"));
  }
  assert(exists(tile + "/resource-1.aux"));
}

void testTransportIndependentReceiverOwnsExactBodyLifecycle() {
  const auto fixture = readGoldenFixture();
  const std::vector<uint8_t> stream = decodeHex(fixture.at("stream_hex"));
  const std::vector<uint8_t> publicKey =
      decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01", publicKey.data(), publicKey.size()));

  const std::string root = tempRoot();
  std::vector<MapStreamInstallSnapshot> progressSnapshots;
  MapStreamReceiver receiver(trust, root, "http-golden", stream.size(),
                             "9.0.0", 1024 * 1024, {}, {}, {},
                             [&](const MapStreamInstallSnapshot &snapshot) {
                               progressSnapshots.push_back(snapshot);
                             });
  for (size_t index = 0; index < stream.size(); index++)
    assert(receiver.feed(&stream[index], 1));
  const auto result = receiver.finish();
  assert(result.ok);
  assert(result.code == "stream_ready");
  assert(receiver.snapshot().state == MapStreamInstallState::Ready);
  assert(readFile(root +
                  "/VECTMAP/.maps/http-golden/+0000+0000/0_0.fmb") ==
         std::string("FMB\x01\0\0\0\0", 8));
  assert(exists(root + "/VECTMAP/.pending-stream-activation.json"));
  uint8_t previousFinalization = 0;
  bool sawFinalizing = false;
  for (const MapStreamInstallSnapshot &snapshot : progressSnapshots) {
    if (snapshot.step() != 2)
      continue;
    sawFinalizing = true;
    assert(snapshot.finalizationCompleted >= previousFinalization);
    previousFinalization = snapshot.finalizationCompleted;
  }
  assert(sawFinalizing);
  assert(previousFinalization == 6);

  MapStreamReceiver truncated(trust, root, "http-truncated", stream.size(),
                              "9.0.0", 1024 * 1024);
  assert(truncated.feed(stream.data(), stream.size() - 1));
  const auto paused = truncated.finish();
  assert(!paused.ok);
  assert(paused.httpStatus == 408);
  assert(truncated.snapshot().state == MapStreamInstallState::Paused);

  map_transfer::MapStreamTrustStore emptyTrust;
  MapStreamReceiver untrusted(emptyTrust, root, "http-untrusted",
                              stream.size(), "9.0.0", 1024 * 1024);
  assert(!untrusted.feed(stream.data(), stream.size()));
  const auto rejected = untrusted.finish();
  assert(!rejected.ok);
  assert(rejected.httpStatus == 400);
  assert(rejected.code == "stream_signing_key_unknown");
}

// Deterministic barriers invoke the actual receiver and commit policy. No
// scheduling sleeps: revocation is placed on each side of the grant boundary.
void testReceiverCommitCancellationBarriers() {
  const auto fixture = readGoldenFixture();
  const auto stream = decodeHex(fixture.at("stream_hex"));
  const auto publicKey = decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01", publicKey.data(), publicKey.size()));
  {
    const auto root = tempRoot();
    MapStreamReceiver wrongLength(trust, root, "wrong-length", stream.size() + 1,
                                  "9.0.0", 1024 * 1024);
    assert(!wrongLength.feed(stream.data(), stream.size()));
    assert(!wrongLength.readyToFinish());
    assert(!wrongLength.abort().ok);
    assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
  }
  {
    const auto root = tempRoot();
    auto corrupt = stream;
    corrupt.back() ^= 1;
    MapStreamReceiver wrongHash(trust, root, "wrong-hash", stream.size(),
                                "9.0.0", 1024 * 1024);
    assert(!wrongHash.feed(corrupt.data(), corrupt.size()));
    assert(!wrongHash.readyToFinish());
    assert(!wrongHash.abort().ok);
    assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
  }
  for (int barrier = 0; barrier != 4; ++barrier) {
    const auto root = tempRoot();
    device_transfer::commit_boundary_policy::Boundary boundary;
    bool authorized = true;
    bool revokedDuringFinalization = false;
    MapStreamReceiver receiver(trust, root, "barrier", stream.size(),
                               "9.0.0", 1024 * 1024, {}, {}, {},
        [&](const MapStreamInstallSnapshot &snapshot) {
          if (barrier == 3 && snapshot.state == MapStreamInstallState::Finalizing) {
            authorized = false;
            boundary.closeAdmission(true);
            revokedDuringFinalization = true;
            assert(boundary.active());
          }
        });
    const auto received = barrier == 0 ? stream.size() - 1 : stream.size();
    assert(receiver.feed(stream.data(), received));
    assert(receiver.readyToFinish() == (barrier != 0));
    assert(!exists(root + "/VECTMAP/.maps/barrier/.ready"));
    assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
    if (barrier <= 1)
      authorized = false; // before last byte / after last byte before grant
    const auto grant = receiver.readyToFinish()
        ? boundary.begin(authorized, true, true, "barrier",
                         receiver.snapshot().signedManifestReceipt) : 0;
    if (grant == 0) {
      assert(!receiver.abort().ok);
      assert(!receiver.readyToFinish());
      assert(!receiver.finish().ok); // abort is sticky, never onComplete
      assert(!exists(root + "/VECTMAP/.maps/barrier/.ready"));
      assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
      MapTransferInstaller recovery(root);
      assert(recovery.recoverInterruptedActivation().ok);
      map_transfer::ActiveMapSelection selected;
      assert(!recovery.readActiveMap(selected).ok);
    } else {
      if (barrier == 2) {
        authorized = false; // grant-first, revocation before finalization
        boundary.closeAdmission(true);
      }
      assert(boundary.owns(grant));
      assert(receiver.finish().ok);
      assert(barrier != 3 || revokedDuringFinalization);
      assert(exists(root + "/VECTMAP/.maps/barrier/.ready"));
      assert(exists(root + "/VECTMAP/.pending-stream-activation.json"));
      MapTransferInstaller recovery(root);
      assert(recovery.recoverPendingStreamActivation().ok);
      map_transfer::ActiveMapSelection selected;
      assert(recovery.readActiveMap(selected).ok);
      assert(selected.sessionId == "barrier");
      assert(boundary.end(grant));
      assert(!boundary.end(grant));
    }
  }
}

void testDeviceBoundOperationActivationAndReceipt() {
  namespace op=map_transfer::operation;
  const auto fixture=readGoldenFixture();
  const auto stream=decodeHex(fixture.at("stream_hex"));
  const auto publicKey=decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01",publicKey.data(),publicKey.size()));
  const auto root=tempRoot(); const std::string device(32,'a'), operation(32,'1');
  MapStreamReceiver receiver(trust,root,"operation-session",stream.size(),"9.0.0",
                             1024*1024,{},{},{},{},operation);
  assert(receiver.feed(stream.data(),stream.size()));
  assert(receiver.readyToFinish());
  const auto snapshot=receiver.snapshot();
  map_transfer::Sha256Hasher hash; hash.update(stream.data(),stream.size());
  op::Identity identity{device,operation,snapshot.manifestReceipt,
      snapshot.signedManifestReceipt,hash.finalHex(),stream.size(),snapshot.sessionId,snapshot.mapId};
  map_transfer::MapOperationStorage storage(root); op::Store ledger(storage,device);
  assert(ledger.restore()==op::Result::Ok);
  assert(ledger.initializeAdmission(100)==op::Result::Ok);
  assert(ledger.admit(identity,ledger.admissionRevision())==op::Result::Ok);
  // Upload completion creates only nonactivatable prepared metadata.
  assert(receiver.finish().ok);
  assert(receiver.snapshot().state==MapStreamInstallState::Prepared);
  assert(exists(root+"/VECTMAP/.maps/operation-session/.operation-prepared"));
  assert(!exists(root+"/VECTMAP/.maps/operation-session/.operation-ready"));
  assert(!exists(root+"/VECTMAP/.pending-stream-activation.json"));
  assert(ledger.prepare(identity)==op::Result::Ok);
  assert(!exists(root+"/VECTMAP/.maps/operation-session/.ready"));
  MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
  assert(installer.recoverPendingStreamActivation().ok);
  assert(!installer.promotePreparedOperation(identity.session,identity.operation).ok);
  ActiveMapSelection selected; assert(!installer.readActiveMap(selected).ok);
  assert(ledger.accept(identity)==op::Result::Ok);
  MapTransferInstaller beforeOwnershipInit(root);
  assert(!beforeOwnershipInit.promotePreparedOperation(identity.session,identity.operation).ok);
  MapTransferInstaller otherDevice(root); otherDevice.setOperationDeviceID(std::string(32,'f'));
  assert(!otherDevice.promotePreparedOperation(identity.session,identity.operation).ok);
  assert(installer.promotePreparedOperation(identity.session,identity.operation).ok);
  // Reproduce a real crash after pointer rename but before cleanup/renderer:
  // main's early installer must bind immutable device identity and recover the
  // exact transaction BEFORE it exposes that pointer to the renderer.
  struct BootCut {};
  class InterruptedPointerInstaller final : public MapTransferInstaller {
  public:
    using MapTransferInstaller::MapTransferInstaller;
  protected:
    void storageMutationBoundary(const char *operation,const std::string &path,
                                 bool after) const override {
      if (after && std::string(operation)=="rename" &&
          path.size()>=24 && path.substr(path.size()-24)=="/VECTMAP/active-map.json")
        throw BootCut{};
    }
  };
  InterruptedPointerInstaller interrupted(root);
  interrupted.setOperationDeviceID(device);
  bool powerCut=false;
  try { (void)interrupted.activateReadyStreamMap(identity.session); }
  catch (const BootCut &) { powerCut=true; }
  assert(powerCut);
  assert(exists(root+"/VECTMAP/.activation-transaction.json"));
  assert(!beforeOwnershipInit.recoverInterruptedActivation().ok);
  assert(!otherDevice.recoverInterruptedActivation().ok);
  MapTransferInstaller mainBootInstaller(root);
  mainBootInstaller.setOperationDeviceID(device);
  assert(mainBootInstaller.recoverInterruptedActivation().ok);
  assert(mainBootInstaller.readActiveMap(selected).ok);
  assert(selected.sessionId==identity.session);
  assert(selected.manifestReceipt==identity.manifest);
  assert(exists(root+"/VECTMAP/.activation-transaction.json"));
  assert(!exists(root+"/VECTMAP/.maps/operation-session/.activation-consumed"));
  assert(!mainBootInstaller.finalizeOperation(identity.session,identity.operation).ok);
  op::Record receipt;
  op::Store rebooted(storage,device); assert(rebooted.restore()==op::Result::Ok);
  assert(rebooted.query(identity,receipt)==op::Result::Ok);
  assert(receipt.phase==op::Phase::Accepted); // pointer is NOT installed
  assert(rebooted.rendererAcknowledged(identity,selected.manifestReceipt,
                                      selected.signedManifestReceipt)==op::Result::Ok);
  op::Store finalBoot(storage,device); assert(finalBoot.restore()==op::Result::Ok);
  assert(finalBoot.query(identity,receipt)==op::Result::Ok && receipt.phase==op::Phase::Installed);
  assert(exists(root+"/VECTMAP/.activation-transaction.json"));
  assert(mainBootInstaller.finalizeOperation(identity.session,identity.operation).ok);
  assert(!exists(root+"/VECTMAP/.activation-transaction.json"));
  assert(!exists(root+"/VECTMAP/.pending-stream-activation.json"));
  assert(map_transfer::operationReceiptJson(receipt).find("\"phase\":\"installed\"")!=std::string::npos);
  // The copied card retains usable signed map content, never local operation authority.
  assert(otherDevice.readActiveMap(selected).ok);
  op::Store foreign(storage,std::string(32,'f')); assert(foreign.restore()==op::Result::ForeignDevice);
}

void testExplicitOperationPromotionAndTerminalCrashBoundaries() {
  namespace op=map_transfer::operation;
  const auto fixture=readGoldenFixture();
  const auto stream=decodeHex(fixture.at("stream_hex"));
  const auto publicKey=decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01",publicKey.data(),publicKey.size()));
  const std::string device(32,'a'), operation(32,'2'), session="explicit-operation";
  size_t promotionCuts=0, terminalCuts=0;
  for (bool replacement : {false,true}) {
    const auto baseline=tempRoot();
    if (replacement) {
      prepareReadyRoot(baseline,"previous-operation");
      MapTransferInstaller previous(baseline);
      assert(previous.activateReadyStreamMap("previous-operation").ok);
    }
    MapStreamReceiver receiver(trust,baseline,session,stream.size(),"9.0.0",1024*1024,{},{},{},{},operation);
    assert(receiver.feed(stream.data(),stream.size()) && receiver.readyToFinish());
    assert(receiver.finish().ok && receiver.snapshot().state==MapStreamInstallState::Prepared);
    const auto snapshot=receiver.snapshot();
    map_transfer::Sha256Hasher hash; hash.update(stream.data(),stream.size());
    op::Identity identity{device,operation,snapshot.manifestReceipt,snapshot.signedManifestReceipt,
                         hash.finalHex(),stream.size(),session,snapshot.mapId};
    map_transfer::MapOperationStorage disk(baseline); op::Store store(disk,device);
    assert(store.restore()==op::Result::Ok && store.initializeAdmission(100)==op::Result::Ok);
    assert(store.admit(identity,store.admissionRevision())==op::Result::Ok);
    assert(store.prepare(identity)==op::Result::Ok);
    const auto clone=[&](const std::string &source) {
      const auto root=tempRoot();
      std::filesystem::copy(source,root,std::filesystem::copy_options::recursive |
                                        std::filesystem::copy_options::overwrite_existing);
      return root;
    };
    // Reboot and lost preparation response can only reveal Prepared. Neither
    // .ready, pending nor consumed exists, and no recovery pass activates it.
    for (unsigned pass=0;pass<3;++pass) {
      MapTransferInstaller boot(baseline); boot.setOperationDeviceID(device);
      assert(boot.recoverInterruptedActivation().ok);
      assert(boot.recoverPendingStreamActivation().ok);
      ActiveMapSelection active;
      const auto selected=boot.readActiveMap(active);
      assert(replacement ? selected.ok && active.sessionId=="previous-operation" : !selected.ok);
      assert(!exists(baseline+"/VECTMAP/.maps/"+session+"/.operation-ready"));
    }
    // Cancel-first is durable, idempotent, and forbids all later promotion.
    const auto cancelledRoot=clone(baseline);
    map_transfer::MapOperationStorage cancelledDisk(cancelledRoot); op::Store cancelled(cancelledDisk,device);
    assert(cancelled.restore()==op::Result::Ok && cancelled.cancel(identity)==op::Result::Ok);
    assert(cancelled.cancel(identity)==op::Result::Replay);
    assert(cancelled.accept(identity)==op::Result::NotAccepted);
    MapTransferInstaller cancelledInstaller(cancelledRoot); cancelledInstaller.setOperationDeviceID(device);
    assert(!cancelledInstaller.promotePreparedOperation(session,operation).ok);
    assert(!exists(cancelledRoot+"/VECTMAP/.pending-stream-activation.json"));
    assert(store.accept(identity)==op::Result::Ok);
    assert(store.cancel(identity)==op::Result::TooLate);
    // The baseline now models an immediate reset AFTER accepted intent but
    // BEFORE any ready/pending mutation. Every recovery starts from this disk.
    for (bool rejectReplace : {false,true}) {
      const auto probeRoot=clone(baseline);
      MutationCrashInstaller probe(probeRoot,SIZE_MAX,rejectReplace); probe.setOperationDeviceID(device);
      assert(probe.promotePreparedOperation(session,operation).ok);
      const size_t mutations=probe.mutations;
      assert(mutations>0);
      for (size_t cut=0;cut<mutations;++cut) {
        const auto root=clone(baseline);
        MutationCrashInstaller interrupted(root,cut,rejectReplace); interrupted.setOperationDeviceID(device);
        bool reached=false;
        try { (void)interrupted.promotePreparedOperation(session,operation); }
        catch (const SimulatedInstallerPowerCut &) { interrupted.restoreCutImage(); reached=true; }
        assert(reached); ++promotionCuts;
        for (size_t pass=0;pass<3;++pass) {
          MutationCrashInstaller recovery(root,pass,rejectReplace); recovery.setOperationDeviceID(device);
          try { (void)recovery.promotePreparedOperation(session,operation); }
          catch (const SimulatedInstallerPowerCut &) { recovery.restoreCutImage(); }
        }
        MapTransferInstaller recovered(root); recovered.setOperationDeviceID(device);
        assert(recovered.promotePreparedOperation(session,operation).ok);
        assert(recovered.recoverPendingStreamActivation().ok);
        assert(exists(root+"/VECTMAP/.activation-transaction.json"));
        assert(exists(root+"/VECTMAP/.pending-stream-activation.json"));
        assert(!exists(root+"/VECTMAP/.maps/"+session+"/.activation-consumed"));
        assert(!recovered.finalizeOperation(session,operation).ok);
        map_transfer::MapOperationStorage restoredDisk(root); op::Store restored(restoredDisk,device); op::Record receipt;
        assert(restored.restore()==op::Result::Ok && restored.query(identity,receipt)==op::Result::Ok);
        assert(receipt.phase==op::Phase::Accepted);
        assert(restored.rendererAcknowledged(identity,identity.manifest,identity.signedManifest)==op::Result::Ok);
        assert(recovered.finalizeOperation(session,operation).ok);
        assert(!exists(root+"/VECTMAP/.activation-transaction.json"));
        std::filesystem::remove_all(root);
      }
    }
    // Cut each terminal cleanup boundary only AFTER the renderer receipt is
    // durably Installed. Journal evidence survives until then, including reboot.
    const auto terminalBase=clone(baseline);
    MapTransferInstaller selected(terminalBase); selected.setOperationDeviceID(device);
    assert(selected.promotePreparedOperation(session,operation).ok);
    assert(selected.recoverPendingStreamActivation().ok);
    map_transfer::MapOperationStorage terminalDisk(terminalBase); op::Store terminal(terminalDisk,device);
    assert(terminal.restore()==op::Result::Ok);
    assert(terminal.rendererAcknowledged(identity,identity.manifest,identity.signedManifest)==op::Result::Ok);
    const auto cleanupProbeRoot=clone(terminalBase);
    MutationCrashInstaller cleanupProbe(cleanupProbeRoot); cleanupProbe.setOperationDeviceID(device);
    assert(cleanupProbe.finalizeOperation(session,operation).ok);
    for (size_t cut=0;cut<cleanupProbe.mutations;++cut) {
      const auto root=clone(terminalBase);
      MutationCrashInstaller interrupted(root,cut); interrupted.setOperationDeviceID(device);
      bool reached=false;
      try { (void)interrupted.finalizeOperation(session,operation); }
      catch (const SimulatedInstallerPowerCut &) { interrupted.restoreCutImage(); reached=true; }
      assert(reached); ++terminalCuts;
      for (size_t pass=0;pass<3;++pass) {
        MutationCrashInstaller recovery(root,pass); recovery.setOperationDeviceID(device);
        try { (void)recovery.finalizeOperation(session,operation); }
        catch (const SimulatedInstallerPowerCut &) { recovery.restoreCutImage(); }
      }
      MapTransferInstaller recovered(root); recovered.setOperationDeviceID(device);
      assert(recovered.finalizeOperation(session,operation).ok);
      assert(!exists(root+"/VECTMAP/.activation-transaction.json"));
      assert(!exists(root+"/VECTMAP/.pending-stream-activation.json"));
      map_transfer::MapOperationStorage restoredDisk(root); op::Store restored(restoredDisk,device); op::Record receipt;
      assert(restored.restore()==op::Result::Ok && restored.query(identity,receipt)==op::Result::Ok);
      assert(receipt.phase==op::Phase::Installed);
      std::filesystem::remove_all(root);
    }
    // Renderer failure preserves journal until failed receipt is persisted;
    // the next boot can then remove only the rejected, unselected candidate.
    const auto failedRoot=clone(baseline);
    MapTransferInstaller failedInstaller(failedRoot); failedInstaller.setOperationDeviceID(device);
    assert(failedInstaller.promotePreparedOperation(session,operation).ok);
    assert(failedInstaller.recoverPendingStreamActivation().ok);
    assert(failedInstaller.rollbackActiveMap(session).ok);
    assert(exists(failedRoot+"/VECTMAP/.activation-transaction.json"));
    map_transfer::MapOperationStorage failedDisk(failedRoot); op::Store failed(failedDisk,device);
    assert(failed.restore()==op::Result::Ok && failed.fail(identity)==op::Result::Ok);
    MapTransferInstaller failedBoot(failedRoot); failedBoot.setOperationDeviceID(device);
    assert(failedBoot.recoverInterruptedActivation().ok);
    assert(!exists(failedRoot+"/VECTMAP/.activation-transaction.json"));
  }
  std::cout << "operation promotion cuts=" << promotionCuts << " terminal cleanup cuts=" << terminalCuts << "\n";
}

// N2: an identical signed re-upload of a completed version that has aged out of
// selection/rollback/anchor protection must survive a failed re-activation,
// including a discard after reboot. A never-completed upload stays discardable.
void testFailedReactivationKeepsAgedOutLibraryVersion() {
  namespace op = map_transfer::operation;
  const auto fixture = readGoldenFixture();
  const auto stream = decodeHex(fixture.at("stream_hex"));
  const auto publicKey = decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01", publicKey.data(), publicKey.size()));
  map_transfer::Sha256Hasher streamHash; streamHash.update(stream.data(), stream.size());
  const auto digest = streamHash.finalHex();
  const std::string device(32, 'a');
  const auto installAndConfirm = [&](const std::string &root, const std::string &session,
                                     const std::string &operation, op::Store &store) {
    MapStreamReceiver receiver(trust, root, session, stream.size(), "9.0.0", 1024 * 1024, {}, {}, {}, {}, operation);
    assert(receiver.feed(stream.data(), stream.size()) && receiver.finish().ok);
    op::Identity identity{device, operation, receiver.snapshot().manifestReceipt,
                          receiver.snapshot().signedManifestReceipt, digest, stream.size(), session,
                          receiver.snapshot().mapId};
    assert(store.restore() == op::Result::Ok);
    assert(store.admit(identity, store.admissionRevision()) == op::Result::Ok);
    assert(store.prepare(identity) == op::Result::Ok && store.accept(identity) == op::Result::Ok);
    return identity;
  };
  for (const bool rebootBeforeFailure : {false, true}) {
    const auto root = tempRoot();
    const std::string session = "same-content";
    MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
    map_transfer::MapOperationStorage disk(root); op::Store store(disk, device);
    assert(store.restore() == op::Result::Ok && store.initializeAdmission(100) == op::Result::Ok);
    const auto first = installAndConfirm(root, session, std::string(32, '4'), store);
    assert(installer.promotePreparedOperation(session, first.operation).ok);
    assert(installer.activateReadyStreamMap(session).ok);
    assert(store.rendererAcknowledged(first, first.manifest, first.signedManifest) == op::Result::Ok);
    assert(installer.finalizeOperation(session, first.operation).ok);
    for (int i = 0; i < 6; ++i) {
      const auto other = "library-other-" + std::to_string(i);
      prepareReadyRoot(root, other);
      assert(installer.activateReadyStreamMap(other).ok);
    }
    map_transfer::InstalledMap before;
    assert(installer.readInstalledMap(session, before).ok && before.available);
    const auto payload = root + before.root + "/+0000+0000";
    // Identical signed bytes are re-uploaded, committed and promoted.
    const auto again = installAndConfirm(root, session, std::string(32, '3'), store);
    assert(installer.promotePreparedOperation(session, again.operation).ok);
    assert(exists(root + before.root + "/.library-retained"));
    if (rebootBeforeFailure) {
      // Recovery/cancellation discard after a restart must not delete it either.
      MapTransferInstaller rebooted(root); rebooted.setOperationDeviceID(device);
      assert(rebooted.discardUnselectedStreamMap(session).code == "library_kept");
    } else {
      assert(installer.activateReadyStreamMap(session).ok);
      assert(installer.rollbackActiveMap(session).ok); // renderer rejected the reload
      assert(store.fail(again) == op::Result::Ok);
      assert(installer.finalizeOperation(session, again.operation).ok);
    }
    map_transfer::InstalledMap after;
    assert(installer.readInstalledMap(session, after).ok && after.available);
    assert(after.manifestReceipt == before.manifestReceipt && exists(payload));
    assert(!exists(root + before.root + "/.library-retained"));
    assert(!exists(root + before.root + "/.operation-prepared"));
    std::vector<map_transfer::InstalledMap> maps;
    assert(installer.readMapLibrary(maps).ok);
    assert(std::any_of(maps.begin(), maps.end(), [&](const auto &m) { return m.sessionId == session && m.available; }));
  }
  // A never-completed upload that fails after acceptance stays discardable.
  {
    const auto root = tempRoot();
    MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
    map_transfer::MapOperationStorage disk(root); op::Store store(disk, device);
    assert(store.restore() == op::Result::Ok && store.initializeAdmission(100) == op::Result::Ok);
    prepareReadyRoot(root, "current-map");
    assert(installer.activateReadyStreamMap("current-map").ok);
    const auto fresh = installAndConfirm(root, "fresh-city", std::string(32, '5'), store);
    assert(installer.promotePreparedOperation("fresh-city", fresh.operation).ok);
    assert(!exists(root + "/VECTMAP/.maps/fresh-city/.library-retained"));
    assert(installer.activateReadyStreamMap("fresh-city").ok);
    assert(installer.rollbackActiveMap("fresh-city").ok);
    assert(store.fail(fresh) == op::Result::Ok);
    assert(installer.finalizeOperation("fresh-city", fresh.operation).ok);
    assert(!exists(root + "/VECTMAP/.maps/fresh-city"));
  }
}

// N3: an upload never overwrites a damaged completed copy. The same signed
// version is refused with an actionable 409, the damaged files are left for an
// explicit removal, and removal followed by reinstall repairs it. A protected
// (selected) damaged copy is refused as a session conflict and cannot be removed.
// The same content committed again while it is the selected map: promotion
// moves its completion evidence aside, so the active map leaves Saved Maps
// until this operation ends. If activation keeps failing, discard refuses the
// selected root; keep restores the completed version without deleting it. A
// version the pointer selected but never completed has nothing to keep.
void testFailedReactivationOfSelectedMapKeepsIt() {
  namespace op = map_transfer::operation;
  const auto fixture = readGoldenFixture();
  const auto stream = decodeHex(fixture.at("stream_hex"));
  const auto publicKey = decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01", publicKey.data(), publicKey.size()));
  map_transfer::Sha256Hasher streamHash; streamHash.update(stream.data(), stream.size());
  const auto digest = streamHash.finalHex();
  const std::string device(32, 'a');
  const auto root = tempRoot();
  MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
  map_transfer::MapOperationStorage disk(root); op::Store store(disk, device);
  assert(store.restore() == op::Result::Ok && store.initializeAdmission(100) == op::Result::Ok);
  const auto installAndConfirm = [&](const std::string &session, const std::string &operation) {
    MapStreamReceiver receiver(trust, root, session, stream.size(), "9.0.0", 1024 * 1024, {}, {}, {}, {}, operation);
    assert(receiver.feed(stream.data(), stream.size()) && receiver.finish().ok);
    op::Identity identity{device, operation, receiver.snapshot().manifestReceipt,
                          receiver.snapshot().signedManifestReceipt, digest, stream.size(), session,
                          receiver.snapshot().mapId};
    assert(store.restore() == op::Result::Ok);
    assert(store.admit(identity, store.admissionRevision()) == op::Result::Ok);
    assert(store.prepare(identity) == op::Result::Ok && store.accept(identity) == op::Result::Ok);
    assert(installer.promotePreparedOperation(session, operation).ok);
    return identity;
  };
  const std::string session = "selected-city";
  const auto first = installAndConfirm(session, std::string(32, '4'));
  assert(installer.activateReadyStreamMap(session).ok);
  assert(store.rendererAcknowledged(first, first.manifest, first.signedManifest) == op::Result::Ok);
  assert(installer.finalizeOperation(session, first.operation).ok);
  map_transfer::InstalledMap before;
  assert(installer.readInstalledMap(session, before).ok && before.available);

  const auto again = installAndConfirm(session, std::string(32, '3'));
  const std::string selectedRoot = root + before.root;
  const std::string pending = root + "/VECTMAP/.pending-stream-activation.json";
  assert(exists(selectedRoot + "/.library-retained") && exists(pending));
  map_transfer::InstalledMap hidden;
  assert(installer.readInstalledMap(session, hidden).code == "library_uncommitted");
  assert(installer.discardUnselectedStreamMap(session).code == "stream_discard_active");
  const auto kept = installer.keepSelectedStreamMap(session);
  assert(kept.ok && kept.code == "library_kept");
  assert(store.fail(again) == op::Result::Ok);
  map_transfer::InstalledMap after;
  assert(installer.readInstalledMap(session, after).ok && after.available);
  assert(after.manifestReceipt == before.manifestReceipt);
  assert(!exists(selectedRoot + "/.library-retained") && !exists(pending));
  assert(!exists(selectedRoot + "/.operation-prepared"));
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok && selected.sessionId == session);
  assert(installer.recoverPendingStreamActivation().code == "stream_pending_none");

  // A new version selected by the pointer but never completed is not kept.
  const auto fresh = installAndConfirm("fresh-city", std::string(32, '5'));
  assert(installer.activateReadyStreamMap("fresh-city").ok);
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "fresh-city");
  assert(installer.keepSelectedStreamMap("fresh-city").code == "stream_keep_unverified");
  assert(exists(root + "/VECTMAP/.maps/fresh-city"));
  (void)fresh;
  std::filesystem::remove_all(root);
}

void testInventoryMetadataCanYield() {
  const auto root = tempRoot();
  const std::string id = "inventory-slices";
  const auto begin = kManifest.find('[') + 1;
  const auto item = kManifest.substr(begin, kManifest.find("},") + 1 - begin);
  std::string text = kManifest.substr(0, begin);
  constexpr unsigned count = 97;
  for (unsigned index = 0; index < count; ++index) {
    auto entry = item;
    entry.replace(entry.find("0.fmb"), 1, std::to_string(10000 + index));
    if (index) text += ',';
    text += entry;
  }
  text += kManifest.substr(kManifest.find(']'));
  VerifiedMapStreamManifest value;
  MapStreamHeader header;
  header.fileCount = count;
  header.payloadBytes = count * kPayload0.size();
  assert(map_transfer::parseMapStreamManifest(text, header, value.manifest));
  value.manifestReceipt = map_transfer::mapStreamManifestReceipt(
      reinterpret_cast<const uint8_t *>(text.data()), text.size());
  value.signedManifestReceipt = std::string(64, '2');
  value.signatureKeyId = "test-key";
  value.payloadBytes = header.payloadBytes;
  MapStreamInstallSession session(root, id, {256, 10000});
  assert(session.onManifest(value, text));
  for (unsigned i = 0; i < count; ++i) {
    MapStreamFileView file;
    assert(map_transfer::mapStreamFileView(value.manifest, text, i, file));
    assert(session.onFileBegin(file, i) == MapStreamFileAction::VerifyAndConsume);
    assert(session.onFileData(file, reinterpret_cast<const uint8_t *>(kPayload0.data()),
                              kPayload0.size()));
    assert(session.onFileEnd(file, i));
  }
  assert(session.onComplete(value));
  MapTransferInstaller installer(root);
  assert(installer.activateReadyStreamMap(id).ok);
  const auto path = root + "/VECTMAP/.maps/" + id + "/.manifest.json";
  const auto oneStep = [] {
    return [polls = 0]() mutable { return ++polls > 1; };
  };
  using Check = MapTransferInstaller::LibraryFileCheck;
  Check check;
  check.sessionId = id;
  assert(installer.resumeInstalledMapCheck(check, oneStep()).code == "library_deferred");
  assert(!check.opened && check.metadata.pending->read == 4096);
  // A different inode of exactly the same size cannot complete an old read.
  std::filesystem::rename(path, path + ".saved");
  writeFile(path, text);
  assert(!installer.resumeInstalledMapCheck(check, nullptr).ok);
  assert(!check.opened && !check.metadata.pending);
  std::filesystem::rename(path + ".saved", path);

  // Same inode, length and whole second. A finer timestamp must invalidate
  // a partially read generation even if the remaining bytes are unchanged.
  const auto second = std::chrono::time_point_cast<std::chrono::seconds>(
      std::filesystem::last_write_time(path));
  std::filesystem::last_write_time(path, second + std::chrono::milliseconds(100));
  assert(installer.resumeInstalledMapCheck(check, oneStep()).code == "library_deferred");
  std::filesystem::last_write_time(path, second + std::chrono::milliseconds(600));
  assert(!installer.resumeInstalledMapCheck(check, nullptr).ok);
  assert(!check.opened && !check.metadata.pending);

  MapTransferInstaller::ContentsCheck contents;
  contents.sessionId = id;
  assert(installer.resumeContentsCheck(contents, oneStep()).code == "library_deferred");
  contents.park();
  assert(!contents.metadata.pending && !contents.opened);
  assert(installer.resumeContentsCheck(contents, oneStep()).code == "library_deferred");
  std::filesystem::rename(path, path + ".gone");
  assert(!installer.resumeContentsCheck(contents, nullptr).ok);
  assert(!contents.metadata.pending && !contents.opened);
  std::filesystem::rename(path + ".gone", path);

  // A recoverable backup cannot make a broken primary selectable. Exercise
  // both the sliced inventory and the synchronous selection/removal paths.
  writeFile(path + ".bak", text);
  const auto rejectPrimary = [&] {
    std::vector<map_transfer::InstalledMap> listed;
    assert(installer.readMapLibrary(listed).ok && listed.empty());
    Check rejected;
    rejected.sessionId = id;
    auto status = installer.resumeInstalledMapCheck(rejected, oneStep());
    unsigned turns = 0;
    while (status.code == "library_deferred") {
      assert(++turns < 200);
      status = installer.resumeInstalledMapCheck(rejected, oneStep());
    }
    assert(!status.ok && !rejected.opened && !rejected.metadata.pending);
    assert(installer.selectInstalledMap(id, value.manifestReceipt).code == "library_manifest");
    assert(installer.removeInstalledMap(id, value.manifestReceipt).code == "library_manifest");
    ActiveMapSelection selected;
    map_transfer::MapPresentationMetadata presentation;
    assert(!installer.readActiveMapPresentation(selected, presentation).ok);
    assert(readFile(path + ".bak") == text);
  };
  std::filesystem::remove(path);
  rejectPrimary();
  writeFile(path, "{");
  rejectPrimary();
  auto other = text;
  other.replace(other.find("10000.fmb"), 5, "90000");
  writeFile(path, other);
  rejectPrimary();

  writeFile(path, text);
  assert(installer.selectInstalledMap(id, value.manifestReceipt).ok);
  assert(installer.removeInstalledMap(id, value.manifestReceipt).code == "library_in_use");
  bool pausedInParser = false;
  unsigned attempts = 0;
  auto result = installer.resumeInstalledMapCheck(check, oneStep());
  while (result.code == "library_deferred") {
    assert(++attempts < 200);
    if (check.metadata.pending && check.metadata.pending->batch != 0)
      pausedInParser = true;
    result = installer.resumeInstalledMapCheck(check, oneStep());
  }
  assert(result.ok && pausedInParser && check.map.available && check.map.filesChecked);
  assert(check.manifest.files.size() == count);
  assert(check.manifest.files.front().path.find("10000.fmb") != std::string::npos);
  assert(check.map.manifestReceipt == value.manifestReceipt);

  std::filesystem::remove(path + ".bak");
  writeFile(path, other);
  Check invalid;
  invalid.sessionId = id;
  assert(!installer.resumeInstalledMapCheck(invalid, nullptr).ok);
  writeFile(path, text);
  MapTransferInstaller::LibraryScan scan;
  struct ScanProgress {
    MapTransferInstaller::LibraryScan &scan;
    bool sawCompletedMap = false;
  } progress{scan};
  installer.setStorageProgressCallback([](void *context) {
    auto &state = *static_cast<ScanProgress *>(context);
    if (!state.scan.maps.empty() && state.scan.pendingSession.empty()) {
      // Only the summary can survive while the next manifest is being read.
      assert(state.scan.manifest.files.capacity() == 0);
      state.sawCompletedMap = true;
    }
  }, &progress);
  attempts = 0;
  do {
    assert(++attempts < 40);
    result = installer.resumeMapLibrary(scan, oneStep());
  } while (result.code == "library_deferred");
  installer.setStorageProgressCallback(nullptr, nullptr);
  assert(progress.sawCompletedMap);
  assert(result.ok && scan.maps.size() == 1 && scan.maps.front().sessionId == id);
  attempts = 0;
  do {
    assert(++attempts < 150);
    result = installer.resumeContentsCheck(contents, oneStep());
  } while (result.code == "library_deferred");
  assert(result.code == "library_contents_proven");
  std::filesystem::remove_all(root);
}

void testDamagedLibraryVersionRepairRequiresRemoval() {
  const auto fixture = readGoldenFixture();
  const auto stream = decodeHex(fixture.at("stream_hex"));
  const auto publicKey = decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01", publicKey.data(), publicKey.size()));
  const auto installCompleted = [&](const std::string &root, const std::string &session) {
    MapStreamReceiver receiver(trust, root, session, stream.size(), "9.0.0", 1024 * 1024);
    assert(receiver.feed(stream.data(), stream.size()) && receiver.finish().ok);
    MapTransferInstaller installer(root);
    assert(installer.activateReadyStreamMap(session).ok);
  };
  const auto payloadFile = [](const std::string &root, const std::string &session) {
    for (const auto &entry : std::filesystem::recursive_directory_iterator(root + "/VECTMAP/.maps/" + session))
      if (entry.is_regular_file() && (entry.path().extension() == ".fmb" || entry.path().extension() == ".fmp"))
        return entry.path().string();
    assert(false);
    return std::string();
  };
  for (const bool missing : {false, true}) {
    const auto root = tempRoot();
    const std::string session = "damaged-city";
    installCompleted(root, session);
    for (int i = 0; i < 6; ++i) {
      const auto other = "other-" + std::to_string(i);
      prepareReadyRoot(root, other);
      assert(MapTransferInstaller(root).activateReadyStreamMap(other).ok);
    }
    const auto victim = payloadFile(root, session);
    if (missing) std::filesystem::remove(victim); else std::filesystem::resize_file(victim, 1);
    MapTransferInstaller installer(root);
    MapTransferInstaller::LibraryFileCheck check;
    check.sessionId = session;
    assert(installer.resumeInstalledMapCheck(check, nullptr).ok && !check.map.available);
    const auto &damaged = check.map;
    MapStreamReceiver repair(trust, root, session, stream.size(), "9.0.0", 1024 * 1024);
    assert(!repair.feed(stream.data(), stream.size()));
    const auto refused = repair.abort();
    assert(!refused.ok && refused.httpStatus == 409 && refused.code == "stream_repair_requires_removal");
    assert(exists(root + "/VECTMAP/.maps/" + session + "/.activation-consumed") && exists(root + damaged.root));
    assert(installer.removeInstalledMap(session, damaged.manifestReceipt).ok);
    installCompleted(root, session);
    map_transfer::InstalledMap repaired;
    assert(installer.readInstalledMap(session, repaired).ok && repaired.available);
  }
  {
    const auto root = tempRoot();
    const std::string session = "selected-city";
    installCompleted(root, session);
    std::filesystem::resize_file(payloadFile(root, session), 1);
    MapStreamReceiver repair(trust, root, session, stream.size(), "9.0.0", 1024 * 1024);
    assert(!repair.feed(stream.data(), stream.size()));
    const auto refused = repair.abort();
    assert(!refused.ok && refused.httpStatus == 409 && refused.code == "stream_session_conflict");
    MapTransferInstaller installer(root);
    std::vector<map_transfer::InstalledMap> listed;
    assert(installer.readMapLibrary(listed).ok && listed.size() == 1);
    assert(installer.removeInstalledMap(session, listed[0].manifestReceipt).code == "library_in_use");
  }
}

void testPreparedReinstallCannotInheritLegacyAuthorityOrDeletePriorMap() {
  namespace op=map_transfer::operation;
  const auto fixture=readGoldenFixture();
  const auto stream=decodeHex(fixture.at("stream_hex"));
  const auto publicKey=decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01",publicKey.data(),publicKey.size()));
  for (bool priorOperation : {false,true}) {
  const auto root=tempRoot(); const std::string session="same-content", device(32,'a'), operation(32,'3');
  const std::string oldOperation(32,'4');
  MapStreamReceiver legacy(trust,root,session,stream.size(),"9.0.0",1024*1024,{},{},{},{},priorOperation ? oldOperation : "");
  assert(legacy.feed(stream.data(),stream.size()) && legacy.finish().ok);
  MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
  op::Identity oldIdentity;
  if (priorOperation) {
    map_transfer::Sha256Hasher oldHash; oldHash.update(stream.data(),stream.size());
    oldIdentity={device,oldOperation,legacy.snapshot().manifestReceipt,legacy.snapshot().signedManifestReceipt,
                 oldHash.finalHex(),stream.size(),session,legacy.snapshot().mapId};
    map_transfer::MapOperationStorage oldDisk(root); op::Store oldStore(oldDisk,device);
    assert(oldStore.restore()==op::Result::Ok && oldStore.initializeAdmission(100)==op::Result::Ok);
    assert(oldStore.admit(oldIdentity,oldStore.admissionRevision())==op::Result::Ok);
    assert(oldStore.prepare(oldIdentity)==op::Result::Ok && oldStore.accept(oldIdentity)==op::Result::Ok);
    assert(installer.promotePreparedOperation(session,oldOperation).ok);
    assert(installer.activateReadyStreamMap(session).ok);
    assert(oldStore.rendererAcknowledged(oldIdentity,oldIdentity.manifest,oldIdentity.signedManifest)==op::Result::Ok);
    assert(installer.finalizeOperation(session,oldOperation).ok);
  } else {
    assert(installer.activateReadyStreamMap(session).ok);
  }
  ActiveMapSelection original;
  assert(installer.readActiveMap(original).ok);
  MapStreamReceiver prepare(trust,root,session,stream.size(),"9.0.0",1024*1024,{},{},{},{},operation);
  assert(prepare.feed(stream.data(),stream.size()) && prepare.finish().ok);
  assert(prepare.snapshot().bytesSkipped>0);
  map_transfer::Sha256Hasher hash; hash.update(stream.data(),stream.size());
  op::Identity identity{device,operation,prepare.snapshot().manifestReceipt,prepare.snapshot().signedManifestReceipt,
                       hash.finalHex(),stream.size(),session,prepare.snapshot().mapId};
  map_transfer::MapOperationStorage disk(root); op::Store store(disk,device);
  assert(store.restore()==op::Result::Ok);
  if (!priorOperation) assert(store.initializeAdmission(100)==op::Result::Ok);
  assert(store.admit(identity,store.admissionRevision())==op::Result::Ok && store.prepare(identity)==op::Result::Ok);
  MapStreamInstallSnapshot recovered;
  assert(readRecoverableMapStreamInstall(root,recovered)==MapStreamRecoveryResult::Found);
  assert(recovered.state==MapStreamInstallState::Prepared);
  assert(!installer.activateReadyStreamMap(session).ok); // old .ready is not this grant
  ActiveMapSelection stillOriginal;
  assert(installer.readActiveMap(stillOriginal).ok && stillOriginal.root==original.root);
  const auto cancelledRoot=tempRoot();
  std::filesystem::copy(root,cancelledRoot,std::filesystem::copy_options::recursive |
                                        std::filesystem::copy_options::overwrite_existing);
  map_transfer::MapOperationStorage cancelledDisk(cancelledRoot); op::Store cancelled(cancelledDisk,device);
  assert(cancelled.restore()==op::Result::Ok && cancelled.cancel(identity)==op::Result::Ok);
  MapTransferInstaller cancelledInstaller(cancelledRoot); cancelledInstaller.setOperationDeviceID(device);
  // The same cancelled retransmission must also preserve a completed map
  // after it has aged out of the active/rollback/anchor selections.
  const auto retainedRoot = tempRoot();
  std::filesystem::copy(cancelledRoot, retainedRoot, std::filesystem::copy_options::recursive |
      std::filesystem::copy_options::overwrite_existing);
  MapTransferInstaller retainedInstaller(retainedRoot); retainedInstaller.setOperationDeviceID(device);
  for (int i = 0; i < 6; ++i) {
    const auto other = "library-other-" + std::to_string(i);
    prepareReadyRoot(retainedRoot, other);
    assert(retainedInstaller.activateReadyStreamMap(other).ok);
  }
  assert(retainedInstaller.cancelOperationStaging(session, operation).ok);
  map_transfer::InstalledMap retained;
  assert(retainedInstaller.readInstalledMap(session, retained).ok);
  assert(!exists(retainedRoot + original.root + "/.operation-prepared"));
  assert(cancelledInstaller.cancelOperationStaging(session,operation).ok);
  assert(cancelledInstaller.readActiveMap(stillOriginal).ok && stillOriginal.root==original.root);
  assert(exists(cancelledRoot+original.root+(priorOperation ? "/.operation-ready" : "/.ready")));
  assert(!exists(cancelledRoot+original.root+"/.operation-prepared"));
  assert(store.accept(identity)==op::Result::Ok);
  assert(installer.promotePreparedOperation(session,operation).ok);
  assert(!exists(root+original.root+"/.activation-consumed"));
  assert(installer.activateReadyStreamMap(session).ok);
  assert(exists(root+"/VECTMAP/.activation-transaction.json"));
  assert(installer.rollbackActiveMap(session).ok);
  assert(installer.readActiveMap(stillOriginal).ok && stillOriginal.root==original.root);
  assert(store.fail(identity)==op::Result::Ok);
  assert(installer.finalizeOperation(session,operation).ok);
  assert(installer.readActiveMap(stillOriginal).ok && stillOriginal.root==original.root);
  assert(exists(root+original.root+"/.activation-consumed"));
  assert(readRecoverableMapStreamInstall(root,recovered)==MapStreamRecoveryResult::None);
  if (priorOperation) {
    op::Record oldReceipt;
    assert(store.query(oldIdentity,oldReceipt)==op::Result::Ok && oldReceipt.phase==op::Phase::Installed);
  }
  }
}

void testMetadataPublicationRejectsSilentCorruption() {
  class FaultInstaller final : public MapTransferInstaller {
  public:
    using MapTransferInstaller::MapTransferInstaller;
    mutable int fault=0;
    bool publish(const std::string &path,const std::string &text) const {
      return writeTextFileAtomic(path,text);
    }
  protected:
    void storageMutationBoundary(const char *operation,const std::string &path,bool after) const override {
      const bool corruptTemporary=fault==1 && std::string(operation)=="close" &&
          path.size()>4 && path.substr(path.size()-4)==".tmp";
      const bool corruptPublication=fault==2 && std::string(operation)=="rename" &&
          path.size()>5 && path.substr(path.size()-5)==".json";
      if (after && (corruptTemporary || corruptPublication)) {
        fault=0;
        std::fstream file(path,std::ios::binary|std::ios::in|std::ios::out);
        assert(file.good());
        file.write(std::string(1024,'\0').data(),1024);
        file.close(); assert(file.good());
      }
    }
  };
  const auto root=tempRoot(), path=root+"/VECTMAP/metadata.json";
  FaultInstaller installer(root);
  const std::string previous(1600,'a'), next(1700,'b');
  assert(installer.publish(path,previous));
  installer.fault=1;
  assert(!installer.publish(path,next));
  // Bad temporary bytes never replace the primary or linger as evidence.
  assert(readFile(path)==previous && !exists(path+".tmp") && !exists(path+".bak"));
  installer.fault=2;
  assert(!installer.publish(path,next));
  // A bad publication puts back the version it replaced.
  assert(readFile(path)==previous && !exists(path+".tmp") && !exists(path+".bak"));
  assert(installer.publish(path,next));
  assert(readFile(path)==next && !exists(path+".bak"));
  // An interrupted publication leaves its newer primary beside the stale
  // backup; the next write drops the backup instead of failing forever.
  { std::ofstream staleBackup(path+".bak");staleBackup<<"stale backup"; }
  assert(installer.publish(path,previous));
  assert(readFile(path)==previous && !exists(path+".bak"));
  // A retry may still find its own bytes in the backup.
  assert(::rename(path.c_str(),(path+".bak").c_str())==0);
  { std::ofstream torn(path);torn<<"torn"; }
  assert(installer.publish(path,previous));
  assert(readFile(path)==previous && !exists(path+".bak"));
  // A bad first publication leaves no file rather than a corrupt one.
  const auto created=root+"/VECTMAP/created.json";
  installer.fault=2;
  assert(!installer.publish(created,next));
  assert(!exists(created) && !exists(created+".tmp") && !exists(created+".bak"));
  std::filesystem::remove_all(root);
}

// Every single power cut during an activation must leave the subsystem able to
// finish that work and run another activation; no state may need SD repair.
void testActivationSurvivesEverySinglePowerCut() {
  class CutInstaller final : public MapTransferInstaller {
  public:
    CutInstaller(const std::string &root,size_t cut,bool fat):MapTransferInstaller(root),cut_(cut),fat_(fat) {}
    mutable size_t mutations=0;
  protected:
    int renameStoragePath(const char *from,const char *to) const override {
      if (fat_ && exists(to)) return -1; // FAT refuses a replacing rename.
      return MapTransferInstaller::renameStoragePath(from,to);
    }
    void storageMutationBoundary(const char *,const std::string &,bool after) const override {
      if (after && mutations++==cut_) throw SimulatedInstallerPowerCut{};
    }
  private:
    size_t cut_;
    bool fat_;
  };
  const auto copyOf=[](const std::string &source) {
    const auto copy=tempRoot();
    std::filesystem::copy(source,copy,std::filesystem::copy_options::recursive|
                          std::filesystem::copy_options::overwrite_existing);
    return copy;
  };
  for (const bool fat:{false,true}) for (const bool replacement:{false,true}) {
    const auto baseline=tempRoot();
    if (replacement) {
      prepareReadyRoot(baseline,"previous");
      assert(CutInstaller(baseline,SIZE_MAX,fat).activateReadyStreamMap("previous").ok);
    }
    prepareReadyRoot(baseline,"candidate");
    size_t total=0;
    {
      const auto root=copyOf(baseline);
      CutInstaller complete(root,SIZE_MAX,fat);
      assert(complete.activateReadyStreamMap("candidate").ok);
      total=complete.mutations;
      std::filesystem::remove_all(root);
    }
    assert(total>10);
    for (size_t cut=0;cut<total;++cut) {
      const auto root=copyOf(baseline);
      bool interrupted=false;
      try { (void)CutInstaller(root,cut,fat).activateReadyStreamMap("candidate"); }
      catch (const SimulatedInstallerPowerCut &) { interrupted=true; }
      assert(interrupted);
      CutInstaller boot(root,SIZE_MAX,fat);
      (void)boot.recoverInterruptedActivation();
      for (unsigned pass=0;pass<3;++pass) (void)boot.recoverPendingStreamActivation();
      assert(!boot.hasInterruptedActivation());
      prepareReadyRoot(root,"followup");
      assert(boot.activateReadyStreamMap("followup").ok);
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok && selected.sessionId=="followup");
      std::filesystem::remove_all(root);
    }
    std::filesystem::remove_all(baseline);
  }
  // The durable operation path: activation of an accepted commit.
  namespace op=map_transfer::operation;
  const auto fixture=readGoldenFixture();
  const auto stream=decodeHex(fixture.at("stream_hex"));
  const auto key=decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01",key.data(),key.size()));
  const std::string device(32,'a'), operation(32,'5'), session(64,'6');
  for (const bool fat:{false,true}) {
    const auto baseline=tempRoot();
    MapStreamReceiver receiver(trust,baseline,session,stream.size(),"9.0.0",1024*1024,{},{},{},{},operation);
    assert(receiver.feed(stream.data(),stream.size()) && receiver.finish().ok);
    const auto snapshot=receiver.snapshot();
    map_transfer::Sha256Hasher hash;hash.update(stream.data(),stream.size());
    op::Identity id{device,operation,snapshot.manifestReceipt,snapshot.signedManifestReceipt,
                   hash.finalHex(),stream.size(),session,snapshot.mapId};
    {
      map_transfer::MapOperationStorage disk(baseline);op::Store store(disk,device);
      assert(store.restore()==op::Result::Ok && store.initializeAdmission(100)==op::Result::Ok);
      assert(store.admit(id,store.admissionRevision())==op::Result::Ok);
      assert(store.prepare(id)==op::Result::Ok && store.accept(id)==op::Result::Ok);
      CutInstaller promote(baseline,SIZE_MAX,fat);promote.setOperationDeviceID(device);
      assert(promote.promotePreparedOperation(session,operation).ok);
    }
    size_t total=0;
    {
      const auto root=copyOf(baseline);
      CutInstaller complete(root,SIZE_MAX,fat);complete.setOperationDeviceID(device);
      assert(complete.recoverPendingStreamActivation().ok);
      total=complete.mutations;
      std::filesystem::remove_all(root);
    }
    assert(total>5);
    for (size_t cut=0;cut<total;++cut) {
      const auto root=copyOf(baseline);
      bool interrupted=false;
      {
        CutInstaller attempt(root,cut,fat);attempt.setOperationDeviceID(device);
        try { (void)attempt.recoverPendingStreamActivation(); }
        catch (const SimulatedInstallerPowerCut &) { interrupted=true; }
      }
      assert(interrupted);
      CutInstaller boot(root,SIZE_MAX,fat);boot.setOperationDeviceID(device);
      (void)boot.recoverInterruptedActivation();
      bool resumed=false;
      for (unsigned pass=0;pass<3 && !resumed;++pass) resumed=boot.recoverPendingStreamActivation().ok;
      ActiveMapSelection selected;
      assert(resumed && boot.readActiveMap(selected).ok && selected.sessionId==session);
      map_transfer::MapOperationStorage disk(root);op::Store store(disk,device);
      op::Record record;
      assert(store.restore()==op::Result::Ok && store.query(id,record)==op::Result::Ok);
      if (record.phase==op::Phase::Accepted)
        assert(store.rendererAcknowledged(id,selected.manifestReceipt,selected.signedManifestReceipt)==op::Result::Ok);
      assert(boot.finalizeOperation(session,operation).ok && !boot.hasInterruptedActivation());
      std::filesystem::remove_all(root);
    }
    std::filesystem::remove_all(baseline);
  }
}

void testCorruptTerminalJournalRecoveryIsFencedAndPreserved() {
  class RecoveryFault final : public MapTransferInstaller {
  public:
    using MapTransferInstaller::MapTransferInstaller;
    mutable unsigned fault=0;
  protected:
    void storageMutationBoundary(const char *operation,const std::string &path,bool after) const override {
      if (!after) return;
      if (fault==1 && std::string(operation)=="close" && path.find(".corrupt-")!=std::string::npos) {
        fault=0;
        std::fstream file(path,std::ios::binary|std::ios::in|std::ios::out);file.put('!');
      } else if ((fault==2 && std::string(operation)=="rename" && path.find(".corrupt-")!=std::string::npos) ||
                 (fault==3 && std::string(operation)=="unlink" && path.find(".stream-checkpoint")!=std::string::npos)) {
        fault=0;throw SimulatedInstallerPowerCut{};
      }
    }
  };
  namespace op=map_transfer::operation;
  const auto fixture=readGoldenFixture();
  const auto stream=decodeHex(fixture.at("stream_hex"));
  const auto publicKey=decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01",publicKey.data(),publicKey.size()));
  const std::string device(32,'a'), operation(32,'5'), session(64,'6');
  for (unsigned scenario=0;scenario<28;++scenario) {
    const auto root=tempRoot();
    MapStreamReceiver receiver(trust,root,session,stream.size(),"9.0.0",1024*1024,{},{},{},{},operation);
    assert(receiver.feed(stream.data(),stream.size()) && receiver.finish().ok);
    const auto snapshot=receiver.snapshot();
    const auto mapRoot=root+"/VECTMAP/.maps/"+session;
    map_transfer::Sha256Hasher hash; hash.update(stream.data(),stream.size());
    op::Identity identity{device,operation,snapshot.manifestReceipt,snapshot.signedManifestReceipt,
                         hash.finalHex(),stream.size(),session,snapshot.mapId};
    map_transfer::MapOperationStorage storage(root); op::Store ledger(storage,device);
    assert(ledger.restore()==op::Result::Ok && ledger.initializeAdmission(100)==op::Result::Ok);
    assert(ledger.admit(identity,ledger.admissionRevision())==op::Result::Ok);
    assert(ledger.prepare(identity)==op::Result::Ok && ledger.accept(identity)==op::Result::Ok);
    MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
    assert(installer.promotePreparedOperation(session,operation).ok);
    assert(installer.recoverPendingStreamActivation().ok);
    if (scenario!=3) {
      if (scenario==4) assert(ledger.fail(identity)==op::Result::Ok);
      else assert(ledger.rendererAcknowledged(identity,identity.manifest,identity.signedManifest)==op::Result::Ok);
    }
    if (scenario==2) assert(ledger.acknowledgeResult(identity)==op::Result::Ok);
    const auto journal=root+"/VECTMAP/.activation-transaction.json";
    const auto originalJournal=readFile(journal);
    auto damaged=originalJournal;
    std::fill_n(damaged.begin(),std::min<size_t>(1024,damaged.size()),'\0');
    { std::ofstream file(journal,std::ios::binary|std::ios::trunc);file<<damaged; }
    const auto quarantine=journal+".corrupt-"+operation;
    if (scenario==5) installer.setOperationDeviceID(std::string(32,'f'));
    if (scenario==6) {
      // Another accepted operation must never lose its recovery evidence.
      auto other=identity;other.operation=std::string(32,'7');
      assert(ledger.admit(other,ledger.admissionRevision())==op::Result::Ok);
      assert(ledger.prepare(other)==op::Result::Ok && ledger.accept(other)==op::Result::Ok);
    }
    if (scenario==7) {
      std::ofstream file(journal+".bak");
      file<<"{\"protocolVersion\":2,\"sessionId\":\"other-session\",\"operationID\":\""<<std::string(32,'8')<<"\"}";
    }
    if (scenario==8) {
      for (const auto &entry:std::filesystem::recursive_directory_iterator(mapRoot)) {
        if (entry.path().extension()==".fmb" || entry.path().extension()==".fmp") {
          std::fstream file(entry.path(),std::ios::binary|std::ios::in|std::ios::out);
          file.put('\0');break;
        }
      }
    }
    if (scenario==9) {
      for (unsigned i=0;i<4;++i) {
        std::ofstream file(journal+".corrupt-"+std::to_string(i));file<<"preserved";
      }
    }
    if (scenario==10) { std::ofstream file(quarantine);file<<"different older evidence"; }
    if (scenario==11) { std::ofstream file(journal,std::ios::binary|std::ios::trunc);file<<std::string(4097,'\0'); }
    if (scenario==12) {
      std::ofstream file(journal,std::ios::binary|std::ios::trunc);
      file<<"{\"protocolVersion\":99,\"sessionId\":\""<<session<<"\",\"operationID\":\""<<operation<<"\"}";
    }
    if (scenario==13) {
      std::ofstream file(mapRoot+"/.operation-ready",std::ios::binary|std::ios::trunc);file<<"bad marker";
    }
    if (scenario==14) {
      std::ofstream file(root+"/VECTMAP/.operations-v1-0",std::ios::binary|std::ios::trunc);file<<"bad ledger";
      std::ofstream other(root+"/VECTMAP/.operations-v1-1",std::ios::binary|std::ios::trunc);other<<"bad ledger";
    }
    if (scenario==15) {
      std::ofstream file(root+"/VECTMAP/active-map.json",std::ios::binary|std::ios::trunc);file<<"bad selection";
    }
    if (scenario==16) {
      std::ofstream primary(journal,std::ios::binary|std::ios::trunc);primary<<std::string(4097,'\0');
      std::ofstream backup(journal+".bak");backup<<"{\"protocolVersion\":2,\"sessionId\":\"foreign\",\"operationID\":\""<<std::string(32,'8')<<"\"}";
    }
    if (scenario==17 || scenario==18) {
      std::ofstream file(journal+".tmp");
      file<<"{\"protocolVersion\":"<<(scenario==18 ? 99 : 2)<<",\"sessionId\":\"foreign\",\"operationID\":\""<<std::string(32,'8')<<"\"}";
    }
    if (scenario==19) {
      std::ofstream file(journal+".tmp",std::ios::binary);file<<std::string(512,'\0');
    }
    if (scenario>=23) {
      damaged=originalJournal;
      damaged[damaged.find("\"protocolVersion\"")+1]='x';
      damaged[damaged.find("\"operationID\"")+1]='x';
      {std::ofstream file(journal,std::ios::binary|std::ios::trunc);file<<damaged;}
      if (scenario==24 || scenario==26) {
        std::ofstream file(mapRoot+"/.operation-ready",std::ios::binary|std::ios::trunc);file<<"bad ready";
      }
      if (scenario==25 || scenario==26) {
        assert(::unlink((root+"/VECTMAP/.operations-v1-0").c_str())==0);
        assert(::unlink((root+"/VECTMAP/.operations-v1-1").c_str())==0);
      }
      if (scenario==27) {std::ofstream file(root+"/VECTMAP/active-map.json");file<<"bad selection";}
    }
    if (scenario>=20 && scenario<=22) {
      for (unsigned i=0;i<3;++i) {
        std::ofstream file(journal+".corrupt-older-"+std::to_string(i));file<<"preserved older failure";
      }
      RecoveryFault interrupted(root);interrupted.setOperationDeviceID(device);interrupted.fault=scenario-19;
      try { assert(!interrupted.finalizeOperation(session,operation).ok); }
      catch (const SimulatedInstallerPowerCut &) {}
      assert(readFile(journal)==damaged); // A failed archive never consumes its original.
      assert(installer.recoverInterruptedActivation().ok);
      assert(readFile(quarantine)==damaged);
      assert(!exists(journal));
      std::filesystem::remove_all(root);
      continue;
    }
    const auto before=readFile(journal);
    const auto result=scenario==1 || scenario==2 || scenario==3 || scenario==5 || scenario>=12
        ? installer.recoverInterruptedActivation() : installer.finalizeOperation(session,operation);
    if (scenario<3 || scenario==19 || scenario==23) {
      assert(result.ok);
      assert(readFile(quarantine)==damaged);
      assert(!exists(journal) && !exists(root+"/VECTMAP/.pending-stream-activation.json"));
      assert(exists(mapRoot+"/.activation-consumed"));
      assert(installer.finalizeOperation(session,operation).ok);
      assert(installer.recoverPendingStreamActivation().ok);
      assert(readFile(quarantine)==damaged); // Reboot/retry never destroys evidence.
      if (scenario==19) assert(readFile(journal+".tmp.corrupt-"+operation)==std::string(512,'\0'));
    } else {
      assert(!result.ok);
      assert(readFile(journal)==before);
      assert(!exists(mapRoot+"/.activation-consumed"));
    }
    std::filesystem::remove_all(root);
  }
}

// A contour-enabled target 5 map that replaced another one serializes to more
// than 2 KiB; every pointer reader must still see it, including its rollback.
void testContourPoiSelectionPointerBeyondTwoKiB() {
  const std::string language="abcdefgh-abcdefgh-abcdefgh-abcdefgh";
  const auto target=[&](const std::string &prefix) {
    const auto key=[&](std::string name) {
      if (!prefix.empty()) name=prefix+static_cast<char>(std::toupper(name[0]))+name.substr(1);
      return "\""+name+"\":";
    };
    return ","+key("renderer")+"\"esp32-fmb\","+key("formatVersion")+"5,"+key("labelProfileVersion")+"1,"+
        key("labelLanguages")+"[\""+language+"\",\""+language.substr(0,34)+"\",\""+language.substr(0,33)+"\"],"+
        key("internationalFallback")+"\""+language+"\","+key("buildingProfileVersion")+"1,"+
        key("poiProfileVersion")+"1,"+key("poiIndexProfileVersion")+"1,"+key("poiRecordCount")+"8421,"+
        key("contoursIncluded")+"1,"+key("poiIndexSha256")+"\""+std::string(64,'a')+"\","+
        key("topographyProfileVersion")+"1,"+key("topographyQualityMode")+"\"standard-20m-v1\","+
        key("contourMinorIntervalM")+"20,"+key("contourIndexIntervalM")+"100,"+key("contourRecordCount")+"51234,"+
        key("contourNoDataMillionths")+"1234,"+key("topographySourcePolicySha256")+"\""+std::string(64,'b')+"\"";
  };
  const std::string session(64,'7'), previousSession(64,'8');
  const std::string pointer="{\"mapId\":\"nearby-contours\",\"sessionId\":\""+session+
      "\",\"root\":\"/VECTMAP/.maps/"+session+"\""+target("")+
      ",\"previousMapId\":\"nearby-previous\",\"previousSessionId\":\""+previousSession+
      "\",\"previousRoot\":\"/VECTMAP/.maps/"+previousSession+"\""+target("previous")+
      ",\"previousManifestReceipt\":\""+std::string(64,'e')+"\",\"previousSignedManifestReceipt\":\""+
      std::string(64,'f')+"\",\"manifestReceipt\":\""+std::string(64,'c')+"\",\"signedManifestReceipt\":\""+
      std::string(64,'d')+"\"}\n";
  assert(pointer.size()>2048 && pointer.size()<=4096);
  const auto root=tempRoot();
  std::filesystem::create_directories(root+"/VECTMAP");
  writeFile(root+"/VECTMAP/active-map.json",pointer);
  MapTransferInstaller installer(root);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.target.contoursIncluded && selected.previousTarget.contoursIncluded &&
         selected.previousRoot=="/VECTMAP/.maps/"+previousSession);
  // The upload guard must still refuse to overwrite the selected root.
  const auto manifest=verified();
  MapStreamInstallSession conflicting(root,session);
  assert(!conflicting.onManifest(manifest,kManifest));
  assert(conflicting.snapshot().errorCode=="stream_session_conflict");
  // Replacing it keeps that selection as the rollback target.
  prepareReadyRoot(root,"candidate");
  assert(installer.activateReadyStreamMap("candidate").ok);
  assert(installer.readActiveMap(selected).ok && selected.sessionId=="candidate");
  assert(selected.previousSessionId==session && selected.previousMapId=="nearby-contours" &&
         selected.previousTarget.contoursIncluded);
  std::filesystem::remove_all(root);
}

void testDamagedTerminalJournalRetiresAfterLegacyPredecessor() {
  namespace op=map_transfer::operation;
  const auto fixture=readGoldenFixture();
  const auto stream=decodeHex(fixture.at("stream_hex"));
  const auto key=decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01",key.data(),key.size()));
  for (const bool legacyPredecessor:{false,true}) {
    const std::string device(32,'a'), operation(32,'5'), session(64,'6');
    const auto root=tempRoot();
    MapTransferInstaller installer(root);installer.setOperationDeviceID(device);
    if (legacyPredecessor) {
      const auto staged=installer.stagingRoot("session-old")+"/VECTMAP/map-old/+0032+0008";
      std::filesystem::create_directories(staged);
      writeFile(staged+"/1_2.fmb",kPayload0);
      map_transfer::Sha256Hasher block;
      block.update(reinterpret_cast<const uint8_t *>(kPayload0.data()),kPayload0.size());
      writeFile(installer.stagingRoot("session-old")+"/manifest.json",
                "{\"schemaVersion\":1,\"mapId\":\"map-old\",\"files\":[{\"path\":"
                "\"VECTMAP/map-old/+0032+0008/1_2.fmb\",\"bytes\":8,\"sha256\":\""+block.finalHex()+"\"}]}");
      map_transfer::MapManifest manifest;
      assert(installer.validateStagedMap("session-old",manifest).ok);
      assert(installer.activateStagedMap("session-old",manifest).ok);
    } else {
      prepareReadyRoot(root,"previous");
      assert(installer.activateReadyStreamMap("previous").ok);
    }
    MapStreamReceiver receiver(trust,root,session,stream.size(),"9.0.0",1024*1024,{},{},{},{},operation);
    assert(receiver.feed(stream.data(),stream.size()) && receiver.finish().ok);
    const auto snapshot=receiver.snapshot();
    map_transfer::Sha256Hasher hash;hash.update(stream.data(),stream.size());
    op::Identity id{device,operation,snapshot.manifestReceipt,snapshot.signedManifestReceipt,
                   hash.finalHex(),stream.size(),session,snapshot.mapId};
    map_transfer::MapOperationStorage disk(root);op::Store store(disk,device);
    assert(store.restore()==op::Result::Ok && store.initializeAdmission(100)==op::Result::Ok);
    assert(store.admit(id,store.admissionRevision())==op::Result::Ok);
    assert(store.prepare(id)==op::Result::Ok && store.accept(id)==op::Result::Ok);
    assert(installer.promotePreparedOperation(session,operation).ok);
    assert(installer.recoverPendingStreamActivation().ok);
    ActiveMapSelection selected;
    assert(installer.readActiveMap(selected).ok && selected.sessionId==session && !selected.previousRoot.empty());
    assert(store.rendererAcknowledged(id,selected.manifestReceipt,selected.signedManifestReceipt)==op::Result::Ok);
    const auto journal=root+"/VECTMAP/.activation-transaction.json";
    auto damaged=readFile(journal);
    std::fill_n(damaged.begin(),std::min<size_t>(1024,damaged.size()),'\0');
    writeFile(journal,damaged);
    // The observed zero-prefix journal retires on the selected map's own
    // verified payload, whatever kind of map it replaced.
    assert(installer.finalizeOperation(session,operation).ok);
    assert(!installer.hasInterruptedActivation() && readFile(journal+".corrupt-"+operation)==damaged);
    std::filesystem::remove_all(root);
  }
}

void testTemporaryOnlyJournalIsUnpublishedScratch() {
  namespace op=map_transfer::operation;
  const auto fixture=readGoldenFixture();
  const auto stream=decodeHex(fixture.at("stream_hex"));
  const auto key=decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01",key.data(),key.size()));
  for (unsigned scenario=0;scenario<5;++scenario) for (unsigned route=0;route<2;++route) {
    const auto root=tempRoot();const std::string device(32,'a'), operation(32,'5'),session(64,'6');
    MapStreamReceiver receiver(trust,root,session,stream.size(),"9.0.0",1024*1024,{},{},{},{},operation);
    assert(receiver.feed(stream.data(),stream.size()) && receiver.finish().ok);
    const auto snapshot=receiver.snapshot();
    map_transfer::Sha256Hasher hash;hash.update(stream.data(),stream.size());
    op::Identity id{device,operation,snapshot.manifestReceipt,snapshot.signedManifestReceipt,
                   hash.finalHex(),stream.size(),session,snapshot.mapId};
    map_transfer::MapOperationStorage disk(root);op::Store store(disk,device);
    assert(store.restore()==op::Result::Ok && store.initializeAdmission(100)==op::Result::Ok);
    assert(store.admit(id,store.admissionRevision())==op::Result::Ok);
    assert(store.prepare(id)==op::Result::Ok && store.accept(id)==op::Result::Ok);
    MapTransferInstaller installer(root);installer.setOperationDeviceID(device);
    assert(installer.promotePreparedOperation(session,operation).ok);
    assert(installer.recoverPendingStreamActivation().ok);
    const auto primary=root+"/VECTMAP/.activation-transaction.json", temporary=primary+".tmp";
    std::string bytes=readFile(primary);
    if (scenario==1) bytes="{\"protocolVersion\":2,\"operationID\":\""+std::string(32,'8')+"\",\"sessionId\":\"foreign\"}";
    if (scenario==2) bytes="{\"protocolVersion\":99}";
    if (scenario==3) bytes=std::string(1024,'\0');
    if (scenario==4) installer.setOperationDeviceID(std::string(32,'f'));
    {std::ofstream file(temporary,std::ios::binary|std::ios::trunc);file<<bytes;}
    assert(::unlink(primary.c_str())==0);
    // A temporary was never published, whatever its bytes; it cannot hold an
    // activation open or decide an outcome. The ledger and ready identity do.
    assert(!installer.hasInterruptedActivation());
    const auto result=route ? installer.recoverPendingStreamActivation() : installer.activateReadyStreamMap(session);
    if (scenario<4) {
      assert(result.ok && exists(primary) && !exists(temporary));
      op::Record receipt;assert(store.restore()==op::Result::Ok && store.query(id,receipt)==op::Result::Ok);
      assert(receipt.phase==op::Phase::Accepted); // Resumed, not Installed.
    } else {
      assert(!result.ok && result.code=="operation_not_accepted");
    }
    assert(!exists(root+"/VECTMAP/.maps/"+session+"/.activation-consumed"));
    std::filesystem::remove_all(root);
  }
  class LegacyTemporaryCut final : public MapTransferInstaller {
  public:
    using MapTransferInstaller::MapTransferInstaller;
  protected:
    void storageMutationBoundary(const char *operation,const std::string &path,bool after) const override {
      if (after && std::string(operation)=="close" && path.find(".activation-transaction.json.tmp")!=std::string::npos)
        throw SimulatedInstallerPowerCut{};
    }
  };
  const auto root=tempRoot();
  prepareReadyRoot(root,"legacy-signed");
  LegacyTemporaryCut interrupted(root);bool cut=false;
  try { (void)interrupted.activateReadyStreamMap("legacy-signed"); }
  catch(const SimulatedInstallerPowerCut &) { cut=true; }
  assert(cut && exists(root+"/VECTMAP/.activation-transaction.json.tmp"));
  MapTransferInstaller boot(root);
  assert(boot.recoverPendingStreamActivation().ok);
  ActiveMapSelection selected;assert(boot.readActiveMap(selected).ok && selected.sessionId=="legacy-signed");
  std::filesystem::remove_all(root);
}

void testPromotionUsesValidatedMarkerBackup() {
  namespace op = map_transfer::operation;
  const auto fixture = readGoldenFixture();
  const auto stream = decodeHex(fixture.at("stream_hex"));
  const auto key = decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01", key.data(), key.size()));
  for (bool alreadyPromoted : {false, true}) {
    const auto root = tempRoot();
    const std::string session = "backup-promotion", device(32, 'a'), operation(32, '3');
    MapStreamReceiver receiver(trust, root, session, stream.size(), "9.0.0", 1024 * 1024, {}, {}, {}, {}, operation);
    assert(receiver.feed(stream.data(), stream.size()) && receiver.finish().ok);
    map_transfer::Sha256Hasher hash; hash.update(stream.data(), stream.size());
    op::Identity identity{device, operation, receiver.snapshot().manifestReceipt,
        receiver.snapshot().signedManifestReceipt, hash.finalHex(), stream.size(), session, receiver.snapshot().mapId};
    map_transfer::MapOperationStorage disk(root); op::Store store(disk, device);
    assert(store.restore() == op::Result::Ok && store.initializeAdmission(100) == op::Result::Ok);
    assert(store.admit(identity, store.admissionRevision()) == op::Result::Ok);
    assert(store.prepare(identity) == op::Result::Ok && store.accept(identity) == op::Result::Ok);
    MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
    const auto mapRoot = root + "/VECTMAP/.maps/" + session;
    if (alreadyPromoted) {
      assert(installer.promotePreparedOperation(session, operation).ok);
      std::filesystem::remove(mapRoot + "/.operation-prepared");
      std::filesystem::remove(mapRoot + "/.operation-prepared.bak");
    }
    const auto marker = mapRoot + (alreadyPromoted ? "/.operation-ready" : "/.operation-prepared");
    std::filesystem::copy_file(marker, marker + ".bak");
    writeFile(marker, "{}"); // readable torn primary, semantically valid backup
    for (unsigned reboot = 0; reboot < 3; ++reboot) {
      MapTransferInstaller boot(root); boot.setOperationDeviceID(device);
      assert(boot.promotePreparedOperation(session, operation).ok);
      map_transfer::ReadyStreamMap ready;
      assert(boot.readReadyStreamMap(session, ready).ok && ready.operationID == operation);
      assert(ready.manifestReceipt == identity.manifest && ready.signedManifestReceipt == identity.signedManifest);
    }
    assert(installer.activateReadyStreamMap(session).ok);
    op::Record receipt;
    assert(store.query(identity, receipt) == op::Result::Ok && receipt.phase == op::Phase::Accepted);
    std::filesystem::remove_all(root);
  }
}

void testDamagedPreparedPayloadNeverWinsSelection() {
  namespace op = map_transfer::operation;
  const auto fixture = readGoldenFixture();
  for (bool modern : {false, true}) for (bool afterPointer : {false, true}) {
    const auto root = tempRoot();
    const std::string session = "candidate", device(32, 'a'), operation(32, '3');
    const auto corpus = readFile("../map-platform/backend/tests/fixtures/map-compatibility-v1/"
                                 "buildings-3d-v1-osm-golden-gate.production.bmap");
    const auto stream = modern ? std::vector<uint8_t>(corpus.begin(), corpus.end())
                               : decodeHex(fixture.at("stream_hex"));
    const auto key = decodeHex(modern ?
        "04d40147aebed5a952bd1ef2b640a8b0c0c34673c15ce6c8b8289816aa149d9593c"
        "8183b68f89fb1d8222572f532ac1f905008f8c17da277497e58b03f50dd1f52"
        : fixture.at("public_key_x963_hex"));
    map_transfer::MapStreamTrustStore trust;
    assert(trust.add(modern ? "map-compat-fixture-prod-1" : "map-test-2026-01",
                     key.data(), key.size()));
    MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
    prepareReadyRoot(root, "previous");
    assert(installer.activateReadyStreamMap("previous").ok);
    MapStreamReceiver receiver(trust, root, session, stream.size(), "9.0.0",
                               1024 * 1024, {}, {}, {}, {}, operation);
    assert(receiver.feed(stream.data(), stream.size()) && receiver.finish().ok);
    map_transfer::Sha256Hasher hash; hash.update(stream.data(), stream.size());
    op::Identity identity{device, operation, receiver.snapshot().manifestReceipt,
        receiver.snapshot().signedManifestReceipt, hash.finalHex(), stream.size(),
        session, receiver.snapshot().mapId};
    map_transfer::MapOperationStorage disk(root); op::Store store(disk, device);
    assert(store.restore() == op::Result::Ok && store.initializeAdmission(100) == op::Result::Ok);
    assert(store.admit(identity, store.admissionRevision()) == op::Result::Ok);
    assert(store.prepare(identity) == op::Result::Ok && store.accept(identity) == op::Result::Ok);
    if (afterPointer) {
      assert(installer.promotePreparedOperation(session, operation).ok);
      assert(installer.activateReadyStreamMap(session).ok);
    }
    const auto folder = root + "/VECTMAP/.maps/" + session;
    if (modern) {
      const auto block = folder + "/-209+069/15_8.fmb";
      auto bytes = readFile(block);
      assert(bytes.size() == 121);
      bytes[23] ^= 1; // Base coordinate, outside the extension CRC.
      writeFile(block, bytes);
    } else {
      assert(std::filesystem::remove(folder + "/+0000+0000/0_0.fmb"));
    }
    for (int pass = 0; pass < 2; ++pass) {
      MapTransferInstaller boot(root); boot.setOperationDeviceID(device);
      if (!afterPointer) {
        assert(boot.promotePreparedOperation(session, operation).ok);
        assert(boot.recoverPendingStreamActivation().code == "stream_payload_integrity");
      } else {
        assert(boot.recoverInterruptedActivation().ok);
      }
      ActiveMapSelection active;
      assert(boot.readActiveMap(active).ok && active.sessionId == "previous");
      op::Store restored(disk, device); op::Record receipt;
      assert(restored.restore() == op::Result::Ok);
      assert(restored.query(identity, receipt) == op::Result::Ok);
      assert(receipt.phase != op::Phase::Installed);
    }
    std::filesystem::remove_all(root);
  }
}

void testTransactionRecoveryKeepsCompletedReactivation() {
  namespace op = map_transfer::operation;
  const auto fixture = readGoldenFixture();
  const auto stream = decodeHex(fixture.at("stream_hex"));
  const auto key = decodeHex(fixture.at("public_key_x963_hex"));
  map_transfer::MapStreamTrustStore trust;
  assert(trust.add("map-test-2026-01", key.data(), key.size()));
  for (bool sameSelection : {false, true}) for (bool missingPointer : {false, true})
      for (bool damagedReady : {false, true}) {
    const auto root = tempRoot();
    const std::string session = "completed-reactivation", device(32, 'a'), operation(32, '3');
    MapTransferInstaller installer(root); installer.setOperationDeviceID(device);
    prepareReadyRoot(root, "previous"); assert(installer.activateReadyStreamMap("previous").ok);
    MapStreamReceiver original(trust, root, session, stream.size(), "9.0.0", 1024 * 1024);
    assert(original.feed(stream.data(), stream.size()) && original.finish().ok);
    assert(installer.activateReadyStreamMap(session).ok);
    if (!sameSelection) for (unsigned i = 0; i < 6; ++i) {
      const auto other = "other-" + std::to_string(i);
      prepareReadyRoot(root, other); assert(installer.activateReadyStreamMap(other).ok);
    }
    ActiveMapSelection before;
    assert(installer.readActiveMap(before).ok);
    const auto predecessor = sameSelection ? before.previousSessionId : before.sessionId;
    MapStreamReceiver retry(trust, root, session, stream.size(), "9.0.0", 1024 * 1024, {}, {}, {}, {}, operation);
    assert(retry.feed(stream.data(), stream.size()) && retry.finish().ok);
    map_transfer::Sha256Hasher hash; hash.update(stream.data(), stream.size());
    op::Identity identity{device, operation, retry.snapshot().manifestReceipt,
        retry.snapshot().signedManifestReceipt, hash.finalHex(), stream.size(), session, retry.snapshot().mapId};
    map_transfer::MapOperationStorage disk(root); op::Store store(disk, device);
    assert(store.restore() == op::Result::Ok && store.initializeAdmission(100) == op::Result::Ok);
    assert(store.admit(identity, store.admissionRevision()) == op::Result::Ok);
    assert(store.prepare(identity) == op::Result::Ok && store.accept(identity) == op::Result::Ok);
    assert(installer.promotePreparedOperation(session, operation).ok);
    assert(installer.activateReadyStreamMap(session).ok);
    const auto mapRoot = root + "/VECTMAP/.maps/" + session;
    assert(exists(mapRoot + "/.library-retained"));
    std::map<std::string, std::string> payloads;
    for (const auto &file : std::filesystem::recursive_directory_iterator(mapRoot)) {
      const auto extension = file.path().extension();
      if (extension == ".fmb" || extension == ".fmp") payloads[file.path()] = readFile(file.path());
    }
    assert(!payloads.empty());
    if (missingPointer) std::filesystem::remove(root + "/VECTMAP/active-map.json");
    else writeFile(root + "/VECTMAP/active-map.json", "{}");
    std::filesystem::remove(root + "/VECTMAP/active-map.json.bak");
    if (damagedReady) writeFile(mapRoot + "/.operation-ready", "{}");
    for (unsigned reboot = 0; reboot < 3; ++reboot) {
      MapTransferInstaller boot(root); boot.setOperationDeviceID(device);
      const auto recovered = boot.recoverInterruptedActivation();
      assert(damagedReady ? !recovered.ok : recovered.ok);
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok && selected.sessionId == predecessor);
      for (const auto &file : payloads) assert(readFile(file.first) == file.second);
      // Unverifiable retained metadata keeps its recovery journal. Verified
      // completion returns to the library, without inventing an Installed receipt.
      if (damagedReady) assert(exists(root + "/VECTMAP/.activation-transaction.json"));
      else {
        map_transfer::InstalledMap retained;
        assert(boot.readInstalledMap(session, retained).ok && retained.available);
      }
      op::Store rebooted(disk, device); op::Record receipt;
      assert(rebooted.restore() == op::Result::Ok && rebooted.query(identity, receipt) == op::Result::Ok);
      assert(receipt.phase == op::Phase::Accepted);
    }
    std::filesystem::remove_all(root);
  }
}

void testStartingNewStreamPrunesAbandonedPausedSessions() {
  const std::string root = tempRoot();
  const auto manifest = verified();
  {
    MapStreamInstallSession abandoned(root, "abandoned-stream", {1, 10000});
    assert(abandoned.onManifest(manifest, kManifest));
    consumeFile(abandoned, manifest, 0, kPayload0,
                MapStreamFileAction::VerifyAndConsume);
    abandoned.onAbort(map_transfer::MapStreamParserError::Truncated);
  }
  assert(exists(root + "/VECTMAP/.maps/abandoned-stream/.installing"));
  MapTransferInstaller installer(root);
  assert(installer.pruneObsoleteInstalledMaps("new-stream"));
  assert(!exists(root + "/VECTMAP/.maps/abandoned-stream"));
}

enum class MetadataVerifyFault {
  None,
  ZeroSectors,
  TruncateShort,
  ReadBackError,
  SizeMismatch,
};

class MetadataCheckStorage final : public MapStreamStorage {
public:
  MetadataCheckStorage(MetadataVerifyFault fault = MetadataVerifyFault::None,
                       std::string targetSuffix = {},
                       size_t zeroBytes = 512,
                       bool rejectReplace = false)
      : delegate_(map_transfer::makeDefaultMapStreamStorage()),
        fault_(fault),
        targetSuffix_(std::move(targetSuffix)),
        zeroBytes_(zeroBytes),
        rejectReplace_(rejectReplace) {}

  bool createDirectories(const std::string &path) override {
    return delegate_->createDirectories(path);
  }
  bool removeTree(const std::string &path) override {
    closedSyncedTmp_.erase(path);
    return delegate_->removeTree(path);
  }
  bool regularFileSize(const std::string &path, uint64_t &bytes) override {
    if (endsWith(path, ".tmp")) {
      assert(closedSyncedTmp_.count(path) != 0);
      if (endsWith(path, "/.manifest.json.tmp"))
        sawManifestVerify = true;
      if (endsWith(path, "/.stream-checkpoint.tmp"))
        sawCheckpointVerify = true;
      if (!faultFired_ && fault_ == MetadataVerifyFault::SizeMismatch &&
          matchesTarget(path)) {
        faultFired_ = true;
        if (!delegate_->regularFileSize(path, bytes))
          return false;
        bytes = bytes > 0 ? bytes - 1 : 1;
        return true;
      }
    }
    return delegate_->regularFileSize(path, bytes);
  }
  bool readText(const std::string &path, std::string &value,
                size_t maximumBytes) override {
    return delegate_->readText(path, value, maximumBytes);
  }
  bool forEachDirectoryEntry(
      const std::string &path,
      const std::function<bool(
          const map_transfer::MapStreamDirectoryEntry &)> &callback) override {
    return delegate_->forEachDirectoryEntry(path, callback);
  }
  int openWrite(const std::string &path) override {
    const int fd = delegate_->openWrite(path);
    if (fd >= 0) {
      writePaths_[fd] = path;
      syncedWriteFds_.erase(fd);
      closedSyncedTmp_.erase(path);
    }
    return fd;
  }
  int openRead(const std::string &path) override {
    if (endsWith(path, ".part"))
      ++partReadOpens;
    if (endsWith(path, ".tmp")) {
      assert(closedSyncedTmp_.count(path) != 0);
      if (endsWith(path, "/.manifest.json.tmp"))
        sawManifestVerify = true;
      if (endsWith(path, "/.stream-checkpoint.tmp"))
        sawCheckpointVerify = true;
    }
    const int fd = delegate_->openRead(path);
    if (fd >= 0)
      readPaths_[fd] = path;
    return fd;
  }
  bool read(int descriptor, uint8_t *data, size_t size) override {
    const auto found = readPaths_.find(descriptor);
    const std::string path =
        found == readPaths_.end() ? std::string() : found->second;
    if (endsWith(path, ".tmp")) {
      assert(size > 0 && size <= 256 && size < 512);
      ++metadataReadCalls;
      maxMetadataRead = std::max(maxMetadataRead, size);
      if (!faultFired_ && fault_ == MetadataVerifyFault::ReadBackError &&
          matchesTarget(path)) {
        faultFired_ = true;
        return false;
      }
    }
    return delegate_->read(descriptor, data, size);
  }
  bool write(int descriptor, const uint8_t *data, size_t size) override {
    const auto found = writePaths_.find(descriptor);
    const std::string path =
        found == writePaths_.end() ? std::string() : found->second;
    if (endsWith(path, ".tmp")) {
      assert(size > 0 && size <= 256 && size < 512);
      ++metadataWriteCalls;
      maxMetadataWrite = std::max(maxMetadataWrite, size);
    }
    return delegate_->write(descriptor, data, size);
  }
  bool syncFile(int descriptor) override {
    const bool ok = delegate_->syncFile(descriptor);
    if (ok && writePaths_.count(descriptor) != 0)
      syncedWriteFds_[descriptor] = true;
    return ok;
  }
  bool closeFile(int descriptor) override {
    const bool ok = delegate_->closeFile(descriptor);
    const auto writeIt = writePaths_.find(descriptor);
    if (writeIt != writePaths_.end()) {
      const std::string path = writeIt->second;
      writePaths_.erase(writeIt);
      const bool wasSynced = syncedWriteFds_.erase(descriptor) != 0;
      if (ok && wasSynced && endsWith(path, ".tmp")) {
        closedSyncedTmp_[path] = true;
        if (!faultFired_ && matchesTarget(path)) {
          if (fault_ == MetadataVerifyFault::ZeroSectors) {
            faultFired_ = true;
            std::string content = readFile(path);
            const size_t zeroCount = std::min(zeroBytes_, content.size());
            std::fill_n(content.begin(), zeroCount, '\0');
            writeFile(path, content);
          } else if (fault_ == MetadataVerifyFault::TruncateShort) {
            faultFired_ = true;
            std::string content = readFile(path);
            assert(!content.empty());
            content.pop_back();
            writeFile(path, content);
          }
        }
      }
    }
    readPaths_.erase(descriptor);
    return ok;
  }
  bool renamePath(const std::string &from, const std::string &to) override {
    if (faultFired_ && matchesTarget(from))
      publishedFaultedTemporary = true;
    if (rejectReplace_ && exists(to))
      return false;
    return delegate_->renamePath(from, to);
  }
  bool syncDirectory(const std::string &path) override {
    return delegate_->syncDirectory(path);
  }

  bool faultFired() const { return faultFired_; }
  size_t openDescriptorCount() const {
    return writePaths_.size() + readPaths_.size();
  }

  size_t metadataWriteCalls = 0;
  size_t metadataReadCalls = 0;
  size_t maxMetadataWrite = 0;
  size_t maxMetadataRead = 0;
  size_t partReadOpens = 0;
  bool sawManifestVerify = false;
  bool sawCheckpointVerify = false;
  bool publishedFaultedTemporary = false;

private:
  static bool endsWith(const std::string &text, const std::string &suffix) {
    return text.size() >= suffix.size() &&
           text.compare(text.size() - suffix.size(), suffix.size(), suffix) == 0;
  }
  bool matchesTarget(const std::string &path) const {
    return !targetSuffix_.empty() && endsWith(path, targetSuffix_);
  }

  std::shared_ptr<MapStreamStorage> delegate_;
  MetadataVerifyFault fault_;
  std::string targetSuffix_;
  size_t zeroBytes_;
  bool rejectReplace_;
  bool faultFired_ = false;
  std::unordered_map<int, std::string> writePaths_;
  std::unordered_map<int, std::string> readPaths_;
  std::unordered_map<int, bool> syncedWriteFds_;
  std::unordered_map<std::string, bool> closedSyncedTmp_;
};

void testStreamMetadataWritesStaySubSectorAndRejectSilentCorruption() {
  std::string largeManifestText = "{\"files\":[";
  constexpr size_t kLargeFileCount = 12;
  for (size_t i = 0; i < kLargeFileCount; ++i) {
    if (i != 0)
      largeManifestText.push_back(',');
    const std::string name = (i < 10 ? "0" : "") + std::to_string(i);
    largeManifestText +=
        "{\"bytes\":8,\"path\":\"VECTMAP/multi/+0000+0000/" + name +
        ".fmb\",\"sha256\":"
        "\"8b359fbdc6bda4e7f061783a8ed844e7733d6573881cf302b7d2833981848f7b\"}";
  }
  largeManifestText +=
      "],\"mapId\":\"multi\",\"schemaVersion\":1,\"target\":{\"formatVersion\":1,"
      "\"minFirmwareVersion\":\"0.0.0\",\"renderer\":\"esp32-fmb\"}}";
  assert(largeManifestText.size() > 1564);

  VerifiedMapStreamManifest largeManifest;
  {
    MapStreamHeader header;
    header.fileCount = kLargeFileCount;
    header.payloadBytes = kLargeFileCount * kPayload0.size();
    assert(map_transfer::parseMapStreamManifest(largeManifestText, header,
                                                largeManifest.manifest));
    largeManifest.manifestReceipt = map_transfer::mapStreamManifestReceipt(
        reinterpret_cast<const uint8_t *>(largeManifestText.data()),
        largeManifestText.size());
    largeManifest.signedManifestReceipt = std::string(64, '2');
    largeManifest.signatureKeyId = "test-key";
    largeManifest.payloadBytes = header.payloadBytes;
  }
  const auto consumeLargeAll = [&](MapStreamInstallSession &session) {
    for (size_t i = 0; i < kLargeFileCount; ++i) {
      MapStreamFileView file;
      assert(map_transfer::mapStreamFileView(largeManifest.manifest,
                                             largeManifestText, i, file));
      assert(session.onFileBegin(file, i) ==
             MapStreamFileAction::VerifyAndConsume);
      assert(session.onFileData(
          file, reinterpret_cast<const uint8_t *>(kPayload0.data()),
          kPayload0.size()));
      assert(session.onFileEnd(file, i));
    }
  };

  // Happy path: every metadata write and post-close verification read stays
  // <= 256 bytes, while streaming payload .part files are not reread here.
  {
    const std::string root = tempRoot();
    auto storage = std::make_shared<MetadataCheckStorage>();
    MapStreamInstallSession session(root, "meta-ok", {1, 10000}, {}, storage);
    assert(session.onManifest(largeManifest, largeManifestText));
    consumeLargeAll(session);
    assert(session.onComplete(largeManifest));
    assert(session.snapshot().state == MapStreamInstallState::Ready);
    assert(readFile(session.inactiveRoot() + "/.manifest.json") ==
           largeManifestText);
    assert(storage->maxMetadataWrite == 256 && storage->maxMetadataRead == 256);
    assert(storage->metadataWriteCalls > 7 && storage->metadataReadCalls > 7);
    assert(storage->sawManifestVerify && storage->sawCheckpointVerify);
    assert(storage->partReadOpens == 0);
    assert(storage->openDescriptorCount() == 0);
    std::filesystem::remove_all(root);
  }

  // Silent multi-sector zeroing (3 full 512-byte sectors zeroed, tail intact)
  // on a >1,564-byte manifest temporary must be rejected before publication.
  {
    const std::string root = tempRoot();
    std::filesystem::create_directories(root + "/VECTMAP");
    const std::string oldPointer = "{\"mapId\":\"old\",\"root\":\"/VECTMAP\"}\n";
    writeFile(root + "/VECTMAP/active-map.json", oldPointer);
    auto storage = std::make_shared<MetadataCheckStorage>(
        MetadataVerifyFault::ZeroSectors, "/.manifest.json.tmp", 1536);
    MapStreamInstallSession session(root, "meta-zero-manifest",
                                    {UINT64_MAX, UINT64_MAX}, {}, storage);
    assert(session.onManifest(largeManifest, largeManifestText));
    consumeLargeAll(session);
    assert(!session.onComplete(largeManifest));
    assert(storage->faultFired() && !storage->publishedFaultedTemporary);
    assert(storage->openDescriptorCount() == 0);
    assert(session.snapshot().state == MapStreamInstallState::Failed);
    assert(session.snapshot().errorCode == "stream_manifest_write");
    assert(!exists(session.inactiveRoot() + "/.manifest.json"));
    assert(!exists(session.inactiveRoot() + "/.manifest.json.tmp"));
    assert(!exists(session.inactiveRoot() + "/.ready"));
    assert(!exists(root + "/VECTMAP/.pending-stream-activation.json"));
    assert(readFile(root + "/VECTMAP/active-map.json") == oldPointer);
    std::filesystem::remove_all(root);
  }

  // Replacing an existing checkpoint: silent zeroing, short truncation,
  // readback I/O error, and size mismatch must all reject before rename and
  // preserve the prior verified checkpoint for recovery.
  const auto manifest = verified();
  for (const MetadataVerifyFault fault :
       {MetadataVerifyFault::ZeroSectors, MetadataVerifyFault::TruncateShort,
        MetadataVerifyFault::ReadBackError, MetadataVerifyFault::SizeMismatch}) {
    const std::string root = tempRoot();
    {
      MapStreamInstallSession first(root, "meta-fault", {1, 10000});
      assert(first.onManifest(manifest, kManifest));
      consumeFile(first, manifest, 0, kPayload0,
                  MapStreamFileAction::VerifyAndConsume);
      assert(first.snapshot().durableFilePrefix == 1);
    }
    const std::string checkpointPath =
        root + "/VECTMAP/.maps/meta-fault/.stream-checkpoint";
    const std::string previousCheckpoint = readFile(checkpointPath);
    {
      auto storage = std::make_shared<MetadataCheckStorage>(
          fault, "/.stream-checkpoint.tmp", 512, true);
      MapStreamInstallSession resumed(root, "meta-fault", {1, 10000}, {},
                                      storage);
      assert(resumed.onManifest(manifest, kManifest));
      assert(resumed.snapshot().durableFilePrefix == 1);
      consumeFile(resumed, manifest, 0, kPayload0,
                  MapStreamFileAction::VerifyAndConsume);
      const MapStreamFileView file1 = fileView(manifest, 1);
      assert(resumed.onFileBegin(file1, 1) ==
             MapStreamFileAction::VerifyAndConsume);
      assert(resumed.onFileData(
          file1, reinterpret_cast<const uint8_t *>(kPayload1.data()),
          kPayload1.size()));
      assert(!resumed.onFileEnd(file1, 1));
      assert(storage->faultFired() && !storage->publishedFaultedTemporary);
      assert(storage->openDescriptorCount() == 0);
      assert(resumed.snapshot().state == MapStreamInstallState::Failed);
      assert(resumed.snapshot().errorCode == "stream_checkpoint_write");
      assert(resumed.snapshot().durableFilePrefix == 1);
      assert(readFile(checkpointPath) == previousCheckpoint);
      assert(!exists(checkpointPath + ".tmp") &&
             !exists(checkpointPath + ".bak"));
    }
    MapStreamInstallSnapshot recoverable;
    assert(map_transfer::readRecoverableMapStreamInstall(root, recoverable) ==
           MapStreamRecoveryResult::Found);
    assert(recoverable.durableFilePrefix == 1);
    MapStreamInstallSession retry(root, "meta-fault", {1, 10000});
    assert(retry.onManifest(manifest, kManifest));
    assert(retry.snapshot().durableFilePrefix == 1);
    assert(consumeAll(retry, manifest));
    assert(retry.onComplete(manifest));
    assert(retry.snapshot().state == MapStreamInstallState::Ready);
    std::filesystem::remove_all(root);
  }
}

} // namespace

int main() {
  testPayloadReachesTheCardInAlignedBlocks();
  testTimeSplitIsInTheStatus();
  testPromotionUsesValidatedMarkerBackup();
  testDamagedPreparedPayloadNeverWinsSelection();
  testTransactionRecoveryKeepsCompletedReactivation();
  testMetadataPublicationRejectsSilentCorruption();
  testStreamMetadataWritesStaySubSectorAndRejectSilentCorruption();
  testActivationSurvivesEverySinglePowerCut();
  testCorruptTerminalJournalRecoveryIsFencedAndPreserved();
  testContourPoiSelectionPointerBeyondTwoKiB();
  testDamagedTerminalJournalRetiresAfterLegacyPredecessor();
  testTemporaryOnlyJournalIsUnpublishedScratch();
  testFreeSpacePreflightBeforePayload();
  testFailedReactivationKeepsAgedOutLibraryVersion();
  testFailedReactivationOfSelectedMapKeepsIt();
  testInventoryMetadataCanYield();
  testDamagedLibraryVersionRepairRequiresRemoval();
  testDeviceBoundOperationActivationAndReceipt();
  testExplicitOperationPromotionAndTerminalCrashBoundaries();
  testPreparedReinstallCannotInheritLegacyAuthorityOrDeletePriorMap();
  testReceiverCommitCancellationBarriers();
  testResumeRejectsSameLengthCheckpointCorruption();
  testDirectWriteCheckpointAndReady();
  testResumeSkipsDurablePrefixWithoutRewriting();
  testIncompleteStreamCanBeDiscardedForProtocolArbitration();
  testUnselectedReadyStreamCanBeSupersededByArchive();
  testInvalidUnselectedStreamCanBeSupersededWithoutRemovingActiveMap();
  testMismatchedIdentityCannotReuseCheckpoint();
  testCorruptCheckpointAndPartAreDiscarded();
  testActiveRootConflictFailsClosed();
  testOutOfOrderConsumerCallbacksFailClosed();
  testRecoveryCompletesReadyPointerTransaction();
  testRecoveryRollsBackCorruptReadySelection();
  testBootReconstructsMissingPendingMarker();
  testBootDoesNotGuessBetweenMultipleReadyRoots();
  testReadyMarkerRequiresStructuralValidationVersion();
  testActivePointerWriteFailureRemainsRecoverable();
  testUnreadableActivePointerRestoresPreviousMap();
  testInvalidReadyRootAndMissingPointerRestorePreviousMap();
  testReadyPayloadDamageCannotBeSkippedOrActivated();
  testSemanticBackupRecovery();
  testPreviousRootIdentityIsProtected();
  testRollbackRejectsMismatchedPreviousIdentity();
  testConsumedReadyRootsAreNotReactivatedAndRemainInLibrary();
  testSelectedReadyMarkerIsSettledNotPending();
  testPreviousReadyMarkerIsSettledNotPending();
  testPreviousCleanupFailureHasItsOwnCode();
  testFrozenMapIdEdgesInstallAndActivate();
  testCrashBoundariesRemainRetryableWithMonotonicFinalization();
  testEveryInstallerMutationAndInterruptedRecovery();
  testSuccessfulReadbackDoesNotProvePowerDurability();
  testLargeDirectoryCleanupStreamsEntries();
  testTransportIndependentReceiverOwnsExactBodyLifecycle();
  testStartingNewStreamPrunesAbandonedPausedSessions();
  std::cout << "map_stream_install tests passed\n";
  return 0;
}
