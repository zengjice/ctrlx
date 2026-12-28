#include "../BrowserFileDialog.h"
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <unistd.h>

namespace fs = std::filesystem;

static void WriteBytes(const fs::path& path, const std::string& bytes) {
  fs::create_directories(path.parent_path());
  std::ofstream stream(path, std::ios::binary);
  assert(stream.good());
  stream.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
  assert(stream.good());
}

static bool ContainsUTType(NSArray<UTType*>* types, UTType* expected) {
  for (UTType* candidate in types) {
    if ([candidate isEqual:expected]) return true;
  }
  return false;
}

static void TestFileDialogPolicy() {
  using Clock = BrowserFileDialogPolicy::Clock;
  using State = BrowserFileDialogPolicy::State;
  const auto now = Clock::now();

  BrowserFileDialogPolicy policy;
  assert(BrowserFileDialogPolicy::IsRemoteViewerInputMethod("Input.dispatchMouseEvent"));
  assert(BrowserFileDialogPolicy::IsRemoteViewerInputMethod("Input.dispatchKeyEvent"));
  assert(BrowserFileDialogPolicy::IsRemoteViewerInputMethod("Input.dispatchTouchEvent"));
  assert(BrowserFileDialogPolicy::IsRemoteViewerInputMethod("Input.insertText"));
  assert(BrowserFileDialogPolicy::IsRemoteViewerInputMethod("Runtime.evaluate"));
  assert(!BrowserFileDialogPolicy::IsRemoteViewerInputMethod("Page.captureScreenshot"));
  assert(!BrowserFileDialogPolicy::IsRemoteViewerInputMethod(nullptr));
  assert(BrowserFileDialogPolicy::IsRendererDrainMethod("Runtime.evaluate"));
  assert(BrowserFileDialogPolicy::IsRendererDrainMethod("Input.dispatchMouseEvent"));
  assert(BrowserFileDialogPolicy::IsRendererDrainMethod("DOM.querySelector"));
  assert(!BrowserFileDialogPolicy::IsRendererDrainMethod("Page.captureScreenshot"));
  assert(!BrowserFileDialogPolicy::IsRendererDrainMethod(nullptr));
  const State visibleLocal{.closing = false, .humanControlled = false, .extensionControlled = false, .viewVisible = true, .hasActiveDialog = false};
  const State viewerControlled{.closing = false, .humanControlled = true, .extensionControlled = false, .viewVisible = true, .hasActiveDialog = false};

  // Preserved normal path: local Host user AND Agent on a visible Host tab are allowed.
  assert(!policy.ShouldSuppress(1, visibleLocal, now));

  // Remote Viewer control, extension control, hidden views, shutdown, and duplicate active dialogs suppress.
  assert(policy.ShouldSuppress(1, viewerControlled, now));
  assert(policy.ShouldSuppress(1, {.closing = false, .humanControlled = false, .extensionControlled = true, .viewVisible = true, .hasActiveDialog = false}, now));
  assert(policy.ShouldSuppress(1, {.closing = false, .humanControlled = false, .extensionControlled = false, .viewVisible = false, .hasActiveDialog = false}, now));
  assert(policy.ShouldSuppress(1, {.closing = true, .humanControlled = false, .extensionControlled = false, .viewVisible = true, .hasActiveDialog = false}, now));
  assert(policy.ShouldSuppress(1, {.closing = false, .humanControlled = false, .extensionControlled = false, .viewVisible = true, .hasActiveDialog = true}, now));

  // Remote Viewer clicks <input type="file"> and releases control early before OnFileDialog arrives.
  const uint64_t viewerClick = policy.BeginRemoteViewerInput(1);
  assert(viewerClick != 0);
  assert(policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(6)));
  assert(policy.ShouldSuppress(1, visibleLocal, now + std::chrono::seconds(12)));
  // Unrelated browser tab is unaffected (Agent or local user there still works).
  assert(!policy.ShouldSuppress(2, visibleLocal, now + std::chrono::seconds(6)));

  // After Viewer click ACKs cleanly, post-ACK grace covers queued IPC then releases cleanly.
  const auto ackTime = now + std::chrono::seconds(7);
  policy.EndRemoteViewerInput(viewerClick, true, ackTime);
  assert(policy.ShouldSuppress(1, visibleLocal, ackTime + std::chrono::seconds(4)));
  assert(!policy.ShouldSuppress(1, visibleLocal, ackTime + BrowserFileDialogPolicy::kPostAckSuppressionWindow));

  // Unacknowledged Viewer timeout / disconnect stays latched while hung,
  // and transitions to a bounded 5s post-ACK window once a subsequent non-Viewer
  // renderer round-trip confirms prior Viewer tasks drained (never unlocking
  // immediately during the 5s window, and never permanently bricking Agents).
  const uint64_t droppedViewer = policy.BeginRemoteViewerInput(3);
  policy.EndRemoteViewerInput(droppedViewer, false, now + std::chrono::seconds(5));
  assert(policy.ShouldSuppress(3, visibleLocal, now + std::chrono::hours(1)));
  const auto drainTime = now + std::chrono::hours(1);
  policy.NoteRendererDrained(3, drainTime);
  assert(policy.ShouldSuppress(3, visibleLocal, drainTime + std::chrono::seconds(4)));
  assert(!policy.ShouldSuppress(3, visibleLocal, drainTime + BrowserFileDialogPolicy::kPostAckSuppressionWindow));

  // ExtensionSurface::Revoke() and normal-tab SetHumanControl(nil) both extend
  // the bounded 5s cooldown from control release time (even when the last
  // Viewer input ACK happened seconds earlier while holding control), without
  // clearing in-flight tokens or an unacknowledged latch.
  policy.NotePostAckRemoteViewerInput(4, now);
  assert(policy.ShouldSuppress(4, visibleLocal, now + std::chrono::seconds(4)));
  assert(!policy.ShouldSuppress(4, visibleLocal, now + BrowserFileDialogPolicy::kPostAckSuppressionWindow));

  const uint64_t heldClick = policy.BeginRemoteViewerInput(12);
  policy.EndRemoteViewerInput(heldClick, true, now);
  // Viewer holds control for 4s after mouseReleased ACK, then releases at t0+4s.
  const auto releaseTime = now + std::chrono::seconds(4);
  policy.NotePostAckRemoteViewerInput(12, releaseTime);
  // 1.5s after release (5.5s after ACK) MUST still be suppressed until t0+9s.
  assert(policy.ShouldSuppress(12, visibleLocal, releaseTime + std::chrono::milliseconds(1500)));
  assert(policy.ShouldSuppress(12, visibleLocal, releaseTime + std::chrono::milliseconds(4900)));
  assert(!policy.ShouldSuppress(12, visibleLocal, releaseTime + BrowserFileDialogPolicy::kPostAckSuppressionWindow));
  // Calling NotePostAckRemoteViewerInput while another token is in-flight or
  // latched preserves both.
  const uint64_t stillInFlight = policy.BeginRemoteViewerInput(13);
  policy.NotePostAckRemoteViewerInput(13, now);
  assert(policy.ShouldSuppress(13, visibleLocal, now + std::chrono::hours(1)));
  policy.EndRemoteViewerInput(stillInFlight, false, now + std::chrono::hours(1));
  policy.NotePostAckRemoteViewerInput(13, now + std::chrono::hours(1));
  assert(policy.ShouldSuppress(13, visibleLocal, now + std::chrono::hours(2)));

  // P2-3 overlap guard: unrelated Agent renderer traffic during Viewer's 5s
  // post-ACK window NEVER shortens or bypasses Viewer suppression.
  const uint64_t releasedViewer = policy.BeginRemoteViewerInput(9);
  policy.EndRemoteViewerInput(releasedViewer, true, now);
  assert(policy.ShouldSuppress(9, visibleLocal, now + std::chrono::milliseconds(150)));
  policy.NoteRendererDrained(9, now + std::chrono::milliseconds(100));
  assert(policy.ShouldSuppress(9, visibleLocal, now + std::chrono::milliseconds(150)));
  assert(policy.ShouldSuppress(9, visibleLocal, now + std::chrono::seconds(4)));
  assert(!policy.ShouldSuppress(9, visibleLocal, now + BrowserFileDialogPolicy::kPostAckSuppressionWindow));

  // In-flight Remote Viewer input ALWAYS wins; NoteRendererDrained is ignored while in-flight.
  const uint64_t inFlightViewer = policy.BeginRemoteViewerInput(10);
  policy.NoteUnacknowledgedRemoteViewerInput(10);
  policy.NoteRendererDrained(10, now);
  assert(policy.ShouldSuppress(10, visibleLocal, now + std::chrono::hours(1)));
  policy.EndRemoteViewerInput(inFlightViewer, true, now + std::chrono::hours(1));
  // Latch remained true because NoteRendererDrained was ignored while Viewer was in-flight.
  assert(policy.ShouldSuppress(10, visibleLocal, now + std::chrono::hours(2)));

  // Submit failure (CancelRemoteViewerInput) leaves no stale state.
  const uint64_t cancelledSubmit = policy.BeginRemoteViewerInput(5);
  policy.CancelRemoteViewerInput(cancelledSubmit);
  assert(!policy.ShouldSuppress(5, visibleLocal, now));

  // P2-3 strict 5s Viewer cooldown (user ruling): physical local Host input
  // NEVER clears in-flight Viewer tokens or shortens an active post-ACK window;
  // it only transitions an idle unacknowledged timeout latch into the bounded
  // 5s cooldown so human-only tabs recover after the cooldown expires.
  const uint64_t inFlightLocal = policy.BeginRemoteViewerInput(6);
  assert(policy.ShouldSuppress(6, visibleLocal, now));
  policy.NoteLocalHostInput(6, now + std::chrono::milliseconds(50));
  assert(policy.ShouldSuppress(6, visibleLocal, now + std::chrono::milliseconds(100)));
  policy.EndRemoteViewerInput(inFlightLocal, true, now + std::chrono::milliseconds(100));
  policy.NoteLocalHostInput(6, now + std::chrono::milliseconds(120));
  assert(policy.ShouldSuppress(6, visibleLocal, now + std::chrono::milliseconds(150)));
  assert(policy.ShouldSuppress(6, visibleLocal, now + std::chrono::seconds(5)));
  assert(!policy.ShouldSuppress(6, visibleLocal, now + std::chrono::milliseconds(100) + BrowserFileDialogPolicy::kPostAckSuppressionWindow));

  const uint64_t timedOutHumanOnly = policy.BeginRemoteViewerInput(11);
  policy.EndRemoteViewerInput(timedOutHumanOnly, false, now);
  assert(policy.ShouldSuppress(11, visibleLocal, now + std::chrono::hours(1)));
  const auto localRecoverTime = now + std::chrono::hours(1);
  policy.NoteLocalHostInput(11, localRecoverTime);
  assert(policy.ShouldSuppress(11, visibleLocal, localRecoverTime + std::chrono::seconds(4)));
  assert(!policy.ShouldSuppress(11, visibleLocal, localRecoverTime + BrowserFileDialogPolicy::kPostAckSuppressionWindow));

  // Forget and ClearAll clean up state and ignore late completions.
  const uint64_t closedToken = policy.BeginRemoteViewerInput(7);
  const uint64_t shutdownToken = policy.BeginRemoteViewerInput(8);
  policy.Forget(7);
  assert(!policy.ShouldSuppress(7, visibleLocal, now));
  policy.EndRemoteViewerInput(closedToken, false, now + std::chrono::seconds(1));
  assert(!policy.ShouldSuppress(7, visibleLocal, now + std::chrono::seconds(1)));
  policy.ClearAll();
  assert(!policy.ShouldSuppress(8, visibleLocal, now));
  policy.EndRemoteViewerInput(shutdownToken, false, now + std::chrono::seconds(1));
  assert(!policy.ShouldSuppress(8, visibleLocal, now + std::chrono::seconds(1)));
}

