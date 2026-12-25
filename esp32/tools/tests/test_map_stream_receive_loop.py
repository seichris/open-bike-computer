"""Runs the map upload's real receive loop against a simulated connection."""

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
CLIENT = (between(TLS, "int TransferClient::receiveFromSocket(", "size_t TransferClient::write(") +
          between(TLS, "uint8_t TransferClient::connected()", "void TransferClient::resetHttpResponsePolicy("))
STATS = between(TLS_HEADER, "struct TransferReceiveStats {", "enum class TransferTlsFailureStage")
CONTEXT = between(TLS_HEADER, "  struct ReceiveContext {", "  static int receiveFromSocket(")

# The TLS client's receive functions and the loop are the firmware's own code.
# Only the socket, the TLS library and the clock are simulated.
FIXTURE = r'''
#include <algorithm>
#include <array>
#include <cassert>
#include <cerrno>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <string>
#include <type_traits>
#include <vector>
#include <sys/types.h>
using TickType_t = uint32_t;
#define pdMS_TO_TICKS(ms) (ms)
constexpr short POLLIN = 1, POLLERR = 8, POLLHUP = 16, POLLNVAL = 32;
constexpr int ESP_TLS_ERR_SSL_WANT_READ = -0x6900, ESP_TLS_ERR_SSL_WANT_WRITE = -0x6880;
struct pollfd { int fd; short events, revents; };
uint64_t clockUs = 0;
uint32_t micros() { return static_cast<uint32_t>(clockUs); }
uint32_t millis() { return static_cast<uint32_t>(clockUs / 1000); }
void delay(uint32_t ms) { clockUs += ms * 1000ULL; }
int taskDelays = 0;
void vTaskDelay(uint32_t ticks) { ++taskDelays; clockUs += ticks * 1000ULL; }
struct mbedtls_net_context { int fd; };
struct esp_tls {};
enum class TransferFailureReason { SocketPoll, TlsRead };
''' + STATS + r'''
struct TransferClient {
  esp_tls session; esp_tls *tls_ = &session;
  bool connected_ = true; int socket_ = 3;
  int lastPollResult_ = 0, lastRawTlsResult_ = 0, lastWriteErrno_ = 0; short lastPollFlags_ = 0;
  int failures = 0;
  void noteFailure(TransferFailureReason) { ++failures; }
''' + CONTEXT + r'''
  static int receiveFromSocket(void *context, unsigned char *buffer, size_t length);
  ReceiveContext receive_;
  void resetReceiveStats() { receive_.gapUs = 0; receive_.stats = {}; }
  const TransferReceiveStats &receiveStats() const { return receive_.stats; }
  int available(); int read(); int read(uint8_t *data, size_t size);
  uint8_t connected(); void waitReadable(uint32_t timeoutMs);
  // The peer: records made of socket segments, then optionally a close or reset.
  struct Segment { uint64_t arrivesUs; size_t bytes; bool endsRecord; };
  std::vector<Segment> segments;
  uint64_t closedAtUs = UINT64_MAX, resetAtUs = UINT64_MAX;
  int wantReads = 0, polls = 0;
  size_t next = 0, decrypted = 0, delivered = 0;
  void record(uint64_t arrivesUs, size_t bytes) { segments.push_back({arrivesUs, bytes, true}); }
};
TransferClient *current = nullptr;
int poll(pollfd *descriptor, int, int timeoutMs) {
  TransferClient &peer = *current;
  if (timeoutMs) ++peer.polls;
  const uint64_t deadline = clockUs + timeoutMs * 1000ULL;
  const uint64_t readable = peer.next < peer.segments.size() ? peer.segments[peer.next].arrivesUs
                                                             : peer.closedAtUs;
  const uint64_t event = std::min(readable, peer.resetAtUs);
  if (event > deadline) { clockUs = deadline; descriptor->revents = 0; return 0; }
  clockUs = std::max(clockUs, event);
  descriptor->revents = peer.resetAtUs <= clockUs ? POLLERR : POLLIN;
  return 1;
}
int mbedtls_net_recv(void *context, unsigned char *, size_t) {
  assert(static_cast<mbedtls_net_context *>(context)->fd == 3);
  TransferClient &peer = *current;
  if (peer.next == peer.segments.size()) return 0;
  clockUs = std::max(clockUs, peer.segments[peer.next].arrivesUs);
  return static_cast<int>(peer.segments[peer.next].bytes);
}
ssize_t esp_tls_get_bytes_avail(esp_tls *) { return static_cast<ssize_t>(current->decrypted); }
// Blocks for the rest of a record like the library, then decrypts it.
ssize_t esp_tls_conn_read(esp_tls *, void *data, size_t size) {
  TransferClient &peer = *current;
  if (!peer.decrypted && peer.wantReads) { --peer.wantReads; clockUs += 1000; return ESP_TLS_ERR_SSL_WANT_READ; }
  for (size_t bytes = 0; !peer.decrypted;) {
    unsigned char scratch;
    const int received = TransferClient::receiveFromSocket(&peer.receive_, &scratch, 1);
    if (received <= 0) return received;
    bytes += static_cast<size_t>(received);
    if (peer.segments[peer.next++].endsRecord) { peer.decrypted = bytes; clockUs += 200; }
  }
  const size_t count = std::min(size, peer.decrypted);
  for (size_t i = 0; i < count; ++i) static_cast<uint8_t *>(data)[i] = static_cast<uint8_t>(peer.delivered++ * 7);
  peer.decrypted -= count;
  return static_cast<ssize_t>(count);
}
''' + CLIENT + r'''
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
  client.receive_.socket.fd = client.socket_;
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
    for (int i = 0; i < 100; ++i) client.record(i * 70000ULL, 16384);
    const auto result = run(client, receiver, server, {100 * 16384, true});
    assert(result.remaining == 0 && !result.cancelled && result.hashed == 100 * 16384);
    assert(receiver.slices.size() == 400);
    assert(std::all_of(receiver.slices.begin(), receiver.slices.end(), [](size_t n) { return n == 4096; }));
    assert(client.polls < 500);  // It polled about every millisecond before.
    // Sampled at the start, with every published progress and at the end.
    assert(result.published > 1 && result.samples == result.published + 2);
    const auto &t = receiver.timings;
    assert(t.feedMs == 400 && t.decryptMs == 20 && t.reads == 100 && result.recorded == 100 * 16384);
    assert(t.waitMs > 6000 && t.longestMs >= 60 && t.longestMs <= 70);
    // Every millisecond of the upload is in one of the parts.
    assert(t.streamMs - (t.waitMs + t.decryptMs + t.feedMs) <= 3);
  }
  {
    // A record in three pieces: the waits inside the read are network time, not
    // decryption. A read that only wants more data changes nothing.
    clockUs = 0; TransferClient client; Receiver receiver; TransferServer server;
    client.segments = {{0, 5000, false}, {50000, 5000, false}, {120000, 6384, true}};
    client.wantReads = 2;
    assert(run(client, receiver, server, {16384, false}).remaining == 0);
    const auto &t = receiver.timings;
    assert(receiver.slices.size() == 4 && t.reads == 3 && t.feedMs == 4);
    assert(t.waitMs >= 117 && t.waitMs <= 120 && t.longestMs == 70 && t.decryptMs <= 3);
  }
  {
    // Never more than the declared body, whatever the record holds.
    TransferClient client; Receiver receiver; TransferServer server;
    client.record(0, 6000);
    assert(run(client, receiver, server, {5000, false}).remaining == 0);
    assert((receiver.slices == std::vector<size_t>{4096, 904}));
  }
  {
    // A silent peer ends the upload after ten seconds.
    clockUs = 0; TransferClient client; Receiver receiver; TransferServer server;
    client.record(0, 1000);
    const auto result = run(client, receiver, server, {5000, false});
    assert(result.remaining == 4000 && !result.cancelled);
    assert(clockUs > 10000000 && clockUs < 10100000 && client.polls < 600);
    assert(receiver.timings.longestMs >= 10000);
  }
  for (const bool reset : {false, true}) {
    // A closed or reset connection ends the upload at once, after everything
    // received before, and its dead time is not counted as network wait.
    clockUs = 0; taskDelays = 0; TransferClient client; Receiver receiver; TransferServer server;
    client.record(0, 1000);
    (reset ? client.resetAtUs : client.closedAtUs) = 500000;
    const auto result = run(client, receiver, server, {5000, false});
    assert(result.remaining == 4000 && !result.cancelled && client.failures == 1);
    assert(clockUs >= 500000 && clockUs < 510000);
    assert(receiver.timings.longestMs >= 490 && receiver.timings.longestMs <= 501);
    // Only the reset makes poll() return without readable data.
    assert(taskDelays == (reset ? 1 : 0));
  }
  {
    // Called on a dead connection, the wait still gives up the processor.
    clockUs = 0; taskDelays = 0; TransferClient client; current = &client; client.connected_ = false;
    client.waitReadable(20);
    assert(taskDelays == 1 && clockUs == 1000 && client.polls == 0);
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
    client.record(0, 16384); receiver.rejectAt = 5000;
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
        self.assertLess(begin.index("receive_.socket.fd = socket_;"), begin.index("mbedtls_ssl_set_bio("))
        receive = between(TLS, "int TransferClient::receiveFromSocket(", "void TransferClient::waitReadable(")
        self.assertIn("mbedtls_net_recv(context, buffer, length)", receive)

    def test_the_receive_buffer_stays_out_of_internal_memory(self):
        install = between(HTTP, "bool MapTransferHttpServer::handleInstallStream(",
                          "void MapTransferHttpServer::handleStatus(")
        self.assertIn("makeActivationWorkspace<std::array<uint8_t, kReceiveBufferBytes>>()", install)


if __name__ == "__main__":
    unittest.main()
