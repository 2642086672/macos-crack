#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

static NSDictionary *gMap;
static NSMutableDictionary *gCache;

static NSMutableSet *gSeen;

// 含汉字的文本已是译文，不再采集
static BOOL zh_isCJKText(NSString *s) {
    static NSCharacterSet *cjk;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cjk = [NSCharacterSet characterSetWithRange:NSMakeRange(0x4E00, 0x9FFF - 0x4E00 + 1)]; });
    return [s rangeOfCharacterFromSet:cjk].location != NSNotFound;
}
static NSAttributedString *ZH_ATTR(NSAttributedString *a);

static NSString *ZH(NSString *s) {
    if (!s || s.length == 0) return s;
    NSString *hit = gMap[s];
    if (hit) {
        if ([s containsString:@"Powerpack"] || [hit containsString:@"增强包"]) {
            FILE *f = fopen("/tmp/zh_hit_stack.txt", "a");
            if (f) {
                fprintf(f, "\n=== HIT: %s\n", [s UTF8String]);
                NSArray *st = [NSThread callStackSymbols];
                for (NSUInteger i = 0; i < st.count && i < 16; i++)
                    fprintf(f, "   %s\n", [st[i] UTF8String]);
                fclose(f);
            }
        }
        return hit;
    }
    // 采集未命中的界面文本，供完善词表
    if (s.length >= 2 && !zh_isCJKText(s)) {
        @synchronized(gSeen) {
            if (!gSeen) gSeen = [NSMutableSet new];
            if (![gSeen containsObject:s]) {
                [gSeen addObject:s];
                FILE *f = fopen("/tmp/al_strings.txt", "a");
                if (f) { fprintf(f, "%s\n", [s UTF8String]); fclose(f); }
            }
        }
    }
    // 带 * 的前缀规则
    if (s.length > 8) {
        for (NSString *k in gMap) {
            if ([k hasSuffix:@"*"]) {
                NSString *pre = [k substringToIndex:k.length - 1];
                if ([s hasPrefix:pre]) {
                    NSString *zh = [gMap[k] stringByReplacingOccurrencesOfString:@"*" withString:@""];
                    return [zh stringByAppendingString:[s substringFromIndex:pre.length]];
                }
            }
        }
    }
    return s;
}

static void fixFont(NSControl *c) {
    NSFont *f = c.font;
    if (!f) return;
    // Alfred 用西文字体渲染中文会出方块，换成系统字体（保留字号/字重）
    if ([[f fontName] rangeOfString:@"PingFang"].location == NSNotFound) {
        NSFont *nf = [NSFont systemFontOfSize:f.pointSize weight:NSFontWeightRegular];
        c.font = nf;
    }
}

@implementation NSTextField (ZH)
- (void)zh_setStringValue:(NSString *)v {
    NSString *t = ZH(v);
    [self zh_setStringValue:t];
    if (t != v) fixFont(self);
}
- (void)zh_setPlaceholderString:(NSString *)v {
    NSString *t = ZH(v);
    [self zh_setPlaceholderString:t];
    if (t != v) fixFont(self);
}
@end

@implementation NSButton (ZH)
- (void)zh_setTitle:(NSString *)v {
    NSString *t = ZH(v);
    [self zh_setTitle:t];
    if (t != v) fixFont(self);
}
@end

@implementation NSMenuItem (ZH)
- (void)zh_setTitle:(NSString *)v {
    NSString *t = ZH(v);
    [self zh_setTitle:t];
    if (t != v) {
        NSFont *f = [NSFont menuFontOfSize:0];
        self.attributedTitle = [[NSAttributedString alloc] initWithString:t
            attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:f.pointSize]}];
    }
}
@end

@implementation NSWindow (ZH)
- (void)zh_setTitle:(NSString *)v {
    [self zh_setTitle:ZH(v)];
}
@end

@implementation NSViewController (ZH)
- (void)zh_setTitle:(NSString *)v {
    [self zh_setTitle:ZH(v)];
}
@end

static void swz(Class c, SEL a, SEL b) {
    Method m1 = class_getInstanceMethod(c, a);
    Method m2 = class_getInstanceMethod(c, b);
    if (m1 && m2) method_exchangeImplementations(m1, m2);
}

