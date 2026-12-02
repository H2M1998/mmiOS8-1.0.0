#import <Foundation/Foundation.h>
#include <string.h>

static NSArray<NSString *> *CGFontCachePaths(void) {
    return @[
        @"/System/Library/Fonts/Cache/CGFontCache@3x.plist",
        @"/System/Library/Fonts/Cache/CGFontCache@2x.plist",
        @"/System/Library/Fonts/Cache/CGFontCache.plist",
        @"/System/Library/Fonts/CGFontCache@3x.plist",
        @"/System/Library/Fonts/CGFontCache@2x.plist",
        @"/System/Library/Fonts/CGFontCache.plist"
    ];
}

static NSArray<NSString *> *FallbackPlistPaths(void) {
    return @[
        @"/System/Library/Frameworks/CoreText.framework/DefaultFontFallbacks.plist",
        @"/System/Library/Frameworks/CoreText.framework/Resources/DefaultFontFallbacks.plist",
        @"/System/Library/PrivateFrameworks/CoreText.framework/DefaultFontFallbacks.plist"
    ];
}

static NSString * const kBackupDir = @"/var/mobile/Library/MMiOS8Backup";
static NSString * const kFontFileName = @"Pyidaungsu.ttf";
static NSString * const kFontInstallPath = @"/System/Library/Fonts/Cache/Pyidaungsu.ttf";
static NSString * const kFontPSName = @"Pyidaungsu";
static NSString * const kFontFamily = @"Pyidaungsu";

static NSString *BackupNameForPath(NSString *path) {
    return [[path stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByAppendingString:@".bak"];
}

static BOOL EnsureBackup(NSString *srcPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:srcPath]) return NO;

    [fm createDirectoryAtPath:kBackupDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dstPath = [kBackupDir stringByAppendingPathComponent:BackupNameForPath(srcPath)];
    if (![fm fileExistsAtPath:dstPath]) {
        NSError *err = nil;
        if (![fm copyItemAtPath:srcPath toPath:dstPath error:&err]) {
            NSLog(@"[mmfontpatch] Backup failed for %@: %@", srcPath, err);
            return NO;
        }
    }
    return YES;
}

static NSMutableDictionary *ReadMutablePlist(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    NSError *err = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListMutableContainersAndLeaves
                                                        format:NULL
                                                         error:&err];
    if ([obj isKindOfClass:[NSMutableDictionary class]]) {
        return (NSMutableDictionary *)obj;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        return [obj mutableCopy];
    }
    return nil;
}

static BOOL WriteBinaryPlist(NSDictionary *dict, NSString *path) {
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data) {
        NSLog(@"[mmfontpatch] Serialization failed: %@", err);
        return NO;
    }
    return [data writeToFile:path atomically:YES];
}

static void PatchFallbackArray(NSMutableArray *arr) {
    if (!arr || [arr containsObject:kFontPSName]) return;
    if (arr.count > 0 && ![arr[0] isKindOfClass:[NSString class]]) return;
    NSUInteger insertIdx = (arr.count >= 1) ? 1 : 0;
    [arr insertObject:kFontPSName atIndex:insertIdx];
}

static int DoInstall(void) {
    for (NSString *cgPath in CGFontCachePaths()) {
        if (EnsureBackup(cgPath)) {
            NSMutableDictionary *cgCache = ReadMutablePlist(cgPath);
            if (cgCache) {
                id namesObj = cgCache[@"Names"];
                if ([namesObj isKindOfClass:[NSMutableDictionary class]]) {
                    NSMutableDictionary *names = (NSMutableDictionary *)namesObj;
                    NSString *targetVal = kFontInstallPath;
                    for (id val in [names allValues]) {
                        if ([val isKindOfClass:[NSString class]]) {
                            targetVal = [(NSString *)val hasPrefix:@"/"] ? kFontInstallPath : kFontFileName;
                            break;
                        }
                    }
                    names[kFontPSName] = targetVal;
                    names[kFontFamily] = targetVal;
                } else {
                    cgCache[kFontPSName] = kFontInstallPath;
                }

                id traitsObj = cgCache[@"TraitMappings"];
                if ([traitsObj isKindOfClass:[NSMutableDictionary class]]) {
                    NSMutableDictionary *traits = (NSMutableDictionary *)traitsObj;
                    traits[kFontFamily] = [@{ @"Plain": kFontPSName, @"Regular": kFontPSName } mutableCopy];
                }
                WriteBinaryPlist(cgCache, cgPath);
            }
        }
    }

    for (NSString *fbPath in FallbackPlistPaths()) {
        if (EnsureBackup(fbPath)) {
            NSMutableDictionary *fallbacks = ReadMutablePlist(fbPath);
            if (fallbacks) {
                for (NSString *key in [fallbacks allKeys]) {
                    id entry = fallbacks[key];
                    if ([entry isKindOfClass:[NSMutableArray class]]) {
                        PatchFallbackArray((NSMutableArray *)entry);
                    } else if ([entry isKindOfClass:[NSMutableDictionary class]]) {
                        NSMutableDictionary *sub = (NSMutableDictionary *)entry;
                        for (NSString *subKey in [sub allKeys]) {
                            id subEntry = sub[subKey];
                            if ([subEntry isKindOfClass:[NSMutableArray class]]) {
                                PatchFallbackArray((NSMutableArray *)subEntry);
                            }
                        }
                    }
                }
                if (!fallbacks[@"default"]) {
                    fallbacks[@"default"] = [NSMutableArray arrayWithObject:kFontPSName];
                }
                WriteBinaryPlist(fallbacks, fbPath);
            }
        }
    }

    printf("MMiOS8 Font patched successfully for %s.\n", [kFontPSName UTF8String]);
    return 0;
}

static int DoUninstall(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *allPaths = [NSMutableArray array];
    [allPaths addObjectsFromArray:CGFontCachePaths()];
    [allPaths addObjectsFromArray:FallbackPlistPaths()];

    for (NSString *origPath in allPaths) {
        NSString *bak = [kBackupDir stringByAppendingPathComponent:BackupNameForPath(origPath)];
        if ([fm fileExistsAtPath:bak]) {
            [fm removeItemAtPath:origPath error:nil];
            [fm copyItemAtPath:bak toPath:origPath error:nil];
        }
    }

    printf("MMiOS8 Font backups restored.\n");
    return 0;
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        if (argc >= 2 && strcmp(argv[1], "uninstall") == 0) {
            return DoUninstall();
        }
        return DoInstall();
    }
}
