#pragma once
#include <chrono>
#include <cstdint>
#include <cstring>
#include <map>
#include <optional>
#include <set>

// Suppresses Host-side native AppKit context menus when triggered by remote
// Viewer/Agent CDP input, while shutting down, or on hidden/invisible views.
// Native NSMenu tracking enters NSEventTrackingRunLoopMode on the Host main
// thread, which blocks AppleEvents (such as installer aevt/quit) and is
// invisible to remote Viewers. Page-level JS contextmenu handlers that call
// preventDefault() still run before CEF invokes CefContextMenuHandler.
struct BrowserContextMenuPolicy {
  using Clock = std::chrono::steady_clock;

  struct State {
    bool closing = false;
    bool humanControlled = false;
    bool extensionControlled = false;
    bool viewVisible = false;
  };

  // Grace window after Chromium acknowledges a remote/CDP input dispatch,
  // covering a ShowContextMenu IPC already queued behind the CDP response.
  static constexpr auto kPostAckSuppressionWindow = std::chrono::seconds(5);

  static bool IsContextMenuInputMethod(const char* method) {
    if (!method) return false;
    return std::strcmp(method, "Input.dispatchMouseEvent") == 0 ||
           std::strcmp(method, "Input.dispatchKeyEvent") == 0 ||
           std::strcmp(method, "Input.dispatchTouchEvent") == 0;
  }

  // Begins tracking an in-flight remote/CDP input dispatch on browserID.
  // Suppression stays active for the entire in-flight lifetime regardless of
  // renderer delay until EndRemoteInput, CancelRemoteInput, ClearRemoteInput,
  // Forget, or ClearAll.
  uint64_t BeginRemoteInput(int browserID) {
    const uint64_t token = ++nextToken_;
    entries_[browserID].inFlight.insert(token);
    tokenToBrowser_[token] = browserID;
    return token;
  }

  // Ends a tracked remote/CDP input dispatch.
  // - acknowledged == true: Chromium responded; retain a bounded post-ACK
  //   grace window for any queued context-menu IPC.
  // - acknowledged == false: timed out, disconnected, or cancelled before
  //   Chromium acknowledged the event; keep suppression latched until physical
  //   local Host context-menu input, Forget, or ClearAll because Chromium may
  //   still process the queued renderer event later.
  // Tokens already invalidated by ClearRemoteInput/Forget/ClearAll are ignored.
  void EndRemoteInput(uint64_t token, bool acknowledged, Clock::time_point now = Clock::now()) {
    if (token == 0) return;
    auto mapping = tokenToBrowser_.find(token);
    if (mapping == tokenToBrowser_.end()) return;
    const int browserID = mapping->second;
    tokenToBrowser_.erase(mapping);
    auto found = entries_.find(browserID);
    if (found == entries_.end()) return;
    auto& entry = found->second;
    entry.inFlight.erase(token);
    if (acknowledged) {
      const auto deadline = now + kPostAckSuppressionWindow;
      if (!entry.postAckUntil || deadline > *entry.postAckUntil) {
        entry.postAckUntil = deadline;
      }
    } else {
      entry.unacknowledgedLatch = true;
    }
  }

  // Aborts tracking when a CDP dispatch was never submitted to Chromium.
  void CancelRemoteInput(uint64_t token) {
    if (token == 0) return;
    auto mapping = tokenToBrowser_.find(token);
    if (mapping == tokenToBrowser_.end()) return;
    const int browserID = mapping->second;
    tokenToBrowser_.erase(mapping);
    auto found = entries_.find(browserID);
    if (found == entries_.end()) return;
    auto& entry = found->second;
    entry.inFlight.erase(token);
    if (entry.inFlight.empty() && !entry.postAckUntil && !entry.unacknowledgedLatch) {
      entries_.erase(found);
    }
  }

  // Records a fire-and-forget remote/CDP input dispatch that has no Chromium
  // completion callback (for example, pointer release on control handoff).
  void NoteUnacknowledgedRemoteInput(int browserID) {
    entries_[browserID].unacknowledgedLatch = true;
  }

  // Clears suppression on physical local Host context-menu input and
  // invalidates any prior in-flight remote tokens for this browser so their
  // later EndRemoteInput cannot re-suppress subsequent local clicks.
  void ClearRemoteInput(int browserID) {
    EraseBrowser(browserID);
  }

  void Forget(int browserID) {
    EraseBrowser(browserID);
  }

  void ClearAll() {
    entries_.clear();
    tokenToBrowser_.clear();
  }

  bool IsRemoteInputSuppressed(int browserID, Clock::time_point now = Clock::now()) {
    auto found = entries_.find(browserID);
    if (found == entries_.end()) return false;
    auto& entry = found->second;
    if (!entry.inFlight.empty() || entry.unacknowledgedLatch) return true;
    if (entry.postAckUntil) {
      if (now < *entry.postAckUntil) return true;
      entry.postAckUntil.reset();
    }
    entries_.erase(found);
    return false;
  }

  bool ShouldSuppress(int browserID, State state, Clock::time_point now = Clock::now()) {
    if (state.closing || state.humanControlled || state.extensionControlled || !state.viewVisible) {
      return true;
    }
    return IsRemoteInputSuppressed(browserID, now);
  }

 private:
  struct Entry {
    std::set<uint64_t> inFlight;
    std::optional<Clock::time_point> postAckUntil;
    bool unacknowledgedLatch = false;
  };

  void EraseBrowser(int browserID) {
    auto found = entries_.find(browserID);
    if (found == entries_.end()) return;
    for (uint64_t token : found->second.inFlight) tokenToBrowser_.erase(token);
    entries_.erase(found);
  }

  uint64_t nextToken_ = 0;
  std::map<int, Entry> entries_;
  std::map<uint64_t, int> tokenToBrowser_;
};