static void zh_install_extra(void);
static void zh_install_draw(void);
static void zh_install_attr(void);

/* ── 视图树兜底（仅偏好设置进程）──
 * 偏好设置里有一批长句不经过上面任何 setter / 绘制 hook，
 * 所以定时遍历可见窗口，把只读控件上的英文按词表替换；
 * 未命中的原文记入 /tmp/al_walk.txt，供补充词条。
 * 可编辑控件（输入框、热键框）不处理，避免改掉用户输入。 */
static NSMutableSet *gWalkSeen;

static NSString *ZH_LOOKUP(NSString *s) {
    if (!s || s.length == 0 || !gMap) return nil;
    NSString *hit = gMap[s];
    if (hit) {
        if ([s containsString:@"Powerpack"] || [hit containsString:@"增强包"]) {
            FILE *f = fopen("/tmp/zh_hit_stack.txt", "a");
            if (f) {
                fprintf(f, "\n=== HIT: %s\n", [s UTF8String]);
                NSArray *st = [NSThread callStackSymbols];
                for (NSUInteger i = 0; i < st.count && i < 16; i++)
                    fprintf(f, "   %s\n", [st[i] UTF8String]);
                fclose(f);
            }
        }
        return hit;
    }
    if (s.length > 8) {
        for (NSString *k in gMap) {
            if ([k hasSuffix:@"*"]) {
                NSString *pre = [k substringToIndex:k.length - 1];
                if ([s hasPrefix:pre]) {
                    NSString *zh = [gMap[k] stringByReplacingOccurrencesOfString:@"*" withString:@""];
                    return [zh stringByAppendingString:[s substringFromIndex:pre.length]];
                }
            }
        }
    }
    return nil;
}

static void zh_log_unmatched(NSString *cls, NSString *s) {
    if (!gWalkSeen) gWalkSeen = [NSMutableSet new];
    if ([gWalkSeen containsObject:s]) return;
    [gWalkSeen addObject:s];
    NSString *esc = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    NSString *line = [NSString stringWithFormat:@"%@\t%@\n", cls, esc];
    FILE *f = fopen("/tmp/al_walk.txt", "a");
    if (f) { fputs([line UTF8String], f); fclose(f); }
}

static void zh_walk(NSView *v, int depth) {
    if (!v || depth > 40) return;
    if ([v isKindOfClass:[NSTextField class]] && ![v isKindOfClass:[NSComboBox class]]) {
        NSTextField *tf = (NSTextField *)v;
        NSString *s = tf.stringValue;
        if (!tf.isEditable && s.length >= 2 && !zh_isCJKText(s)) {
            NSString *t = ZH_LOOKUP(s);
            if (!t) {
                zh_log_unmatched(@"NSTextField", s);
            } else if (![t isEqualToString:s]) {
                [tf setStringValue:t];
                fixFont(tf);
            }
        }
    } else if ([v isKindOfClass:[NSPopUpButton class]]) {
        NSPopUpButton *p = (NSPopUpButton *)v;
        BOOL changed = NO;
        // 条目很多的是地区 / 键盘等配置列表，标题可能被设置逻辑当作标识，保持原样
        NSArray *items = p.numberOfItems <= 15 ? p.itemArray : @[];
        for (NSMenuItem *it in items) {
            NSString *s = it.title;
            if (s.length < 2 || zh_isCJKText(s)) continue;
            NSString *t = ZH_LOOKUP(s);
            if (!t) {
                zh_log_unmatched(@"NSMenuItem", s);
            } else if (![t isEqualToString:s]) {
                [it setTitle:t];
                changed = YES;
            }
        }
        if (changed) {
            [p synchronizeTitleAndSelectedItem];
            fixFont(p);
        }
    } else if ([v isKindOfClass:[NSButton class]]) {
        NSButton *b = (NSButton *)v;
        NSString *s = b.title;
        if (s.length >= 2 && !zh_isCJKText(s)) {
            NSString *t = ZH_LOOKUP(s);
            if (!t) {
                zh_log_unmatched(@"NSButton", s);
            } else if (![t isEqualToString:s]) {
                [b setTitle:t];
                fixFont(b);
            }
        }
    }
    for (NSView *sub in v.subviews) zh_walk(sub, depth + 1);
}