static void TestFilterAndSymlinks() {
  const fs::path base = fs::temp_directory_path() / ("ctrlx-file-dialog-test-" + std::to_string(getpid()));
  fs::remove_all(base);
  fs::create_directories(base);

  const fs::path targetDir = base / "external-sim";
  const fs::path localDir = base / "workspace";
  fs::create_directories(targetDir / "nested");
  fs::create_directories(localDir);

  const fs::path realMp4 = targetDir / "clip.mp4";
  const fs::path realMov = targetDir / "movie.MOV";
  const fs::path realJpg = targetDir / "photo.jpg";
  const fs::path realTxt = targetDir / "notes.txt";
  const fs::path realBlob = targetDir / "blob_without_ext";
  const fs::path realUnlinkedBlob = localDir / "unlinked_blob";
  const fs::path sameDirBlob = localDir / "zzz_same_dir_blob";
  const fs::path fakePackage = targetDir / "Demo.app";
  fs::create_directories(fakePackage / "Contents");
  WriteBytes(realMp4, "mp4-fixture");
  WriteBytes(realMov, "mov-fixture");
  WriteBytes(realJpg, "jpg-fixture");
  WriteBytes(realTxt, "txt-fixture");
  WriteBytes(realBlob, "blob-fixture");
  WriteBytes(realUnlinkedBlob, "unlinked-blob");
  WriteBytes(sameDirBlob, "same-dir-blob");
  WriteBytes(fakePackage / "Contents/Info.plist", "plist");

  const fs::path symMp4 = localDir / "link_clip.mp4";
  const fs::path symChainMp4 = localDir / "chain_clip.mp4";
  const fs::path symDir = localDir / "link_dir";
  const fs::path symTxtAsMp4 = localDir / "disguised.mp4";
  const fs::path symBlobAsMp4 = localDir / "alias_blob.mp4";
  const fs::path sameDirSymBlob = localDir / "aaa_same_dir_link.mp4";
  const fs::path symTxt = localDir / "link_notes.txt";
  const fs::path symBroken = localDir / "broken.mp4";
  const fs::path symLoopA = localDir / "loop_a.mp4";
  const fs::path symLoopB = localDir / "loop_b.mp4";
  const fs::path symPackage = localDir / "link_demo.app";
  fs::create_symlink(realMp4, symMp4);
  fs::create_symlink(symMp4, symChainMp4);
  fs::create_symlink(targetDir, symDir);
  fs::create_symlink(realTxt, symTxtAsMp4);
  fs::create_symlink(realBlob, symBlobAsMp4);
  fs::create_symlink(sameDirBlob, sameDirSymBlob);
  fs::create_symlink(realTxt, symTxt);
  fs::create_symlink(targetDir / "missing-target.mp4", symBroken);
  fs::create_symlink(symLoopB, symLoopA);
  fs::create_symlink(symLoopA, symLoopB);
  fs::create_symlink(fakePackage, symPackage);

  auto toURL = [](const fs::path& p) {
    return [NSURL fileURLWithPath:@(p.c_str())];
  };

  // X.com-style accept filter (multi-MIME): MUST use custom panel because CEF 152
  // defaults its native NSOpenPanel to filter[0] (image/jpeg) only, greying out MP4/PNG/MOV.
  auto xFilter = BrowserFileDialogFilter::Parse(
      false,
      {"image/jpeg", "image/png", "image/webp", "image/gif", "video/mp4", "video/quicktime"},
      {".pjp;.jpg;.jpeg", ".png", ".webp", ".gif", ".mp4;.m4v", ".mov;.qt"});
  assert(xFilter.hasRestrictiveFilter);
  assert(xFilter.filterGroupCount == 6);
  assert(xFilter.ShouldUseCustomPanel());
  assert(!xFilter.allowAllFiles);
  NSArray<UTType*>* allowedTypes = xFilter.AllowedContentTypes();
  assert(ContainsUTType(allowedTypes, UTTypeMPEG4Movie));
  assert(ContainsUTType(allowedTypes, UTTypeQuickTimeMovie));
  assert(ContainsUTType(allowedTypes, UTTypeJPEG));
  // Symlink/alias UTTypes MUST be included so AppKit XPC lets symlinks reach shouldEnableURL:.
  assert(ContainsUTType(allowedTypes, UTTypeSymbolicLink));
  assert(ContainsUTType(allowedTypes, UTTypeAliasFile));

  // Ordinary files and directories.
  assert(xFilter.ShouldEnableURL(toURL(realMp4)));
  assert(xFilter.ShouldEnableURL(toURL(realMov)));
  assert(xFilter.ShouldEnableURL(toURL(realJpg)));
  assert(!xFilter.ShouldEnableURL(toURL(realTxt)));
  assert(!xFilter.ShouldEnableURL(toURL(realBlob)));
  assert(xFilter.ShouldEnableURL(toURL(targetDir)));
  assert(!xFilter.ShouldEnableURL(toURL(fakePackage)));

  // Symlinks: valid video/dir/chained/extensionless-target symlinks pass; disguised/txt/broken/loop/package fail.
  assert(xFilter.ShouldEnableURL(toURL(symMp4)));
  assert(xFilter.ShouldEnableURL(toURL(symChainMp4)));
  assert(xFilter.ShouldEnableURL(toURL(symDir)));
  // P2-4 & P3-3: openAndSavePanelService scans all directory entries before
  // querying external symlink targets, and caches one enablement boolean per
  // URL. External extensionless targets (in another directory/volume) are
  // cached by canonical path so link_blob.mp4 passes even after intervening
  // entries; same-directory extensionless targets are NEVER cached so the
  // regular blob file stays disabled under Supported Files (even when the
  // symlink sorts alphabetically before the blob). Navigating into targetDir
  // clears the cache and disables the regular blob directly.
  xFilter.SetCurrentDirectoryPath(localDir.c_str());
  assert(!xFilter.ShouldEnableURL(toURL(realBlob)));
  assert(xFilter.ShouldEnableURL(toURL(symBlobAsMp4)));
  assert(xFilter.ShouldEnableURL(toURL(realMp4)));
  assert(xFilter.ShouldEnableURL(toURL(realBlob)));
  assert(!xFilter.ShouldEnableURL(toURL(realUnlinkedBlob)));
  // Same-directory symlink sorting before its extensionless regular target must
  // NOT enable the regular file under Supported Files:
  assert(!xFilter.ShouldEnableURL(toURL(sameDirSymBlob)));
  assert(!xFilter.ShouldEnableURL(toURL(sameDirBlob)));
  // Navigating into targetDir clears cache and keeps realBlob disabled there.
  xFilter.SetCurrentDirectoryPath(targetDir.c_str());
  assert(!xFilter.ShouldEnableURL(toURL(realBlob)));
  xFilter.SetCurrentDirectoryPath(localDir.c_str());
  assert(!xFilter.ShouldEnableURL(toURL(symTxtAsMp4)));
  assert(!xFilter.ShouldEnableURL(toURL(symTxt)));
  assert(!xFilter.ShouldEnableURL(toURL(symBroken)));
  assert(!xFilter.ShouldEnableURL(toURL(symLoopA)));
  assert(!xFilter.ShouldEnableURL(toURL(symPackage)));

  // Wildcard video/* filter (single filter group): delegates to Chromium's native panel!
  auto videoWildcard = BrowserFileDialogFilter::Parse(false, {"video/*"}, {".asf;.mp4;.mov;.webm"});
  assert(videoWildcard.hasRestrictiveFilter);
  assert(videoWildcard.filterGroupCount == 1);
  assert(!videoWildcard.ShouldUseCustomPanel());
  assert(videoWildcard.ShouldEnableURL(toURL(realMp4)));
  assert(videoWildcard.ShouldEnableURL(toURL(symMp4)));
  assert(!videoWildcard.ShouldEnableURL(toURL(realJpg)));
  assert(!videoWildcard.ShouldEnableURL(toURL(realTxt)));

  // Single MIME filter (video/mp4) also delegates natively; 2+ extension filters use custom panel.
  auto singleMp4 = BrowserFileDialogFilter::Parse(false, {"video/mp4"}, {".mp4;.m4v"});
  assert(singleMp4.filterGroupCount == 1);
  assert(!singleMp4.ShouldUseCustomPanel());
  auto multiExt = BrowserFileDialogFilter::Parse(false, {".mp4", ".mov"}, {});
  assert(multiExt.filterGroupCount == 2);
  assert(multiExt.ShouldUseCustomPanel());

  // Post-expansion accept_extensions: 1 entry stays native, 2 entries use custom panel.
  auto expandedOnly = BrowserFileDialogFilter::Parse(false, {}, {".mp4;.mov"});
  assert(expandedOnly.filterGroupCount == 1);
  assert(!expandedOnly.ShouldUseCustomPanel());
  assert(expandedOnly.ShouldEnableURL(toURL(realMp4)));
  assert(expandedOnly.ShouldEnableURL(toURL(symMp4)));
  assert(!expandedOnly.ShouldEnableURL(toURL(realJpg)));
  auto expandedMulti = BrowserFileDialogFilter::Parse(false, {}, {".jpg;.jpeg", ".mp4;.m4v"});
  assert(expandedMulti.filterGroupCount == 2);
  assert(expandedMulti.ShouldUseCustomPanel());

  // Switching Format dropdown to "All Files" clears allowedContentTypes and enables valid .txt/.txt symlink,
  // while STILL rejecting broken symlinks and symlink loops.
  xFilter.allowAllFiles = true;
  assert(xFilter.AllowedContentTypes().count == 0);
  assert(xFilter.ShouldEnableURL(toURL(realTxt)));
  assert(xFilter.ShouldEnableURL(toURL(symTxt)));
  assert(!xFilter.ShouldEnableURL(toURL(symBroken)));
  assert(!xFilter.ShouldEnableURL(toURL(symLoopA)));

  // Wildcard */* disables restrictive filtering and delegates natively.
  auto anyFilter = BrowserFileDialogFilter::Parse(false, {"*/*", "video/mp4"}, {});
  assert(!anyFilter.hasRestrictiveFilter);
  assert(!anyFilter.ShouldUseCustomPanel());
  assert(anyFilter.allowAllFiles);
  assert(anyFilter.ShouldEnableURL(toURL(realTxt)));

  // Folder picker mode delegates natively regardless of accept filters.
  auto folderFilter = BrowserFileDialogFilter::Parse(true, {"image/jpeg", "video/mp4"}, {});
  assert(!folderFilter.hasRestrictiveFilter);
  assert(!folderFilter.ShouldUseCustomPanel());
  assert(folderFilter.AllowedContentTypes().count == 0);
  assert(folderFilter.ShouldEnableURL(toURL(targetDir)));
  assert(folderFilter.ShouldEnableURL(toURL(symDir)));
  assert(!folderFilter.ShouldEnableURL(toURL(realMp4)));
  assert(!folderFilter.ShouldEnableURL(toURL(symMp4)));
  assert(!folderFilter.ShouldEnableURL(toURL(fakePackage)));
  assert(!folderFilter.ShouldEnableURL(toURL(symPackage)));
  assert(!folderFilter.ShouldEnableURL(toURL(symBroken)));

  // NormalizeSelectedURLs: resolves normal file symlinks, preserves extension on extensionless target symlinks,
  // rejects broken/directory items in file mode, deduplicates, and honors single vs multiple.
  auto normalizedMulti = BrowserFileDialogFilter::NormalizeSelectedURLs(
      @[toURL(symMp4), toURL(symChainMp4), toURL(symBlobAsMp4), toURL(symBroken), toURL(symDir)],
      false, true);
  assert(normalizedMulti.size() == 2);
  assert(normalizedMulti[0] == fs::canonical(realMp4).string());
  assert(normalizedMulti[1] == symBlobAsMp4.string());

  auto normalizedSingle = BrowserFileDialogFilter::NormalizeSelectedURLs(
      @[toURL(symMp4), toURL(symBlobAsMp4)], false, false);
  assert(normalizedSingle.size() == 1);
  assert(normalizedSingle[0] == fs::canonical(realMp4).string());

  auto normalizedFolder = BrowserFileDialogFilter::NormalizeSelectedURLs(
      @[toURL(realMp4), toURL(fakePackage), toURL(symDir)], true, false);
  assert(normalizedFolder.size() == 1);
  assert(normalizedFolder[0] == fs::canonical(targetDir).string());

  // InitialDirectoryURL handles file path, directory path, and symlinked file path.
  NSURL* dirFromSym = BrowserFileDialogFilter::InitialDirectoryURL(symMp4.string());
  assert(dirFromSym != nil);
  assert(std::string(dirFromSym.fileSystemRepresentation) == fs::canonical(targetDir).string());

  fs::remove_all(base);
}

int main() {
  @autoreleasepool {
    TestFileDialogPolicy();
    TestFilterAndSymlinks();
  }
  std::cout << "browser file dialog policy and filter: PASS\n";
  return 0;
}
