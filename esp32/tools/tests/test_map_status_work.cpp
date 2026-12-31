#include "map_status_work.hpp"
#include <cassert>

int main() {
  using namespace map_status_work;
  Mailbox work;
  const Mailbox::Recipient first{{1, 1}, 42}, next{{1, 2}, 43};
  Revision revision{};
  unsigned jobs = 0;
  auto submit = [&] { ++jobs; return true; };
  auto poll = [&] { return work.poll(1, revision, true, submit); };

  work.request(Kind::Status, {}, 0);
  assert(!work.pending());
  work.request(Kind::Status, first, 0);
  assert(poll() == Result::Pending && jobs == 1);
  work.request(Kind::Status, first, 1);
  assert(poll() == Result::Pending && jobs == 1);
  for (auto &field : revision) {
    ++field;
    work.finish(Result::Ready);
    // Changed selection, library, capability or activation. Do not send.
    const auto previous = jobs;
    assert(poll() == Result::Pending && jobs == previous + 1);
  }
  work.finish(Result::Ready);
  assert(poll() == Result::Ready);
  work.cancel();
  assert(!work.pending());

  work.request(Kind::Status, first, 0);
  assert(poll() == Result::Pending);
  work.request(Kind::Entry, first, 1);
  work.request(Kind::Status, first, 2);
  assert(work.entering() && work.job() == Kind::Status);
  work.finish(Result::Failed);
  assert(poll() == Result::Pending && work.job() == Kind::Entry);
  // Disconnect and reuse the same handle. An obsolete entry must never enable.
  work.cancel();
  work.request(Kind::Status, next, 3);
  assert(poll() == Result::Pending && work.job() == Kind::Entry);
  work.finish(Result::Ready);
  assert(poll() == Result::Pending && work.job() == Kind::Status);
  assert(work.owner() == next && !work.entering());
  work.finish(Result::Ready);
  assert(work.poll(4, revision, false, submit) == Result::NoCard);
  work.cancel();

  // Continue the same owner across slices, including a busy retry. A version
  // change or replacement owner must restart with no borrowed input.
  work.request(Kind::Status, first, 10);
  assert(poll() == Result::Pending && !work.resuming());
  work.finish(Result::Paused);
  assert(work.poll(4100, revision, true, [] { return false; }) == Result::Pending);
  assert(work.resuming());
  assert(work.poll(4101, revision, true, submit) == Result::Pending && work.resuming());
  work.finish(Result::Paused);
  ++revision[0];
  assert(poll() == Result::Pending && !work.resuming());
  work.finish(Result::Paused);
  work.request(Kind::Status, next, 4200);
  assert(poll() == Result::Pending && !work.resuming());
  work.finish(Result::Ready);
  assert(poll() == Result::Ready);
  work.cancel();

  // A full queue is retried for three seconds, including across millis wrap.
  work.request(Kind::Entry, first, UINT32_MAX - 100);
  auto busy = [] { return false; };
  assert(work.poll(2898, revision, true, busy) == Result::Pending);
  work.request(Kind::Entry, first, 2898);
  assert(work.poll(2899, revision, true, busy) == Result::Busy);
  work.cancel();
  work.request(Kind::Entry, first, 0);
  assert(work.poll(1, revision, false, submit) == Result::NoCard);
  assert(poll() == Result::Pending);
  work.finish(Result::Unwritable);
  assert(poll() == Result::Unwritable);
  work.cancel();

  work.request(Kind::Status, first, 0);
  assert(poll() == Result::Pending);
  work.cancel();
  work.finish(Result::Ready);
  assert(poll() == Result::Pending && !work.pending());
}
