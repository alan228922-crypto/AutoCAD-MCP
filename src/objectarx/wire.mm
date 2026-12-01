#include "wire.h"
#import <CommonCrypto/CommonHMAC.h>
#include <charconv>
#include <cstring>

namespace write_bridge {
namespace {
bool validId(id identifier) {
    if (![identifier isKindOfClass:NSString.class] || [identifier length] != 32) return false;
    auto* allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    return [identifier rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

NSString* hex(const unsigned char* bytes, size_t size) {
    static const char digits[] = "0123456789abcdef";
    std::string result(size * 2, '0');
    for (size_t i = 0; i < size; ++i) {
        result[2 * i] = digits[bytes[i] >> 4];
        result[2 * i + 1] = digits[bytes[i] & 15];
    }
    return [NSString stringWithUTF8String:result.c_str()];
}

bool decimal(NSString* value, uint64_t& number) {
    const char* start = value.UTF8String;
    if (!start || !*start || (*start == '0' && start[1]) || value.length > 20) return false;
    const char* end = start + std::strlen(start);
    auto parsed = std::from_chars(start, end, number);
    return parsed.ec == std::errc{} && parsed.ptr == end;
}

NSArray* supportedTypes() {
    return @[@"LINE", @"LWPOLYLINE", @"CIRCLE", @"ARC", @"INSERT"];
}

bool validLimit(id limit) {
    return [limit isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)limit) != CFBooleanGetTypeID() &&
        !CFNumberIsFloatType((__bridge CFNumberRef)limit) && [limit longLongValue] >= 1 && [limit longLongValue] <= 100;
}

bool validLiveFields(NSDictionary* fields) {
    if (![fields[@"drawing_id"] isEqual:@"legacy"] || !validLimit(fields[@"limit"])) return false;
    id types = fields[@"types"];
    if (types) {
        if (![types isKindOfClass:NSArray.class] || [types count] < 1 || [types count] > 5) return false;
        NSSet* unique = [NSSet setWithArray:types];
        if (unique.count != [types count] || ![unique isSubsetOfSet:[NSSet setWithArray:supportedTypes()]]) return false;
    }
    return fields.count == 2 + (types != nil) + (fields[@"cursor"] != nil);
}

bool validDetailFields(NSDictionary* fields, bool entity) {
    if (![fields[@"drawing_id"] isEqual:@"legacy"]) return false;
    id limit = fields[entity ? @"vertex_limit" : @"limit"];
    if ((!entity || limit) && !validLimit(limit)) return false;
    if (entity && !validHandle(fields[@"handle"])) return false;
    return fields.count == 1 + entity + (limit != nil) + (fields[@"cursor"] != nil);
}

bool exactPoint(id p, double x) {
    if (![p isKindOfClass:NSArray.class] || [p count] != 3) return false;
    NSArray* point = p;
    for (NSUInteger i = 0; i < point.count; ++i) {
        id n = point[i];
        if (![n isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)n) == CFBooleanGetTypeID() ||
            [n doubleValue] != (i == 0 ? x : 0)) return false;
    }
    return true;
}

std::string envelope(id identifier, bool success, NSDictionary* data) {
    NSDictionary* response = @{
        @"id": identifier ?: NSNull.null, @"success": @(success), @"data": data
    };
    NSData* bytes = [NSJSONSerialization dataWithJSONObject:response options:0 error:nil];
    if (!bytes) return {};
    return std::string(static_cast<const char*>(bytes.bytes), bytes.length) + "\n";
}

std::string boundedEnvelope(id identifier, NSDictionary* data) {
    auto result = envelope(identifier, !data[@"error"], data);
    if (result.empty() || result.size() > kMaxFrame) {
        return envelope(identifier, false, @{@"error": @"RESPONSE_TOO_LARGE"});
    }
    return result;
}

NSDictionary* decodeRequest(const std::string& frame) {
    NSData* raw = [NSData dataWithBytes:frame.data() length:frame.size()];
    if (![[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding] ||
        frame.find('\0') != std::string::npos) return nil;
    id decoded = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
    return [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
}
}

NSString* newLiveToken() {
    unsigned char bytes[16];
    arc4random_buf(bytes, sizeof(bytes));
    return hex(bytes, sizeof(bytes));
}

bool validHandle(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] == 0 || [value length] > 16 ||
        [value hasPrefix:@"0"]) return false;
    auto* allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEF"];
    return [value rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

bool validEntityType(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] == 0 || [value length] > 255) return false;
    unichar initial = [value characterAtIndex:0];
    auto* allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"];
    return initial >= 'A' && initial <= 'Z' &&
        [value rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

bool validLayerName(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] == 0 ||
        [value lengthOfBytesUsingEncoding:NSUTF32LittleEndianStringEncoding] > 255 * 4) return false;
    auto* controls = [NSCharacterSet characterSetWithRange:NSMakeRange(0, 32)];
    return [value rangeOfCharacterFromSet:controls].location == NSNotFound &&
           [value rangeOfString:@"\x7f"].location == NSNotFound;
}

unsigned liveFilter(NSArray* types) {
    if (!types) return 0;
    NSArray* supported = supportedTypes();
    unsigned mask = 0;
    for (NSUInteger i = 0; i < supported.count; ++i) {
        if ([types containsObject:supported[i]]) mask |= 1u << i;
    }
    return mask;
}

LiveCursor::LiveCursor() : session_(newLiveToken()) {
    arc4random_buf(key_, sizeof(key_));
}

NSString* LiveCursor::signature(NSString* payload) const {
    const char* bytes = payload.UTF8String;
    unsigned char digest[32];
    CCHmac(kCCHmacAlgSHA256, key_, sizeof(key_), bytes, std::strlen(bytes), digest);
    return hex(digest, sizeof(digest));
}

NSString* LiveCursor::make(const LiveScope& scope, NSString* handle, uint64_t now) const {
    NSString* payload = [@[session_, scope.document, @(scope.revision).stringValue,
                           @(now + 600).stringValue, @(scope.filter).stringValue, scope.owner, handle]
                         componentsJoinedByString:@"."];
    return [payload stringByAppendingFormat:@".%@", signature(payload)];
}

NSString* LiveCursor::resume(NSString* token, const LiveScope& scope, uint64_t now, NSString** handle) const {
    if (![token isKindOfClass:NSString.class] || token.length > 256 ||
        [token lengthOfBytesUsingEncoding:NSUTF8StringEncoding] != token.length) return @"INVALID_CURSOR";
    NSArray<NSString*>* parts = [token componentsSeparatedByString:@"."];
    uint64_t revision, expires, filter;
    if (parts.count != 8 || !validId(parts[0]) || !validId(parts[1]) || !decimal(parts[2], revision) ||
        !decimal(parts[3], expires) || expires == 0 || !decimal(parts[4], filter) || filter > kVertexCursor ||
        !validHandle(parts[5]) || !validHandle(parts[6]) || parts[7].length != 64 ||
        !validId([parts[7] substringToIndex:32]) || !validId([parts[7] substringFromIndex:32])) {
        return @"INVALID_CURSOR";
    }
    if (![parts[0] isEqual:session_]) return @"CURSOR_STALE";
    NSString* payload = [token substringToIndex:token.length - 65];
    __attribute__((objc_precise_lifetime)) NSString* expectedSignature = signature(payload);
    const char* expected = expectedSignature.UTF8String;
    const char* actual = parts[7].UTF8String;
    unsigned mismatch = 0;
    for (size_t i = 0; i < 64; ++i) mismatch |= expected[i] ^ actual[i];
    if (mismatch || filter != scope.filter) return @"INVALID_CURSOR";
    if (![parts[1] isEqual:scope.document] || revision != scope.revision ||
        now >= expires) return @"CURSOR_STALE";
    if (![parts[5] isEqual:scope.owner]) return filter == kVertexCursor ? @"INVALID_CURSOR" : @"CURSOR_STALE";
    *handle = parts[6];
    return nil;
}

NSMutableDictionary* liveIdentity(const LiveScope& scope) {
    return [@{@"source": @"autocad_objectarx", @"drawing_id": @"legacy",
              @"path": [NSString stringWithUTF8String:kTarget], @"document_token": scope.document,
              @"revision": @(scope.revision)} mutableCopy];
}

NSDictionary* detailPage(NSString* identifier, NSMutableDictionary* result, NSMutableDictionary* page,
                         NSString* key, NSUInteger offset, NSUInteger count, NSUInteger limit,
                         const std::function<NSDictionary*(NSUInteger)>& read,
                         const std::function<NSString*(NSUInteger, NSDictionary*)>& next) {
    NSMutableArray* rows = [NSMutableArray array];
    page[key] = rows;
    page[@"next_cursor"] = NSNull.null;
    for (NSUInteger i = offset; i < count && rows.count < limit; ++i) {
        NSDictionary* item = read(i);
        if (!item || ![NSJSONSerialization isValidJSONObject:item]) return @{@"error": @"INVALID_GEOMETRY"};
        id previous = page[@"next_cursor"];
        [rows addObject:item];
        page[@"next_cursor"] = i + 1 == count ? (id)NSNull.null : next(i, item);
        auto trial = envelope(identifier, true, result);
        if (trial.empty()) return @{@"error": @"INVALID_GEOMETRY"};
        if (trial.size() > kMaxFrame) {
            [rows removeLastObject];
            if (!rows.count) return @{@"error": @"ITEM_TOO_LARGE"};
            page[@"next_cursor"] = previous;
            break;
        }
    }
    return result;
}

NSDictionary* livePage(NSString* identifier, const LiveScope& scope, const LiveCursor& cursor,
                       uint64_t now, NSUInteger limit, std::chrono::steady_clock::time_point stopAt,
                       const std::function<bool()>& done, const std::function<NSDictionary*()>& read,
                       const std::function<void()>& step) {
    NSMutableArray* rows = [NSMutableArray array];
    NSMutableDictionary* result = [@{@"source": @"autocad_objectarx", @"drawing_id": @"legacy",
        @"path": [NSString stringWithUTF8String:kTarget], @"space": @"Model", @"document_token": scope.document,
        @"revision": @(scope.revision), @"model_owner_handle": scope.owner,
        @"entities": rows, @"next_cursor": NSNull.null} mutableCopy];
    NSArray* supported = supportedTypes();
    for (unsigned scanned = 0; !done() && scanned < 256 && rows.count < limit &&
         (scanned == 0 || std::chrono::steady_clock::now() < stopAt); ++scanned) {
        NSDictionary* row = read();
        if (!row || row[@"error"]) return row ?: @{@"error": @"ENTITY_READ_FAILED"};
        NSUInteger kind = [supported indexOfObject:row[@"type"]];
        bool selected = !scope.filter || (kind != NSNotFound && (scope.filter & (1u << kind)));
        if (selected) [rows addObject:row];
        id previous = result[@"next_cursor"];
        step();
        result[@"next_cursor"] = done() ? (id)NSNull.null : cursor.make(scope, row[@"handle"], now);
        auto trial = envelope(identifier, true, result);
        if (trial.empty()) return @{@"error": @"ENTITY_READ_FAILED"};
        if (trial.size() > kMaxFrame) {
            if (selected) [rows removeLastObject];
            if (rows.count == 0) return @{@"error": @"ITEM_TOO_LARGE"};
            result[@"next_cursor"] = previous;
            break;
        }
    }
    return result;
}

bool requestReady(const std::string& frame, bool endOfInput) {
    if (endOfInput || frame.size() > kMaxFrame) return true;
    const auto lf = frame.find('\n');
    if (lf == std::string::npos) return false;
    if (lf != frame.size() - 1) return true;
    // v1 clients may wait for their response immediately after LF. v2 requires EOF.
    @autoreleasepool {
        id method = decodeRequest(frame)[@"method"];
        return ![method isKindOfClass:NSString.class] || ![method hasPrefix:@"v2."];
    }
}

std::string reply(const std::string& frame, DrawingReader readDrawing, DrawingWriter drawLine, DrawingLister list,
                  DrawingLister entity, DrawingLister layers) {
    @autoreleasepool {
        const bool oversized = frame.size() > kMaxFrame;
        NSString* frameError = oversized ? @"FRAME_TOO_LARGE" : @"INVALID_FRAME";
        if (frame.empty() || frame.find('\n') != frame.size() - 1) {
            return envelope(nil, false, @{@"error": frameError});
        }
        if (frame.size() > kMaxFrame + 1) return envelope(nil, false, @{@"error": frameError});
        NSDictionary* request = decodeRequest(frame);
        if (!request) {
            return envelope(nil, false, @{@"error": oversized ? frameError : @"INVALID_REQUEST"});
        }
        id identifier = request[@"id"];
        if (oversized) return envelope(validId(identifier) ? identifier : nil, false, @{@"error": frameError});
        if (!validId(identifier)) {
            return envelope(nil, false, @{@"error": @"INVALID_REQUEST"});
        }
        id method = request[@"method"];
        id params = request[@"params"];
        if (request.count != 3 || ![method isKindOfClass:NSString.class] ||
            ![params isKindOfClass:NSDictionary.class]) {
            return envelope(identifier, false, @{@"error": @"INVALID_REQUEST"});
        }
        bool writing = [method isEqualToString:@"draw_line"];
        NSDictionary* fields = params;
        if ([method isEqual:@"v2.capabilities"]) {
            if (fields.count != 0) return envelope(identifier, false, @{@"error": @"INVALID_REQUEST"});
            NSMutableArray* methods = [@[@"v2.capabilities", @"v2.list_entities"] mutableCopy];
            if (entity) [methods addObject:@"v2.get_entity"];
            if (layers) [methods addObject:@"v2.list_layers"];
            return envelope(identifier, true, @{@"protocol": @2, @"max_frame_bytes": @(kMaxFrame), @"methods": methods});
        }
        if ([method isEqual:@"v2.list_entities"]) {
            if (!validLiveFields(fields)) return envelope(identifier, false, @{@"error": @"INVALID_ARGUMENT"});
            return boundedEnvelope(identifier, list(identifier, fields));
        }
        bool wantEntity = [method isEqual:@"v2.get_entity"];
        if (wantEntity || [method isEqual:@"v2.list_layers"]) {
            auto handler = wantEntity ? entity : layers;
            if (!handler) return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
            if (!validDetailFields(fields, wantEntity)) {
                return envelope(identifier, false, @{@"error": @"INVALID_ARGUMENT"});
            }
            return boundedEnvelope(identifier, handler(identifier, fields));
        }
        if (!writing && ![method isEqualToString:@"get_drawing_info"]) {
            return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
        }
        id path = fields[@"path"];
        if (![path isKindOfClass:NSString.class] ||
            ![path isEqualToString:[NSString stringWithUTF8String:kTarget]]) {
            return envelope(identifier, false, @{@"error": @"TARGET_NOT_ALLOWED"});
        }
        if (writing && (fields.count != 5 ||
            ![fields[@"space"] isEqual:@"Model"] || ![fields[@"layer"] isEqual:@"0"] ||
            !exactPoint(fields[@"start_wcs"], 0) || !exactPoint(fields[@"end_wcs"], 100))) {
            return envelope(identifier, false, @{@"error": @"GEOMETRY_NOT_ALLOWED"});
        }
        if (!writing && fields.count != 1) {
            return envelope(identifier, false, @{@"error": @"INVALID_REQUEST"});
        }
        NSDictionary* result = writing ? drawLine(identifier, fields) : readDrawing();
        return boundedEnvelope(identifier, result);
    }
}
}
