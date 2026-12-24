"""Runs the map upload's real receive loop against a fake TLS connection."""

from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).parents[2]
HTTP = (ROOT / "lib/map_transfer_http/map_transfer_http.cpp").read_text(encoding="utf-8")
TLS_HEADER = (ROOT / "lib/device_transfer/device_transfer_tls.hpp").read_text(encoding="utf-8")
TLS = (ROOT / "lib/device_transfer/device_transfer_tls.cpp").read_text(encoding="utf-8")


def between(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


LOOP = between(HTTP, "  uint64_t remaining = request.contentLength;",
               "  // A complete signed body is only prepared.")
WAIT = between(TLS, "int TransferClient::receiveFromSocket(", "int TransferClient::available()")
STATS = between(TLS_HEADER, "struct TransferReceiveStats {", "enum class TransferTlsFailureStage")
CONTEXT = between(TLS_HEADER, "  struct ReceiveContext {", "  static int receiveFromSocket(")

FIXTURE = r'''
#include <algorithm>
#include <array>
#include <cassert>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>
using TickType_t = uint32_t;
#define pdMS_TO_TICKS(ms) (ms)
constexpr short POLLIN = 1, POLLHUP = 16;
struct pollfd { int fd; short events, revents; };
uint64_t clockUs = 0;
uint32_t micros() { return static_cast<uint32_t>(clockUs); }
uint32_t millis() { return static_cast<uint32_t>(clockUs / 1000); }
void delay(uint32_t ms) { clockUs += ms * 1000ULL; }
void vTaskDelay(uint32_t ticks) { clockUs += ticks * 1000ULL; }

struct Record { uint64_t arrivesUs; size_t bytes; };
struct mbedtls_net_context { int fd; };
''' + STATS + r'''
struct TransferClient;
TransferClient *current = nullptr;
int poll(pollfd *descriptor, int, int timeoutMs);
struct TransferClient {
  std::vector<Record> records;
  bool connected_ = true, hungUp = false;
  int socket_ = 3, polls = 0;
  size_t next = 0, decrypted = 0, delivered = 0;
''' + CONTEXT + r'''
  static int receiveFromSocket(void *context, unsigned char *buffer, size_t length);
  ReceiveContext receive_;
  void resetReceiveStats() { receive_.gapUs = 0; receive_.stats = {}; }
  const TransferReceiveStats &receiveStats() const { return receive_.stats; }
  bool ready() const { return next < records.size() && records[next].arrivesUs <= clockUs; }
  // Same answers as the TLS adapter: decrypted bytes, else 1 for a readable socket.
  int available() {
    if (!connected_) return 0;
    if (hungUp && next == records.size() && !decrypted) { connected_ = false; return 0; }
    if (decrypted) return static_cast<int>(decrypted);
    return ready() ? 1 : 0;
  }
  int read(uint8_t *data, size_t size) {
    if (!decrypted) {
      assert(ready());
      decrypted = static_cast<size_t>(receiveFromSocket(&receive_, data, 0));
      clockUs += 200;  // decryption
    }
    const size_t count = std::min(size, decrypted);
    for (size_t i = 0; i < count; ++i) data[i] = static_cast<uint8_t>(delivered++ * 7);
    decrypted -= count;
    return static_cast<int>(count);
  }
  void waitReadable(uint32_t timeoutMs);
};
// The rest of the record is still on its way when its first bytes arrive.
int mbedtls_net_recv(void *context, unsigned char *, size_t) {
  assert(context == &current->receive_);
  clockUs += 300;
  return static_cast<int>(current->records[current->next++].bytes);
}
int poll(pollfd *descriptor, int, int timeoutMs) {
  ++current->polls;
  const uint64_t deadline = clockUs + timeoutMs * 1000ULL;
  if (current->hungUp && current->next == current->records.size()) {
    descriptor->revents = POLLHUP; return 1;
  }
  if (current->next < current->records.size() &&
      current->records[current->next].arrivesUs <= deadline) {
    clockUs = std::max(clockUs, current->records[current->next].arrivesUs);
    descriptor->revents = POLLIN; return 1;
  }
  clockUs = deadline; return 0;
}
''' + WAIT + r'''
struct Request { uint64_t contentLength = 0; bool mapOperationHeadersPresent = false; };
struct MapStreamInstallSnapshot {
  uint64_t receivedPayloadBytes = 0; uint8_t percent = 0;
  uint8_t progress() const { return percent; }
};
struct Timings { uint64_t streamMs, waitMs, longestMs, reads, decryptMs, feedMs; };
struct Receiver {
  MapStreamInstallSnapshot state; std::vector<size_t> slices; Timings timings{};
  uint64_t rejectAt = UINT64_MAX; size_t received = 0;
  bool failed() const { return received >= rejectAt; }
  bool feed(const uint8_t *data, size_t size) {
    for (size_t i = 0; i < size; ++i) assert(data[i] == static_cast<uint8_t>((received + i) * 7));
    received += size; slices.push_back(size); clockUs += 1000;
    state.receivedPayloadBytes += size; ++state.percent;
    return !failed();
  }
  const MapStreamInstallSnapshot &snapshot() const { return state; }
  void setTransportTimings(const Timings &value) { timings = value; }
};
struct Hasher { size_t bytes = 0; void update(const uint8_t *, size_t size) { bytes += size; } };
struct TransferServer {
  uint64_t revokedAtUs = UINT64_MAX;
  bool isRequestAuthorized(const Request &) { return clockUs < revokedAtUs; }
};
struct StreamMemoryLow { int samples = 0; void sample() { ++samples; } };
struct Result { uint64_t remaining; bool cancelled; int published, samples; size_t hashed; uint64_t recorded; };
Result run(TransferClient &client, Receiver &receiverValue, TransferServer &server, Request request) {
  current = &client;
  Receiver *receiver = &receiverValue;
  TransferServer *transferServer_ = &server;
  Hasher operationHasher;
  constexpr uint64_t kProgressPublishBytes = 256U * 1024U;
  constexpr uint32_t kProgressPublishMilliseconds = 500;
  uint64_t lastPublishedBytes = 0; uint32_t lastPublishedAt = millis(); uint8_t lastPublishedProgress = 255;
  bool operationAdmissionFailed = false;
  int published = 0, samples = 0; uint64_t recorded = 0;
  const auto publishProgress = [&](const MapStreamInstallSnapshot &snapshot) {
    ++published; lastPublishedBytes = snapshot.receivedPayloadBytes;
    lastPublishedAt = millis(); lastPublishedProgress = snapshot.progress();
  };
  const auto recordStreamTiming = [&](const MapStreamInstallSnapshot &, const StreamMemoryLow &memory, uint64_t bytes) {
    samples = memory.samples; recorded = bytes;
  };
  std::array<uint8_t, 4096> buffer{};
''' + LOOP + r'''
  return {remaining, cancelled, published, samples, operationHasher.bytes, recorded};
}
int main() {
  {
    // Whole records at 70 ms round trips: large reads, one wait per gap.
    TransferClient client; Receiver receiver; TransferServer server;
    for (int i = 0; i < 100; ++i) client.records.push_back({i * 70000ULL, 16384});
    const auto result = run(client, receiver, server, {100 * 16384, true});
    assert(result.remaining == 0 && !result.cancelled && result.hashed == 100 * 16384);
    assert(receiver.slices.size() == 400);
    assert(std::all_of(receiver.slices.begin(), receiver.slices.end(), [](size_t n) { return n == 4096; }));
    assert(client.polls < 500);  // It polled about every millisecond before.
    assert(result.published > 1 && result.samples == result.published + 1);
    const auto &t = receiver.timings;
    assert(t.feedMs == 400 && t.decryptMs == 20 && t.reads == 100 && result.recorded == 100 * 16384);
    assert(t.waitMs > 6000 && t.longestMs >= 60 && t.longestMs <= 70);
    // Every millisecond of the upload is in one of the parts.
    assert(t.streamMs - (t.waitMs + t.decryptMs + t.feedMs) <= 3);
  }
  {
    // Never more than the declared body, whatever the record holds.
    TransferClient client; Receiver receiver; TransferServer server;
    client.records = {{0, 6000}};
    assert(run(client, receiver, server, {5000, false}).remaining == 0);
    assert((receiver.slices == std::vector<size_t>{4096, 904}));
  }
  {
    // A silent peer ends the upload after ten seconds.
    clockUs = 0; TransferClient client; Receiver receiver; TransferServer server;
    client.records = {{0, 1000}};
    const auto result = run(client, receiver, server, {5000, false});
    assert(result.remaining == 4000 && !result.cancelled);
    assert(clockUs > 10000000 && clockUs < 10100000 && client.polls < 600);
  }
  {
    // A closed connection reaches the same limit without a busy loop.
    clockUs = 0; TransferClient client; Receiver receiver; TransferServer server;
    client.records = {{0, 1000}}; client.hungUp = true;
    assert(run(client, receiver, server, {5000, false}).remaining == 4000);
    assert(clockUs > 10000000 && clockUs < 10100000);
  }
  {
    // Revoking the transfer is noticed within one wait.
    clockUs = 0; TransferClient client; Receiver receiver; TransferServer server;
    server.revokedAtUs = 3000000;
    const auto result = run(client, receiver, server, {5000, false});
    assert(result.cancelled && clockUs <= 3020000);
  }
  {
    // A rejected slice stops the upload and is not added to the operation hash.
    clockUs = 0; TransferClient client; Receiver receiver; TransferServer server;
    client.records = {{0, 16384}}; receiver.rejectAt = 5000;
    assert(run(client, receiver, server, {16384, true}).hashed == 4096 && receiver.slices.size() == 2);
  }
}
'''


class MapStreamReceiveLoopTests(unittest.TestCase):
    def test_reads_whole_buffers_and_accounts_for_every_wait(self):
        with tempfile.TemporaryDirectory(prefix="map-receive-loop-") as temporary:
            path = Path(temporary)
            (path / "test.cpp").write_text(FIXTURE)
            subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            str(path / "test.cpp"), "-o", str(path / "test")], check=True)
            subprocess.run([str(path / "test")], check=True)

    def test_the_tls_library_keeps_its_own_socket_functions(self):
        begin = between(TLS, "bool TransferClient::begin(", "int TransferClient::receiveFromSocket(")
        self.assertIn("mbedtls_ssl_set_bio(context, &receive_, mbedtls_net_send,", begin)
        self.assertLess(begin.index("receive_.socket = socket_;"), begin.index("mbedtls_ssl_set_bio("))
        receive = between(TLS, "int TransferClient::receiveFromSocket(", "void TransferClient::waitReadable(")
        self.assertIn("mbedtls_net_recv(context, buffer, length)", receive)

    def test_the_receive_buffer_stays_out_of_internal_memory(self):
        install = between(HTTP, "bool MapTransferHttpServer::handleInstallStream(",
                          "void MapTransferHttpServer::handleStatus(")
        self.assertIn("makeActivationWorkspace<std::array<uint8_t, kReceiveBufferBytes>>()", install)


if __name__ == "__main__":
    unittest.main()
