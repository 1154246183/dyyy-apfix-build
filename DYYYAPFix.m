// DYYYAPFix v4.23 — 抖音 41.4「自动播放下一条」修复
//
// v1.2 的经验：15 个开关全部 hook 成功，但一条 advance 都没有 —— 抖音用的是
// 自研 TTVideoEngine + TTMetalView 渲染，不走 AVPlayerLayer，所以
// AVPlayerItemDidPlayToEndTimeNotification 永远不触发，动作层完全没工作。
//
// v1.3 改成三条互补的「播完」检测 + 统一的翻页执行：
//   1) 通知嗅探：swizzle NSNotificationCenter 的 post 方法，凡通知名含
//      Finish/PlayEnd/DidPlayFinish/AutoPlay 的，都当作播完信号
//      （抖音内部有 kAWEVideoDidPlayFinishForIPhoneAutoPlayNotification）。
//   2) 播放器时间轮询：运行时找出带 currentPlaybackTime + duration 的播放器
//      控制器，0.5s 轮一次，进度贴尾且停滞 1s 即判定播完。完全不依赖类名。
//   3) 状态掉线兜底：以上都拿不到时，NV —— 不猜，只记日志。
//
// 判定播完后 1.2s 复查：如果信息流 contentOffset 没变（抖音自己没翻页，
// 或者它在循环重播同一条），就由本插件把 tableView 上翻一屏。
//
// 日志：<抖音沙盒>/tmp/DYYYAPFix.log
// 关闭自动翻页：defaults write com.ss.iphone.ugc.Aweme DYYYAPFixDisableSwipe -bool YES

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <AudioToolbox/AudioToolbox.h>
#include "fishhook.h"
#include <mach/mach.h>
#include <malloc/malloc.h>

// 前置声明：这些变量/函数定义在后面，但 APShortTouchClick 先用到了
static NSTimeInterval gFudaiDrawAt;
static BOOL gFudaiPreWarned;
static BOOL gFudaiEndWarned;
static BOOL gFudaiSecondWarned;
static BOOL gFudaiTenWarned;
static NSInteger gFudaiEntryTaps;
static NSString *gFudaiDrawId;
static void APFudaiRestoreVolume(void);
static void APFudaiDumpVisibleTexts(BOOL force);
static void APFudaiCouponTick(void);
static void APInstallEngineHook(void);
static void APFudaiInstallAudioHooks(void);
static void APFudaiCollectNested(id root, int depth, NSMutableSet *seen, NSMutableArray *out);
static void APFudaiRegisterUnit(AudioUnit u);
static void APFudaiMarkActive(AudioUnit u);
static NSString *gFudaiRoomId;
static NSString *gFudaiAnchorId;
static NSString *APDigitsAfter(NSString *s, NSString *key);
#include <ctype.h>

static NSString *gLogPath;
static NSString *gDumpPath;
static NSMutableDictionary<NSString *, NSValue *> *gOrigIMPs;
static NSMutableSet<NSString *> *gHooked;
static NSMutableSet<NSString *> *gSeenNotifs;
static NSMutableArray<NSString *> *gNotifOrder;
static NSLock *gLock;
static NSInteger gHits = 0;
static NSInteger gScanRound = 0;
static NSInteger gSwipeCount = 0;
static NSTimeInterval gLastSwipe = 0;
static NSTimeInterval gLastFinishAt = 0;
static CGFloat gOffsetAtFinish = -1;
static Class gPlayerClass = Nil;
static dispatch_source_t gTimer = NULL;   // 必须全局持有，否则可能被释放
static NSInteger gTickCount = 0;

static void APWrite(NSString *path, NSString *line) {
    FILE *f = fopen(path.UTF8String, "a");
    if (!f) return;
    fputs(line.UTF8String, f);
    fclose(f);
}

static void APLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    char tb[32];
    strftime(tb, sizeof(tb), "%m-%d %H:%M:%S", &tmv);
    APWrite(gLogPath, [NSString stringWithFormat:@"[%s] %@\n", tb, s]);
}

static BOOL APHasCI(const char *hay, const char *needle) {
    if (!hay || !needle) return NO;
    size_t hl = strlen(hay), nl = strlen(needle);
    if (nl == 0 || nl > hl) return NO;
    for (size_t i = 0; i + nl <= hl; i++) {
        size_t j = 0;
        while (j < nl && tolower((unsigned char)hay[i + j]) == tolower((unsigned char)needle[j])) j++;
        if (j == nl) return YES;
    }
    return NO;
}

#pragma mark - 开关清单（保留 v1.2 已验证命中的部分）

static const char *kYes0[] = {
    "getFeedIphoneAutoPlayState", "isFeedIPhoneAutoPlayEnabled", "isAutoPlayOpen",
    "isAutoPlayEnabled", "autoPlayEnable", "enableAutoPlay",
    "isAutoPlaySupportedOnCurrentDevice", "isFeedIPhoneAutoPlayPictureInPictureEnabled",
    "isAutoPlayPictureInPictureEnabled", "hasIphoneAutoPlaySwitch",
    "enableUserProfilePostAutoPlay", "enableAutoPlayNextVideo", "enableAutoPlayNextInnerPage",
    "shouldAutoplayFirstVideo", "canAutoPlayNext", "canAutoPlayToNext",
    "shouldAutoPlay", "shouldAutoPlayNext", "autoPlayOn", "isAutoPlayOn",
    "isSupportAutoPlay", "needAutoPlay", "autoPlayNextEnabled", "isAutoPlayNextEnabled",
    "isAutoPlaySceneManaged", NULL,
};

static const char *kYes1[] = {
    "canAutoPlayNextAweme:", "isAutoPlaySceneEnabled:",
    "shouldEnableFeedIPhoneAutoPlayWithReferString:",
    "shouldAutoPlayWithModel:", "canAutoPlayWithModel:", NULL,
};

static const char *kNo0[] = {
    "isAutoplayDisabled", "isAutoPlayDisabled", "autoPlayDisabled",
    "isAutoPlayForbidden", "isUserDisabledAutoPlay", NULL,
};

static const char *kForceSet[] = {
    "setFeedIphoneAutoPlayState:", "setIsAutoPlay:", "setAutoPlay:",
    "setAutoPlayState:", "setAutoPlayEnable:", "setFeedIPhoneAutoPlayEnabled:", NULL,
};

static const char *kHostClasses[] = {
    "AWEFeedModuleService", "AWEAwemeDetailTableViewController",
    "AWEAwemeDetailContainerPlayControlConfig", "AWEFeedAutoPlaySwitchProvider",
    "AWEFeedAutoPlayService", "AWEFeedAutoPlayManagerFactory",
    "AWEFeedIPhoneAutoPlayManager", "AWEFeedKMPAutoPlayManager",
    "AWEDCFeedAutoPlayManager", "AWECommonFeedAutoPlayManager", NULL,
};

static BOOL APContains(const char **list, const char *v) {
    if (!v) return NO;
    for (int i = 0; list[i]; i++) if (strcmp(list[i], v) == 0) return YES;
    return NO;
}

static BOOL APInterestingClass(const char *cn) {
    if (!cn) return NO;
    if (APHasCI(cn, "AutoPlay")) return YES;
    if (APContains(kHostClasses, cn)) return YES;
    return NO;
}

#pragma mark - 开关替换

static BOOL impYES(id s, SEL c) { return YES; }
static BOOL impYES1(id s, SEL c, id a) { return YES; }
static BOOL impYES1i(id s, SEL c, NSInteger a) { return YES; }
static BOOL impNO(id s, SEL c) { return NO; }

static void impForceSet(id self, SEL _cmd, BOOL v) {
    NSValue *ov;
    NSString *key = [NSString stringWithFormat:@"%s|%s", object_getClassName(self), sel_getName(_cmd)];
    @synchronized(gLock) { ov = gOrigIMPs[key]; }
    if (ov) {
        void (*fn)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))[ov pointerValue];
        if (fn) fn(self, _cmd, YES);
    }
}

static void APHookMethod(Class cls, Method m, const char *sname, int kind) {
    NSString *key = [NSString stringWithFormat:@"%s|%s", class_getName(cls), sname];
    @synchronized(gLock) {
        if ([gHooked containsObject:key]) return;
        [gHooked addObject:key];
    }
    char ret[16] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    int argc = method_getNumberOfArguments(m);
    if (!(ret[0] == 'B' || ret[0] == 'c')) return;
    IMP old = method_getImplementation(m);
    if (old == (IMP)impYES || old == (IMP)impYES1 || old == (IMP)impYES1i || old == (IMP)impNO) return;
    @synchronized(gLock) { gOrigIMPs[key] = [NSValue valueWithPointer:old]; }

    IMP repl = NULL;
    switch (kind) {
        case 0: repl = (IMP)impYES; break;
        case 1: {
            char at[8] = {0};
            if (argc >= 3) method_getArgumentType(m, 2, at, sizeof(at));
            BOOL intArg = (at[0]=='q'||at[0]=='Q'||at[0]=='i'||at[0]=='I'||at[0]=='l'||at[0]=='L'||at[0]=='B'||at[0]=='c');
            repl = intArg ? (IMP)impYES1i : (IMP)impYES1;
            break;
        }
        case 2: repl = (IMP)impNO; break;
        case 3: repl = (IMP)impForceSet; break;
        default: return;
    }
    method_setImplementation(m, repl);
    gHits++;
}

static void APScanClass(Class cls) {
    const char *cn = class_getName(cls);
    if (!APInterestingClass(cn)) return;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    if (!ms) return;
    for (unsigned int i = 0; i < n; i++) {
        const char *sn = sel_getName(method_getName(ms[i]));
        if (!sn) continue;
        if (APContains(kYes0, sn)) APHookMethod(cls, ms[i], sn, 0);
        else if (APContains(kYes1, sn)) APHookMethod(cls, ms[i], sn, 1);
        else if (APContains(kNo0, sn)) APHookMethod(cls, ms[i], sn, 2);
        else if (APContains(kForceSet, sn)) APHookMethod(cls, ms[i], sn, 3);
    }
    free(ms);
}

#pragma mark - 播放器定位（用于时间轮询）

// 找带 currentPlaybackTime + duration 的类
static void APFindPlayerClass(Class cls) {
    if (gPlayerClass) return;
    const char *cn = class_getName(cls);
    if (!cn) return;
    if (!(APHasCI(cn, "Player") || APHasCI(cn, "Video"))) return;
    Method cpt = class_getInstanceMethod(cls, NSSelectorFromString(@"currentPlaybackTime"));
    Method dur = class_getInstanceMethod(cls, NSSelectorFromString(@"duration"));
    if (!cpt || !dur) return;
    char r1[8] = {0}, r2[8] = {0};
    method_getReturnType(cpt, r1, sizeof(r1));
    method_getReturnType(dur, r2, sizeof(r2));
    if (r1[0] != 'd' || r2[0] != 'd') return;
    if (method_getNumberOfArguments(cpt) != 2) return;
    if (method_getNumberOfArguments(dur) != 2) return;
    gPlayerClass = cls;
    APLog(@"player class found: %s", cn);
    APWrite(gDumpPath, [NSString stringWithFormat:@"[player] %s\n", cn]);
}

static void APScanAll(const char *tag) {
    gScanRound++;
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    if (!classes) return;
    count = objc_getClassList(classes, count);
    NSInteger before = gHits;
    BOOL probePlayer = (gScanRound > 1);   // ctor 那轮只做安全的 method-list 扫描
    for (int i = 0; i < count; i++) {
        @autoreleasepool {
            APScanClass(classes[i]);
            if (probePlayer) APFindPlayerClass(classes[i]);
        }
    }
    free(classes);
    APLog(@"scan#%ld(%s) classes=%d new=%ld total=%ld player=%s",
          (long)gScanRound, tag ? tag : "-", count, (long)(gHits - before), (long)gHits,
          gPlayerClass ? class_getName(gPlayerClass) : "-");
}

#pragma mark - 视图树工具

static UIViewController *APTopVC(void) {
    UIWindow *win = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) { win = w; break; }
    }
    if (!win) win = [UIApplication sharedApplication].windows.firstObject;
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if ([vc isKindOfClass:[UINavigationController class]]) vc = ((UINavigationController *)vc).topViewController;
    if ([vc isKindOfClass:[UITabBarController class]]) vc = ((UITabBarController *)vc).selectedViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static id APFindPlayerInstance(void);   // 前向声明：APPauseCurrentPlayer 用到

static void APWalkVC(UIViewController *vc, void (^blk)(UIViewController *)) {
    if (!vc) return;
    blk(vc);
    for (UIViewController *c in vc.childViewControllers) APWalkVC(c, blk);
    if ([vc isKindOfClass:[UINavigationController class]])
        APWalkVC(((UINavigationController *)vc).topViewController, blk);
    if ([vc isKindOfClass:[UITabBarController class]])
        APWalkVC(((UITabBarController *)vc).selectedViewController, blk);
    if (vc.presentedViewController) APWalkVC(vc.presentedViewController, blk);
}

static UIScrollView *APFindFeedScrollView(void) {
    UIViewController *top = APTopVC();
    UIView *root = top.view ?: [UIApplication sharedApplication].windows.firstObject;
    if (!root) return nil;
    UIScrollView *feed = nil, *big = nil;
    CGFloat bigArea = 0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            NSString *cn = NSStringFromClass([sv class]);
            if (!feed && ([cn containsString:@"FeedTableView"] || [cn containsString:@"FeedCollectionView"])) feed = sv;
            CGRect f = [sv convertRect:sv.bounds toView:nil];
            CGFloat area = f.size.width * f.size.height;
            if (sv.contentSize.height > sv.bounds.size.height * 1.5 && area > bigArea) { bigArea = area; big = sv; }
        }
        for (UIView *s in v.subviews) [stack addObject:s];
    }
    return feed ?: big;
}

#pragma mark - 翻页

static void APAdvance(NSString *why) {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"DYYYAPFixDisableSwipe"]) return;
    // 节流只防同一瞬间的重复通知（抖音一条视频会连发 2~3 个播完通知），
    // 不能太长，否则 0.9s 后的 retry 会被自己挡掉。
    if (gSwipeCount > 0 && CACurrentMediaTime() - gLastSwipe < 0.5) {
        APLog(@"advance(%@): too soon after #%ld", why, (long)gSwipeCount);
        return;
    }
    UIScrollView *sv = APFindFeedScrollView();
    if (!sv) { APLog(@"advance(%@): no feed scroll view", why); return; }
    if (sv.isDragging || sv.isDecelerating) { APLog(@"advance(%@): user interacting", why); return; }

    CGFloat h = sv.bounds.size.height;
    if (h < 100) { APLog(@"advance(%@): bad height %.1f", why, h); return; }
    CGFloat maxY = MAX(0, sv.contentSize.height - h);
    CGFloat target = sv.contentOffset.y + h;
    if (target > maxY + 2) { APLog(@"advance(%@): bottom reached", why); return; }

    gSwipeCount++;
    gLastSwipe = CACurrentMediaTime();
    APLog(@"advance(%@) #%ld %@ y %.1f -> %.1f (max %.1f)",
          why, (long)gSwipeCount, NSStringFromClass([sv class]), sv.contentOffset.y, target, maxY);
    [sv setContentOffset:CGPointMake(sv.contentOffset.x, target) animated:YES];

    UIScrollView *weakSV = sv;
    CGFloat expect = target;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                     APLog(@"advance: settle y=%.1f (expect %.1f) -> %@",
                           weakSV.contentOffset.y, expect,
                           fabs(weakSV.contentOffset.y - expect) < 8 ? @"OK" : @"MOVED_BY_HOST");
                   });
}

// 播完信号统一入口
// v1.5 关键改动：不再等 1.2s 再翻页。日志证明抖音自己的播完通知一到，
// 播放器立刻从头循环重播，等 1.2s 就会看到「重播 1 秒」。
// 现在收到通知后：先暂停播放器（挡住重播），再立刻翻页。
static void APPauseCurrentPlayer(void) {
    // 1) 沿视图树找 AVPlayerLayer
    NSMutableArray<UIView *> *stack = [NSMutableArray array];
    UIView *root = APTopVC().view ?: [UIApplication sharedApplication].windows.firstObject;
    if (root) [stack addObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v.layer isKindOfClass:[AVPlayerLayer class]]) {
            AVPlayer *p = ((AVPlayerLayer *)v.layer).player;
            if (p && p.rate > 0.01) [p pause];
        }
        for (UIView *s in v.subviews) [stack addObject:s];
    }
    // 2) 抖音自研播放器：找 pause 系列方法
    id player = APFindPlayerInstance();
    if (player) {
        for (NSString *sel in @[@"pause", @"stop", @"pausePlay"]) {
            SEL s = NSSelectorFromString(sel);
            if ([player respondsToSelector:s]) {
                IMP imp = [player methodForSelector:s];
                if (imp) ((void (*)(id, SEL))imp)(player, s);
                APLog(@"pause: %@ -%@", NSStringFromClass([player class]), sel);
                break;
            }
        }
    }
}

static void APOnFinish(NSString *source) {
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - gLastFinishAt < 0.6) return;   // 去重（同一条视频可能连发多个通知）
    gLastFinishAt = now;

    UIScrollView *sv = APFindFeedScrollView();
    gOffsetAtFinish = sv ? sv.contentOffset.y : -1;
    APLog(@"finish(%@) offset=%.1f", source, gOffsetAtFinish);

    // 立刻暂停，挡住抖音的循环重播；然后同步翻页
    APPauseCurrentPlayer();
    APAdvance(@"finish");

    // 0.9s 后复查：如果抖音自己又翻了（说明它其实也接管了），不重复翻；
    // 如果这一页没动（翻页被宿主回弹），补一次。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                     UIScrollView *cur = APFindFeedScrollView();
                     CGFloat y = cur ? cur.contentOffset.y : -1;
                     if (gOffsetAtFinish >= 0 && fabs(y - gOffsetAtFinish) < 8) {
                         APLog(@"finish: page did not move (%.1f), retry", y);
                         APAdvance(@"finish-retry");
                     } else {
                         APLog(@"finish: moved to %.1f, ok", y);
                     }
                   });
}

#pragma mark - 通知嗅探（关键：捞抖音自己的播完通知）

static void (*gOrigPost1)(id, SEL, NSNotification *);
static void (*gOrigPost2)(id, SEL, NSString *, id, NSDictionary *);
static void (*gOrigPost3)(id, SEL, NSString *, id);

static BOOL APInterestingNotif(NSString *name) {
    if (!name.length) return NO;
    const char *n = name.UTF8String;
    return APHasCI(n, "PlayFinish") || APHasCI(n, "DidPlayFinish") ||
           APHasCI(n, "PlayEnd") || APHasCI(n, "VideoEnd") ||
           APHasCI(n, "PlayToEnd") || APHasCI(n, "DidFinishPlay") ||
           APHasCI(n, "AutoPlayNext") || APHasCI(n, "PlayNext") ||
           APHasCI(n, "DidPlayComplete");
}

static void APNoteNotif(NSString *name) {
    if (!APInterestingNotif(name)) return;
    BOOL isNew = NO;
    @synchronized(gLock) {
        if (![gSeenNotifs containsObject:name]) {
            [gSeenNotifs addObject:name];
            [gNotifOrder addObject:name];
            isNew = YES;
        }
    }
    if (isNew) {
        APLog(@"NOTIF first-seen: %@", name);
        APWrite(gDumpPath, [NSString stringWithFormat:@"[notif] %@\n", name]);
    }
    if (APHasCI(name.UTF8String, "PlayFinish") || APHasCI(name.UTF8String, "DidPlayFinish") ||
        APHasCI(name.UTF8String, "PlayToEnd") || APHasCI(name.UTF8String, "DidPlayComplete")) {
        APOnFinish(name);
    }
}

static void impPost1(id self, SEL _cmd, NSNotification *n) {
    NSString *name = n.name;
    gOrigPost1(self, _cmd, n);
    @autoreleasepool { APNoteNotif(name); }
}

static void impPost2(id self, SEL _cmd, NSString *name, id obj, NSDictionary *info) {
    gOrigPost2(self, _cmd, name, obj, info);
    @autoreleasepool { APNoteNotif(name); }
}

static void impPost3(id self, SEL _cmd, NSString *name, id obj) {
    gOrigPost3(self, _cmd, name, obj);
    @autoreleasepool { APNoteNotif(name); }
}

static void APInstallNotifSniffer(void) {
    Class c = [NSNotificationCenter class];
    Method m1 = class_getInstanceMethod(c, @selector(postNotification:));
    Method m2 = class_getInstanceMethod(c, @selector(postNotificationName:object:userInfo:));
    Method m3 = class_getInstanceMethod(c, @selector(postNotificationName:object:));
    if (m1) {
        gOrigPost1 = (void (*)(id, SEL, NSNotification *))method_getImplementation(m1);
        method_setImplementation(m1, (IMP)impPost1);
    }
    if (m2) {
        gOrigPost2 = (void (*)(id, SEL, NSString *, id, NSDictionary *))method_getImplementation(m2);
        method_setImplementation(m2, (IMP)impPost2);
    }
    if (m3) {
        gOrigPost3 = (void (*)(id, SEL, NSString *, id))method_getImplementation(m3);
        method_setImplementation(m3, (IMP)impPost3);
    }
    APLog(@"notification sniffer installed (%d/%d/%d)", !!m1, !!m2, !!m3);
}

#pragma mark - 直播倒计时悬浮标签

static NSString *APU8(const unsigned char *bytes, size_t n);   // 前向声明

static UILabel *gCountdownLabel = nil;

static UILabel *APCountdownLabel(void) {
    if (gCountdownLabel) return gCountdownLabel;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 96, 32)];
    l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont boldSystemFontOfSize:17.0];
    l.textColor = [UIColor whiteColor];
    l.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    l.layer.cornerRadius = 16.0;
    l.layer.masksToBounds = YES;
    l.userInteractionEnabled = NO;
    l.hidden = YES;
    gCountdownLabel = l;
    return l;
}

// 找到承载倒计时的窗口（优先 keyWindow），挂在安全区右上角下方
static void APShowCountdown(NSTimeInterval remain, NSTimeInterval limit) {
    UIWindow *win = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) { win = w; break; }
    }
    if (!win) win = [UIApplication sharedApplication].windows.firstObject;
    if (!win) return;

    UILabel *l = APCountdownLabel();
    if (l.superview != win) {
        [l removeFromSuperview];
        [win addSubview:l];
        [win bringSubviewToFront:l];
    }

    CGFloat topInset = 0;
    if (@available(iOS 11.0, *)) topInset = win.safeAreaInsets.top;
    CGFloat x = win.bounds.size.width - l.bounds.size.width - 16.0;
    CGFloat y = topInset + 56.0;
    l.frame = CGRectMake(x, y, 96, 32);

    NSInteger secs = (NSInteger)ceil(remain);
    if (secs < 0) secs = 0;
    // 中文「秒」用字节数组构造，避免源码编码问题
    static NSString *suffix = nil;
    if (!suffix) {
        static const unsigned char b[] = {0xE7,0xA7,0x92,0x00};   // 秒
        suffix = APU8(b, sizeof(b) - 1);
    }
    l.text = [NSString stringWithFormat:@"%ld%@", (long)secs, suffix];
    // 最后 3 秒变红提示
    if (remain <= 3.0) {
        l.backgroundColor = [UIColor colorWithRed:0.85 green:0.22 blue:0.22 alpha:0.75];
    } else {
        l.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    }
    l.hidden = NO;
}

static void APHideCountdown(void) {
    if (gCountdownLabel && !gCountdownLabel.hidden) gCountdownLabel.hidden = YES;
}

#pragma mark - 直播停留计时

// 直播永远没有「播完」，只能按停留时长兜底。

// 中文不能用 @"…" 直接量：clang 在非 UTF-8 源文件下会把多字节字面量搞坏，
// 产物里查不到原字节（这个坑 README-twgate 里已经记过一次）。
// 统一用 unsigned char 字节数组 + stringWithUTF8String: 构造。
static NSString *APU8(const unsigned char *bytes, size_t n) {
    char buf[128];
    if (n >= sizeof(buf)) n = sizeof(buf) - 1;
    memcpy(buf, bytes, n);
    buf[n] = 0;
    return [NSString stringWithUTF8String:buf];
}

// 点击进入直播间
static NSString *APStrClickEnterLive(void) {
    static const unsigned char b[] = {0xE7,0x82,0xB9,0xE5,0x87,0xBB,0xE8,0xBF,0x9B,0xE5,0x85,0xA5,
                                      0xE7,0x9B,0xB4,0xE6,0x92,0xAD,0xE9,0x97,0xB4,0x00};
    static NSString *s = nil;
    if (!s) s = APU8(b, sizeof(b) - 1);
    return s;
}



// 只扫「当前那一屏」：把查找根限定到信息流滚动视图，并且只认落在屏幕
// 可见区域内的「点击进入直播间」标签。不扫整个窗口，否则侧边栏、消息入口、
// 顶部 tab 上的文字会把普通视频误判成直播。
// 唯一的直播判定：屏幕上出现「点击进入直播间」。
// 别的都不认 —— 类名、isLive、awemeType 都会误伤普通视频（实况照片、推荐卡片等）。
static BOOL APCurrentPageIsLive(void) {
    UIWindow *win = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) { win = w; break; }
    }
    if (!win) win = [UIApplication sharedApplication].windows.firstObject;
    if (!win) return NO;

    NSString *target = APStrClickEnterLive();
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
    int guard = 0;
    while (stack.count && guard++ < 8000) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];

        NSString *txt = nil;
        if ([v isKindOfClass:[UILabel class]]) {
            txt = ((UILabel *)v).text;
        } else {
            txt = [v accessibilityLabel];
        }
        if (txt.length && [txt containsString:target]) {
            // 必须真的显示着（隐藏/透明/零尺寸都不算）
            CGRect r = [v convertRect:v.bounds toView:win];
            if (!v.hidden && v.alpha > 0.01 &&
                r.size.width > 40 && r.size.height > 10 &&
                CGRectIntersectsRect(r, win.bounds)) {
                return YES;
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return NO;
}

static NSTimeInterval APLiveLimitSeconds(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"DYYYAPFixLiveSeconds"];
    if ([v isKindOfClass:[NSNumber class]] && [v doubleValue] > 1) return [v doubleValue];
    return 10.0;   // 直播卡片默认停 10 秒就翻
}

// 直播停留计时：同一条直播（contentOffset 不变）累计超过阈值就翻页
static void APLiveTick(void) {
    static CGFloat lastY = -1;
    static NSTimeInterval enteredAt = 0;
    static NSTimeInterval lastDump = 0;
    gTickCount++;

    UIScrollView *sv = APFindFeedScrollView();
    if (!sv) {
        static NSTimeInterval lastNoSV = 0;
        NSTimeInterval t0 = CACurrentMediaTime();
        if (t0 - lastNoSV > 10.0) {
            lastNoSV = t0;
            APLog(@"live: no feed scroll view (top=%@)", NSStringFromClass([APTopVC() class]));
        }
        return;
    }
    CGFloat y = sv.contentOffset.y;

    // 用户一动就重置
    if (sv.isDragging || sv.isDecelerating) { lastY = -1; enteredAt = 0; APHideCountdown(); return; }
    if (lastY < 0 || fabs(y - lastY) > 8) { lastY = y; enteredAt = CACurrentMediaTime(); APHideCountdown(); return; }

    BOOL isLive = APCurrentPageIsLive();

    // 诊断：每 10 秒打一次状态，确认判定和计时都活着
    NSTimeInterval now = CACurrentMediaTime();
    if (now - lastDump > 10.0) {
        lastDump = now;
        CGFloat stayNow = isLive ? (now - enteredAt) : 0;
        APLog(@"probe y=%.0f ticks=%ld live=%d stay=%.0fs limit=%.0fs",
              y, (long)gTickCount, isLive, stayNow, APLiveLimitSeconds());
    }

    if (!isLive) { enteredAt = CACurrentMediaTime(); APHideCountdown(); return; }

    NSTimeInterval stay = CACurrentMediaTime() - enteredAt;
    NSTimeInterval limit = APLiveLimitSeconds();
    NSTimeInterval remain = limit - stay;
    if (remain < 0) remain = 0;
    APShowCountdown(remain, limit);

    if (stay >= limit) {
        APLog(@"live: stayed %.0fs >= %.0fs, advance", stay, limit);
        lastY = -1;
        enteredAt = 0;
        APHideCountdown();
        APAdvance(@"live-timeout");
    }
}


