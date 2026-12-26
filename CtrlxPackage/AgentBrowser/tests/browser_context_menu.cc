#include "../BrowserContextMenu.h"
#include <cassert>
#include <iostream>

int main() {
  using Clock = BrowserContextMenuPolicy::Clock;
  using State = BrowserContextMenuPolicy::State;
  const auto now = Clock::now();

  // Shared CDP method classification.
  assert(BrowserContextMenuPolicy::IsContextMenuInputMethod("Input.dispatchMouseEvent"));
  assert(BrowserContextMenuPolicy::IsContextMenuInputMethod("Input.dispatchKeyEvent"));
  assert(BrowserContextMenuPolicy::IsContextMenuInputMethod("Input.dispatchTouchEvent"));
  assert(!BrowserContextMenuPolicy::IsContextMenuInputMethod(nullptr));
  assert(!BrowserContextMenuPolicy::IsContextMenuInputMethod(""));
  assert(!BrowserContextMenuPolicy::IsContextMenuInputMethod("Input.insertText"));
  assert(!BrowserContextMenuPolicy::IsContextMenuInputMethod("Runtime.evaluate"));

  BrowserContextMenuPolicy policy;
  const State visibleLocal{.closing = false, .humanControlled = false, .extensionControlled = false, .viewVisible = true};
  const State viewerControlled{.closing = false, .humanControlled = true, .extensionControlled = false, .viewVisible = true};

  // Preserved normal path: local Host right-click on a visible browser tab.
  assert(!policy.ShouldSuppress(1, visibleLocal, now));

  // Remote Viewer holding control suppresses indefinitely.
  assert(policy.ShouldSuppress(1, viewerControlled, now));
  assert(policy.ShouldSuppress(1, viewerControlled, now + std::chrono::hours(1)));

  // Extension surface remote control, hidden views, and shutting-down runtime suppress.
  assert(policy.ShouldSuppress(1, {.closing = false, .humanControlled = false, .extensionControlled = true, .viewVisible = true}, now));
  assert(policy.ShouldSuppress(1, {.closing = false, .humanControlled = false, .extensionControlled = false, .viewVisible = false}, now));
  assert(policy.ShouldSuppress(1, {.closing = true, .humanControlled = false, .extensionControlled = false, .viewVisible = true}, now));

  // In-flight Agent/CDP input delayed past 5s and 10s stays suppressed until Chromium ACKs.
  const uint64_t slowAgent = policy.BeginRemoteInput(1);
  assert(slowAgent != 0);
  assert(policy.ShouldSuppress(1, visibleLocal, now));
  assert(policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(5)));
  assert(policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(9)));
  assert(policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(12)));
  // Unrelated browser tab is unaffected.
  assert(!policy.ShouldSuppress(2, visibleLocal, now + std::chrono::seconds(6)));

  // Post-ACK grace covers a ShowContextMenu IPC queued behind the CDP ACK, then expires cleanly.
  const auto ackTime = now + std::chrono::seconds(9);
  policy.EndRemoteInput(slowAgent, true, ackTime);
  assert(policy.ShouldSuppress(1, visibleLocal, ackTime));
  assert(policy.ShouldSuppress(1, visibleLocal, ackTime + std::chrono::seconds(4)));
  assert(!policy.ShouldSuppress(1, visibleLocal, ackTime + BrowserContextMenuPolicy::kPostAckSuppressionWindow));

  // Concurrent inputs on the same tab: earlier ACK cannot expire while a sibling input is still in flight.
  const uint64_t firstPress = policy.BeginRemoteInput(1);
  const uint64_t secondRelease = policy.BeginRemoteInput(1);
  policy.EndRemoteInput(firstPress, true, now);
  assert(policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(8)));
  policy.EndRemoteInput(secondRelease, true, now + std::chrono::seconds(8));
  assert(policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(12)));
  assert(!policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(8) + BrowserContextMenuPolicy::kPostAckSuppressionWindow));

  // Viewer releases control early while a remote right-click is still in flight (>5s callback).
  const uint64_t viewerInput = policy.BeginRemoteInput(10);
  assert(policy.ShouldSuppress(10, viewerControlled, now));
  // Control is released at +500ms (humanControlled becomes false), callback arrives at +6s.
  assert(policy.ShouldSuppress(10, visibleLocal, now + std::chrono::milliseconds(500)));
  assert(policy.ShouldSuppress(10, visibleLocal, now + std::chrono::seconds(6)));
  policy.EndRemoteInput(viewerInput, true, now + std::chrono::seconds(7));
  assert(policy.ShouldSuppress(10, visibleLocal, now + std::chrono::seconds(11)));
  assert(!policy.ShouldSuppress(10, visibleLocal, now + std::chrono::seconds(7) + BrowserContextMenuPolicy::kPostAckSuppressionWindow));

  // Timed-out / disconnected / fire-and-forget unacknowledged remote input stays latched
  // even past 5s/10s and even if a later input on the same tab ACKs cleanly.
  const uint64_t timedOutAgent = policy.BeginRemoteInput(11);
  policy.EndRemoteInput(timedOutAgent, false, now + std::chrono::seconds(10));
  assert(policy.ShouldSuppress(11, visibleLocal, now + std::chrono::seconds(11)));
  assert(policy.ShouldSuppress(11, visibleLocal, now + std::chrono::hours(1)));
  const uint64_t laterAcked = policy.BeginRemoteInput(11);
  policy.EndRemoteInput(laterAcked, true, now + std::chrono::seconds(11));
  assert(policy.ShouldSuppress(11, visibleLocal, now + std::chrono::seconds(20)));

  // Fire-and-forget pointer release on Viewer control handoff stays latched past 5s.
  policy.NoteUnacknowledgedRemoteInput(12);
  assert(policy.ShouldSuppress(12, visibleLocal, now + std::chrono::seconds(6)));
  assert(policy.ShouldSuppress(12, visibleLocal, now + std::chrono::hours(1)));

  // Submit failure (CancelRemoteInput) leaves no suppression or latch.
  const uint64_t notSubmitted = policy.BeginRemoteInput(13);
  policy.CancelRemoteInput(notSubmitted);
  assert(!policy.ShouldSuppress(13, visibleLocal, now));

  // Physical local Host right-click immediately clears active and latched suppression,
  // and invalidates prior in-flight tokens so late EndRemoteInput cannot re-suppress.
  const uint64_t superseded = policy.BeginRemoteInput(14);
  const uint64_t supersededTimeout = policy.BeginRemoteInput(14);
  assert(policy.ShouldSuppress(14, visibleLocal, now + std::chrono::milliseconds(100)));
  policy.ClearRemoteInput(14);
  assert(!policy.ShouldSuppress(14, visibleLocal, now + std::chrono::milliseconds(100)));
  policy.EndRemoteInput(superseded, true, now + std::chrono::seconds(1));
  policy.EndRemoteInput(supersededTimeout, false, now + std::chrono::seconds(2));
  assert(!policy.ShouldSuppress(14, visibleLocal, now + std::chrono::seconds(2)));
  policy.ClearRemoteInput(11);
  assert(!policy.ShouldSuppress(11, visibleLocal, now + std::chrono::seconds(21)));
  policy.ClearRemoteInput(12);
  assert(!policy.ShouldSuppress(12, visibleLocal, now + std::chrono::seconds(7)));

  // Closing a tab or shutting down forgets stale browser IDs and ignores late completions.
  const uint64_t forgottenToken = policy.BeginRemoteInput(3);
  const uint64_t shutdownToken = policy.BeginRemoteInput(4);
  policy.Forget(3);
  assert(!policy.ShouldSuppress(3, visibleLocal, now));
  assert(policy.ShouldSuppress(4, visibleLocal, now));
  policy.EndRemoteInput(forgottenToken, false, now + std::chrono::seconds(1));
  assert(!policy.ShouldSuppress(3, visibleLocal, now + std::chrono::seconds(1)));
  policy.ClearAll();
  assert(!policy.ShouldSuppress(4, visibleLocal, now));
  policy.EndRemoteInput(shutdownToken, false, now + std::chrono::seconds(1));
  assert(!policy.ShouldSuppress(4, visibleLocal, now + std::chrono::seconds(1)));

  std::cout << "browser context menu policy: PASS\n";
  return 0;
}
