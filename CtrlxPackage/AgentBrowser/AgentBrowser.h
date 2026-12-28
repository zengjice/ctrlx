#pragma once
#import <Foundation/Foundation.h>
#include <cstdint>
#include <functional>
#include "include/cef_browser.h"
#include "include/cef_download_handler.h"
#include "include/cef_jsdialog_handler.h"

struct BrowserCallbacks {
  std::function<void(const std::string&, int, const std::string&, const std::string&, std::function<bool()>, std::function<void(CefRefPtr<CefBrowser>, NSString*)>)> open;
  std::function<void(CefRefPtr<CefBrowser>)> select;
  std::function<void()> changed;
  std::function<NSDictionary*(CefRefPtr<CefBrowser>)> presentation;
  std::function<void(NSString*, NSNumber*)> grantChanged;
  std::function<void(int, std::function<void(std::string, std::string)>)> identity;
};
bool StartAgentBrowser(NSString* stateDirectory, BrowserCallbacks callbacks);
void StopAgentBrowser();
bool AgentBrowserTransportsStopped();
// Accessed only on the native AppKit/CEF UI thread.
bool AgentBrowserDebugMode();
void RecordBrowserDiagnostic(NSDictionary* event);
void AddAgentBrowserTab(CefRefPtr<CefBrowser> browser, const std::string& owner, const std::string& conversation);
void RemoveAgentBrowserTab(CefRefPtr<CefBrowser> browser);
void AgentBrowserNavigation(CefRefPtr<CefBrowser> browser);
std::string AgentBrowserOwner(CefRefPtr<CefBrowser> browser);
std::string AgentBrowserConversation(CefRefPtr<CefBrowser> browser);
NSArray* AgentBrowserGroups();
NSArray* AgentBrowserTabs();
CefRefPtr<CefBrowser> AgentBrowserTarget(NSString* tab);
bool SetAgentBrowserGrant(NSString* tab, NSDictionary* process);
NSDictionary* AgentBrowserGrantStatus(NSString* tab);
void AgentBrowserHumanTakeover(CefRefPtr<CefBrowser> browser);
bool AssignAgentBrowserTab(NSString* tab, NSString* run);
bool AgentBrowserTabBusy(CefRefPtr<CefBrowser> browser);
bool SetAgentBrowserHumanControl(NSString* tab, NSString* token);
bool AgentBrowserHumanControlled(CefRefPtr<CefBrowser> browser);
std::string AgentBrowserHumanControlToken(CefRefPtr<CefBrowser> browser);
void AgentBrowserHumanInput(CefRefPtr<CefBrowser> browser, const std::string& control = {});
void AgentBrowserCancelHumanInput(CefRefPtr<CefBrowser> browser);
uint64_t AgentBrowserBeginRemoteContextMenuInput(CefRefPtr<CefBrowser> browser);
void AgentBrowserEndRemoteContextMenuInput(uint64_t token, bool acknowledged);
void AgentBrowserCancelRemoteContextMenuInput(uint64_t token);
void AgentBrowserNoteUnacknowledgedRemoteContextMenuInput(CefRefPtr<CefBrowser> browser);
uint64_t AgentBrowserBeginRemoteViewerFileDialogInput(CefRefPtr<CefBrowser> browser);
void AgentBrowserEndRemoteViewerFileDialogInput(uint64_t token, bool acknowledged);
void AgentBrowserCancelRemoteViewerFileDialogInput(uint64_t token);
void AgentBrowserNoteUnacknowledgedRemoteViewerFileDialogInput(CefRefPtr<CefBrowser> browser);
void AgentBrowserNotePostAckRemoteViewerFileDialogInput(CefRefPtr<CefBrowser> browser);
void AgentBrowserNoteFileDialogRendererDrained(CefRefPtr<CefBrowser> browser);
void AgentBrowserCancelFileDialog(CefRefPtr<CefBrowser> browser);
void RequestRemoteBrowserTab(NSString* tab, NSData* request, void (^completion)(NSData*, NSString*));
bool AgentBrowserDownloadBegin(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>, CefRefPtr<CefBeforeDownloadCallback>);
void AgentBrowserDownloadUpdate(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem>, CefRefPtr<CefDownloadItemCallback>);
bool AgentBrowserDialog(CefRefPtr<CefBrowser>, cef_jsdialog_type_t, const CefString&, const CefString&, CefRefPtr<CefJSDialogCallback>, bool beforeUnload = false);
void AgentBrowserDialogReset(CefRefPtr<CefBrowser>);

#ifdef CTRLX_UPSTREAM_BROWSER_PROBE
// Isolated acceptance only. Never exported by a production runtime.
NSDictionary *ProbeAgentBrowserDevTools(CefRefPtr<CefBrowser> source, NSString *action);
NSDictionary *ProbeExternalApplication(CefRefPtr<CefBrowser> source, NSDictionary *request);
void ProbeBrowserAudio(CefRefPtr<CefBrowser> source, NSDictionary *request, void (^reply)(NSDictionary *, NSString *));
void ProbeNetworkPermission(CefRefPtr<CefBrowser> source, NSDictionary *request, void (^reply)(NSDictionary *, NSString *));
NSDictionary *ProbeFileDialog(CefRefPtr<CefBrowser> source, NSDictionary *request);
#endif