#pragma mark - 福袋自动参与（左上角福袋 → 发送评论参与抽奖）

// 关键词（字节数组构造，避免中文直接量在 clang 下丢失）
static const unsigned char kU8_Join1[] = {0xE5, 0x8F, 0x91, 0xE9, 0x80, 0x81, 0xE8, 0xAF, 0x84, 0xE8, 0xAE, 0xBA, 0x20, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0xE6, 0x8A, 0xBD, 0xE5, 0xA5, 0x96, 0x00};
static const unsigned char kU8_Join2[] = {0xE5, 0x8F, 0x91, 0xE9, 0x80, 0x81, 0xE8, 0xAF, 0x84, 0xE8, 0xAE, 0xBA, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0xE6, 0x8A, 0xBD, 0xE5, 0xA5, 0x96, 0x00};
static const unsigned char kU8_Join3[] = {0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0xE6, 0x8A, 0xBD, 0xE5, 0xA5, 0x96, 0x00};
static const unsigned char kU8_Join4[] = {0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0xE7, 0xA6, 0x8F, 0xE8, 0xA2, 0x8B, 0x00};
static const unsigned char kU8_Join5[] = {0xE7, 0xAB, 0x8B, 0xE5, 0x8D, 0xB3, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0x00};
static const unsigned char kU8_Join6[] = {0xE6, 0x88, 0x91, 0xE8, 0xA6, 0x81, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0x00};
static const unsigned char kU8_Join7[] = {0xE5, 0x8E, 0xBB, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0x00};
static const unsigned char kU8_Join8[] = {0xE7, 0xAB, 0x8B, 0xE5, 0x8D, 0xB3, 0xE5, 0x8F, 0x82, 0xE5, 0x8A, 0xA0, 0x00};
static const unsigned char kU8_Join9[] = {0xE6, 0x8A, 0xA2, 0xE7, 0xA6, 0x8F, 0xE8, 0xA2, 0x8B, 0x00};
static const unsigned char kU8_Join10[] = {0xE9, 0xA9, 0xAC, 0xE4, 0xB8, 0x8A, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0x00};
static const unsigned char kU8_Join11[] = {0xE4, 0xB8, 0x80, 0xE9, 0x94, 0xAE, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0x00};
static const unsigned char kU8_Join12[] = {0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0xE9, 0xA2, 0x86, 0xE5, 0xA5, 0x96, 0x00};
static const unsigned char kU8_Join13[] = {0xE7, 0x82, 0xB9, 0xE5, 0x87, 0xBB, 0xE5, 0x8F, 0x82, 0xE4, 0xB8, 0x8E, 0x00};
static const unsigned char kU8_Join14[] = {0xE7, 0xAB, 0x8B, 0xE5, 0x8D, 0xB3, 0xE6, 0x8A, 0xA2, 0x00};
static const unsigned char kU8_Join15[] = {0xE9, 0xA9, 0xAC, 0xE4, 0xB8, 0x8A, 0xE6, 0x8A, 0xA2, 0x00};
static const unsigned char kU8_Join16[] = {0xE4, 0xB8, 0x80, 0xE9, 0x94, 0xAE, 0xE6, 0x8A, 0xA2, 0x00};
static const unsigned char kU8_Join17[] = {0xE6, 0x8A, 0xA2, 0xE8, 0xB4, 0xAD, 0x00};
static const unsigned char kU8_Bag[] = {0xE7, 0xA6, 0x8F, 0xE8, 0xA2, 0x8B, 0x00};

static NSString *APU8S(const unsigned char *b) {
    size_t n = 0;
    while (b[n]) n++;
    return APU8(b, n);
}

static UIWindow *APKeyWindow(void) {
    UIWindow *fallback = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isHidden || w.alpha < 0.01) continue;
        if (w.isKeyWindow) return w;
        if (!fallback) fallback = w;
    }
    return fallback ?: [UIApplication sharedApplication].windows.firstObject;
}

static NSArray<UIWindow *> *APAllWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden || w.alpha < 0.01) continue;
        [out addObject:w];
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.hidden || w.alpha < 0.01) continue;
            if (![out containsObject:w]) [out addObject:w];
        }
    }
    return out;
}

// 关注领取 / 领取 / 点击领取 / 立即领取
static const unsigned char kU8_FollowClaim[] = {0xE5,0x85,0xB3,0xE6,0xB3,0xA8,0xE9,0xA2,0x86,0xE5,0x8F,0x96,0x00};
static const unsigned char kU8_Claim[] = {0xE9,0xA2,0x86,0xE5,0x8F,0x96,0x00};

static BOOL APMatchAny(NSString *text, NSArray<NSString *> *keys) {
    if (!text.length) return NO;
    for (NSString *k in keys) {
        if (k.length && [text rangeOfString:k].location != NSNotFound) return YES;
    }
    return NO;
}

static NSInteger gFudaiWalkLastCount = 0;

static void APFudaiWalk(UIView *root, void (^blk)(UIView *v, BOOL *stop)) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger head = 0;
    NSInteger guard = 0;
    while (head < queue.count && guard++ < 30000) {
        UIView *v = queue[head++];
        if (v.hidden || v.alpha < 0.01) continue;
        BOOL stop = NO;
        blk(v, &stop);
        if (stop) { gFudaiWalkLastCount = guard; return; }
        for (UIView *s in v.subviews) [queue addObject:s];
    }
    gFudaiWalkLastCount = guard;
}

static NSString *APFudaiText(UIView *v) {
    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        if (l.text.length) return l.text;
        if (l.attributedText.length) return l.attributedText.string;
    }
    if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        NSString *t = [b titleForState:UIControlStateNormal];
        if (!t.length) t = b.titleLabel.text;
        if (t.length) return t;
    }
    if ([v isKindOfClass:[UITextField class]]) {
        UITextField *f = (UITextField *)v;
        return f.text.length ? f.text : f.placeholder;
    }
    if ([v isKindOfClass:[UITextView class]]) return ((UITextView *)v).text;

    // LynxTextView：文字在 ui.renderer.attrStr.string（LynxUIText → LynxTextRenderer）
    {
        Class tvCls = NSClassFromString(@"LynxTextView");
        if (tvCls && [v isKindOfClass:tvCls]) {
            NSArray<NSString *> *paths = @[@"ui.renderer.attrStr.string",
                                           @"textRenderer.attrStr.string",
                                           @"textRenderer.textStorage.contents.string"];
            for (NSString *path in paths) {
                @try {
                    id val = [v valueForKeyPath:path];
                    if ([val isKindOfClass:[NSString class]] && ((NSString *)val).length)
                        return (NSString *)val;
                    if ([val isKindOfClass:[NSAttributedString class]] &&
                        ((NSAttributedString *)val).string.length)
                        return ((NSAttributedString *)val).string;
                } @catch (NSException *e) {}
            }
        }
    }

    // LynxTextView / 其它自绘文本控件：没有 UILabel 的 text 属性，
    // 但可能响应 text / attributedText / string，用 KVC 兜住
    for (NSString *key in @[@"text", @"attributedText", @"string", @"content"]) {
        @try {
            if (![v respondsToSelector:NSSelectorFromString(key)]) continue;
            id val = [v valueForKey:key];
            if ([val isKindOfClass:[NSString class]] && ((NSString *)val).length) return (NSString *)val;
            if ([val isKindOfClass:[NSAttributedString class]] && ((NSAttributedString *)val).string.length)
                return ((NSAttributedString *)val).string;
        } @catch (NSException *e) {}
    }
    NSString *label = v.accessibilityLabel;
    if ([label isKindOfClass:[NSString class]] && label.length) return label;
    id av = nil;
    @try { av = [v accessibilityValue]; } @catch (NSException *e) {}
    if ([av isKindOfClass:[NSString class]] && ((NSString *)av).length) return (NSString *)av;
    return nil;
}

// 合成触摸（iOS 15/16 可用；字段缺失就放弃，不崩）
static BOOL APSynthesizeTap(UIView *view, CGPoint point) {
    UIWindow *win = view.window ?: APKeyWindow();
    if (!win) return NO;
    CGPoint wp = [view convertPoint:point toView:win];
    Class touchCls = [UITouch class];
    const char *locKey = NULL;
    if (class_getInstanceVariable(touchCls, "_tapLocation")) locKey = "_tapLocation";
    else if (class_getInstanceVariable(touchCls, "_locationInWindow")) locKey = "_locationInWindow";
    if (!locKey) return NO;
    if (!class_getInstanceVariable(touchCls, "_phase") ||
        !class_getInstanceVariable(touchCls, "_window") ||
        !class_getInstanceVariable(touchCls, "_view")) return NO;
    NSString *locKeyStr = [NSString stringWithUTF8String:locKey];
    @try {
        UITouch *touch = [[UITouch alloc] init];
        [touch setValue:[NSValue valueWithCGPoint:wp] forKey:locKeyStr];
        [touch setValue:[NSDate date] forKey:@"_timestamp"];
        [touch setValue:@(1) forKey:@"_tapCount"];
        [touch setValue:@(UITouchPhaseBegan) forKey:@"_phase"];
        [touch setValue:win forKey:@"_window"];
        [touch setValue:view forKey:@"_view"];
        [touch setValue:@[] forKey:@"_gestureRecognizers"];

        UIEvent *event = [[UIEvent alloc] init];
        NSMethodSignature *sig = [event methodSignatureForSelector:@selector(_addTouch:forDelayedDelivery:)];
        if (sig) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:event];
            [inv setSelector:@selector(_addTouch:forDelayedDelivery:)];
            id touchArg = touch;
            BOOL noDelivery = NO;
            [inv setArgument:&touchArg atIndex:2];
            [inv setArgument:&noDelivery atIndex:3];
            [inv invoke];
        } else {
            [event setValue:[NSSet setWithObject:touch] forKey:@"_touches"];
        }
        [[UIApplication sharedApplication] sendEvent:event];
        [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
        [touch setValue:[NSValue valueWithCGPoint:wp] forKey:locKeyStr];
        [[UIApplication sharedApplication] sendEvent:event];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// 找到 view 所在的 UITableViewCell / UITableView，直接调 delegate 的 didSelectRow
// 直接调 ConfigurableShortTouchView 的 delegate clickView:useLynx:
// （协议 IESLiveConfigurableShortTouchViewDelegate 的点击回调）
// --- ShortTouch 点击流程 swizzle 诊断 ---
static IMP gOrigClickView = NULL;
static void APHookClickView(id self, SEL _cmd, id view, BOOL useLynx) {
    APLog(@"HOOK clickView: view=%@ useLynx=%d", NSStringFromClass([view class]), (int)useLynx);
    if (gOrigClickView) ((void (*)(id, SEL, id, BOOL))gOrigClickView)(self, _cmd, view, useLynx);
}
static IMP gOrigBigCard = NULL;
static void APHookBigCard(id self, SEL _cmd, id item, id area, id completion) {
    APLog(@"HOOK handleBigCardItem: item=%@ area=%@", NSStringFromClass([item class]), NSStringFromClass([area class]));
    if (gOrigBigCard) ((void (*)(id, SEL, id, id, id))gOrigBigCard)(self, _cmd, item, area, completion);
}
static IMP gOrigLynxTemp = NULL;
static void APHookLynxTemp(id self, SEL _cmd, id item) {
    APLog(@"HOOK handleLynxTempShortTouch: %@", NSStringFromClass([item class]));
    if (gOrigLynxTemp) ((void (*)(id, SEL, id))gOrigLynxTemp)(self, _cmd, item);
}
static IMP gOrigShowArea = NULL;
static void APHookShowArea(id self, SEL _cmd, id area, id roomId) {
    APLog(@"HOOK showShortTouchArea: area=%@", NSStringFromClass([area class]));
    if (gOrigShowArea) ((void (*)(id, SEL, id, id))gOrigShowArea)(self, _cmd, area, roomId);
    NSString *desc = nil;
    @try { desc = [area description]; } @catch (NSException *e) {}
    if (desc && [desc rangeOfString:@"优惠券"].location != NSNotFound) {
        APLog(@"fudai: showArea contains 优惠券 -> schedule grab");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ APFudaiCouponTick(); });
    }
}
static __weak id gCommentFragment = nil;
static IMP gOrigCommentMount = NULL;
static void APHookCommentMount(id self, SEL _cmd) {
    gCommentFragment = self;
    APLog(@"HOOK comment componentMount: %@", NSStringFromClass([self class]));
    if (gOrigCommentMount) ((void (*)(id, SEL))gOrigCommentMount)(self, _cmd);
}

static IMP gOrigSendCommentE = NULL;
static void APHookSendCommentE(id self, SEL _cmd, id content, long long enterSource, id requestSource, id trackParams, id completion) {
    APLog(@"HOOK sendCommentE content=%@ enterSource=%lld requestSource=%@ trackParams=%@", content, enterSource, requestSource, trackParams);
    if (gOrigSendCommentE) ((void (*)(id, SEL, id, long long, id, id, id))gOrigSendCommentE)(self, _cmd, content, enterSource, requestSource, trackParams, completion);
}

static IMP gOrigSendCommentCtx = NULL;
static void APHookSendCommentCtx(id self, SEL _cmd, id content, id ctx, id completion) {
    APLog(@"HOOK sendCommentCtx content=%@ ctx=%@", content, ctx ? NSStringFromClass([ctx class]) : @"nil");
    if (gOrigSendCommentCtx) ((void (*)(id, SEL, id, id, id))gOrigSendCommentCtx)(self, _cmd, content, ctx, completion);
}

static NSString *APDumpObjProps(id obj, NSUInteger maxLen);
static const char *APBlockSig(id block) {
    static const char *(*fn)(void *) = NULL;
    if (!fn) fn = (const char *(*)(void *))dlsym(RTLD_DEFAULT, "_Block_signature");
    if (!fn || !block) return "";
    return fn((__bridge void *)block);
}
static IMP gOrigPSendCtx = NULL;
static void APHookPSendCtx(id self, SEL _cmd, id ctx, id completion) {
    APLog(@"HOOK p_sendCommentWithCtx ctx=%@ props=[%@]", ctx ? NSStringFromClass([ctx class]) : @"nil",
          APDumpObjProps(ctx, 600));
    if (gOrigPSendCtx) ((void (*)(id, SEL, id, id))gOrigPSendCtx)(self, _cmd, ctx, completion);
}

static IMP gOrigStoreSend = NULL;
static void APHookStoreSend(id self, SEL _cmd, id ctx, id completion) {
    APLog(@"HOOK store sendComment ctx=%@ props=[%@]", ctx ? NSStringFromClass([ctx class]) : @"nil",
          APDumpObjProps(ctx, 600));
    if (gOrigStoreSend) ((void (*)(id, SEL, id, id))gOrigStoreSend)(self, _cmd, ctx, completion);
}

static IMP gOrigApiSend = NULL;
static NSString *APDumpObjProps(id obj, NSUInteger maxLen) {
    if (!obj) return @"nil";
    NSMutableString *ms = [NSMutableString string];
    unsigned int n = 0;
    objc_property_t *props = class_copyPropertyList([obj class], &n);
    for (unsigned int i = 0; i < n && i < 60; i++) {
        const char *nm = property_getName(props[i]);
        if (!nm) continue;
        NSString *k = [NSString stringWithUTF8String:nm];
        @try {
            id v = [obj valueForKey:k];
            [ms appendFormat:@"%@=%@;", k, v ? [v description] : @"nil"];
        } @catch (NSException *e) {}
    }
    if (props) free(props);
    if (ms.length > maxLen) return [ms substringToIndex:maxLen];
    return ms;
}
static void APHookApiSend(id self, SEL _cmd, id model, id cb, id di) {
    APLog(@"HOOK api sendComment model=%@ cb=%@ di=%@ props=[%@] cbsig=%s",
          model ? NSStringFromClass([model class]) : @"nil",
          cb ? NSStringFromClass([cb class]) : @"nil",
          di ? NSStringFromClass([di class]) : @"nil",
          APDumpObjProps(model, 1600), APBlockSig(cb));
    if (!gOrigApiSend) return;
    if (!cb) {
        ((void (*)(id, SEL, id, id, id))gOrigApiSend)(self, _cmd, model, nil, di);
        return;
    }
    id copied = [cb copy];
    void *raw = (__bridge void *)copied;
    void (^orig)(id, id) = (__bridge void (^)(id, id))raw;
    void (^wrapped)(id, id) = ^(id resp, id err) {
        APLog(@"HOOK api sendComment result resp=%@ props=[%@] err=%@",
              resp ? NSStringFromClass([resp class]) : @"nil",
              APDumpObjProps(resp, 1200), err);
        orig(resp, err);
    };
    ((void (*)(id, SEL, id, id, id))gOrigApiSend)(self, _cmd, model, [wrapped copy], di);
}

static __weak id gBridgeHandler = nil;
static UIView *gLastHybridContainer = nil;
static id gCommentCallBlock = nil;
static IMP gOrigBridgeRegister = NULL;
static IMP gOrigCommentCallHandler = NULL;
static IMP gOrigOpenCommentPanel = NULL;

static void APHookBridgeRegister(id self, SEL _cmd, id bridge) {
    gBridgeHandler = self;
    APLog(@"HOOK bridge registerHandlerWithBridge: self=%@ bridge=%@",
          NSStringFromClass([self class]), bridge ? NSStringFromClass([bridge class]) : @"nil");
    if (bridge) {
        @try {
            id hc = [bridge valueForKey:@"hybridContainer"];
            if ([hc isKindOfClass:[UIView class]]) {
                gLastHybridContainer = (UIView *)hc;
                APLog(@"HOOK bridge hybridContainer=%@ frame=%@", NSStringFromClass([hc class]), NSStringFromCGRect([(UIView *)hc frame]));
            } else {
                APLog(@"HOOK bridge hybridContainer=%@", hc ? NSStringFromClass([hc class]) : @"nil");
            }
        } @catch (NSException *e) { APLog(@"HOOK bridge hc err=%@", e.name); }
    }
    static BOOL dumped = NO;
    if (!dumped && bridge) {
        dumped = YES;
        unsigned int n = 0;
        Method *ms = class_copyMethodList([bridge class], &n);
        NSMutableArray<NSString *> *arr = [NSMutableArray array];
        for (unsigned int i = 0; i < n && i < 80; i++) [arr addObject:NSStringFromSelector(method_getName(ms[i]))];
        if (ms) free(ms);
        APLog(@"HOOK bridge methods: %@", [arr componentsJoinedByString:@","]);
    }
    if (gOrigBridgeRegister) ((void (*)(id, SEL, id))gOrigBridgeRegister)(self, _cmd, bridge);
}

static id APHookCommentCallHandler(id self, SEL _cmd) {
    gBridgeHandler = self;
    id blk = gOrigCommentCallHandler ? ((id (*)(id, SEL))gOrigCommentCallHandler)(self, _cmd) : nil;
    APLog(@"HOOK bridge commentCallHandler -> %@ sig=%s",
          blk ? NSStringFromClass([blk class]) : @"nil", APBlockSig(blk));
    if (blk) gCommentCallBlock = [blk copy];
    return blk;
}

static void APHookOpenCommentPanel(id self, SEL _cmd) {
    APLog(@"HOOK bridge openCommentPanel");
    if (gOrigOpenCommentPanel) ((void (*)(id, SEL))gOrigOpenCommentPanel)(self, _cmd);
}
static __weak id gLotteryFragment = nil;
static IMP gOrigLotteryMount = NULL;
static IMP gOrigLotteryItemClick = NULL;

static void APHookLotteryMount(id self, SEL _cmd) {
    gLotteryFragment = self;
    APLog(@"HOOK lottery componentMount: %@", NSStringFromClass([self class]));
    if (gOrigLotteryMount) ((void (*)(id, SEL))gOrigLotteryMount)(self, _cmd);
}

static void APHookLotteryItemClick(id self, SEL _cmd) {
    gLotteryFragment = self;
    APLog(@"HOOK lotteryItemClick");
    if (gOrigLotteryItemClick) ((void (*)(id, SEL))gOrigLotteryItemClick)(self, _cmd);
}

