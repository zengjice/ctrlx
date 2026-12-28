#pragma once
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <algorithm>
#include <cctype>
#include <chrono>
#include <climits>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <utility>
#include <vector>

// Tracks Remote Viewer input lifecycle to suppress Viewer-triggered Host file
// chooser dialogs while still permitting local Host users AND Agents on visible
// Host tabs (where the Host user manually confirms files in the native sheet).
struct BrowserFileDialogPolicy {
  using Clock = std::chrono::steady_clock;

  struct State {
    bool closing = false;
    bool humanControlled = false;
    bool extensionControlled = false;
    bool viewVisible = false;
    bool hasActiveDialog = false;
  };

  static constexpr auto kPostAckSuppressionWindow = std::chrono::seconds(5);

  static bool IsRemoteViewerInputMethod(const char* method) {
    if (!method) return false;
    return std::strcmp(method, "Input.dispatchMouseEvent") == 0 ||
           std::strcmp(method, "Input.dispatchKeyEvent") == 0 ||
           std::strcmp(method, "Input.dispatchTouchEvent") == 0 ||
           std::strcmp(method, "Input.insertText") == 0 ||
           std::strcmp(method, "Runtime.evaluate") == 0;
  }

  // Methods that execute on the Blink renderer main thread in FIFO order behind
  // any earlier queued Viewer input event. A completed non-Viewer round-trip
  // proves a timed-out unacknowledged Viewer input has drained through the
  // renderer, allowing transition to the bounded post-ACK window.
  static bool IsRendererDrainMethod(const char* method) {
    if (!method) return false;
    return std::strcmp(method, "Runtime.evaluate") == 0 ||
           std::strcmp(method, "Runtime.callFunctionOn") == 0 ||
           std::strcmp(method, "DOM.querySelector") == 0 ||
           std::strcmp(method, "DOM.querySelectorAll") == 0 ||
           std::strcmp(method, "Input.dispatchMouseEvent") == 0 ||
           std::strcmp(method, "Input.dispatchKeyEvent") == 0 ||
           std::strcmp(method, "Input.dispatchTouchEvent") == 0 ||
           std::strcmp(method, "Input.insertText") == 0;
  }

  uint64_t BeginRemoteViewerInput(int browserID) {
    const uint64_t token = ++nextToken_;
    entries_[browserID].inFlight.insert(token);
    tokenToBrowser_[token] = browserID;
    return token;
  }

