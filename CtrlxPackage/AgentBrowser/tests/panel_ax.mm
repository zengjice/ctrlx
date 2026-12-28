// Out-of-process macOS Accessibility driver for isolated NSOpenPanel acceptance.
// Targets ONLY an explicit isolated Host PID via AXUIElementCreateApplication;
// never inspects or sends global input to any other process.
#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#include <cstdio>
#include <cstdlib>
#include <unistd.h>

static id AXAttr(AXUIElementRef el, CFStringRef attr) {
  CFTypeRef val = nullptr;
  if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return nil;
  return CFBridgingRelease(val);
}

static AXUIElementRef FindById(AXUIElementRef el, NSString *targetId, NSString *targetRole = nil) {
  NSString *ident = AXAttr(el, kAXIdentifierAttribute);
  NSString *role = AXAttr(el, kAXRoleAttribute);
  if ([ident isEqual:targetId] && (!targetRole || [role isEqual:targetRole])) {
    CFRetain(el);
    return el;
  }
  NSArray *children = AXAttr(el, kAXChildrenAttribute);
  for (id child in children) {
    AXUIElementRef found = FindById((__bridge AXUIElementRef)child, targetId, targetRole);
    if (found) return found;
  }
  return nullptr;
}

static AXUIElementRef FindByRole(AXUIElementRef el, NSString *targetRole) {
  NSString *role = AXAttr(el, kAXRoleAttribute);
  if ([role isEqual:targetRole]) {
    CFRetain(el);
    return el;
  }
  NSArray *children = AXAttr(el, kAXChildrenAttribute);
  for (id child in children) {
    AXUIElementRef found = FindByRole((__bridge AXUIElementRef)child, targetRole);
    if (found) return found;
  }
  return nullptr;
}

static void CollectByRole(AXUIElementRef el, NSString *targetRole, NSMutableArray *out) {
  NSString *role = AXAttr(el, kAXRoleAttribute);
  if ([role isEqual:targetRole]) [out addObject:(__bridge id)el];
  NSArray *children = AXAttr(el, kAXChildrenAttribute);
  for (id child in children) CollectByRole((__bridge AXUIElementRef)child, targetRole, out);
}

static NSString *RowName(AXUIElementRef row) {
  NSArray *cells = AXAttr(row, kAXChildrenAttribute);
  if (!cells.count) return nil;
  NSArray *items = AXAttr((__bridge AXUIElementRef)cells[0], kAXChildrenAttribute);
  for (id item in items) {
    id v = AXAttr((__bridge AXUIElementRef)item, kAXValueAttribute);
    if ([v isKindOfClass:NSString.class] && [v length]) return v;
  }
  return nil;
}

static AXUIElementRef FindOpenSheet(pid_t pid) {
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  NSArray *windows = AXAttr(app, kAXWindowsAttribute);
  AXUIElementRef found = nullptr;
  for (id w in windows) {
    found = FindById((__bridge AXUIElementRef)w, @"open-panel", @"AXSheet");
    if (found) break;
    found = FindByRole((__bridge AXUIElementRef)w, @"AXSheet");
    if (found) break;
  }
  CFRelease(app);
  return found;
}