static void zh_install_walker(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (![bid isEqualToString:@"com.runningwithcrayons.Alfred-Preferences"]) return;
    [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        if (!NSApp) return;
        for (NSWindow *w in [NSApp windows]) {
            if (w.isVisible && w.contentView) zh_walk(w.contentView, 0);
        }
    }];
}

__attribute__((constructor)) static void zh_init(void) {
    NSString *p = @"/Applications/Alfred.app/Contents/Resources/zhmap.plist";
    gMap = [NSDictionary dictionaryWithContentsOfFile:p] ?: @{};
    NSLog(@"[zh] loaded %lu entries from %@", (unsigned long)gMap.count, p);
    swz([NSTextField class], @selector(setStringValue:), @selector(zh_setStringValue:));
    swz([NSTextField class], @selector(setPlaceholderString:), @selector(zh_setPlaceholderString:));
    swz([NSButton class], @selector(setTitle:), @selector(zh_setTitle:));
    swz([NSMenuItem class], @selector(setTitle:), @selector(zh_setTitle:));
    swz([NSWindow class], @selector(setTitle:), @selector(zh_setTitle:));
    swz([NSViewController class], @selector(setTitle:), @selector(zh_setTitle:));
    zh_install_extra();
    zh_install_draw();
    zh_install_attr();
    // 额外：NSView 层的文本（自定义 sidebar 常用 NSTextField 子视图）
    swz([NSTextField class], @selector(setString:), @selector(zh_setStringValue:));
    zh_install_walker();
}

