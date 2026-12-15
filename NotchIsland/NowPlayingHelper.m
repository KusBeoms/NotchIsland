// The now-playing helper: a small library that /usr/bin/perl loads and runs for as long as the app does.
//
// Since macOS 15.4 only Apple-signed processes may talk to MediaRemote, so the app cannot ask it itself. Unlike osascript,
// a library loaded this way can use the callback APIs, which list every player (not just the one the system picked), and it
// stays around instead of being started again for every question.
//
// stdin, one line each:   refresh | interval <seconds> | cmd <app> <command> | seek <app> <seconds> | art <app>
// stdout, one JSON each:  {"players":[...]}  (when something changed, or on refresh)
//                         {"art":{"app","title","data"}}
// The end of stdin (the app went away) ends the process.

#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>

typedef void (*GetClients)(dispatch_queue_t, void (^)(NSArray *));
typedef void (*Register)(dispatch_queue_t);

typedef Boolean (*Send)(uint32_t, CFDictionaryRef);
typedef void (*Override)(CFStringRef);
typedef void (*OverrideEnabled)(Boolean);

static GetClients getClients;
static Send send;
static Override override;
static OverrideEnabled overrideEnabled;
static dispatch_queue_t replies;
static NSString *lastPlayers;
static NSMutableDictionary<NSString *, id> *paths;      // app -> MRPlayerPath
static NSTimer *ticker;
static BOOL refreshQueued;

static id make(NSString *className, NSString *selector, id argument) {
    Class c = NSClassFromString(className);
    SEL s = NSSelectorFromString(selector);
    if (!c || ![c instancesRespondToSelector:s]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)([c alloc], s, argument);
}

