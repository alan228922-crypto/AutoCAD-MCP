#include "wire.h"
#import <CommonCrypto/CommonHMAC.h>
#import <CommonCrypto/CommonDigest.h>
#include <cerrno>
#include <fcntl.h>
#include <sys/mount.h>
#include <unistd.h>
#include <charconv>
#include <cmath>
#include <cstring>
#include <ctime>
#include <string_view>
#include <vector>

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

bool jsonWhitespace(char c) {
    return c == ' ' || c == '\r' || c == '\n' || c == '\t';
}

// Supplement Foundation's grammar checks with strict object keys, trailing
// comma rejection and unsigned ticket integers before number coercion.
bool strictJsonFields(NSData* data, bool approval = false) {
    std::string_view raw(static_cast<const char*>(data.bytes), data.length);
    std::vector<NSMutableSet*> objects;
    for (size_t i = 0; i < raw.size(); ++i) {
        if (raw[i] == '{') {
            if (objects.size() == 16) return false;
            objects.push_back([NSMutableSet set]);
        } else if (raw[i] == '}' || raw[i] == ']') {
            size_t previous = i;
            while (previous && jsonWhitespace(raw[previous - 1])) --previous;
            if (previous && raw[previous - 1] == ',') return false;
            if (raw[i] == '}') {
                if (objects.empty()) return false;
                objects.pop_back();
            }
        } else if (raw[i] == '"') {
            const size_t start = i++;
            while (i < raw.size() && raw[i] != '"') {
                if (raw[i] == '\\') ++i;
                ++i;
            }
            if (i >= raw.size()) return false;
            size_t next = i + 1;
            while (next < raw.size() && jsonWhitespace(raw[next])) ++next;
            if (next == raw.size() || raw[next] != ':') continue;
            NSData* fragment = [NSData dataWithBytes:raw.data() + start length:i + 1 - start];
            NSString* key = [NSJSONSerialization JSONObjectWithData:fragment
                options:NSJSONReadingFragmentsAllowed error:nil];
            if (!key || objects.empty() || [objects.back() containsObject:key]) return false;
            [objects.back() addObject:key];
            if (approval && objects.size() == 1 && ([key isEqual:@"revision"] || [key isEqual:@"expires_at_unix"])) {
                size_t value = next + 1;
                while (value < raw.size() && jsonWhitespace(raw[value])) ++value;
                uint64_t number = 0;
                auto converted = std::from_chars(raw.data() + value, raw.data() + raw.size(), number);
                if (converted.ec != std::errc{} || converted.ptr == raw.data() + raw.size() ||
                    (*converted.ptr != ',' && *converted.ptr != '}' && !jsonWhitespace(*converted.ptr))) return false;
            }
        }
    }
    return objects.empty();
}

bool strictBoolean(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

bool linePoint(id value, double (&point)[3]) {
    if (![value isKindOfClass:NSArray.class] || [value count] != 3) return false;
    NSArray* coordinates = value;
    for (NSUInteger i = 0; i < coordinates.count; ++i) {
        id number = coordinates[i];
        if (![number isKindOfClass:NSNumber.class] || strictBoolean(number)) return false;
        point[i] = [number doubleValue];
        if (!std::isfinite(point[i]) || std::abs(point[i]) > 1e9) return false;
    }
    return point[2] == 0;
}

NSArray* supportedTypes() {
    return @[@"LINE", @"LWPOLYLINE", @"CIRCLE", @"ARC", @"INSERT"];
}

bool validLimit(id limit) {
    return [limit isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)limit) != CFBooleanGetTypeID() &&
        !CFNumberIsFloatType((__bridge CFNumberRef)limit) && [limit longLongValue] >= 1 && [limit longLongValue] <= 100;
}

bool validScopeFields(NSDictionary* fields, bool legacyAllowed = true) {
    id drawing = fields[@"drawing_id"];
    return (validDrawingId(drawing) || (legacyAllowed && [drawing isEqual:@"legacy"])) &&
        (!fields[@"document_token"] || validId(fields[@"document_token"]));
}

bool validLiveFields(NSDictionary* fields) {
    if (!validScopeFields(fields) || !validLimit(fields[@"limit"])) return false;
    id types = fields[@"types"];
    if (types) {
        if (![types isKindOfClass:NSArray.class] || [types count] < 1 || [types count] > 5) return false;
        NSSet* unique = [NSSet setWithArray:types];
        if (unique.count != [types count] || ![unique isSubsetOfSet:[NSSet setWithArray:supportedTypes()]]) return false;
    }
    return fields.count == 2 + (types != nil) + (fields[@"cursor"] != nil) + (fields[@"document_token"] != nil);
}

