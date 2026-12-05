#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <pthread.h>
#include <substrate.h>

#define kMMOverlayTag 61401
#define kMMTargetModePrefix @"et"
#define kMMSmartReorder YES
#define kMMFontFile @"Pyidaungsu.ttf"
#define kMMFontPath @"/System/Library/Fonts/Cache/Pyidaungsu.ttf"
#define kMMFontPSName @"Pyidaungsu"
#define kMMFontFamily @"Pyidaungsu"

static CGFontRef gMMCGFont = NULL;
static CTFontDescriptorRef gMMFontDesc = NULL;
static CFStringRef gMMFontPSNameCF = NULL;

static void MMEnsureFontLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURL *fontURL = [NSURL fileURLWithPath:kMMFontPath];
        if (fontURL) {
            CTFontManagerRegisterFontsForURL((__bridge CFURLRef)fontURL, kCTFontManagerScopeProcess, NULL);
        }

        CGDataProviderRef provider = CGDataProviderCreateWithFilename([kMMFontPath UTF8String]);
        if (!provider) return;
        gMMCGFont = CGFontCreateWithDataProvider(provider);
        CFRelease(provider);
        if (!gMMCGFont) return;

        CTFontManagerRegisterGraphicsFont(gMMCGFont, NULL);
        gMMFontPSNameCF = CGFontCopyPostScriptName(gMMCGFont);
        NSString *psStr = gMMFontPSNameCF ? (__bridge NSString *)gMMFontPSNameCF : kMMFontPSName;

        NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
        if (psStr.length > 0) {
            attrs[(__bridge NSString *)kCTFontNameAttribute] = psStr;
        }
        if (kMMFontFamily.length > 0) {
            attrs[(__bridge NSString *)kCTFontFamilyNameAttribute] = kMMFontFamily;
        }
        if (fontURL) {
            attrs[(__bridge NSString *)kCTFontURLAttribute] = fontURL;
        }
        gMMFontDesc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
        if (!gMMFontDesc && gMMFontPSNameCF) {
            gMMFontDesc = CTFontDescriptorCreateWithNameAndSize(gMMFontPSNameCF, 0.0);
        }
    });
}

@interface UIKeyboardImpl : UIView
+ (instancetype)activeInstance;
- (void)addInputString:(NSString *)string;
- (void)deleteFromInput;
- (id)inputDelegate;
@end

@interface UIKeyboardLayoutStar : UIView
@end

static NSString *MMGetCurrentInputMode(void) {
    typedef NSString *(*InputModeFn)(void);
    static InputModeFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (InputModeFn)dlsym(RTLD_DEFAULT, "UIKeyboardGetCurrentInputMode");
    });
    if (fn) {
        return fn();
    }
    return nil;
}

static BOOL MMIsConsonant(unichar c) {
    return (c >= 0x1000 && c <= 0x1021) || c == 0x103F || c == 0x104E;
}

static BOOL MMIsMedial(unichar c) {
    return (c >= 0x103B && c <= 0x103E);
}

static BOOL MMIsMyanmarUniChar(UniChar c) {
    return (c >= 0x1000 && c <= 0x109F) || (c >= 0xAA60 && c <= 0xAA7F);
}

static BOOL MMStringHasMyanmar(NSString *str) {
    if (!str) return NO;
    NSUInteger len = str.length;
    if (len == 0) return NO;
    NSUInteger limit = (len > 4096) ? 4096 : len;
    for (NSUInteger i = 0; i < limit; i++) {
        if (MMIsMyanmarUniChar([str characterAtIndex:i])) {
            return YES;
        }
    }
    return NO;
}

static NSString *MMResolvedPSName(void) {
    MMEnsureFontLoaded();
    return gMMFontPSNameCF ? (__bridge NSString *)gMMFontPSNameCF : kMMFontPSName;
}

static UIFont *MMTargetUIFont(CGFloat size) {
    NSString *psName = MMResolvedPSName();
    if (psName.length == 0) return nil;
    CGFloat sz = (size > 0.0) ? size : 15.0;
    static pthread_mutex_t sUIFontLock = PTHREAD_MUTEX_INITIALIZER;
    static CGFloat sUIFontSizes[16];
    static UIFont * __strong sUIFontCache[16];
    static int sUIFontCount = 0;
    pthread_mutex_lock(&sUIFontLock);
    for (int i = 0; i < sUIFontCount; i++) {
        CGFloat diff = sUIFontSizes[i] - sz;
        if (diff > -0.01 && diff < 0.01) {
            UIFont *hit = sUIFontCache[i];
            pthread_mutex_unlock(&sUIFontLock);
            return hit;
        }
    }
    pthread_mutex_unlock(&sUIFontLock);
    UIFont *created = [UIFont fontWithName:psName size:sz];
    if (created) {
        pthread_mutex_lock(&sUIFontLock);
        BOOL exists = NO;
        for (int i = 0; i < sUIFontCount; i++) {
            CGFloat diff = sUIFontSizes[i] - sz;
            if (diff > -0.01 && diff < 0.01) {
                exists = YES;
                break;
            }
        }
        if (!exists && sUIFontCount < 16) {
            sUIFontSizes[sUIFontCount] = sz;
            sUIFontCache[sUIFontCount] = created;
            sUIFontCount++;
        }
        pthread_mutex_unlock(&sUIFontLock);
    }
    return created;
}

static UIFont *MMSubstituteUIFont(UIFont *font) {
    NSString *psName = MMResolvedPSName();
    if (psName.length == 0) return font;
    if (font && [font.fontName caseInsensitiveCompare:psName] == NSOrderedSame) {
        return font;
    }
    UIFont *mm = MMTargetUIFont(font ? font.pointSize : 15.0);
    return mm ? mm : font;
}

static UIFont *MMFontForStringAndFont(NSString *str, UIFont *font) {
    if (!MMStringHasMyanmar(str)) return font;
    return MMSubstituteUIFont(font);
}

@interface UIWebDocumentView : UIView
- (id)webView;
@end

static NSString *MMBase64EncodeData(NSData *data) {
    if (!data || data.length == 0) return @"";
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const uint8_t *in = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger outLen = ((len + 2) / 3) * 4;
    char *out = (char *)malloc(outLen + 1);
    if (!out) return @"";
    NSUInteger i = 0, j = 0;
    while (i < len) {
        uint32_t a = i < len ? in[i++] : 0;
        uint32_t b = i < len ? in[i++] : 0;
        uint32_t c = i < len ? in[i++] : 0;
        uint32_t triple = (a << 16) | (b << 8) | c;
        out[j++] = tbl[(triple >> 18) & 0x3F];
        out[j++] = tbl[(triple >> 12) & 0x3F];
        out[j++] = tbl[(triple >> 6) & 0x3F];
        out[j++] = tbl[triple & 0x3F];
    }
    NSUInteger mod = len % 3;
    if (mod == 1) {
        out[outLen - 1] = '=';
        out[outLen - 2] = '=';
    } else if (mod == 2) {
        out[outLen - 1] = '=';
    }
    out[outLen] = '\0';
    NSString *res = [[NSString alloc] initWithBytesNoCopy:out length:outLen encoding:NSASCIIStringEncoding freeWhenDone:YES];
    return res ? res : @"";
}

static NSString *MMWebFontDataURI(void) {
    static NSString *gDataURI = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSData *fontData = [NSData dataWithContentsOfFile:kMMFontPath];
        if (fontData.length > 0) {
            NSString *b64 = MMBase64EncodeData(fontData);
            if (b64.length > 0) {
                gDataURI = [@"data:font/truetype;charset=utf-8;base64," stringByAppendingString:b64];
            }
        }
        if (!gDataURI) gDataURI = @"";
    });
    return gDataURI;
}

