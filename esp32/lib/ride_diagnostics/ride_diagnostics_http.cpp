#include "ride_diagnostics_http.hpp"

#include "../storage/storage.hpp"
#include "../device_transfer/device_transfer_failure_policy.hpp"
#include "ride_diagnostics.hpp"
#include "ride_diagnostics_http_policy.hpp"
#include "ride_diagnostics_index_policy.hpp"
#include "catalog_v2.hpp"

#include <Arduino.h>
#include <dirent.h>
#include <esp_memory_utils.h>
#include <fcntl.h>
#include <mbedtls/sha256.h>
#include <sys/stat.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

extern Storage storage;

namespace ride_diagnostics {
namespace {

constexpr const char *kPrefix = "/device-diagnostics/v1/";
constexpr std::size_t kMaximumChunks = 256;
constexpr std::size_t kMaximumIndexBytes = 64 * 1024;
constexpr uint32_t kIndexHashProgressBytes = 32U * 1024U;

struct Chunk {
  uint32_t boot = 0;
  uint32_t number = 0;
  uint32_t bytes = 0;
  std::string path;
  std::string cachedDigest{};
};

struct ChunkIndex {
  std::vector<Chunk> chunks;
  bool readable = true;
};

bool chunkOlder(const Chunk &left, const Chunk &right) {
  return std::tie(left.boot, left.number) <
         std::tie(right.boot, right.number);
}

bool parseUnsigned(const std::string &value, uint32_t &out) {
  if (value.empty() || value.size() > 10)
    return false;
  uint64_t parsed = 0;
  for (char c : value) {
    if (c < '0' || c > '9')
      return false;
    parsed = parsed * 10 + static_cast<unsigned>(c - '0');
    if (parsed > UINT32_MAX)
      return false;
  }
  out = static_cast<uint32_t>(parsed);
  return true;
}

std::string jsonEscape(const std::string &value) {
  std::string escaped;
  escaped.reserve(value.size() + 8);
  for (char c : value) {
    if (c == '"' || c == '\\') {
      escaped.push_back('\\');
      escaped.push_back(c);
    } else if (c == '\n') {
      escaped += "\\n";
    } else if (c == '\r') {
      escaped += "\\r";
    } else {
      escaped.push_back(c);
    }
  }
  return escaped;
}

bool requestStillAuthorized(
    device_transfer::HttpTransferServer *server,
    const device_transfer::HttpRequest &request) {
  if (server == nullptr)
    return false;
  const bool authorized = server->isRequestAuthorized(request);
  if (!authorized)
    return false;
  const bool modeMatches = server->activity().mode == "diagnostics";
  server->noteDiagnosticsModeDecision(modeMatches);
  return modeMatches;
}

// Diagnostics normally stream from removable SD on this PSRAM-stack worker.
// When FFat backs /sdcard, each file-system step instead runs on the transfer
// owner's internal stack (see http_policy::storageCallPlacement).
bool runStorageCall(device_transfer::HttpTransferServer *server,
                    void (*call)(void *), void *context) {
  uint32_t stackMarker = 0;
  return http_policy::runStorageCall(
      storage.hasInternalFallbackMounted(), esp_ptr_internal(&stackMarker),
      [server](void (*dispatched)(void *), void *dispatchedContext) {
        return server != nullptr &&
               server->runOnInternalStack(dispatched, dispatchedContext);
      },
      call, context);
}

template <typename Step>
bool runStorage(device_transfer::HttpTransferServer *server, Step &step) {
  return runStorageCall(
      server, [](void *context) { (*static_cast<Step *>(context))(); }, &step);
}

// Exports read through raw descriptors, like the recorder that writes them:
// fopen() aborts when newlib cannot allocate its stream lock from internal RAM.
int closeFile(device_transfer::HttpTransferServer *server, int file) {
  int result = -1;
  auto closeStep = [&] { result = storage.closeDescriptor(file); };
  return runStorage(server, closeStep) ? result : -1;
}

bool sha256File(const char *path, std::string &out, uint32_t &bytes,
                uint32_t expectedBytes,
                device_transfer::TransferClient &client,
                device_transfer::HttpTransferServer *server,
                const device_transfer::HttpRequest &request) {
  int file = -1;
  auto openStep = [&] { file = storage.openDescriptor(path, O_RDONLY); };
  if (!runStorage(server, openStep) || file < 0)
    return false;
  mbedtls_sha256_context context;
  mbedtls_sha256_init(&context);
  if (mbedtls_sha256_starts(&context, 0) != 0) {
    mbedtls_sha256_free(&context);
    closeFile(server, file);
    return false;
  }
  uint8_t buffer[4096];
  bytes = 0;
  uint32_t lastResponseProgressBytes = 0;
  bool ok = true;
  // The index already snapshots the closed file's exact stat size. Read only
  // those bytes instead of issuing one extra read past EOF. Some embedded
  // FAT/VFS paths report that probe as an I/O error even after all requested
  // bytes were returned, which used to abort the response immediately after
  // its final progress byte and before the chunk digest was emitted.
  while (bytes < expectedBytes) {
    if (!requestStillAuthorized(server, request)) {
      ok = false;
      break;
    }
    const size_t remaining = expectedBytes - bytes;
    StorageReadEvidence read;
    read.error = true; // Kept only when the read step could not run.
    auto readStep = [&] {
      read = storage.readDescriptor(
          file, buffer, std::min<std::size_t>(remaining, sizeof(buffer)));
    };
    if (!runStorage(server, readStep) || read.error || read.returned == 0) {
      ok = false;
      break;
    }
    const size_t count = read.returned;
    if (mbedtls_sha256_update(&context, buffer, count) != 0) {
      ok = false;
      break;
    }
    bytes += static_cast<uint32_t>(count);
    if (bytes - lastResponseProgressBytes >= kIndexHashProgressBytes ||
        bytes == expectedBytes) {
      static constexpr uint8_t progress = ' ';
      if (!device_transfer::writeHttpBytes(client, &progress, 1)) {
        ok = false;
        break;
      }
      lastResponseProgressBytes = bytes;
    }
  }
  uint8_t digest[32] = {};
  if (ok)
    ok = mbedtls_sha256_finish(&context, digest) == 0;
  mbedtls_sha256_free(&context);
  if (closeFile(server, file) != 0)
    ok = false;
  if (!ok)
    return false;
  static constexpr char hex[] = "0123456789abcdef";
  out.clear();
  out.reserve(64);
  for (uint8_t byte : digest) {
    out.push_back(hex[(byte >> 4) & 0x0f]);
    out.push_back(hex[byte & 0x0f]);
  }
  return true;
}

std::size_t indexHashProgressCharacters(uint32_t bytes) {
  return (static_cast<std::size_t>(bytes) + kIndexHashProgressBytes - 1U) /
         kIndexHashProgressBytes;
}

ChunkIndex listChunks(
    device_transfer::HttpTransferServer *server,
    const device_transfer::HttpRequest &request) {
  ChunkIndex index;
  std::vector<Chunk> &chunks = index.chunks;
  chunks.reserve(kMaximumChunks);
  char bootsRoot[192] = {};
  const int rootLength = snprintf(bootsRoot, sizeof(bootsRoot),
           "%s/BICINO/DIAGNOSTICS/v1/boots",
           storage.diagnosticsRootPath());
  if (rootLength < 0 || static_cast<std::size_t>(rootLength) >= sizeof(bootsRoot)) {
    index.readable = false;
    return index;
  }
  DIR *boots = opendir(bootsRoot);
  if (boots == nullptr) {
    index.readable = false;
    return index;
  }
  while (struct dirent *bootEntry = readdir(boots)) {
    if (!requestStillAuthorized(server, request)) {
      closedir(boots);
      index.readable = false;
      return index;
    }
    uint32_t boot = 0;
    if (!parseUnsigned(bootEntry->d_name, boot))
      continue;
    char directory[192] = {};
    const int directoryLength = snprintf(directory, sizeof(directory), "%s/%s", bootsRoot,
             bootEntry->d_name);
    if (directoryLength < 0 || static_cast<std::size_t>(directoryLength) >= sizeof(directory)) {
      index.readable = false;
      continue;
    }
    DIR *dir = opendir(directory);
    if (dir == nullptr) {
      index.readable = false;
      continue;
    }
    while (struct dirent *entry = readdir(dir)) {
      if (!requestStillAuthorized(server, request)) {
        closedir(dir);
        closedir(boots);
        index.readable = false;
        return index;
      }
      const std::string name(entry->d_name);
      if (name.size() < 14 || name.rfind("events-", 0) != 0 ||
          name.substr(name.size() - 6) != ".jsonl")
        continue;
      const std::string number = name.substr(7, name.size() - 7 - 6);
      uint32_t chunkNumber = 0;
      if (!parseUnsigned(number, chunkNumber) ||
          !isClosedChunk(boot, chunkNumber))
        continue;
      char path[220] = {};
      const int pathLength = snprintf(path, sizeof(path), "%s/%s", directory, name.c_str());
      if (pathLength < 0 || static_cast<std::size_t>(pathLength) >= sizeof(path)) {
        index.readable = false;
        continue;
      }
      struct stat metadata = {};
      if (::stat(path, &metadata) != 0 || !S_ISREG(metadata.st_mode)) {
        index.readable = false;
        continue;
      }
      const index_policy::CandidateDisposition disposition =
          index_policy::classifyCandidate(metadata.st_size, kChunkBytes);
      // FAT can retain a zero-byte crash artifact when power is lost between
      // create and the first complete JSONL write. It contains no evidence and
      // is deliberately omitted. Non-empty invalid candidates fail the index
      // instead of being silently hidden from the phone.
      if (disposition == index_policy::CandidateDisposition::IgnoreEmpty)
        continue;
      if (disposition == index_policy::CandidateDisposition::Reject) {
        index.readable = false;
        continue;
      }
      Chunk candidate = {boot, chunkNumber,
                         static_cast<uint32_t>(metadata.st_size), path};
      catalog_v2::Descriptor descriptor;
      if (catalog_v2::read(storage, path, boot, chunkNumber, candidate.bytes, descriptor))
        candidate.cachedDigest = catalog_v2::hex(descriptor);

      if (chunks.size() < kMaximumChunks) {
        chunks.push_back(std::move(candidate));
      } else {
        // The bounded response must never masquerade as the full inventory.
        // Pruning may be deferred by a snapshot lease; retry after it expires.
        index.readable = false;
      }
    }
    closedir(dir);
  }
  closedir(boots);
  std::sort(chunks.begin(), chunks.end(), chunkOlder);
  return index;
}

bool writeBodySegment(device_transfer::TransferClient &client,
                      const std::string &body) {
  std::size_t offset = 0;
  while (offset < body.size()) {
    const std::size_t count =
        std::min<std::size_t>(4096, body.size() - offset);
    if (!device_transfer::writeHttpBytes(
            client,
            reinterpret_cast<const uint8_t *>(body.data() + offset),
            count)) {
      return false;
    }
    offset += count;
  }
  return true;
}

bool sendBody(device_transfer::TransferClient &client, const std::string &body,
              const char *contentType,
              device_transfer::HttpTransferServer *server,
              const device_transfer::HttpRequest &request) {
  if (!requestStillAuthorized(server, request) ||
      !device_transfer::sendHttpHead(client, 200, body.size(), contentType)) {
    return false;
  }
  std::size_t offset = 0;
  while (offset < body.size()) {
    if (!requestStillAuthorized(server, request)) {
      client.stop();
      return false;
    }
    const std::size_t count =
        std::min<std::size_t>(4096, body.size() - offset);
    if (!device_transfer::writeHttpBytes(
            client,
            reinterpret_cast<const uint8_t *>(body.data() + offset),
            count)) {
      return false;
    }
    offset += count;
  }
  return true;
}

std::string indexEntryPrefix(const Chunk &chunk) {
  return std::string("{\"bootSequence\":") + std::to_string(chunk.boot) +
         ",\"chunk\":" + std::to_string(chunk.number) +
         ",\"bytes\":" + std::to_string(chunk.bytes) +
         ",\"sha256\":\"";
}

bool sendIndex(device_transfer::TransferClient &client,
               const ChunkIndex &index, const Stats &snapshot,
               device_transfer::HttpTransferServer *server,
               const device_transfer::HttpRequest &request) {
  const std::vector<Chunk> &chunks = index.chunks;
  const std::string prefix =
      std::string("{\"schema\":1,\"source\":\"firmware\",\"bootSequence\":") +
      std::to_string(currentBootSequence()) +
      ",\"activeChunk\":" + std::to_string(currentActiveChunk()) +
      ",\"stats\":{\"enqueued\":" + std::to_string(snapshot.enqueued) +
      ",\"written\":" + std::to_string(snapshot.written) +
      ",\"dropped\":" + std::to_string(snapshot.dropped) +
      ",\"storageErrors\":" + std::to_string(snapshot.storageErrors) +
      "},\"chunks\":[";
  const std::string suffix = "]}";
  constexpr std::size_t kDigestCharacters = 64;
  constexpr std::size_t kEntrySuffixCharacters = 2; // \"}
  std::size_t contentLength = prefix.size() + suffix.size();
  for (std::size_t chunkIndex = 0; chunkIndex < chunks.size(); ++chunkIndex) {
    contentLength += (chunkIndex == 0 ? 0 : 1) +
                     (chunks[chunkIndex].cachedDigest.empty() ? indexHashProgressCharacters(chunks[chunkIndex].bytes) : 0) +
                     indexEntryPrefix(chunks[chunkIndex]).size() +
                     kDigestCharacters + kEntrySuffixCharacters;
    if (contentLength > kMaximumIndexBytes) {
      endTransferSnapshotLease();
      return device_transfer::sendHttpError(
          client, 413, "index_too_large",
          "diagnostic index exceeds the response limit");
    }
  }

  // Send the fixed-length prefix before hashing retained chunks. A full
  // retention window can take longer to hash than iOS permits a connected
  // response to remain silent. sha256File emits pre-counted JSON whitespace
  // while reading each bounded chunk, so even a slow SD file keeps the stream
  // active without exposing an unverified digest or weakening the exact-byte
  // contract.
  if (!requestStillAuthorized(server, request) ||
      !device_transfer::sendHttpHead(client, 200, contentLength,
                                     "application/json") ||
      !writeBodySegment(client, prefix)) {
    endTransferSnapshotLease();
    return false;
  }

  for (std::size_t chunkIndex = 0; chunkIndex < chunks.size(); ++chunkIndex) {
    if (!requestStillAuthorized(server, request)) {
      endTransferSnapshotLease();
      client.stop();
      return false;
    }
    const Chunk &chunk = chunks[chunkIndex];
    uint32_t bytes = chunk.bytes;
    std::string digest = chunk.cachedDigest;
    if ((digest.empty() && !sha256File(chunk.path.c_str(), digest, bytes, chunk.bytes, client,
                    server, request)) ||
        bytes == 0 || bytes != chunk.bytes || bytes > kChunkBytes ||
        digest.size() != kDigestCharacters) {
      endTransferSnapshotLease();
      client.stop();
      return false;
    }
    if (!requestStillAuthorized(server, request)) {
      endTransferSnapshotLease();
      client.stop();
      return false;
    }
    const std::string entry =
        (chunkIndex == 0 ? "" : ",") + indexEntryPrefix(chunk) + digest +
        "\"}";
    if (!writeBodySegment(client, entry)) {
      endTransferSnapshotLease();
      return false;
    }
  }
  if (!requestStillAuthorized(server, request) ||
      !writeBodySegment(client, suffix)) {
    endTransferSnapshotLease();
    client.stop();
    return false;
  }
  return true;
}

bool sendFile(device_transfer::TransferClient &client, const Chunk &chunk,
              device_transfer::HttpTransferServer *server,
              const device_transfer::HttpRequest &request) {
  if (!requestStillAuthorized(server, request)) {
    client.noteFailure(device_transfer::TransferFailureReason::Authorization);
    client.noteFileAbortBranch(device_transfer::TransferFileAbortBranch::AuthorizationBeforeOpen);
    client.stop();
    return false;
  }
  int file = -1;
  auto openStep = [&] {
    file = storage.openDescriptor(chunk.path.c_str(), O_RDONLY);
  };
  if (!runStorage(server, openStep) || file < 0)
    return device_transfer::sendHttpError(client, 404, "chunk_missing",
                                          "diagnostic chunk is unavailable");
  if (!device_transfer::sendHttpHead(client, 200, chunk.bytes, "application/x-ndjson")) {
    client.noteFileAbortBranch(device_transfer::TransferFileAbortBranch::Header);
    closeFile(server, file);
    return false;
  }
  uint8_t buffer[4096];
  uint32_t sent = 0;
  while (sent < chunk.bytes) {
    if (!requestStillAuthorized(server, request)) {
      client.noteFailure(device_transfer::TransferFailureReason::Authorization);
      client.noteFileAbortBranch(device_transfer::TransferFileAbortBranch::AuthorizationDuringBody);
      closeFile(server, file);
      client.stop();
      return false;
    }
    const size_t remaining = chunk.bytes - sent;
    const size_t requested = std::min(remaining, sizeof(buffer));
    StorageReadEvidence read;
    read.requested = requested;
    read.error = true; // Kept only when the read step could not run.
    auto readStep = [&] {
      read = storage.readDescriptor(file, buffer, requested);
    };
    (void)runStorage(server, readStep);
    const size_t count = read.returned;
    if (device_transfer::failure_policy::fileReadFailed(count, read.error)) {
      client.noteFileRead(read.requested, count, read.errorNumber,
                          read.error, read.eof);
      client.noteFileAbortBranch(device_transfer::TransferFileAbortBranch::Read);
      closeFile(server, file);
      return false;
    }
    if (!device_transfer::writeHttpBytes(client, buffer, count)) {
      client.noteFileAbortBranch(device_transfer::TransferFileAbortBranch::Write);
      closeFile(server, file);
      return false;
    }
    sent += static_cast<uint32_t>(count);
  }
  const int closeResult = closeFile(server, file);
  if (sent != chunk.bytes || closeResult != 0) {
    client.noteFailure(device_transfer::TransferFailureReason::FileRead);
    client.noteFileAbortBranch(device_transfer::TransferFileAbortBranch::Close);
    return false;
  }
  return true;
}

bool resolveClosedChunk(uint32_t boot, uint32_t number, Chunk &chunk) {
  if (!isClosedChunk(boot, number))
    return false;
  char path[220] = {};
  snprintf(path, sizeof(path),
           "%s/BICINO/DIAGNOSTICS/v1/boots/%lu/events-%06lu.jsonl",
           storage.diagnosticsRootPath(),
           static_cast<unsigned long>(boot),
           static_cast<unsigned long>(number));
  struct stat metadata = {};
  if (::stat(path, &metadata) != 0 || !S_ISREG(metadata.st_mode) ||
      metadata.st_size <= 0 ||
      static_cast<uint64_t>(metadata.st_size) > kChunkBytes) {
    return false;
  }
  chunk.boot = boot;
  chunk.number = number;
  chunk.bytes = static_cast<uint32_t>(metadata.st_size);
  chunk.path = path;
  return true;
}

} // namespace

RideDiagnosticsHttp::RideDiagnosticsHttp(device_transfer::HttpTransferServer *server)
    : server_(server) {}

void RideDiagnosticsHttp::configure(device_transfer::HttpTransferServer *server) {
  exitAfterResponse_ = false;
  endTransferSnapshotLease();
  server_ = server;
}

bool RideDiagnosticsHttp::handleRequest(
    const device_transfer::HttpRequest &request, device_transfer::TransferClient &client) {
  if (server_ == nullptr || !server_->isRequestAuthorized(request) ||
      server_->activity().mode != "diagnostics") {
    device_transfer::sendHttpError(client, 401, "unauthorized",
                                   "diagnostics session is not authorized");
    return true;
  }
  server_->noteDiagnosticsModeDecision(true);
  const http_policy::Route route =
      http_policy::parseRoute(request.method, request.path, kPrefix);
  if (route.kind != http_policy::RouteKind::Exit) {
    // A prior peer may have failed to close its exit response cleanly. Any
    // authenticated non-exit request belongs to the live session and cancels
    // that stale deferred shutdown.
    exitAfterResponse_ = false;
    refreshTransferSnapshotLease();
  }
  if (route.kind == http_policy::RouteKind::Unknown) {
    return device_transfer::sendHttpError(client, 404, "not_found",
                                          "diagnostic endpoint not found");
  }
  if (route.kind == http_policy::RouteKind::Policy) {
    return sendBody(client, capturePolicyJson(), "application/json", server_, request);
  }
  if (route.kind == http_policy::RouteKind::Status) {
    const Stats snapshot = stats();
    const std::string body =
        std::string("{\"schema\":1,\"ready\":") +
        (snapshot.recorderReady ? "true" : "false") + ",\"bootSequence\":" +
        std::to_string(currentBootSequence()) +
        ",\"activeChunk\":" + std::to_string(currentActiveChunk()) +
        ",\"storageAvailable\":" +
        (snapshot.storageAvailable ? "true" : "false") + "}";
    return sendBody(client, body, "application/json", server_, request);
  }
  if (route.kind == http_policy::RouteKind::Index) {
    beginTransferSnapshotLease();
    ChunkIndex index;
    auto listStep = [&] { index = listChunks(server_, request); };
    if (!runStorage(server_, listStep))
      index.readable = false;
    if (!requestStillAuthorized(server_, request)) {
      endTransferSnapshotLease();
      client.stop();
      return false;
    }
    if (!index.readable) {
      endTransferSnapshotLease();
      return device_transfer::sendHttpError(
          client, 500, "diagnostics_index_unreadable",
          "diagnostic inventory is oversized or contains unreadable non-empty chunks");
    }
    const Stats snapshot = stats();
    return sendIndex(client, index, snapshot, server_, request);
  }

  if (route.kind == http_policy::RouteKind::Chunk) {
    if (!isClosedChunk(route.boot, route.chunk))
      return device_transfer::sendHttpError(client, 404, "chunk_unavailable",
                                            "diagnostic chunk is unavailable");
    Chunk chunk;
    bool resolved = false;
    auto resolveStep = [&] {
      resolved = resolveClosedChunk(route.boot, route.chunk, chunk);
    };
    if (!runStorage(server_, resolveStep) || !resolved)
      return device_transfer::sendHttpError(client, 404, "chunk_unavailable",
                                            "diagnostic chunk is unavailable");
    return sendFile(client, chunk, server_, request);
  }

  if (route.kind == http_policy::RouteKind::ActiveTail) {
    std::string tail;
    if (!liveTailJson(route.boot, route.chunk, tail))
      return device_transfer::sendHttpError(client, 503, "live_tail_unavailable",
                                            "bounded observation cache is busy or unavailable");
    return sendBody(client, tail, "application/json", server_, request);
  }

  if (route.kind == http_policy::RouteKind::Exit) {
    if (request.hasContentLength && request.contentLength != 0)
      return device_transfer::sendHttpError(client, 400, "body_not_allowed",
                                            "session exit does not accept a body");
    exitAfterResponse_ = true;
    endTransferSnapshotLease();
    return sendBody(client, "{\"ok\":true}", "application/json", server_,
                    request);
  }

  return device_transfer::sendHttpError(client, 404, "not_found",
                                        "diagnostic endpoint not found");
}

void RideDiagnosticsHttp::responseDidComplete(
    const device_transfer::HttpRequest &, bool peerClosedCleanly) {
  if (exitAfterResponse_ && peerClosedCleanly && server_ != nullptr) {
    exitAfterResponse_ = false;
    server_->setEnabled(false);
  }
}

void RideDiagnosticsHttp::responseDidAbort(
    const device_transfer::HttpRequest &request) {
  if (request.method == "POST" &&
      http_policy::parseRoute(request.method, request.path, kPrefix).kind ==
          http_policy::RouteKind::Exit) {
    exitAfterResponse_ = false;
  }
}

} // namespace ride_diagnostics