static BOOL APLotteryItemClick(void) {
    id frag = gLotteryFragment;
    if (!frag) { APLog(@"lottery: no fragment captured"); return NO; }
    // 状态诊断
    @try {
        id val = nil;
        val = [frag valueForKey:@"lotteryPannelViewShowing"];
        id act = [frag valueForKey:@"lotteryActivityIsShowing"];
        id forbid = [frag valueForKey:@"shouldForbidInteract"];
        id item = [frag valueForKey:@"shortTouchitem"];
        id autoShow = [frag valueForKey:@"autoShowLottery"];
        id store = [frag valueForKey:@"store"];
        APLog(@"lottery state: panel=%@ activity=%@ forbid=%@ autoShow=%@ item=%@ store=%@",
              val ?: @"?", act ?: @"?", forbid ?: @"?", autoShow ?: @"?",
              item ? NSStringFromClass([item class]) : @"nil",
              store ? NSStringFromClass([store class]) : @"nil");
    } @catch (NSException *e) { APLog(@"lottery state err=%@", e.name); }
    SEL sel = NSSelectorFromString(@"lotteryItemClick");
    if (![frag respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(frag, sel);
    APLog(@"lottery: called lotteryItemClick");
    // shortTouchitem 为 nil 时 lotteryItemClick 会提前返回；再试一次 openLotteryPage
    @try {
        id item = [frag valueForKey:@"shortTouchitem"];
        if (!item && [frag respondsToSelector:NSSelectorFromString(@"openLotteryPage")]) {
            ((void (*)(id, SEL))objc_msgSend)(frag, NSSelectorFromString(@"openLotteryPage"));
            APLog(@"lottery: called openLotteryPage fallback");
        }
        id store = [frag valueForKey:@"store"];
        if (store) {
            id cur = nil;
            @try { cur = [store valueForKey:@"currentLottery"]; } @catch (NSException *e) {}
            APLog(@"lottery store: currentLottery=%@", cur ? NSStringFromClass([cur class]) : @"nil");
        }
    } @catch (NSException *e) { APLog(@"lottery fallback err=%@", e.name); }
    return YES;
}

static IMP gOrigCheckAuth = NULL;
static void APHookCheckAuth(id self, SEL _cmd, id params) {
    APLog(@"HOOK p_checkAuth: params=%@", params ? NSStringFromClass([params class]) : @"nil");
    if (gOrigCheckAuth) ((void (*)(id, SEL, id))gOrigCheckAuth)(self, _cmd, params);
}
static IMP gOrigRealOpen = NULL;
static void APHookRealOpen(id self, SEL _cmd, id params) {
    APLog(@"HOOK p_realOpen: params=%@", params ? NSStringFromClass([params class]) : @"nil");
    if (gOrigRealOpen) ((void (*)(id, SEL, id))gOrigRealOpen)(self, _cmd, params);
}
static IMP gOrigOpenPage = NULL;
static void APHookOpenPage(id self, SEL _cmd) {
    APLog(@"HOOK openLotteryPage");
    if (gOrigOpenPage) ((void (*)(id, SEL))gOrigOpenPage)(self, _cmd);
}
static IMP gOrigItemDidClick = NULL;
static void APHookItemDidClick(id self, SEL _cmd) {
    APLog(@"HOOK lotteryItemDidClick");
    if (gOrigItemDidClick) ((void (*)(id, SEL))gOrigItemDidClick)(self, _cmd);
}

static IMP gOrigActionCall = NULL;
static void APHookActionCall(id self, SEL _cmd, id paramModel, id completion) {
    @try {
        id t = [paramModel valueForKey:@"type"];
        id lid = [paramModel valueForKey:@"lotteryId"];
        APLog(@"HOOK lotteryAction call: type=%@ lotteryId=%@", t ?: @"?", lid ?: @"?");
    } @catch (NSException *e) { APLog(@"HOOK lotteryAction err=%@", e.name); }
    if (gOrigActionCall) ((void (*)(id, SEL, id, id))gOrigActionCall)(self, _cmd, paramModel, completion);
}

static void APInstallShortTouchHooks(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    Class c = NSClassFromString(@"IESLiveConfigurableShortTouchFragment");
    if (!c) { APLog(@"fudai-hook: fragment class missing"); return; }
    Method m;
    m = class_getInstanceMethod(c, NSSelectorFromString(@"clickView:useLynx:"));
    if (m) gOrigClickView = method_setImplementation(m, (IMP)APHookClickView);
    m = class_getInstanceMethod(c, NSSelectorFromString(@"handleBigCardItem:area:completion:"));
    if (m) gOrigBigCard = method_setImplementation(m, (IMP)APHookBigCard);
    m = class_getInstanceMethod(c, NSSelectorFromString(@"handleLynxTempShortTouch:"));
    if (m) gOrigLynxTemp = method_setImplementation(m, (IMP)APHookLynxTemp);
    m = class_getInstanceMethod(c, NSSelectorFromString(@"showShortTouchArea:roomId:"));
    if (m) gOrigShowArea = method_setImplementation(m, (IMP)APHookShowArea);
    APLog(@"fudai-hook: installed clickView=%d bigCard=%d lynxTemp=%d showArea=%d",
          gOrigClickView != NULL, gOrigBigCard != NULL, gOrigLynxTemp != NULL, gOrigShowArea != NULL);
}

static __weak id gFudaiRouterWeak = nil;
static NSHashTable *gRouterTable = nil;
static IMP gOrigRouterAlloc = NULL;

static id APHookRouterAlloc(id self, SEL _cmd) {
    id obj = gOrigRouterAlloc ? ((id (*)(id, SEL))gOrigRouterAlloc)(self, _cmd) : nil;
    if (obj && gRouterTable) [gRouterTable addObject:obj];
    return obj;
}

static id APFudaiWalkRouter(id obj, int depth, NSMutableSet *seen) {
    if (!obj || depth > 10) return nil;
    Class c = object_getClass(obj);
    if (!c || class_isMetaClass(c)) return nil;
    NSString *cn = NSStringFromClass(c);
    if (!cn.length) return nil;
    if ([cn isEqualToString:@"IESLiveInternalRouterImpl"]) return obj;
    if ([cn hasPrefix:@"NS"] || [cn hasPrefix:@"__"]) return nil;
    NSNumber *key = @((uintptr_t)obj);
    if ([seen containsObject:key]) return nil;
    [seen addObject:key];
    if (seen.count > 8000) return nil;
    if ([obj isKindOfClass:[UIView class]]) {
        for (UIView *sub in [(UIView *)obj subviews]) {
            id r = APFudaiWalkRouter(sub, depth + 1, seen);
            if (r) return r;
        }
    }
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(c, &n);
    for (unsigned int i = 0; i < n && i < 120; i++) {
        const char *tn = ivar_getTypeEncoding(ivs[i]);
        if (!tn || tn[0] != '@') continue;
        id val = nil;
        @try { val = object_getIvar(obj, ivs[i]); } @catch (NSException *e) {}
        if (val) {
            id r = APFudaiWalkRouter(val, depth + 1, seen);
            if (r) { if (ivs) free(ivs); return r; }
        }
    }
    if (ivs) free(ivs);
    return nil;
}

static id APFudaiWalkForClass(id obj, int depth, NSMutableSet *seen, NSString *want) {
    if (!obj || depth > 10 || !want) return nil;
    Class c = object_getClass(obj);
    if (!c || class_isMetaClass(c)) return nil;
    NSString *cn = NSStringFromClass(c);
    if (!cn.length) return nil;
    if ([cn isEqualToString:want]) return obj;
    if ([cn hasPrefix:@"NS"] || [cn hasPrefix:@"__"]) return nil;
    NSNumber *key = @((uintptr_t)obj);
    if ([seen containsObject:key]) return nil;
    [seen addObject:key];
    if (seen.count > 8000) return nil;
    if ([obj isKindOfClass:[UIView class]]) {
        for (UIView *sub in [(UIView *)obj subviews]) {
            id r = APFudaiWalkForClass(sub, depth + 1, seen, want);
            if (r) return r;
        }
    }
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(c, &n);
    for (unsigned int i = 0; i < n && i < 120; i++) {
        const char *tn = ivar_getTypeEncoding(ivs[i]);
        if (!tn || tn[0] != '@') continue;
        id val = nil;
        @try { val = object_getIvar(obj, ivs[i]); } @catch (NSException *e) {}
        if (val) {
            id r = APFudaiWalkForClass(val, depth + 1, seen, want);
            if (r) { if (ivs) free(ivs); return r; }
        }
    }
    if (ivs) free(ivs);
    return nil;
}

static void APFudaiCollectClass(id obj, int depth, NSMutableSet *seen, NSString *want, NSMutableArray *out) {
    if (!obj || depth > 10 || !want || !out) return;
    if (out.count >= 12) return;
    Class c = object_getClass(obj);
    if (!c || class_isMetaClass(c)) return;
    NSString *cn = NSStringFromClass(c);
    if (!cn.length) return;
    if ([cn isEqualToString:want]) { if (![out containsObject:obj]) [out addObject:obj]; return; }
    if ([cn hasPrefix:@"NS"] || [cn hasPrefix:@"__"]) return;
    NSNumber *key = @((uintptr_t)obj);
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    if (seen.count > 8000) return;
    if ([obj isKindOfClass:[UIView class]]) {
        for (UIView *sub in [(UIView *)obj subviews]) APFudaiCollectClass(sub, depth + 1, seen, want, out);
    }
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(c, &n);
    for (unsigned int i = 0; i < n && i < 120; i++) {
        const char *tn = ivar_getTypeEncoding(ivs[i]);
        if (!tn || tn[0] != '@') continue;
        id val = nil;
        @try { val = object_getIvar(obj, ivs[i]); } @catch (NSException *e) {}
        if (val) APFudaiCollectClass(val, depth + 1, seen, want, out);
    }
    if (ivs) free(ivs);
}

static void APFudaiCollectPatterns(id obj, int depth, NSMutableSet *seen, NSArray<NSString *> *pats, NSMutableArray *out) {
    if (!obj || depth > 10 || !pats.count || !out) return;
    if (out.count >= 40) return;
    Class c = object_getClass(obj);
    if (!c || class_isMetaClass(c)) return;
    NSString *cn = NSStringFromClass(c);
    if (!cn.length) return;
    for (NSString *p in pats) {
        if ([cn rangeOfString:p].location != NSNotFound) {
            if (![out containsObject:obj]) [out addObject:obj];
            return;
        }
    }
    if ([cn hasPrefix:@"NS"] || [cn hasPrefix:@"__"]) return;
    NSNumber *key = @((uintptr_t)obj);
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    if (seen.count > 8000) return;
    if ([obj isKindOfClass:[UIView class]]) {
        for (UIView *sub in [(UIView *)obj subviews]) APFudaiCollectPatterns(sub, depth + 1, seen, pats, out);
    }
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(c, &n);
    for (unsigned int i = 0; i < n && i < 120; i++) {
        const char *tn = ivar_getTypeEncoding(ivs[i]);
        if (!tn || tn[0] != '@') continue;
        id val = nil;
        @try { val = object_getIvar(obj, ivs[i]); } @catch (NSException *e) {}
        if (val) APFudaiCollectPatterns(val, depth + 1, seen, pats, out);
    }
    if (ivs) free(ivs);
}

static id APFudaiFindInternalRouter(id start) {
    if (gFudaiRouterWeak) return gFudaiRouterWeak;
    if (gRouterTable) {
        for (id r in gRouterTable.allObjects) {
            if (r) { gFudaiRouterWeak = r; return r; }
        }
    }
    NSMutableSet *seen = [NSMutableSet set];
    id r = start ? APFudaiWalkRouter(start, 0, seen) : nil;
    if (!r) r = APFudaiWalkRouter(APTopVC(), 0, seen);
    if (!r) {
        for (UIWindow *w in APAllWindows()) {
            r = APFudaiWalkRouter(w, 0, seen);
            if (r) break;
        }
    }
    if (r) gFudaiRouterWeak = r;
    APLog(@"fudai: router find -> %@ visited=%ld", r ? NSStringFromClass([r class]) : @"nil", (long)seen.count);
    return r;
}

static BOOL APShortTouchClick(UIView *view) {
    Class stCls = NSClassFromString(@"IESLiveConfigurableShortTouchView");
    if (!stCls) return NO;
    UIView *target = nil;
    for (UIView *a = view; a; a = a.superview) {
        if ([a isKindOfClass:stCls]) { target = a; break; }
    }
    if (!target) return NO;
    id del = nil;
    @try { del = [target valueForKey:@"delegate"]; } @catch (NSException *e) {}
    if (!del) return NO;
    SEL sel = NSSelectorFromString(@"clickView:useLynx:");
    if (![del respondsToSelector:sel]) return NO;
    BOOL useLynx = NO;
    @try { useLynx = [[target valueForKey:@"useLynx"] boolValue]; } @catch (NSException *e) {}
    id didLoad = nil, typeV = nil, areaV = nil;
    @try { didLoad = [target valueForKey:@"didLoad"]; } @catch (NSException *e) {}
    @try { typeV = [target valueForKey:@"type"]; } @catch (NSException *e) {}
    @try { areaV = [target valueForKey:@"area"]; } @catch (NSException *e) {}
    APLog(@"shorttouch state: didLoad=%@ type=%@ area=%@ useLynx=%d",
          didLoad ?: @"?", typeV ?: @"?", areaV ?: @"?", useLynx);
    ((void (*)(id, SEL, UIView *, BOOL))objc_msgSend)(del, sel, target, useLynx);
    ((void (*)(id, SEL, UIView *, BOOL))objc_msgSend)(del, sel, target, useLynx);
    APLog(@"shorttouch click x2: del=%@ view=%@ useLynx=%d",
          NSStringFromClass([del class]), NSStringFromClass([target class]), useLynx);
    static NSTimeInterval lastOpen = 0;
    if (CACurrentMediaTime() - lastOpen > 20.0) {
        lastOpen = CACurrentMediaTime();
        id foundRouter = nil;
        @try { foundRouter = [gLotteryFragment valueForKey:@"internalRouter"]; } @catch (NSException *e) {}
        if (!foundRouter) foundRouter = APFudaiFindInternalRouter(del);
        APLog(@"fudai: router for open = %@", foundRouter ? NSStringFromClass([foundRouter class]) : @"nil");
        // 模板里打开时要带 lottery_id / room_id / anchor_id 等参数，缺了会被 handler 丢掉
        NSString *lotteryId = nil, *ridStr = nil, *aidStr = nil;
        @try {
            id area = [target valueForKey:@"area"];
            NSString *desc = [area description];
            NSRange r = [desc rangeOfString:@"lottery_id"];
            if (r.location != NSNotFound) {
                NSUInteger i = r.location + r.length;
                NSUInteger L = desc.length;
                while (i < L) { unichar c = [desc characterAtIndex:i]; if (c >= '0' && c <= '9') break; i++; }
                NSUInteger st = i;
                while (i < L) { unichar c = [desc characterAtIndex:i]; if (c < '0' || c > '9') break; i++; }
                if (i - st >= 5) lotteryId = [desc substringWithRange:NSMakeRange(st, i - st)];
            }
            NSString *drawStr = APDigitsAfter(desc, @"lottery_draw_time");
            NSString *curStr = APDigitsAfter(desc, @"lottery_current_time");
            if (drawStr && curStr) {
                NSTimeInterval draw = [drawStr doubleValue], cur = [curStr doubleValue];
                if (draw > cur) {
                    BOOL newLottery = (!gFudaiDrawId || ![gFudaiDrawId isEqualToString:lotteryId ?: @""]);
                    if (newLottery) {
                        gFudaiDrawId = lotteryId;
                        gFudaiPreWarned = NO;
                        gFudaiEndWarned = NO;
                        gFudaiSecondWarned = NO;
                        gFudaiTenWarned = NO;
                        gFudaiEntryTaps = 0;
                        APFudaiRestoreVolume();
                    }
                    // 同一福袋重复读取时不要再往后延计时
                    if (newLottery || gFudaiDrawAt <= 0) {
                        gFudaiDrawAt = CACurrentMediaTime() + (draw - cur);
                        APLog(@"fudai: draw timer set remain=%.0fs lottery=%@", draw - cur, lotteryId ?: @"?");
                    }
                }
            }
        } @catch (NSException *e) {}
        @try {
            id frag2 = gLotteryFragment;
            id rs = nil;
            @try { if (frag2) rs = [frag2 valueForKey:@"roomService"]; } @catch (NSException *e) {}
            if (!rs && foundRouter) {
                @try { rs = [foundRouter valueForKey:@"roomService"]; } @catch (NSException *e) {}
            }
            @try { ridStr = [[rs valueForKey:@"roomId"] description]; } @catch (NSException *e) {}
            @try { aidStr = [[rs valueForKey:@"anchorId"] description]; } @catch (NSException *e) {}
            if (!ridStr) {
                id rm = [rs valueForKey:@"roomModel"];
                @try { ridStr = [[rm valueForKey:@"roomId"] description]; } @catch (NSException *e) {}
                @try { aidStr = [[rm valueForKey:@"anchorId"] description]; } @catch (NSException *e) {}
            }
            if (!ridStr) {
                @try {
                    id api = [rs valueForKey:@"api"];
                    ridStr = [[api valueForKey:@"roomID"] description];
                } @catch (NSException *e) {}
            }
            if (!aidStr) {
                @try {
                    id rm2 = [rs valueForKey:@"roomModel"];
                    NSString *ds2 = [rm2 description];
                    NSRange r2 = [ds2 rangeOfString:@"owner_user_id:"];
                    if (r2.location != NSNotFound) {
                        NSUInteger i2 = r2.location + r2.length;
                        NSUInteger L2 = ds2.length;
                        while (i2 < L2) { unichar c2 = [ds2 characterAtIndex:i2]; if (c2 >= '0' && c2 <= '9') break; i2++; }
                        NSUInteger st2 = i2;
                        while (i2 < L2) { unichar c2 = [ds2 characterAtIndex:i2]; if (c2 < '0' || c2 > '9') break; i2++; }
                        if (i2 - st2 >= 5) aidStr = [ds2 substringWithRange:NSMakeRange(st2, i2 - st2)];
                    }
                } @catch (NSException *e) {}
            }
        } @catch (NSException *e) {}
        @try {
            id frag3 = gLotteryFragment;
            id rs3 = [frag3 valueForKey:@"roomService"];
            id rm3 = nil;
            @try { rm3 = [rs3 valueForKey:@"roomModel"]; } @catch (NSException *e) {}
            APLog(@"roomService=%@ roomModel=%@", NSStringFromClass([rs3 class]), NSStringFromClass([rm3 class]));
            if (rm3) {
                unsigned int n3 = 0;
                Ivar *ivs3 = class_copyIvarList([rm3 class], &n3);
                NSMutableString *names3 = [NSMutableString string];
                for (unsigned int i3 = 0; i3 < n3 && i3 < 40; i3++) {
                    const char *nm3 = ivar_getName(ivs3[i3]);
                    if (nm3) [names3 appendFormat:@"%s,", nm3];
                }
                if (ivs3) free(ivs3);
                APLog(@"roomModel class=%@ super=%@ ivarNames=[%@]", NSStringFromClass([rm3 class]),
                      NSStringFromClass(class_getSuperclass([rm3 class])),
                      names3.length > 400 ? [names3 substringToIndex:400] : names3);
                id api3 = nil;
                @try { api3 = [rs3 valueForKey:@"api"]; } @catch (NSException *e) {}
                APLog(@"roomService.api=%@", NSStringFromClass([api3 class]));
                if (api3) {
                    for (NSString *k in @[@"roomID", @"roomId", @"anchorID", @"anchorId", @"ownerUserId", @"ownerId"]) {
                        @try {
                            id v = [api3 valueForKey:k];
                            if (v) APLog(@"api.%@=%@", k, v);
                        } @catch (NSException *e) {}
                    }
                }
                @try {
                    id roomDesc = [rm3 description];
                    if (roomDesc) {
                        NSString *ds = [roomDesc isKindOfClass:[NSString class]] ? roomDesc : [roomDesc description];
                        APLog(@"HTSLiveRoom desc=%@", ds.length > 1200 ? [ds substringToIndex:1200] : ds);
                    }
                } @catch (NSException *e) {}
                @try {
                    NSArray *k2 = @[@"anchorId", @"anchorUserId", @"anchorUid", @"ownerUserId", @"ownerId", @"anchorOpenId", @"openId"];
                    for (NSString *k in k2) {
                        SEL sk = NSSelectorFromString(k);
                        if ([rs3 respondsToSelector:sk]) {
                            id v = ((id (*)(id, SEL))objc_msgSend)(rs3, sk);
                            APLog(@"roomService.%@=%@", k, v);
                        }
                    }
                } @catch (NSException *e) {}
            }
        } @catch (NSException *e) {}
        NSString *u = @"sslocal://webcast_lynxview?type=popup&url=https%3A%2F%2Flf-webcast-sourcecdn-tos.bytegecko.com%2Fobj%2Fbyte-gurd-source%2Fwebcast%2Ffalcon%2Fdouyin%2Fmp_live_lynx_lottery%2Flottery_involve%2Findex%2Ftemplate.js&load_taro=0&height_percent=100&width_percent=100&open_animate=0&mask_click_disable=0&lottery_from_source=icon&bdhm_bid=mp_live_lynx&bdhm_pid=lottery_involve&gravity=bottom&rate_height=700";
        NSMutableString *mu = [NSMutableString stringWithString:u];
        if (lotteryId) [mu appendFormat:@"&lottery_id=%@", lotteryId];
        if (ridStr) [mu appendFormat:@"&room_id=%@", ridStr];
        if (aidStr) [mu appendFormat:@"&anchor_id=%@", aidStr];
        [mu appendString:@"&is_new_life_lottery=1&lottery_enter_page=livebroadcasting&lottery_enter_method=click_lottery_short_touch_icon&hasInvolved=0&location_permission=false"];
        APLog(@"lottery_involve url params: lottery=%@ room=%@ anchor=%@", lotteryId ?: @"?", ridStr ?: @"?", aidStr ?: @"?");
        if (ridStr.length) gFudaiRoomId = ridStr;
        if (aidStr.length) gFudaiAnchorId = aidStr;
        NSString *u2 = mu;
        NSURL *url = [NSURL URLWithString:u2];
        id routerLocal = foundRouter;
        dispatch_async(dispatch_get_main_queue(), ^{
            // 先用直播间自己的 schema handler（直播间 URL 只认 IESLiveURLSchemaHandlerImpl）
            id frag = gLotteryFragment;
            id handler = nil;
            @try { handler = [frag valueForKey:@"schemaURLHandler"]; } @catch (NSException *e) {}
            BOOL tried = NO;
            if (handler) {
                SEL os = NSSelectorFromString(@"openURL:fromInside:");
                if ([handler respondsToSelector:os]) {
                    ((void (*)(id, SEL, NSURL *, BOOL))objc_msgSend)(handler, os, url, YES);
                    tried = YES;
                    APLog(@"open via schemaHandler: %@", NSStringFromClass([handler class]));
                }
            }
            {
                id ir = routerLocal;
                if (!ir) { @try { ir = [frag valueForKey:@"internalRouter"]; } @catch (NSException *e) {} }
                SEL irs = NSSelectorFromString(@"openHybridWithScheme:eventParams:");
                if (ir && [ir respondsToSelector:irs]) {
                    ((void (*)(id, SEL, NSString *, id))objc_msgSend)(ir, irs, u2, nil);
                    tried = YES;
                    APLog(@"open via internalRouter: %@", NSStringFromClass([ir class]));
                }
            }
            if (!tried) {
                [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL ok) {
                    APLog(@"open lottery_involve url ok=%d", ok);
                }];
            }
        });
    }
    return YES;
}

static BOOL APTableSelectView(UIView *view) {
    UIView *cur = view;
    UITableViewCell *cell = nil;
    UITableView *tv = nil;
    for (int i = 0; i < 12 && cur; i++) {
        if ([cur isKindOfClass:[UITableViewCell class]]) cell = (UITableViewCell *)cur;
        if ([cur isKindOfClass:[UITableView class]]) { tv = (UITableView *)cur; break; }
        cur = cur.superview;
    }
    if (!cell || !tv) return NO;
    NSIndexPath *ip = [tv indexPathForCell:cell];
    if (!ip) return NO;

    // 优先直接调祖先视图（IESLiveShortTouchActionView）自己的 didSelectRow 实现
    UIView *host = nil;
    BOOL passedTV = NO;
    for (UIView *a = view; a; a = a.superview) {
        if (a == tv) { passedTV = YES; continue; }
        if (passedTV && [a respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) { host = a; break; }
    }
    if (host) {
        [(id)host tableView:tv didSelectRowAtIndexPath:ip];
        APLog(@"table select@host: %@ ip=%@ host=%@", NSStringFromClass([cell class]), ip,
              NSStringFromClass([host class]));
        return YES;
    }

    id del = tv.delegate;
    if ([del respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
        [del tableView:tv didSelectRowAtIndexPath:ip];
        APLog(@"table select: %@ ip=%@ del=%@", NSStringFromClass([cell class]), ip,
              NSStringFromClass([del class]));
        return YES;
    }
    return NO;
}

static BOOL APTapView(UIView *view) {
    if (!view) return NO;
    if (APShortTouchClick(view)) return YES;
    UIView *cur = view;
    for (int i = 0; i < 6 && cur; i++) {
        if ([cur isKindOfClass:[UIControl class]] && cur.isUserInteractionEnabled) {
            [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        cur = cur.superview;
    }
    if ([view respondsToSelector:@selector(accessibilityActivate)]) {
        if ([view accessibilityActivate]) {
            APLog(@"tap acc: %@ ok", NSStringFromClass([view class]));
            return YES;
        }
    }
    if (APTableSelectView(view)) return YES;
    UIWindow *win = view.window ?: APKeyWindow();
    CGPoint wp = CGPointZero;
    UIView *hit = nil;
    if (win) {
        wp = [view convertPoint:CGPointMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds)) toView:win];
        hit = [win hitTest:wp withEvent:nil];
    }
    APLog(@"tap path: view=%@ hit=%@ wp=%@ grs=%lu",
          NSStringFromClass([view class]), hit ? NSStringFromClass([hit class]) : @"nil",
          NSStringFromCGPoint(wp), (unsigned long)view.gestureRecognizers.count);
    return APSynthesizeTap(hit ?: view,
                           hit ? CGPointMake(CGRectGetMidX(hit.bounds), CGRectGetMidY(hit.bounds))
                               : CGPointMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds)));
}

static NSArray<NSString *> *APFudaiJoinKeys(void) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[APU8S(kU8_Join1), APU8S(kU8_Join2), APU8S(kU8_Join3), APU8S(kU8_Join4),
                 APU8S(kU8_Join5), APU8S(kU8_Join6), APU8S(kU8_Join7), APU8S(kU8_Join8),
                 APU8S(kU8_Join9), APU8S(kU8_Join10), APU8S(kU8_Join11), APU8S(kU8_Join12),
                 APU8S(kU8_Join13), APU8S(kU8_Join14), APU8S(kU8_Join15), APU8S(kU8_Join16),
                 APU8S(kU8_Join17), @"去发表评论", @"发表评论", @"去评论"];
    });
    return keys;
}

// 找参与按钮：全部窗口、下半屏、匹配关键词、优先 UIControl、靠近底部
// 无障碍子节点：accessibilityElements 数组 + UIAccessibilityContainer 非正式协议
// （Lynx/H5/WebKit 文本在这些容器里，不在 UILabel 上）
static NSArray *APFudaiA11yChildren(id node) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        if ([node respondsToSelector:@selector(accessibilityElements)]) {
            id arr = [node accessibilityElements];
            if ([arr isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)arr];
        }
        if ([node respondsToSelector:@selector(accessibilityElementCount)] &&
            [node respondsToSelector:@selector(accessibilityElementAtIndex:)]) {
            NSInteger n = (NSInteger)[(id)node accessibilityElementCount];
            if (n > 0 && n < 2000) {
                for (NSInteger i = 0; i < n; i++) {
                    id c = [(id)node accessibilityElementAtIndex:i];
                    if (c) [out addObject:c];
                }
            }
        }
    } @catch (NSException *e) {}
    return out;
}

// 在各窗口的无障碍树里找标签匹配 keys 的元素，返回换算后的可点视图
static UIView *APFudaiFindA11y(NSArray<NSString *> *keys, CGFloat minYRatio) {
    for (UIWindow *win in APAllWindows()) {
        CGFloat minY = win.bounds.size.height * minYRatio;
        __block UIView *hit = nil;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (hit) { *stop = YES; return; }
            NSMutableArray *q = [NSMutableArray arrayWithObject:v];
            NSInteger guard = 0;
            while (q.count && !hit && guard++ < 4000) {
                id node = q.firstObject;
                [q removeObjectAtIndex:0];
                @try {
                    if ([node respondsToSelector:@selector(accessibilityLabel)]) {
                        NSString *label = [node accessibilityLabel];
                        if ([label isKindOfClass:[NSString class]] && APMatchAny(label, keys)) {
                            CGRect fr = CGRectZero;
                            if ([node respondsToSelector:@selector(accessibilityFrame)]) {
                                fr = [(id)node accessibilityFrame];
                            }
                            if (fr.size.width >= 8 && fr.size.height >= 8 && CGRectGetMidY(fr) >= minY) {
                                CGPoint sp = CGPointMake(CGRectGetMidX(fr), CGRectGetMidY(fr));
                                CGPoint local = CGPointMake(sp.x - win.frame.origin.x, sp.y - win.frame.origin.y);
                                UIView *h = [win hitTest:local withEvent:nil];
                                if (h) { hit = h; }
                            }
                        }
                    }
                } @catch (NSException *e) {}
                if (hit) break;
                [q addObjectsFromArray:APFudaiA11yChildren(node)];
            }
        });
        if (hit) return hit;
    }
    return nil;
}

// 无障碍树 dump（用于定位 Lynx/H5 文本）
static void APFudaiDumpA11y(void) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - last < 30.0) return;
    last = now;
    NSMutableString *out = [NSMutableString string];
    for (UIWindow *win in APAllWindows()) {
        [out appendFormat:@"WINDOW %@\n", NSStringFromClass([win class])];
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            NSArray *children = APFudaiA11yChildren(v);
            for (id node in children) {
                @try {
                    if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
                    NSString *lb = [node accessibilityLabel];
                    if (![lb isKindOfClass:[NSString class]] || !lb.length) continue;
                    CGRect fr = CGRectZero;
                    if ([node respondsToSelector:@selector(accessibilityFrame)]) fr = [(id)node accessibilityFrame];
                    [out appendFormat:@"  [%@] %@ %@\n", NSStringFromClass([node class]), NSStringFromCGRect(fr), lb];
                    if (out.length > 200000) { *stop = YES; return; }
                } @catch (NSException *e) {}
            }
        });
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"DYYYAPFix-a11y.txt"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    APLog(@"fudai-a11y dumped len=%ld", (long)out.length);
}

static NSTimeInterval gFudaiDrawAt = 0;   // CACurrentMediaTime 基准的到点时刻
static BOOL gFudaiPreWarned = NO;
static BOOL gFudaiEndWarned = NO;
static BOOL gFudaiSecondWarned = NO;
static BOOL gFudaiTenWarned = NO;
static NSString *gFudaiDrawId = nil;

static NSString *APDigitsAfter(NSString *s, NSString *key) {
    if (!s.length || !key.length) return nil;
    NSRange r = [s rangeOfString:key];
    if (r.location == NSNotFound) return nil;
    NSUInteger i = r.location + r.length, L = s.length;
    while (i < L) { unichar c = [s characterAtIndex:i]; if (c >= '0' && c <= '9') break; i++; }
    NSUInteger st = i;
    while (i < L) { unichar c = [s characterAtIndex:i]; if (c < '0' || c > '9') break; i++; }
    if (i > st) return [s substringWithRange:NSMakeRange(st, i - st)];
    return nil;
}

static BOOL gFudaiVolumeMuted = NO;
static BOOL gFudaiManualMuted = NO;
static NSMutableArray *gMuteTargets = nil;
static NSHashTable *gEngineTable = nil;
static IMP gOrigTTVEAlloc = NULL;
static BOOL gEngineHookTried = NO;

static id APHookTTVEAlloc(id self, SEL _cmd) {
    id obj = gOrigTTVEAlloc ? ((id (*)(id, SEL))gOrigTTVEAlloc)(self, _cmd) : nil;
    if (obj && gEngineTable) [gEngineTable addObject:obj];
    return obj;
}

static IMP gOrigTVESetVol = NULL;
static IMP gOrigTVESetMuted = NULL;
static void APHookTVESetVol(id self, SEL _cmd, double v) {
    if (self && gEngineTable) [gEngineTable addObject:self];
    double vv = gFudaiVolumeMuted ? 0.0 : v;
    if (gOrigTVESetVol) ((void (*)(id, SEL, double))gOrigTVESetVol)(self, _cmd, vv);
}
static void APHookTVESetMuted(id self, SEL _cmd, BOOL m) {
    if (self && gEngineTable) [gEngineTable addObject:self];
    BOOL mm = gFudaiVolumeMuted ? YES : m;
    if (gOrigTVESetMuted) ((void (*)(id, SEL, BOOL))gOrigTVESetMuted)(self, _cmd, mm);
}

static IMP gOrigTVESetUserVol = NULL;
static void APHookTVESetUserVolF(id self, SEL _cmd, float v) {
    if (self && gEngineTable) [gEngineTable addObject:self];
    float vv = gFudaiVolumeMuted ? 0.0f : v;
    if (gOrigTVESetUserVol) ((void (*)(id, SEL, float))gOrigTVESetUserVol)(self, _cmd, vv);
}
static void APHookTVESetUserVolD(id self, SEL _cmd, double v) {
    if (self && gEngineTable) [gEngineTable addObject:self];
    double vv = gFudaiVolumeMuted ? 0.0 : v;
    if (gOrigTVESetUserVol) ((void (*)(id, SEL, double))gOrigTVESetUserVol)(self, _cmd, vv);
}

static IMP gOrigTTAVSetVol = NULL;
static IMP gOrigTTAVSetMuted = NULL;
static void APHookTTAVSetVol(id self, SEL _cmd, float v) {
    if (self && gEngineTable) [gEngineTable addObject:self];
    float vv = gFudaiVolumeMuted ? 0.0f : v;
    if (gOrigTTAVSetVol) ((void (*)(id, SEL, float))gOrigTTAVSetVol)(self, _cmd, vv);
}
static void APHookTTAVSetMuted(id self, SEL _cmd, BOOL m) {
    if (self && gEngineTable) [gEngineTable addObject:self];
    BOOL mm = gFudaiVolumeMuted ? YES : m;
    if (gOrigTTAVSetMuted) ((void (*)(id, SEL, BOOL))gOrigTTAVSetMuted)(self, _cmd, mm);
}