static void MMInjectWebFontHelper(id targetView, BOOL rescanOnly) {
    if (!targetView || ![targetView respondsToSelector:@selector(webView)]) return;
    if (!rescanOnly && objc_getAssociatedObject(targetView, "mmWebInjected")) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    id wv = [targetView performSelector:@selector(webView)];
    if (!wv || ![wv respondsToSelector:@selector(stringByEvaluatingJavaScriptFromString:)]) return;
    if (rescanOnly) {
        [wv performSelector:@selector(stringByEvaluatingJavaScriptFromString:) withObject:@"if(window.__mmScan)window.__mmScan();"];
        return;
    }
    id hookedFlag = [wv performSelector:@selector(stringByEvaluatingJavaScriptFromString:) withObject:@"window.__mmHooked?(document.body?(document.body.isContentEditable?'ce':'ok'):'nobody'):(document.body&&document.body.isContentEditable?'need_ce':'')"];
    if ([hookedFlag isKindOfClass:[NSString class]] && ([(NSString *)hookedFlag isEqualToString:@"ce"] || [(NSString *)hookedFlag isEqualToString:@"ok"])) {
        if (![(NSString *)hookedFlag isEqualToString:@"ce"]) {
            [wv performSelector:@selector(stringByEvaluatingJavaScriptFromString:) withObject:@"if(window.__mmScan)window.__mmScan();"];
        }
        objc_setAssociatedObject(targetView, "mmWebInjected", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([(NSString *)hookedFlag isEqualToString:@"ce"]) {
            objc_setAssociatedObject(targetView, "mmWebScannedMM", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    NSString *psName = MMResolvedPSName();
    NSString *famName = kMMFontFamily.length > 0 ? kMMFontFamily : psName;
    NSString *escapedPS = [[psName stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"] stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    NSString *escapedFam = [[famName stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"] stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    if ([hookedFlag isKindOfClass:[NSString class]] && [(NSString *)hookedFlag isEqualToString:@"need_ce"]) {
        NSString *ceJS = [NSString stringWithFormat:
            @"(function(){"
            "window.__mmHooked=true;"
            "if(!document.getElementById('__mm_ce')){"
            "var f=\"'%@','%@',sans-serif\";"
            "var s=document.createElement('style');s.id='__mm_ce';s.type='text/css';"
            "s.appendChild(document.createTextNode('body,body *{font-family:'+f+' !important;}'));"
            "(document.head||document.documentElement).appendChild(s);"
            "}"
            "return 'ce';"
            "})();",
            escapedPS,
            escapedFam
        ];
        id ceRes = [wv performSelector:@selector(stringByEvaluatingJavaScriptFromString:) withObject:ceJS];
        if ([ceRes isKindOfClass:[NSString class]] && [(NSString *)ceRes isEqualToString:@"ce"]) {
            objc_setAssociatedObject(targetView, "mmWebInjected", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(targetView, "mmWebScannedMM", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    NSString *dataURI = MMWebFontDataURI();
    NSString *srcCSS = dataURI.length > 0
        ? [NSString stringWithFormat:@"url('%@') format('truetype'),local('%@'),local('%@')", dataURI, escapedPS, escapedFam]
        : [NSString stringWithFormat:@"local('%@'),local('%@')", escapedPS, escapedFam];
    NSString *js = [NSString stringWithFormat:
        @"(function(){"
        "var f=\"'MMWebFont','%@','%@',sans-serif\";"
        "var re=/[\\u1000-\\u109F\\uAA60-\\uAA7F]/;"
        "function ensureStyle(){"
        "if(document.getElementById('__mm_ff'))return;"
        "var s=document.createElement('style');s.id='__mm_ff';s.type='text/css';"
        "s.appendChild(document.createTextNode(\"@font-face{font-family:'MMWebFont';src:%@;}\"));"
        "(document.head||document.documentElement).appendChild(s);"
        "}"
        "function applyEl(el){if(!el||!el.style)return;if(el.tagName==='SCRIPT'||el.tagName==='STYLE')return;ensureStyle();if(!el.style.fontFamily||el.style.fontFamily.indexOf('MMWebFont')===-1){el.style.setProperty('font-family',f,'important');}}"
        "function ensureCEStyle(){ensureStyle();if(document.body&&document.body.isContentEditable&&!document.getElementById('__mm_ce')){var ce=document.createElement('style');ce.id='__mm_ce';ce.type='text/css';ce.appendChild(document.createTextNode('body,body *{font-family:'+f+' !important;}'));(document.head||document.documentElement).appendChild(ce);}}"
        "function scan(root){if(!root)return;if(document.body&&document.body.isContentEditable){ensureCEStyle();applyEl(document.body);return;}if(root.nodeType===3){if(re.test(root.nodeValue))applyEl(root.parentNode);return;}if(root.nodeType!==1)return;if(root.isContentEditable||root.contentEditable==='true'){ensureCEStyle();applyEl(root);return;}if((root.tagName==='INPUT'||root.tagName==='TEXTAREA')&&re.test(root.value||''))applyEl(root);var w=document.createTreeWalker(root,4,null,false),n;while(n=w.nextNode()){if(re.test(n.nodeValue))applyEl(n.parentNode);}var ins=root.querySelectorAll?root.querySelectorAll('input,textarea'):[];for(var i=0;i<ins.length;i++){if(re.test(ins[i].value||''))applyEl(ins[i]);}}"
        "window.__mmScan=function(){scan(document.body||document.documentElement);};"
        "window.__mmScan();"
        "if(!window.__mmHooked){"
        "window.__mmHooked=true;"
        "var MO=window.MutationObserver||window.WebKitMutationObserver;"
        "if(MO){new MO(function(ms){if(document.body&&document.body.isContentEditable)return;for(var i=0;i<ms.length;i++){var m=ms[i];if(m.type==='characterData')scan(m.target);else if(m.addedNodes){for(var j=0;j<m.addedNodes.length;j++)scan(m.addedNodes[j]);}}}).observe(document.documentElement,{childList:true,subtree:true,characterData:true});}"
        "document.addEventListener('input',function(e){var t=e.target;if(!t)return;if(t.value!==undefined){if(re.test(t.value))applyEl(t);}else scan(t);},true);"
        "}"
        "return document.body?(document.body.isContentEditable?'ce':'ok'):'nobody';"
        "})();",
        escapedPS,
        escapedFam,
        srcCSS
    ];
    id evalRes = [wv performSelector:@selector(stringByEvaluatingJavaScriptFromString:) withObject:js];
    if ([evalRes isKindOfClass:[NSString class]] && ([(NSString *)evalRes isEqualToString:@"ce"] || [(NSString *)evalRes isEqualToString:@"ok"])) {
        objc_setAssociatedObject(targetView, "mmWebInjected", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
#pragma clang diagnostic pop
}

static void MMPlayKeyClickSound(void) {
    static BOOL sNeedInit = YES;
    static BOOL sSoundEnabled = YES;
    static CFAbsoluteTime sLastCheck = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sNeedInit || (now - sLastCheck) > 2.0) {
        sNeedInit = NO;
        sLastCheck = now;
        Boolean keyExists = false;
        Boolean val = CFPreferencesGetAppBooleanValue(CFSTR("keyboard"), CFSTR("com.apple.preferences.sounds"), &keyExists);
        sSoundEnabled = keyExists ? (val ? YES : NO) : YES;
    }
    if (sSoundEnabled) {
        AudioServicesPlaySystemSound(1104);
    }
}

static void MMApplyFontToInputDelegate(id delegate) {
    if (![delegate isKindOfClass:[UIView class]]) return;
    UIView *v = (UIView *)delegate;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    Class webDocCls = NSClassFromString(@"UIWebDocumentView");
    Class textContentCls = NSClassFromString(@"UITextContentView");
    for (int depth = 0; depth < 6 && v; depth++) {
        if ([v isKindOfClass:[UITextField class]]) {
            UITextField *tf = (UITextField *)v;
            UIFont *f = MMSubstituteUIFont(tf.font);
            if (f && f != tf.font) tf.font = f;
        } else if ([v isKindOfClass:[UITextView class]]) {
            UITextView *tv = (UITextView *)v;
            UIFont *f = MMSubstituteUIFont(tv.font);
            if (f && f != tv.font) tv.font = f;
            NSDictionary *ta = tv.typingAttributes;
            if (ta) {
                id curTAF = ta[NSFontAttributeName];
                UIFont *subTAF = MMSubstituteUIFont([curTAF isKindOfClass:[UIFont class]] ? (UIFont *)curTAF : tv.font);
                if (subTAF && subTAF != curTAF) {
                    NSMutableDictionary *mutTA = [ta mutableCopy];
                    mutTA[NSFontAttributeName] = subTAF;
                    tv.typingAttributes = mutTA;
                }
            }
        } else if (![v isKindOfClass:[UIButton class]] && (!webDocCls || ![v isKindOfClass:webDocCls]) && (!textContentCls || ![v isKindOfClass:textContentCls]) && [v respondsToSelector:@selector(font)] && [v respondsToSelector:@selector(setFont:)]) {
            id curF = [v performSelector:@selector(font)];
            if (!curF || [curF isKindOfClass:[UIFont class]]) {
                UIFont *f = MMSubstituteUIFont((UIFont *)curF);
                if (f && f != curF) {
                    [v performSelector:@selector(setFont:) withObject:f];
                }
            }
        }
        if ([v respondsToSelector:@selector(webView)]) {
            if (!objc_getAssociatedObject(v, "mmWebInjected")) {
                MMInjectWebFontHelper(v, NO);
            } else if (!objc_getAssociatedObject(v, "mmWebScannedMM")) {
                MMInjectWebFontHelper(v, YES);
                objc_setAssociatedObject(v, "mmWebScannedMM", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        v = v.superview;
    }
#pragma clang diagnostic pop
}

static unichar gMMRecentBuf[4] = {0, 0, 0, 0};
static int gMMRecentLen = 0;
static void *gMMRecentDelegate = NULL;
static CFAbsoluteTime gMMRecentTime = 0;
static BOOL gMMPendingE = NO;
static BOOL gMMPendingRa = NO;
static BOOL gMMPendingEBeforeRa = NO;
static BOOL gMMCanSlideMedialIntoE = NO;

static void MMRecentPushChar(unichar c) {
    if (gMMRecentLen < 4) {
        gMMRecentBuf[gMMRecentLen++] = c;
    } else {
        gMMRecentBuf[0] = gMMRecentBuf[1];
        gMMRecentBuf[1] = gMMRecentBuf[2];
        gMMRecentBuf[2] = gMMRecentBuf[3];
        gMMRecentBuf[3] = c;
    }
}

static void MMNotifyBackspace(void) {
    if (gMMRecentLen > 0) {
        gMMRecentLen--;
    }
    gMMRecentTime = CFAbsoluteTimeGetCurrent();
    if (gMMPendingRa) {
        gMMPendingRa = NO;
        gMMPendingE = (gMMPendingEBeforeRa && gMMRecentLen > 0 && gMMRecentBuf[gMMRecentLen - 1] == 0x1031);
        gMMPendingEBeforeRa = NO;
    } else {
        gMMPendingE = NO;
        gMMPendingEBeforeRa = NO;
    }
    gMMCanSlideMedialIntoE = NO;
}

static void MMResetRecentBuffer(void) {
    gMMRecentLen = 0;
    gMMRecentTime = 0;
    gMMPendingE = NO;
    gMMPendingRa = NO;
    gMMPendingEBeforeRa = NO;
    gMMCanSlideMedialIntoE = NO;
}

static void MMInsertMyanmarText(NSString *text) {
    UIKeyboardImpl *impl = [UIKeyboardImpl activeInstance];
    if (!impl || text.length == 0) return;

    id delegate = [impl respondsToSelector:@selector(inputDelegate)] ? [impl inputDelegate] : nil;
    if (MMStringHasMyanmar(text) && delegate) {
        MMApplyFontToInputDelegate(delegate);
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime elapsedSinceLast = (gMMRecentTime > 0) ? (now - gMMRecentTime) : 999.0;
    void *delPtr = (__bridge void *)delegate;
    if ((delPtr && gMMRecentDelegate && delPtr != gMMRecentDelegate) || elapsedSinceLast > 8.0) {
        MMResetRecentBuffer();
    }
    if (delPtr) {
        gMMRecentDelegate = delPtr;
    }
    gMMRecentTime = now;

    if (kMMSmartReorder && text.length == 1) {
        unichar newChar = [text characterAtIndex:0];
        unichar prevChar = 0;
        unichar prev2Char = 0;
        BOOL canReorderE = NO;
        BOOL canSlideMedial = NO;
        BOOL canReorderRa = NO;
        BOOL canReorderEBeforeRa = NO;
        BOOL needsContext = (MMIsConsonant(newChar) || MMIsMedial(newChar) || newChar == 0x1037);

        if (needsContext) {
            if (gMMRecentLen > 0) {
                prevChar = gMMRecentBuf[gMMRecentLen - 1];
                prev2Char = (gMMRecentLen >= 2) ? gMMRecentBuf[gMMRecentLen - 2] : 0;
                canReorderE = (prevChar == 0x1031 && gMMPendingE);
                canSlideMedial = (prevChar == 0x1031 && gMMCanSlideMedialIntoE);
                canReorderRa = (prevChar == 0x103C && gMMPendingRa);
                canReorderEBeforeRa = (prevChar == 0x103C && gMMPendingRa && prev2Char == 0x1031 && gMMPendingEBeforeRa);
            } else if (delegate && [delegate conformsToProtocol:@protocol(UITextInput)]) {
                id<UITextInput> ti = (id<UITextInput>)delegate;
                UITextRange *sel = ti.selectedTextRange;
                if (sel && sel.start) {
                    UITextPosition *prevPos = [ti positionFromPosition:sel.start offset:-1];
                    if (prevPos) {
                        UITextRange *prevRange = [ti textRangeFromPosition:prevPos toPosition:sel.start];
                        NSString *prevStr = prevRange ? [ti textInRange:prevRange] : nil;
                        if (prevStr.length == 1) {
                            prevChar = [prevStr characterAtIndex:0];
                            UITextPosition *prev2Pos = [ti positionFromPosition:sel.start offset:-2];
                            if (prev2Pos) {
                                UITextRange *prev2Range = [ti textRangeFromPosition:prev2Pos toPosition:prevPos];
                                NSString *prev2Str = prev2Range ? [ti textInRange:prev2Range] : nil;
                                if (prev2Str.length == 1) {
                                    prev2Char = [prev2Str characterAtIndex:0];
                                }
                            }
                        }
                    }
                }
                canReorderE = (prevChar == 0x1031 && !(MMIsConsonant(prev2Char) || MMIsMedial(prev2Char)));
                canSlideMedial = (prevChar == 0x1031 && (MMIsConsonant(prev2Char) || MMIsMedial(prev2Char)));
                canReorderRa = (prevChar == 0x103C && !MMIsConsonant(prev2Char));
                canReorderEBeforeRa = (prevChar == 0x103C && prev2Char == 0x1031 && !MMIsConsonant(prev2Char));
            }

            // Visual-order pending E vowel (U+1031) + Consonant -> Consonant + U+1031 (e.g. မ + ေ + လ + း -> မလေး)
            // Already-paired E vowel (e.g. ေ + လ + င -> လေင) has gMMPendingE == NO so it stays with လ
            if (canReorderE && MMIsConsonant(newChar)) {
                [impl deleteFromInput];
                [impl addInputString:[NSString stringWithFormat:@"%C%C", newChar, (unichar)0x1031]];
                if (gMMRecentLen > 0 && gMMRecentBuf[gMMRecentLen - 1] == 0x1031) gMMRecentLen--;
                MMRecentPushChar(newChar);
                MMRecentPushChar(0x1031);
                gMMPendingE = NO;
                gMMPendingRa = NO;
                gMMPendingEBeforeRa = NO;
                gMMCanSlideMedialIntoE = YES;
                return;
            }
            // Medial after paired U+1031 -> slide medial before U+1031 (e.g. ေ + က + ြ -> ကြေ)
            if (canSlideMedial && MMIsMedial(newChar)) {
                [impl deleteFromInput];
                [impl addInputString:[NSString stringWithFormat:@"%C%C", newChar, (unichar)0x1031]];
                if (gMMRecentLen > 0 && gMMRecentBuf[gMMRecentLen - 1] == 0x1031) gMMRecentLen--;
                MMRecentPushChar(newChar);
                MMRecentPushChar(0x1031);
                gMMPendingE = NO;
                gMMPendingRa = NO;
                gMMPendingEBeforeRa = NO;
                gMMCanSlideMedialIntoE = YES;
                return;
            }
            // Visual-order pending Medial Ra (U+103C) + Consonant -> Consonant + U+103C (or E+Ra+C -> C+Ra+E)
            if (canReorderRa && MMIsConsonant(newChar)) {
                if (canReorderEBeforeRa) {
                    [impl deleteFromInput];
                    [impl deleteFromInput];
                    [impl addInputString:[NSString stringWithFormat:@"%C%C%C", newChar, (unichar)0x103C, (unichar)0x1031]];
                    if (gMMRecentLen >= 2 && gMMRecentBuf[gMMRecentLen - 1] == 0x103C && gMMRecentBuf[gMMRecentLen - 2] == 0x1031) {
                        gMMRecentLen -= 2;
                    }
                    MMRecentPushChar(newChar);
                    MMRecentPushChar(0x103C);
                    MMRecentPushChar(0x1031);
                    gMMPendingE = NO;
                    gMMPendingRa = NO;
                    gMMPendingEBeforeRa = NO;
                    gMMCanSlideMedialIntoE = YES;
                    return;
                }
                [impl deleteFromInput];
                [impl addInputString:[NSString stringWithFormat:@"%C%C", newChar, (unichar)0x103C]];
                if (gMMRecentLen > 0 && gMMRecentBuf[gMMRecentLen - 1] == 0x103C) gMMRecentLen--;
                MMRecentPushChar(newChar);
                MMRecentPushChar(0x103C);
                gMMPendingE = NO;
                gMMPendingRa = NO;
                gMMPendingEBeforeRa = NO;
                gMMCanSlideMedialIntoE = NO;
                return;
            }
            // Asat (U+103A) + Dot Below (U+1037) -> U+1037 + U+103A
            if (prevChar == 0x103A && newChar == 0x1037) {
                [impl deleteFromInput];
                [impl addInputString:@"\u1037\u103A"];
                if (gMMRecentLen > 0 && gMMRecentBuf[gMMRecentLen - 1] == 0x103A) gMMRecentLen--;
                MMRecentPushChar(0x1037);
                MMRecentPushChar(0x103A);
                gMMPendingE = NO;
                gMMPendingRa = NO;
                gMMPendingEBeforeRa = NO;
                gMMCanSlideMedialIntoE = NO;
                return;
            }
        }

        if (newChar == 0x1031) {
            gMMPendingE = YES;
            gMMPendingRa = NO;
            gMMPendingEBeforeRa = NO;
            gMMCanSlideMedialIntoE = NO;
        } else if (newChar == 0x103C) {
            BOOL hadPendingE = (gMMPendingE && prevChar == 0x1031);
            gMMPendingEBeforeRa = hadPendingE;
            gMMPendingE = NO;
            gMMPendingRa = hadPendingE || !(MMIsConsonant(prevChar) || MMIsMedial(prevChar));
            gMMCanSlideMedialIntoE = NO;
        } else {
            gMMPendingE = NO;
            gMMPendingRa = NO;
            gMMPendingEBeforeRa = NO;
            gMMCanSlideMedialIntoE = NO;
        }
        MMRecentPushChar(newChar);
    } else {
        gMMRecentLen = 0;
        gMMPendingE = NO;
        gMMPendingRa = NO;
        gMMPendingEBeforeRa = NO;
        gMMCanSlideMedialIntoE = NO;
    }

    [impl addInputString:text];
}

static UIImage *MMRenderCombiningKeyImage(unichar markChar, CGSize btnSize, CGFloat fontSize) {
    MMEnsureFontLoaded();
    if (!gMMCGFont || btnSize.width <= 4.0 || btnSize.height <= 4.0 || fontSize <= 1.0) {
        return nil;
    }

    CTFontRef ctFont = CTFontCreateWithGraphicsFont(gMMCGFont, fontSize, NULL, NULL);
    if (!ctFont) return nil;

    UniChar chars[2] = { 0x25CC, markChar };
    CGGlyph glyphs[2] = { 0, 0 };
    if (!CTFontGetGlyphsForCharacters(ctFont, chars, glyphs, 2) || glyphs[0] == 0 || glyphs[1] == 0) {
        CFRelease(ctFont);
        return nil;
    }

    CTFontRef circleFont = NULL;
    CGRect circleBox = CGRectZero;
    CGRect markBox = CGRectZero;
    CGPoint circlePos = CGPointZero;
    CGPoint markPos = CGPointZero;
    CGRect unionRect = CGRectZero;

    if (markChar == 0x103C) {
        // Pyidaungsu-AAT does not reorder U+103C around U+25CC; compose dotted circle inside ra.med's cavity
        circleFont = CTFontCreateWithGraphicsFont(gMMCGFont, fontSize * 0.76, NULL, NULL);
        if (!circleFont) {
            CFRelease(ctFont);
            return nil;
        }
        CTFontGetBoundingRectsForGlyphs(circleFont, (CTFontOrientation)0, &glyphs[0], &circleBox, 1);
        CTFontGetBoundingRectsForGlyphs(ctFont, (CTFontOrientation)0, &glyphs[1], &markBox, 1);
        if (CGRectIsEmpty(circleBox) || CGRectIsEmpty(markBox)) {
            CFRelease(circleFont);
            CFRelease(ctFont);
            return nil;
        }
        CGFloat targetCX = CGRectGetMinX(markBox) + markBox.size.width * 0.52;
        CGFloat targetCY = CGRectGetMinY(markBox) + markBox.size.height * 0.49;
        markPos = CGPointZero;
        circlePos = CGPointMake(targetCX - CGRectGetMidX(circleBox), targetCY - CGRectGetMidY(circleBox));
        unionRect = CGRectUnion(markBox, CGRectOffset(circleBox, circlePos.x, circlePos.y));
    } else {
        // Center below-base marks (0x102F, 0x1030) symmetrically beneath U+25CC without lineHeight clipping
        CTFontGetBoundingRectsForGlyphs(ctFont, (CTFontOrientation)0, &glyphs[0], &circleBox, 1);
        CTFontGetBoundingRectsForGlyphs(ctFont, (CTFontOrientation)0, &glyphs[1], &markBox, 1);
        if (CGRectIsEmpty(circleBox) || CGRectIsEmpty(markBox)) {
            CFRelease(ctFont);
            return nil;
        }
        CGFloat gap = fontSize * 0.06;
        circlePos = CGPointZero;
        markPos = CGPointMake(CGRectGetMidX(circleBox) - CGRectGetMidX(markBox),
                              CGRectGetMinY(circleBox) - gap - CGRectGetMaxY(markBox));
        unionRect = CGRectUnion(circleBox, CGRectOffset(markBox, markPos.x, markPos.y));
    }

    CGFloat availW = btnSize.width - 6.0;
    CGFloat availH = btnSize.height - 6.0;
    if (availW <= 1.0 || availH <= 1.0 || CGRectIsEmpty(unionRect) || unionRect.size.width <= 0.0 || unionRect.size.height <= 0.0) {
        if (circleFont) CFRelease(circleFont);
        CFRelease(ctFont);
        return nil;
    }

    CGFloat scaleX = availW / unionRect.size.width;
    CGFloat scaleY = availH / unionRect.size.height;
    CGFloat fitScale = (scaleX < scaleY) ? scaleX : scaleY;
    if (fitScale > 1.0) fitScale = 1.0;

    CGFloat tx = (btnSize.width - unionRect.size.width * fitScale) * 0.5 - unionRect.origin.x * fitScale;
    CGFloat ty = (btnSize.height - unionRect.size.height * fitScale) * 0.5 - unionRect.origin.y * fitScale;

    UIGraphicsBeginImageContextWithOptions(btnSize, NO, 0.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        if (circleFont) CFRelease(circleFont);
        CFRelease(ctFont);
        return nil;
    }

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0.0, btnSize.height);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
    CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
    CGContextTranslateCTM(ctx, tx, ty);
    CGContextScaleCTM(ctx, fitScale, fitScale);

    CTFontDrawGlyphs(circleFont ? circleFont : ctFont, &glyphs[0], &circlePos, 1, ctx);
    CTFontDrawGlyphs(ctFont, &glyphs[1], &markPos, 1, ctx);

    CGContextRestoreGState(ctx);
    UIImage *result = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    if (circleFont) CFRelease(circleFont);
    CFRelease(ctFont);
    return result;
}

@interface MMKeyboardOverlayView : UIView <UIInputViewAudioFeedback>
@property (nonatomic, assign) NSInteger layerIndex; // 0 = normal, 1 = shift, 2 = symbols
@end

static void MMUpdateLayoutOverlay(UIKeyboardLayoutStar *layout);

static void MMSwitchToNextInputMode(UIKeyboardImpl *impl, UIView *overlayView) {
    if (!impl) return;
    __weak UIView *weakOverlay = overlayView;
    void (^refreshOverlay)(void) = ^{
        void (^checkOnce)(void) = ^{
            UIView *ov = weakOverlay;
            Class starCls = NSClassFromString(@"UIKeyboardLayoutStar");
            if (ov && ov.superview && starCls && [ov.superview isKindOfClass:starCls]) {
                MMUpdateLayoutOverlay((UIKeyboardLayoutStar *)ov.superview);
            }
        };
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), checkOnce);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), checkOnce);
    };

    SEL nextCtxSel = NSSelectorFromString(@"setInputModeToNextInPreferredListWithExecutionContext:");
    SEL taskQueueSel = NSSelectorFromString(@"taskQueue");
    if ([impl respondsToSelector:nextCtxSel] && [impl respondsToSelector:taskQueueSel]) {
        id tq = ((id (*)(id, SEL))objc_msgSend)(impl, taskQueueSel);
        if (tq) {
            SEL perfSel = NSSelectorFromString(@"performTask:");
            SEL addSel = NSSelectorFromString(@"addTask:");
            void (^taskBlock)(id) = ^(id ctx) {
                ((void (*)(id, SEL, id))objc_msgSend)(impl, nextCtxSel, ctx);
            };
            if ([tq respondsToSelector:perfSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(tq, perfSel, [taskBlock copy]);
                refreshOverlay();
                return;
            } else if ([tq respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(tq, addSel, [taskBlock copy]);
                refreshOverlay();
                return;
            }
        }
    }

    SEL sel1 = NSSelectorFromString(@"setInputModeToNextInPreferredList");
    if ([impl respondsToSelector:sel1]) {
        ((void (*)(id, SEL))objc_msgSend)(impl, sel1);
        refreshOverlay();
        return;
    }
    SEL sel2 = NSSelectorFromString(@"nextInputMode");
    if ([impl respondsToSelector:sel2]) {
        ((void (*)(id, SEL))objc_msgSend)(impl, sel2);
        refreshOverlay();
        return;
    }

    typedef NSArray *(*ActiveModesFn)(void);
    static ActiveModesFn activeFn = NULL;
    static dispatch_once_t onceTok;
    dispatch_once(&onceTok, ^{
        activeFn = (ActiveModesFn)dlsym(RTLD_DEFAULT, "UIKeyboardGetActiveInputModes");
    });
    NSString *curMode = MMGetCurrentInputMode();
    NSArray *modes = activeFn ? activeFn() : nil;
    NSString *nextMode = nil;
    if (modes.count > 1) {
        NSUInteger curIdx = NSNotFound;
        if (curMode) {
            curIdx = [modes indexOfObject:curMode];
            if (curIdx == NSNotFound) {
                for (NSUInteger i = 0; i < modes.count; i++) {
                    id m = modes[i];
                    if ([m isKindOfClass:[NSString class]] && [(NSString *)m hasPrefix:kMMTargetModePrefix]) {
                        curIdx = i;
                        break;
                    }
                }
            }
        }
        NSUInteger nextIdx = (curIdx == NSNotFound) ? 0 : ((curIdx + 1) % modes.count);
        id cand = modes[nextIdx];
        if ([cand isKindOfClass:[NSString class]]) {
            nextMode = (NSString *)cand;
        }
    }

    if (nextMode) {
        SEL setUserSel = NSSelectorFromString(@"setInputMode:userInitiated:");
        SEL setModeSel = NSSelectorFromString(@"setInputMode:");
        if ([impl respondsToSelector:setUserSel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(impl, setUserSel, nextMode, YES);
            refreshOverlay();
            return;
        }
        if ([impl respondsToSelector:setModeSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(impl, setModeSel, nextMode);
            refreshOverlay();
            return;
        }
    }

    Class imcCls = NSClassFromString(@"UIKeyboardInputModeController");
    SEL sharedSel = NSSelectorFromString(@"sharedInputModeController");
    if (imcCls && [imcCls respondsToSelector:sharedSel]) {
        id imc = ((id (*)(id, SEL))objc_msgSend)(imcCls, sharedSel);
        SEL enabledSel = NSSelectorFromString(@"enabledInputModes");
        SEL curModeSel = NSSelectorFromString(@"currentInputMode");
        SEL setCurSel = NSSelectorFromString(@"setCurrentInputMode:");
        if (imc && [imc respondsToSelector:enabledSel] && [imc respondsToSelector:curModeSel] && [imc respondsToSelector:setCurSel]) {
            NSArray *enabled = ((id (*)(id, SEL))objc_msgSend)(imc, enabledSel);
            id curObj = ((id (*)(id, SEL))objc_msgSend)(imc, curModeSel);
            if (enabled.count > 1) {
                NSUInteger idx = curObj ? [enabled indexOfObject:curObj] : NSNotFound;
                NSUInteger nextIdx = (idx == NSNotFound) ? 0 : ((idx + 1) % enabled.count);
                ((void (*)(id, SEL, id))objc_msgSend)(imc, setCurSel, enabled[nextIdx]);
                refreshOverlay();
            }
        }
    }
}

@implementation MMKeyboardOverlayView {
    CGSize _lastBuiltSize;
    NSInteger _lastBuiltLayer;
    UIView *_layerViews[3];
    NSTimer *_backspaceDelayTimer;
    NSTimer *_backspaceRepeatTimer;
}

- (BOOL)enableInputClicksWhenVisible {
    return YES;
}

- (void)dealloc {
    [_backspaceDelayTimer invalidate];
    [_backspaceRepeatTimer invalidate];
}

- (void)stopBackspaceTimers {
    [_backspaceDelayTimer invalidate];
    _backspaceDelayTimer = nil;
    [_backspaceRepeatTimer invalidate];
    _backspaceRepeatTimer = nil;
}

- (void)onBackspaceRepeatTick:(NSTimer *)timer {
    UIKeyboardImpl *impl = [UIKeyboardImpl activeInstance];
    if (impl && [impl respondsToSelector:@selector(deleteFromInput)]) {
        MMPlayKeyClickSound();
        MMNotifyBackspace();
        [impl deleteFromInput];
    } else {
        [self stopBackspaceTimers];
    }
}

- (void)onBackspaceStartRepeat:(NSTimer *)timer {
    _backspaceDelayTimer = nil;
    [_backspaceRepeatTimer invalidate];
    _backspaceRepeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.085
                                                             target:self
                                                           selector:@selector(onBackspaceRepeatTick:)
                                                           userInfo:nil
                                                            repeats:YES];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.tag = kMMOverlayTag;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.backgroundColor = [UIColor colorWithRed:0.74 green:0.77 blue:0.81 alpha:1.0];
        self.userInteractionEnabled = YES;
        self.exclusiveTouch = YES;
        self.layerIndex = 0;
        _lastBuiltSize = CGSizeZero;
        _lastBuiltLayer = -1;
        _layerViews[0] = nil;
        _layerViews[1] = nil;
        _layerViews[2] = nil;
        [self rebuildKeys];
    }
    return self;
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    // Swallow touches in gaps so underlying UIKeyboardLayoutStar never pops up English keys
}
- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {}
- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {}
- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.layerIndex >= 0 && self.layerIndex < 3 && _layerViews[self.layerIndex] && self.layerIndex == _lastBuiltLayer && CGSizeEqualToSize(self.bounds.size, _lastBuiltSize)) {
        return;
    }
    [self rebuildKeys];
}

- (NSArray<NSArray<NSDictionary *> *> *)rowsForLayer:(NSInteger)idx {
    if (idx == 1) {
        return @[
        @[
            @{@"l": @"\u1008", @"o": @"\u1008", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u101d", @"o": @"\u101d", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1023", @"o": @"\u1023", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u104e", @"o": @"\u104e", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1024", @"o": @"\u1024", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u104c", @"o": @"\u104c", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1025", @"o": @"\u1025", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u104d", @"o": @"\u104d", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u103f", @"o": @"\u103f", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u100f", @"o": @"\u100f", @"t": @(0), @"w": @(1.00)}
        ],
        @[
            @{@"l": @"\u1017", @"o": @"\u1017", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u103e", @"o": @"\u103e", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u102e", @"o": @"\u102e", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u1039", @"o": @"\u1039", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u103d", @"o": @"\u103d", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u1036", @"o": @"\u1036", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u1032", @"o": @"\u1032", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1012", @"o": @"\u1012", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1013", @"o": @"\u1013", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1002", @"o": @"\u1002", @"t": @(0), @"w": @(1.00)}
        ],
        @[
            @{@"l": @"\u21e7", @"o": @"", @"t": @(1), @"w": @(1.35)},
            @{@"l": @"\u1007", @"o": @"\u1007", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u100c", @"o": @"\u100c", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1003", @"o": @"\u1003", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1020", @"o": @"\u1020", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u101f", @"o": @"\u101f", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1009", @"o": @"\u1009", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u104f", @"o": @"\u104f", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u232b", @"o": @"", @"t": @(2), @"w": @(1.35)}
        ],
        @[
            @{@"l": @"\u1041\u1042\u1043", @"o": @"", @"t": @(3), @"w": @(1.20)},
            @{@"l": @"\U0001f310", @"o": @"", @"t": @(4), @"w": @(0.95)},
            @{@"l": @"\u1027", @"o": @"\u1027", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"Space", @"o": @" ", @"t": @(5), @"w": @(3.10)},
            @{@"l": @"\u104a", @"o": @"\u104a", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u104b", @"o": @"\u104b", @"t": @(0), @"w": @(0.95)},
            @{@"l": @"Enter", @"o": @"\n", @"t": @(6), @"w": @(1.50)}
        ]
        ];
    } else if (idx == 2) {
        return @[
        @[
            @{@"l": @"\u1041", @"o": @"\u1041", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1042", @"o": @"\u1042", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1043", @"o": @"\u1043", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1044", @"o": @"\u1044", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1045", @"o": @"\u1045", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1046", @"o": @"\u1046", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1047", @"o": @"\u1047", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1048", @"o": @"\u1048", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1049", @"o": @"\u1049", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1040", @"o": @"\u1040", @"t": @(0), @"w": @(1.00)}
        ],
        @[
            @{@"l": @"+", @"o": @"+", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"-", @"o": @"-", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u00d7", @"o": @"\u00d7", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u00f7", @"o": @"\u00f7", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"=", @"o": @"=", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"_", @"o": @"_", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"*", @"o": @"*", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"&", @"o": @"&", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"$", @"o": @"$", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"#", @"o": @"#", @"t": @(0), @"w": @(1.00)}
        ],
        @[
            @{@"l": @"\"", @"o": @"\"", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"'", @"o": @"'", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"(", @"o": @"(", @"t": @(0), @"w": @(1.00)},
            @{@"l": @")", @"o": @")", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"/", @"o": @"/", @"t": @(0), @"w": @(1.00)},
            @{@"l": @":", @"o": @":", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"@", @"o": @"@", @"t": @(0), @"w": @(1.00)},
            @{@"l": @",", @"o": @",", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"?", @"o": @"?", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"!", @"o": @"!", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u232b", @"o": @"", @"t": @(2), @"w": @(1.30)}
        ],
        @[
            @{@"l": @"\u1000\u1001\u1002", @"o": @"", @"t": @(3), @"w": @(1.20)},
            @{@"l": @"\U0001f310", @"o": @"", @"t": @(4), @"w": @(0.95)},
            @{@"l": @"%", @"o": @"%", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"Space", @"o": @" ", @"t": @(5), @"w": @(3.10)},
            @{@"l": @".", @"o": @".", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u104b", @"o": @"\u104b", @"t": @(0), @"w": @(0.95)},
            @{@"l": @"Enter", @"o": @"\n", @"t": @(6), @"w": @(1.50)}
        ]
        ];
    }
    return @[
        @[
            @{@"l": @"\u1006", @"o": @"\u1006", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1010", @"o": @"\u1010", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1014", @"o": @"\u1014", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1019", @"o": @"\u1019", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1021", @"o": @"\u1021", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1015", @"o": @"\u1015", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1000", @"o": @"\u1000", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1004", @"o": @"\u1004", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u101e", @"o": @"\u101e", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1005", @"o": @"\u1005", @"t": @(0), @"w": @(1.00)}
        ],
        @[
            @{@"l": @"\u1031", @"o": @"\u1031", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u103b", @"o": @"\u103b", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u102d", @"o": @"\u102d", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u103a", @"o": @"\u103a", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u102b", @"o": @"\u102b", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u1037", @"o": @"\u1037", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u103c", @"o": @"\u103c", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u102f", @"o": @"\u102f", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u1030", @"o": @"\u1030", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1038", @"o": @"\u1038", @"t": @(0), @"w": @(1.00)}
        ],
        @[
            @{@"l": @"\u21e7", @"o": @"", @"t": @(1), @"w": @(1.35)},
            @{@"l": @"\u1016", @"o": @"\u1016", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1011", @"o": @"\u1011", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1001", @"o": @"\u1001", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u101c", @"o": @"\u101c", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u1018", @"o": @"\u1018", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u100a", @"o": @"\u100a", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u25cc\u102c", @"o": @"\u102c", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u232b", @"o": @"", @"t": @(2), @"w": @(1.35)}
        ],
        @[
            @{@"l": @"\u1041\u1042\u1043", @"o": @"", @"t": @(3), @"w": @(1.20)},
            @{@"l": @"\U0001f310", @"o": @"", @"t": @(4), @"w": @(0.95)},
            @{@"l": @"\u101b", @"o": @"\u101b", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"Space", @"o": @" ", @"t": @(5), @"w": @(3.10)},
            @{@"l": @"\u101a", @"o": @"\u101a", @"t": @(0), @"w": @(1.00)},
            @{@"l": @"\u104b", @"o": @"\u104b", @"t": @(0), @"w": @(0.95)},
            @{@"l": @"Enter", @"o": @"\n", @"t": @(6), @"w": @(1.50)}
        ]
    ];
}

- (UIView *)buildLayerView:(NSInteger)idx forSize:(CGSize)size {
    NSArray<NSArray<NSDictionary *> *> *rows = [self rowsForLayer:idx];
    CGFloat width = size.width;
    CGFloat height = size.height;
    if (width <= 0 || height <= 0 || rows.count == 0) return nil;

    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    container.backgroundColor = [UIColor clearColor];

    BOOL isWide = (width >= 500.0);
    CGFloat outerPadX = isWide ? 6.0 : 3.0;
    CGFloat outerPadY = isWide ? 8.0 : 6.0;
    CGFloat gapX = isWide ? 6.0 : 3.0;
    CGFloat gapY = isWide ? 8.0 : 7.0;
    CGFloat rowHeight = (height - (outerPadY * 2.0) - (gapY * (rows.count - 1))) / rows.count;

    CGFloat mmFontSize = isWide ? (rowHeight * 0.42) : 18.0;
    if (isWide && mmFontSize < 21.0) mmFontSize = 21.0;
    if (isWide && mmFontSize > 26.0) mmFontSize = 26.0;
    CGFloat sysFontSize = isWide ? (mmFontSize - 1.0) : 17.5;
    CGFloat actFontSize = isWide ? (rowHeight * 0.28) : 13.5;
    if (isWide && actFontSize < 15.0) actFontSize = 15.0;
    if (isWide && actFontSize > 18.0) actFontSize = 18.0;

    MMEnsureFontLoaded();
    NSString *psName = gMMFontPSNameCF ? (__bridge NSString *)gMMFontPSNameCF : kMMFontPSName;
    UIFont *cachedMMFont = (psName.length > 0) ? MMTargetUIFont(mmFontSize) : nil;
    UIFont *cachedSysFont = [UIFont systemFontOfSize:sysFontSize];
    UIFont *cachedActionFont = [UIFont boldSystemFontOfSize:actFontSize];

    UIColor *normalBg = [UIColor whiteColor];
    UIColor *actionBg = [UIColor colorWithRed:0.64 green:0.68 blue:0.74 alpha:1.0];
    UIColor *shiftActiveBg = [UIColor colorWithRed:0.20 green:0.45 blue:0.86 alpha:1.0];
    UIColor *borderCol = [UIColor colorWithWhite:0.42 alpha:1.0];
    UIColor *shadowCol = [UIColor blackColor];

    for (NSUInteger r = 0; r < rows.count; r++) {
        NSArray<NSDictionary *> *row = rows[r];
        CGFloat totalFlex = 0.0;
        for (NSDictionary *k in row) {
            totalFlex += [k[@"w"] floatValue];
        }

        CGFloat usableWidth = width - (outerPadX * 2.0) - (gapX * (row.count - 1));
        CGFloat x = outerPadX;
        CGFloat y = outerPadY + r * (rowHeight + gapY);

        for (NSUInteger c = 0; c < row.count; c++) {
            NSDictionary *k = row[c];
            CGFloat flex = [k[@"w"] floatValue];
            CGFloat kw = (totalFlex > 0.0) ? (usableWidth * (flex / totalFlex)) : 26.0;
            NSInteger ktype = [k[@"t"] integerValue];

            UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
            btn.frame = CGRectMake(floorf(x), floorf(y), floorf(kw), floorf(rowHeight));
            btn.exclusiveTouch = YES;
            btn.layer.cornerRadius = isWide ? 6.0 : 5.0;
            btn.layer.borderWidth = 0.5;
            btn.layer.borderColor = borderCol.CGColor;
            btn.layer.shadowColor = shadowCol.CGColor;
            btn.layer.shadowOffset = CGSizeMake(0.0, 1.0);
            btn.layer.shadowOpacity = 0.28;
            btn.layer.shadowRadius = 0.0;
            btn.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:btn.bounds cornerRadius:(isWide ? 6.0 : 5.0)].CGPath;

            BOOL isAction = (ktype != 0 && ktype != 5);
            UIColor *baseBg = normalBg;
            if (isAction) {
                if (ktype == 1 && idx == 1) {
                    baseBg = shiftActiveBg;
                    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
                } else {
                    baseBg = actionBg;
                    [btn setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
                }
                btn.titleLabel.font = cachedActionFont;
                btn.titleLabel.adjustsFontSizeToFitWidth = YES;
                btn.titleLabel.minimumScaleFactor = 0.65;
            } else {
                baseBg = normalBg;
                [btn setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
                btn.titleLabel.font = (ktype == 0 && cachedMMFont) ? cachedMMFont : cachedSysFont;
                btn.titleLabel.clipsToBounds = NO;
                btn.clipsToBounds = NO;
                btn.titleLabel.adjustsFontSizeToFitWidth = YES;
                btn.titleLabel.minimumScaleFactor = 0.7;
            }
            btn.backgroundColor = baseBg;

            UIImage *customKeyImg = nil;
            if (ktype == 0) {
                NSString *outStr = k[@"o"];
                if (outStr.length == 1) {
                    unichar outCh = [outStr characterAtIndex:0];
                    if (outCh == 0x103C || outCh == 0x102F || outCh == 0x1030) {
                        customKeyImg = MMRenderCombiningKeyImage(outCh, btn.bounds.size, mmFontSize);
                    }
                }
            }
            if (customKeyImg) {
                [btn setImage:customKeyImg forState:UIControlStateNormal];
                btn.adjustsImageWhenHighlighted = NO;
                btn.accessibilityLabel = k[@"l"];
            } else {
                [btn setTitle:k[@"l"] forState:UIControlStateNormal];
            }
            objc_setAssociatedObject(btn, "mmKeyDef", k, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(btn, "mmBaseBg", baseBg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [btn addTarget:self action:@selector(onKeyTouchDown:) forControlEvents:UIControlEventTouchDown];
            [btn addTarget:self action:@selector(onKeyTap:) forControlEvents:UIControlEventTouchUpInside];
            [btn addTarget:self action:@selector(onKeyTouchCancel:) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
            [container addSubview:btn];

            x += kw + gapX;
        }
    }
    return container;
}

- (void)rebuildKeys {
    [self stopBackspaceTimers];
    CGSize curSize = self.bounds.size;
    if (curSize.width <= 0 || curSize.height <= 0) return;

    if (!CGSizeEqualToSize(curSize, _lastBuiltSize)) {
        for (int i = 0; i < 3; i++) {
            if (_layerViews[i]) {
                [_layerViews[i] removeFromSuperview];
                _layerViews[i] = nil;
            }
        }
        _lastBuiltSize = curSize;
    }

    NSInteger idx = self.layerIndex;
    if (idx < 0 || idx > 2) idx = 0;
    if (!_layerViews[idx]) {
        _layerViews[idx] = [self buildLayerView:idx forSize:curSize];
        if (_layerViews[idx]) {
            [self addSubview:_layerViews[idx]];
        }
    }
    for (int i = 0; i < 3; i++) {
        if (_layerViews[i]) {
            _layerViews[i].hidden = (i != idx);
        }
    }
    _lastBuiltLayer = idx;
}

- (void)onKeyTouchDown:(UIButton *)sender {
    MMPlayKeyClickSound();
    NSDictionary *k = objc_getAssociatedObject(sender, "mmKeyDef");
    NSInteger ktype = [k[@"t"] integerValue];
    BOOL isAction = (ktype != 0 && ktype != 5);
    sender.backgroundColor = isAction
        ? [UIColor colorWithRed:0.50 green:0.54 blue:0.60 alpha:1.0]
        : [UIColor colorWithRed:0.80 green:0.84 blue:0.89 alpha:1.0];

    if (ktype == 2) {
        [self stopBackspaceTimers];
        UIKeyboardImpl *impl = [UIKeyboardImpl activeInstance];
        if (impl && [impl respondsToSelector:@selector(deleteFromInput)]) {
            MMNotifyBackspace();
            [impl deleteFromInput];
        }
        _backspaceDelayTimer = [NSTimer scheduledTimerWithTimeInterval:0.42
                                                                 target:self
                                                               selector:@selector(onBackspaceStartRepeat:)
                                                               userInfo:nil
                                                                repeats:NO];
    }
}

- (void)onKeyTouchCancel:(UIButton *)sender {
    [self stopBackspaceTimers];
    UIColor *baseBg = objc_getAssociatedObject(sender, "mmBaseBg");
    if (baseBg) {
        sender.backgroundColor = baseBg;
    }
}

- (void)onKeyTap:(UIButton *)sender {
    [self stopBackspaceTimers];
    UIColor *baseBg = objc_getAssociatedObject(sender, "mmBaseBg");
    if (baseBg) {
        sender.backgroundColor = baseBg;
    }

    NSDictionary *k = objc_getAssociatedObject(sender, "mmKeyDef");
    if (!k) return;

    NSInteger ktype = [k[@"t"] integerValue];
    if (ktype == 2) {
        // Already deleted on TouchDown
        return;
    }

    NSString *output = k[@"o"];
    UIKeyboardImpl *impl = [UIKeyboardImpl activeInstance];

    if (ktype == 1) {
        // Shift toggle (also returns from symbols to normal)
        self.layerIndex = (self.layerIndex == 0) ? 1 : 0;
        [self rebuildKeys];
    } else if (ktype == 3) {
        // Symbols / Alpha toggle
        self.layerIndex = (self.layerIndex == 2) ? 0 : 2;
        [self rebuildKeys];
    } else if (ktype == 4) {
        // Globe: switch to next active keyboard
        if (impl) {
            MMSwitchToNextInputMode(impl, self);
        }
    } else if (ktype == 7) {
        // Emoji: jump directly to Emoji keyboard if enabled, else cycle next keyboard
        if (impl) {
            BOOL switched = NO;
            typedef NSArray *(*ActiveModesFn)(void);
            static ActiveModesFn activeFn = NULL;
            static dispatch_once_t onceTok;
            dispatch_once(&onceTok, ^{
                activeFn = (ActiveModesFn)dlsym(RTLD_DEFAULT, "UIKeyboardGetActiveInputModes");
            });
            NSString *emojiMode = nil;
            if (activeFn) {
                NSArray *modes = activeFn();
                for (id m in modes) {
                    if ([m isKindOfClass:[NSString class]] && [(NSString *)m rangeOfString:@"emoji" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                        emojiMode = (NSString *)m;
                        break;
                    }
                }
            }
            SEL setModeSel = NSSelectorFromString(@"setInputMode:");
            if (emojiMode && [impl respondsToSelector:setModeSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                [impl performSelector:setModeSel withObject:emojiMode];
#pragma clang diagnostic pop
                switched = YES;
            }
            if (!switched) {
                MMSwitchToNextInputMode(impl, self);
            }
        }
    } else if (ktype == 5 || ktype == 6 || ktype == 0) {
        MMInsertMyanmarText(output);
        if (self.layerIndex == 1 && ktype == 0) {
            self.layerIndex = 0;
            [self rebuildKeys];
        }
    }
}

@end

static void MMUpdateLayoutOverlay(UIKeyboardLayoutStar *layout) {
    NSString *mode = MMGetCurrentInputMode();
    BOOL isTarget = (mode && [mode hasPrefix:kMMTargetModePrefix]);
    MMKeyboardOverlayView *existing = (MMKeyboardOverlayView *)[layout viewWithTag:kMMOverlayTag];

    if (isTarget) {
        if (!existing) {
            existing = [[MMKeyboardOverlayView alloc] initWithFrame:layout.bounds];
            [layout addSubview:existing];
        } else {
            if (!CGRectEqualToRect(existing.frame, layout.bounds)) {
                existing.frame = layout.bounds;
            }
            if ([layout.subviews lastObject] != existing) {
                [layout bringSubviewToFront:existing];
            }
        }
    } else if (existing) {
        [existing removeFromSuperview];
    }
}

%hook UIKeyboardLayoutStar

- (void)layoutSubviews {
    %orig;
    MMUpdateLayoutOverlay(self);
}

- (void)showKeyboardType:(NSInteger)type withAppearance:(NSInteger)appearance {
    %orig;
    MMUpdateLayoutOverlay(self);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    MMKeyboardOverlayView *existing = (MMKeyboardOverlayView *)[self viewWithTag:kMMOverlayTag];
    if (existing && !existing.hidden && existing.userInteractionEnabled) {
        CGPoint pt = [self convertPoint:point toView:existing];
        if (CGRectContainsPoint(existing.bounds, pt)) {
            UIView *hit = [existing hitTest:pt withEvent:event];
            return hit ? hit : existing;
        }
    }
    return %orig;
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    MMKeyboardOverlayView *existing = (MMKeyboardOverlayView *)[self viewWithTag:kMMOverlayTag];
    if (existing && !existing.hidden) return;
    %orig;
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    MMKeyboardOverlayView *existing = (MMKeyboardOverlayView *)[self viewWithTag:kMMOverlayTag];
    if (existing && !existing.hidden) return;
    %orig;
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    MMKeyboardOverlayView *existing = (MMKeyboardOverlayView *)[self viewWithTag:kMMOverlayTag];
    if (existing && !existing.hidden) return;
    %orig;
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    MMKeyboardOverlayView *existing = (MMKeyboardOverlayView *)[self viewWithTag:kMMOverlayTag];
    if (existing && !existing.hidden) return;
    %orig;
}

%end

%hook NSString

- (CGSize)sizeWithFont:(UIFont *)font {
    return %orig(MMFontForStringAndFont(self, font));
}

- (CGSize)sizeWithFont:(UIFont *)font forWidth:(CGFloat)width lineBreakMode:(NSLineBreakMode)lineBreakMode {
    return %orig(MMFontForStringAndFont(self, font), width, lineBreakMode);
}

- (CGSize)sizeWithFont:(UIFont *)font constrainedToSize:(CGSize)size {
    return %orig(MMFontForStringAndFont(self, font), size);
}

- (CGSize)sizeWithFont:(UIFont *)font constrainedToSize:(CGSize)size lineBreakMode:(NSLineBreakMode)lineBreakMode {
    return %orig(MMFontForStringAndFont(self, font), size, lineBreakMode);
}

- (CGSize)sizeWithFont:(UIFont *)font minFontSize:(CGFloat)minFontSize actualFontSize:(CGFloat *)actualFontSize forWidth:(CGFloat)width lineBreakMode:(NSLineBreakMode)lineBreakMode {
    return %orig(MMFontForStringAndFont(self, font), minFontSize, actualFontSize, width, lineBreakMode);
}

- (CGSize)sizeWithFont:(UIFont *)font forWidth:(CGFloat)width lineBreakMode:(NSLineBreakMode)lineBreakMode letterSpacing:(CGFloat)letterSpacing {
    return %orig(MMFontForStringAndFont(self, font), width, lineBreakMode, letterSpacing);
}

- (CGSize)sizeWithFont:(UIFont *)font constrainedToSize:(CGSize)size lineBreakMode:(NSLineBreakMode)lineBreakMode lineSpacing:(int)lineSpacing {
    return %orig(MMFontForStringAndFont(self, font), size, lineBreakMode, lineSpacing);
}

- (CGSize)drawAtPoint:(CGPoint)point withFont:(UIFont *)font {
    return %orig(point, MMFontForStringAndFont(self, font));
}

- (CGSize)drawAtPoint:(CGPoint)point forWidth:(CGFloat)width withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode {
    return %orig(point, width, MMFontForStringAndFont(self, font), lineBreakMode);
}

- (CGSize)drawAtPoint:(CGPoint)point forWidth:(CGFloat)width withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode letterSpacing:(CGFloat)letterSpacing {
    return %orig(point, width, MMFontForStringAndFont(self, font), lineBreakMode, letterSpacing);
}

- (CGSize)drawAtPoint:(CGPoint)point forWidth:(CGFloat)width withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode letterSpacing:(CGFloat)letterSpacing includeEmoji:(BOOL)includeEmoji {
    return %orig(point, width, MMFontForStringAndFont(self, font), lineBreakMode, letterSpacing, includeEmoji);
}

- (CGSize)drawAtPoint:(CGPoint)point forWidth:(CGFloat)width withFont:(UIFont *)font fontSize:(CGFloat)fontSize lineBreakMode:(NSLineBreakMode)lineBreakMode baselineAdjustment:(UIBaselineAdjustment)baselineAdjustment {
    return %orig(point, width, MMFontForStringAndFont(self, font), fontSize, lineBreakMode, baselineAdjustment);
}

- (CGSize)drawAtPoint:(CGPoint)point forWidth:(CGFloat)width withFont:(UIFont *)font minFontSize:(CGFloat)minFontSize actualFontSize:(CGFloat *)actualFontSize lineBreakMode:(NSLineBreakMode)lineBreakMode baselineAdjustment:(UIBaselineAdjustment)baselineAdjustment {
    return %orig(point, width, MMFontForStringAndFont(self, font), minFontSize, actualFontSize, lineBreakMode, baselineAdjustment);
}

- (CGSize)drawAtPoint:(CGPoint)point forWidth:(CGFloat)width withFont:(UIFont *)font minFontSize:(CGFloat)minFontSize actualFontSize:(CGFloat *)actualFontSize lineBreakMode:(NSLineBreakMode)lineBreakMode baselineAdjustment:(UIBaselineAdjustment)baselineAdjustment includeEmoji:(BOOL)includeEmoji {
    return %orig(point, width, MMFontForStringAndFont(self, font), minFontSize, actualFontSize, lineBreakMode, baselineAdjustment, includeEmoji);
}

- (CGSize)drawInRect:(CGRect)rect withFont:(UIFont *)font {
    return %orig(rect, MMFontForStringAndFont(self, font));
}

- (CGSize)drawInRect:(CGRect)rect withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode {
    return %orig(rect, MMFontForStringAndFont(self, font), lineBreakMode);
}

- (CGSize)drawInRect:(CGRect)rect withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode alignment:(NSTextAlignment)alignment {
    return %orig(rect, MMFontForStringAndFont(self, font), lineBreakMode, alignment);
}

- (CGSize)drawInRect:(CGRect)rect withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode alignment:(NSTextAlignment)alignment lineSpacing:(int)lineSpacing {
    return %orig(rect, MMFontForStringAndFont(self, font), lineBreakMode, alignment, lineSpacing);
}

- (CGSize)drawInRect:(CGRect)rect withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode alignment:(NSTextAlignment)alignment lineSpacing:(int)lineSpacing includeEmoji:(BOOL)includeEmoji {
    return %orig(rect, MMFontForStringAndFont(self, font), lineBreakMode, alignment, lineSpacing, includeEmoji);
}

- (CGSize)drawInRect:(CGRect)rect withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode alignment:(NSTextAlignment)alignment lineSpacing:(int)lineSpacing includeEmoji:(BOOL)includeEmoji truncationRect:(CGRect *)truncationRect {
    return %orig(rect, MMFontForStringAndFont(self, font), lineBreakMode, alignment, lineSpacing, includeEmoji, truncationRect);
}

- (CGSize)_drawInRect:(CGRect)rect withFont:(UIFont *)font lineBreakMode:(NSLineBreakMode)lineBreakMode alignment:(NSTextAlignment)alignment lineSpacing:(int)lineSpacing includeEmoji:(BOOL)includeEmoji truncationRect:(CGRect *)truncationRect {
    return %orig(rect, MMFontForStringAndFont(self, font), lineBreakMode, alignment, lineSpacing, includeEmoji, truncationRect);
}

- (CGSize)sizeWithAttributes:(NSDictionary *)attrs {
    if (MMStringHasMyanmar(self)) {
        UIFont *cur = (attrs && [attrs[NSFontAttributeName] isKindOfClass:[UIFont class]]) ? (UIFont *)attrs[NSFontAttributeName] : nil;
        UIFont *sub = MMSubstituteUIFont(cur);
        if (sub && sub != cur) {
            NSMutableDictionary *mut = attrs ? [attrs mutableCopy] : [NSMutableDictionary dictionary];
            mut[NSFontAttributeName] = sub;
            return %orig(mut);
        }
    }
    return %orig;
}

- (void)drawAtPoint:(CGPoint)point withAttributes:(NSDictionary *)attrs {
    if (MMStringHasMyanmar(self)) {
        UIFont *cur = (attrs && [attrs[NSFontAttributeName] isKindOfClass:[UIFont class]]) ? (UIFont *)attrs[NSFontAttributeName] : nil;
        UIFont *sub = MMSubstituteUIFont(cur);
        if (sub && sub != cur) {
            NSMutableDictionary *mut = attrs ? [attrs mutableCopy] : [NSMutableDictionary dictionary];
            mut[NSFontAttributeName] = sub;
            %orig(point, mut);
            return;
        }
    }
    %orig;
}

- (void)drawInRect:(CGRect)rect withAttributes:(NSDictionary *)attrs {
    if (MMStringHasMyanmar(self)) {
        UIFont *cur = (attrs && [attrs[NSFontAttributeName] isKindOfClass:[UIFont class]]) ? (UIFont *)attrs[NSFontAttributeName] : nil;
        UIFont *sub = MMSubstituteUIFont(cur);
        if (sub && sub != cur) {
            NSMutableDictionary *mut = attrs ? [attrs mutableCopy] : [NSMutableDictionary dictionary];
            mut[NSFontAttributeName] = sub;
            %orig(rect, mut);
            return;
        }
    }
    %orig;
}

- (void)drawWithRect:(CGRect)rect options:(NSStringDrawingOptions)options attributes:(NSDictionary *)attributes context:(NSStringDrawingContext *)context {
    if (MMStringHasMyanmar(self)) {
        UIFont *cur = (attributes && [attributes[NSFontAttributeName] isKindOfClass:[UIFont class]]) ? (UIFont *)attributes[NSFontAttributeName] : nil;
        UIFont *sub = MMSubstituteUIFont(cur);
        if (sub && sub != cur) {
            NSMutableDictionary *mut = attributes ? [attributes mutableCopy] : [NSMutableDictionary dictionary];
            mut[NSFontAttributeName] = sub;
            %orig(rect, options, mut, context);
            return;
        }
    }
    %orig;
}

- (CGRect)boundingRectWithSize:(CGSize)size options:(NSStringDrawingOptions)options attributes:(NSDictionary *)attributes context:(NSStringDrawingContext *)context {
    if (MMStringHasMyanmar(self)) {
        UIFont *cur = (attributes && [attributes[NSFontAttributeName] isKindOfClass:[UIFont class]]) ? (UIFont *)attributes[NSFontAttributeName] : nil;
        UIFont *sub = MMSubstituteUIFont(cur);
        if (sub && sub != cur) {
            NSMutableDictionary *mut = attributes ? [attributes mutableCopy] : [NSMutableDictionary dictionary];
            mut[NSFontAttributeName] = sub;
            return %orig(size, options, mut, context);
        }
    }
    return %orig;
}

%end

static CFAttributedStringRef MMPatchAttributedStringIfNeeded(CFAttributedStringRef attrStr, CGFloat fallbackSize, BOOL preferUIFont);

%hook UILabel

- (void)setText:(NSString *)text {
    %orig;
    if (MMStringHasMyanmar(text)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
}

- (void)setAttributedText:(NSAttributedString *)attributedText {
    CGFloat baseSz = self.font ? self.font.pointSize : 15.0;
    CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)attributedText, baseSz, YES);
    if (patched) {
        %orig((__bridge NSAttributedString *)patched);
        CFRelease(patched);
    } else {
        %orig;
    }
    if (attributedText && MMStringHasMyanmar(attributedText.string)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
}

- (void)setFont:(UIFont *)font {
    if (MMStringHasMyanmar(self.text)) {
        UIFont *f = MMSubstituteUIFont(font);
        if (f) {
            %orig(f);
            return;
        }
    }
    %orig;
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        if (self.attributedText && MMStringHasMyanmar(self.attributedText.string)) {
            CGFloat baseSz = self.font ? self.font.pointSize : 15.0;
            CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)self.attributedText, baseSz, YES);
            if (patched) {
                self.attributedText = (__bridge NSAttributedString *)patched;
                CFRelease(patched);
            }
        }
        if (MMStringHasMyanmar(self.text)) {
            UIFont *f = MMSubstituteUIFont(self.font);
            if (f && f != self.font) self.font = f;
        }
    }
}

- (void)layoutSubviews {
    if (MMStringHasMyanmar(self.text)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
    %orig;
}

%end

%hook UIButton

- (void)setTitle:(NSString *)title forState:(UIControlState)state {
    %orig;
    if (MMStringHasMyanmar(title)) {
        UIFont *f = MMSubstituteUIFont(self.titleLabel.font);
        if (f && f != self.titleLabel.font) self.titleLabel.font = f;
    }
}

- (void)setAttributedTitle:(NSAttributedString *)title forState:(UIControlState)state {
    CGFloat baseSz = self.titleLabel.font ? self.titleLabel.font.pointSize : 15.0;
    CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)title, baseSz, YES);
    if (patched) {
        %orig((__bridge NSAttributedString *)patched, state);
        CFRelease(patched);
    } else {
        %orig;
    }
}

%end

%hook CATextLayer

- (void)setString:(id)string {
    if ([string isKindOfClass:[NSAttributedString class]]) {
        NSAttributedString *attr = (NSAttributedString *)string;
        CGFloat sz = self.fontSize > 0.0 ? self.fontSize : 15.0;
        CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)attr, sz, NO);
        if (patched) {
            %orig((__bridge id)patched);
            CFRelease(patched);
            return;
        }
    }
    %orig;
    if ([string isKindOfClass:[NSString class]] && MMStringHasMyanmar((NSString *)string)) {
        MMEnsureFontLoaded();
        if (gMMCGFont) {
            self.font = gMMCGFont;
        }
    }
}

- (void)setFont:(CFTypeRef)font {
    id curStr = self.string;
    if ([curStr isKindOfClass:[NSString class]] && MMStringHasMyanmar((NSString *)curStr)) {
        MMEnsureFontLoaded();
        if (gMMCGFont) {
            %orig(gMMCGFont);
            return;
        }
    }
    %orig;
}

%end

static pthread_key_t gMMAttrDrawKey;
static pthread_once_t gMMAttrDrawOnce = PTHREAD_ONCE_INIT;

static void MMInitAttrDrawKey(void) {
    pthread_key_create(&gMMAttrDrawKey, NULL);
}

static BOOL MMIsInAttrDraw(void) {
    pthread_once(&gMMAttrDrawOnce, MMInitAttrDrawKey);
    return pthread_getspecific(gMMAttrDrawKey) != NULL;
}

static void MMSetInAttrDraw(BOOL inDraw) {
    pthread_once(&gMMAttrDrawOnce, MMInitAttrDrawKey);
    pthread_setspecific(gMMAttrDrawKey, inDraw ? (void *)1 : NULL);
}

%hook NSAttributedString

- (void)drawInRect:(CGRect)rect {
    if (!MMIsInAttrDraw()) {
        CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)self, 15.0, YES);
        if (patched) {
            MMSetInAttrDraw(YES);
            [(__bridge NSAttributedString *)patched drawInRect:rect];
            MMSetInAttrDraw(NO);
            CFRelease(patched);
            return;
        }
    }
    %orig;
}

- (void)drawAtPoint:(CGPoint)point {
    if (!MMIsInAttrDraw()) {
        CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)self, 15.0, YES);
        if (patched) {
            MMSetInAttrDraw(YES);
            [(__bridge NSAttributedString *)patched drawAtPoint:point];
            MMSetInAttrDraw(NO);
            CFRelease(patched);
            return;
        }
    }
    %orig;
}

- (void)drawWithRect:(CGRect)rect options:(NSStringDrawingOptions)options context:(NSStringDrawingContext *)context {
    if (!MMIsInAttrDraw()) {
        CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)self, 15.0, YES);
        if (patched) {
            MMSetInAttrDraw(YES);
            [(__bridge NSAttributedString *)patched drawWithRect:rect options:options context:context];
            MMSetInAttrDraw(NO);
            CFRelease(patched);
            return;
        }
    }
    %orig;
}

- (CGRect)boundingRectWithSize:(CGSize)size options:(NSStringDrawingOptions)options context:(NSStringDrawingContext *)context {
    if (!MMIsInAttrDraw()) {
        CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)self, 15.0, YES);
        if (patched) {
            MMSetInAttrDraw(YES);
            CGRect r = [(__bridge NSAttributedString *)patched boundingRectWithSize:size options:options context:context];
            MMSetInAttrDraw(NO);
            CFRelease(patched);
            return r;
        }
    }
    return %orig;
}

- (CGSize)size {
    if (!MMIsInAttrDraw()) {
        CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)self, 15.0, YES);
        if (patched) {
            MMSetInAttrDraw(YES);
            CGSize s = [(__bridge NSAttributedString *)patched size];
            MMSetInAttrDraw(NO);
            CFRelease(patched);
            return s;
        }
    }
    return %orig;
}

%end

static void MMInjectWebFontInViewTree(UIView *view, int depth) {
    if (!view || depth > 4) return;
    if ([view respondsToSelector:@selector(webView)]) {
        MMInjectWebFontHelper(view, NO);
    }
    for (UIView *sub in view.subviews) {
        MMInjectWebFontInViewTree(sub, depth + 1);
    }
}

%hook UITextField

- (void)setText:(NSString *)text {
    %orig;
    if (MMStringHasMyanmar(text)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
}

- (void)setFont:(UIFont *)font {
    if (MMStringHasMyanmar(self.text)) {
        UIFont *f = MMSubstituteUIFont(font);
        if (f) {
            %orig(f);
            return;
        }
    }
    %orig;
}

%end

%hook UITextView

- (void)setText:(NSString *)text {
    %orig;
    if (MMStringHasMyanmar(text)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
    MMInjectWebFontInViewTree(self, 0);
}

- (void)setAttributedText:(NSAttributedString *)attributedText {
    CGFloat baseSz = self.font ? self.font.pointSize : 15.0;
    CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded((__bridge CFAttributedStringRef)attributedText, baseSz, YES);
    if (patched) {
        %orig((__bridge NSAttributedString *)patched);
        CFRelease(patched);
    } else {
        %orig;
    }
    if (attributedText && MMStringHasMyanmar(attributedText.string)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
    MMInjectWebFontInViewTree(self, 0);
}

- (void)setContentToHTMLString:(NSString *)htmlString {
    %orig;
    if (MMStringHasMyanmar(htmlString) || MMStringHasMyanmar(self.text)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
    MMInjectWebFontInViewTree(self, 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MMInjectWebFontInViewTree(self, 0);
    });
}

- (void)setFont:(UIFont *)font {
    if (MMStringHasMyanmar(self.text)) {
        UIFont *f = MMSubstituteUIFont(font);
        if (f) {
            %orig(f);
            return;
        }
    }
    %orig;
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        if (MMStringHasMyanmar(self.text)) {
            UIFont *f = MMSubstituteUIFont(self.font);
            if (f && f != self.font) self.font = f;
        }
        MMInjectWebFontInViewTree(self, 0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.window) {
                if (MMStringHasMyanmar(self.text)) {
                    UIFont *f = MMSubstituteUIFont(self.font);
                    if (f && f != self.font) self.font = f;
                }
                MMInjectWebFontInViewTree(self, 0);
            }
        });
    }
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    MMResetRecentBuffer();
    %orig;
}

%end

@interface UITextContentView : UIView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, retain) UIFont *font;
@end

%hook UITextContentView

- (void)setText:(NSString *)text {
    %orig;
    if (text.length == 0) {
        MMResetRecentBuffer();
    } else if (MMStringHasMyanmar(text)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
    MMInjectWebFontInViewTree(self, 0);
}

- (void)setContentToHTMLString:(NSString *)htmlString {
    %orig;
    if (htmlString.length == 0) {
        MMResetRecentBuffer();
    } else if (MMStringHasMyanmar(htmlString) || MMStringHasMyanmar(self.text)) {
        UIFont *f = MMSubstituteUIFont(self.font);
        if (f && f != self.font) self.font = f;
    }
    MMInjectWebFontInViewTree(self, 0);
}

- (void)setFont:(UIFont *)font {
    if (MMStringHasMyanmar(self.text)) {
        UIFont *f = MMSubstituteUIFont(font);
        if (f) {
            %orig(f);
            return;
        }
    }
    %orig;
}

- (BOOL)becomeFirstResponder {
    BOOL ok = %orig;
    if (ok) {
        MMInjectWebFontInViewTree(self, 0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.window) MMInjectWebFontInViewTree(self, 0);
        });
    }
    return ok;
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        if (MMStringHasMyanmar(self.text)) {
            UIFont *f = MMSubstituteUIFont(self.font);
            if (f && f != self.font) self.font = f;
        }
        MMInjectWebFontInViewTree(self, 0);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.window) {
                if (MMStringHasMyanmar(self.text)) {
                    UIFont *f = MMSubstituteUIFont(self.font);
                    if (f && f != self.font) self.font = f;
                }
                MMInjectWebFontInViewTree(self, 0);
            }
        });
    }
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    MMResetRecentBuffer();
    %orig;
}

%end

%hook UIWebDocumentView

- (void)setText:(NSString *)text {
    %orig;
    if (MMStringHasMyanmar(text)) {
        MMInjectWebFontHelper(self, NO);
    }
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    MMResetRecentBuffer();
    %orig;
}

- (void)webView:(id)webView didFinishLoadForFrame:(id)frame {
    %orig;
    objc_setAssociatedObject(self, "mmWebInjected", nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(self, "mmWebScannedMM", nil, OBJC_ASSOCIATION_ASSIGN);
    MMInjectWebFontHelper(self, NO);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.window) MMInjectWebFontHelper(self, NO);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.window) MMInjectWebFontHelper(self, NO);
    });
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        MMInjectWebFontHelper(self, NO);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.window) MMInjectWebFontHelper(self, NO);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.window) MMInjectWebFontHelper(self, NO);
        });
    }
}

