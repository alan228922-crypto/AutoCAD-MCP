#pragma once

#import <Foundation/Foundation.h>
#include <string>

namespace write_bridge {
inline constexpr size_t kMaxFrame = 4096;
inline constexpr char kTarget[] =
    "/Users/user/Documents/AutoCAD_MCP/runtime/Approved_Line.dwg";

using DrawingReader = NSDictionary* (*)(void);
using DrawingWriter = NSDictionary* (*)(NSString*, NSDictionary*);
std::string reply(const std::string& frame, DrawingReader readDrawing, DrawingWriter drawLine);
}