static void APInstallEngineHook(void) {
    if (gEngineHookTried) return;
    gEngineHookTried = YES;
    if (!gEngineTable) gEngineTable = [NSHashTable weakObjectsHashTable];
    Class c = NSClassFromString(@"TTVideoEngine");
    if (!c) { APLog(@"fudai: TTVideoEngine class missing"); return; }
    Class meta = object_getClass((id)c);
    SEL asel = NSSelectorFromString(@"alloc");
    Method own = NULL;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(meta, &n);
    for (unsigned int i = 0; i < n; i++) if (method_getName(ms[i]) == asel) { own = ms[i]; break; }
    if (ms) free(ms);
    if (own) {
        gOrigTTVEAlloc = method_setImplementation(own, (IMP)APHookTTVEAlloc);
    } else {
        Class sup = class_getSuperclass(meta);
        gOrigTTVEAlloc = sup ? class_getMethodImplementation(sup, asel) : NULL;
        if (!class_addMethod(meta, asel, (IMP)APHookTTVEAlloc, "@@:")) {
            APLog(@"fudai: TTVideoEngine alloc swizzle failed");
        }
    }
    APLog(@"fudai: TTVideoEngine alloc hooked=%d", gOrigTTVEAlloc != NULL);
    Method msv = class_getInstanceMethod(c, NSSelectorFromString(@"setVolume:"));
    if (msv) {
        APLog(@"fudai: TTVideoEngine setVolume enc=%s", method_getTypeEncoding(msv));
        gOrigTVESetVol = method_setImplementation(msv, (IMP)APHookTVESetVol);
    }
    Method msm = class_getInstanceMethod(c, NSSelectorFromString(@"setMuted:"));
    if (msm) {
        APLog(@"fudai: TTVideoEngine setMuted enc=%s", method_getTypeEncoding(msm));
        gOrigTVESetMuted = method_setImplementation(msm, (IMP)APHookTVESetMuted);
    }
    Method msu = class_getInstanceMethod(c, NSSelectorFromString(@"setUserSetVolume:"));
    if (msu) {
        const char *enc = method_getTypeEncoding(msu);
        APLog(@"fudai: TTVideoEngine setUserSetVolume enc=%s", enc);
        if (enc && strstr(enc, "d")) gOrigTVESetUserVol = method_setImplementation(msu, (IMP)APHookTVESetUserVolD);
        else gOrigTVESetUserVol = method_setImplementation(msu, (IMP)APHookTVESetUserVolF);
    }
    Class tap = NSClassFromString(@"TTAVPlayer");
    if (tap) {
        Method tsv = class_getInstanceMethod(tap, NSSelectorFromString(@"setVolume:"));
        if (tsv) {
            APLog(@"fudai: TTAVPlayer setVolume enc=%s", method_getTypeEncoding(tsv));
            gOrigTTAVSetVol = method_setImplementation(tsv, (IMP)APHookTTAVSetVol);
        }
        Method tsm = class_getInstanceMethod(tap, NSSelectorFromString(@"setMuted:"));
        if (tsm) {
            APLog(@"fudai: TTAVPlayer setMuted enc=%s", method_getTypeEncoding(tsm));
            gOrigTTAVSetMuted = method_setImplementation(tsm, (IMP)APHookTTAVSetMuted);
        }
    }
    unsigned int mn = 0;
    Method *ms2 = class_copyMethodList(c, &mn);
    NSMutableArray<NSString *> *vols = [NSMutableArray array];
    for (unsigned int i = 0; i < mn; i++) {
        NSString *sn = NSStringFromSelector(method_getName(ms2[i]));
        if ([sn rangeOfString:@"olume"].location != NSNotFound ||
            [sn rangeOfString:@"ute"].location != NSNotFound) [vols addObject:sn];
    }
    if (ms2) free(ms2);
    APLog(@"fudai: TTVideoEngine vol methods=[%@]", [vols componentsJoinedByString:@","]);
    if (!gRouterTable) gRouterTable = [NSHashTable weakObjectsHashTable];
    Class rc = NSClassFromString(@"IESLiveInternalRouterImpl");
    if (rc) {
        Class rmeta = object_getClass((id)rc);
        SEL rasel = NSSelectorFromString(@"alloc");
        Method rown = NULL;
        unsigned int rn = 0;
        Method *rms = class_copyMethodList(rmeta, &rn);
        for (unsigned int i = 0; i < rn; i++) if (method_getName(rms[i]) == rasel) { rown = rms[i]; break; }
        if (rms) free(rms);
        if (rown) {
            gOrigRouterAlloc = method_setImplementation(rown, (IMP)APHookRouterAlloc);
        } else {
            Class rsup = class_getSuperclass(rmeta);
            gOrigRouterAlloc = rsup ? class_getMethodImplementation(rsup, rasel) : NULL;
            class_addMethod(rmeta, rasel, (IMP)APHookRouterAlloc, "@@:");
        }
        APLog(@"fudai: router alloc hooked=%d", gOrigRouterAlloc != NULL);
    }
}

static uintptr_t gHeapSortClasses[300000];
static int gHeapClassCount = 0;
static vm_address_t gHeapFound[512];
static int gHeapFoundCount = 0;

static int APClassPtrCmp(const void *a, const void *b) {
    uintptr_t x = *(const uintptr_t *)a, y = *(const uintptr_t *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}
static int APClassContains(uintptr_t isa) {
    int lo = 0, hi = gHeapClassCount - 1;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        uintptr_t v = gHeapSortClasses[mid];
        if (v == isa) return 1;
        if (v < isa) lo = mid + 1; else hi = mid - 1;
    }
    return 0;
}
static void APZoneEnum(task_t task, void *context, unsigned type, vm_range_t *ranges, unsigned count) {
    for (unsigned i = 0; i < count; i++) {
        vm_address_t addr = ranges[i].address;
        if (ranges[i].size < 16) continue;
        uintptr_t isa = *(uintptr_t *)addr;
        if (isa < 0x100000) continue;
        if (!APClassContains(isa)) continue;
        Class c = (__bridge Class)(void *)isa;
        if (class_isMetaClass(c)) continue;
        const char *nm = class_getName(c);
        if (!nm) continue;
        if (!(strstr(nm, "Player") || strstr(nm, "TTVideoEngine") || strstr(nm, "Audio") || strstr(nm, "Stream"))) continue;
        if (gHeapFoundCount < 512) gHeapFound[gHeapFoundCount++] = addr;
    }
}
static NSArray *APHeapScanPlayers(void) {
    NSMutableArray *found = [NSMutableArray array];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0 || n > 300000) return found;
    __unsafe_unretained Class *cls = (__unsafe_unretained Class *)malloc(sizeof(Class) * (size_t)n);
    if (!cls) return found;
    int got = objc_getClassList(cls, n);
    for (int i = 0; i < got; i++) gHeapSortClasses[i] = (uintptr_t)cls[i];
    gHeapClassCount = got;
    qsort(gHeapSortClasses, (size_t)got, sizeof(uintptr_t), APClassPtrCmp);
    free(cls);
    gHeapFoundCount = 0;
    vm_address_t *zones = NULL;
    unsigned zc = 0;
    malloc_get_all_zones(mach_task_self(), NULL, &zones, &zc);
    for (unsigned i = 0; i < zc; i++) {
        malloc_zone_t *z = (malloc_zone_t *)zones[i];
        if (!z || !z->introspect || !z->introspect->enumerator) continue;
        z->introspect->enumerator(mach_task_self(), NULL, MALLOC_PTR_IN_USE_RANGE_TYPE, (vm_address_t)z, NULL, APZoneEnum);
    }
    for (int i = 0; i < gHeapFoundCount; i++) {
        id o = (__bridge id)(void *)gHeapFound[i];
        [found addObject:o];
    }
    return found;
}

static OSStatus (*gOrigAURender)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *) = NULL;
static OSStatus APFudaiAURender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *ioData) {
    APFudaiMarkActive(unit);
    OSStatus st = gOrigAURender ? gOrigAURender(unit, flags, ts, bus, frames, ioData) : -1;
    static NSTimeInterval lastAULog = 0;
    if (CACurrentMediaTime() - lastAULog > 2.0) {
        lastAULog = CACurrentMediaTime();
        APLog(@"fudai: AU render call muted=%d frames=%u bufs=%u", gFudaiVolumeMuted, frames, ioData ? ioData->mNumberBuffers : 0);
    }
    if (gFudaiVolumeMuted && ioData) {
        for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
            AudioBuffer *b = &ioData->mBuffers[i];
            if (b->mData && b->mDataByteSize) memset(b->mData, 0, b->mDataByteSize);
        }
    }
    return st;
}
static OSStatus (*gOrigAQEnqueue)(AudioQueueRef, AudioQueueBufferRef, UInt32, const AudioStreamPacketDescription *) = NULL;
static OSStatus APFudaiAQEnqueue(AudioQueueRef aq, AudioQueueBufferRef buf, UInt32 nd, const AudioStreamPacketDescription *pd) {
    if (gFudaiVolumeMuted && buf && buf->mAudioData && buf->mAudioDataByteSize)
        memset(buf->mAudioData, 0, buf->mAudioDataByteSize);
    return gOrigAQEnqueue ? gOrigAQEnqueue(aq, buf, nd, pd) : -1;
}
typedef struct { AudioUnit unit; AURenderCallback proc; void *refCon; } APRendEntry;
static APRendEntry gRendEntries[32];
static int gRendCount = 0;
static OSStatus (*gOrigAUSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32) = NULL;

static APRendEntry *APFindRend(AudioUnit u) {
    for (int i = 0; i < gRendCount; i++) if (gRendEntries[i].unit == u) return &gRendEntries[i];
    return NULL;
}
static OSStatus APFudaiRenderCallback(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                                      const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                                      UInt32 inNumberFrames, AudioBufferList *ioData) {
    APFudaiMarkActive((AudioUnit)inRefCon);
    APRendEntry *e = APFindRend((AudioUnit)inRefCon);
    if (!e || !e->proc) return -1;
    OSStatus st = e->proc(e->refCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    UInt64 zeroed = 0;
    if (gFudaiVolumeMuted && ioData) {
        for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
            AudioBuffer *b = &ioData->mBuffers[i];
            if (b->mData && b->mDataByteSize) {
                memset(b->mData, 0, b->mDataByteSize);
                zeroed += b->mDataByteSize;
            }
        }
    }
    static NSTimeInterval lastCbLog = 0;
    if (CACurrentMediaTime() - lastCbLog > 2.0) {
        lastCbLog = CACurrentMediaTime();
        APLog(@"fudai: AU cb muted=%d frames=%u bufs=%u zeroed=%llu bus=%u data=%d",
              gFudaiVolumeMuted, inNumberFrames, ioData ? ioData->mNumberBuffers : 0,
              zeroed, inBusNumber, ioData && ioData->mNumberBuffers ? (ioData->mBuffers[0].mData != NULL) : 0);
    }
    return st;
}
static OSStatus APFudaiAUSetProperty(AudioUnit unit, AudioUnitPropertyID pid, AudioUnitScope scope,
                                     AudioUnitElement el, const void *data, UInt32 size) {
    APFudaiRegisterUnit(unit);
    if (pid == kAudioUnitProperty_SetRenderCallback && data && size >= sizeof(AURenderCallbackStruct)) {
        const AURenderCallbackStruct *cbs = (const AURenderCallbackStruct *)data;
        APRendEntry *e = APFindRend(unit);
        if (!e) { if (gRendCount >= 32) return gOrigAUSetProperty(unit, pid, scope, el, data, size); e = &gRendEntries[gRendCount++]; }
        e->unit = unit; e->proc = cbs->inputProc; e->refCon = cbs->inputProcRefCon;
        AURenderCallbackStruct nc = *cbs;
        nc.inputProc = APFudaiRenderCallback;
        nc.inputProcRefCon = (void *)unit;
        APLog(@"fudai: AU render callback hooked unit=%p", unit);
        if (gFudaiVolumeMuted) {
            AudioUnit uu = unit;
            dispatch_async(dispatch_get_main_queue(), ^{
                {
                    OSStatus sr = AudioOutputUnitStop(uu);
                    APLog(@"fudai: callback-reinit AU stop unit=%p rc=%d", uu, (int)sr);
                }
                AVAudioSession *sess = [AVAudioSession sharedInstance];
                NSError *se = nil;
                BOOL ok = [sess setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&se];
                APLog(@"fudai: callback-reinit deactivate ok=%d err=%@", ok, se);
            });
        }
        return gOrigAUSetProperty(unit, pid, scope, el, &nc, sizeof(nc));
    }
    return gOrigAUSetProperty(unit, pid, scope, el, data, size);
}

// v3.83: App 级音频输出闸门（只操作本进程的 AudioUnit，不碰系统音量/其它 App）
static AudioUnit gAUUnits[64];
static unsigned char gAURunning[64];
static NSTimeInterval gAULastActive[64];
static int gAUUnitCount = 0;
static OSStatus (*gOrigAudioComponentInstanceNew)(AudioComponent, AudioComponentInstance *) = NULL;
static OSStatus (*gOrigAudioOutputUnitStart)(AudioUnit) = NULL;
static OSStatus (*gOrigAudioOutputUnitStop)(AudioUnit) = NULL;
static OSStatus (*gOrigAudioComponentInstanceDispose)(AudioComponentInstance) = NULL;

static void APFudaiRegisterUnit(AudioUnit u) {
    if (!u) return;
    for (int i = 0; i < gAUUnitCount; i++) if (gAUUnits[i] == u) return;
    if (gAUUnitCount < 64) gAUUnits[gAUUnitCount++] = u;
}
static OSStatus APFudaiAUInstanceNew(AudioComponent comp, AudioComponentInstance *out) {
    OSStatus st = gOrigAudioComponentInstanceNew ? gOrigAudioComponentInstanceNew(comp, out) : -1;
    if (st == noErr && out && *out) APFudaiRegisterUnit((AudioUnit)*out);
    return st;
}
static OSStatus APFudaiAUStart(AudioUnit u) {
    APFudaiRegisterUnit(u);
    APFudaiMarkActive(u);
    if (gFudaiVolumeMuted) {
        APLog(@"fudai: audio start blocked (app muted) unit=%p", u);
        return noErr;
    }
    return gOrigAudioOutputUnitStart ? gOrigAudioOutputUnitStart(u) : -1;
}
static OSStatus APFudaiAUStop(AudioUnit u) {
    APFudaiRegisterUnit(u);
    return gOrigAudioOutputUnitStop ? gOrigAudioOutputUnitStop(u) : -1;
}
static void APFudaiUnregisterUnit(AudioUnit u) {
    if (!u) return;
    for (int i = 0; i < gAUUnitCount; i++) {
        if (gAUUnits[i] != u) continue;
        gAUUnits[i] = gAUUnits[gAUUnitCount - 1];
        gAURunning[i] = gAURunning[gAUUnitCount - 1];
        gAULastActive[i] = gAULastActive[gAUUnitCount - 1];
        gAURunning[gAUUnitCount - 1] = 0;
        gAULastActive[gAUUnitCount - 1] = 0;
        gAUUnitCount--;
        i--;
    }
    for (int i = 0; i < gRendCount; i++) {
        if (gRendEntries[i].unit == u) { gRendEntries[i].unit = NULL; gRendEntries[i].proc = NULL; gRendEntries[i].refCon = NULL; }
    }
}
static OSStatus APFudaiAUDispose(AudioComponentInstance inst) {
    APFudaiUnregisterUnit((AudioUnit)inst);
    return gOrigAudioComponentInstanceDispose ? gOrigAudioComponentInstanceDispose(inst) : -1;
}
static void APFudaiMarkActive(AudioUnit u) {
    if (!u) return;
    NSTimeInterval t = CACurrentMediaTime();
    for (int i = 0; i < gAUUnitCount; i++) if (gAUUnits[i] == u) { gAULastActive[i] = t; return; }
}
static void APFudaiStopAllUnits(void) {
    for (int i = 0; i < gRendCount; i++) if (gRendEntries[i].unit) APFudaiRegisterUnit(gRendEntries[i].unit);
    NSTimeInterval now = CACurrentMediaTime();
    for (int i = 0; i < gAUUnitCount; i++) {
        BOOL active = gAURunning[i] || (now - gAULastActive[i] < 3.0);
        if (!active) { APLog(@"fudai: AU stop skip %d (idle) unit=%p", i, gAUUnits[i]); continue; }
        OSStatus st = APFudaiAUStop(gAUUnits[i]);
        gAURunning[i] = (st == noErr) ? 1 : 0;
        APLog(@"fudai: AU stop %d unit=%p rc=%d", i, gAUUnits[i], (int)st);
    }
}

// v3.86: 本 App 的音频会话闸门（只作用于抖音进程，不影响其它 App）
static IMP gOrigSessSetActive2 = NULL;
static IMP gOrigSessSetActive1 = NULL;
static OSStatus (*gOrigAudioSessionSetActive)(Boolean) = NULL;
static OSStatus (*gOrigAudioSessionSetActiveWF)(Boolean, UInt32) = NULL;

static BOOL APFudaiSessSetActive2(id self, SEL _cmd, BOOL active, NSUInteger opts, NSError **err) {
    if (gFudaiVolumeMuted && active) {
        if (err) *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:-50 userInfo:nil];
        APLog(@"fudai: AVAudioSession activate denied (err)");
        return NO;
    }
    return gOrigSessSetActive2 ? ((BOOL (*)(id, SEL, BOOL, NSUInteger, NSError **))gOrigSessSetActive2)(self, _cmd, active, opts, err) : NO;
}
static BOOL APFudaiSessSetActive1(id self, SEL _cmd, BOOL active, NSError **err) {
    if (gFudaiVolumeMuted && active) {
        if (err) *err = [NSError errorWithDomain:NSOSStatusErrorDomain code:-50 userInfo:nil];
        APLog(@"fudai: AVAudioSession activate denied (1)");
        return NO;
    }
    return gOrigSessSetActive1 ? ((BOOL (*)(id, SEL, BOOL, NSError **))gOrigSessSetActive1)(self, _cmd, active, err) : NO;
}
static OSStatus APFudaiAudioSessionSetActiveC(Boolean active) {
    if (gFudaiVolumeMuted && active) {
        APLog(@"fudai: AudioSessionSetActive denied");
        return -50;
    }
    return gOrigAudioSessionSetActive ? gOrigAudioSessionSetActive(active) : noErr;
}
static OSStatus APFudaiAudioSessionSetActiveWFC(Boolean active, UInt32 flags) {
    if (gFudaiVolumeMuted && active) {
        APLog(@"fudai: AudioSessionSetActiveWithFlags denied");
        return -50;
    }
    return gOrigAudioSessionSetActiveWF ? gOrigAudioSessionSetActiveWF(active, flags) : noErr;
}
static void APFudaiInstallSessionHooks(void) {
    static BOOL sdone = NO;
    if (sdone) return;
    sdone = YES;
    Class sc = NSClassFromString(@"AVAudioSession");
    if (!sc) { APLog(@"fudai: AVAudioSession class missing"); return; }
    Method m2 = class_getInstanceMethod(sc, NSSelectorFromString(@"setActive:withOptions:error:"));
    if (m2) gOrigSessSetActive2 = method_setImplementation(m2, (IMP)APFudaiSessSetActive2);
    Method m1 = class_getInstanceMethod(sc, NSSelectorFromString(@"setActive:error:"));
    if (m1) gOrigSessSetActive1 = method_setImplementation(m1, (IMP)APFudaiSessSetActive1);
    APLog(@"fudai: session hooks m2=%d m1=%d", gOrigSessSetActive2 != NULL, gOrigSessSetActive1 != NULL);
}

static NSHashTable *gAVPlayerTable = nil;
static IMP gOrigAVPAlloc = NULL;
static id APHookAVPAlloc(id self, SEL _cmd) {
    id obj = gOrigAVPAlloc ? ((id (*)(id, SEL))gOrigAVPAlloc)(self, _cmd) : nil;
    if (obj && gAVPlayerTable) [gAVPlayerTable addObject:obj];
    return obj;
}
static void APFudaiInstallAVPlayerHook(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    if (!gAVPlayerTable) gAVPlayerTable = [NSHashTable weakObjectsHashTable];
    Class c = NSClassFromString(@"AVPlayer");
    if (!c) { APLog(@"fudai: AVPlayer class missing"); return; }
    Class meta = object_getClass((id)c);
    SEL asel = NSSelectorFromString(@"alloc");
    Method own = NULL;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(meta, &n);
    for (unsigned int i = 0; i < n; i++) if (method_getName(ms[i]) == asel) { own = ms[i]; break; }
    if (ms) free(ms);
    if (own) gOrigAVPAlloc = method_setImplementation(own, (IMP)APHookAVPAlloc);
    else {
        Class sup = class_getSuperclass(meta);
        gOrigAVPAlloc = sup ? class_getMethodImplementation(sup, asel) : NULL;
        if (!class_addMethod(meta, asel, (IMP)APHookAVPAlloc, "@@:")) APLog(@"fudai: AVPlayer alloc swizzle failed");
    }
    APLog(@"fudai: AVPlayer alloc hooked=%d", gOrigAVPAlloc != NULL);
}

static struct rebinding gAudioRebinds[14];
static void *gReboundImgs[512];
static int gReboundImgCount = 0;

static BOOL APFudaiImgSeen(void *h) {
    for (int i = 0; i < gReboundImgCount; i++) if (gReboundImgs[i] == h) return YES;
    return NO;
}
static int APFudaiIsAppImage(const char *nm) {
    if (!nm) return 0;
    return (strstr(nm, "/Bundle/Application/") || strstr(nm, "Aweme.app")) ? 1 : 0;
}
// 抖音在进直播间后会 dlopen byteaudio / TTVideoEngine 等框架；新镜像的 GOT 没被首次 rebind 覆盖，
// 每 0.5s 检查一次，把新出现的抖音自带镜像单独 rebind 一遍
static void APFudaiRebindNewImages(void) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!APFudaiIsAppImage(nm)) continue;
        void *h = (void *)_dyld_get_image_header(i);
        if (!h || APFudaiImgSeen(h)) continue;
        if (gReboundImgCount >= 512) return;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        int rc = rebind_symbols_image(h, slide, gAudioRebinds, 14);
        gReboundImgs[gReboundImgCount++] = h;
        APLog(@"fudai: rebind new image rc=%d %s", rc, nm);
    }
}

static NSHashTable *gAudioEngineTable = nil;
static NSMapTable *gAudioEngineVolMap = nil;
static IMP gOrigAudioEngineAlloc = NULL;
static id APFudaiAudioEngineAlloc(id self, SEL _cmd) {
    id obj = gOrigAudioEngineAlloc ? ((id (*)(id, SEL))gOrigAudioEngineAlloc)(self, _cmd) : nil;
    if (obj && gAudioEngineTable) [gAudioEngineTable addObject:obj];
    return obj;
}
static void APFudaiInstallAudioEngineHook(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    gAudioEngineTable = [NSHashTable weakObjectsHashTable];
    gAudioEngineVolMap = [NSMapTable weakToStrongObjectsMapTable];
    Class c = NSClassFromString(@"AVAudioEngine");
    if (!c) { APLog(@"fudai: AVAudioEngine class missing"); return; }
    Class meta = object_getClass((id)c);
    SEL asel = NSSelectorFromString(@"alloc");
    Method own = NULL; unsigned int n = 0;
    Method *ms = class_copyMethodList(meta, &n);
    for (unsigned int i = 0; i < n; i++) if (method_getName(ms[i]) == asel) { own = ms[i]; break; }
    if (ms) free(ms);
    if (own) gOrigAudioEngineAlloc = method_setImplementation(own, (IMP)APFudaiAudioEngineAlloc);
    else {
        Class sup = class_getSuperclass(meta);
        gOrigAudioEngineAlloc = sup ? class_getMethodImplementation(sup, asel) : NULL;
        if (gOrigAudioEngineAlloc) class_addMethod(meta, asel, (IMP)APFudaiAudioEngineAlloc, "@@:");
    }
    APLog(@"fudai: AVAudioEngine alloc hooked=%d", gOrigAudioEngineAlloc != NULL);
}

// v4.00: 补齐 AudioQueue 输出链路（新输出队列/启动/停止/带参数入队）
static OSStatus (*gOrigAQEnqueueWP)(AudioQueueRef, AudioQueueBufferRef, UInt32, const AudioStreamPacketDescription *, UInt32, UInt32, UInt32, const AudioQueueParameterEvent *, const AudioTimeStamp *, AudioTimeStamp *) = NULL;
static OSStatus APFudaiAQEnqueueWP(AudioQueueRef aq, AudioQueueBufferRef buf, UInt32 nd, const AudioStreamPacketDescription *pd,
                                   UInt32 tStart, UInt32 tEnd, UInt32 nParam, const AudioQueueParameterEvent *params,
                                   const AudioTimeStamp *startT, AudioTimeStamp *outT) {
    if (gFudaiVolumeMuted && buf && buf->mAudioData && buf->mAudioDataByteSize) memset(buf->mAudioData, 0, buf->mAudioDataByteSize);
    static NSTimeInterval lastL = 0;
    if (CACurrentMediaTime() - lastL > 1.0) {
        lastL = CACurrentMediaTime();
        APLog(@"fudai: AQ enqueueWP muted=%d", (int)gFudaiVolumeMuted);
    }
    return gOrigAQEnqueueWP ? gOrigAQEnqueueWP(aq, buf, nd, pd, tStart, tEnd, nParam, params, startT, outT) : -1;
}
static OSStatus (*gOrigAQStart)(AudioQueueRef, const AudioTimeStamp *) = NULL;
static OSStatus APFudaiAQStart(AudioQueueRef aq, const AudioTimeStamp *ts) {
    static NSTimeInterval lastL = 0;
    if (CACurrentMediaTime() - lastL > 1.0) {
        lastL = CACurrentMediaTime();
        APLog(@"fudai: AQ start muted=%d", (int)gFudaiVolumeMuted);
    }
    if (gFudaiVolumeMuted) return noErr;
    return gOrigAQStart ? gOrigAQStart(aq, ts) : -1;
}
static OSStatus (*gOrigAQStop)(AudioQueueRef, Boolean) = NULL;
static OSStatus APFudaiAQStop(AudioQueueRef aq, Boolean imm) {
    static NSTimeInterval lastL = 0;
    if (CACurrentMediaTime() - lastL > 1.0) {
        lastL = CACurrentMediaTime();
        APLog(@"fudai: AQ stop muted=%d", (int)gFudaiVolumeMuted);
    }
    return gOrigAQStop ? gOrigAQStop(aq, imm) : -1;
}
static OSStatus (*gOrigAQNewOutput)(const AudioStreamBasicDescription *, AudioQueueOutputCallback, void *, CFRunLoopRef, CFStringRef, UInt32, AudioQueueRef *) = NULL;
static OSStatus APFudaiAQNewOutput(const AudioStreamBasicDescription *fmt, AudioQueueOutputCallback cb, void *ud,
                                   CFRunLoopRef rl, CFStringRef mode, UInt32 flags, AudioQueueRef *outAQ) {
    OSStatus st = gOrigAQNewOutput ? gOrigAQNewOutput(fmt, cb, ud, rl, mode, flags, outAQ) : -1;
    APLog(@"fudai: AQ newOutput st=%d muted=%d", (int)st, (int)gFudaiVolumeMuted);
    return st;
}