- (void)loadHTMLString:(NSString *)string baseURL:(NSURL *)baseURL {
    %orig;
    objc_setAssociatedObject(self, "mmWebInjected", nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(self, "mmWebScannedMM", nil, OBJC_ASSOCIATION_ASSIGN);
    dispatch_async(dispatch_get_main_queue(), ^{
        MMInjectWebFontHelper(self, NO);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.window) MMInjectWebFontHelper(self, NO);
    });
}

%end

static BOOL MMRangeHasMyanmar(CFStringRef string, CFRange range) {
    if (!string || range.length <= 0) return NO;
    CFIndex totalLen = CFStringGetLength(string);
    if (range.location < 0 || range.location >= totalLen) return NO;
    CFIndex end = range.location + range.length;
    if (end > totalLen) end = totalLen;
    CFIndex checkEnd = (range.location + 64 < end) ? (range.location + 64) : end;

    for (CFIndex i = range.location; i < checkEnd; i++) {
        UniChar c = CFStringGetCharacterAtIndex(string, i);
        if (MMIsMyanmarUniChar(c)) {
            return YES;
        }
    }
    return NO;
}

static BOOL MMIsLastResortFont(CTFontRef font) {
    if (!font) return YES;
    CFStringRef ps = CTFontCopyPostScriptName(font);
    if (!ps) return NO;
    BOOL isLR = (CFStringFind(ps, CFSTR("LastResort"), 0).location != kCFNotFound);
    CFRelease(ps);
    return isLR;
}