  void EndRemoteViewerInput(uint64_t token, bool acknowledged, Clock::time_point now = Clock::now()) {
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

  void CancelRemoteViewerInput(uint64_t token) {
    if (token == 0) return;
    auto mapping = tokenToBrowser_.find(token);
    if (mapping == tokenToBrowser_.end()) return;
    const int browserID = mapping->second;
    tokenToBrowser_.erase(mapping);
    auto found = entries_.find(browserID);
    if (found == entries_.end()) return;
    auto& entry = found->second;
    entry.inFlight.erase(token);
    PruneIfIdle(found);
  }

  void NoteUnacknowledgedRemoteViewerInput(int browserID) {
    entries_[browserID].unacknowledgedLatch = true;
  }

  void NotePostAckRemoteViewerInput(int browserID, Clock::time_point now = Clock::now()) {
    auto& entry = entries_[browserID];
    const auto deadline = now + kPostAckSuppressionWindow;
    if (!entry.postAckUntil || deadline > *entry.postAckUntil) {
      entry.postAckUntil = deadline;
    }
  }

  // Transitions an unacknowledged timeout latch into the bounded 5s post-ACK
  // window once a non-Viewer renderer round-trip confirms prior queued Viewer
  // tasks have drained. Never shortens an active post-ACK window and never
  // overrides an in-flight Viewer input.
  void NoteRendererDrained(int browserID, Clock::time_point now = Clock::now()) {
    auto found = entries_.find(browserID);
    if (found == entries_.end()) return;
    auto& entry = found->second;
    if (!entry.inFlight.empty() || !entry.unacknowledgedLatch) return;
    entry.unacknowledgedLatch = false;
    const auto deadline = now + kPostAckSuppressionWindow;
    if (!entry.postAckUntil || deadline > *entry.postAckUntil) {
      entry.postAckUntil = deadline;
    }
  }

  // Local Host input during Viewer's active 5s post-ACK cooldown never clears
  // or shortens suppression (preventing unrelated local clicks from releasing a
  // delayed Viewer file dialog). If only an idle unacknowledged timeout latch
  // remains, transition it to the bounded 5s window so human-only tabs recover.
  void NoteLocalHostInput(int browserID, Clock::time_point now = Clock::now()) {
    NoteRendererDrained(browserID, now);
  }

  void Forget(int browserID) {
    EraseBrowser(browserID);
  }

  void ClearAll() {
    entries_.clear();
    tokenToBrowser_.clear();
  }

  bool IsRemoteViewerSuppressed(int browserID, Clock::time_point now = Clock::now()) {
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
    if (state.closing || state.humanControlled || state.extensionControlled ||
        !state.viewVisible || state.hasActiveDialog) {
      return true;
    }
    return IsRemoteViewerSuppressed(browserID, now);
  }

 private:
  struct Entry {
    std::set<uint64_t> inFlight;
    std::optional<Clock::time_point> postAckUntil;
    bool unacknowledgedLatch = false;
  };

  void PruneIfIdle(std::map<int, Entry>::iterator found) {
    const auto& entry = found->second;
    if (entry.inFlight.empty() && !entry.postAckUntil && !entry.unacknowledgedLatch) {
      entries_.erase(found);
    }
  }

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

// Symlink-aware file open filter for NSOpenPanel.
// Uses allowedContentTypes (including UTTypeSymbolicLink/UTTypeAliasFile) so
// AppKit's out-of-process panel pre-filters ordinary non-matching files, and
// limits delegate I/O to a fast lstat() with realpath() only on actual symlinks.
struct BrowserFileDialogFilter {
  bool openFolder = false;
  bool allowAllFiles = true;
  bool hasRestrictiveFilter = false;
  size_t filterGroupCount = 0;
  std::set<std::string> extensions;  // lowercase without leading '.'
  std::vector<std::string> mimeTypes;
  bool allowImageWildcard = false;
  bool allowVideoWildcard = false;
  bool allowAudioWildcard = false;
  bool allowTextWildcard = false;
  // Remembers canonical paths of extensionless regular targets OUTSIDE the
  // current directory already validated via a matching symlink name. macOS
  // openAndSavePanelService scans all directory entries before checking
  // external symlink targets, and caches one enablement boolean per URL (so
  // same-directory extensionless targets must never be cached, or the regular
  // file itself would become selectable under Supported Files).
  mutable std::set<std::string> allowedExternalExtensionlessTargets;
  mutable std::optional<std::pair<dev_t, ino_t>> currentDirectoryID;

  static std::optional<std::pair<dev_t, ino_t>> DirectoryID(const char* dirPath) {
    if (!dirPath || !*dirPath) return std::nullopt;
    struct stat st {};
    if (stat(dirPath, &st) != 0 || !S_ISDIR(st.st_mode)) return std::nullopt;
    return std::pair<dev_t, ino_t>{st.st_dev, st.st_ino};
  }

  static std::optional<std::pair<dev_t, ino_t>> ParentDirectoryID(const char* path) {
    if (!path || !*path) return std::nullopt;
    const char* slash = std::strrchr(path, '/');
    std::string dir;
    if (!slash) {
      dir = ".";
    } else if (slash == path) {
      dir = "/";
    } else {
      dir.assign(path, static_cast<size_t>(slash - path));
    }
    return DirectoryID(dir.c_str());
  }

  void SetCurrentDirectoryPath(const char* dirPath) const {
    allowedExternalExtensionlessTargets.clear();
    currentDirectoryID = DirectoryID(dirPath);
  }

  void ResetDirectoryCache() const {
    allowedExternalExtensionlessTargets.clear();
  }

  static bool HasFinderAliasFlag(const char* path) {
    unsigned char finderInfo[32]{};
    const ssize_t size = getxattr(path, "com.apple.FinderInfo", finderInfo, sizeof(finderInfo), 0, XATTR_NOFOLLOW);
    // kIsAlias = 0x8000 in FinderInfo flags (big-endian bytes 8..9).
    return size >= 10 && (finderInfo[8] & 0x80) != 0;
  }

  // Empirical Chromium 152 CEF baseline: native NSOpenPanel works for save,
  // folder, unrestricted open, and single-filter inputs (e.g. video/*),
  // including cross-volume symlinks. Multi-filter inputs (e.g. X.com's
  // image/jpeg,...,video/mp4,video/quicktime) break in CEF because its native
  // panel defaults allowedContentTypes solely to filter[0] (JPEG), greying out
  // MP4/MOV/PNG/WebP/GIF until the user discovers Options. Only replace that
  // empirically failing multi-filter open path.
  bool ShouldUseCustomPanel() const {
    return !openFolder && hasRestrictiveFilter && filterGroupCount >= 2;
  }

  static std::string TrimLower(std::string value) {
    auto isSpace = [](unsigned char c) { return std::isspace(c) != 0; };
    while (!value.empty() && isSpace(static_cast<unsigned char>(value.front()))) value.erase(value.begin());
    while (!value.empty() && isSpace(static_cast<unsigned char>(value.back()))) value.pop_back();
    std::transform(value.begin(), value.end(), value.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return value;
  }

  static std::string ExtractExtensionLower(const char* path) {
    if (!path || !*path) return "";
    const char* slash = std::strrchr(path, '/');
    const char* base = slash ? slash + 1 : path;
    if (!*base) return "";
    const char* dot = std::strrchr(base, '.');
    if (!dot || dot == base || !*(dot + 1)) return "";
    return TrimLower(std::string(dot + 1));
  }

  static bool HasDotExtensionInBasename(const char* path) {
    return !ExtractExtensionLower(path).empty();
  }

  static bool IsPackageURL(NSURL* url) {
    if (!url) return false;
    NSNumber* value = nil;
    return [url getResourceValue:&value forKey:NSURLIsPackageKey error:nil] && value.boolValue;
  }

  static UTType* ResolveUTTypeForExtension(const std::string& ext) {
    if (ext == "mp4" || ext == "m4v") return UTTypeMPEG4Movie;
    if (ext == "mov" || ext == "qt") return UTTypeQuickTimeMovie;
    if (ext == "jpg" || ext == "jpeg" || ext == "jfif") return UTTypeJPEG;
    if (ext == "png") return UTTypePNG;
    if (ext == "webp") return UTTypeWebP;
    if (ext == "gif") return UTTypeGIF;
    if (ext == "heic") return UTTypeHEIC;
    if (ext == "heif") return UTTypeHEIF;
    if (ext == "m4a") return UTTypeMPEG4Audio;
    if (ext == "mp3") return UTTypeMP3;
    if (ext == "pdf") return UTTypePDF;
    if (ext == "txt") return UTTypePlainText;
    if (ext == "json") return UTTypeJSON;
    if (ext == "svg") return UTTypeSVG;
    if (ext == "zip") return UTTypeZIP;
    return [UTType typeWithFilenameExtension:@(ext.c_str())];
  }

  static UTType* ResolveUTTypeForMIME(const std::string& mime) {
    if (mime == "video/mp4") return UTTypeMPEG4Movie;
    if (mime == "video/quicktime") return UTTypeQuickTimeMovie;
    if (mime == "image/jpeg") return UTTypeJPEG;
    if (mime == "image/png") return UTTypePNG;
    if (mime == "image/webp") return UTTypeWebP;
    if (mime == "image/gif") return UTTypeGIF;
    if (mime == "image/heic") return UTTypeHEIC;
    if (mime == "image/heif") return UTTypeHEIF;
    if (mime == "audio/mp4") return UTTypeMPEG4Audio;
    if (mime == "audio/mpeg") return UTTypeMP3;
    if (mime == "application/pdf") return UTTypePDF;
    if (mime == "text/plain") return UTTypePlainText;
    if (mime == "application/json") return UTTypeJSON;
    if (mime == "image/svg+xml") return UTTypeSVG;
    return [UTType typeWithMIMEType:@(mime.c_str())];
  }

  void AddExtensionsForMIME(const std::string& mime) {
    if (UTType* type = ResolveUTTypeForMIME(mime)) {
      NSArray<NSString*>* tagged = type.tags[UTTagClassFilenameExtension];
      for (NSString* ext in tagged) {
        std::string lower = TrimLower(ext.UTF8String ?: "");
        if (!lower.empty()) extensions.insert(lower);
      }
    }
    // Explicit web media fallbacks in case a macOS LaunchServices table omits an alias.
    static const std::map<std::string, std::vector<std::string>> kKnownMimeExtensions = {
        {"video/mp4", {"mp4", "m4v"}},
        {"video/quicktime", {"mov", "qt"}},
        {"video/webm", {"webm"}},
        {"video/ogg", {"ogv", "ogg"}},
        {"image/jpeg", {"jpg", "jpeg", "jfif"}},
        {"image/png", {"png"}},
        {"image/webp", {"webp"}},
        {"image/gif", {"gif"}},
        {"image/heic", {"heic"}},
        {"image/heif", {"heif"}},
        {"audio/mp4", {"m4a"}},
        {"audio/aac", {"aac"}},
        {"audio/mpeg", {"mp3"}},
    };
    auto found = kKnownMimeExtensions.find(mime);
    if (found != kKnownMimeExtensions.end()) {
      for (const auto& ext : found->second) extensions.insert(ext);
    }
  }

  static BrowserFileDialogFilter Parse(bool openFolder,
                                       const std::vector<std::string>& acceptFilters,
                                       const std::vector<std::string>& acceptExtensions) {
    BrowserFileDialogFilter filter;
    filter.openFolder = openFolder;
    if (openFolder) {
      filter.hasRestrictiveFilter = false;
      filter.allowAllFiles = true;
      return filter;
    }

    bool wildcardAll = false;
    auto ingestToken = [&](const std::string& raw) {
      std::string token = TrimLower(raw);
      if (token.empty()) return;
      if (token == "*/*" || token == "*" || token == ".*") {
        wildcardAll = true;
        return;
      }
      if (token.front() == '.') {
        std::string ext = token.substr(1);
        if (!ext.empty() && ext.find('*') == std::string::npos) filter.extensions.insert(ext);
        return;
      }
      const size_t slash = token.find('/');
      if (slash != std::string::npos) {
        if (token == "image/*") {
          filter.allowImageWildcard = true;
          for (const char* ext : {"jpg", "jpeg", "jfif", "png", "webp", "gif", "heic", "heif", "bmp", "svg", "tif", "tiff", "avif", "ico"}) {
            filter.extensions.insert(ext);
          }
        } else if (token == "video/*") {
          filter.allowVideoWildcard = true;
          for (const char* ext : {"mp4", "m4v", "mov", "qt", "webm", "ogv", "mkv", "avi", "mpeg", "mpg", "3gp"}) {
            filter.extensions.insert(ext);
          }
        } else if (token == "audio/*") {
          filter.allowAudioWildcard = true;
          for (const char* ext : {"mp3", "m4a", "aac", "wav", "ogg", "oga", "flac", "opus", "weba"}) {
            filter.extensions.insert(ext);
          }
        } else if (token == "text/*") {
          filter.allowTextWildcard = true;
          for (const char* ext : {"txt", "md", "csv", "html", "htm", "css", "js", "json", "xml"}) {
            filter.extensions.insert(ext);
          }
        } else {
          if (std::find(filter.mimeTypes.begin(), filter.mimeTypes.end(), token) == filter.mimeTypes.end()) {
            filter.mimeTypes.push_back(token);
          }
          filter.AddExtensionsForMIME(token);
        }
        return;
      }
      if (token.find('*') == std::string::npos) filter.extensions.insert(token);
    };

    std::set<std::string> distinctGroups;
    auto ingestList = [&](const std::vector<std::string>& items, bool countTokensAsGroups, bool countEntryAsGroup) {
      for (const auto& item : items) {
        bool entryHasRestrictive = false;
        size_t start = 0;
        while (start <= item.size()) {
          size_t end = item.find_first_of(";,", start);
          if (end == std::string::npos) end = item.size();
          std::string rawToken = item.substr(start, end - start);
          std::string normalized = TrimLower(rawToken);
          ingestToken(rawToken);
          if (!normalized.empty() && normalized != "*/*" && normalized != "*" && normalized != ".*") {
            entryHasRestrictive = true;
            if (countTokensAsGroups) distinctGroups.insert(normalized);
          }
          if (end == item.size()) break;
          start = end + 1;
        }
        if (countEntryAsGroup && entryHasRestrictive) {
          distinctGroups.insert(TrimLower(item));
        }
      }
    };

    const bool hasExplicitFilters = std::any_of(acceptFilters.begin(), acceptFilters.end(), [](const std::string& s) {
      return !TrimLower(s).empty();
    });
    ingestList(acceptFilters, true, false);
    ingestList(acceptExtensions, false, !hasExplicitFilters);

    const bool hasAnyConstraint = !filter.extensions.empty() || !filter.mimeTypes.empty() ||
        filter.allowImageWildcard || filter.allowVideoWildcard ||
        filter.allowAudioWildcard || filter.allowTextWildcard;
    filter.hasRestrictiveFilter = !wildcardAll && hasAnyConstraint;
    filter.filterGroupCount = filter.hasRestrictiveFilter ? distinctGroups.size() : 0;
    filter.allowAllFiles = !filter.hasRestrictiveFilter;
    return filter;
  }

  NSArray<UTType*>* AllowedContentTypes() const {
    if (openFolder || !hasRestrictiveFilter || allowAllFiles) return @[];
    NSMutableArray<UTType*>* types = [NSMutableArray array];
    NSMutableSet<NSString*>* seen = [NSMutableSet set];
    auto add = [&](UTType* type) {
      if (!type || [seen containsObject:type.identifier]) return;
      [seen addObject:type.identifier];
      [types addObject:type];
    };
    if (allowImageWildcard) add(UTTypeImage);
    if (allowVideoWildcard) { add(UTTypeMovie); add(UTTypeVideo); }
    if (allowAudioWildcard) add(UTTypeAudio);
    if (allowTextWildcard) add(UTTypeText);
    for (const auto& mime : mimeTypes) {
      add(ResolveUTTypeForMIME(mime));
    }
    for (const auto& ext : extensions) {
      add(ResolveUTTypeForExtension(ext));
    }
    // Always allow symlinks/aliases through AppKit's XPC pre-filter so
    // panel:shouldEnableURL: can validate resolved cross-volume targets.
    add(UTTypeSymbolicLink);
    add(UTTypeAliasFile);
    return types;
  }

  bool MatchesFilename(const char* path) const {
    if (!hasRestrictiveFilter || allowAllFiles) return true;
    const std::string ext = ExtractExtensionLower(path);
    if (ext.empty()) return false;
    if (extensions.contains(ext)) return true;
    if (!allowImageWildcard && !allowVideoWildcard && !allowAudioWildcard &&
        !allowTextWildcard && mimeTypes.empty()) {
      return false;
    }
    UTType* fileType = ResolveUTTypeForExtension(ext);
    if (!fileType) return false;
    if (allowImageWildcard && [fileType conformsToType:UTTypeImage]) return true;
    if (allowVideoWildcard && ([fileType conformsToType:UTTypeMovie] || [fileType conformsToType:UTTypeVideo])) return true;
    if (allowAudioWildcard && [fileType conformsToType:UTTypeAudio]) return true;
    if (allowTextWildcard && [fileType conformsToType:UTTypeText]) return true;
    for (const auto& mime : mimeTypes) {
      UTType* accepted = ResolveUTTypeForMIME(mime);
      if (accepted && [fileType conformsToType:accepted]) return true;
    }
    return false;
  }

  bool ShouldEnableURL(NSURL* url) const {
    if (!url || !url.isFileURL) return false;
    const char* path = url.fileSystemRepresentation;
    if (!path || !*path) return false;
    struct stat lst {};
    if (lstat(path, &lst) != 0) return false;

    if (S_ISDIR(lst.st_mode)) {
      if (HasDotExtensionInBasename(path) && IsPackageURL(url)) {
        if (openFolder) return false;
        return MatchesFilename(path);
      }
      return true;
    }

    if (S_ISREG(lst.st_mode)) {
      if (openFolder) return false;
      if (!hasRestrictiveFilter || allowAllFiles) return true;
      if (MatchesFilename(path)) return true;
      if (!allowedExternalExtensionlessTargets.empty() && !HasDotExtensionInBasename(path)) {
        char resolvedReg[PATH_MAX];
        if (realpath(path, resolvedReg)) {
          const auto regParent = ParentDirectoryID(resolvedReg);
          if ((!currentDirectoryID || !regParent || *regParent != *currentDirectoryID) &&
              allowedExternalExtensionlessTargets.contains(resolvedReg)) {
            return true;
          }
        }
      }
      // Fast kernel xattr check avoids CoreServices/LaunchServices IPC for
      // ordinary non-matching regular files during directory enumeration.
      if (HasFinderAliasFlag(path)) {
        NSURL* target = [NSURL URLByResolvingAliasFileAtURL:url
            options:NSURLBookmarkResolutionWithoutUI | NSURLBookmarkResolutionWithoutMounting
            error:nil];
        if (target && target.isFileURL && ![target isEqual:url]) {
          return ShouldEnableURL(target);
        }
      }
      return false;
    }

    if (S_ISLNK(lst.st_mode)) {
      struct stat targetSt {};
      // Rejects broken symlinks, loops (ELOOP), and unmounted volumes cleanly.
      if (stat(path, &targetSt) != 0) return false;
      char resolved[PATH_MAX];
      if (!realpath(path, resolved)) return false;

      if (S_ISDIR(targetSt.st_mode)) {
        if (HasDotExtensionInBasename(resolved)) {
          NSURL* resolvedURL = [NSURL fileURLWithFileSystemRepresentation:resolved isDirectory:YES relativeToURL:nil];
          if (IsPackageURL(resolvedURL)) {
            if (openFolder) return false;
            return MatchesFilename(resolved);
          }
        }
        return true;
      }

      if (S_ISREG(targetSt.st_mode)) {
        if (openFolder) return false;
        if (!hasRestrictiveFilter || allowAllFiles) return true;
        // Prefer the resolved target's extension so fake.mp4 -> secret.txt is
        // rejected; fall back to the symlink's name when an external target has
        // none and cache its canonical path for AppKit's target check. Targets
        // in the same directory as the symlink are never cached because AppKit
        // shares one enablement result per URL (same-directory symlinks remain
        // selectable via All Files with their .mp4 name/MIME preserved).
        if (HasDotExtensionInBasename(resolved)) return MatchesFilename(resolved);
        if (MatchesFilename(path)) {
          const auto linkParent = ParentDirectoryID(path);
          const auto targetParent = ParentDirectoryID(resolved);
          if (!linkParent || !targetParent || *linkParent == *targetParent) return false;
          if (currentDirectoryID && *targetParent == *currentDirectoryID) return false;
          if (allowedExternalExtensionlessTargets.size() < 4096) {
            allowedExternalExtensionlessTargets.insert(resolved);
          }
          return true;
        }
        return false;
      }
      return false;
    }

    return false;
  }

  static std::vector<std::string> NormalizeSelectedURLs(NSArray<NSURL*>* urls,
                                                        bool openFolder,
                                                        bool allowMultiple) {
    std::vector<std::string> result;
    std::set<std::string> seen;
    for (NSURL* url in urls) {
      if (!url || !url.isFileURL) continue;
      const char* rawPath = url.fileSystemRepresentation;
      if (!rawPath || !*rawPath) continue;

      struct stat lst {};
      struct stat st {};
      if (lstat(rawPath, &lst) != 0 || stat(rawPath, &st) != 0) continue;

      if (!S_ISLNK(lst.st_mode) && S_ISREG(lst.st_mode)) {
        NSNumber* isAlias = nil;
        if ([url getResourceValue:&isAlias forKey:NSURLIsAliasFileKey error:nil] && isAlias.boolValue) {
          NSURL* resolvedAlias = [NSURL URLByResolvingAliasFileAtURL:url
              options:NSURLBookmarkResolutionWithoutUI | NSURLBookmarkResolutionWithoutMounting
              error:nil];
          if (resolvedAlias && resolvedAlias.isFileURL && ![resolvedAlias isEqual:url]) {
            rawPath = resolvedAlias.fileSystemRepresentation;
            if (!rawPath || !*rawPath || lstat(rawPath, &lst) != 0 || stat(rawPath, &st) != 0) continue;
          }
        }
      }

      std::string chosen;
      if (openFolder) {
        if (!S_ISDIR(st.st_mode)) continue;
        char resolved[PATH_MAX];
        if (!realpath(rawPath, resolved)) continue;
        NSURL* resolvedURL = [NSURL fileURLWithFileSystemRepresentation:resolved isDirectory:YES relativeToURL:nil];
        if (HasDotExtensionInBasename(resolved) && IsPackageURL(resolvedURL)) continue;
        chosen = resolved;
      } else {
        const bool regular = S_ISREG(st.st_mode);
        bool package = false;
        if (S_ISDIR(st.st_mode)) {
          char resolvedDir[PATH_MAX];
          if (realpath(rawPath, resolvedDir)) {
            NSURL* resolvedURL = [NSURL fileURLWithFileSystemRepresentation:resolvedDir isDirectory:YES relativeToURL:nil];
            package = HasDotExtensionInBasename(resolvedDir) && IsPackageURL(resolvedURL);
          }
        }
        if (!regular && !package) continue;
        if (S_ISLNK(lst.st_mode)) {
          char resolved[PATH_MAX];
          if (!realpath(rawPath, resolved)) continue;
          // Preserve symlink path when the target has no extension but the link
          // carries one (e.g. clip.mp4 -> /Volumes/storage2/cas/blob), so the
          // webpage still receives the .mp4 filename and video/mp4 MIME type.
          if (!HasDotExtensionInBasename(resolved) && HasDotExtensionInBasename(rawPath)) {
            chosen = rawPath;
          } else {
            chosen = resolved;
          }
        } else {
          chosen = rawPath;
        }
      }

      if (chosen.empty() || !seen.insert(chosen).second) continue;
      result.push_back(std::move(chosen));
      if (!allowMultiple) break;
    }
    return result;
  }

  static NSURL* InitialDirectoryURL(const std::string& defaultFilePath) {
    if (defaultFilePath.empty()) return nil;
    struct stat st {};
    char resolved[PATH_MAX];
    const char* path = defaultFilePath.c_str();
    if (stat(path, &st) == 0 && realpath(path, resolved)) {
      if (S_ISDIR(st.st_mode)) {
        return [NSURL fileURLWithFileSystemRepresentation:resolved isDirectory:YES relativeToURL:nil];
      }
      NSURL* fileURL = [NSURL fileURLWithFileSystemRepresentation:resolved isDirectory:NO relativeToURL:nil];
      return fileURL.URLByDeletingLastPathComponent;
    }
    NSURL* fallback = [[NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil]
        URLByDeletingLastPathComponent];
    if (fallback && stat(fallback.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
      return fallback;
    }
    return nil;
  }
};