// v4.01: 拦截 AudioUnitInitialize —— 静音期间拒绝重新初始化，让引擎无法重启音频
static OSStatus (*gOrigAUInit)(AudioUnit) = NULL;
static OSStatus APFudaiAUInit(AudioUnit u) {
    static NSTimeInterval lastL = 0;
    if (CACurrentMediaTime() - lastL > 1.0) {
        lastL = CACurrentMediaTime();
        APLog(@"fudai: AU init muted=%d unit=%p", (int)gFudaiVolumeMuted, u);
    }
    if (gFudaiVolumeMuted) return -4;
    return gOrigAUInit ? gOrigAUInit(u) : -1;
}

// v4.07: 探测抖音自带「开启抖音时默认静音」的实现（类名 + NSUserDefaults 写入）
static void APFudaiDumpMuteClassNames(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    int n = objc_getClassList(NULL, 0);
    if (n <= 0 || n > 400000) return;
    __unsafe_unretained Class *list = (__unsafe_unretained Class *)malloc(sizeof(Class) * (size_t)n);
    if (!list) return;
    int got = objc_getClassList(list, n);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (int i = 0; i < got && names.count < 200; i++) {
        const char *nm = class_getName(list[i]);
        if (!nm) continue;
        if (strstr(nm, "Mute") || strstr(nm, "mute") || strstr(nm, "Silent") || strstr(nm, "silent")) {
            [names addObject:[NSString stringWithUTF8String:nm]];
        }
    }
    free(list);
    NSString *joined = [names componentsJoinedByString:@","];
    if (joined.length > 1800) joined = [joined substringToIndex:1800];
    APLog(@"fudai: mute classes(%ld)=%@", (long)names.count, joined);
}

static void APFudaiDumpEncodingsForClass(NSString *clsName, NSArray<NSString *> *sels) {
    Class c = NSClassFromString(clsName);
    if (!c) { APLog(@"fudai: enc class %@ missing", clsName); return; }
    for (NSString *sn in sels) {
        Method m = class_getInstanceMethod(c, NSSelectorFromString(sn));
        if (m) APLog(@"fudai: enc %@ -%@ = %s", clsName, sn, method_getTypeEncoding(m));
        else APLog(@"fudai: enc %@ -%@ NOT FOUND", clsName, sn);
    }
}
static void APFudaiDumpMethodNames(Class c, NSString *tag) {
    if (!c) return;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    NSMutableArray<NSString *> *arr = [NSMutableArray array];
    for (unsigned int i = 0; i < n && i < 100; i++) [arr addObject:NSStringFromSelector(method_getName(ms[i]))];
    if (ms) free(ms);
    NSString *j = [arr componentsJoinedByString:@","];
    if (j.length > 1400) j = [j substringToIndex:1400];
    APLog(@"fudai: %@ -%@ -> [%@]", tag, NSStringFromClass(c), j);
    unsigned int cn = 0;
    Method *cms = class_copyMethodList(object_getClass((id)c), &cn);
    NSMutableArray<NSString *> *carr = [NSMutableArray array];
    for (unsigned int i = 0; i < cn && i < 60; i++) [carr addObject:NSStringFromSelector(method_getName(cms[i]))];
    if (cms) free(cms);
    NSString *cj = [carr componentsJoinedByString:@","];
    if (cj.length > 800) cj = [cj substringToIndex:800];
    APLog(@"fudai: %@ +%@ -> [%@]", tag, NSStringFromClass(c), cj);
}
static IMP gOrigAFDExec = NULL;
static void APHookAFDExec(id self, SEL _cmd) {
    APLog(@"fudai: AFDMuteHideSysVolumeBootTask +execute CALLED");
    if (gOrigAFDExec) ((void (*)(id, SEL))gOrigAFDExec)(self, _cmd);
}
static void APFudaiDumpSettingVCs(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    NSArray<NSString *> *names = @[@"AWEVideoPlaySettingViewController", @"AWEVideoPlaySetViewController", @"AWEVideoPlaySettingsManager", @"AWEVideoSettingManager"];
    for (NSString *n in names) {
        Class c = NSClassFromString(n);
        if (c) APFudaiDumpMethodNames(c, @"play-setting");
    }
    Class afd = NSClassFromString(@"AFDMuteHideSysVolumeBootTask");
    if (afd) {
        Method m = class_getClassMethod(afd, NSSelectorFromString(@"execute"));
        if (m) gOrigAFDExec = method_setImplementation(m, (IMP)APHookAFDExec);
        APLog(@"fudai: AFD execute hooked=%d", gOrigAFDExec != NULL);
    }
    {
        int n = objc_getClassList(NULL, 0);
        if (n > 0 && n <= 400000) {
            __unsafe_unretained Class *list = (__unsafe_unretained Class *)malloc(sizeof(Class) * (size_t)n);
            if (list) {
                int got = objc_getClassList(list, n);
                int dumped = 0;
                for (int i = 0; i < got && dumped < 8; i++) {
                    const char *nm = class_getName(list[i]);
                    if (!nm) continue;
                    if ((strstr(nm, "PlaySetting") || strstr(nm, "VideoSetting")) && !strstr(nm, "ViewController")) {
                        APFudaiDumpMethodNames(list[i], @"play-setting-cls");
                        dumped++;
                    }
                }
                free(list);
                APLog(@"fudai: play-setting-cls dumped=%d", dumped);
            }
        }
    }
    Class fp = NSClassFromString(@"AWEFeedMuteFunctionStatusProvider");
    if (fp) {
        SEL s2 = NSSelectorFromString(@"muteFunctionStatus");
        if ([(id)fp respondsToSelector:s2]) {
            id r = ((id (*)(id, SEL))objc_msgSend)((id)fp, s2);
            APLog(@"fudai: muteFunctionStatus=%@", r);
        }
    }
}

static void APFudaiDumpMuteImplMethods(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    int n = objc_getClassList(NULL, 0);
    if (n <= 0 || n > 400000) return;
    __unsafe_unretained Class *list = (__unsafe_unretained Class *)malloc(sizeof(Class) * (size_t)n);
    if (!list) return;
    int got = objc_getClassList(list, n);
    int dumped = 0;
    for (int i = 0; i < got && dumped < 12; i++) {
        const char *nm = class_getName(list[i]);
        if (!nm) continue;
        BOOL hasMute = (strstr(nm, "Mute") || strstr(nm, "mute"));
        if (!hasMute) continue;
        BOOL rel = (strstr(nm, "Play") || strstr(nm, "Video") || strstr(nm, "Feed") || strstr(nm, "Volume") || strstr(nm, "Setting"));
        if (!rel) continue;
        APFudaiDumpMethodNames(list[i], @"mute-impl");
        dumped++;
    }
    free(list);
    APLog(@"fudai: mute-impl dumped=%d", dumped);
}

static NSTimeInterval gLogDefaultsUntil = 0;
static IMP gOrigUDSsetBool = NULL;
static IMP gOrigUDSsetObj = NULL;
static BOOL APFudaiInterestKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || !key.length) return NO;
    NSString *l = key.lowercaseString;
    return [l rangeOfString:@"mute"].location != NSNotFound || [l rangeOfString:@"silent"].location != NSNotFound ||
           [l rangeOfString:@"volume"].location != NSNotFound || [l containsString:@"play_setting"] ||
           [l containsString:@"play_setting"];
}
static void APHookUDSsetBool(id self, SEL _cmd, BOOL v, id key) {
    if (APFudaiInterestKey(key) || CACurrentMediaTime() < gLogDefaultsUntil) APLog(@"fudai: defaults setBool %@=%d", key, (int)v);
    if (gOrigUDSsetBool) ((void (*)(id, SEL, BOOL, id))gOrigUDSsetBool)(self, _cmd, v, key);
}
static void APHookUDSsetObj(id self, SEL _cmd, id val, id key) {
    if (APFudaiInterestKey(key) || CACurrentMediaTime() < gLogDefaultsUntil) APLog(@"fudai: defaults setObject %@=%@", key, val);
    if (gOrigUDSsetObj) ((void (*)(id, SEL, id, id))gOrigUDSsetObj)(self, _cmd, val, key);
}
static void APFudaiInstallDefaultsHooks(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    Class c = NSClassFromString(@"NSUserDefaults");
    Method m = class_getInstanceMethod(c, NSSelectorFromString(@"setBool:forKey:"));
    if (m) gOrigUDSsetBool = method_setImplementation(m, (IMP)APHookUDSsetBool);
    Method m2 = class_getInstanceMethod(c, NSSelectorFromString(@"setObject:forKey:"));
    if (m2) gOrigUDSsetObj = method_setImplementation(m2, (IMP)APHookUDSsetObj);
    APLog(@"fudai: defaults hooks bool=%d obj=%d", gOrigUDSsetBool != NULL, gOrigUDSsetObj != NULL);
}

static void APFudaiInstallAudioHooks(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    struct rebinding rb[14] = {
        {"AudioUnitRender", (void *)APFudaiAURender, (void **)&gOrigAURender},
        {"AudioQueueEnqueueBuffer", (void *)APFudaiAQEnqueue, (void **)&gOrigAQEnqueue},
        {"AudioUnitSetProperty", (void *)APFudaiAUSetProperty, (void **)&gOrigAUSetProperty},
        {"AudioComponentInstanceNew", (void *)APFudaiAUInstanceNew, (void **)&gOrigAudioComponentInstanceNew},
        {"AudioOutputUnitStart", (void *)APFudaiAUStart, (void **)&gOrigAudioOutputUnitStart},
        {"AudioOutputUnitStop", (void *)APFudaiAUStop, (void **)&gOrigAudioOutputUnitStop},
        {"AudioComponentInstanceDispose", (void *)APFudaiAUDispose, (void **)&gOrigAudioComponentInstanceDispose},
        {"AudioSessionSetActive", (void *)APFudaiAudioSessionSetActiveC, (void **)&gOrigAudioSessionSetActive},
        {"AudioSessionSetActiveWithFlags", (void *)APFudaiAudioSessionSetActiveWFC, (void **)&gOrigAudioSessionSetActiveWF},
        {"AudioQueueEnqueueBufferWithParameters", (void *)APFudaiAQEnqueueWP, (void **)&gOrigAQEnqueueWP},
        {"AudioQueueStart", (void *)APFudaiAQStart, (void **)&gOrigAQStart},
        {"AudioQueueStop", (void *)APFudaiAQStop, (void **)&gOrigAQStop},
        {"AudioQueueNewOutput", (void *)APFudaiAQNewOutput, (void **)&gOrigAQNewOutput},
        {"AudioUnitInitialize", (void *)APFudaiAUInit, (void **)&gOrigAUInit},
    };
    memcpy(gAudioRebinds, rb, sizeof(rb));
    int rc = rebind_symbols(rb, 14);
    uint32_t in = _dyld_image_count();
    for (uint32_t i = 0; i < in; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!APFudaiIsAppImage(nm)) continue;
        void *h = (void *)_dyld_get_image_header(i);
        if (h && gReboundImgCount < 512 && !APFudaiImgSeen(h)) gReboundImgs[gReboundImgCount++] = h;
    }
    APLog(@"fudai: audio hooks install rc=%d au=%d aq=%d ac=%d start=%d stop=%d seen=%d", rc, gOrigAURender != NULL, gOrigAQEnqueue != NULL,
          gOrigAudioComponentInstanceNew != NULL, gOrigAudioOutputUnitStart != NULL, gOrigAudioOutputUnitStop != NULL, gReboundImgCount);
}

// v3.96: byteaudio 音频引擎自身的 mutePlayback 属性（真在引擎内部静音，不动系统音量）
static Class gMPClassRefs[8];
static int gMPClassCount = 0;
static IMP gOrigSetMP = NULL;
static char gMPArgType = 0;
static NSHashTable *gMPObjects = nil;
static NSMapTable *gMPOrigMap = nil;
static NSMapTable *gMPOrigVolMap = nil;
static IMP gOrigSetMPVol = NULL;
static char gMPVolArgType = 0;
static IMP gOrigMPAlloc = NULL;
static NSTimeInterval gMPLastScan = 0;

static void APFudaiMPVolSetter(id self, SEL _cmd, double arg) {
    if (self && gMPObjects) [gMPObjects addObject:self];
    static NSTimeInterval lastVL = 0;
    if (CACurrentMediaTime() - lastVL > 1.0) {
        lastVL = CACurrentMediaTime();
        APLog(@"fudai: MP vol setter self=%@ arg=%.2f muted=%d", NSStringFromClass([self class]), arg, (int)gFudaiVolumeMuted);
    }
    if (gFudaiVolumeMuted) arg = 0.0;
    if (gOrigSetMPVol) {
        if (gMPVolArgType == 'f') ((void (*)(id, SEL, float))gOrigSetMPVol)(self, _cmd, (float)arg);
        else ((void (*)(id, SEL, double))gOrigSetMPVol)(self, _cmd, arg);
    }
}
static void APFudaiMPSetter(id self, SEL _cmd, uintptr_t arg) {
    if (self && gMPObjects) [gMPObjects addObject:self];
    static NSTimeInterval lastL = 0;
    if (CACurrentMediaTime() - lastL > 1.0) {
        lastL = CACurrentMediaTime();
        APLog(@"fudai: MP setter self=%@ arg=%ld muted=%d", NSStringFromClass([self class]), (long)arg, (int)gFudaiVolumeMuted);
    }
    if (!gOrigSetMP) return;
    if (gMPArgType == '@') {
        id a = gFudaiVolumeMuted ? @YES : (__bridge id)(void *)arg;
        ((void (*)(id, SEL, id))gOrigSetMP)(self, _cmd, a);
    } else {
        BOOL b = gFudaiVolumeMuted ? YES : (BOOL)arg;
        ((void (*)(id, SEL, BOOL))gOrigSetMP)(self, _cmd, b);
    }
}
static id APFudaiMPAlloc(id self, SEL _cmd) {
    id obj = gOrigMPAlloc ? ((id (*)(id, SEL))gOrigMPAlloc)(self, _cmd) : nil;
    if (obj && gMPObjects) [gMPObjects addObject:obj];
    return obj;
}
static void APFudaiHookMPAlloc(Class c) {
    if (!c) return;
    Class meta = object_getClass((id)c);
    SEL asel = NSSelectorFromString(@"alloc");
    Method own = NULL; unsigned int n = 0;
    Method *ms = class_copyMethodList(meta, &n);
    for (unsigned int i = 0; i < n; i++) if (method_getName(ms[i]) == asel) { own = ms[i]; break; }
    if (ms) free(ms);
    if (own) {
        IMP o = method_setImplementation(own, (IMP)APFudaiMPAlloc);
        if (!gOrigMPAlloc) gOrigMPAlloc = o;
    } else {
        Class sup = class_getSuperclass(meta);
        IMP o = sup ? class_getMethodImplementation(sup, asel) : NULL;
        if (o && !gOrigMPAlloc) gOrigMPAlloc = o;
        if (o) class_addMethod(meta, asel, (IMP)APFudaiMPAlloc, "@@:");
    }
    APLog(@"fudai: MP alloc hooked class=%@ orig=%d", NSStringFromClass(c), gOrigMPAlloc != NULL);
}
static void APFudaiInstallMutePlaybackHook(void) {
    if (gMPClassCount > 0) return;
    if (gMPLastScan > 0 && CACurrentMediaTime() - gMPLastScan < 5.0) return;
    gMPLastScan = CACurrentMediaTime();
    int n = objc_getClassList(NULL, 0);
    if (n <= 0 || n > 400000) return;
    __unsafe_unretained Class *list = (__unsafe_unretained Class *)malloc(sizeof(Class) * (size_t)n);
    if (!list) return;
    int got = objc_getClassList(list, n);
    NSMutableSet *seenMethods = [NSMutableSet set];
    SEL sel = NSSelectorFromString(@"setMutePlayback:");
    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *nm = class_getName(c);
        if (!nm) continue;
        if (!(strstr(nm, "Audio") || strstr(nm, "BYTE") || strstr(nm, "Byte") || strstr(nm, "Boya") || strstr(nm, "RT"))) continue;
        Method m = class_getInstanceMethod(c, sel);
        if (!m) continue;
        NSValue *mv = [NSValue valueWithPointer:(void *)m];
        if ([seenMethods containsObject:mv]) continue;
        [seenMethods addObject:mv];
        const char *enc = method_getTypeEncoding(m);
        char argt = 0;
        if (enc) { const char *q = strchr(enc, ':'); if (q) { q++; while (*q >= '0' && *q <= '9') q++; argt = *q; } }
        APLog(@"fudai: setMutePlayback class=%@ enc=%s arg=%c", NSStringFromClass(c), enc ?: "?", argt ? argt : '?');
        if (!gOrigSetMP) {
            gMPArgType = argt ? argt : 'B';
            gOrigSetMP = method_setImplementation(m, (IMP)APFudaiMPSetter);
        }
        Method vm = class_getInstanceMethod(c, NSSelectorFromString(@"setVolumePlayback:"));
        if (vm && !gOrigSetMPVol) {
            const char *venc = method_getTypeEncoding(vm);
            char vt = 0;
            if (venc) { const char *q = strchr(venc, ':'); if (q) { q++; while (*q >= '0' && *q <= '9') q++; vt = *q; } }
            gMPVolArgType = (vt == 'd') ? 'd' : 'f';
            gOrigSetMPVol = method_setImplementation(vm, (IMP)APFudaiMPVolSetter);
            APLog(@"fudai: setVolumePlayback class=%@ enc=%s vt=%c", NSStringFromClass(c), venc ?: "?", gMPVolArgType);
        }
        if (gMPClassCount < 8) gMPClassRefs[gMPClassCount++] = c;
        APFudaiHookMPAlloc(c);
    }
    free(list);
    if (gMPClassCount > 0) {
        gMPObjects = [NSHashTable weakObjectsHashTable];
        gMPOrigMap = [NSMapTable weakToStrongObjectsMapTable];
        gMPOrigVolMap = [NSMapTable weakToStrongObjectsMapTable];
        Class mc = gMPClassRefs[0];
        unsigned int mn = 0; Method *ml = class_copyMethodList(mc, &mn);
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned int i = 0; i < mn && i < 80; i++) [names addObject:NSStringFromSelector(method_getName(ml[i]))];
        if (ml) free(ml);
        APLog(@"fudai: MP class %@ imethods=[%@]", NSStringFromClass(mc), [names componentsJoinedByString:@","]);
        Class meta = object_getClass((id)mc);
        ml = class_copyMethodList(meta, &mn);
        names = [NSMutableArray array];
        for (unsigned int i = 0; i < mn && i < 80; i++) [names addObject:NSStringFromSelector(method_getName(ml[i]))];
        if (ml) free(ml);
        APLog(@"fudai: MP class %@ cmethods=[%@]", NSStringFromClass(mc), [names componentsJoinedByString:@","]);
        APLog(@"fudai: mutePlayback hook installed classes=%d", gMPClassCount);
    }
}
// v4.02: 单次遍历 RW 内存，按 isa 找多种音频相关类的实例（涵盖 0.5s 钩子前就创建的对象）
static int APFudaiSweepInstances(NSArray<Class> *classes, int maxPerClass, NSMutableArray *out) {
    uintptr_t needles[16]; Class clsArr[16]; int ncls = 0;
    for (Class c in classes) { if (c && ncls < 16) { needles[ncls] = (uintptr_t)(__bridge void *)c; clsArr[ncls] = c; ncls++; } }
    if (!ncls || !out) return 0;
    mach_port_t task = mach_task_self();
    vm_address_t addr = 0;
    int totals[16]; for (int k = 0; k < 16; k++) totals[k] = 0;
    int found = 0;
    for (int iter = 0; iter < 40000; iter++) {
        vm_address_t region = addr; vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t objname = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(task, &region, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &count, &objname);
        if (kr != KERN_SUCCESS) break;
        addr = region + size;
        if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE)) continue;
        if (size > 512ull * 1024 * 1024) continue;
        vm_size_t off = 0; uintptr_t buf[4096];
        while (off + 8 <= size) {
            vm_size_t chunk = size - off; if (chunk > sizeof(buf)) chunk = sizeof(buf);
            vm_size_t got = 0;
            kern_return_t r2 = vm_read_overwrite(task, region + off, chunk, (vm_address_t)buf, &got);
            if (r2 == KERN_SUCCESS && got >= 8) {
                for (size_t j = 0; j + 8 <= got; j += 8) {
                    uintptr_t w = *(uintptr_t *)((char *)buf + j);
                    int hit = -1;
                    for (int k = 0; k < ncls; k++) if (w == needles[k]) { hit = k; break; }
                    if (hit < 0) continue;
                    if (totals[hit] >= maxPerClass) continue;
                    id cand = (__bridge id)(void *)(uintptr_t)(region + off + j);
                    if (object_getClass(cand) != clsArr[hit]) continue;
                    size_t msz = malloc_size((__bridge const void *)cand);
                    if (msz == 0 || msz < class_getInstanceSize(clsArr[hit])) continue;
                    if ([out indexOfObjectIdenticalTo:cand] == NSNotFound) {
                        [out addObject:cand];
                        totals[hit]++; found++;
                    }
                }
            }
            off += chunk;
        }
    }
    NSMutableArray *counts = [NSMutableArray array];
    for (int k = 0; k < ncls; k++) [counts addObject:[NSString stringWithFormat:@"%@=%d", NSStringFromClass(clsArr[k]), totals[k]]];
    APLog(@"fudai: sweep found=%d [%@]", found, [counts componentsJoinedByString:@","]);
    return found;
}

static void APFudaiScanForMPInstances(void) {
    if (gMPClassCount <= 0 || !gMPObjects) return;
    Class target = gMPClassRefs[0];
    uintptr_t needle = (uintptr_t)(__bridge void *)target;
    mach_port_t task = mach_task_self();
    vm_address_t addr = 0;
    int found = 0;
    for (int iter = 0; iter < 40000; iter++) {
        vm_address_t region = addr;
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t objname = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(task, &region, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &count, &objname);
        if (kr != KERN_SUCCESS) break;
        addr = region + size;
        if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE)) continue;
        if (size > 512ull * 1024 * 1024) continue;
        vm_size_t off = 0;
        uintptr_t buf[4096];
        while (off + 8 <= size && found < 4) {
            vm_size_t chunk = size - off;
            if (chunk > sizeof(buf)) chunk = sizeof(buf);
            vm_size_t out = 0;
            kern_return_t r2 = vm_read_overwrite(task, region + off, chunk, (vm_address_t)buf, &out);
            if (r2 == KERN_SUCCESS && out >= 8) {
                for (size_t j = 0; j + 8 <= out; j += 8) {
                    if (*(uintptr_t *)((char *)buf + j) != needle) continue;
                    uintptr_t ca = (uintptr_t)(region + off + j);
                    id cand = (__bridge id)(void *)ca;
                    if (object_getClass(cand) == target) {
                        size_t msz = malloc_size((__bridge const void *)cand);
                        if (msz == 0 || msz < class_getInstanceSize(target)) continue;
                        [gMPObjects addObject:cand];
                        found++;
                        APLog(@"fudai: MP heap hit addr=%p class=%@", (void *)ca, NSStringFromClass(target));
                        if (found >= 4) break;
                    }
                }
            }
            off += chunk;
        }
        if (found >= 4) break;
    }
    APLog(@"fudai: MP heap scan found=%d", found);
}
static id APFudaiTryMPInstance(void) {
    if (gMPClassCount <= 0 || !gMPObjects) return nil;
    Class c = gMPClassRefs[0];
    NSArray<NSString *> *sels = @[@"sharedInstance", @"shared", @"sharedConfig", @"defaultConfig",
                                  @"defaultPlaybackConfig", @"default", @"current"];
    for (NSString *sn in sels) {
        SEL sel = NSSelectorFromString(sn);
        if (![(id)c respondsToSelector:sel]) continue;
        id r = nil;
        @try { r = ((id (*)(id, SEL))objc_msgSend)((id)c, sel); } @catch (NSException *e) {}
        if (r && [r isKindOfClass:c]) {
            [gMPObjects addObject:r];
            APLog(@"fudai: MP instance via +%@ -> %@", sn, NSStringFromClass([r class]));
            return r;
        }
    }
    APLog(@"fudai: MP instance not found via class methods");
    return nil;
}