static BOOL MMNameMatchesTargetFont(CFStringRef name) {
    if (!name) return NO;
    if (gMMFontPSNameCF && CFStringCompare(name, gMMFontPSNameCF, kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
        return YES;
    }
    if (CFStringCompare(name, (__bridge CFStringRef)kMMFontPSName, kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
        return YES;
    }
    if (kMMFontFamily.length > 0 && CFStringCompare(name, (__bridge CFStringRef)kMMFontFamily, kCFCompareCaseInsensitive) == kCFCompareEqualTo) {
        return YES;
    }
    return NO;
}

static CTFontRef MMCreateMyanmarCTFont(CTFontRef currentFont) {
    MMEnsureFontLoaded();
    if (!gMMCGFont) return NULL;
    if (currentFont && gMMFontPSNameCF) {
        CFStringRef curPS = CTFontCopyPostScriptName(currentFont);
        if (curPS) {
            BOOL same = CFEqual(curPS, gMMFontPSNameCF);
            CFRelease(curPS);
            if (same) return NULL;
        }
    }
    CGFloat size = currentFont ? CTFontGetSize(currentFont) : 16.0;
    if (size <= 0.0) size = 16.0;
    return CTFontCreateWithGraphicsFont(gMMCGFont, size, NULL, NULL);
}

static CFArrayRef MMInsertDescriptorIntoCascade(CFArrayRef orig) {
    MMEnsureFontLoaded();
    if (!gMMFontDesc) return orig;

    CFMutableArrayRef mut = orig
        ? CFArrayCreateMutableCopy(kCFAllocatorDefault, 0, orig)
        : CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
    if (orig) CFRelease(orig);
    if (!mut) return NULL;

    CFIndex count = CFArrayGetCount(mut);
    if (count == 0) {
        CFArrayAppendValue(mut, gMMFontDesc);
    } else {
        CFTypeRef first = CFArrayGetValueAtIndex(mut, 0);
        if (first != gMMFontDesc) {
            CFArrayInsertValueAtIndex(mut, 0, gMMFontDesc);
        }
    }
    return mut;
}

static CFArrayRef (*orig_CTFontCopyDefaultCascadeListForLanguages)(CTFontRef font, CFArrayRef languagePrefList) = NULL;
static CFArrayRef replaced_CTFontCopyDefaultCascadeListForLanguages(CTFontRef font, CFArrayRef languagePrefList) {
    CFArrayRef orig = orig_CTFontCopyDefaultCascadeListForLanguages
        ? orig_CTFontCopyDefaultCascadeListForLanguages(font, languagePrefList)
        : NULL;
    return MMInsertDescriptorIntoCascade(orig);
}

static CFArrayRef (*orig_CTFontCopyDefaultCascadeList)(CTFontRef font) = NULL;
static CFArrayRef replaced_CTFontCopyDefaultCascadeList(CTFontRef font) {
    CFArrayRef orig = orig_CTFontCopyDefaultCascadeList
        ? orig_CTFontCopyDefaultCascadeList(font)
        : NULL;
    return MMInsertDescriptorIntoCascade(orig);
}

static CTFontRef (*orig_CTFontCreateWithFontDescriptor)(CTFontDescriptorRef descriptor, CGFloat size, const CGAffineTransform *matrix) = NULL;
static CTFontRef replaced_CTFontCreateWithFontDescriptor(CTFontDescriptorRef descriptor, CGFloat size, const CGAffineTransform *matrix) {
    CTFontRef res = orig_CTFontCreateWithFontDescriptor ? orig_CTFontCreateWithFontDescriptor(descriptor, size, matrix) : NULL;
    if ((!res || MMIsLastResortFont(res)) && descriptor) {
        CFTypeRef nameAttr = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute);
        CFTypeRef famAttr = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute);
        BOOL matched = (nameAttr && CFGetTypeID(nameAttr) == CFStringGetTypeID() && MMNameMatchesTargetFont((CFStringRef)nameAttr))
                    || (famAttr && CFGetTypeID(famAttr) == CFStringGetTypeID() && MMNameMatchesTargetFont((CFStringRef)famAttr));
        if (nameAttr) CFRelease(nameAttr);
        if (famAttr) CFRelease(famAttr);
        if (matched) {
            MMEnsureFontLoaded();
            if (gMMCGFont) {
                if (res) CFRelease(res);
                return CTFontCreateWithGraphicsFont(gMMCGFont, (size > 0.0 ? size : 14.0), matrix, NULL);
            }
        }
    }
    return res;
}