static void PrintJSON(id obj) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
  fwrite(data.bytes, 1, data.length, stdout);
  fputc('\n', stdout);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 3) {
      fprintf(stderr, "usage: panel_ax <pid> <status|probe-rows|pick|cancel|click-button|set-popup> [args...]\n");
      return 2;
    }
    pid_t pid = (pid_t)atoi(argv[1]);
    NSString *cmd = @(argv[2]);
    AXUIElementRef sheet = FindOpenSheet(pid);

    if ([cmd isEqual:@"status"]) {
      if (!sheet) {
        PrintJSON(@{@"open": @NO});
        return 0;
      }
      AXUIElementRef whereEl = FindById(sheet, @"where popup", @"AXPopUpButton");
      AXUIElementRef okBtn = FindById(sheet, @"OKButton", @"AXButton");
      AXUIElementRef cancelBtn = FindById(sheet, @"CancelButton", @"AXButton");
      AXUIElementRef list = FindById(sheet, @"ListView", @"AXOutline");
      NSMutableArray *rowNames = [NSMutableArray array];
      if (list) {
        for (id r in (NSArray *)AXAttr(list, kAXRowsAttribute)) {
          NSString *n = RowName((__bridge AXUIElementRef)r);
          if (n) [rowNames addObject:n];
        }
      }
      NSMutableArray *buttons = [NSMutableArray array];
      NSMutableArray *allBtns = [NSMutableArray array];
      CollectByRole(sheet, @"AXButton", allBtns);
      for (id b in allBtns) {
        NSString *t = AXAttr((__bridge AXUIElementRef)b, kAXTitleAttribute) ?: @"";
        NSString *ident = AXAttr((__bridge AXUIElementRef)b, kAXIdentifierAttribute) ?: @"";
        if (t.length || ident.length) {
          [buttons addObject:@{
            @"id": ident,
            @"title": t,
            @"enabled": AXAttr((__bridge AXUIElementRef)b, kAXEnabledAttribute) ?: @NO,
          }];
        }
      }
      NSMutableArray *popups = [NSMutableArray array];
      NSMutableArray *allPopups = [NSMutableArray array];
      CollectByRole(sheet, @"AXPopUpButton", allPopups);
      for (id p in allPopups) {
        NSString *t = AXAttr((__bridge AXUIElementRef)p, kAXTitleAttribute) ?: @"";
        id rawVal = AXAttr((__bridge AXUIElementRef)p, kAXValueAttribute);
        NSString *v = [rawVal isKindOfClass:NSString.class] ? rawVal : @"";
        NSString *ident = AXAttr((__bridge AXUIElementRef)p, kAXIdentifierAttribute) ?: @"";
        [popups addObject:@{@"id": ident, @"title": t, @"value": v}];
      }
      PrintJSON(@{
        @"open": @YES,
        @"where": whereEl ? (AXAttr(whereEl, kAXValueAttribute) ?: @"") : @"",
        @"okEnabled": okBtn ? (AXAttr(okBtn, kAXEnabledAttribute) ?: @NO) : @NO,
        @"cancelEnabled": cancelBtn ? (AXAttr(cancelBtn, kAXEnabledAttribute) ?: @NO) : @NO,
        @"rows": rowNames,
        @"buttons": buttons,
        @"popups": popups,
      });
      if (whereEl) CFRelease(whereEl);
      if (okBtn) CFRelease(okBtn);
      if (cancelBtn) CFRelease(cancelBtn);
      if (list) CFRelease(list);
      CFRelease(sheet);
      return 0;
    }

    if (!sheet) {
      PrintJSON(@{@"open": @NO, @"error": @"no sheet"});
      return 1;
    }

    if ([cmd isEqual:@"probe-rows"]) {
      AXUIElementRef list = FindById(sheet, @"ListView", @"AXOutline");
      AXUIElementRef okBtn = FindById(sheet, @"OKButton", @"AXButton");
      NSMutableDictionary *results = [NSMutableDictionary dictionary];
      if (list && okBtn) {
        NSArray *rows = AXAttr(list, kAXRowsAttribute);
        for (id r in rows) {
          AXUIElementRef row = (__bridge AXUIElementRef)r;
          NSString *name = RowName(row);
          if (!name) continue;
          AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute, (__bridge CFTypeRef)@[]);
          usleep(40000);
          AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute, (__bridge CFTypeRef)@[r]);
          usleep(120000);
          NSNumber *rowSel = AXAttr(row, kAXSelectedAttribute) ?: @NO;
          NSNumber *okEn = AXAttr(okBtn, kAXEnabledAttribute) ?: @NO;
          results[name] = @{@"rowSelected": rowSel, @"okEnabled": okEn};
        }
        AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute, (__bridge CFTypeRef)@[]);
      }
      PrintJSON(@{@"open": @YES, @"rows": results});
      if (list) CFRelease(list);
      if (okBtn) CFRelease(okBtn);
      CFRelease(sheet);
      return 0;
    }

    if ([cmd isEqual:@"pick"]) {
      AXUIElementRef list = FindById(sheet, @"ListView", @"AXOutline");
      AXUIElementRef okBtn = FindById(sheet, @"OKButton", @"AXButton");
      NSMutableSet *targets = [NSMutableSet set];
      for (int i = 3; i < argc; ++i) [targets addObject:@(argv[i])];
      NSMutableArray *selected = [NSMutableArray array];
      if (list && okBtn) {
        NSArray *rows = AXAttr(list, kAXRowsAttribute);
        for (id r in rows) {
          NSString *name = RowName((__bridge AXUIElementRef)r);
          if (name && [targets containsObject:name]) [selected addObject:r];
        }
        AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute, (__bridge CFTypeRef)selected);
        if (selected.count > 1) {
          for (id r in selected) {
            AXUIElementSetAttributeValue((__bridge AXUIElementRef)r, kAXSelectedAttribute, kCFBooleanTrue);
          }
        }
        usleep(150000);
        NSArray *actuallySelected = AXAttr(list, kAXSelectedRowsAttribute);
        NSNumber *okEn = AXAttr(okBtn, kAXEnabledAttribute) ?: @NO;
        AXError pressErr = kAXErrorFailure;
        if (okEn.boolValue) pressErr = AXUIElementPerformAction(okBtn, kAXPressAction);
        PrintJSON(@{@"matched": @(selected.count), @"selectedCount": @(actuallySelected.count),
                    @"okEnabled": okEn, @"pressed": @(pressErr == kAXErrorSuccess)});
      } else {
        PrintJSON(@{@"error": @"missing list or ok button"});
      }
      if (list) CFRelease(list);
      if (okBtn) CFRelease(okBtn);
      CFRelease(sheet);
      return 0;
    }

    if ([cmd isEqual:@"cancel"]) {
      AXUIElementRef cancelBtn = FindById(sheet, @"CancelButton", @"AXButton");
      AXError err = cancelBtn ? AXUIElementPerformAction(cancelBtn, kAXPressAction) : kAXErrorFailure;
      PrintJSON(@{@"pressed": @(err == kAXErrorSuccess)});
      if (cancelBtn) CFRelease(cancelBtn);
      CFRelease(sheet);
      return 0;
    }

    if ([cmd isEqual:@"click-button"]) {
      NSString *target = argc > 3 ? @(argv[3]) : @"";
      NSMutableArray *allBtns = [NSMutableArray array];
      CollectByRole(sheet, @"AXButton", allBtns);
      BOOL pressed = NO;
      for (id b in allBtns) {
        NSString *t = AXAttr((__bridge AXUIElementRef)b, kAXTitleAttribute) ?: @"";
        NSString *ident = AXAttr((__bridge AXUIElementRef)b, kAXIdentifierAttribute) ?: @"";
        if ([t isEqual:target] || [ident isEqual:target]) {
          pressed = AXUIElementPerformAction((__bridge AXUIElementRef)b, kAXPressAction) == kAXErrorSuccess;
          break;
        }
      }
      PrintJSON(@{@"pressed": @(pressed)});
      CFRelease(sheet);
      return 0;
    }

    if ([cmd isEqual:@"set-popup"]) {
      NSString *itemTitle = argc > 3 ? @(argv[3]) : @"";
      NSMutableArray *allPopups = [NSMutableArray array];
      CollectByRole(sheet, @"AXPopUpButton", allPopups);
      BOOL changed = NO;
      for (id p in allPopups) {
        NSString *ident = AXAttr((__bridge AXUIElementRef)p, kAXIdentifierAttribute) ?: @"";
        if ([ident isEqual:@"where popup"]) continue;
        AXUIElementPerformAction((__bridge AXUIElementRef)p, kAXPressAction);
        usleep(150000);
        NSMutableArray *items = [NSMutableArray array];
        CollectByRole((__bridge AXUIElementRef)p, @"AXMenuItem", items);
        for (id mi in items) {
          NSString *t = AXAttr((__bridge AXUIElementRef)mi, kAXTitleAttribute) ?: @"";
          if ([t containsString:itemTitle]) {
            changed = AXUIElementPerformAction((__bridge AXUIElementRef)mi, kAXPressAction) == kAXErrorSuccess;
            break;
          }
        }
        if (changed) break;
      }
      PrintJSON(@{@"changed": @(changed)});
      CFRelease(sheet);
      return 0;
    }

    CFRelease(sheet);
    return 2;
  }
}