static void APFudaiMuteForDraw(void) {
    if (gFudaiVolumeMuted) return;
    APFudaiRebindNewImages();
    APFudaiInstallMutePlaybackHook();
    static NSTimeInterval lastFail = 0;
    if (lastFail > 0 && CACurrentMediaTime() - lastFail < 2.0) return;
    if (!gMuteTargets) gMuteTargets = [NSMutableArray array];
    [gMuteTargets removeAllObjects];
    NSMutableArray *engines = [NSMutableArray array];
    if (gEngineTable) {
        for (id e in gEngineTable.allObjects) if (e && ![engines containsObject:e]) [engines addObject:e];
    }
    {
        NSMutableSet *seen = [NSMutableSet set];
        for (UIWindow *w in APAllWindows()) APFudaiCollectClass(w, 0, seen, @"TTVideoEngine", engines);
        APFudaiCollectClass(APTopVC(), 0, seen, @"TTVideoEngine", engines);
        APFudaiCollectClass(gLotteryFragment, 0, seen, @"TTVideoEngine", engines);
        APFudaiCollectClass(gCommentFragment, 0, seen, @"TTVideoEngine", engines);
    }
    NSMutableArray *players = [NSMutableArray array];
    {
        NSMutableSet *seen = [NSMutableSet set];
        for (UIWindow *w in APAllWindows()) APFudaiCollectClass(w, 0, seen, @"AVPlayer", players);
        APFudaiCollectClass(APTopVC(), 0, seen, @"AVPlayer", players);
        APFudaiCollectClass(gLotteryFragment, 0, seen, @"AVPlayer", players);
        APFudaiCollectClass(gCommentFragment, 0, seen, @"AVPlayer", players);
    }
    if (gAVPlayerTable.count) {
        for (id p in gAVPlayerTable.allObjects) { if (p && ![players containsObject:p]) [players addObject:p]; }
        APLog(@"fudai: AVPlayer captured=%ld", (long)gAVPlayerTable.count);
    }
    APLog(@"fudai: mute scan engines=%ld avplayers=%ld", (long)engines.count, (long)players.count);
    NSMutableArray *liveObjs = [NSMutableArray array];
    {
        NSArray<NSString *> *pats = @[@"LiveStreamPlayer", @"LivePlayer", @"StreamPlayer", @"LivePlayerController",
                                      @"AudioPlayer", @"TTVideoEngine", @"AVPlayer",
                                      @"TTAVPlayer", @"Player", @"Audio"];
        NSMutableSet *seen = [NSMutableSet set];
        for (UIWindow *w in APAllWindows()) APFudaiCollectPatterns(w, 0, seen, pats, liveObjs);
        APFudaiCollectPatterns(APTopVC(), 0, seen, pats, liveObjs);
        APFudaiCollectPatterns(gLotteryFragment, 0, seen, pats, liveObjs);
        APFudaiCollectPatterns(gCommentFragment, 0, seen, pats, liveObjs);
    }
    {
        NSMutableArray *pool = [NSMutableArray arrayWithArray:engines];
        for (id p in players) if (![pool containsObject:p]) [pool addObject:p];
        NSMutableSet *seenN = [NSMutableSet set];
        for (id root in pool) APFudaiCollectNested(root, 2, seenN, liveObjs);
    }
    NSMutableSet *clsSet = [NSMutableSet set];
    for (id o in liveObjs) [clsSet addObject:NSStringFromClass([o class])];
    APLog(@"fudai: live-like objects=%ld [%@]", (long)liveObjs.count,
          [[clsSet allObjects] componentsJoinedByString:@","]);

    SEL sv = NSSelectorFromString(@"setVolume:");
    SEL gv = NSSelectorFromString(@"volume");
    NSMutableArray *all = [NSMutableArray arrayWithArray:engines];
    for (id p in players) if (![all containsObject:p]) [all addObject:p];
    for (id o in liveObjs) if (![all containsObject:o]) [all addObject:o];
    for (id obj in all) {
        BOOL hasVol = ([obj respondsToSelector:sv] && [obj respondsToSelector:gv]);
        BOOL hasMute = [obj respondsToSelector:NSSelectorFromString(@"setMuted:")];
        if (!hasVol && !hasMute) continue;
        @try {
            id v = nil, u = nil, m = nil;
            if (hasVol) v = [obj valueForKey:@"volume"];
            if ([obj respondsToSelector:NSSelectorFromString(@"userSetVolume")]) {
                @try { u = [obj valueForKey:@"userSetVolume"]; } @catch (NSException *e) {}
            }
            if (hasMute) { @try { m = [obj valueForKey:@"muted"]; } @catch (NSException *e) {} }
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:@{@"obj": obj}];
            if (v) d[@"vol"] = v;
            if (u) d[@"userVol"] = u;
            if (m) d[@"muted"] = m;
            [gMuteTargets addObject:d];
            if (hasVol) [obj setValue:@(0.0f) forKey:@"volume"];
            if (u) [obj setValue:@(0.0f) forKey:@"userSetVolume"];
            if (hasMute) [obj setValue:@YES forKey:@"muted"];

            id after = nil;
            @try { after = [obj valueForKey:@"volume"]; } @catch (NSException *e) {}
            APLog(@"fudai: mute %@ vol %@ -> %@ user=%@ mutedBefore=%@",
                  NSStringFromClass([obj class]), v, after, u, m ?: @"nil");
        } @catch (NSException *e) { APLog(@"fudai: mute err %@", e.name); }
    }
    if (gMPObjects && gMPObjects.count == 0) {
        for (id o in liveObjs) {
            for (int k = 0; k < gMPClassCount; k++) {
                if ([o isKindOfClass:gMPClassRefs[k]]) { [gMPObjects addObject:o]; break; }
            }
        }
        if (gMPObjects.count == 0) APFudaiTryMPInstance();
        if (gMPObjects.count == 0) APFudaiScanForMPInstances();
    }
    if (gMPObjects.count) {
        NSUInteger mpCount = 0;
        for (id o in gMPObjects.allObjects) {
            @try {
                id before = nil;
                @try { before = [o valueForKey:@"mutePlayback"]; } @catch (NSException *e) {}
                if (before) [gMPOrigMap setObject:before forKey:o];
                [o setValue:@YES forKey:@"mutePlayback"];
                id vb = nil;
                @try { vb = [o valueForKey:@"volumePlayback"]; } @catch (NSException *e) {}
                if (vb) [gMPOrigVolMap setObject:vb forKey:o];
                @try { [o setValue:@(0.0f) forKey:@"volumePlayback"]; } @catch (NSException *e) {}
                mpCount++;
            } @catch (NSException *e) {}
        }
        APLog(@"fudai: mutePlayback set objs=%lu", (unsigned long)mpCount);
    } else {
        APLog(@"fudai: mutePlayback no captured objs classes=%d", gMPClassCount);
    }
    if (gAudioEngineTable.count) {
        NSUInteger ec = 0;
        for (id eng in gAudioEngineTable.allObjects) {
            @try {
                id mv = nil;
                @try { mv = [eng valueForKeyPath:@"mainMixerNode.outputVolume"]; } @catch (NSException *e) {}
                if (mv) [gAudioEngineVolMap setObject:mv forKey:eng];
                [eng setValue:@(0.0f) forKeyPath:@"mainMixerNode.outputVolume"];
                ec++;
            } @catch (NSException *e) {}
        }
        APLog(@"fudai: AVAudioEngine muted count=%lu", (unsigned long)ec);
    } else {
        APLog(@"fudai: AVAudioEngine none captured");
    }
    if (!gMuteTargets.count) APLog(@"fudai: mute no engine captured=%ld (continue with AU/session mute)", (long)engines.count);
    gFudaiVolumeMuted = YES;
    APFudaiStopAllUnits();
    {
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        NSError *sErr = nil;
        BOOL wasActive = NO;
        SEL ia = NSSelectorFromString(@"isActive");
        if ([sess respondsToSelector:ia]) wasActive = ((BOOL (*)(id, SEL))objc_msgSend)(sess, ia);
        BOOL sOK = [sess setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&sErr];
        APLog(@"fudai: session deactivate wasActive=%d ok=%d err=%@", wasActive, sOK, sErr);
    }
    {
        Class afd = NSClassFromString(@"AFDMuteHideSysVolumeBootTask");
        if (afd && [(id)afd respondsToSelector:NSSelectorFromString(@"execute")]) {
            APLog(@"fudai: calling AFDMuteHideSysVolumeBootTask +execute");
            ((void (*)(id, SEL))objc_msgSend)((id)afd, NSSelectorFromString(@"execute"));
            APLog(@"fudai: AFD execute returned");
        }
    }
    APLog(@"fudai: app audio muted targets=%ld", (long)gMuteTargets.count);
}

static void APFudaiRestoreVolume(void) {
    if (!gFudaiVolumeMuted || gFudaiManualMuted) return;
    gFudaiVolumeMuted = NO;
    if (gAudioEngineVolMap && gAudioEngineVolMap.count) {
        for (id eng in [[gAudioEngineVolMap keyEnumerator] allObjects]) {
            id v = [gAudioEngineVolMap objectForKey:eng];
            @try { [eng setValue:v forKeyPath:@"mainMixerNode.outputVolume"]; } @catch (NSException *e) {}
        }
        [gAudioEngineVolMap removeAllObjects];
    }
    if (gMPOrigMap && gMPOrigMap.count) {
        for (id o in [[gMPOrigMap keyEnumerator] allObjects]) {
            id v = [gMPOrigMap objectForKey:o];
            @try { [o setValue:v forKey:@"mutePlayback"]; } @catch (NSException *e) {}
        }
        [gMPOrigMap removeAllObjects];
    }
    if (gMPOrigVolMap && gMPOrigVolMap.count) {
        for (id o in [[gMPOrigVolMap keyEnumerator] allObjects]) {
            id v = [gMPOrigVolMap objectForKey:o];
            @try { [o setValue:v forKey:@"volumePlayback"]; } @catch (NSException *e) {}
        }
        [gMPOrigVolMap removeAllObjects];
    }
    for (NSDictionary *d in gMuteTargets) {
        id obj = d[@"obj"];
        NSNumber *v = d[@"vol"];
        @try { [obj setValue:v forKey:@"volume"]; } @catch (NSException *e) {}
        NSNumber *m = d[@"muted"];
        if (m) { @try { [obj setValue:m forKey:@"muted"]; } @catch (NSException *e) {} }
        NSNumber *u = d[@"userVol"];
        if (u) { @try { [obj setValue:u forKey:@"userSetVolume"]; } @catch (NSException *e) {} }
    }
    {
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        NSError *sErr = nil;
        BOOL sOK = [sess setActive:YES withOptions:0 error:&sErr];
        APLog(@"fudai: session reactivate ok=%d err=%@", sOK, sErr);
    }
    for (int i = 0; i < gAUUnitCount; i++) {
        if (!gAURunning[i]) { APLog(@"fudai: AU restart skip %d unit=%p (not running)", i, gAUUnits[i]); continue; }
        gAURunning[i] = 0;
        OSStatus st = gOrigAudioOutputUnitStart ? gOrigAudioOutputUnitStart(gAUUnits[i]) : -1;
        if (st == noErr) gAULastActive[i] = CACurrentMediaTime();
        APLog(@"fudai: AU restart %d unit=%p rc=%d", i, gAUUnits[i], (int)st);
    }
    APLog(@"fudai: app audio restored targets=%ld", (long)gMuteTargets.count);
}

static BOOL APFudaiAutoEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"DYYYAPFixFudaiAuto"];
}

// v4.12: 把我们的静音按钮转接到抖音自带的「开启抖音时默认静音」开关
static BOOL gBuiltinMuteOn = NO;
static UISwitch *APFudaiFindBuiltinMuteSwitch(void) {
    __block UISwitch *found = nil;
    for (UIWindow *win in APAllWindows()) {
        if (found) break;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (found) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (!t.length || ![t containsString:@"默认静音"]) return;
            UIView *a = v;
            for (int lv = 0; lv < 5 && a && !found; lv++) {
                for (UIView *sv in a.subviews) {
                    if ([sv isKindOfClass:[UISwitch class]]) { found = (UISwitch *)sv; break; }
                }
                a = a.superview;
            }
            if (found) { *stop = YES; }
        });
    }
    return found;
}
static __weak UIViewController *gBuiltinSettingVC = nil;
static __weak UINavigationController *gBuiltinSettingNav = nil;
static BOOL APFudaiOpenPlaySettingPage(void) {
    Class c = NSClassFromString(@"AWEVideoPlaySettingViewController");
    if (!c) return NO;
    UIViewController *vc = nil;
    @try { vc = [[c alloc] init]; } @catch (NSException *e) {}
    if (!vc) return NO;
    SEL cw = NSSelectorFromString(@"configWithRouterParamDict:");
    if ([vc respondsToSelector:cw]) {
        @try { ((void (*)(id, SEL, id))objc_msgSend)(vc, cw, @{}); APLog(@"fudai: configWithRouterParamDict called"); } @catch (NSException *e) {}
    }
    UIViewController *top = APTopVC();
    if (top) {
        UINavigationController *n2 = [[UINavigationController alloc] initWithRootViewController:vc];
        gBuiltinSettingVC = vc;
        gBuiltinSettingNav = n2;
        [top presentViewController:n2 animated:YES completion:^{
            APLog(@"fudai: play setting VC presentation completed");
            @try {
                id vm = [vc valueForKey:@"viewModel"];
                APLog(@"fudai: play setting vc=%p vm=%@", vc, vm ? NSStringFromClass([vm class]) : @"nil");
                if (vm) APFudaiDumpMethodNames([vm class], @"play-setting-vm");
            } @catch (NSException *e) {}
        }];
        APLog(@"fudai: presented play setting VC modally on %@", NSStringFromClass([top class]));
        return YES;
    }
    UINavigationController *nav = nil;
    for (UIWindow *w in APAllWindows()) {
        UIViewController *r = w.rootViewController;
        if ([r isKindOfClass:[UINavigationController class]]) { nav = (UINavigationController *)r; break; }
        if (r.navigationController) { nav = r.navigationController; break; }
    }
    if (!nav) { APLog(@"fudai: no nav found for play setting VC"); return NO; }
    gBuiltinSettingVC = vc;
    [nav pushViewController:vc animated:YES];
    APLog(@"fudai: pushed AWEVideoPlaySettingViewController via %@", NSStringFromClass([nav class]));
    return YES;
}
static BOOL APFudaiHandleBuiltinMuteTap(void) {
    UISwitch *sw = APFudaiFindBuiltinMuteSwitch();
    if (sw) {
        BOOL newOn = !sw.isOn;
        [sw setOn:newOn animated:YES];
        [sw sendActionsForControlEvents:UIControlEventValueChanged];
        gBuiltinMuteOn = newOn;
        APLog(@"fudai: toggled builtin default-mute switch -> %d", (int)newOn);
        return YES;
    }
    if (!APFudaiOpenPlaySettingPage()) return NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UISwitch *s2 = APFudaiFindBuiltinMuteSwitch();
        if (!s2) {
            APLog(@"fudai: builtin switch not found even after opening settings");
            APFudaiDumpVisibleTexts(YES);
        } else {
            BOOL newOn = !s2.isOn;
            [s2 setOn:newOn animated:YES];
            [s2 sendActionsForControlEvents:UIControlEventValueChanged];
            gBuiltinMuteOn = newOn;
            APLog(@"fudai: toggled builtin default-mute switch (after open) -> %d", (int)newOn);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UINavigationController *n2 = gBuiltinSettingNav;
            if (n2 && n2.presentingViewController) {
                [n2 dismissViewControllerAnimated:YES completion:nil];
                APLog(@"fudai: dismissed presented play setting VC");
            } else {
                UIViewController *vc = gBuiltinSettingVC;
                UINavigationController *n = vc.navigationController;
                if (n && n.topViewController == vc) {
                    [n popViewControllerAnimated:YES];
                    APLog(@"fudai: popped play setting VC");
                }
            }
            gBuiltinSettingVC = nil;
            gBuiltinSettingNav = nil;
        });
    });
    return YES;
}

// v4.16: 直接调用抖音自带开关的回调 switchMuteAweme:(BOOL)，绕开 UI
static id gBuiltinMuteVM = nil;
static id APFudaiGetBuiltinMuteVM(void) {
    if (gBuiltinMuteVM) return gBuiltinMuteVM;
    Class c = NSClassFromString(@"AWEVideoPlaySettingViewModel");
    if (!c) return nil;
    id vm = nil;
    @try { vm = [[c alloc] init]; } @catch (NSException *e) {}
    if (!vm) return nil;
    @try {
        SEL vdl = NSSelectorFromString(@"viewDidLoad");
        if ([vm respondsToSelector:vdl]) ((void (*)(id, SEL))objc_msgSend)(vm, vdl);
    } @catch (NSException *e) { APLog(@"fudai: VM viewDidLoad err %@", e.name); }
    gBuiltinMuteVM = vm;
    NSUInteger nsec = 0;
    @try { id arr = [vm valueForKey:@"sectionDataArray"]; if ([arr respondsToSelector:@selector(count)]) nsec = (NSUInteger)[(id)arr count]; } @catch (NSException *e) {}
    APLog(@"fudai: builtin mute VM created=%@ sections=%lu", NSStringFromClass([vm class]), (unsigned long)nsec);
    return vm;
}
static BOOL APFudaiSetBuiltinMute(BOOL on) {
    id vm = APFudaiGetBuiltinMuteVM();
    if (!vm) { APLog(@"fudai: no AWEVideoPlaySettingViewModel"); return NO; }
    SEL s = NSSelectorFromString(@"switchMuteAweme:");
    if (![vm respondsToSelector:s]) { APLog(@"fudai: VM has no switchMuteAweme:"); return NO; }
    gLogDefaultsUntil = CACurrentMediaTime() + 5.0;
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(vm, s, on);
        gBuiltinMuteOn = on;
        APLog(@"fudai: called switchMuteAweme:%d", (int)on);
        id arr = nil;
        @try { arr = [vm valueForKey:@"sectionDataArray"]; } @catch (NSException *e) {}
        if (arr) {
            NSString *desc = [arr description];
            if (desc.length > 1500) desc = [desc substringToIndex:1500];
            APLog(@"fudai: sections after=%@", desc);
        }
        return YES;
    } @catch (NSException *e) { APLog(@"fudai: switchMuteAweme exception %@", e.name); }
    return NO;
}

static UIWindow *gFudaiToggleWin = nil;
static UIButton *gFudaiToggleBtn = nil;
static UIButton *gFudaiMuteBtn = nil;
static id gFudaiToggleTarget = nil;

static UIImage *APFudaiToggleIcon(NSString *name) {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium];
    UIImage *img = [UIImage systemImageNamed:name withConfiguration:cfg];
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}
static void APFudaiRefreshToggleUI(void) {
    BOOL on = APFudaiAutoEnabled();
    if (gFudaiToggleBtn) {
        [gFudaiToggleBtn setImage:APFudaiToggleIcon(on ? @"arrow.right.circle.fill" : @"arrow.right.circle") forState:UIControlStateNormal];
        gFudaiToggleBtn.tintColor = on ? [UIColor colorWithRed:0.30 green:0.85 blue:0.45 alpha:1.0]
                                       : [UIColor colorWithWhite:0.88 alpha:0.9];
    }
    if (gFudaiMuteBtn) {
        BOOL muted = gFudaiVolumeMuted || gBuiltinMuteOn;
        [gFudaiMuteBtn setImage:APFudaiToggleIcon(muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill") forState:UIControlStateNormal];
        gFudaiMuteBtn.tintColor = muted ? [UIColor colorWithRed:1.0 green:0.42 blue:0.38 alpha:1.0]
                                        : [UIColor colorWithWhite:0.88 alpha:0.9];
    }
}

@interface APFudaiToggleTarget : NSObject
@end
@implementation APFudaiToggleTarget
- (void)onTap {
    BOOL on = !APFudaiAutoEnabled();
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"DYYYAPFixFudaiAuto"];
    if (!on) APFudaiRestoreVolume();
    APFudaiRefreshToggleUI();
    APLog(@"fudai: auto toggled=%d", on);
}
- (void)onMuteTap {
    if (APFudaiSetBuiltinMute(!gBuiltinMuteOn)) {
        [[NSUserDefaults standardUserDefaults] setBool:gBuiltinMuteOn forKey:@"DYYYAPFixBuiltinMute"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        APFudaiRefreshToggleUI();
        APLog(@"fudai: mute button -> switchMuteAweme:%d (persisted)", (int)gBuiltinMuteOn);
        return;
    }
    if (gFudaiVolumeMuted) {
        gFudaiManualMuted = NO;
        APFudaiRestoreVolume();
    } else {
        APFudaiMuteForDraw();
        if (gFudaiVolumeMuted) gFudaiManualMuted = YES;
    }
    APFudaiRefreshToggleUI();
    APLog(@"fudai: manual mute button muted=%d manual=%d", gFudaiVolumeMuted, gFudaiManualMuted);
}
- (void)onPan:(UIPanGestureRecognizer *)g {
    if (!gFudaiToggleWin) return;
    CGPoint t = [g translationInView:gFudaiToggleWin];
    CGRect f = gFudaiToggleWin.frame;
    f.origin.x += t.x;
    f.origin.y += t.y;
    CGRect sb = [UIScreen mainScreen].bounds;
    if (f.origin.x < 0) f.origin.x = 0;
    if (f.origin.x > sb.size.width - f.size.width) f.origin.x = sb.size.width - f.size.width;
    if (f.origin.y < 24) f.origin.y = 24;
    if (f.origin.y > sb.size.height - f.size.height - 16) f.origin.y = sb.size.height - f.size.height - 16;
    gFudaiToggleWin.frame = f;
    [g setTranslation:CGPointZero inView:gFudaiToggleWin];
}
@end

static void APFudaiInstallToggle(void) {
    if (gFudaiToggleWin) return;
    CGRect sb = [UIScreen mainScreen].bounds;
    CGFloat W = 64, H = 28;
    UIWindow *w = [[UIWindow alloc] initWithFrame:CGRectMake(sb.size.width - W - 8, 70, W, H)];
    w.windowLevel = UIWindowLevelAlert + 50;
    w.backgroundColor = [UIColor clearColor];
    for (UIWindow *win in APAllWindows()) { if (win.windowScene) { w.windowScene = win.windowScene; break; } }
    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    w.rootViewController = vc;
    UIView *bg = [[UIView alloc] initWithFrame:w.bounds];
    bg.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.42];
    bg.layer.cornerRadius = H / 2.0;
    bg.layer.masksToBounds = YES;
    [vc.view addSubview:bg];
    gFudaiToggleTarget = [[APFudaiToggleTarget alloc] init];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(3, 0, 29, H);
    [b addTarget:gFudaiToggleTarget action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];
    [bg addSubview:b];
    UIButton *b2 = [UIButton buttonWithType:UIButtonTypeCustom];
    b2.frame = CGRectMake(32, 0, 29, H);
    [b2 addTarget:gFudaiToggleTarget action:@selector(onMuteTap) forControlEvents:UIControlEventTouchUpInside];
    [bg addSubview:b2];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:gFudaiToggleTarget action:@selector(onPan:)];
    [bg addGestureRecognizer:pan];
    gFudaiMuteBtn = b2;
    gFudaiToggleWin = w;
    gFudaiToggleBtn = b;
    APFudaiRefreshToggleUI();
    w.hidden = NO;
    APLog(@"fudai: toggle installed (compact)");
}

static void APBringAppToFront(void) {
    NSString *flag = [NSTemporaryDirectory() stringByAppendingPathComponent:@"DYYYAPFix-fg.flag"];
    NSError *we = nil;
    [@"1" writeToFile:flag atomically:YES encoding:NSUTF8StringEncoding error:&we];
    APLog(@"fudai: bringToFront state=%ld flag=%d", (long)[UIApplication sharedApplication].applicationState, we == nil);
    static void *sbh = NULL;
    if (!sbh) sbh = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    if (sbh) {
        typedef int (*SBLaunch)(CFStringRef, Boolean);
        SBLaunch f = (SBLaunch)dlsym(sbh, "SBSLaunchApplicationWithIdentifier");
        if (f) {
            int rc = f(CFSTR("com.ss.iphone.ugc.Aweme"), false);
            APLog(@"fudai: SBSLaunch ret=%d", rc);
            if (rc == 0) return;
        }
    }
    Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
    if (wsCls) {
        SEL dsel = NSSelectorFromString(@"defaultWorkspace");
        id ws = [wsCls respondsToSelector:dsel] ? ((id (*)(id, SEL))objc_msgSend)(wsCls, dsel) : nil;
        SEL osel = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (ws && [ws respondsToSelector:osel]) {
            BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, osel, @"com.ss.iphone.ugc.Aweme");
            APLog(@"fudai: LSWorkspace open ret=%d", ok);
        } else {
            APLog(@"fudai: no SBS/LSApplicationWorkspace available");
        }
    }
}

static void APFudaiMuteKeeper(void) {
    if (!gFudaiVolumeMuted) return;
    static NSTimeInterval lastK = 0;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - lastK < 0.5) return;
    lastK = now;
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *e = nil;
    BOOL ok = [sess setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&e];
    static NSTimeInterval lastKLog = 0;
    if (now - lastKLog > 5.0) {
        lastKLog = now;
        APLog(@"fudai: keeper deactivate ok=%d err=%@", ok, e);
    }
    for (NSDictionary *d in gMuteTargets) {
        id obj = d[@"obj"];
        @try { if ([obj respondsToSelector:NSSelectorFromString(@"setVolume:")]) [obj setValue:@(0.0f) forKey:@"volume"]; } @catch (NSException *e) {}
        @try { if ([obj respondsToSelector:NSSelectorFromString(@"setMuted:")]) [obj setValue:@YES forKey:@"muted"]; } @catch (NSException *e) {}
    }
    for (int i = 0; i < gAUUnitCount; i++) {
        if (CACurrentMediaTime() - gAULastActive[i] < 1.5) {
            OSStatus st = APFudaiAUStop(gAUUnits[i]);
            gAURunning[i] = (st == noErr) ? 1 : 0;
        }
    }
}

static void APFudaiTimerTick(void) {
    APFudaiRebindNewImages();
    APFudaiMuteKeeper();
    if (!APFudaiAutoEnabled()) return;
    if (gFudaiDrawAt <= 0) return;
    NSTimeInterval left = gFudaiDrawAt - CACurrentMediaTime();
    BOOL active = ([UIApplication sharedApplication].applicationState == UIApplicationStateActive);
    if (!gFudaiTenWarned && left <= 10.0 && left > -2.0) {
        gFudaiTenWarned = YES;
        APLog(@"fudai: 10s before draw left=%.1f active=%d", left, active);
        APBringAppToFront();
    }
    if (!gFudaiPreWarned && left <= 5.0 && left > -2.0) {
        gFudaiPreWarned = YES;
        APLog(@"fudai: 5s before draw left=%.1f active=%d", left, active);
        APBringAppToFront();
    }
    if (!gFudaiSecondWarned && left <= 2.0 && left > -2.0) {
        gFudaiSecondWarned = YES;
        APLog(@"fudai: 2s before draw left=%.1f active=%d", left, active);
        APBringAppToFront();
    }
    if (!gFudaiEndWarned && left <= 0.0) {
        gFudaiEndWarned = YES;
        APLog(@"fudai: draw time reached left=%.1f active=%d", left, active);
        APBringAppToFront();
    }
}

static BOOL APSendLotteryComment(NSString *content) {
    id frag = gCommentFragment;
    if (!frag || !content.length) return NO;
    SEL sel = NSSelectorFromString(@"sendComment:enterSource:requestSource:trackParams:completion:");
    if (![frag respondsToSelector:sel]) return NO;
    NSMethodSignature *sig = [frag methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments < 7) return NO;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = frag; inv.selector = sel;
    id a2 = content; [inv setArgument:&a2 atIndex:2];
    const char *t3 = [sig getArgumentTypeAtIndex:3];
    if (t3 && t3[0] == '@') { id a3 = nil; [inv setArgument:&a3 atIndex:3]; } else { long long z = 0; [inv setArgument:&z atIndex:3]; }
    const char *t4 = [sig getArgumentTypeAtIndex:4];
    if (t4 && t4[0] == '@') { id a4 = @"super_lottery"; [inv setArgument:&a4 atIndex:4]; } else { long long z = 0; [inv setArgument:&z atIndex:4]; }
    const char *t5 = [sig getArgumentTypeAtIndex:5];
    if (t5 && t5[0] == '@') { id a5 = nil; [inv setArgument:&a5 atIndex:5]; }
    const char *t6 = [sig getArgumentTypeAtIndex:6];
    if (t6 && t6[0] == '@') { id a6 = nil; [inv setArgument:&a6 atIndex:6]; }
    [inv invoke];
    return YES;
}


static UIView *APFudaiFindHybridContainer(UIView *start) {
    Protocol *proto = NSProtocolFromString(@"IESLiveHybridContainerProtocol");
    __block UIView *found = nil;
    for (UIView *v = start; v; v = v.superview) {
        if (proto && [v conformsToProtocol:proto]) { found = v; break; }
    }
    if (!found) {
        for (UIWindow *win in APAllWindows()) {
            if (found) break;
            APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
                if (found) { *stop = YES; return; }
                if (proto && [v conformsToProtocol:proto] &&
                    v.bounds.size.width > 50 && v.bounds.size.height > 50) { found = v; *stop = YES; }
            });
        }
    }
    return found;
}

static void APReopenLotteryPanel(void) {
    NSString *lotteryId = gFudaiDrawId;
    if (!lotteryId.length) return;
    NSString *u = @"sslocal://webcast_lynxview?type=popup&url=https%3A%2F%2Flf-webcast-sourcecdn-tos.bytegecko.com%2Fobj%2Fbyte-gurd-source%2Fwebcast%2Ffalcon%2Fdouyin%2Fmp_live_lynx_lottery%2Flottery_involve%2Findex%2Ftemplate.js&load_taro=0&height_percent=100&width_percent=100&open_animate=0&mask_click_disable=0&lottery_from_source=icon&bdhm_bid=mp_live_lynx&bdhm_pid=lottery_involve&gravity=bottom&rate_height=700";
    NSMutableString *mu = [NSMutableString stringWithString:u];
    [mu appendFormat:@"&lottery_id=%@", lotteryId];
    if (gFudaiRoomId.length) [mu appendFormat:@"&room_id=%@", gFudaiRoomId];
    if (gFudaiAnchorId.length) [mu appendFormat:@"&anchor_id=%@", gFudaiAnchorId];
    [mu appendString:@"&is_new_life_lottery=1&lottery_enter_page=livebroadcasting&lottery_enter_method=click_lottery_short_touch_icon&hasInvolved=0&location_permission=false"];
    NSString *u2 = mu;
    dispatch_async(dispatch_get_main_queue(), ^{
        id frag = gLotteryFragment;
        id ir = nil;
        @try { ir = [frag valueForKey:@"internalRouter"]; } @catch (NSException *e) {}
        SEL irs = NSSelectorFromString(@"openHybridWithScheme:eventParams:");
        BOOL ok = NO;
        if (ir && [ir respondsToSelector:irs]) {
            ((void (*)(id, SEL, NSString *, id))objc_msgSend)(ir, irs, u2, nil);
            ok = YES;
        }
        APLog(@"fudai: reopen lottery panel ok=%d lottery=%@", ok, lotteryId);
    });
}