static CTFontRef (*orig_CTFontCreateWithName)(CFStringRef name, CGFloat size, const CGAffineTransform *matrix) = NULL;
static CTFontRef replaced_CTFontCreateWithName(CFStringRef name, CGFloat size, const CGAffineTransform *matrix) {
    CTFontRef res = orig_CTFontCreateWithName ? orig_CTFontCreateWithName(name, size, matrix) : NULL;
    if ((!res || MMIsLastResortFont(res)) && MMNameMatchesTargetFont(name)) {
        MMEnsureFontLoaded();
        if (gMMCGFont) {
            if (res) CFRelease(res);
            return CTFontCreateWithGraphicsFont(gMMCGFont, (size > 0.0 ? size : 14.0), matrix, NULL);
        }
    }
    return res;
}

static CTFontRef (*orig_CTFontCreateForString)(CTFontRef currentFont, CFStringRef string, CFRange range) = NULL;
static CTFontRef replaced_CTFontCreateForString(CTFontRef currentFont, CFStringRef string, CFRange range) {
    if (string && range.location >= 0 && range.location < CFStringGetLength(string)) {
        if (MMIsMyanmarUniChar(CFStringGetCharacterAtIndex(string, range.location))) {
            CTFontRef mm = MMCreateMyanmarCTFont(currentFont);
            if (mm) return mm;
        }
    }
    CTFontRef res = orig_CTFontCreateForString ? orig_CTFontCreateForString(currentFont, string, range) : NULL;
    if ((!res || MMIsLastResortFont(res)) && MMRangeHasMyanmar(string, range)) {
        CTFontRef mm = MMCreateMyanmarCTFont(currentFont);
        if (mm) {
            if (res) CFRelease(res);
            return mm;
        }
    }
    return res;
}

