#pragma once

#import <Foundation/Foundation.h>
#include <chrono>
#include <cstdint>
#include <functional>
#include <string>
#include <sys/stat.h>

namespace write_bridge {
inline constexpr size_t kMaxFrame = 4096;
inline constexpr char kTarget[] =
    "/Users/user/Documents/AutoCAD_MCP/runtime/Approved_Line.dwg";

using DrawingReader = NSDictionary* (*)(void);
using DrawingWriter = NSDictionary* (*)(NSString*, NSDictionary*);
using DrawingLister = NSDictionary* (*)(NSString*, NSDictionary*);
bool requestReady(const std::string& frame, bool endOfInput);
std::string reply(const std::string& frame, DrawingReader readDrawing, DrawingWriter drawLine, DrawingLister list,
                  DrawingLister entity = nullptr, DrawingLister layers = nullptr,
                  DrawingLister metadata = nullptr, DrawingLister approvals = nullptr,
                  DrawingLister preview = nullptr, DrawingLister apply = nullptr);
inline constexpr unsigned kLayerCursor = 32;
inline constexpr unsigned kVertexCursor = 33;
inline constexpr unsigned kRegistryCursor = 34;

struct ApprovedDrawing {
    NSString* path = nil;
    NSString* generation = nil;
    struct stat identity{};
    NSString* sha256 = nil;
    bool writesAllowed = false;
};

bool validDrawingId(id value);
bool sameApprovedFile(const struct stat& a, const struct stat& b);
NSString* readRegistry(NSString* runtime, NSDictionary** entries, NSString** generation);
NSString* verifyApproved(NSString* runtime, NSString* drawingId, ApprovedDrawing& result);
bool previewFits(NSString* identifier, NSDictionary* data);
NSString* checkNativeWriteCycle(NSString* runtime, NSString* drawingId);
NSString* checkWriteApproval(NSString* runtime, NSDictionary* preview, NSString* requestId, bool claim);

struct LiveScope {
    NSString* document;
    uint64_t revision;
    NSString* owner;
    unsigned filter;
    NSString* drawingId = @"legacy";
    NSString* path = nil;
    NSString* registryGeneration = nil;
};

// Filter values 0–31 are Model filters; 32–34 identify layer, vertex and registry cursors.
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