static BOOL APFudaiSendCommentViaBridge(UIView *join, NSString *content) {
    id rawBlk = gCommentCallBlock;
    if (!rawBlk || !content.length) return NO;
    UIView *container = gLastHybridContainer;
    if (!container) {
        id jsb = nil;
        @try { jsb = [gBridgeHandler valueForKey:@"jsBridge"]; } @catch (NSException *e) {}
        id hc = nil;
        @try { hc = [jsb valueForKey:@"hybridContainer"]; } @catch (NSException *e) {}
        if ([hc isKindOfClass:[UIView class]]) container = (UIView *)hc;
    }
    if (!container) container = APFudaiFindHybridContainer(join);
    if (!container) {
        APLog(@"fudai: bridge comment no container");
        static BOOL logged = NO;
        if (!logged) {
            logged = YES;
            NSMutableArray<NSString *> *chain = [NSMutableArray array];
            for (UIView *v = join; v; v = v.superview) {
                [chain addObject:NSStringFromClass([v class])];
                if (chain.count >= 15) break;
            }
            NSMutableSet<NSString *> *lset = [NSMutableSet set];
            for (UIWindow *win in APAllWindows()) {
                APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
                    NSString *cn = NSStringFromClass([v class]);
                    if ([cn containsString:@"Lynx"] || [cn containsString:@"Hybrid"]) [lset addObject:cn];
                });
            }
            Protocol *proto = NSProtocolFromString(@"IESLiveHybridContainerProtocol");
            NSMutableArray<NSString *> *pm = [NSMutableArray array];
            if (proto) {
                unsigned int pn = 0;
                struct objc_method_description *pms = protocol_copyMethodDescriptionList(proto, NO, YES, &pn);
                for (unsigned int i = 0; i < pn && i < 30; i++) if (pms[i].name) [pm addObject:NSStringFromSelector(pms[i].name)];
                if (pms) free(pms);
            }
            APLog(@"fudai: container proto=%d methods=[%@] chain=[%@] lynx=[%@]",
                  proto != nil, [pm componentsJoinedByString:@","],
                  [chain componentsJoinedByString:@","],
                  [[lset allObjects] componentsJoinedByString:@","]);
        }
        return NO;
    }
    NSDictionary *params = @{@"type": @"text", @"content": content, @"sender": @"",
                             @"request_source": @"super_lottery", @"version": @"1",
                             @"room_id": gFudaiRoomId ?: @""};
    void *raw = (__bridge void *)rawBlk;
    void (^blk)(id, id, id) = (__bridge void (^)(id, id, id))raw;
    void (^cb)(long long, id) = ^(long long code, id result) {
        APLog(@"fudai: bridge comment cb code=%lld result=%@", code, result);
        if (code == 1) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ APReopenLotteryPanel(); });
        }
    };
    APLog(@"fudai: bridge comment call container=%@ room=%@", NSStringFromClass([container class]), gFudaiRoomId ?: @"?");
    blk(container, params, cb);
    return YES;
}

static void APFudaiCollectNested(id root, int depth, NSMutableSet *seen, NSMutableArray *out) {
    if (!root || depth < 0 || seen.count > 400) return;
    NSNumber *key = @((uintptr_t)(__bridge void *)root);
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    if ([root isKindOfClass:[NSString class]] || [root isKindOfClass:[NSNumber class]] ||
        [root isKindOfClass:[NSData class]] || [root isKindOfClass:[NSArray class]] ||
        [root isKindOfClass:[NSDictionary class]] || [root isKindOfClass:[NSSet class]]) return;
    SEL sv = NSSelectorFromString(@"setVolume:");
    SEL sm = NSSelectorFromString(@"setMuted:");
    SEL gv = NSSelectorFromString(@"volume");
    if (([root respondsToSelector:sv] && [root respondsToSelector:gv]) || [root respondsToSelector:sm]) {
        if (![out containsObject:root]) [out addObject:root];
    }
    if (depth == 0) return;
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList([root class], &n);
    if (!ivs) return;
    for (unsigned int i = 0; i < n && i < 80; i++) {
        const char *te = ivar_getTypeEncoding(ivs[i]);
        if (!te || te[0] != '@') continue;
        id val = nil;
        @try { val = object_getIvar(root, ivs[i]); } @catch (NSException *e) {}
        if (val) APFudaiCollectNested(val, depth - 1, seen, out);
    }
    free(ivs);
}

static BOOL APFudaiFindTextContaining(NSString *needle) {
    __block BOOL hit = NO;
    for (UIWindow *win in APAllWindows()) {
        if (hit) break;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (hit) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (t.length && [t containsString:needle]) { hit = YES; *stop = YES; }
        });
    }
    return hit;
}

static BOOL APFudaiConditionDone(void) {
    return APFudaiFindTextContaining(@"已达成") || APFudaiFindTextContaining(@"参与成功") ||
           APFudaiFindTextContaining(@"等待开奖");
}

static BOOL APFudaiMuted(void) {
    return APFudaiFindTextContaining(@"已被禁言") || APFudaiFindTextContaining(@"禁言中");
}

// 福袋/红包结果弹窗：标题可能是图片，所以按钮文字（我知道了/知道了）也要能触发
static BOOL APFudaiResultPopupVisible(void) {
    if (APFudaiFindTextContaining(@"未中奖") || APFudaiFindTextContaining(@"恭喜抽中") ||
        APFudaiFindTextContaining(@"与红包擦肩而过") || APFudaiFindTextContaining(@"下次抓住咯") ||
        APFudaiFindTextContaining(@"好运在路上") || APFudaiFindTextContaining(@"本轮")) return YES;
    for (UIWindow *win in APAllWindows()) {
        __block BOOL hit = NO;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (hit) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (!t.length || t.length > 12) return;
            NSString *tt = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([tt isEqualToString:@"我知道了"] || [tt isEqualToString:@"知道了"]) {
                CGRect f = [v convertRect:v.bounds toView:nil];
                if (f.size.width >= 20 && f.size.height >= 16) { hit = YES; *stop = YES; }
            }
        });
        if (hit) return YES;
    }
    if (APFudaiFindA11y(@[@"我知道了", @"知道了"], 0.20)) return YES;
    return NO;
}

static NSString *APFudaiLastCommentKey = nil;

static NSString *APFudaiFindConditionContent(void) {
    __block NSString *res = nil;
    for (UIWindow *win in APAllWindows()) {
        if (res) break;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (res) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (!t.length) return;
            NSRange r1 = [t rangeOfString:@"发送评论:"];
            NSRange r2 = [t rangeOfString:@"发送评论："];
            NSRange r = r1.location != NSNotFound ? r1 : r2;
            if (r.location == NSNotFound) return;
            NSString *c = [[t substringFromIndex:r.location + r.length] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (c.length >= 1) res = c;
        });
    }
    return res;
}

static UIView *APFudaiFindJoin(void) {
    NSArray<NSString *> *keys = APFudaiJoinKeys();
    __block UIView *best = nil;
    __block NSInteger bestScore = -100000;
    for (UIWindow *win in APAllWindows()) {
        CGFloat H = win.bounds.size.height;
        CGFloat minY = H * 0.30;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            NSString *t = APFudaiText(v);
            if (!APMatchAny(t, keys)) return;
            if (t.length > 24) return;
            if ([t containsString:@"："] || [t containsString:@":"]) return;
            if ([t containsString:@"荣誉等级"] || [t containsString:@"勋章"] || [t containsString:@"送出"]) return;
            {
                BOOL inMsg = NO;
                for (UIView *a = v; a; a = a.superview) {
                    NSString *an = NSStringFromClass([a class]);
                    if ([an containsString:@"Message"] || [an containsString:@"Comment"] || [an containsString:@"Chat"] || [an containsString:@"Gift"]) { inMsg = YES; break; }
                }
                if (inMsg) return;
            }
            CGRect f = [v convertRect:v.bounds toView:nil];
            if (f.size.width < 8 || f.size.height < 8) return;
            CGFloat cy = CGRectGetMidY(f);
            if (cy < minY) return;
            NSInteger score = 0;
            UIView *c = v;
            for (int i = 0; i < 6 && c; i++) {
                if ([c isKindOfClass:[UIControl class]]) { score += 1000; break; }
                c = c.superview;
            }
            score += (NSInteger)(cy / MAX(H, 1.0) * 200.0);
            if (f.size.width * f.size.height > 80000) score -= 150;
            if (score > bestScore) { bestScore = score; best = v; }
        });
    }
    if (best) return best;

    // 无障碍元素兜底（Lynx/H5 面板），同样扫描全部窗口
    __block UIView *a11yHit = nil;
    for (UIWindow *win in APAllWindows()) {
        CGFloat minY = win.bounds.size.height * 0.30;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (a11yHit) { *stop = YES; return; }
            NSArray *els = v.accessibilityElements;
            if (![els isKindOfClass:[NSArray class]] || !els.count) return;
            for (id el in els) {
                if (![el respondsToSelector:@selector(accessibilityLabel)] ||
                    ![el respondsToSelector:@selector(accessibilityFrame)]) continue;
                NSString *label = [el accessibilityLabel];
                if (!APMatchAny(label, keys)) continue;
                if (label.length > 24 || [label containsString:@"："] || [label containsString:@":"] ||
                    [label containsString:@"荣誉等级"] || [label containsString:@"勋章"]) continue;
                CGRect fr = [(id)el accessibilityFrame];
                if (fr.size.width < 8 || fr.size.height < 8) continue;
                if (CGRectGetMidY(fr) < minY) continue;
                CGPoint sp = CGPointMake(CGRectGetMidX(fr), CGRectGetMidY(fr));
                CGPoint local = CGPointMake(sp.x - win.frame.origin.x, sp.y - win.frame.origin.y);
                UIView *hit = [win hitTest:local withEvent:nil];
                if (hit) { a11yHit = hit; *stop = YES; return; }
            }
        });
        if (a11yHit) break;
    }
    if (a11yHit) return a11yHit;
    a11yHit = APFudaiFindA11y(keys, 0.30);
    return a11yHit;
}

// 找左上角福袋入口。类名子串 LotteryFloatingView 覆盖：
//   IESLiveLotteryFloatingView（41.7 实测仍在）
//   AWELiveCommercialLotteryFloatingView（团购福袋）
// 兜底：上半屏文字「福袋」/「关注领取」/「领取」
static UIView *APFudaiFindEntry(void) {
    NSArray<UIWindow *> *wins = APAllWindows();
    __block UIView *found = nil;
    for (UIWindow *win in wins) {
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (found) { *stop = YES; return; }
            NSString *cn = NSStringFromClass([v class]);
            if ([cn containsString:@"LotteryFloatingView"] ||
                [cn containsString:@"RedEnvelopeLynxView"]) { found = v; *stop = YES; return; }
            if ([cn containsString:@"ConfigurableShortTouchView"]) {
                NSString *t = APFudaiText(v);
                if (t.length && [t containsString:APU8S(kU8_Bag)]) { found = v; *stop = YES; }
            }
        });
        if (found) break;
    }
    if (found) {
        @try {
            id btn = [found valueForKey:@"lotteryButton"];
            if ([btn isKindOfClass:[UIView class]] && !((UIView *)btn).hidden &&
                ((UIView *)btn).alpha > 0.01) return (UIView *)btn;
        } @catch (NSException *e) {}
        return found;
    }

    NSArray<NSString *> *textKeys = @[APU8S(kU8_Bag), APU8S(kU8_FollowClaim), APU8S(kU8_Claim)];
    for (UIWindow *win in wins) {
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (found) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (!APMatchAny(t, textKeys)) return;
            CGRect f = [v convertRect:v.bounds toView:nil];
            if (f.size.width < 8 || f.size.height < 8) return;
            if (CGRectGetMidY(f) < win.bounds.size.height * 0.5) {
                UIView *st = nil;
                for (UIView *a = v; a; a = a.superview) {
                    NSString *an = NSStringFromClass([a class]);
                    if ([an containsString:@"ConfigurableShortTouchView"]) { st = a; break; }
                }
                found = st ?: v; *stop = YES;
            }
        });
        if (found) break;
    }
    if (found) return found;
    return APFudaiFindA11y(textKeys, 0.0);
}

// 诊断：每 10s 打一次窗口/视图信息，确认入口到底长什么样
// 把完整视图树写到文件（限制行数），用于定位福袋入口的真实类名/文案
static void APFudaiDumpTree(void) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - last < 30.0) return;
    last = now;

    NSMutableString *out = [NSMutableString stringWithCapacity:200000];
    [out appendFormat:@"== topVC=%@\n", NSStringFromClass([APTopVC() class])];
    NSArray<UIWindow *> *wins = APAllWindows();
    [out appendFormat:@"== windows=%ld\n", (long)wins.count];
    __block NSInteger total = 0;
    for (UIWindow *win in wins) {
        [out appendFormat:@"WINDOW %@ frame=%@\n", NSStringFromClass([win class]), NSStringFromCGRect(win.frame)];
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (total > 3000) { *stop = YES; return; }
            total++;
            NSString *t = APFudaiText(v);
            if (t.length > 48) t = [t substringToIndex:48];
            [out appendFormat:@"  %@%@ %@ %@\n", NSStringFromClass([v class]),
                  v.hidden ? @"(H)" : @"", t.length ? t : @"-",
                  CGRectIsNull(v.window.bounds) ? @"-" : NSStringFromCGRect([v convertRect:v.bounds toView:nil])];
        });
    }
    [out appendFormat:@"== total=%ld\n", (long)total];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"DYYYAPFix-tree.txt"];
    NSError *err = nil;
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err];
    APLog(@"fudai-tree written lines=%ld err=%@", (long)total, err ? err.localizedDescription : @"-");
}

// 一次性 dump 关键类的方法/字段，用于摸清 LynxTextView 等自绘控件的文本入口
// 递归打印对象的类名 + 字段值，用于摸清 LynxUIText / 福袋 item 的数据结构
static NSString *APFudaiDesc(id obj, int depth) {
    if (!obj) return @"nil";
    if (depth > 2) return NSStringFromClass([obj class]);
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    if (![obj isKindOfClass:[NSObject class]]) return @"?";
    NSMutableString *out = [NSMutableString stringWithFormat:@"%@{", NSStringFromClass([obj class])];
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList([obj class], &n);
    for (unsigned int i = 0; i < n && i < 40; i++) {
        const char *nm = ivar_getName(ivs[i]);
        const char *tp = ivar_getTypeEncoding(ivs[i]);
        if (!nm || !tp) continue;
        if (tp[0] == '@') {
            id v = object_getIvar(obj, ivs[i]);
            [out appendFormat:@" %s=%@;", nm, v ? APFudaiDesc(v, depth + 1) : @"nil"];
        } else if (tp[0] == 'q' || tp[0] == 'Q' || tp[0] == 'i' || tp[0] == 'I' || tp[0] == 'd' || tp[0] == 'B' || tp[0] == 'c') {
            @try {
                id v = [obj valueForKey:[NSString stringWithUTF8String:nm]];
                [out appendFormat:@" %s=%@;", nm, v ?: @"?"];
            } @catch (NSException *e) {}
        }
    }
    free(ivs);
    [out appendString:@"}"];
    return out;
}

static void APFudaiDumpRuntime(void) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - last < 20.0) return;
    last = now;

    // 1) 快捷入口 cell 的 item
    Class cellCls = NSClassFromString(@"IESLiveShortTouchActionCell");
    if (cellCls) {
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (UIWindow *win in APAllWindows()) {
            APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
                if (![v isKindOfClass:cellCls]) return;
                @try {
                    id item = [v valueForKey:@"item"];
                    NSString *d = APFudaiDesc(item, 0);
                    if (d.length && d.length < 800 && ![seen containsObject:d]) {
                        [seen addObject:d];
                        APLog(@"fudai-item: %@", d);
                    }
                } @catch (NSException *e) {}
            });
        }
    }

    // 1b) 快捷入口的数据源
    Class viewCls = NSClassFromString(@"IESLiveShortTouchActionView");
    if (viewCls) {
        for (UIWindow *win in APAllWindows()) {
            APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
                if (![v isKindOfClass:viewCls]) return;
                @try {
                    id ds = [v valueForKey:@"dataSource"];
                    APLog(@"fudai-shorttouch-ds: %@", APFudaiDesc(ds, 0));
                    *stop = YES;
                } @catch (NSException *e) {}
            });
        }
    }

    // 2) LynxTextView 的文本载体
    Class tvCls = NSClassFromString(@"LynxTextView");
    if (tvCls) {
        static NSInteger dumped = 0;
        for (UIWindow *win in APAllWindows()) {
            APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
                if (dumped >= 3) { *stop = YES; return; }
                if (![v isKindOfClass:tvCls]) return;
                @try {
                    id ui = [v valueForKey:@"ui"];
                    id tr = [v valueForKey:@"textRenderer"];
                    id text = [v valueForKey:@"text"];
                    APLog(@"fudai-lynxtext: text=%@ ui=%@ tr=%@", APFudaiDesc(text, 0),
                          APFudaiDesc(ui, 0), APFudaiDesc(tr, 0));
                    dumped++;
                } @catch (NSException *e) { APLog(@"fudai-lynxtext err=%@", e.name); }
            });
        }
    }
}

// dump 协议方法列表（找 IESLiveConfigurableShortTouchViewDelegate 的点击回调名）
static void APFudaiDumpProtocols(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    NSArray<NSString *> *names = @[@"IESLiveConfigurableShortTouchViewDelegate",
                                   @"IESLiveShortTouchActionScrollDelegate"];
    for (NSString *name in names) {
        Protocol *p = NSProtocolFromString(name);
        if (!p) { APLog(@"fudai-proto: %@ NOT FOUND", name); continue; }
        unsigned int n = 0;
        struct objc_method_description *ms = protocol_copyMethodDescriptionList(p, YES, YES, &n);
        NSMutableArray<NSString *> *arr = [NSMutableArray array];
        for (unsigned int i = 0; i < n && i < 60; i++) {
            const char *sel = sel_getName(ms[i].name);
            if (sel) [arr addObject:[NSString stringWithUTF8String:sel]];
        }
        if (ms) free(ms);
        APLog(@"fudai-proto: %@ required=[%@]", name, [arr componentsJoinedByString:@","]);
    }
}

static void APFudaiDumpClassInfo(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    NSArray<NSString *> *names = @[@"LynxTextView", @"IESLiveShortTouchActionCell",
                                   @"IESLiveShortTouchActionView", @"IESLiveBottomShortcutButton",
                                   @"AnnieLiveBizAnnieXCardView", @"BDXLynxView", @"LynxView",
                                   @"IESLiveConfigurableShortTouchView", @"IESLiveConfigurableShortTouchModel",
                                   @"IESLiveShortTouchItem", @"IESLiveShortTouchActionDataSource",
                                   @"IESLiveConfigurableShortTouchFragment", @"IESLiveShortTouchActionFragment",
                                   @"IESLiveLotteryRouter", @"IESLiveLotteryFragment", @"IESLiveLotteryStore",
                                   @"IESLiveLotteryActionMethodImpl", @"IESLiveLotteryPiperHandler",
                                   @"IESLiveLotteryActionParamModel", @"IESLiveLotteryFloatingView",
                                   @"IESLiveLotteryApi", @"IESLiveLotteryConfig",
                                   @"IESLiveCommentEntryView", @"IESLiveCommentEntryContainer",
                                   @"IESLivePublicScreenAPI", @"IESLivePublicScreenService",
                                   @"HTSLiveCommentApi", @"HTSLiveCommentFragment",
                                   @"IESLiveCommentEntryRouter",
                                   @"IESLiveLocalLifePiperHandler", @"IESLiveCommonPiperHandler",
                                   @"IESLiveLotteryPiperHandler", @"IESLiveCommentEntryStore",
                                   @"HTSLiveCommentStore",
                                   @"IESLiveURLSchemaHandlerImpl", @"IESLiveInternalRouterImpl",
                                   @"IESLiveCommunityBaseJSBridgeHandler", @"IESLiveAnnieJSBridgeHandler",
                                   @"LynxTouchHandler", @"LynxEventEmitter", @"LynxTemplateRender",
                                   @"LynxUIView"];
    for (NSString *name in names) {
        Class c = NSClassFromString(name);
        if (!c) { APLog(@"fudai-cls: %@ NOT FOUND", name); continue; }
        unsigned int n = 0;
        Method *ms = class_copyMethodList(c, &n);
        NSMutableArray<NSString *> *mn = [NSMutableArray array];
        for (unsigned int i = 0; i < n && i < 120; i++) [mn addObject:NSStringFromSelector(method_getName(ms[i]))];
        free(ms);
        unsigned int vn = 0;
        Ivar *iv = class_copyIvarList(c, &vn);
        NSMutableArray<NSString *> *ivn = [NSMutableArray array];
        for (unsigned int i = 0; i < vn && i < 60; i++) {
            const char *nm = ivar_getName(iv[i]);
            const char *tp = ivar_getTypeEncoding(iv[i]);
            [ivn addObject:[NSString stringWithFormat:@"%s:%s", nm ?: "?", tp ?: "?"]];
        }
        free(iv);
        APLog(@"fudai-cls: %@ methods=[%@] ivars=[%@]", name,
              [mn componentsJoinedByString:@","], [ivn componentsJoinedByString:@","]);
        if ([name isEqualToString:@"IESLiveCommunityBaseJSBridgeHandler"] ||
            [name isEqualToString:@"IESLiveAnnieJSBridgeHandler"]) {
            Method *ms2 = class_copyMethodList(c, &n);
            for (unsigned int i = 0; i < n; i++) {
                const char *selName = sel_getName(method_getName(ms2[i]));
                if (selName && strstr(selName, "omment")) {
                    APLog(@"fudai-enc: %@ %s => %s", name, selName, method_getTypeEncoding(ms2[i]));
                }
            }
            free(ms2);
        }
    }
}

static void APFudaiDiag(BOOL foundJoin, BOOL foundEntry) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - last < 10.0) return;
    last = now;
    NSArray<UIWindow *> *wins = APAllWindows();
    NSMutableSet<NSString *> *lotteryClasses = [NSMutableSet set];
    NSMutableOrderedSet<NSString *> *texts = [NSMutableOrderedSet orderedSet];
    for (UIWindow *win in wins) {
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            NSString *cn = NSStringFromClass([v class]);
            if ([cn rangeOfString:@"Lottery" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [cn rangeOfString:@"Floating" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [cn rangeOfString:@"Chest" options:NSCaseInsensitiveSearch].location != NSNotFound)
                [lotteryClasses addObject:cn];
            NSString *t = APFudaiText(v);
            if (t.length && t.length < 20 && ([t containsString:APU8S(kU8_Bag)] ||
                [t containsString:APU8S(kU8_FollowClaim)] || [t containsString:APU8S(kU8_Claim)]))
                [texts addObject:t];
        });
    }
    NSMutableArray<NSString *> *winDesc = [NSMutableArray array];
    for (UIWindow *w in wins) [winDesc addObject:NSStringFromClass([w class])];
    NSMutableArray<NSString *> *subs = [NSMutableArray array];
    UIWindow *w0 = wins.firstObject;
    for (UIView *sv in w0.subviews) {
        NSString *cn = NSStringFromClass([sv class]);
        if ([sv isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)sv;
            cn = [NSString stringWithFormat:@"UILabel(%@)", l.text.length ? l.text : @"-"];
        }
        [subs addObject:cn.length ? cn : @"?"];
        if (subs.count >= 8) break;
    }
    APLog(@"fudai-diag: wins=%ld[%@] top=%@ subviews=[%@] visited=%ld join=%d entry=%d lotteryClasses=[%@] texts=[%@]",
          (long)wins.count, [winDesc componentsJoinedByString:@","],
          NSStringFromClass([APTopVC() class]), [subs componentsJoinedByString:@","],
          (long)gFudaiWalkLastCount, foundJoin, foundEntry,
          [[lotteryClasses allObjects] componentsJoinedByString:@","],
          [[texts array] componentsJoinedByString:@"|"]);
}

static UIView *APFudaiFindLynxView(UIView *v) {
    for (UIView *a = v; a; a = a.superview) {
        if ([a respondsToSelector:NSSelectorFromString(@"sendTouchEvent:")]) return a;
    }
    return nil;
}

static BOOL APFudaiLynxTap(UIView *join) {
    UIView *lv = APFudaiFindLynxView(join);
    if (!lv) { APLog(@"fudai: lynxtap no lynxview"); return NO; }
    CGPoint c = CGPointMake(CGRectGetMidX(join.bounds), CGRectGetMidY(join.bounds));
    CGPoint pt = [join convertPoint:c toView:lv];
    id tr = nil;
    @try { tr = [lv valueForKey:@"templateRender"]; } @catch (NSException *e) {}
    if (!tr) { APLog(@"fudai: lynxtap no templateRender on %@", NSStringFromClass([lv class])); return NO; }
    id tgt = nil;
    SEL hts = NSSelectorFromString(@"hitTestInEventHandler:withEvent:");
    if ([tr respondsToSelector:hts]) {
        @try {
            tgt = ((id (*)(id, SEL, CGPoint, UIEvent *))objc_msgSend)(tr, hts, pt, nil);
        } @catch (NSException *e) { APLog(@"fudai: lynxtap hit err=%@", e.name); }
    }
    NSInteger sign = -1;
    SEL sigs = NSSelectorFromString(@"signature");
    if (tgt && [tgt respondsToSelector:sigs]) {
        sign = ((NSInteger (*)(id, SEL))objc_msgSend)(tgt, sigs);
    }
    APLog(@"fudai: lynxtap lv=%@ pt={%.1f,%.1f} target=%@ sign=%ld",
          NSStringFromClass([lv class]), pt.x, pt.y,
          tgt ? NSStringFromClass([tgt class]) : @"nil", (long)sign);
    if (sign < 0) return NO;
    Class tc = NSClassFromString(@"LynxTouchEvent");
    if (!tc) { APLog(@"fudai: lynxtap no LynxTouchEvent"); return NO; }
    id ev = nil;
    SEL inits = NSSelectorFromString(@"initWithName:targetTag:touchPoint:");
    if ([tc instancesRespondToSelector:inits]) {
        id allocObj = ((id (*)(id, SEL))objc_msgSend)(tc, NSSelectorFromString(@"alloc"));
        ev = ((id (*)(id, SEL, NSString *, NSInteger, CGPoint))objc_msgSend)(allocObj, inits, @"tap", sign, pt);
    }
    if (!ev) { APLog(@"fudai: lynxtap event init failed"); return NO; }
    SEL sts = NSSelectorFromString(@"sendTouchEvent:");
    if ([lv respondsToSelector:sts]) {
        ((void (*)(id, SEL, id))objc_msgSend)(lv, sts, ev);
        APLog(@"fudai: lynxtap sent sign=%ld", (long)sign);
        return YES;
    }
    SEL geps = NSSelectorFromString(@"getEngineProxy");
    if ([tr respondsToSelector:geps]) {
        id ep = ((id (*)(id, SEL))objc_msgSend)(tr, geps);
        SEL ssts = NSSelectorFromString(@"sendSyncTouchEvent:");
        if (ep && [ep respondsToSelector:ssts]) {
            ((void (*)(id, SEL, id))objc_msgSend)(ep, ssts, ev);
            APLog(@"fudai: lynxtap sent via proxy sign=%ld", (long)sign);
            return YES;
        }
    }
    return NO;
}