static CTFontRef (*orig_CTFontCreateForStringWithLanguage)(CTFontRef currentFont, CFStringRef string, CFRange range, CFStringRef language) = NULL;
static CTFontRef replaced_CTFontCreateForStringWithLanguage(CTFontRef currentFont, CFStringRef string, CFRange range, CFStringRef language) {
    if (string && range.location >= 0 && range.location < CFStringGetLength(string)) {
        if (MMIsMyanmarUniChar(CFStringGetCharacterAtIndex(string, range.location))) {
            CTFontRef mm = MMCreateMyanmarCTFont(currentFont);
            if (mm) return mm;
        }
    }
    CTFontRef res = orig_CTFontCreateForStringWithLanguage
        ? orig_CTFontCreateForStringWithLanguage(currentFont, string, range, language)
        : NULL;
    if ((!res || MMIsLastResortFont(res)) && MMRangeHasMyanmar(string, range)) {
        CTFontRef mm = MMCreateMyanmarCTFont(currentFont);
        if (mm) {
            if (res) CFRelease(res);
            return mm;
        }
    }
    return res;
}

static CTFontRef (*orig_CTFontCreateForCharactersWithLanguage)(CTFontRef currentFont, const UniChar *characters, CFIndex length, CFStringRef language) = NULL;
static CTFontRef replaced_CTFontCreateForCharactersWithLanguage(CTFontRef currentFont, const UniChar *characters, CFIndex length, CFStringRef language) {
    if (characters && length > 0 && MMIsMyanmarUniChar(characters[0])) {
        CTFontRef mm = MMCreateMyanmarCTFont(currentFont);
        if (mm) return mm;
    }
    CTFontRef res = orig_CTFontCreateForCharactersWithLanguage
        ? orig_CTFontCreateForCharactersWithLanguage(currentFont, characters, length, language)
        : NULL;
    if ((!res || MMIsLastResortFont(res)) && characters && length > 0) {
        CFIndex scan = (length > 64) ? 64 : length;
        for (CFIndex i = 0; i < scan; i++) {
            if (MMIsMyanmarUniChar(characters[i])) {
                CTFontRef mm = MMCreateMyanmarCTFont(currentFont);
                if (mm) {
                    if (res) CFRelease(res);
                    return mm;
                }
                break;
            }
        }
    }
    return res;
}

