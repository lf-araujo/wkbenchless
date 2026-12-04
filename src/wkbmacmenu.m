/* The menu bar on macOS (see wkbmacmenu.nim): the editor's menus, after
 * the app menu siwin puts in the system menu bar. Built from a flat spec,
 * one line per entry: "<depth>\t<tag>\t<label>" -- depth 0 a menu, 1 its
 * item; label "-" a separator. A chosen item's tag is queued for
 * wkbMacMenuPoll, which the editor calls from its loop (the main thread). */
#import <Cocoa/Cocoa.h>

@interface WkbMenuTarget : NSObject
- (void)wkbMenuChosen:(id)sender;
@end

static NSMutableArray<NSNumber *> *pending;
static NSMutableArray<NSMenuItem *> *ours;   /* our top-level items */
static WkbMenuTarget *target;
static NSString *spec;
static BOOL dirty;

@implementation WkbMenuTarget
- (void)wkbMenuChosen:(id)sender {
  [pending addObject:@([(NSMenuItem *)sender tag])];
}
@end

void wkbMacMenuSet(const char *s) {
  @autoreleasepool {
    if (!pending) pending = [NSMutableArray array];
    if (!ours) ours = [NSMutableArray array];
    if (!target) target = [[WkbMenuTarget alloc] init];
    spec = [NSString stringWithUTF8String:s];
    dirty = YES;
  }
}

static void install(NSMenu *bar) {
  for (NSMenuItem *it in ours)
    if ([it menu]) [[it menu] removeItem:it];
  [ours removeAllObjects];
  NSMenu *cur = nil;
  for (NSString *line in [spec componentsSeparatedByString:@"\n"]) {
    NSArray<NSString *> *f = [line componentsSeparatedByString:@"\t"];
    if ([f count] < 3) continue;
    NSString *label = f[2];
    if ([f[0] isEqualToString:@"0"]) {           /* a menu */
      NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:label action:nil
                                            keyEquivalent:@""];
      cur = [[NSMenu alloc] initWithTitle:label];
      [top setSubmenu:cur];
      [bar addItem:top];
      [ours addObject:top];
    } else if (cur) {
      if ([label isEqualToString:@"-"]) {
        [cur addItem:[NSMenuItem separatorItem]];
      } else {
        /* no key equivalent: the editor's own bindings take the keys */
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:label
                            action:@selector(wkbMenuChosen:) keyEquivalent:@""];
        [it setTarget:target];
        [it setTag:[f[1] integerValue]];
        [cur addItem:it];
      }
    }
  }
}

int wkbMacMenuPoll(void) {
  @autoreleasepool {
    if (!spec) return -1;
    NSMenu *bar = [NSApp mainMenu];
    /* (re)install when the spec changed or the menu bar was replaced (siwin
     * builds it once the app finishes launching) */
    if (bar && (dirty || [ours count] == 0 || [[ours firstObject] menu] != bar)) {
      install(bar);
      dirty = NO;
    }
    if ([pending count] == 0) return -1;
    int tag = [[pending firstObject] intValue];
    [pending removeObjectAtIndex:0];
    return tag;
  }
}
