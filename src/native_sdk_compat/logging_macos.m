#import <AppKit/NSApplication.h>
#import <AppKit/NSMenu.h>
#import <AppKit/NSMenuItem.h>
#import <WebKit/WKWebView.h>

// AppKit delivers this on the main thread before invoking the menu action.
// A system termination or logout never passes through the Quit menu item.
static BOOL menuQuit;

void *metawork_observe_menu_quit(void) {
    menuQuit = NO;
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSMenuWillSendActionNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) {
            NSMenuItem *item = note.userInfo[@"MenuItem"];
            if (item.action == @selector(terminate:) &&
                item.menu == NSApp.mainMenu.itemArray.firstObject.submenu)
                menuQuit = YES;
        }];
    return (__bridge_retained void *)observer;
}

void metawork_end_menu_observation(void *token) {
    if (token) [[NSNotificationCenter defaultCenter] removeObserver:(__bridge_transfer id)token];
    menuQuit = NO;
}

bool metawork_native_menu_quit(void) { return menuQuit; }

size_t metawork_preferred_language(char *buffer, size_t size) {
    @autoreleasepool {
        NSString *language = NSLocale.preferredLanguages.firstObject;
        if (![language getCString:buffer maxLength:size encoding:NSASCIIStringEncoding]) return 0;
        return strlen(buffer);
    }
}

size_t metawork_webkit_version(char *buffer, size_t size) {
    @autoreleasepool {
        NSBundle *webkit = [NSBundle bundleForClass:[WKWebView class]];
        NSString *version = [webkit objectForInfoDictionaryKey:@"CFBundleVersion"];
        if (![version getCString:buffer maxLength:size encoding:NSASCIIStringEncoding]) return 0;
        return strlen(buffer);
    }
}