static CTFontRef (*orig_CTFontCreateCopyWithSymbolicTraits)(CTFontRef font, CGFloat size, const CGAffineTransform *matrix, CTFontSymbolicTraits symTraitValue, CTFontSymbolicTraits symTraitMask) = NULL;
static CTFontRef replaced_CTFontCreateCopyWithSymbolicTraits(CTFontRef font, CGFloat size, const CGAffineTransform *matrix, CTFontSymbolicTraits symTraitValue, CTFontSymbolicTraits symTraitMask) {
    CTFontRef res = orig_CTFontCreateCopyWithSymbolicTraits
        ? orig_CTFontCreateCopyWithSymbolicTraits(font, size, matrix, symTraitValue, symTraitMask)
        : NULL;
    if (!res && font) {
        CFStringRef ps = CTFontCopyPostScriptName(font);
        BOOL isTarget = (ps && MMNameMatchesTargetFont(ps));
        if (ps) CFRelease(ps);
        if (isTarget) {
            MMEnsureFontLoaded();
            if (gMMCGFont) {
                CGFloat sz = (size > 0.0) ? size : CTFontGetSize(font);
                return CTFontCreateWithGraphicsFont(gMMCGFont, (sz > 0.0 ? sz : 15.0), matrix, NULL);
            }
        }
    }
    return res;
}