/* ── 扩展：Cell / attributedTitle / NSTextView ── */
@implementation NSCell (ZH)
- (void)zh_setStringValue:(NSString *)v {
    [self zh_setStringValue:ZH(v)];
}
- (void)zh_setTitle:(NSString *)v {
    [self zh_setTitle:ZH(v)];
}
- (void)zh_setAttributedStringValue:(NSAttributedString *)v {
    if (!v) { [self zh_setAttributedStringValue:v]; return; }
    NSString *zh = ZH(v.string);
    if ([zh isEqualToString:v.string]) { [self zh_setAttributedStringValue:v]; return; }
    NSMutableAttributedString *m = [v mutableCopy];
    NSRange all = NSMakeRange(0, m.length);
    NSFont *f = [m attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
    [m replaceCharactersInRange:all withString:zh];
    if (f) [m addAttribute:NSFontAttributeName value:[NSFont systemFontOfSize:f.pointSize] range:NSMakeRange(0, m.length)];
    [self zh_setAttributedStringValue:m];
}
@end

@implementation NSButton (ZH2)
- (void)zh_setAttributedTitle:(NSAttributedString *)v {
    if (!v) { [self zh_setAttributedTitle:v]; return; }
    NSString *zh = ZH(v.string);
    if ([zh isEqualToString:v.string]) { [self zh_setAttributedTitle:v]; return; }
    NSMutableAttributedString *m = [v mutableCopy];
    NSFont *f = [m attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
    [m replaceCharactersInRange:NSMakeRange(0, m.length) withString:zh];
    if (f) [m addAttribute:NSFontAttributeName value:[NSFont systemFontOfSize:f.pointSize] range:NSMakeRange(0, m.length)];
    [self zh_setAttributedTitle:m];
}
@end

@implementation NSTextField (ZH2)
- (void)zh_setAttributedStringValue:(NSAttributedString *)v {
    if (!v) { [self zh_setAttributedStringValue:v]; return; }
    NSString *zh = ZH(v.string);
    if ([zh isEqualToString:v.string]) { [self zh_setAttributedStringValue:v]; return; }
    NSMutableAttributedString *m = [v mutableCopy];
    NSFont *f = [m attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
    [m replaceCharactersInRange:NSMakeRange(0, m.length) withString:zh];
    if (f) [m addAttribute:NSFontAttributeName value:[NSFont systemFontOfSize:f.pointSize] range:NSMakeRange(0, m.length)];
    [self zh_setAttributedStringValue:m];
}
@end

@implementation NSTextView (ZH)
- (void)zh_setString:(NSString *)v {
    [self zh_setString:ZH(v)];
}
@end

static void zh_install_extra(void) {
    swz([NSCell class], @selector(setStringValue:), @selector(zh_setStringValue:));
    swz([NSCell class], @selector(setTitle:), @selector(zh_setTitle:));
    swz([NSCell class], @selector(setAttributedStringValue:), @selector(zh_setAttributedStringValue:));
    swz([NSButton class], @selector(setAttributedTitle:), @selector(zh_setAttributedTitle:));
    swz([NSTextField class], @selector(setAttributedStringValue:), @selector(zh_setAttributedStringValue:));
    swz([NSTextView class], @selector(setString:), @selector(zh_setString:));
}

/* ── 覆盖 drawRect 直接绘制的文字 ── */
@implementation NSString (ZHDraw)
- (void)zh_drawAtPoint:(NSPoint)p withAttributes:(NSDictionary *)a {
    NSString *t = ZH(self);
    if (t == self || !a) { [self zh_drawAtPoint:p withAttributes:a]; return; }
    NSMutableDictionary *m = [a mutableCopy];
    NSFont *f = a[NSFontAttributeName];
    if (f) m[NSFontAttributeName] = [NSFont systemFontOfSize:f.pointSize];
    [t zh_drawAtPoint:p withAttributes:m];
}
- (void)zh_drawInRect:(NSRect)r withAttributes:(NSDictionary *)a {
    NSString *t = ZH(self);
    if (t == self || !a) { [self zh_drawInRect:r withAttributes:a]; return; }
    NSMutableDictionary *m = [a mutableCopy];
    NSFont *f = a[NSFontAttributeName];
    if (f) m[NSFontAttributeName] = [NSFont systemFontOfSize:f.pointSize];
    [t zh_drawInRect:r withAttributes:m];
}
- (void)zh_drawWithRect:(NSRect)r options:(NSStringDrawingOptions)o attributes:(NSDictionary *)a {
    NSString *t = ZH(self);
    if (t == self || !a) { [self zh_drawWithRect:r options:o attributes:a]; return; }
    NSMutableDictionary *m = [a mutableCopy];
    NSFont *f = a[NSFontAttributeName];
    if (f) m[NSFontAttributeName] = [NSFont systemFontOfSize:f.pointSize];
    [t zh_drawWithRect:r options:o attributes:m];
}
@end

static void zh_install_draw(void) {
    swz([NSString class], @selector(drawAtPoint:withAttributes:), @selector(zh_drawAtPoint:withAttributes:));
    swz([NSString class], @selector(drawInRect:withAttributes:), @selector(zh_drawInRect:withAttributes:));
    swz([NSString class], @selector(drawWithRect:options:attributes:), @selector(zh_drawWithRect:options:attributes:));
}

/* ── NSAttributedString 绘制路径 ── */
static NSAttributedString *ZH_ATTR(NSAttributedString *a) {
    if (!a || a.length == 0) return a;
    NSString *zh = ZH(a.string);
    if ([zh isEqualToString:a.string]) return a;
    NSMutableAttributedString *m = [a mutableCopy];
    NSFont *f = [m attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
    [m replaceCharactersInRange:NSMakeRange(0, m.length) withString:zh];
    if (f) [m addAttribute:NSFontAttributeName value:[NSFont systemFontOfSize:f.pointSize]
                     range:NSMakeRange(0, m.length)];
    return m;
}
@implementation NSAttributedString (ZHDraw)
- (void)zh_as_drawAtPoint:(NSPoint)p {
    NSAttributedString *t = ZH_ATTR(self);
    [t zh_as_drawAtPoint:p];
}
- (void)zh_as_drawInRect:(NSRect)r {
    NSAttributedString *t = ZH_ATTR(self);
    [t zh_as_drawInRect:r];
}
- (void)zh_as_drawWithRect:(NSRect)r options:(NSStringDrawingOptions)o {
    NSAttributedString *t = ZH_ATTR(self);
    [t zh_as_drawWithRect:r options:o];
}
@end
static void zh_install_attr(void) {
    swz([NSAttributedString class], @selector(drawAtPoint:), @selector(zh_as_drawAtPoint:));
    swz([NSAttributedString class], @selector(drawInRect:), @selector(zh_as_drawInRect:));
    swz([NSAttributedString class], @selector(drawWithRect:options:), @selector(zh_as_drawWithRect:options:));
}

