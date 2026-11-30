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
std::string reply(const std::string& frame, DrawingReader readDrawing, DrawingWriter drawLine, DrawingLister list);

struct LiveScope {
    NSString* document;
    uint64_t revision;
    NSString* owner;
    unsigned filter;
};

// The method, drawing ID and space are fixed to v2.list_entities/legacy/Model.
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
NSDictionary* livePage(NSString* identifier, const LiveScope& scope, const LiveCursor& cursor,
                       uint64_t now, NSUInteger limit, std::chrono::steady_clock::time_point stopAt,
                       const std::function<bool()>& done, const std::function<NSDictionary*()>& read,
                       const std::function<void()>& step);
}
