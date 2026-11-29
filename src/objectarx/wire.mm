#include "wire.h"

namespace write_bridge {
namespace {
bool validId(id identifier) {
    if (![identifier isKindOfClass:NSString.class] || [identifier length] != 32) return false;
    auto* allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    return [identifier rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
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
}

std::string reply(const std::string& frame, DrawingReader readDrawing, DrawingWriter drawLine) {
    @autoreleasepool {
        if (frame.empty() || frame.size() > kMaxFrame || frame.find('\n') != frame.size() - 1) {
            return envelope(nil, false, @{@"error": @"INVALID_FRAME"});
        }
        NSData* raw = [NSData dataWithBytes:frame.data() length:frame.size()];
        id decoded = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
        if (![decoded isKindOfClass:NSDictionary.class]) {
            return envelope(nil, false, @{@"error": @"INVALID_REQUEST"});
        }
        NSDictionary* request = decoded;
        id identifier = request[@"id"];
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
        if (!writing && ![method isEqualToString:@"get_drawing_info"]) {
            return envelope(identifier, false, @{@"error": @"METHOD_NOT_ALLOWED"});
        }
        NSDictionary* fields = params;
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
        return envelope(identifier, !result[@"error"], result);
    }
}
}
