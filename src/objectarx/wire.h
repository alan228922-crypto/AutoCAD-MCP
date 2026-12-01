#pragma once

#import <Foundation/Foundation.h>
#include <chrono>
#include <cstdint>
#include <functional>
#include <string>

namespace write_bridge {
inline constexpr size_t kMaxFrame = 4096;
inline constexpr char kTarget[] =
    "/Users/user/Documents/AutoCAD_MCP/runtime/Approved_Line.dwg";

using DrawingReader = NSDictionary* (*)(void);
using DrawingWriter = NSDictionary* (*)(NSString*, NSDictionary*);
using DrawingLister = NSDictionary* (*)(NSString*, NSDictionary*);
bool requestReady(const std::string& frame, bool endOfInput);
std::string reply(const std::string& frame, DrawingReader readDrawing, DrawingWriter drawLine, DrawingLister list,
                  DrawingLister entity = nullptr, DrawingLister layers = nullptr);
inline constexpr unsigned kLayerCursor = 32;
inline constexpr unsigned kVertexCursor = 33;

struct LiveScope {
    NSString* document;
    uint64_t revision;
    NSString* owner;
    unsigned filter;
};

// Filter values 0–31 are Model filters; 32 and 33 identify layer and vertex cursors.
class LiveCursor {
public:
    LiveCursor();
    NSString* make(const LiveScope& scope, NSString* handle, uint64_t now) const;
    NSString* resume(NSString* token, const LiveScope& scope, uint64_t now, NSString** handle) const;

private:
    NSString* signature(NSString* payload) const;
    NSString* session_;
    unsigned char key_[32];
};

NSString* newLiveToken();
bool validHandle(id value);
bool validEntityType(id value);
bool validLayerName(id value);
unsigned liveFilter(NSArray* types);
NSMutableDictionary* liveIdentity(const LiveScope& scope);
NSDictionary* detailPage(NSString* identifier, NSMutableDictionary* result, NSMutableDictionary* page,
                         NSString* key, NSUInteger offset, NSUInteger count, NSUInteger limit,
                         const std::function<NSDictionary*(NSUInteger)>& read,
                         const std::function<NSString*(NSUInteger, NSDictionary*)>& next);
NSDictionary* livePage(NSString* identifier, const LiveScope& scope, const LiveCursor& cursor,
                       uint64_t now, NSUInteger limit, std::chrono::steady_clock::time_point stopAt,
                       const std::function<bool()>& done, const std::function<NSDictionary*()>& read,
                       const std::function<void()>& step);
}