static CFAttributedStringRef MMPatchAttributedStringIfNeeded(CFAttributedStringRef attrStr, CGFloat fallbackSize, BOOL preferUIFont) {
    if (!attrStr) return NULL;
    CFStringRef raw = CFAttributedStringGetString(attrStr);
    if (!raw) return NULL;
    CFIndex len = CFStringGetLength(raw);
    if (len <= 0) return NULL;

    CFIndex scanLimit = (len > 8192) ? 8192 : len;
    BOOL hasMM = NO;
    for (CFIndex i = 0; i < scanLimit; i++) {
        if (MMIsMyanmarUniChar(CFStringGetCharacterAtIndex(raw, i))) {
            hasMM = YES;
            break;
        }
    }
    if (!hasMM) return NULL;

    MMEnsureFontLoaded();
    if (!gMMCGFont) return NULL;

    CFMutableAttributedStringRef mut = CFAttributedStringCreateMutableCopy(kCFAllocatorDefault, 0, attrStr);
    if (!mut) return NULL;

    NSString *targetPS = MMResolvedPSName();
    CGFloat defaultSz = (fallbackSize > 0.0) ? fallbackSize : 15.0;
    BOOL changed = NO;

    CFIndex idx = 0;
    while (idx < len) {
        UniChar c = CFStringGetCharacterAtIndex(raw, idx);
        if (MMIsMyanmarUniChar(c)) {
            CFIndex runStart = idx;
            idx++;
            while (idx < len) {
                UniChar nc = CFStringGetCharacterAtIndex(raw, idx);
                if (MMIsMyanmarUniChar(nc) || nc == 0x25CC || nc == 0x200B || nc == 0x200C || nc == 0x200D) {
                    idx++;
                } else {
                    break;
                }
            }
            CFIndex runLen = idx - runStart;
            CFTypeRef rawCTAttr = CFAttributedStringGetAttribute(mut, runStart, kCTFontAttributeName, NULL);
            CFTypeRef rawNSAttr = CFAttributedStringGetAttribute(mut, runStart, CFSTR("NSFont"), NULL);
            BOOL ctAlready = NO;
            BOOL nsAlready = NO;
            CGFloat fontSize = defaultSz;

            if (rawCTAttr) {
                if (CFGetTypeID(rawCTAttr) == CTFontGetTypeID()) {
                    CTFontRef curCT = (CTFontRef)rawCTAttr;
                    fontSize = CTFontGetSize(curCT);
                    if (gMMFontPSNameCF) {
                        CFStringRef curPS = CTFontCopyPostScriptName(curCT);
                        if (curPS) {
                            ctAlready = CFEqual(curPS, gMMFontPSNameCF);
                            CFRelease(curPS);
                        }
                    }
                } else {
                    id objAttr = (__bridge id)rawCTAttr;
                    if ([objAttr isKindOfClass:[UIFont class]]) {
                        UIFont *uf = (UIFont *)objAttr;
                        fontSize = uf.pointSize;
                        if (targetPS.length > 0 && [uf.fontName caseInsensitiveCompare:targetPS] == NSOrderedSame) {
                            ctAlready = YES;
                        }
                    }
                }
            }
            if (rawNSAttr) {
                id objNS = (__bridge id)rawNSAttr;
                if ([objNS isKindOfClass:[UIFont class]]) {
                    UIFont *uf = (UIFont *)objNS;
                    if (!rawCTAttr) fontSize = uf.pointSize;
                    if (targetPS.length > 0 && [uf.fontName caseInsensitiveCompare:targetPS] == NSOrderedSame) {
                        nsAlready = YES;
                    }
                } else if (CFGetTypeID(rawNSAttr) == CTFontGetTypeID()) {
                    CTFontRef curCT = (CTFontRef)rawNSAttr;
                    if (!rawCTAttr) fontSize = CTFontGetSize(curCT);
                    if (gMMFontPSNameCF) {
                        CFStringRef curPS = CTFontCopyPostScriptName(curCT);
                        if (curPS) {
                            nsAlready = CFEqual(curPS, gMMFontPSNameCF);
                            CFRelease(curPS);
                        }
                    }
                }
            }

            if (fontSize <= 0.0) fontSize = defaultSz;

            if (!ctAlready) {
                CTFontRef mmFont = CTFontCreateWithGraphicsFont(gMMCGFont, fontSize, NULL, NULL);
                if (mmFont) {
                    CFAttributedStringSetAttribute(mut, CFRangeMake(runStart, runLen), kCTFontAttributeName, mmFont);
                    CFRelease(mmFont);
                    changed = YES;
                }
            }
            if (!nsAlready && (preferUIFont || rawNSAttr)) {
                UIFont *mmUI = MMTargetUIFont(fontSize);
                if (mmUI) {
                    CFAttributedStringSetAttribute(mut, CFRangeMake(runStart, runLen), CFSTR("NSFont"), (__bridge CFTypeRef)mmUI);
                    changed = YES;
                }
            }
        } else {
            idx++;
        }
    }
    if (!changed) {
        CFRelease(mut);
        return NULL;
    }
    return mut;
}

static CTLineRef (*orig_CTLineCreateWithAttributedString)(CFAttributedStringRef attrString) = NULL;
static CTLineRef replaced_CTLineCreateWithAttributedString(CFAttributedStringRef attrString) {
    CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded(attrString, 15.0, NO);
    CTLineRef res = orig_CTLineCreateWithAttributedString
        ? orig_CTLineCreateWithAttributedString(patched ? patched : attrString)
        : NULL;
    if (patched) CFRelease(patched);
    return res;
}

static CTTypesetterRef (*orig_CTTypesetterCreateWithAttributedString)(CFAttributedStringRef string) = NULL;
static CTTypesetterRef replaced_CTTypesetterCreateWithAttributedString(CFAttributedStringRef string) {
    CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded(string, 15.0, NO);
    CTTypesetterRef res = orig_CTTypesetterCreateWithAttributedString
        ? orig_CTTypesetterCreateWithAttributedString(patched ? patched : string)
        : NULL;
    if (patched) CFRelease(patched);
    return res;
}

static CTTypesetterRef (*orig_CTTypesetterCreateWithAttributedStringAndOptions)(CFAttributedStringRef string, CFDictionaryRef options) = NULL;
static CTTypesetterRef replaced_CTTypesetterCreateWithAttributedStringAndOptions(CFAttributedStringRef string, CFDictionaryRef options) {
    CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded(string, 15.0, NO);
    CTTypesetterRef res = orig_CTTypesetterCreateWithAttributedStringAndOptions
        ? orig_CTTypesetterCreateWithAttributedStringAndOptions(patched ? patched : string, options)
        : NULL;
    if (patched) CFRelease(patched);
    return res;
}

static CTFramesetterRef (*orig_CTFramesetterCreateWithAttributedString)(CFAttributedStringRef attrString) = NULL;
static CTFramesetterRef replaced_CTFramesetterCreateWithAttributedString(CFAttributedStringRef attrString) {
    CFAttributedStringRef patched = MMPatchAttributedStringIfNeeded(attrString, 15.0, NO);
    CTFramesetterRef res = orig_CTFramesetterCreateWithAttributedString
        ? orig_CTFramesetterCreateWithAttributedString(patched ? patched : attrString)
        : NULL;
    if (patched) CFRelease(patched);
    return res;
}

%ctor {
    %init();
    MMEnsureFontLoaded();

    void *symCascadeLang = dlsym(RTLD_DEFAULT, "CTFontCopyDefaultCascadeListForLanguages");
    if (symCascadeLang) {
        MSHookFunction(symCascadeLang, (void *)replaced_CTFontCopyDefaultCascadeListForLanguages, (void **)&orig_CTFontCopyDefaultCascadeListForLanguages);
    }
    void *symCascade = dlsym(RTLD_DEFAULT, "CTFontCopyDefaultCascadeList");
    if (symCascade) {
        MSHookFunction(symCascade, (void *)replaced_CTFontCopyDefaultCascadeList, (void **)&orig_CTFontCopyDefaultCascadeList);
    }
    void *symDesc = dlsym(RTLD_DEFAULT, "CTFontCreateWithFontDescriptor");
    if (symDesc) {
        MSHookFunction(symDesc, (void *)replaced_CTFontCreateWithFontDescriptor, (void **)&orig_CTFontCreateWithFontDescriptor);
    }
    void *symName = dlsym(RTLD_DEFAULT, "CTFontCreateWithName");
    if (symName) {
        MSHookFunction(symName, (void *)replaced_CTFontCreateWithName, (void **)&orig_CTFontCreateWithName);
    }
    void *symForStr = dlsym(RTLD_DEFAULT, "CTFontCreateForString");
    if (symForStr) {
        MSHookFunction(symForStr, (void *)replaced_CTFontCreateForString, (void **)&orig_CTFontCreateForString);
    }
    void *symForStrLang = dlsym(RTLD_DEFAULT, "CTFontCreateForStringWithLanguage");
    if (symForStrLang) {
        MSHookFunction(symForStrLang, (void *)replaced_CTFontCreateForStringWithLanguage, (void **)&orig_CTFontCreateForStringWithLanguage);
    }
    void *symForCharsLang = dlsym(RTLD_DEFAULT, "CTFontCreateForCharactersWithLanguage");
    if (symForCharsLang) {
        MSHookFunction(symForCharsLang, (void *)replaced_CTFontCreateForCharactersWithLanguage, (void **)&orig_CTFontCreateForCharactersWithLanguage);
    }
    void *symCopyTraits = dlsym(RTLD_DEFAULT, "CTFontCreateCopyWithSymbolicTraits");
    if (symCopyTraits) {
        MSHookFunction(symCopyTraits, (void *)replaced_CTFontCreateCopyWithSymbolicTraits, (void **)&orig_CTFontCreateCopyWithSymbolicTraits);
    }
    void *symLineAttr = dlsym(RTLD_DEFAULT, "CTLineCreateWithAttributedString");
    if (symLineAttr) {
        MSHookFunction(symLineAttr, (void *)replaced_CTLineCreateWithAttributedString, (void **)&orig_CTLineCreateWithAttributedString);
    }
    void *symTypesetAttr = dlsym(RTLD_DEFAULT, "CTTypesetterCreateWithAttributedString");
    if (symTypesetAttr) {
        MSHookFunction(symTypesetAttr, (void *)replaced_CTTypesetterCreateWithAttributedString, (void **)&orig_CTTypesetterCreateWithAttributedString);
    }
    void *symTypesetOpts = dlsym(RTLD_DEFAULT, "CTTypesetterCreateWithAttributedStringAndOptions");
    if (symTypesetOpts) {
        MSHookFunction(symTypesetOpts, (void *)replaced_CTTypesetterCreateWithAttributedStringAndOptions, (void **)&orig_CTTypesetterCreateWithAttributedStringAndOptions);
    }
    void *symFramesetAttr = dlsym(RTLD_DEFAULT, "CTFramesetterCreateWithAttributedString");
    if (symFramesetAttr) {
        MSHookFunction(symFramesetAttr, (void *)replaced_CTFramesetterCreateWithAttributedString, (void **)&orig_CTFramesetterCreateWithAttributedString);
    }
}