bool validDetailFields(NSDictionary* fields, bool entity) {
    if (!validScopeFields(fields)) return false;
    id limit = fields[entity ? @"vertex_limit" : @"limit"];
    if ((!entity || limit) && !validLimit(limit)) return false;
    if (entity && !validHandle(fields[@"handle"])) return false;
    return fields.count == 1 + entity + (limit != nil) + (fields[@"cursor"] != nil) + (fields[@"document_token"] != nil);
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

bool previewFits(NSString* identifier, NSDictionary* data) {
    const auto frame = envelope(identifier, true, data);
    return !frame.empty() && frame.size() <= kMaxFrame;
}

static bool validOperation(id operation, NSDictionary* fields) {
    if ([operation isEqual:@"move_entity"] || [operation isEqual:@"set_entity_layer"]) {
        if (![fields isKindOfClass:NSDictionary.class] || fields.count != 2 ||
            !validHandle(fields[@"handle"])) return false;
        if ([operation isEqual:@"set_entity_layer"]) return validLayerName(fields[@"layer"]);
        double delta[3];
        return linePoint(fields[@"delta_wcs"], delta) && std::hypot(delta[0], delta[1]) >= 1e-8;
    }
    if (![fields isKindOfClass:NSDictionary.class] || fields.count != 3 || !validLayerName(fields[@"layer"]) ||
        ![fields[@"layer"] lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return false;
    double start[3], end[3];
    if ([operation isEqual:@"create_line"])
        return linePoint(fields[@"start_wcs"], start) && linePoint(fields[@"end_wcs"], end) &&
               std::hypot(start[0] - end[0], start[1] - end[1]) >= 1e-8;
    if ([operation isEqual:@"create_circle"]) {
        id radius = fields[@"radius"];
        if (!linePoint(fields[@"center_wcs"], start) || ![radius isKindOfClass:NSNumber.class] ||
            strictBoolean(radius)) return false;
        const double r = [radius doubleValue];
        return r >= 1e-8 && r <= 1e9 && r <= 1e9 - std::abs(start[0]) && r <= 1e9 - std::abs(start[1]) &&
               std::abs(start[0]) <= 1e9 - r && std::abs(start[1]) <= 1e9 - r;
    }
    NSArray* vertices = fields[@"vertices_wcs"];
    if (![operation isEqual:@"create_lwpolyline"] || !strictBoolean(fields[@"closed"]) ||
        ![vertices isKindOfClass:NSArray.class]) return false;
    const bool closed = [fields[@"closed"] boolValue];
    if (vertices.count < (closed ? 3 : 2) || vertices.count > 24 || !linePoint(vertices[0], start)) return false;
    double x = start[0], y = start[1];
    for (NSUInteger i = 1; i < vertices.count; ++i) {
        if (!linePoint(vertices[i], end) || std::hypot(end[0] - x, end[1] - y) < 1e-8) return false;
        x = end[0];
        y = end[1];
    }
    const double gap = std::hypot(start[0] - x, start[1] - y);
    return closed ? gap >= 1e-8 : gap > 0;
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
        !decimal(parts[3], expires) || expires == 0 || !decimal(parts[4], filter) || filter > kRegistryCursor ||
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
    NSMutableDictionary* identity = [@{@"source": @"autocad_objectarx", @"drawing_id": scope.drawingId,
        @"path": scope.path ?: [NSString stringWithUTF8String:kTarget], @"document_token": scope.document,
        @"revision": @(scope.revision)} mutableCopy];
    if (scope.registryGeneration) identity[@"registry_generation"] = scope.registryGeneration;
    return identity;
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
    NSMutableDictionary* result = liveIdentity(scope);
    [result addEntriesFromDictionary:@{@"space": @"Model", @"model_owner_handle": scope.owner,
        @"entities": rows, @"next_cursor": NSNull.null}];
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
                  DrawingLister entity, DrawingLister layers, DrawingLister metadata, DrawingLister approvals,
                  DrawingLister preview, DrawingLister apply) {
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
        const bool previewing = [method isEqual:@"v2.preview_operation"];
        const bool applying = [method isEqual:@"v2.apply_operation"];
        if (writing || previewing || applying) {
            NSData* raw = [NSData dataWithBytes:frame.data() length:frame.size()];
            if (!strictJsonFields(raw)) return envelope(identifier, false, @{@"error": @"INVALID_REQUEST"});
        }
        NSDictionary* fields = params;
        if ([method isEqual:@"v2.capabilities"]) {
            if (fields.count != 0) return envelope(identifier, false, @{@"error": @"INVALID_REQUEST"});
            NSMutableArray* methods = [@[@"v2.capabilities", @"v2.list_entities"] mutableCopy];
            if (entity) [methods addObject:@"v2.get_entity"];
            if (layers) [methods addObject:@"v2.list_layers"];
            if (metadata) [methods addObjectsFromArray:@[@"v2.get_drawing_info", @"v2.select_drawing"]];
            if (approvals) [methods addObject:@"v2.list_approved_drawings"];
            if (preview) [methods addObject:@"v2.preview_operation"];
            if (apply) [methods addObject:@"v2.apply_operation"];
            return envelope(identifier, true, @{@"protocol": @2, @"max_frame_bytes": @(kMaxFrame), @"methods": methods});
        }
        if (previewing || applying) {
            auto handler = previewing ? preview : apply;
            if (!handler) return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
            if (!validDrawingId(fields[@"drawing_id"]) || fields.count != (previewing ? 3 : 2) ||
                (previewing && !validOperation(fields[@"operation"], fields[@"arguments"])) ||
                (applying && !validId(fields[@"preview_id"]))) {
                return envelope(identifier, false, @{@"error": @"INVALID_ARGUMENT"});
            }
            return boundedEnvelope(identifier, handler(identifier, fields));
        }
        const bool selecting = [method isEqual:@"v2.select_drawing"];
        if (selecting || [method isEqual:@"v2.get_drawing_info"]) {
            if (!metadata) return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
            if (!validScopeFields(fields, !selecting) || fields.count != 1 + (!selecting && fields[@"document_token"])) {
                return envelope(identifier, false, @{@"error": @"INVALID_ARGUMENT"});
            }
            return boundedEnvelope(identifier, metadata(identifier, fields));
        }
        if ([method isEqual:@"v2.list_approved_drawings"]) {
            if (!approvals) return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
            if (!validLimit(fields[@"limit"]) || fields.count != 1 + (fields[@"cursor"] != nil)) {
                return envelope(identifier, false, @{@"error": @"INVALID_ARGUMENT"});
            }
            return boundedEnvelope(identifier, approvals(identifier, fields));
        }
        const bool registeredRead = validDrawingId(fields[@"drawing_id"]);
        if ([method isEqual:@"v2.list_entities"]) {
            if (registeredRead && !metadata) return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
            if (!validLiveFields(fields)) return envelope(identifier, false, @{@"error": @"INVALID_ARGUMENT"});
            return boundedEnvelope(identifier, list(identifier, fields));
        }
        bool wantEntity = [method isEqual:@"v2.get_entity"];
        if (wantEntity || [method isEqual:@"v2.list_layers"]) {
            auto handler = wantEntity ? entity : layers;
            if (!handler || (registeredRead && !metadata))
                return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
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

namespace write_bridge {
namespace {
class FileDescriptor {
public:
    explicit FileDescriptor(int fd) : fd_(fd) {}
    ~FileDescriptor() { if (fd_ >= 0) close(fd_); }
    FileDescriptor(const FileDescriptor&) = delete;
    FileDescriptor& operator=(const FileDescriptor&) = delete;
    int get() const { return fd_; }
    void reset(int fd) { if (fd_ >= 0) close(fd_); fd_ = fd; }
private:
    int fd_;
};

constexpr int kDirectoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;

bool localFile(int fd) {
    struct statfs info{};
    return fstatfs(fd, &info) == 0 && (info.f_flags & MNT_LOCAL);
}

bool ownerMode(const struct stat& info, mode_t mode) {
    return info.st_uid == getuid() && (info.st_mode & 07777) == mode;
}

bool privateDirectory(int fd) {
    struct stat info{};
    return fd >= 0 && fstat(fd, &info) == 0 && S_ISDIR(info.st_mode) && ownerMode(info, 0700) && localFile(fd);
}

bool openRuntime(NSString* path, FileDescriptor& root) {
    if (![path isAbsolutePath] || ![path.pathComponents.firstObject isEqual:@"/"]) return false;
    root.reset(open("/", kDirectoryFlags));
    NSArray* names = path.pathComponents;
    for (NSUInteger i = 1; root.get() >= 0 && i < names.count; ++i) {
        NSString* name = names[i];
        if ([name isEqual:@"."] || [name isEqual:@".."]) return false;
        root.reset(openat(root.get(), name.fileSystemRepresentation, kDirectoryFlags));
    }
    return privateDirectory(root.get());
}

NSData* readPrivate(int dir, const char* name, size_t limit, struct stat& before, bool& missing) {
    FileDescriptor file(openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC));
    if (file.get() < 0) {
        missing = errno == ENOENT;
        return nil;
    }
    if (fstat(file.get(), &before) != 0 || !S_ISREG(before.st_mode) || !ownerMode(before, 0600) ||
        before.st_nlink != 1 || before.st_size <= 0 || static_cast<uint64_t>(before.st_size) > limit ||
        !localFile(file.get())) return nil;
    NSMutableData* bytes = [NSMutableData dataWithLength:static_cast<NSUInteger>(before.st_size)];
    size_t offset = 0;
    while (offset < bytes.length) {
        auto count = read(file.get(), static_cast<char*>(bytes.mutableBytes) + offset, bytes.length - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return nil;
        offset += static_cast<size_t>(count);
    }
    struct stat after{}, named{};
    if (fstat(file.get(), &after) || fstatat(dir, name, &named, AT_SYMLINK_NOFOLLOW) ||
        !sameApprovedFile(before, after) || !sameApprovedFile(before, named)) return nil;
    return bytes;
}

NSString* digest(NSData* data) {
    unsigned char buffer[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, static_cast<CC_LONG>(data.length), buffer);
    return hex(buffer, sizeof(buffer));
}

bool unsignedString(id input, uint64_t& value) {
    return [input isKindOfClass:NSString.class] && decimal(input, value);
}

bool validDigest(id input) {
    if (![input isKindOfClass:NSString.class] || [input length] != 64) return false;
    return validId([input substringToIndex:32]) && validId([input substringFromIndex:32]);
}

bool unsignedNumber(id value, uint64_t& number) {
    return [value isKindOfClass:NSNumber.class] && !strictBoolean(value) &&
        decimal([value stringValue], number);
}

bool sameOperation(NSString* operation, NSDictionary* a, NSDictionary* b) {
    if (!validOperation(operation, a) || !validOperation(operation, b) ||
        (a[@"handle"] && ![a[@"handle"] isEqual:b[@"handle"]]) ||
        (a[@"layer"] && [a[@"layer"] compare:b[@"layer"] options:NSLiteralSearch] != NSOrderedSame)) return false;
    auto samePoint = [](NSArray* lhs, NSArray* rhs) {
        for (NSUInteger i = 0; i < 3; ++i)
            if ([lhs[i] doubleValue] != [rhs[i] doubleValue]) return false;
        return true;
    };
    if ([operation isEqual:@"set_entity_layer"]) return true;
    if ([operation isEqual:@"move_entity"]) return samePoint(a[@"delta_wcs"], b[@"delta_wcs"]);
    if ([operation isEqual:@"create_circle"])
        return samePoint(a[@"center_wcs"], b[@"center_wcs"]) && [a[@"radius"] doubleValue] == [b[@"radius"] doubleValue];
    if ([operation isEqual:@"create_line"])
        return samePoint(a[@"start_wcs"], b[@"start_wcs"]) && samePoint(a[@"end_wcs"], b[@"end_wcs"]);
    NSArray *lhs = a[@"vertices_wcs"], *rhs = b[@"vertices_wcs"];
    if (lhs.count != rhs.count || ![a[@"closed"] isEqual:b[@"closed"]]) return false;
    for (NSUInteger i = 0; i < lhs.count; ++i)
        if (!samePoint(lhs[i], rhs[i])) return false;
    return true;
}

bool approvalMatches(NSDictionary* ticket, NSDictionary* preview, uint64_t& expires) {
    uint64_t revision = 0, expectedRevision = 0, previewExpires = 0;
    if (ticket.count != 8 || !unsignedNumber(ticket[@"revision"], revision) ||
        !unsignedNumber(preview[@"revision"], expectedRevision) || revision != expectedRevision ||
        !unsignedNumber(ticket[@"expires_at_unix"], expires) ||
        !unsignedNumber(preview[@"expires_at_unix"], previewExpires) || expires > previewExpires ||
        !validId(preview[@"document_token"]) || !validDigest(preview[@"dwg_sha256"])) return false;
    for (NSString* key in @[@"preview_id", @"drawing_id", @"document_token", @"dwg_sha256", @"operation"]) {
        if (![ticket[key] isEqual:preview[key]]) return false;
    }
    return sameOperation(preview[@"operation"], ticket[@"arguments"], preview[@"arguments"]);
}

bool future(uint64_t timestamp) {
    const auto now = std::time(nullptr);
    return now >= 0 && timestamp > static_cast<uint64_t>(now);
}

NSString* markerConflict(int directory, NSString* name, NSString* code, NSString* inspectionError) {
    struct stat info{};
    if (fstatat(directory, name.fileSystemRepresentation, &info, AT_SYMLINK_NOFOLLOW) == 0) return code;
    return errno == ENOENT ? nil : inspectionError;
}

bool markerMatches(int directory, NSString* name, NSData* expected) {
    struct stat identity{};
    bool missing = false;
    return [readPrivate(directory, name.fileSystemRepresentation, expected.length, identity, missing)
            isEqualToData:expected];
}

NSString* claimMarker(int directory, NSString* name, NSData* request, NSString* conflict) {
    constexpr int flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
    FileDescriptor marker(openat(directory, name.fileSystemRepresentation, flags, 0600));
    if (marker.get() < 0) return errno == EEXIST ? conflict : @"WRITE_RESULT_UNCONFIRMED";
    if (fchmod(marker.get(), 0600) != 0) return @"WRITE_RESULT_UNCONFIRMED";
    size_t offset = 0;
    while (offset < request.length) {
        const auto size = write(marker.get(), static_cast<const char*>(request.bytes) + offset, request.length - offset);
        if (size < 0 && errno == EINTR) continue;
        if (size <= 0) return @"WRITE_RESULT_UNCONFIRMED";
        offset += static_cast<size_t>(size);
    }
    return fsync(marker.get()) == 0 && fsync(directory) == 0 ? nil : @"WRITE_RESULT_UNCONFIRMED";
}

bool sameDirectory(int root, int approvals) {
    struct stat opened{}, current{};
    return fstat(approvals, &opened) == 0 && fstatat(root, "approvals", &current, AT_SYMLINK_NOFOLLOW) == 0 &&
        opened.st_dev == current.st_dev && opened.st_ino == current.st_ino &&
        S_ISDIR(current.st_mode) && ownerMode(current, 0700);
}
}

bool validDrawingId(id value) {
    if (![value isKindOfClass:NSString.class] || [value isEqual:@"legacy"]) return false;
    NSString* drawing = value;
    if (!drawing.length || drawing.length > 48) return false;
    for (NSUInteger i = 0; i < drawing.length; ++i) {
        auto c = [drawing characterAtIndex:i];
        if (!(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && !(i && c == '-')) return false;
    }
    return true;
}

bool sameApprovedFile(const struct stat& a, const struct stat& b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        a.st_uid == b.st_uid && a.st_mode == b.st_mode && a.st_nlink == b.st_nlink &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}

NSString* readRegistry(NSString* runtime, NSDictionary** entries, NSString** generation) {
    FileDescriptor root(-1);
    if (!openRuntime(runtime, root)) return @"INVALID_REGISTRY";
    struct stat identity{};
    bool missing = false;
    NSData* bytes = readPrivate(root.get(), "approved-drawings.json", 16384, identity, missing);
    if (!bytes) return missing ? @"REGISTRY_UNAVAILABLE" : @"INVALID_REGISTRY";
    id parsed = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class] || [parsed count] != 2) return @"INVALID_REGISTRY";
    id version = parsed[@"version"];
    id rows = parsed[@"drawings"];
    if (!validLimit(version) || [version longLongValue] != 1 ||
        ![rows isKindOfClass:NSArray.class] || [rows count] > 64) return @"INVALID_REGISTRY";
    NSMutableDictionary* indexed = [NSMutableDictionary dictionary];
    NSMutableSet* identities = [NSMutableSet set];
    NSString* previous = nil;
    for (id row in rows) {
        if (![row isKindOfClass:NSDictionary.class] || [row count] != 5) return @"INVALID_REGISTRY";
        NSString* key = row[@"drawing_id"];
        id writable = row[@"writes_allowed"];
        uint64_t device = 0, inode = 0;
        if (!validDrawingId(key) || (previous && [previous compare:key options:NSLiteralSearch] != NSOrderedAscending) ||
            !strictBoolean(writable) ||
            !validDigest(row[@"sha256"]) || !unsignedString(row[@"device"], device) ||
            !unsignedString(row[@"inode"], inode) || !inode) return @"INVALID_REGISTRY";
        NSArray* fileId = @[@(device), @(inode)];
        if ([identities containsObject:fileId]) return @"INVALID_REGISTRY";
        [identities addObject:fileId];
        indexed[key] = row;
        previous = key;
    }
    NSData* canonical = [NSJSONSerialization dataWithJSONObject:parsed options:NSJSONWritingSortedKeys error:nil];
    if (!canonical) return @"INVALID_REGISTRY";
    NSMutableData* encoded = [canonical mutableCopy];
    [encoded appendBytes:"\n" length:1];
    if (![encoded isEqualToData:bytes]) return @"INVALID_REGISTRY";
    const auto& m = identity.st_mtimespec;
    const auto& c = identity.st_ctimespec;
    NSString* stamp = [NSString stringWithFormat:@":%lld:%llu:%lld:%lld:%lld",
        static_cast<long long>(identity.st_dev), static_cast<unsigned long long>(identity.st_ino),
        static_cast<long long>(identity.st_size),
        static_cast<long long>(m.tv_sec) * 1000000000 + m.tv_nsec,
        static_cast<long long>(c.tv_sec) * 1000000000 + c.tv_nsec];
    [encoded appendData:[stamp dataUsingEncoding:NSASCIIStringEncoding]];
    *entries = indexed;
    *generation = [digest(encoded) substringToIndex:32];
    return nil;
}

NSString* verifyApproved(NSString* runtime, NSString* drawingId, ApprovedDrawing& result) {
    if (!validDrawingId(drawingId)) return @"DRAWING_NOT_APPROVED";
    NSDictionary* entries = nil;
    NSString* current = nil;
    if (NSString* error = readRegistry(runtime, &entries, &current)) return error;
    result.generation = current;
    NSDictionary* row = entries[drawingId];
    if (!row) return @"DRAWING_NOT_APPROVED";
    FileDescriptor root(-1);
    if (!openRuntime(runtime, root)) return @"UNSAFE_DRAWING_FILE";
    FileDescriptor drawings(openat(root.get(), "drawings", kDirectoryFlags));
    if (!privateDirectory(drawings.get())) return @"UNSAFE_DRAWING_FILE";
    NSString* name = [drawingId stringByAppendingString:@".dwg"];
    bool missing = false;
    NSData* bytes = readPrivate(drawings.get(), name.fileSystemRepresentation, 32 * 1024 * 1024,
                                result.identity, missing);
    if (bytes.length < 6 || std::memcmp(bytes.bytes, "AC1032", 6) != 0) return @"UNSAFE_DRAWING_FILE";
    uint64_t device = 0, inode = 0;
    unsignedString(row[@"device"], device);
    unsignedString(row[@"inode"], inode);
    if (device != static_cast<uint64_t>(result.identity.st_dev) || inode != result.identity.st_ino ||
        ![row[@"sha256"] isEqual:digest(bytes)]) return @"DRAWING_IDENTITY_CHANGED";
    NSDictionary* after = nil;
    NSString* generation = nil;
    if (readRegistry(runtime, &after, &generation) || ![result.generation isEqual:generation]) {
        return @"DRAWING_IDENTITY_CHANGED";
    }
    result.path = [[runtime stringByAppendingPathComponent:@"drawings"] stringByAppendingPathComponent:name];
    result.sha256 = row[@"sha256"];
    result.writesAllowed = [row[@"writes_allowed"] boolValue];
    return nil;
}

NSString* checkNativeWriteCycle(NSString* runtime, NSString* drawingId) {
    if (!validDrawingId(drawingId)) return @"INVALID_ARGUMENT";
    FileDescriptor root(-1);
    if (!openRuntime(runtime, root)) return @"APPROVAL_MISMATCH";
    FileDescriptor approvals(openat(root.get(), "approvals", kDirectoryFlags));
    if (approvals.get() < 0) return errno == ENOENT ? nil : @"APPROVAL_MISMATCH";
    if (!privateDirectory(approvals.get())) return @"APPROVAL_MISMATCH";
    for (NSString* suffix in @[@".pending", @".native-pending"]) {
        if (NSString* error = markerConflict(approvals.get(), [drawingId stringByAppendingString:suffix],
                                            @"WRITE_CYCLE_PENDING", @"APPROVAL_MISMATCH")) return error;
    }
    return sameDirectory(root.get(), approvals.get()) ? nil : @"APPROVAL_MISMATCH";
}

NSString* checkWriteApproval(NSString* runtime, NSDictionary* preview, NSString* requestId, bool claim) {
    if (![preview isKindOfClass:NSDictionary.class]) return @"APPROVAL_MISMATCH";
    NSString* drawing = preview[@"drawing_id"];
    NSString* previewId = preview[@"preview_id"];
    if (!validDrawingId(drawing) || !validId(previewId) || !validId(requestId)) return @"APPROVAL_MISMATCH";
    FileDescriptor root(-1);
    if (!openRuntime(runtime, root)) return @"APPROVAL_MISMATCH";
    FileDescriptor approvals(openat(root.get(), "approvals", kDirectoryFlags));
    const int directory = approvals.get();
    if (directory < 0) return errno == ENOENT ? @"APPROVAL_REQUIRED" : @"APPROVAL_MISMATCH";
    if (!privateDirectory(directory)) return @"APPROVAL_MISMATCH";

    NSString* attempt = [previewId stringByAppendingString:@".native-attempt"];
    NSString* nativePending = [drawing stringByAppendingString:@".native-pending"];
    if (NSString* error = markerConflict(directory, attempt, @"APPROVAL_CONSUMED", @"APPROVAL_MISMATCH")) return error;
    if (NSString* error = markerConflict(directory, nativePending, @"WRITE_CYCLE_PENDING", @"APPROVAL_MISMATCH")) return error;
    NSString* ticketName = [previewId stringByAppendingString:@".json"];
    struct stat ticketIdentity{};
    bool missing = false;
    NSData* ticketData = readPrivate(directory, ticketName.fileSystemRepresentation, 8192, ticketIdentity, missing);
    if (!ticketData) return missing ? @"APPROVAL_REQUIRED" : @"APPROVAL_MISMATCH";
    if (![[NSString alloc] initWithData:ticketData encoding:NSUTF8StringEncoding]) return @"APPROVAL_MISMATCH";
    id ticket = [NSJSONSerialization JSONObjectWithData:ticketData options:0 error:nil];
    uint64_t expires = 0;
    if (![ticket isKindOfClass:NSDictionary.class] || !strictJsonFields(ticketData, true) ||
        !approvalMatches(ticket, preview, expires) || !future(expires)) return @"APPROVAL_MISMATCH";

    NSData* request = [[requestId stringByAppendingString:@"\n"] dataUsingEncoding:NSASCIIStringEncoding];
    NSString* consumed = [previewId stringByAppendingString:@".consumed"];
    NSString* pending = [drawing stringByAppendingString:@".pending"];
    if (!markerMatches(directory, consumed, request) || !markerMatches(directory, pending, request) ||
        !sameDirectory(root.get(), directory) || !future(expires)) return @"APPROVAL_MISMATCH";
    if (!claim) return nil;

    if (NSString* error = claimMarker(directory, attempt, request, @"APPROVAL_CONSUMED")) return error;
    // Preserve the first marker if any later step cannot confirm a complete claim.
    if (claimMarker(directory, nativePending, request, @"WRITE_CYCLE_PENDING")) return @"WRITE_RESULT_UNCONFIRMED";
    struct stat sameTicket{};
    if (!sameDirectory(root.get(), directory) ||
        fstatat(directory, ticketName.fileSystemRepresentation, &sameTicket, AT_SYMLINK_NOFOLLOW) != 0 ||
        !sameApprovedFile(ticketIdentity, sameTicket) || !future(expires) ||
        !markerMatches(directory, consumed, request) || !markerMatches(directory, pending, request) ||
        !markerMatches(directory, attempt, request) || !markerMatches(directory, nativePending, request)) {
        return @"WRITE_RESULT_UNCONFIRMED";
    }
    return nil;
}
}