static void emit(NSString *line) {
    fputs(line.UTF8String, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static NSString *json(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

static NSString *string(NSDictionary *info, NSString *key) {
    id v = info[[@"kMRMediaRemoteNowPlayingInfo" stringByAppendingString:key]];
    if ([v isKindOfClass:NSString.class]) return v;
    return [v isKindOfClass:NSNumber.class] ? [v stringValue] : @"";
}

static double number(NSDictionary *info, NSString *key) {
    id v = info[[@"kMRMediaRemoteNowPlayingInfo" stringByAppendingString:key]];
    double d = [v isKindOfClass:NSNumber.class] ? [v doubleValue] : 0;
    return isfinite(d) ? d : 0;
}

/// Every player that has something to show. Asked synchronously: the replies come on their own queue.
static void refresh(BOOL forced) {
    dispatch_semaphore_t listed = dispatch_semaphore_create(0);
    __block NSArray *clients = nil;
    getClients(replies, ^(NSArray *all) { clients = [all copy]; dispatch_semaphore_signal(listed); });
    if (dispatch_semaphore_wait(listed, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return;      // no answer says nothing

    id origin = [NSClassFromString(@"MRPlayerPath") valueForKeyPath:@"localPlayerPath.origin"];
    NSMutableArray *players = [NSMutableArray array];
    for (id client in clients) {
        NSString *bundle = [client valueForKey:@"bundleIdentifier"];
        NSString *parent = [client valueForKey:@"parentApplicationBundleIdentifier"];
        NSString *app = parent.length ? parent : bundle;                     // a web view speaks for its browser
        if (!app.length || [app containsString:@" "]) continue;
        SEL s = NSSelectorFromString(@"initWithOrigin:client:player:");
        id path = ((id (*)(id, SEL, id, id, id))objc_msgSend)([NSClassFromString(@"MRPlayerPath") alloc], s, origin, client, nil);
        id request = make(@"MRNowPlayingRequest", @"initWithPlayerPath:", path);
        if (!request) continue;
        dispatch_semaphore_t told = dispatch_semaphore_create(0);
        __block NSDictionary *info = nil;
        ((void (*)(id, SEL, id, id))objc_msgSend)(request, NSSelectorFromString(@"requestNowPlayingInfoOnQueue:completion:"), replies,
                                                  ^(NSDictionary *d, NSError *error) { info = d; dispatch_semaphore_signal(told); });
        if (dispatch_semaphore_wait(told, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return;    // half a list would drop players
        NSString *title = info ? string(info, @"Title") : @"";
        if (!title.length) continue;
        paths[app] = path;
        NSDate *at = info[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
        [players addObject:@{
            @"app": app, @"title": title, @"artist": string(info, @"Artist"), @"album": string(info, @"Album"),
            @"duration": @(number(info, @"Duration")), @"elapsed": @(number(info, @"ElapsedTime")),
            @"at": @([at isKindOfClass:NSDate.class] ? at.timeIntervalSince1970 : 0),
            @"rate": @(number(info, @"PlaybackRate")), @"id": string(info, @"iTunesStoreIdentifier"),
        }];
    }
    [players sortUsingComparator:^(NSDictionary *a, NSDictionary *b) { return [a[@"app"] compare:b[@"app"]]; }];
    NSString *line = json(@{@"players": players});
    if (line && (forced || ![line isEqualToString:lastPlayers])) { lastPlayers = line; emit(line); }
}

/// Notices come in bursts: one look covers them.
static void refreshSoon(double delay) {
    if (refreshQueued) return;
    refreshQueued = YES;
    [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *t) { refreshQueued = NO; refresh(NO); }];
}

static void setInterval(double seconds) {
    [ticker invalidate];
    ticker = [NSTimer scheduledTimerWithTimeInterval:MAX(0.5, MIN(60, seconds)) repeats:YES block:^(NSTimer *t) { refresh(NO); }];
    ticker.tolerance = ticker.timeInterval / 5;
}

/// The cover of one player's track, through a "now playing controller" aimed at it (Music names its picture in the info
/// but does not put it there).
static void artwork(NSString *app) {
    id path = paths[app];
    id destination = path ? make(@"MRDestination", @"initWithPlayerPath:", path) : nil;
    id config = destination ? make(@"MRNowPlayingControllerConfiguration", @"initWithDestination:", destination) : nil;
    if (!config) return;
    id queue = [[NSClassFromString(@"MRPlaybackQueueRequest") valueForKey:@"defaultPlaybackQueueRequest"] copy];
    [queue setValue:@300 forKey:@"artworkWidth"];
    [queue setValue:@300 forKey:@"artworkHeight"];
    [queue setValue:@YES forKey:@"includeMetadata"];
    [config setValue:@YES forKey:@"requestPlaybackQueue"];
    [config setValue:queue forKey:@"playbackQueueRequest"];
    id controller = make(@"MRNowPlayingController", @"initWithConfiguration:", config);
    if (!controller) return;
    ((void (*)(id, SEL))objc_msgSend)(controller, NSSelectorFromString(@"beginLoadingUpdates"));
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:1.8];
    [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
        NSArray *items = [controller valueForKeyPath:@"response.playbackQueue.contentItems"];
        NSData *data = items.count ? [items[0] valueForKeyPath:@"artwork.imageData"] : nil;
        if (!data.length && until.timeIntervalSinceNow > 0) return;
        NSString *title = items.count ? [items[0] valueForKeyPath:@"metadata.title"] : nil;
        NSString *line = json(@{@"art": @{@"app": app, @"title": title ?: @"",
                                          @"data": [data base64EncodedStringWithOptions:0] ?: @""}});
        if (line) emit(line);
        [t invalidate];
        ((void (*)(id, SEL))objc_msgSend)(controller, NSSelectorFromString(@"endLoadingUpdates"));
    }];
}

/// MediaRemote command ids: 0 play, 1 pause, 4 next, 5 previous, 24 seek.
///
/// A command addressed to a player path is quietly handed to whichever app the system counts as "now playing" (seen on
/// macOS 27.3), unless the sender is Apple's own. What does reach a chosen app: naming it the now playing one for the
/// moment of the command, and taking that back right after.
static void command(NSString *app, int number, NSDictionary *options) {
    if (!paths[app] || !send || !override) return;
    if (overrideEnabled) overrideEnabled(true);
    override((__bridge CFStringRef)app);
    [NSThread sleepForTimeInterval:0.25];
    send((uint32_t)number, (__bridge CFDictionaryRef)options);
    [NSThread sleepForTimeInterval:0.25];
    override(NULL);
    if (overrideEnabled) overrideEnabled(false);
    refreshSoon(0.1);
}

static void handle(NSString *line) {
    NSArray<NSString *> *word = [line componentsSeparatedByString:@" "];
    NSString *verb = word.firstObject;
    if ([verb isEqualToString:@"refresh"]) refresh(YES);
    else if ([verb isEqualToString:@"interval"] && word.count == 2) setInterval(word[1].doubleValue);
    else if ([verb isEqualToString:@"art"] && word.count == 2) artwork(word[1]);
    else if ([verb isEqualToString:@"cmd"] && word.count == 3) command(word[1], word[2].intValue, nil);
    else if ([verb isEqualToString:@"seek"] && word.count == 3)
        command(word[1], 24, @{@"kMRMediaRemoteOptionPlaybackPosition": @(word[2].doubleValue)});
}

__attribute__((visibility("default"))) void now_playing_run(void) {
    @autoreleasepool {
        void *remote = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
        getClients = remote ? (GetClients)dlsym(remote, "MRMediaRemoteGetNowPlayingClients") : NULL;
        if (!getClients) exit(2);                                     // the app falls back to asking osascript
        send = (Send)dlsym(remote, "MRMediaRemoteSendCommand");
        override = (Override)dlsym(remote, "MRMediaRemoteSetOverriddenNowPlayingApplication");
        overrideEnabled = (OverrideEnabled)dlsym(remote, "MRMediaRemoteSetNowPlayingApplicationOverrideEnabled");
        if (!send || !override) exit(2);
        replies = dispatch_queue_create("ni.nowplaying.replies", DISPATCH_QUEUE_SERIAL);
        paths = [NSMutableDictionary dictionary];

        Register notices = (Register)dlsym(remote, "MRMediaRemoteRegisterForNowPlayingNotifications");
        if (notices) notices(replies);
        for (NSString *name in @[@"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
                                 @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
                                 @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
                                 @"kMRMediaRemoteNowPlayingApplicationClientStateDidChange"]) {
            // No queue here: with one, the poster waits for it, and the poster is what delivers the replies that refresh()
            // on the main thread is waiting for.
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
                dispatch_async(dispatch_get_main_queue(), ^{ refreshSoon(0.1); });
            }];
        }

        static NSMutableData *pending;
        pending = [NSMutableData data];
        NSFileHandle.fileHandleWithStandardInput.readabilityHandler = ^(NSFileHandle *in) {
            NSData *data = in.availableData;
            if (!data.length) exit(0);
            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                [pending appendData:data];
                for (;;) {
                    NSRange end = [pending rangeOfData:[NSData dataWithBytes:"\n" length:1] options:0 range:NSMakeRange(0, pending.length)];
                    if (end.location == NSNotFound) break;
                    NSString *line = [[NSString alloc] initWithData:[pending subdataWithRange:NSMakeRange(0, end.location)]
                                                           encoding:NSUTF8StringEncoding];
                    [pending replaceBytesInRange:NSMakeRange(0, end.location + 1) withBytes:NULL length:0];
                    if (line.length) handle(line);
                }
            });
            CFRunLoopWakeUp(CFRunLoopGetMain());
        };

        setInterval(1);
        refreshSoon(0);
        CFRunLoopRun();
    }
}