static void APFudaiDumpVisibleTexts(BOOL force) {
    static NSTimeInterval lastDump = 0;
    NSTimeInterval now = CACurrentMediaTime();
    if (!force && now - lastDump < 15.0) return;
    lastDump = now;
    NSMutableString *out = [NSMutableString string];
    for (UIWindow *win in APAllWindows()) {
        [out appendFormat:@"=== WIN %@ %@\n", NSStringFromClass([win class]), NSStringFromCGRect(win.frame)];
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (v.hidden || v.alpha < 0.01) return;
            CGRect f = [v convertRect:v.bounds toView:nil];
            if (f.size.width < 4 || f.size.height < 4) return;
            NSString *t = APFudaiText(v);
            if (!t.length) return;
            if (t.length > 60) t = [t substringToIndex:60];
            [out appendFormat:@"%@ | %.0f,%.0f %.0fx%.0f | %@\n", NSStringFromClass([v class]), f.origin.x, f.origin.y, f.size.width, f.size.height, t];
            if (out.length > 150000) { *stop = YES; }
        });
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"DYYYAPFix-texts.txt"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    APLog(@"fudai: visible texts dumped len=%ld", (long)out.length);
}

static BOOL APFudaiLynxTapAtWindowPoint(CGPoint wp) {
    for (UIWindow *win in APAllWindows()) {
        __block UIView *lv = nil;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (lv) { *stop = YES; return; }
            if (![v respondsToSelector:NSSelectorFromString(@"sendTouchEvent:")]) return;
            CGPoint pt = [win convertPoint:wp toView:v];
            if (CGRectContainsPoint(v.bounds, pt)) { lv = v; *stop = YES; }
        });
        if (!lv) continue;
        CGPoint pt = [win convertPoint:wp toView:lv];
        id tr = nil;
        @try { tr = [lv valueForKey:@"templateRender"]; } @catch (NSException *e) {}
        if (!tr) continue;
        id tgt = nil;
        SEL hts = NSSelectorFromString(@"hitTestInEventHandler:withEvent:");
        if ([tr respondsToSelector:hts]) {
            @try { tgt = ((id (*)(id, SEL, CGPoint, UIEvent *))objc_msgSend)(tr, hts, pt, nil); } @catch (NSException *e) {}
        }
        NSInteger sign = -1;
        SEL sigs = NSSelectorFromString(@"signature");
        if (tgt && [tgt respondsToSelector:sigs]) sign = ((NSInteger (*)(id, SEL))objc_msgSend)(tgt, sigs);
        APLog(@"fudai: lynxtapPt lv=%@ pt={%.1f,%.1f} sign=%ld", NSStringFromClass([lv class]), pt.x, pt.y, (long)sign);
        if (sign < 0) continue;
        Class tc = NSClassFromString(@"LynxTouchEvent");
        id ev = nil;
        SEL inits = NSSelectorFromString(@"initWithName:targetTag:touchPoint:");
        if (tc && [tc instancesRespondToSelector:inits]) {
            id ao = ((id (*)(id, SEL))objc_msgSend)(tc, NSSelectorFromString(@"alloc"));
            ev = ((id (*)(id, SEL, NSString *, NSInteger, CGPoint))objc_msgSend)(ao, inits, @"tap", sign, pt);
        }
        if (!ev) continue;
        SEL sts = NSSelectorFromString(@"sendTouchEvent:");
        if ([lv respondsToSelector:sts]) {
            ((void (*)(id, SEL, id))objc_msgSend)(lv, sts, ev);
            return YES;
        }
    }
    return NO;
}

static UIView *APFudaiFindWinnerCloseButton(void) {
    __block UIView *found = nil;
    for (UIWindow *win in APAllWindows()) {
        if (found) break;
        CGFloat W = win.bounds.size.width;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (found) { *stop = YES; return; }
            NSString *cn = NSStringFromClass([v class]);
            if ([cn rangeOfString:@"ImageView"].location == NSNotFound) return;
            CGRect f = [v convertRect:v.bounds toView:nil];
            if (f.size.width < 20 || f.size.width > 50) return;
            if (f.size.height < 20 || f.size.height > 50) return;
            if (fabs(CGRectGetMidX(f) - W / 2.0) > 30.0) return;
            if (CGRectGetMidY(f) < 580.0) return;
            found = v; *stop = YES;
        });
    }
    return found;
}

static void APFudaiCloseResultPopup(void) {
    static NSTimeInterval lastTapAt = 0;
    static NSTimeInterval firstSeenAt = 0;
    if (!APFudaiResultPopupVisible()) { firstSeenAt = 0; return; }
    if (CACurrentMediaTime() - lastTapAt < 2.0) return;
    __block UIView *btn = nil;
    for (UIWindow *win in APAllWindows()) {
        if (btn) break;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (btn) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (!t.length) return;
            NSString *tt = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            BOOL isKnow = [t containsString:@"我知道了"] || [tt isEqualToString:@"知道了"];
            if (isKnow) {
                CGRect f = [v convertRect:v.bounds toView:nil];
                if (f.size.width >= 20 && f.size.height >= 16) { btn = v; *stop = YES; }
            }
        });
    }
    BOOL winner = APFudaiFindTextContaining(@"恭喜抽中") || APFudaiFindTextContaining(@"恭喜抽中福袋");
    if (!btn) {
        for (UIWindow *win in APAllWindows()) {
            if (btn) break;
            APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
                if (btn) { *stop = YES; return; }
                NSString *t = APFudaiText(v);
                if (!t.length || t.length > 12) return;
                NSString *tr = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                BOOL isClose = [tr isEqualToString:@"关闭"] || [tr isEqualToString:@"×"] ||
                               [tr isEqualToString:@"✕"] || [tr isEqualToString:@"X"] ||
                               [tr isEqualToString:@"x"] || [tr isEqualToString:@"close"];
                if (isClose) {
                    CGRect f = [v convertRect:v.bounds toView:nil];
                    if (f.size.width >= 16 && f.size.height >= 16) { btn = v; *stop = YES; }
                }
            });
        }
        if (!btn) btn = APFudaiFindWinnerCloseButton();
        if (!btn) btn = APFudaiFindA11y(@[@"我知道了", @"知道了"], 0.20);
        if (!btn) btn = APFudaiFindA11y(@[@"关闭"], 0.20);
        if (!btn) APFudaiDumpVisibleTexts(YES);
    }
    if (!btn) { firstSeenAt = 0; return; }
    if (firstSeenAt <= 0) {
        firstSeenAt = CACurrentMediaTime();
        APLog(@"fudai: result popup seen (%@), closing in 5s", winner ? @"winner" : @"lose");
        return;
    }
    if (CACurrentMediaTime() - firstSeenAt < 5.0) return;
    lastTapAt = CACurrentMediaTime();
    BOOL lynxOK = APFudaiLynxTap(btn);
    if (!lynxOK) {
        CGPoint wp = [btn convertPoint:CGPointMake(CGRectGetMidX(btn.bounds), CGRectGetMidY(btn.bounds)) toView:nil];
        lynxOK = APFudaiLynxTapAtWindowPoint(wp);
    }
    if (!lynxOK) APTapView(btn);
    gFudaiEntryTaps = 0;
    APLog(@"fudai: close popup %@ text=%@ lynx=%d", NSStringFromClass([btn class]), APFudaiText(btn), lynxOK);
}

// v4.21: 黄色优惠券临时入口自动抢
static UIView *APFudaiFindCouponEntry(void) {
    __block UIView *found = nil;
    for (UIWindow *win in APAllWindows()) {
        if (found) break;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (found) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (!t.length || t.length > 16 || ![t containsString:@"优惠券"]) return;
            BOOL inMsg = NO;
            for (UIView *a = v; a; a = a.superview) {
                NSString *an = NSStringFromClass([a class]);
                if ([an containsString:@"Message"] || [an containsString:@"Comment"] || [an containsString:@"Chat"]) { inMsg = YES; break; }
            }
            if (inMsg) return;
            UIView *st = v;
            for (UIView *a = v; a; a = a.superview) {
                if ([NSStringFromClass([a class]) containsString:@"ConfigurableShortTouchView"]) { st = a; break; }
            }
            found = st; *stop = YES;
        });
    }
    return found;
}
static void APFudaiLogVisibleTexts(NSString *tag) {
    NSMutableArray *arr = [NSMutableArray array];
    for (UIWindow *win in APAllWindows()) {
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            NSString *t = APFudaiText(v);
            if (!t.length || t.length > 40) return;
            [arr addObject:[NSString stringWithFormat:@"%@:%@", NSStringFromClass([v class]), t]];
            if (arr.count >= 60) *stop = YES;
        });
    }
    NSString *j = [arr componentsJoinedByString:@" | "];
    if (j.length > 1200) j = [j substringToIndex:1200];
    APLog(@"fudai: %@ visible=[%@]", tag, j);
}
static void APFudaiTapCouponClaim(void) {
    NSArray<NSString *> *keys = @[@"立即领取", @"领取优惠券", @"一键领取", @"点击领取", @"免费领取", @"立即抢券", @"立即抢", @"领取", @"抢券"];
    __block UIView *best = nil;
    for (UIWindow *win in APAllWindows()) {
        if (best) break;
        APFudaiWalk(win, ^(UIView *v, BOOL *stop) {
            if (best) { *stop = YES; return; }
            NSString *t = APFudaiText(v);
            if (!t.length || t.length > 12) return;
            NSString *cn = NSStringFromClass([v class]);
            if ([cn containsString:@"Banner"] || [cn containsString:@"Activity"]) return;
            if ([t containsString:@"每周"]) return;
            for (NSString *k in keys) {
                if ([t containsString:k]) { best = v; *stop = YES; return; }
            }
        });
    }
    if (!best) { APLog(@"fudai: coupon claim button not found"); APFudaiLogVisibleTexts(@"coupon-notfound"); return; }
    BOOL ok = APFudaiLynxTap(best);
    if (!ok) {
        CGPoint wp = [best convertPoint:CGPointMake(CGRectGetMidX(best.bounds), CGRectGetMidY(best.bounds)) toView:nil];
        ok = APFudaiLynxTapAtWindowPoint(wp);
    }
    if (!ok) ok = APTapView(best);
    APLog(@"fudai: coupon claim tap %@ text=%@ ok=%d", NSStringFromClass([best class]), APFudaiText(best), ok);
}
static NSTimeInterval gFudaiBackoffUntil = 0;
static void APFudaiCouponTick(void) {
    if (CACurrentMediaTime() < gFudaiBackoffUntil) return;
    static NSTimeInterval lastTap = 0;
    if (CACurrentMediaTime() - lastTap < 25.0) return;
    UIView *cv = APFudaiFindCouponEntry();
    if (!cv) return;
    lastTap = CACurrentMediaTime();
    BOOL ok = APShortTouchClick(cv);
    APLog(@"fudai: coupon entry tapped ok=%d class=%@", ok, NSStringFromClass([cv class]));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        APFudaiTapCouponClaim();
    });
}

static void APFudaiTick(void) {
    static NSTimeInterval lastEntryTap = 0;
    static NSTimeInterval lastJoinTap = 0;
    static UIView *lastEntry = nil;
    static NSTimeInterval lastScan = 0;

    if (!APFudaiAutoEnabled()) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    NSTimeInterval scanNow = CACurrentMediaTime();
    if (scanNow - lastScan < 1.0) return;
    lastScan = scanNow;

    if (CACurrentMediaTime() < gFudaiBackoffUntil) return;
    if (APFudaiFindTextContaining(@"太火") || APFudaiFindTextContaining(@"火爆") || APFudaiFindTextContaining(@"请稍候") ||
        APFudaiFindTextContaining(@"请稍后尝试") || APFudaiFindTextContaining(@"稍候再试") || APFudaiFindTextContaining(@"稍后再试")) {
        gFudaiBackoffUntil = CACurrentMediaTime() + 600.0;
        APLog(@"fudai: rate-limited prompt detected, backoff 600s");
        return;
    }
    {
        static BOOL dumpedSettingVM = NO;
        if (!dumpedSettingVM) {
            id top = APTopVC();
            NSString *tn = NSStringFromClass([top class]);
            if ([tn containsString:@"AWEVideoPlaySetting"]) {
                dumpedSettingVM = YES;
                id vm = nil;
                @try { vm = [top valueForKey:@"viewModel"]; } @catch (NSException *e) {}
                if (vm) APFudaiDumpMethodNames([vm class], @"play-setting-vm");
                APLog(@"fudai: play-setting top=%@ vm=%@", tn, vm ? NSStringFromClass([vm class]) : @"nil");
            }
        }
    }
    APFudaiCouponTick();
    // 一次性诊断：无论福袋面板是否已打开都要拿到类信息/桥方法
    APFudaiDumpClassInfo();
    APFudaiDumpVisibleTexts(NO);

    if ((gFudaiDrawAt > 0 && gFudaiDrawAt - CACurrentMediaTime() <= 1.0) || APFudaiResultPopupVisible()) {
        APFudaiCloseResultPopup();
    }

    UIView *join = APFudaiFindJoin();
    if (join) {
        gFudaiEntryTaps = 0;
        if (lastJoinTap > 0 && CACurrentMediaTime() - lastJoinTap < 50.0) return;
        lastJoinTap = CACurrentMediaTime();
        NSString *t = APFudaiText(join);
        NSString *cond = APFudaiFindConditionContent();
        APLog(@"fudai: join cond=%@ bridge=%d block=%d", cond ?: @"?", gBridgeHandler != nil, gCommentCallBlock != nil);
        // 只通过按钮自身的 Lynx tap 触发评论/参与，不直接调评论 API（避免刷屏被禁言）
        BOOL lynxOK = NO;
        if (APFudaiMuted()) {
            static BOOL loggedMuted = NO;
            if (!loggedMuted) { loggedMuted = YES; APLog(@"fudai: muted detected, skip comment"); }
        }
        {
            static NSString *lastLynxTapKey = nil;
            static NSInteger lynxTapCount = 0;
            static NSTimeInterval firstLynxTapAt = 0;
            static NSTimeInterval lastLynxTapAt = 0;
            NSString *lkey = [NSString stringWithFormat:@"%@|%@", gFudaiDrawId ?: @"", t ?: @""];
            if (![lastLynxTapKey isEqualToString:lkey]) {
                lastLynxTapKey = lkey;
                lynxTapCount = 0;
                firstLynxTapAt = CACurrentMediaTime();
            }
            BOOL isCommentBtn = ([t containsString:@"发送评论"] || [t containsString:@"发表评论"] || [t containsString:@"去评论"]);
            BOOL canTap = YES;
            if (isCommentBtn && APFudaiMuted()) canTap = NO;
            BOOL timeOK = (lastLynxTapAt == 0 || CACurrentMediaTime() - lastLynxTapAt > 12.0);
            BOOL retryOK = (lynxTapCount == 0) || (lynxTapCount < 2 && CACurrentMediaTime() - firstLynxTapAt > 30.0);
            if (canTap && timeOK && retryOK) {
                lynxTapCount++;
                lastLynxTapAt = CACurrentMediaTime();
                lynxOK = APFudaiLynxTap(join);
                APLog(@"fudai: lynxtap key=%@ attempt %ld ok=%d", lkey, (long)lynxTapCount, lynxOK);
                // v4.19: 抢福袋后不再自动静音（用户改用「静音:开/关」按钮的抖音自带「默认静音」设置）
            }
        }
        BOOL ok = lynxOK;
        if (!lynxOK) ok = APTapView(join);
        APLog(@"fudai: tap join %@ text=%@ ok=%d lynx=%d",
              NSStringFromClass([join class]), t.length ? t : @"-", ok, lynxOK);
        return;
    }

    UIView *entry = APFudaiFindEntry();
    APFudaiDumpRuntime();
    APFudaiDumpClassInfo();
    APInstallShortTouchHooks();
    {
        static BOOL lotteryHooked = NO;
        if (!lotteryHooked) {
            lotteryHooked = YES;
            Class cf = NSClassFromString(@"HTSLiveCommentFragment");
            if (cf) {
                Method cm = class_getInstanceMethod(cf, NSSelectorFromString(@"componentMount"));
                if (cm) {
                    gOrigCommentMount = method_setImplementation(cm, (IMP)APHookCommentMount);
                    APLog(@"fudai-hook: comment componentMount hooked (orig=%d)", gOrigCommentMount != NULL);
                }
                Method cs = class_getInstanceMethod(cf, NSSelectorFromString(@"sendComment:enterSource:requestSource:trackParams:completion:"));
                if (cs) {
                    APLog(@"fudai-hook: sendComment enc=%s", method_getTypeEncoding(cs));
                    gOrigSendCommentE = method_setImplementation(cs, (IMP)APHookSendCommentE);
                }
                Method csc = class_getInstanceMethod(cf, NSSelectorFromString(@"sendComment:commentContext:completion:"));
                if (csc) gOrigSendCommentCtx = method_setImplementation(csc, (IMP)APHookSendCommentCtx);
                Method psc = class_getInstanceMethod(cf, NSSelectorFromString(@"p_sendCommentWithCommentContext:completion:"));
                if (psc) gOrigPSendCtx = method_setImplementation(psc, (IMP)APHookPSendCtx);
                Class cst = NSClassFromString(@"HTSLiveCommentStore");
                if (cst) {
                    Method csm = class_getInstanceMethod(cst, NSSelectorFromString(@"sendCommentWithCommentContext:completion:"));
                    if (csm) {
                        APLog(@"fudai-hook: store sendComment enc=%s", method_getTypeEncoding(csm));
                        gOrigStoreSend = method_setImplementation(csm, (IMP)APHookStoreSend);
                    }
                }
                Class capi = NSClassFromString(@"HTSLiveCommentApi");
                if (capi) {
                    Method capm = class_getInstanceMethod(capi, NSSelectorFromString(@"sendCommentWithRequestModel:callBack:diContext:"));
                    if (capm) {
                        APLog(@"fudai-hook: api sendComment enc=%s", method_getTypeEncoding(capm));
                        gOrigApiSend = method_setImplementation(capm, (IMP)APHookApiSend);
                    }
                }
            }
            Class lf = NSClassFromString(@"IESLiveLotteryFragment");
            if (lf) {
                Method m = class_getInstanceMethod(lf, NSSelectorFromString(@"componentMount"));
                if (m) {
                    gOrigLotteryMount = method_setImplementation(m, (IMP)APHookLotteryMount);
                    APLog(@"fudai-hook: lottery componentMount hooked (orig=%d)", gOrigLotteryMount != NULL);
                }
                Method m2 = class_getInstanceMethod(lf, NSSelectorFromString(@"lotteryItemClick"));
                if (m2) {
                    gOrigLotteryItemClick = method_setImplementation(m2, (IMP)APHookLotteryItemClick);
                    APLog(@"fudai-hook: lottery lotteryItemClick hooked (orig=%d)", gOrigLotteryItemClick != NULL);
                }
                Method m3 = class_getInstanceMethod(lf, NSSelectorFromString(@"p_checkAuthorizationAndShowLotteryPanelWithParams:"));
                if (m3) gOrigCheckAuth = method_setImplementation(m3, (IMP)APHookCheckAuth);
                Method m4 = class_getInstanceMethod(lf, NSSelectorFromString(@"p_realOpenLotteryPanelWithParams:"));
                if (m4) gOrigRealOpen = method_setImplementation(m4, (IMP)APHookRealOpen);
                Method m5 = class_getInstanceMethod(lf, NSSelectorFromString(@"openLotteryPage"));
                if (m5) gOrigOpenPage = method_setImplementation(m5, (IMP)APHookOpenPage);
                Method m6 = class_getInstanceMethod(lf, NSSelectorFromString(@"lotteryItemDidClick"));
                if (m6) gOrigItemDidClick = method_setImplementation(m6, (IMP)APHookItemDidClick);
                Class am = NSClassFromString(@"IESLiveLotteryActionMethodImpl");
                if (am) {
                    Method m7 = class_getInstanceMethod(am, NSSelectorFromString(@"callWithParamModel:completionHandler:"));
                    if (m7) gOrigActionCall = method_setImplementation(m7, (IMP)APHookActionCall);
                }
                APLog(@"fudai-hook: lottery extras auth=%d open=%d page=%d didClick=%d",
                      gOrigCheckAuth != NULL, gOrigRealOpen != NULL, gOrigOpenPage != NULL, gOrigItemDidClick != NULL);
            }
            Class bh = NSClassFromString(@"IESLiveCommunityBaseJSBridgeHandler");
            if (bh) {
                Method mb = class_getInstanceMethod(bh, NSSelectorFromString(@"registerHandlerWithBridge:"));
                if (mb) gOrigBridgeRegister = method_setImplementation(mb, (IMP)APHookBridgeRegister);
                Method mc = class_getInstanceMethod(bh, NSSelectorFromString(@"commentCallHandler"));
                if (mc) gOrigCommentCallHandler = method_setImplementation(mc, (IMP)APHookCommentCallHandler);
                Method mo = class_getInstanceMethod(bh, NSSelectorFromString(@"openCommentPanel"));
                if (mo) gOrigOpenCommentPanel = method_setImplementation(mo, (IMP)APHookOpenCommentPanel);
                APLog(@"fudai-hook: bridge register=%d commentCall=%d openPanel=%d",
                      gOrigBridgeRegister != NULL, gOrigCommentCallHandler != NULL, gOrigOpenCommentPanel != NULL);
            }
        }
    }
    APFudaiDumpProtocols();
    APFudaiDiag(NO, entry != nil);
    APFudaiDumpTree();
    APFudaiDumpA11y();
    if (!entry) { gFudaiEntryTaps = 0; lastEntry = nil; return; }
    if (entry != lastEntry) { gFudaiEntryTaps = 0; lastEntry = entry; }
    if (gFudaiEntryTaps >= 1) return;
    if (lastEntryTap > 0 && CACurrentMediaTime() - lastEntryTap < 80.0) return;
    lastEntryTap = CACurrentMediaTime();
    gFudaiEntryTaps++;
    BOOL ok = APTapView(entry);
    APLog(@"fudai: tap entry #%ld %@ ok=%d", (long)gFudaiEntryTaps, NSStringFromClass([entry class]), ok);
}

#pragma mark - 时间轮询（不依赖任何通知）

static id APFindPlayerInstance(void) {
    if (!gPlayerClass) return nil;
    __block id found = nil;
    APWalkVC(APTopVC(), ^(UIViewController *vc) {
        if (!found && [vc isKindOfClass:gPlayerClass]) found = vc;
    });
    // 视图树里找不到时，沿 responder 链从信息流滚动视图往上找
    if (!found) {
        UIScrollView *sv = APFindFeedScrollView();
        id r = sv;
        int depth = 0;
        while (r && depth++ < 20) {
            if ([r isKindOfClass:gPlayerClass]) { found = r; break; }
            r = [r nextResponder];
        }
    }
    return found;
}

static void APPoll(void) {
    @autoreleasepool {
        static BOOL warned = NO;
        id player = APFindPlayerInstance();
        if (!player) {
            if (!warned && gPlayerClass) { APLog(@"poll: player class known but no instance"); warned = YES; }
            return;
        }
        double (*cpt)(id, SEL) = (double (*)(id, SEL))[player methodForSelector:NSSelectorFromString(@"currentPlaybackTime")];
        double (*dur)(id, SEL) = (double (*)(id, SEL))[player methodForSelector:NSSelectorFromString(@"duration")];
        if (!cpt || !dur) return;
        double cur = cpt(player, NSSelectorFromString(@"currentPlaybackTime"));
        double d = dur(player, NSSelectorFromString(@"duration"));
        if (d <= 0.5 || d > 7200) return;

        static double lastCur = -1;
        static int stallTicks = 0;
        if (cur >= d - 0.35) {
            stallTicks++;
            if (stallTicks == 4) {   // 0.5s * 4 = 2s 贴尾
                APLog(@"poll: reached end cur=%.2f dur=%.2f", cur, d);
                APOnFinish(@"poll-end");
            }
        } else if (fabs(cur - lastCur) < 0.01) {
            stallTicks = 0;
        } else {
            stallTicks = 0;
        }
        lastCur = cur;
    }
}

#pragma mark - 启动

__attribute__((constructor)) static void DYYYAPFixInit(void) {
    NSString *tmp = NSTemporaryDirectory();
    gLogPath = [tmp stringByAppendingPathComponent:@"DYYYAPFix.log"];
    gDumpPath = [tmp stringByAppendingPathComponent:@"DYYYAPFix-dump.txt"];
    gOrigIMPs = [NSMutableDictionary dictionary];
    gHooked = [NSMutableSet set];
    gSeenNotifs = [NSMutableSet set];
    gNotifOrder = [NSMutableArray array];
    gLock = [[NSLock alloc] init];

    NSString *app = [[NSBundle mainBundle] bundleIdentifier];
    APLog(@"==== DYYYAPFix v4.23 boot app=%@ ====", app);
    if (![app isEqualToString:@"com.ss.iphone.ugc.Aweme"]) return;

    APScanAll("ctor");
    APFudaiInstallAudioHooks();
    // 注意：通知嗅探、播放器探测、轮询计时器都不能放在 ctor 里。
    // ctor 阶段 dyld 还在跑镜像初始化，此时调用 class_getInstanceMethod
    // 会触发类的 +initialize / 方法决议，直接崩在启动阶段（v1.3 教训）。
    // 统一延到第一次主队列回调，那时 App 已起来。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                     APInstallNotifSniffer();
                     APScanAll("late-ctor");
                     APInstallEngineHook();
                     APFudaiInstallAudioHooks();
                     APFudaiInstallSessionHooks();
                     APFudaiInstallAVPlayerHook();
                     APFudaiInstallAudioEngineHook();
                     APFudaiDumpMuteClassNames();
                     APFudaiInstallDefaultsHooks();
                     APFudaiDumpEncodingsForClass(@"AWEVideoPlaySettingViewModel", @[@"switchMuteAweme:", @"updateMuteAweme", @"switchColdLaunchAdjustVolume:", @"updateColdLaunchAdjustSystemVolumeItem", @"switchBackgroundPlay:", @"switchAutoRotate:", @"switchVideoHDR:", @"viewDidLoad", @"sectionDataArray"]);
                     APFudaiDumpMuteImplMethods();
                     APFudaiDumpSettingVCs();
                     APFudaiInstallMutePlaybackHook();

                     [[NSNotificationCenter defaultCenter]
                         addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                     object:nil
                                      queue:[NSOperationQueue mainQueue]
                                 usingBlock:^(NSNotification *n) {
                                   APOnFinish(@"avplayer");
                                 }];
                     APLog(@"avplayer observer installed");

                     gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
                     dispatch_source_set_timer(gTimer,
                                               dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                               (uint64_t)(0.5 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
                     dispatch_source_set_event_handler(gTimer, ^{
                       @autoreleasepool {
                         APPoll();
                         APLiveTick();
                         APFudaiTick();
                         APFudaiTimerTick();
                       }
                     });
                     dispatch_resume(gTimer);
                     APLog(@"poll timer started (live limit %.0fs)", APLiveLimitSeconds());
                     APFudaiInstallToggle();
                     gBuiltinMuteOn = [[NSUserDefaults standardUserDefaults] boolForKey:@"DYYYAPFixBuiltinMute"];
                     APFudaiRefreshToggleUI();
                     if (APFudaiSetBuiltinMute(gBuiltinMuteOn)) {
                         APLog(@"fudai: boot sync builtin mute=%d", (int)gBuiltinMuteOn);
                     }
                     // 自检：启动 1.5s 后确认 tick 真的在跑
                     dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                                    dispatch_get_main_queue(), ^{
                                      APLog(@"tick selfcheck: ticks=%ld sv=%@",
                                            (long)gTickCount,
                                            APFindFeedScrollView() ? NSStringFromClass([APFindFeedScrollView() class]) : @"nil");
                                    });
                   });

    NSArray *delays = @[@3.0, @8.0, @20.0, @45.0];
    for (NSNumber *nd in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(nd.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ APScanAll("timer"); });
    }
}
