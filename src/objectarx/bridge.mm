// Socket lifecycle and Model Space read adapted from chronista-club/autocad-mcp.
// See LICENSE-upstream.
#include "wire.h"
#import <AppKit/AppKit.h>
#include <windef.h>
#include <acdocman.h>
#include <aced.h>
#include <adslib.h>
#include <dbapserv.h>
#include <dbmain.h>
#include <dbsymtb.h>
#include <dbents.h>
#include <dbpl.h>
#include <AcDbAssocDependency.h>
#include <dbdynblk.h>
#include <rxclass.h>
#include <dbtrans.h>
#include <dbhandle.h>
#import <CommonCrypto/CommonDigest.h>
#include <rxregsvc.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <codecvt>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <locale>
#include <limits.h>
#include <memory>
#include <map>
#include <stdexcept>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace {
using namespace write_bridge;
using Clock = std::chrono::steady_clock;

NSString* fromAcad(const ACHAR* name) {
    if (!name) return nil;
    try {
        auto utf8 = std::wstring_convert<std::codecvt_utf8<wchar_t>>().to_bytes(name);
        return [NSString stringWithUTF8String:utf8.c_str()];
    } catch (const std::range_error&) {
        return nil;
    }
}

template <class T>
struct CloseAcadObject {
    void operator()(T* object) const { object->close(); }
};

NSString* handleFor(const AcDbObjectId& id);
NSArray* point(const AcGePoint3d& p);

bool readTargetIdentity(struct stat& file) {
    NSString* runtime = [[NSString stringWithUTF8String:kTarget] stringByDeletingLastPathComponent];
    struct stat directory{};
    char canonical[PATH_MAX];
    return lstat(runtime.fileSystemRepresentation, &directory) == 0 && S_ISDIR(directory.st_mode) &&
        directory.st_uid == getuid() && (directory.st_mode & 07777) == 0700 &&
        realpath(kTarget, canonical) && std::strcmp(kTarget, canonical) == 0 &&
        lstat(kTarget, &file) == 0 && S_ISREG(file.st_mode) && file.st_uid == getuid() &&
        file.st_nlink == 1 && (file.st_mode & 07777) == 0600;
}

bool sameTarget(const struct stat& a, const struct stat& b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}

NSString* runtimePath() {
    return [[NSString stringWithUTF8String:kTarget] stringByDeletingLastPathComponent];
}

NSString* registeredId(NSString* path) {
    NSString* name = path.lastPathComponent;
    NSString* drawingId = name.stringByDeletingPathExtension;
    if (![name.pathExtension isEqual:@"dwg"] || !validDrawingId(drawingId)) return nil;
    NSString* folder = [runtimePath() stringByAppendingPathComponent:@"drawings"];
    return [path isEqual:[folder stringByAppendingPathComponent:name]] ? drawingId : nil;
}

bool sameApproval(const ApprovedDrawing& a, const ApprovedDrawing& b) {
    return [a.path isEqual:b.path] && [a.generation isEqual:b.generation] &&
        sameApprovedFile(a.identity, b.identity);
}

// Only the watched document/database identities persist. Iterators, IDs and opened objects stay in each page.
class LiveDrawingState final : public AcApDocManagerReactor, public AcDbDatabaseReactor {
public:
    void start(AcApDocManager* manager) {
        manager_ = manager;
        if (manager_) manager_->addReactor(this);
    }

    bool stop() {
        if (!NSThread.isMainThread || !detach()) return false;
        if (manager_) manager_->removeReactor(this);
        manager_ = nullptr;
        pending_.clear();
        approved_.clear();
        return true;
    }

    NSString* bind(AcApDocument* document, AcDbDatabase* db, const struct stat& file) {
        if (!manager_ || unexpectedThread_ || saving_) return @"DRAWING_BUSY";
        if (db != database_ || document != document_) {
            if (!detach() || db->addReactor(this) != Acad::eOk) return @"DRAWING_STATE_UNAVAILABLE";
            database_ = db;
            document_ = document;
        }
        if (hasIdentity_ && !sameTarget(file_, file)) {
            identityLost_ = true;
            rotate();
        }
        if (identityLost_) return @"UNSAFE_DRAWING_FILE";
        file_ = file;
        hasIdentity_ = true;
        if (!token_) token_ = newLiveToken();
        return nil;
    }

    bool unchanged(const LiveScope& scope) const {
        return !unexpectedThread_ && !saving_ && [token_ isEqual:scope.document] && revision_ == scope.revision;
    }

    NSString* token() const { return token_; }
    uint64_t revision() const { return revision_; }

    void beginOpen(NSString* path) {
        if (!onMainThread()) return;
        NSString* drawingId = registeredId(path);
        if (!drawingId) return;
        const std::string key(path.UTF8String);
        auto existing = pending_.find(key);
        if (existing != pending_.end()) {
            existing->second = ApprovedDrawing{};  // An ambiguous pair cannot establish provenance.
            return;
        }
        ApprovedDrawing copy;
        if (pending_.size() < 64 && !verifyApproved(runtimePath(), drawingId, copy)) pending_[key] = copy;
    }

    void endOpen(NSString* path, AcDbDatabase* db) {
        if (!onMainThread() || !registeredId(path)) return;
        auto pending = pending_.find(path.UTF8String);
        if (pending == pending_.end()) return;
        auto before = pending->second;
        pending_.erase(pending);
        if (!db) return;
        approved_.erase(db);
        ApprovedDrawing after;
        if (before.path && approved_.size() < 64 && !verifyApproved(runtimePath(), registeredId(path), after) &&
            sameApproval(before, after)) approved_[db] = after;
    }

    bool observedOpen(AcDbDatabase* db, const ApprovedDrawing& copy) const {
        auto match = approved_.find(db);
        return match != approved_.end() && sameApproval(match->second, copy);
    }

    void save(AcDbDatabase* db, bool inProgress, bool completed) {
        if (!onMainThread()) return;
        if (inProgress) approved_.erase(db);
        if (db != database_) return;
        saving_ = inProgress;
        if (completed && !identityLost_) hasIdentity_ = false;
        rotate();
    }

    void documentBecameCurrent(AcApDocument*) override { invalidate(); }
    void documentToBeActivated(AcApDocument*) override { invalidate(); }
    void documentToBeDeactivated(AcApDocument*) override { invalidate(); }
    void documentCreated(AcApDocument*) override { invalidate(); }
    void documentTitleUpdated(AcApDocument*) override { invalidate(); }
    void documentToBeDestroyed(AcApDocument* doc) override {
        if (!onMainThread()) return;
        if (doc) approved_.erase(doc->database());
        if (doc == document_) detach();
        rotate();
    }

    void objectAppended(const AcDbDatabase*, const AcDbObject*) override { changed(); }
    void objectUnAppended(const AcDbDatabase*, const AcDbObject*) override { changed(); }
    void objectReAppended(const AcDbDatabase*, const AcDbObject*) override { changed(); }
    void objectOpenedForModify(const AcDbDatabase*, const AcDbObject*) override { changed(); }
    void objectModified(const AcDbDatabase*, const AcDbObject*) override { changed(); }
    void objectErased(const AcDbDatabase*, const AcDbObject*, bool) override { changed(); }
    void proxyResurrectionCompleted(const AcDbDatabase*, const ACHAR*, AcDbObjectIdArray&) override { changed(); }
    void goodbye(const AcDbDatabase* db) override {
        if (!NSThread.isMainThread) {
            retiredOffThread_ = db;
            unexpectedThread_ = true;
        } else if (db == database_) {
            clearBinding();
        }
    }

private:
    bool onMainThread() {
        if (NSThread.isMainThread) return true;
        unexpectedThread_ = true;
        return false;
    }

    void changed() {
        if (onMainThread()) ++revision_;
    }

    void invalidate() {
        if (onMainThread()) rotate();
    }

    void rotate() {
        token_ = nil;
        revision_ = 0;
    }

    void clearBinding() {
        database_ = nullptr;
        document_ = nullptr;
        saving_ = false;
        hasIdentity_ = false;
        identityLost_ = false;
        rotate();
    }

    bool detach() {
        if (database_ && database_ != retiredOffThread_.load()) {
            const auto status = database_->removeReactor(this);
            if (status != Acad::eOk && status != Acad::eKeyNotFound) {
                unexpectedThread_ = true;  // Disable new reads if reactor ownership is uncertain.
                return false;
            }
        }
        clearBinding();
        return true;
    }

    std::map<std::string, ApprovedDrawing> pending_;
    std::map<AcDbDatabase*, ApprovedDrawing> approved_;
    AcApDocManager* manager_ = nullptr;
    AcApDocument* document_ = nullptr;
    AcDbDatabase* database_ = nullptr;
    struct stat file_{};
    bool hasIdentity_ = false;
    bool identityLost_ = false;
    bool saving_ = false;
    std::atomic<const AcDbDatabase*> retiredOffThread_{nullptr};
    std::atomic<bool> unexpectedThread_{false};
    NSString* token_ = nil;
    uint64_t revision_ = 0;
};

LiveDrawingState liveDrawing;
std::unique_ptr<LiveCursor> liveCursor;

using LiveQuery = std::function<NSDictionary*(NSString*, NSDictionary*, AcDbDatabase*, const LiveScope&, uint64_t,
                                              Clock::time_point)>;

NSDictionary* withLiveDrawing(NSString* identifier, NSDictionary* fields, const LiveQuery& query) {
    const auto started = Clock::now();
    if (!NSThread.isMainThread) return @{@"error": @"MAIN_THREAD_REQUIRED"};
    auto* manager = acDocManager;
    auto* document = manager ? manager->mdiActiveDocument() : nullptr;
    if (!document) return @{@"error": fields[@"cursor"] ? @"CURSOR_STALE" : @"NO_ACTIVE_DRAWING"};
    if (manager->curDocument() != document || !manager->isApplicationContext() ||
        !document->isQuiescent() || NSApp.modalWindow) return @{@"error": @"DRAWING_BUSY"};

    NSString* drawingId = fields[@"drawing_id"];
    const bool registered = ![drawingId isEqual:@"legacy"];
    ApprovedDrawing copy;
    if (registered) {
        if (NSString* error = verifyApproved(runtimePath(), drawingId, copy)) return @{@"error": error};
    }
    NSString* target = registered ? copy.path : [NSString stringWithUTF8String:kTarget];
    auto* db = document->database();
    if (!db) return @{@"error": @"DRAWING_STATE_UNAVAILABLE"};
    const ACHAR* databasePath = nullptr;
    if (![fromAcad(document->fileName()) isEqual:target] ||
        db->getFilename(databasePath) != Acad::eOk || ![fromAcad(databasePath) isEqual:target]) {
        return @{@"error": fields[@"cursor"] ? @"CURSOR_STALE" : @"ACTIVE_DRAWING_MISMATCH"};
    }
    struct stat identity{};
    if (registered) {
        if (!liveDrawing.observedOpen(db, copy)) return @{@"error": @"DRAWING_OPEN_NOT_VERIFIED"};
        identity = copy.identity;
    } else if (!readTargetIdentity(identity)) return @{@"error": @"UNSAFE_DRAWING_FILE"};
    if (NSString* error = liveDrawing.bind(document, db, identity)) return @{@"error": error};
    id expected = fields[@"document_token"];
    if (expected && ![expected isEqual:liveDrawing.token()]) return @{@"error": @"DOCUMENT_STALE"};

    const LiveScope scope{liveDrawing.token(), liveDrawing.revision(), nil, 0, drawingId, target, copy.generation};
    const auto now = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::seconds>(
        started.time_since_epoch()).count());
    auto* result = query(identifier, fields, db, scope, now, started);
    struct stat after{};
    if (!liveDrawing.unchanged(scope) || manager->mdiActiveDocument() != document ||
        manager->curDocument() != document || document->database() != db ||
        ![fromAcad(document->fileName()) isEqual:target] ||
        db->getFilename(databasePath) != Acad::eOk || ![fromAcad(databasePath) isEqual:target])
        return @{@"error": @"CURSOR_STALE"};
    if (registered) {
        ApprovedDrawing checked;
        if (verifyApproved(runtimePath(), drawingId, checked) || !sameApproval(copy, checked))
            return @{@"error": @"DRAWING_IDENTITY_CHANGED"};
    } else if (!readTargetIdentity(after) || !sameTarget(identity, after)) return @{@"error": @"UNSAFE_DRAWING_FILE"};
    return result;
}

NSDictionary* entitySummary(AcDbDatabase* db, AcDbEntity* entity, NSString* owner) {
    NSString* handle = handleFor(entity->objectId()).uppercaseString;
    auto* entityClass = entity->isA();
    NSString* type = entityClass ? fromAcad(db->classDxfName(entityClass)) : nil;
    if (!validEntityType(type) && entityClass) type = fromAcad(entityClass->dxfName());
    if (!validEntityType(type)) type = @"UNKNOWN";
    AcString layerName;
    if (entity->layer(layerName) != Acad::eOk) return nil;
    NSString* layer = fromAcad(layerName.kACharPtr());
    if (!validHandle(handle) || !validLayerName(layer)) return nil;
    return @{@"handle":handle, @"owner_handle":owner, @"type":type, @"layer":layer};
}

bool lookupHandle(AcDbDatabase* db, NSString* handle, AcDbObjectId& id) {
    const AcDbHandle value(static_cast<Adesk::UInt64>(std::strtoull(handle.UTF8String, nullptr, 16)));
    return db->getAcDbObjectId(id, false, value, 0) == Acad::eOk && !id.isNull() &&
        id.isValid() && !id.isErased() && !id.isEffectivelyErased() && id.database() == db;
}

NSDictionary* listModel(NSString* identifier, NSDictionary* fields, AcDbDatabase* db, const LiveScope& drawing,
                        uint64_t now, Clock::time_point started) {
    AcDbBlockTable* rawTable = nullptr;
    if (db->getBlockTable(rawTable, AcDb::kForRead) != Acad::eOk || !rawTable) {
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    }
    std::unique_ptr<AcDbBlockTable, CloseAcadObject<AcDbBlockTable>> table(rawTable);
    AcDbBlockTableRecord* rawModel = nullptr;
    if (table->getAt(ACDB_MODEL_SPACE, rawModel, AcDb::kForRead) != Acad::eOk || !rawModel) {
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    }
    std::unique_ptr<AcDbBlockTableRecord, CloseAcadObject<AcDbBlockTableRecord>> model(rawModel);
    const AcDbObjectId modelId = model->objectId();
    NSString* owner = handleFor(modelId).uppercaseString;
    if (!validHandle(owner) || !liveCursor) return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    LiveScope scope = drawing;
    scope.owner = owner;
    scope.filter = liveFilter(fields[@"types"]);

    AcDbBlockTableRecordIterator* rawIterator = nullptr;
    if (model->newIterator(rawIterator) != Acad::eOk || !rawIterator) return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    std::unique_ptr<AcDbBlockTableRecordIterator> iterator(rawIterator);
    if (id token = fields[@"cursor"]) {
        NSString* position = nil;
        if (NSString* error = liveCursor->resume(token, scope, now, &position)) return @{@"error": error};
        AcDbObjectId id;
        if (!lookupHandle(db, position, id) || iterator->seek(id) != Acad::eOk || iterator->done()) {
            return @{@"error": @"CURSOR_STALE"};
        }
        AcDbObjectId found;
        if (iterator->getEntityId(found) != Acad::eOk || found != id) return @{@"error": @"CURSOR_STALE"};
        iterator->step();
    }

    auto read = [&]() -> NSDictionary* {
        AcDbEntity* rawEntity = nullptr;
        if (iterator->getEntity(rawEntity, AcDb::kForRead) != Acad::eOk || !rawEntity) return nil;
        std::unique_ptr<AcDbEntity, CloseAcadObject<AcDbEntity>> entity(rawEntity);
        const auto id = entity->objectId();
        if (entity->ownerId() != modelId || id.database() != db) return nil;
        return entitySummary(db, entity.get(), owner);
    };
    return livePage(identifier, scope, *liveCursor, now, [fields[@"limit"] unsignedIntegerValue],
        started + std::chrono::milliseconds(25), [&] { return iterator->done(); }, read, [&] { iterator->step(); });
}

NSDictionary* listDrawing(NSString* id, NSDictionary* fields) {
    return withLiveDrawing(id, fields, listModel);
}

NSArray* normal(const AcGeVector3d& vector) {
    return @[@(vector.x), @(vector.y), @(vector.z)];
}

NSDictionary* blockGeometry(AcDbDatabase* db, AcDbBlockReference* block) {
    AcDbBlockTableRecord* raw = nullptr;
    const auto blockId = block->blockTableRecord();
    if (blockId.database() != db || acdbOpenObject(raw, blockId, AcDb::kForRead) != Acad::eOk || !raw) return nil;
    std::unique_ptr<AcDbBlockTableRecord, CloseAcadObject<AcDbBlockTableRecord>> record(raw);
    AcString rawName;
    if (record->getName(rawName) != Acad::eOk) return nil;
    NSString* name = fromAcad(rawName.kACharPtr());
    if (!validLayerName(name)) return nil;
    const auto matrix = block->blockTransform();
    NSMutableArray* rows = [NSMutableArray arrayWithCapacity:4];
    for (const auto& row : matrix.entry) [rows addObject:@[@(row[0]), @(row[1]), @(row[2]), @(row[3])]];
    const auto scale = block->scaleFactors();
    AcDbDynBlockReference dynamic(block->objectId());
    return @{@"block_name":name, @"insertion_wcs":point(block->position()), @"normal_wcs":normal(block->normal()),
             @"scale_xyz":@[@(scale.sx), @(scale.sy), @(scale.sz)], @"rotation_rad_ocs":@(block->rotation()),
             @"is_xref":@(record->isFromExternalReference() || record->isFromOverlayReference()),
             @"is_dynamic":@(dynamic.isDynamicBlock()), @"block_to_wcs":rows};
}

NSDictionary* curveGeometry(AcDbEntity* entity) {
    const auto* cls = entity->isA();
    if (cls == AcDbLine::desc()) {
        auto* line = AcDbLine::cast(entity);
        auto start = line->startPoint(), end = line->endPoint();
        return @{@"start_wcs":point(start), @"end_wcs":point(end), @"length":@(start.distanceTo(end)),
                 @"normal_wcs":normal(line->normal()), @"thickness":@(line->thickness())};
    }
    if (cls == AcDbCircle::desc()) {
        auto* circle = AcDbCircle::cast(entity);
        if (!(circle->radius() > 0)) return nil;
        return @{@"center_wcs":point(circle->center()), @"radius":@(circle->radius()),
                 @"normal_wcs":normal(circle->normal()), @"thickness":@(circle->thickness())};
    }
    auto* arc = AcDbArc::cast(entity);
    if (!(arc->radius() > 0 && arc->totalAngle() > 0)) return nil;
    return @{@"center_wcs":point(arc->center()), @"radius":@(arc->radius()),
             @"normal_wcs":normal(arc->normal()), @"thickness":@(arc->thickness()),
             @"start_rad_ocs":@(arc->startAngle()), @"end_rad_ocs":@(arc->endAngle()),
             @"sweep_rad":@(arc->totalAngle())};
}

NSDictionary* polylinePage(NSString* identifier, NSDictionary* fields, NSMutableDictionary* result,
                           NSMutableDictionary* entity, AcDbPolyline* polyline, const LiveScope& scope,
                           uint64_t now, uint64_t offset) {
    const auto count = polyline->numVerts();
    if (offset && offset >= count) return @{@"error":@"INVALID_CURSOR"};
    double constant = 0;
    const auto widthStatus = polyline->getConstantWidth(constant);
    if (widthStatus != Acad::eOk && widthStatus != Acad::eInvalidInput) return @{@"error":@"ENTITY_READ_FAILED"};
    if (widthStatus == Acad::eOk && !(constant >= 0)) return @{@"error":@"INVALID_GEOMETRY"};
    NSMutableDictionary* geometry = [@{@"closed":@(polyline->isClosed()), @"elevation":@(polyline->elevation()),
        @"normal_wcs":normal(polyline->normal()), @"thickness":@(polyline->thickness()),
        @"constant_width":widthStatus == Acad::eOk ? (id)@(constant) : NSNull.null,
        @"vertex_count":@(count), @"vertex_offset":@(offset)} mutableCopy];
    if (![NSJSONSerialization isValidJSONObject:geometry]) return @{@"error":@"INVALID_GEOMETRY"};
    entity[@"geometry"] = geometry;
    NSUInteger limit = fields[@"vertex_limit"] ? [fields[@"vertex_limit"] unsignedIntegerValue] : 20;
    bool bulges = polyline->hasBulges();
    bool widths = widthStatus != Acad::eOk && polyline->hasWidth();
    return detailPage(identifier, result, geometry, @"vertices", offset, count, limit,
        [&](NSUInteger index) -> NSDictionary* {
            const auto i = static_cast<unsigned int>(index);
            AcGePoint2d ocs;
            AcGePoint3d wcs;
            double bulge = 0, startWidth = widthStatus == Acad::eOk ? constant : 0, endWidth = startWidth;
            if (polyline->getPointAt(i, ocs) != Acad::eOk || polyline->getPointAt(i, wcs) != Acad::eOk ||
                (bulges && polyline->getBulgeAt(i, bulge) != Acad::eOk) ||
                (widths && polyline->getWidthsAt(i, startWidth, endWidth) != Acad::eOk) ||
                !(startWidth >= 0 && endWidth >= 0)) return nil;
            return @{@"xy_ocs":@[@(ocs.x), @(ocs.y)], @"point_wcs":point(wcs), @"bulge":@(bulge),
                     @"start_width":@(startWidth), @"end_width":@(endWidth)};
        }, [&](NSUInteger i, NSDictionary*) {
            return liveCursor->make(scope, [NSString stringWithFormat:@"%lX", (unsigned long)(i + 1)], now);
        });
}

NSDictionary* entityDetails(NSString* identifier, NSDictionary* fields, AcDbDatabase* db, const LiveScope& scope,
                            uint64_t now, Clock::time_point) {
    AcDbBlockTable* rawTable = nullptr;
    if (db->getBlockTable(rawTable, AcDb::kForRead) != Acad::eOk || !rawTable) {
        return @{@"error":@"MODEL_SPACE_UNAVAILABLE"};
    }
    std::unique_ptr<AcDbBlockTable, CloseAcadObject<AcDbBlockTable>> table(rawTable);
    AcDbObjectId model;
    if (table->getAt(ACDB_MODEL_SPACE, model) != Acad::eOk) return @{@"error":@"MODEL_SPACE_UNAVAILABLE"};
    table.reset();
    NSString* owner = handleFor(model).uppercaseString;
    if (!validHandle(owner) || !liveCursor) return @{@"error":@"MODEL_SPACE_UNAVAILABLE"};
    LiveScope vertexScope = scope;
    vertexScope.owner = fields[@"handle"];
    vertexScope.filter = kVertexCursor;
    uint64_t offset = 0;
    if (id token = fields[@"cursor"]) {
        NSString* position = nil;
        if (NSString* error = liveCursor->resume(token, vertexScope, now, &position)) return @{@"error":error};
        offset = std::strtoull(position.UTF8String, nullptr, 16);
    }
    AcDbObjectId objectId;
    if (!lookupHandle(db, fields[@"handle"], objectId)) return @{@"error":@"ENTITY_NOT_FOUND"};
    AcDbObject* raw = nullptr;
    if (acdbOpenObject(raw, objectId, AcDb::kForRead, false) != Acad::eOk || !raw) {
        return @{@"error":@"ENTITY_READ_FAILED"};
    }
    std::unique_ptr<AcDbObject, CloseAcadObject<AcDbObject>> object(raw);
    auto* entity = AcDbEntity::cast(object.get());
    if (!entity || entity->ownerId() != model) return @{@"error":@"ENTITY_OUTSIDE_MODEL"};
    NSMutableDictionary* summary = [entitySummary(db, entity, owner) mutableCopy];
    if (!summary) return @{@"error":@"ENTITY_READ_FAILED"};
    auto* result = liveIdentity(scope);
    result[@"space"] = @"Model";
    result[@"model_owner_handle"] = owner;
    result[@"entity"] = summary;
    summary[@"geometry_error"] = NSNull.null;
    const auto* cls = entity->isA();
    if (cls == AcDbPolyline::desc()) {
        return polylinePage(identifier, fields, result, summary, AcDbPolyline::cast(entity), vertexScope, now, offset);
    }
    if (fields[@"cursor"] || fields[@"vertex_limit"]) return @{@"error":@"INVALID_ARGUMENT"};
    NSDictionary* geometry = nil;
    if (cls == AcDbBlockReference::desc()) {
        geometry = blockGeometry(db, AcDbBlockReference::cast(entity));
    } else if (cls == AcDbLine::desc() || cls == AcDbCircle::desc() || cls == AcDbArc::desc()) {
        geometry = curveGeometry(entity);
    } else {
        summary[@"geometry"] = NSNull.null;
        summary[@"geometry_error"] = @"UNSUPPORTED_ENTITY_TYPE";
        return result;
    }
    if (!geometry || ![NSJSONSerialization isValidJSONObject:geometry]) return @{@"error":@"INVALID_GEOMETRY"};
    summary[@"geometry"] = geometry;
    return result;
}

NSDictionary* layerRow(AcDbLayerTableRecord* record, NSMutableDictionary* linetypeNames) {
    NSString* handle = handleFor(record->objectId()).uppercaseString;
    AcString layerName;
    const auto linetypeId = record->linetypeObjectId();
    if (!validHandle(handle) || record->getName(layerName) != Acad::eOk ||
        linetypeId.database() != record->objectId().database()) return nil;
    NSString* name = fromAcad(layerName.kACharPtr());
    NSString* linetypeHandle = handleFor(linetypeId).uppercaseString;
    if (!validLayerName(name) || !validHandle(linetypeHandle)) return nil;
    NSString* line = linetypeNames[linetypeHandle];
    if (!line) {
        AcDbLinetypeTableRecord* raw = nullptr;
        if (acdbOpenObject(raw, linetypeId, AcDb::kForRead) != Acad::eOk || !raw) return nil;
        std::unique_ptr<AcDbLinetypeTableRecord, CloseAcadObject<AcDbLinetypeTableRecord>> linetype(raw);
        AcString linetypeName;
        if (linetype->getName(linetypeName) != Acad::eOk) return nil;
        line = fromAcad(linetypeName.kACharPtr());
        if (!validLayerName(line)) return nil;
        linetypeNames[linetypeHandle] = line;
    }
    const auto color = record->color();
    bool off = record->isOff(), frozen = record->isFrozen(), locked = record->isLocked();
    bool dependent = record->isDependent();
    return @{@"handle":handle, @"name":name, @"linetype":line, @"is_off":@(off), @"is_frozen":@(frozen),
             @"is_locked":@(locked), @"is_dependent":@(dependent),
             @"usable_for_write":@(!(off || frozen || locked || dependent)),
             @"color_aci":color.isByColor() ? (id)NSNull.null : @(color.colorIndex()),
             @"true_color":color.isByColor() ? (id)@[@(color.red()), @(color.green()), @(color.blue())] : NSNull.null};
}

// Only immutable JSON values are held across calls, for one active generation/revision.
struct LayerCache {
    NSString* document;
    NSString* table;
    uint64_t revision = 0;
    NSArray* rows;
};
LayerCache layerCache;

NSDictionary* layerDetails(NSString* identifier, NSDictionary* fields, AcDbDatabase* db, const LiveScope& drawing,
                           uint64_t now, Clock::time_point) {
    AcDbLayerTable* raw = nullptr;
    if (db->getLayerTable(raw, AcDb::kForRead) != Acad::eOk || !raw) return @{@"error":@"LAYER_TABLE_UNAVAILABLE"};
    std::unique_ptr<AcDbLayerTable, CloseAcadObject<AcDbLayerTable>> table(raw);
    NSString* handle = handleFor(table->objectId()).uppercaseString;
    if (!validHandle(handle) || !liveCursor) return @{@"error":@"LAYER_TABLE_UNAVAILABLE"};
    LiveScope scope = drawing;
    scope.owner = handle;
    scope.filter = kLayerCursor;
    NSString* position = nil;
    if (id token = fields[@"cursor"]) {
        if (NSString* error = liveCursor->resume(token, scope, now, &position)) return @{@"error":error};
    }

    if (![layerCache.document isEqual:scope.document] || ![layerCache.table isEqual:handle] ||
        layerCache.revision != scope.revision) {
        AcDbLayerTableIterator* rawIterator = nullptr;
        if (table->newIterator(rawIterator) != Acad::eOk || !rawIterator) return @{@"error":@"LAYER_TABLE_UNAVAILABLE"};
        std::unique_ptr<AcDbLayerTableIterator> iterator(rawIterator);
        NSMutableArray* rows = [NSMutableArray array];
        NSMutableSet* handles = [NSMutableSet set];
        NSMutableDictionary* linetypeNames = [NSMutableDictionary dictionary];
        for (; !iterator->done(); iterator->step()) {
            if (rows.count >= 4096) return @{@"error":@"LAYER_LIMIT_EXCEEDED"};
            @autoreleasepool {
                AcDbLayerTableRecord* rawRecord = nullptr;
                if (iterator->getRecord(rawRecord, AcDb::kForRead, false) != Acad::eOk || !rawRecord) {
                    return @{@"error":@"LAYER_READ_FAILED"};
                }
                std::unique_ptr<AcDbLayerTableRecord, CloseAcadObject<AcDbLayerTableRecord>> record(rawRecord);
                NSDictionary* row = layerRow(record.get(), linetypeNames);
                if (!row || [handles containsObject:row[@"handle"]]) return @{@"error":@"LAYER_READ_FAILED"};
                [rows addObject:row];
                [handles addObject:row[@"handle"]];
            }
        }
        [rows sortUsingComparator:^NSComparisonResult(NSDictionary* left, NSDictionary* right) {
            NSString* a = left[@"handle"], *b = right[@"handle"];
            if (a.length != b.length) return a.length < b.length ? NSOrderedAscending : NSOrderedDescending;
            return [a compare:b options:NSLiteralSearch];
        }];
        layerCache = {scope.document, handle, scope.revision, [rows copy]};
    }
    NSArray* rows = layerCache.rows;
    NSUInteger offset = 0;
    if (position) {
        NSUInteger last = [rows indexOfObjectPassingTest:^BOOL(NSDictionary* row, NSUInteger, BOOL*) {
            return [row[@"handle"] isEqual:position];
        }];
        if (last == NSNotFound || last + 1 == rows.count) return @{@"error":@"CURSOR_STALE"};
        offset = last + 1;
    }
    auto* result = liveIdentity(scope);
    result[@"layer_table_handle"] = handle;
    return detailPage(identifier, result, result, @"layers", offset, rows.count, [fields[@"limit"] unsignedIntegerValue],
        [&](NSUInteger i) -> NSDictionary* { return rows[i]; },
        [&](NSUInteger, NSDictionary* row) { return liveCursor->make(scope, row[@"handle"], now); });
}

NSDictionary* getEntity(NSString* id, NSDictionary* fields) {
    return withLiveDrawing(id, fields, entityDetails);
}

NSDictionary* listLayers(NSString* id, NSDictionary* fields) {
    return withLiveDrawing(id, fields, layerDetails);
}

NSDictionary* drawingMetadata(NSString*, NSDictionary*, AcDbDatabase* db, const LiveScope& scope, uint64_t,
                              Clock::time_point) {
    AcDbBlockTable* raw = nullptr;
    if (db->getBlockTable(raw, AcDb::kForRead) != Acad::eOk || !raw)
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    std::unique_ptr<AcDbBlockTable, CloseAcadObject<AcDbBlockTable>> table(raw);
    AcDbObjectId modelId;
    if (table->getAt(ACDB_MODEL_SPACE, modelId) != Acad::eOk)
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    NSString* owner = handleFor(modelId).uppercaseString;
    if (!validHandle(owner)) return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};

    resbuf tab{}, dbmod{};
    if (acedGetVar(L"CTAB", &tab) != RTNORM || tab.restype != RTSTR)
        return @{@"error": @"LAYOUT_UNAVAILABLE"};
    NSString* layout = fromAcad(tab.resval.rstring);
    if (tab.resval.rstring) acdbFree(tab.resval.rstring);
    if (!layout.length) return @{@"error": @"LAYOUT_UNAVAILABLE"};
    if (acedGetVar(L"DBMOD", &dbmod) != RTNORM || dbmod.restype != RTSHORT)
        return @{@"error": @"DRAWING_STATE_UNAVAILABLE"};
    auto* document = acDocManager->curDocument();
    if (!document || document->database() != db) return @{@"error": @"DRAWING_STATE_UNAVAILABLE"};

    NSMutableDictionary* result = liveIdentity(scope);
    [result addEntriesFromDictionary:@{@"name": scope.path.lastPathComponent, @"layout": layout,
        @"active_layout": layout, @"model_owner_handle": owner, @"insunits": @(static_cast<int>(db->insunits())),
        @"writable": @(!document->isReadOnly()), @"dbmod": @(dbmod.resval.rint)}];
    return result;
}

NSDictionary* scopedMetadata(NSString* id, NSDictionary* fields) {
    return withLiveDrawing(id, fields, drawingMetadata);
}

NSDictionary* listApprovals(NSString* identifier, NSDictionary* fields) {
    NSDictionary* entries = nil;
    NSString* generation = nil;
    if (NSString* error = readRegistry(runtimePath(), &entries, &generation)) return @{@"error": error};
    if (!liveCursor) return @{@"error": @"DRAWING_STATE_UNAVAILABLE"};
    const LiveScope scope{generation, 0, @"1", kRegistryCursor};
    const auto now = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::seconds>(
        Clock::now().time_since_epoch()).count());
    NSArray* keys = [entries.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString* a, NSString* b) {
        return [a compare:b options:NSLiteralSearch];
    }];
    NSUInteger offset = 0;
    if (fields[@"cursor"]) {
        NSString* position = nil;
        if (NSString* error = liveCursor->resume(fields[@"cursor"], scope, now, &position))
            return @{@"error": error};
        const auto index = std::strtoull(position.UTF8String, nullptr, 16);
        if (index >= keys.count) return @{@"error": @"INVALID_CURSOR"};
        offset = static_cast<NSUInteger>(index);
    }
    NSMutableDictionary* result = [@{@"registry_generation": generation} mutableCopy];
    auto* page = detailPage(identifier, result, result, @"drawings", offset, keys.count,
        [fields[@"limit"] unsignedIntegerValue], [&](NSUInteger i) -> NSDictionary* {
            NSString* key = keys[i];
            return @{@"drawing_id": key, @"name": [key stringByAppendingString:@".dwg"],
                     @"writes_allowed": entries[key][@"writes_allowed"], @"status": @"registered"};
        }, [&](NSUInteger i, NSDictionary*) {
            return liveCursor->make(scope, [NSString stringWithFormat:@"%lX", i + 1], now);
        });
    NSString* after = nil;
    if (readRegistry(runtimePath(), &entries, &after) || ![generation isEqual:after])
        return @{@"error": @"CURSOR_STALE"};
    return page;
}

NSDictionary* readDrawing() {
    auto* manager = acDocManager;
    auto* document = manager ? manager->mdiActiveDocument() : nullptr;
    if (!document) return @{@"error": @"NO_ACTIVE_DRAWING"};

    NSString* path = fromAcad(document->fileName());
    if (![path isEqualToString:[NSString stringWithUTF8String:kTarget]]) {
        return @{@"error": @"ACTIVE_DRAWING_MISMATCH"};
    }
    struct stat metadata{};
    if (lstat(kTarget, &metadata) != 0 || !S_ISREG(metadata.st_mode) ||
        metadata.st_uid != getuid() || metadata.st_nlink != 1 || (metadata.st_mode & 07777) != 0600) {
        return @{@"error": @"UNSAFE_DRAWING_FILE"};
    }

    auto* database = document->database();
    if (!database || manager->curDocument() != document) {
        return @{@"error": @"DRAWING_CONTEXT_UNAVAILABLE"};
    }
    resbuf tab{};
    if (acedGetVar(L"CTAB", &tab) != RTNORM || tab.restype != RTSTR) {
        return @{@"error": @"LAYOUT_UNAVAILABLE"};
    }
    NSString* layout = fromAcad(tab.resval.rstring);
    if (tab.resval.rstring) acdbFree(tab.resval.rstring);
    if (!layout.length) return @{@"error": @"LAYOUT_UNAVAILABLE"};

    AcDbBlockTable* tableRaw = nullptr;
    if (database->getBlockTable(tableRaw, AcDb::kForRead) != Acad::eOk || !tableRaw) {
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    }
    std::unique_ptr<AcDbBlockTable, CloseAcadObject<AcDbBlockTable>> table(tableRaw);
    AcDbBlockTableRecord* modelRaw = nullptr;
    if (table->getAt(ACDB_MODEL_SPACE, modelRaw, AcDb::kForRead) != Acad::eOk || !modelRaw) {
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    }
    std::unique_ptr<AcDbBlockTableRecord, CloseAcadObject<AcDbBlockTableRecord>> model(modelRaw);
    AcDbBlockTableRecordIterator* iteratorRaw = nullptr;
    if (model->newIterator(iteratorRaw) != Acad::eOk || !iteratorRaw) {
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    }
    std::unique_ptr<AcDbBlockTableRecordIterator> iterator(iteratorRaw);
    NSUInteger count = 0;
    NSDictionary* lineInfo = nil;
    for (; !iterator->done(); iterator->step()) {
        ++count;
        if (count != 1) continue;
        AcDbEntity* entityRaw = nullptr;
        if (iterator->getEntity(entityRaw, AcDb::kForRead) == Acad::eOk && entityRaw) {
            std::unique_ptr<AcDbEntity, CloseAcadObject<AcDbEntity>> entity(entityRaw);
            if (auto* line = AcDbLine::cast(entity.get())) {
                NSString* handle = handleFor(line->objectId());
                AcString layerName;
                NSString* layer = line->layer(layerName) == Acad::eOk ? fromAcad(layerName.kACharPtr()) : nil;
                if (handle && layer) lineInfo = @{@"handle":handle, @"layer":layer,
                    @"start_wcs":point(line->startPoint()), @"end_wcs":point(line->endPoint())};
            }
        }
    }
    resbuf dbmod{};
    if (acedGetVar(L"DBMOD",&dbmod) != RTNORM || dbmod.restype != RTSHORT) {
        return @{@"error": @"DRAWING_STATE_UNAVAILABLE"};
    }

    return @{@"path": path, @"name": path.lastPathComponent, @"layout": layout,
             @"insunits": @(static_cast<int>(database->insunits())),
             @"model_space": @{@"entity_count": @(count),
                 @"single_line": (count == 1 && lineInfo ? (id)lineInfo : NSNull.null)},
             @"writable": @(!document->isReadOnly()), @"dbmod": @(dbmod.resval.rint),
             @"source": @"autocad_objectarx"};
}

NSString* handleFor(const AcDbObjectId& id) {
    wchar_t buffer[32]{};
    return id.handle().getIntoAsciiBuffer(buffer) ? fromAcad(buffer) : nil;
}

NSArray* point(const AcGePoint3d& p) {
    return @[@(p.x), @(p.y), @(p.z)];
}

NSString* runtimeFile(NSString* name) {
    return [[[NSString stringWithUTF8String:kTarget] stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:name];
}

NSData* privateFile(NSString* path, size_t maximum) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return nil;
    struct stat before{}, after{};
    if (fstat(fd, &before) != 0 || !S_ISREG(before.st_mode) || before.st_uid != getuid() ||
        before.st_nlink != 1 || (before.st_mode & 07777) != 0600 || before.st_size <= 0 ||
        static_cast<size_t>(before.st_size) > maximum) {
        close(fd);
        return nil;
    }
    NSMutableData* bytes = [NSMutableData dataWithLength:before.st_size];
    size_t used = 0;
    while (used < bytes.length) {
        auto n = read(fd, static_cast<char*>(bytes.mutableBytes) + used, bytes.length - used);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        used += static_cast<size_t>(n);
    }
    bool stable = fstat(fd, &after) == 0 && used == bytes.length && before.st_size == after.st_size &&
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
        before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec &&
        before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec;
    close(fd);
    return stable ? bytes : nil;
}

bool approved(NSString* identifier, NSDictionary* fields) {
    NSString* directory = [runtimeFile(@"write-approval.json") stringByDeletingLastPathComponent];
    struct stat meta{};
    if (lstat(directory.fileSystemRepresentation, &meta) != 0 || !S_ISDIR(meta.st_mode) ||
        meta.st_uid != getuid() || (meta.st_mode & 07777) != 0700) return false;
    NSData* marker = privateFile(runtimeFile(@"write-approval.consumed"), 64);
    NSData* expected = [[identifier stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (![marker isEqualToData:expected]) return false;
    NSData* ticket = privateFile(runtimeFile(@"write-approval.json"), 8192);
    if (!ticket) return false;
    id decoded = [NSJSONSerialization JSONObjectWithData:ticket options:0 error:nil];
    if (![decoded isKindOfClass:NSDictionary.class]) return false;
    NSDictionary* authorization = decoded;
    id expiry = authorization[@"expires_at_unix"];
    if (authorization.count != 4 || ![authorization[@"operation"] isEqual:@"draw_line"] ||
        ![expiry isKindOfClass:NSNumber.class] ||
        [expiry doubleValue] <= NSDate.date.timeIntervalSince1970) return false;
    NSMutableDictionary* args = [fields mutableCopy];
    args[@"target_dwg"] = args[@"path"];
    [args removeObjectForKey:@"path"];
    if (![authorization[@"arguments"] isEqual:args]) return false;
    NSData* dwg = privateFile(fields[@"path"], 32 * 1024 * 1024);
    if (!dwg || dwg.length < 6 || std::memcmp(dwg.bytes, "AC1032", 6) != 0) return false;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(dwg.bytes, static_cast<CC_LONG>(dwg.length), digest);
    NSMutableString* hex = [NSMutableString stringWithCapacity:64];
    for (auto byte : digest) [hex appendFormat:@"%02x", static_cast<unsigned int>(byte)];
    return [authorization[@"dwg_sha256"] isEqual:hex];
}

bool claimNativeAttempt(NSString* identifier) {
    int fd = open(runtimeFile(@"write-approval.native-attempt").fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return false;
    NSData* bytes = [[identifier stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    bool complete = write(fd, bytes.bytes, bytes.length) == static_cast<ssize_t>(bytes.length) && fsync(fd) == 0;
    return close(fd) == 0 && complete;
}

// The operator prepares this private file before loading the diagnostic bundle.
bool recordDiagnostic(NSDictionary* event, bool durable = false) {
    NSData* json = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
    if (!json) return false;
    NSMutableData* record = [json mutableCopy];
    [record appendBytes:"\n" length:1];
    int fd = open(runtimeFile(@"qsave-diagnostics.jsonl").fileSystemRepresentation,
                  O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return false;
    bool complete = false;
    struct stat info{};
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_uid == getuid() &&
        info.st_nlink == 1 && (info.st_mode & 07777) == 0600) {
        // A short append on the local regular file. No prompt or CAD operation.
        complete = write(fd, record.bytes, record.length) == static_cast<ssize_t>(record.length) &&
                   (!durable || fsync(fd) == 0);
    }
    return close(fd) == 0 && complete;
}

struct WriteTrace {
    AcApDocument* document;
    AcDbTransactionManager* transactions;
    NSMutableDictionary* record;

    NSDictionary* snapshot() const {
        return @{@"active_transactions": transactions ? (id)@(transactions->numActiveTransactions()) : NSNull.null,
                 @"opened_objects": transactions ? (id)@(transactions->numOpenedObjects()) : NSNull.null,
                 @"my_lock_mode": @(static_cast<int>(document->myLockMode()))};
    }

    ~WriteTrace() {
        record[@"after"] = snapshot();
        recordDiagnostic(record);
    }
};

struct DocumentLock {
    AcApDocManager* manager;
    AcApDocument* document;
    NSMutableDictionary* trace;
    ~DocumentLock() { trace[@"unlock_status"] = @(static_cast<int>(manager->unlockDocument(document))); }
};

struct TransactionScope {
    AcDbTransactionManager* manager;
    NSMutableDictionary* trace;
    bool pending = true;
    ~TransactionScope() {
        if (pending) trace[@"abort_transaction_status"] = @(static_cast<int>(manager->abortTransaction()));
    }
};

NSDictionary* drawLine(NSString* identifier, NSDictionary* fields) {
    if (!NSThread.isMainThread) return @{@"error": @"MAIN_THREAD_REQUIRED"};
    auto* manager = acDocManager;
    auto* document = manager ? manager->mdiActiveDocument() : nullptr;
    if (!document || manager->curDocument() != document ||
        ![fromAcad(document->fileName()) isEqual:fields[@"path"]]) {
        return @{@"error": @"ACTIVE_DRAWING_MISMATCH"};
    }
    auto* initialDb = document->database();
    auto* initialTransactions = initialDb ? initialDb->transactionManager() : nullptr;
    NSMutableDictionary* diagnostics = [@{@"event": @"draw_line", @"id": identifier,
        @"timestamp": @(NSDate.date.timeIntervalSince1970), @"end_transaction_status": NSNull.null,
        @"lock_status": NSNull.null, @"unlock_status": NSNull.null,
        @"application_context": @(manager->isApplicationContext()),
        @"save_format": @(static_cast<int>(document->formatForSave()))} mutableCopy];
    WriteTrace trace{document, initialTransactions, diagnostics};
    diagnostics[@"before"] = trace.snapshot();
    if (document->isReadOnly()) return @{@"error": @"DRAWING_NOT_WRITABLE"};
    const auto locked = manager->lockDocument(document, AcAp::kWrite, nullptr, nullptr, false);
    diagnostics[@"lock_status"] = @(static_cast<int>(locked));
    if (locked != Acad::eOk) return @{@"error": @"DRAWING_NOT_WRITABLE"};
    DocumentLock lock{manager, document, diagnostics};
    auto* db = document->database();
    resbuf state{};
    if (!db || manager->mdiActiveDocument() != document || manager->curDocument() != document ||
        ![fromAcad(document->fileName()) isEqual:fields[@"path"]] || db->insunits() != 4 ||
        acedGetVar(L"DBMOD", &state) != RTNORM || state.restype != RTSHORT ||
        (state.resval.rint & ~24) != 0) {
        return @{@"error": @"UNSAFE_DRAWING_STATE"};
    }

    auto* tm = db->transactionManager();
    if (!tm || tm->numActiveTransactions() != 0 || !tm->startTransaction()) {
        return @{@"error": @"TRANSACTION_UNAVAILABLE"};
    }
    diagnostics[@"dbmod_before"] = @(state.resval.rint);
    TransactionScope transaction{tm, diagnostics};
    AcDbBlockTable* blocks = nullptr;
    AcDbObjectId modelId, layerId;
    AcDbLayerTable* layers = nullptr;
    AcDbLayerTableRecord* layer = nullptr;
    if (tm->getObject(blocks, db->blockTableId(), AcDb::kForRead) != Acad::eOk ||
        blocks->getAt(ACDB_MODEL_SPACE, modelId) != Acad::eOk ||
        tm->getObject(layers, db->layerTableId(), AcDb::kForRead) != Acad::eOk ||
        layers->getAt(L"0", layerId) != Acad::eOk ||
        tm->getObject(layer, layerId, AcDb::kForRead) != Acad::eOk ||
        layer->isLocked() || layer->isFrozen() || layer->isOff()) {
        return @{@"error": @"MODEL_OR_LAYER_UNAVAILABLE"};
    }

    AcDbBlockTableRecord* model = nullptr;
    AcDbBlockTableRecordIterator* raw = nullptr;
    if (tm->getObject(model, modelId, AcDb::kForRead) != Acad::eOk || model->newIterator(raw) != Acad::eOk || !raw) {
        return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    }
    std::unique_ptr<AcDbBlockTableRecordIterator> iterator(raw);
    if (!iterator->done()) return @{@"error": @"MODEL_SPACE_NOT_EMPTY"};
    iterator.reset();
    if (!approved(identifier, fields)) return @{@"error": @"APPROVAL_NOT_BOUND"};
    if (!claimNativeAttempt(identifier)) return @{@"error": @"NATIVE_ATTEMPT_ALREADY_CLAIMED"};
    if (tm->getObject(model, modelId, AcDb::kForWrite) != Acad::eOk) {
        return @{@"error": @"MODEL_SPACE_WRITE_UNAVAILABLE"};
    }

    const AcGePoint3d start(0,0,0), end(100,0,0);
    auto candidate = std::make_unique<AcDbLine>(start, end);
    candidate->setDatabaseDefaults(db);
    AcDbObjectId id;
    if (model->appendAcDbEntity(id, candidate.get()) != Acad::eOk) {
        return @{@"error": @"LINE_APPEND_FAILED"};
    }
    auto* line = candidate.release();
    if (tm->addNewlyCreatedDBRObject(line) != Acad::eOk) {
        auto status = line->erase();
        line->close();
        return @{@"error": status == Acad::eOk ? @"LINE_REGISTRATION_FAILED" : @"WRITE_STATE_UNCONFIRMED"};
    }
    if (line->setLayer(layerId) != Acad::eOk) return @{@"error": @"LINE_LAYER_REJECTED"};
    NSString* handle = handleFor(id);
    if (!handle.length || line->ownerId() != modelId || line->layerId() != layerId ||
        line->startPoint() != start || line->endPoint() != end) {
        return @{@"error": @"LINE_POSTCHECK_FAILED"};
    }
    NSArray* actualStart = point(line->startPoint());
    NSArray* actualEnd = point(line->endPoint());
    diagnostics[@"line"] = @{@"object_id": @(id.asOldId()), @"handle": handle,
                             @"owner_handle": handleFor(modelId) ?: @"",
                             @"layer_handle": handleFor(layerId) ?: @""};
    Acad::ErrorStatus status = tm->endTransaction();
    transaction.pending = false;
    diagnostics[@"end_transaction_status"] = @(static_cast<int>(status));
    diagnostics[@"after_transaction"] = trace.snapshot();
    if (status != Acad::eOk) return @{@"error": @"COMMIT_STATE_UNCONFIRMED"};
    return @{@"path":fields[@"path"], @"handle":handle, @"entity_type":@"LINE", @"space":@"Model",
             @"layer":@"0", @"start_wcs":actualStart, @"end_wcs":actualEnd, @"length_mm":@100,
             @"saved":@NO, @"source":@"autocad_objectarx"};
}

struct WriteState {
    AcDbObjectId target;
    NSDictionary* before = nil;
    NSDictionary* after = nil;
    AcDbObjectId model;
    AcDbObjectId layer;
    NSString* owner = nil;
    NSString* layerHandle = nil;
    NSString* layerName = nil;
    NSUInteger count = 0;
};

struct WritePreview {
    NSDictionary* data;
    ApprovedDrawing copy;
    NSString* layerHandle;
    NSUInteger count;
    Clock::time_point deadline;
};

std::map<std::string, WritePreview> writePreviews;

uint64_t unixNow() {
    return static_cast<uint64_t>(NSDate.date.timeIntervalSince1970);
}

AcGePoint3d linePoint(NSArray<NSNumber*>* xyz) {
    return {xyz[0].doubleValue, xyz[1].doubleValue, xyz[2].doubleValue};
}

bool modelCount(AcDbBlockTableRecord* model, NSUInteger& count, const Clock::time_point deadline) {
    AcDbBlockTableRecordIterator* raw = nullptr;
    if (model->newIterator(raw) != Acad::eOk || !raw) return false;
    std::unique_ptr<AcDbBlockTableRecordIterator> each(raw);
    count = 0;
    for (; !each->done(); each->step()) {
        if (++count > 100000 || ((count & 127) == 0 && Clock::now() >= deadline)) return false;
    }
    return true;
}

bool independentEntity(AcDbEntity* entity) {
    if (entity->isAProxy() || !entity->extensionDictionary().isNull() || entity->hasFields()) return false;
    if (auto* reactors = entity->reactors()) {
        for (int i = 0; i < reactors->length(); ++i)
            if (acdbIsPersistentReactor((*reactors)[i])) return false;
    }
    AcDbObjectIdArray dependencies;
    return AcDbAssocDependency::getDependenciesOnObject(entity, true, true, dependencies) == Acad::eOk &&
           dependencies.isEmpty();
}

bool boundedXY(const AcGePoint3d& p) {
    return p.z == 0 && std::abs(p.x) <= 1e9 && std::abs(p.y) <= 1e9;
}

bool validSegments(NSArray* points, bool closed) {
    for (NSUInteger i = 1; i < points.count + (closed ? 1 : 0); ++i)
        if (linePoint(points[i-1]).distanceTo(linePoint(points[i % points.count])) < 1e-8) return false;
    return true;
}

// The before record owns the invariant properties, including each vertex's bulge and widths.
NSDictionary* editSnapshot(AcDbDatabase* db, AcDbEntity* e, const WriteState& state, AcGeVector3d delta) {
    if (!e || e->objectId() != state.target || e->ownerId() != state.model || e->isErased()) return nil;
    const auto* cls = e->isA();
    if (cls != AcDbLine::desc() && cls != AcDbCircle::desc() && cls != AcDbArc::desc() &&
        cls != AcDbPolyline::desc()) return nil;
    if (!independentEntity(e)) return nil;
    NSMutableDictionary* record = [entitySummary(db, e, state.owner) mutableCopy];
    NSString* layer = handleFor(e->layerId()).uppercaseString;
    if (!record || !validHandle(layer)) return nil;
    AcDbExtents bounds;
    if (e->getGeomExtents(bounds) != Acad::eOk) return nil;
    for (const auto& p : {bounds.minPoint(), bounds.maxPoint()})
        if (!boundedXY(p) || !boundedXY(p + delta)) return nil;

    NSMutableArray* points = [NSMutableArray array];
    NSMutableDictionary* props = nil;
    if (cls == AcDbPolyline::desc()) {
        auto* poly = AcDbPolyline::cast(e);
        const bool closed = poly->isClosed();
        if (poly->numVerts() < (closed ? 3u : 2u) || poly->numVerts() > 24 || poly->elevation() != 0) return nil;
        NSMutableArray* segments = [NSMutableArray array];
        double width = 0;
        const auto status = poly->getConstantWidth(width);
        if (status != Acad::eOk && status != Acad::eInvalidInput) return nil;
        for (unsigned i = 0; i < poly->numVerts(); ++i) {
            AcGePoint3d p;
            double bulge = 0, a = width, b = width;
            if (poly->getPointAt(i, p) != Acad::eOk ||
                (poly->hasBulges() && poly->getBulgeAt(i, bulge) != Acad::eOk) ||
                (status != Acad::eOk && poly->getWidthsAt(i, a, b) != Acad::eOk) ||
                !std::isfinite(bulge) || !std::isfinite(a) || !std::isfinite(b) || a < 0 || b < 0) return nil;
            [points addObject:point(p)];
            [segments addObject:@[@(bulge), @(a), @(b)]];
        }
        props = [@{@"closed":@(closed), @"segments":segments, @"elevation":@0,
                   @"normal_wcs":normal(poly->normal()), @"thickness":@(poly->thickness())} mutableCopy];
    } else {
        props = [curveGeometry(e) mutableCopy];
        if (!props) return nil;
        if (cls == AcDbLine::desc()) {
            [points addObject:props[@"start_wcs"]];
            [points addObject:props[@"end_wcs"]];
            [props removeObjectsForKeys:@[@"start_wcs", @"end_wcs", @"length"]];
        } else {
            const double r = [props[@"radius"] doubleValue];
            if (!(r >= 1e-8 && r <= 1e9)) return nil;
            [points addObject:props[@"center_wcs"]];
            [props removeObjectForKey:@"center_wcs"];
            if (cls == AcDbCircle::desc()) {
                const auto c = linePoint(points[0]);
                for (double v : {c.x, c.y, c.x + delta.x, c.y + delta.y})
                    if (r > 1e9 - std::abs(v) || std::abs(v) > 1e9 - r) return nil;
            }
        }
    }
    if (![props[@"normal_wcs"] isEqual:@[@0,@0,@1]] || [props[@"thickness"] doubleValue] != 0 ||
        ![NSJSONSerialization isValidJSONObject:props]) return nil;
    for (NSArray* xyz in points) if (!boundedXY(linePoint(xyz))) return nil;
    if (!validSegments(points, [props[@"closed"] boolValue])) return nil;
    record[@"points_wcs"] = points;
    record[@"properties"] = props;
    record[@"layer_handle"] = layer;
    return record;
}

NSString* inspectTarget(AcDbDatabase* db, NSDictionary* args, WriteState& state) {
    if (!lookupHandle(db, args[@"handle"], state.target)) return @"ENTITY_NOT_FOUND";
    AcDbEntity* raw = nullptr;
    if (acdbOpenObject(raw, state.target, AcDb::kForRead) != Acad::eOk || !raw) return @"ENTITY_NOT_EDITABLE";
    std::unique_ptr<AcDbEntity, CloseAcadObject<AcDbEntity>> entity(raw);
    if (raw->ownerId() != state.model) return @"ENTITY_OUTSIDE_MODEL";
    const auto delta = args[@"delta_wcs"] ? linePoint(args[@"delta_wcs"]) - AcGePoint3d::kOrigin : AcGeVector3d(0, 0, 0);
    state.before = editSnapshot(db, raw, state, delta);
    if (![state.before[@"handle"] isEqual:args[@"handle"]]) return @"ENTITY_NOT_EDITABLE";
    AcDbLayerTableRecord* source = nullptr;
    const auto id = raw->layerId();
    if (id.database() != db || acdbOpenObject(source, id, AcDb::kForRead) != Acad::eOk || !source)
        return @"LAYER_NOT_USABLE";
    std::unique_ptr<AcDbLayerTableRecord, CloseAcadObject<AcDbLayerTableRecord>> guard(source);
    if (source->isLocked() || source->isOff() || source->isFrozen() || source->isDependent())
        return @"LAYER_NOT_USABLE";
    return nil;
}

NSString* predictEdit(NSDictionary* args, WriteState& state) {
    NSMutableDictionary* after = [state.before mutableCopy];
    [after removeObjectForKey:@"properties"];
    if (args[@"delta_wcs"]) {
        if (![state.layerHandle isEqual:state.before[@"layer_handle"]]) return @"LAYER_NOT_USABLE";
        const auto delta = linePoint(args[@"delta_wcs"]) - AcGePoint3d::kOrigin;
        NSMutableArray* shifted = [NSMutableArray array];
        for (NSArray* xyz in state.before[@"points_wcs"]) {
            const auto p = linePoint(xyz);
            const auto q = p + delta;
            if (!boundedXY(q) || (q.x == p.x && q.y == p.y)) return @"INVALID_GEOMETRY";
            [shifted addObject:point(q)];
        }
        if (!validSegments(shifted, [state.before[@"properties"][@"closed"] boolValue])) return @"INVALID_GEOMETRY";
        after[@"points_wcs"] = shifted;
    } else {
        if ([state.layerHandle isEqual:state.before[@"layer_handle"]]) return @"LAYER_NOT_USABLE";
        after[@"layer"] = state.layerName;
        after[@"layer_handle"] = state.layerHandle;
    }
    state.after = after;
    return nil;
}

NSString* inspectWriteState(AcDbDatabase* db, NSDictionary* args, WriteState& state, Clock::time_point deadline) {
    if (db->insunits() != 4) return @"UNSAFE_DRAWING_STATE";
    resbuf dbmod{}, tab{};
    if (acedGetVar(L"DBMOD", &dbmod) != RTNORM || dbmod.restype != RTSHORT || (dbmod.resval.rint & ~24) != 0)
        return @"UNSAFE_DRAWING_STATE";
    if (acedGetVar(L"CTAB", &tab) != RTNORM || tab.restype != RTSTR) return @"UNSAFE_DRAWING_STATE";
    NSString* layout = fromAcad(tab.resval.rstring);
    if (tab.resval.rstring) acdbFree(tab.resval.rstring);
    if (![layout isEqual:@"Model"]) return @"UNSAFE_DRAWING_STATE";

    AcDbBlockTable* rawBlocks = nullptr;
    if (db->getBlockTable(rawBlocks, AcDb::kForRead) != Acad::eOk || !rawBlocks)
        return @"MODEL_SPACE_UNAVAILABLE";
    std::unique_ptr<AcDbBlockTable, CloseAcadObject<AcDbBlockTable>> blocks(rawBlocks);
    if (blocks->getAt(ACDB_MODEL_SPACE, state.model) != Acad::eOk || state.model.database() != db)
        return @"MODEL_SPACE_UNAVAILABLE";
    AcDbBlockTableRecord* rawModel = nullptr;
    if (acdbOpenObject(rawModel, state.model, AcDb::kForRead) != Acad::eOk || !rawModel)
        return @"MODEL_SPACE_UNAVAILABLE";
    std::unique_ptr<AcDbBlockTableRecord, CloseAcadObject<AcDbBlockTableRecord>> model(rawModel);
    state.owner = handleFor(state.model).uppercaseString;
    if (!validHandle(state.owner) || !modelCount(model.get(), state.count, deadline))
        return @"MODEL_SPACE_UNAVAILABLE";

    if (args[@"handle"]) {
        if (model->isFromExternalReference() || model->isFromOverlayReference()) return @"ENTITY_NOT_EDITABLE";
        if (NSString* error = inspectTarget(db, args, state)) return error;
    }
    NSString* layerName = args[@"layer"] ?: state.before[@"layer"];
    std::wstring lookup;
    try {
        lookup = std::wstring_convert<std::codecvt_utf8<wchar_t>>().from_bytes(layerName.UTF8String);
    } catch (const std::range_error&) {
        return @"LAYER_NOT_USABLE";
    }
    AcDbLayerTable* rawLayers = nullptr;
    if (db->getLayerTable(rawLayers, AcDb::kForRead) != Acad::eOk || !rawLayers) return @"LAYER_NOT_USABLE";
    std::unique_ptr<AcDbLayerTable, CloseAcadObject<AcDbLayerTable>> layers(rawLayers);
    if (layers->getAt(lookup.c_str(), state.layer) != Acad::eOk || state.layer.database() != db)
        return @"LAYER_NOT_USABLE";
    AcDbLayerTableRecord* rawLayer = nullptr;
    if (acdbOpenObject(rawLayer, state.layer, AcDb::kForRead) != Acad::eOk || !rawLayer)
        return @"LAYER_NOT_USABLE";
    std::unique_ptr<AcDbLayerTableRecord, CloseAcadObject<AcDbLayerTableRecord>> layer(rawLayer);
    AcString name;
    if (layer->isOff() || layer->isFrozen() || layer->isLocked() || layer->isDependent() ||
        layer->getName(name) != Acad::eOk) return @"LAYER_NOT_USABLE";
    state.layerName = fromAcad(name.kACharPtr());
    state.layerHandle = handleFor(state.layer).uppercaseString;
    if (!validLayerName(state.layerName) || !validHandle(state.layerHandle)) return @"LAYER_NOT_USABLE";
    return state.before ? predictEdit(args, state) : nil;
}

bool staleWrite(const WritePreview& preview) {
    return Clock::now() >= preview.deadline || unixNow() >= [preview.data[@"expires_at_unix"] unsignedLongLongValue];
}

void pruneWritePreviews() {
    for (auto it = writePreviews.begin(); it != writePreviews.end();) {
        if (staleWrite(it->second)) it = writePreviews.erase(it);
        else ++it;
    }
}

NSString* creationType(NSString* operation) {
    if ([operation isEqual:@"create_line"]) return @"LINE";
    if ([operation isEqual:@"create_circle"]) return @"CIRCLE";
    if ([operation isEqual:@"create_lwpolyline"]) return @"LWPOLYLINE";
    return nil;
}

NSDictionary* previewOperation(NSString* identifier, NSDictionary* fields) {
    return withLiveDrawing(identifier, fields, [](NSString* identifier, NSDictionary* input, AcDbDatabase* db,
                                                   const LiveScope& scope, uint64_t, Clock::time_point started)
        -> NSDictionary* {
        if (NSString* error = checkNativeWriteCycle(runtimePath(), scope.drawingId)) return @{@"error": error};
        ApprovedDrawing copy;
        if (NSString* error = verifyApproved(runtimePath(), scope.drawingId, copy)) return @{@"error": error};
        if (!copy.writesAllowed) return @{@"error": @"WRITE_DISABLED"};
        if (![copy.generation isEqual:scope.registryGeneration] || !liveDrawing.observedOpen(db, copy))
            return @{@"error": @"PREVIEW_STALE"};
        WriteState state;
        if (NSString* error = inspectWriteState(db, input[@"arguments"], state, started + std::chrono::milliseconds(250)))
            return @{@"error": error};

        pruneWritePreviews();
        if (writePreviews.size() >= 32) return @{@"error": @"PREVIEW_LIMIT_EXCEEDED"};
        NSString* previewId = newLiveToken();
        NSString* operation = input[@"operation"];
        NSMutableDictionary* args = [input[@"arguments"] mutableCopy];
        if (args[@"layer"]) args[@"layer"] = state.layerName;
        NSDictionary* geometry = state.after;
        if (!state.before) {
            NSString* type = creationType(operation);
            if (!type) return @{@"error":@"INVALID_ARGUMENT"};
            NSMutableDictionary* created = [args mutableCopy];
            created[@"type"] = type;
            if ([type isEqual:@"LINE"])
                created[@"length"] = @(linePoint(args[@"start_wcs"]).distanceTo(linePoint(args[@"end_wcs"])));
            geometry = created;
        }
        NSDictionary* data = @{@"source":@"autocad_objectarx", @"drawing_id":scope.drawingId,
            @"document_token":scope.document, @"revision":@(scope.revision), @"dwg_sha256":copy.sha256,
            @"registry_generation":copy.generation, @"model_owner_handle":state.owner, @"preview_id":previewId,
            @"expires_at_unix":@(unixNow()+300), @"operation":operation, @"arguments":args,
            @"before":(state.before ?: NSNull.null), @"after":geometry, @"required_write_permission":@YES, @"valid":@YES};
        if (!previewFits(identifier, data)) return @{@"error":@"RESPONSE_TOO_LARGE"};
        if (!writePreviews.emplace(previewId.UTF8String, WritePreview{data, copy, state.layerHandle, state.count,
                                                                   Clock::now()+std::chrono::minutes(5)}).second)
            return @{@"error": @"PREVIEW_LIMIT_EXCEEDED"};
        return data;
    });
}

NSDictionary* verifyWriteState(NSString* identifier, const WritePreview& pending, WriteState& state) {
    auto* preview = pending.data;
    NSDictionary* scoped = @{@"drawing_id":preview[@"drawing_id"], @"document_token":preview[@"document_token"]};
    return withLiveDrawing(identifier, scoped, [&](NSString*, NSDictionary*, AcDbDatabase* db, const LiveScope& scope,
                                                    uint64_t, Clock::time_point started) -> NSDictionary* {
        if (staleWrite(pending) || scope.revision != [preview[@"revision"] unsignedLongLongValue] ||
            ![scope.registryGeneration isEqual:pending.copy.generation] ||
            !liveDrawing.observedOpen(db, pending.copy))
            return @{@"error": @"PREVIEW_STALE"};
        if (NSString* error = inspectWriteState(db, preview[@"arguments"], state, started + std::chrono::milliseconds(250)))
            return @{@"error": error};
        if (![state.owner isEqual:preview[@"model_owner_handle"]] || ![state.layerHandle isEqual:pending.layerHandle] ||
            ![state.layerName isEqual:preview[@"after"][@"layer"]] || state.count != pending.count ||
            (state.before && (![state.before isEqual:preview[@"before"]] || ![state.after isEqual:preview[@"after"]])))
            return @{@"error": @"PREVIEW_STALE"};
        return @{};
    });
}

template<class T>
bool initializePlanar(T* entity, AcDbDatabase* db) {
    entity->setDatabaseDefaults(db);
    return entity->setNormal(AcGeVector3d::kZAxis) == Acad::eOk && entity->setThickness(0) == Acad::eOk;
}

std::unique_ptr<AcDbEntity> makeCreation(AcDbDatabase* db, NSString* type, NSDictionary* args) {
    if ([type isEqual:@"LINE"]) {
        auto line = std::make_unique<AcDbLine>(linePoint(args[@"start_wcs"]), linePoint(args[@"end_wcs"]));
        if (!initializePlanar(line.get(), db)) return nullptr;
        return line;
    }
    if ([type isEqual:@"CIRCLE"]) {
        auto circle = std::make_unique<AcDbCircle>();
        if (!initializePlanar(circle.get(), db) ||
            circle->setCenter(linePoint(args[@"center_wcs"])) != Acad::eOk ||
            circle->setRadius([args[@"radius"] doubleValue]) != Acad::eOk) return nullptr;
        return circle;
    }
    if (![type isEqual:@"LWPOLYLINE"]) return nullptr;
    auto poly = std::make_unique<AcDbPolyline>();
    if (!initializePlanar(poly.get(), db)) return nullptr;
    poly->setElevation(0);
    // +Z with zero elevation makes OCS XY identical to the approved WCS XY.
    for (NSArray* vertex in args[@"vertices_wcs"]) {
        const auto p = linePoint(vertex);
        if (poly->addVertexAt(poly->numVerts(), AcGePoint2d(p.x, p.y), 0) != Acad::eOk) return nullptr;
    }
    if (poly->setConstantWidth(0) != Acad::eOk) return nullptr;
    poly->setClosed([args[@"closed"] boolValue]);
    return poly;
}

bool matchesCreation(AcDbEntity* entity, NSString* type, NSDictionary* args) {
    auto same = [](const AcGePoint3d& a, const AcGePoint3d& b) {
        return a.x == b.x && a.y == b.y && a.z == b.z;
    };
    auto planar = [](auto* e) {
        const auto n = e->normal();
        return n.x == 0 && n.y == 0 && n.z == 1 && e->thickness() == 0;
    };
    if ([type isEqual:@"LINE"] && entity->isA() == AcDbLine::desc()) {
        auto* line = AcDbLine::cast(entity);
        const auto start = linePoint(args[@"start_wcs"]), end = linePoint(args[@"end_wcs"]);
        return planar(line) && same(line->startPoint(), start) && same(line->endPoint(), end) &&
               line->startPoint().distanceTo(line->endPoint()) == start.distanceTo(end);
    }
    if ([type isEqual:@"CIRCLE"] && entity->isA() == AcDbCircle::desc()) {
        auto* circle = AcDbCircle::cast(entity);
        return planar(circle) && same(circle->center(), linePoint(args[@"center_wcs"])) &&
               circle->radius() == [args[@"radius"] doubleValue];
    }
    if (![type isEqual:@"LWPOLYLINE"] || entity->isA() != AcDbPolyline::desc()) return false;
    auto* poly = AcDbPolyline::cast(entity);
    NSArray* vertices = args[@"vertices_wcs"];
    double width = 0;
    if (!planar(poly) || poly->elevation() != 0 || poly->isClosed() != [args[@"closed"] boolValue] ||
        poly->numVerts() != vertices.count || poly->getConstantWidth(width) != Acad::eOk || width != 0) return false;
    for (unsigned int i = 0; i < poly->numVerts(); ++i) {
        AcGePoint3d p;
        double bulge = 0;
        if (poly->getPointAt(i, p) != Acad::eOk || !same(p, linePoint(vertices[i])) ||
            (poly->hasBulges() && (poly->getBulgeAt(i, bulge) != Acad::eOk || bulge != 0))) return false;
    }
    return true;
}

NSString* appendApprovedEntity(AcDbDatabase* db, AcDbTransactionManager* tm, const WriteState& state,
                               NSDictionary* preview, NSMutableDictionary* trace, NSString** handle) {
    AcDbBlockTableRecord* model = nullptr;
    if (tm->getObject(model, state.model, AcDb::kForWrite) != Acad::eOk || !model) return @"TRANSACTION_FAILED";
    NSString* type = creationType(preview[@"operation"]);
    auto candidate = makeCreation(db, type, preview[@"arguments"]);
    if (!candidate) return @"TRANSACTION_FAILED";
    AcDbObjectId id;
    if (model->appendAcDbEntity(id, candidate.get()) != Acad::eOk) {
        const auto allocatedId = candidate->objectId();
        if (allocatedId.isNull()) return @"TRANSACTION_FAILED";
        auto* acquired = candidate.release();
        if (allocatedId.database() == db && acquired->ownerId() == state.model && acquired->isWriteEnabled()) {
            trace[@"failed_append_erase_status"] = @(static_cast<int>(acquired->erase()));
            trace[@"failed_append_close_status"] = @(static_cast<int>(acquired->close()));
        }
        return @"WRITE_RESULT_UNCONFIRMED";
    }
    auto* entity = candidate.release();
    const auto registered = tm->addNewlyCreatedDBRObject(entity);
    trace[@"registration_status"] = @(static_cast<int>(registered));
    if (registered != Acad::eOk) {
        trace[@"unregistered_erase_status"] = @(static_cast<int>(entity->erase()));
        trace[@"unregistered_close_status"] = @(static_cast<int>(entity->close()));
        return @"WRITE_RESULT_UNCONFIRMED";
    }
    if (entity->setLayer(state.layer) != Acad::eOk) return @"TRANSACTION_FAILED";
    NSString* readHandle = handleFor(id).uppercaseString;
    NSUInteger count = 0;
    if (!id.isValid() || id.isErased() || id.database() != db || !validHandle(readHandle) ||
        entity->objectId() != id || entity->ownerId() != state.model || entity->layerId() != state.layer ||
        !matchesCreation(entity, type, preview[@"arguments"]) ||
        !modelCount(model, count, Clock::now()+std::chrono::milliseconds(250)) || count != state.count+1)
        return @"TRANSACTION_FAILED";
    trace[@"count_after"] = @(count);
    *handle = readHandle;
    return nil;
}

NSString* editApprovedEntity(AcDbDatabase* db, AcDbTransactionManager* tm, const WriteState& state,
                             NSDictionary* preview, NSMutableDictionary* trace, NSString** handle) {
    AcDbEntity* entity = nullptr;
    const AcGeVector3d zero(0, 0, 0);
    if (tm->getObject(entity, state.target, AcDb::kForWrite) != Acad::eOk || !entity ||
        ![editSnapshot(db, entity, state, zero) isEqual:state.before]) return @"TRANSACTION_FAILED";
    Acad::ErrorStatus status;
    if ([preview[@"operation"] isEqual:@"move_entity"]) {
        const auto delta = linePoint(preview[@"arguments"][@"delta_wcs"]) - AcGePoint3d::kOrigin;
        status = entity->transformBy(AcGeMatrix3d::translation(delta));
    } else if ([preview[@"operation"] isEqual:@"set_entity_layer"]) {
        status = entity->setLayer(state.layer);
    } else return @"TRANSACTION_FAILED";
    trace[@"edit_status"] = @(static_cast<int>(status));
    if (status != Acad::eOk || entity->layerId() != state.layer) return @"TRANSACTION_FAILED";
    NSMutableDictionary* expected = [state.after mutableCopy];
    expected[@"properties"] = state.before[@"properties"];
    if (![editSnapshot(db, entity, state, zero) isEqual:expected]) return @"TRANSACTION_FAILED";
    AcDbBlockTableRecord* model = nullptr;
    NSUInteger count = 0;
    if (tm->getObject(model, state.model, AcDb::kForRead) != Acad::eOk || !model ||
        !modelCount(model, count, Clock::now()+std::chrono::milliseconds(250)) || count != state.count)
        return @"TRANSACTION_FAILED";
    trace[@"count_after"] = @(count);
    *handle = state.before[@"handle"];
    return nil;
}

NSDictionary* applyOperation(NSString* identifier, NSDictionary* fields) {
    if (!NSThread.isMainThread) return @{@"error": @"MAIN_THREAD_REQUIRED"};
    pruneWritePreviews();
    NSString* previewId = fields[@"preview_id"];
    auto found = writePreviews.find(previewId.UTF8String);
    if (found == writePreviews.end() || ![found->second.data[@"drawing_id"] isEqual:fields[@"drawing_id"]])
        return @{@"error": @"PREVIEW_STALE"};
    const WritePreview pending = found->second;
    NSDictionary* preview = pending.data;
    if (NSString* error = checkWriteApproval(runtimePath(), preview, identifier, false)) return @{@"error": error};

    WriteState initial;
    if (NSString* error = verifyWriteState(identifier, pending, initial)[@"error"]) return @{@"error": error};
    auto* manager = acDocManager;
    auto* document = manager->curDocument();
    auto* db = document->database();
    auto* tm = db->transactionManager();
    const auto originalLock = document->myLockMode();
    if (document->isReadOnly() || !pending.copy.writesAllowed)
        return @{@"error": @"DRAWING_NOT_WRITABLE"};
    if (!tm || tm->numActiveTransactions() || tm->numOpenedObjects() ||
        (originalLock != AcAp::kNone && originalLock != AcAp::kNotLocked))
        return @{@"error": @"UNSAFE_DRAWING_STATE"};

    const bool editing = initial.before != nil;
    const bool isLine = [preview[@"operation"] isEqual:@"create_line"];
    NSMutableDictionary* diagnostics = [@{@"event":(editing ? @"v2.edit_apply" : isLine ? @"v2.line_apply" : @"v2.create_apply"),
        @"operation":preview[@"operation"], @"id":identifier,
        @"drawing_id":preview[@"drawing_id"], @"preview_id":previewId, @"dwg_sha256":pending.copy.sha256,
        @"document_token":preview[@"document_token"], @"revision":preview[@"revision"],
        @"model_owner_handle":initial.owner, @"layer_handle":initial.layerHandle, @"count_before":@(initial.count),
        @"arguments":preview[@"arguments"], @"timestamp":@(NSDate.date.timeIntervalSince1970)} mutableCopy];
    const auto snapshot = [&]() -> NSDictionary* {
        return @{@"active_transactions":@(tm->numActiveTransactions()), @"opened_objects":@(tm->numOpenedObjects()),
                 @"my_lock_mode":@(static_cast<int>(document->myLockMode()))};
    };
    diagnostics[@"before"] = snapshot();
    const auto locked = manager->lockDocument(document, AcAp::kWrite, nullptr, nullptr, false);
    diagnostics[@"lock_status"] = @(static_cast<int>(locked));
    if (locked != Acad::eOk) {
        recordDiagnostic(diagnostics);
        return @{@"error": @"DRAWING_NOT_WRITABLE"};
    }

    NSString* handle = nil;
    NSString* error = nil;
    bool started = false;
    bool committed = false;
    bool claimed = false;
    WriteState fresh;
    @try {
        error = verifyWriteState(identifier, pending, fresh)[@"error"];
        if (!error && (document->isReadOnly() || document->database() != db ||
            (document->myLockMode() & AcAp::kWrite) == 0 || fresh.model != initial.model ||
            fresh.layer != initial.layer || fresh.target != initial.target ||
            tm->numActiveTransactions() || tm->numOpenedObjects()))
            error = @"UNSAFE_DRAWING_STATE";
        if (!error) error = checkWriteApproval(runtimePath(), preview, identifier, true);
        if (!error) {
            claimed = true;
            writePreviews.erase(found);
            if (!recordDiagnostic(@{@"event":(editing ? @"v2.edit_attempt" : isLine ? @"v2.line_attempt" : @"v2.create_attempt"), @"operation":preview[@"operation"], @"id":identifier, @"drawing_id":preview[@"drawing_id"],
                                    @"preview_id":previewId, @"timestamp":@(NSDate.date.timeIntervalSince1970)}, true))
                error = @"WRITE_RESULT_UNCONFIRMED";
        }
        if (!error) {
            started = tm->startTransaction() != nullptr;
            if (!started) error = @"TRANSACTION_FAILED";
            else if (editing) error = editApprovedEntity(db, tm, fresh, preview, diagnostics, &handle);
            else error = appendApprovedEntity(db, tm, fresh, preview, diagnostics, &handle);
        }
        if (!error) {
            const auto status = tm->endTransaction();
            started = false; // Failed commit has uncertain state and cannot safely be repeated.
            diagnostics[@"commit_status"] = @(static_cast<int>(status));
            committed = status == Acad::eOk;
            if (!committed) error = @"WRITE_RESULT_UNCONFIRMED";
        }
    } @finally {
        if (started) {
            const auto abort = tm->abortTransaction();
            diagnostics[@"abort_status"] = @(static_cast<int>(abort));
            if (abort != Acad::eOk) error = @"WRITE_RESULT_UNCONFIRMED";
        }
        diagnostics[@"after_transaction"] = snapshot();
        const auto unlock = manager->unlockDocument(document);
        diagnostics[@"unlock_status"] = @(static_cast<int>(unlock));
        diagnostics[@"after_unlock"] = snapshot();
        if (unlock != Acad::eOk || document->myLockMode() != originalLock ||
            tm->numActiveTransactions() || tm->numOpenedObjects()) error = @"WRITE_RESULT_UNCONFIRMED";
    }
    if (committed && (![liveDrawing.token() isEqual:preview[@"document_token"]] ||
                      liveDrawing.revision() <= [preview[@"revision"] unsignedLongLongValue]))
        error = @"WRITE_RESULT_UNCONFIRMED";
    diagnostics[@"result"] = error ?: @"committed";
    if (handle) diagnostics[@"handle"] = handle;
    diagnostics[@"revision_after"] = @(liveDrawing.revision());
    if (!recordDiagnostic(diagnostics, claimed) && claimed) error = @"WRITE_RESULT_UNCONFIRMED";
    if (error) return @{@"error": error};
    return @{@"source":@"autocad_objectarx", @"drawing_id":preview[@"drawing_id"],
             @"document_token":preview[@"document_token"], @"revision":@(liveDrawing.revision()),
             @"operation":preview[@"operation"], @"handle":handle, @"type":preview[@"after"][@"type"],
             @"layer":preview[@"after"][@"layer"], @"saved":@NO};
}

bool nonblocking(int descriptor) {
    return fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 &&
           fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0;
}

// Socket IO runs in short, nonblocking ticks on the main default run loop.
// The drawing read therefore shares AutoCAD's UI thread and never sends a CAD command.
class Listener {
public:
    bool start() {
        if (listener_ >= 0 || !NSThread.isMainThread) return false;
        auto directory = "/private/tmp/autocad-mcp-" + std::to_string(getuid());
        path_ = directory + "/native.sock";
        struct stat info{};
        if (lstat(directory.c_str(), &info) != 0 || !S_ISDIR(info.st_mode) ||
            info.st_uid != getuid() || (info.st_mode & 07777) != 0700) return false;

        sockaddr_un address{};
        if (path_.size() >= sizeof(address.sun_path)) return false;
        address.sun_family = AF_UNIX;
        std::memcpy(address.sun_path, path_.c_str(), path_.size() + 1);
        address.sun_len = SUN_LEN(&address);
        listener_ = socket(AF_UNIX, SOCK_STREAM, 0);
        if (listener_ < 0) return false;
        if (!nonblocking(listener_) ||
            bind(listener_, reinterpret_cast<const sockaddr*>(&address), address.sun_len) != 0) {
            stop();
            return false;
        }
        if (lstat(path_.c_str(), &identity_) != 0 || !S_ISSOCK(identity_.st_mode) ||
            identity_.st_uid != getuid()) {
            stop();
            return false;
        }
        ownsEndpoint_ = true;
        if (chmod(path_.c_str(), 0600) != 0 || listen(listener_, 4) != 0) {
            stop();
            return false;
        }
        timer_ = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer*) { tick(); }];
        [[NSRunLoop mainRunLoop] addTimer:timer_ forMode:NSDefaultRunLoopMode];
        return true;
    }

    void stop() {
        [timer_ invalidate];
        timer_ = nil;
        closeClient();
        if (listener_ >= 0) close(listener_);
        listener_ = -1;
        struct stat info{};
        if (ownsEndpoint_ && lstat(path_.c_str(), &info) == 0 && S_ISSOCK(info.st_mode) &&
            info.st_dev == identity_.st_dev && info.st_ino == identity_.st_ino) {
            unlink(path_.c_str());
        }
        ownsEndpoint_ = false;
    }

private:
    void closeClient() {
        if (client_ >= 0) close(client_);
        client_ = -1;
        input_.clear();
        output_.clear();
        sent_ = 0;
    }

    void tick() {
        if (client_ < 0) {
            client_ = accept(listener_, nullptr, nullptr);
            if (client_ < 0) return;
            uid_t uid{};
            gid_t group{};
            const int suppressSigpipe = 1;
            if (!nonblocking(client_) || getpeereid(client_, &uid, &group) != 0 || uid != getuid() ||
                setsockopt(client_, SOL_SOCKET, SO_NOSIGPIPE, &suppressSigpipe, sizeof(suppressSigpipe)) != 0) {
                closeClient();
                return;
            }
            deadline_ = Clock::now() + std::chrono::seconds(2);
        }
        if (Clock::now() >= deadline_) {
            closeClient();
            return;
        }
        if (output_.empty()) {
            char chunk[1024];
            const auto size = recv(client_, chunk, std::min(sizeof(chunk), kMaxFrame + 1 - input_.size()), 0);
            if (size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return;
            if (size < 0 || (size == 0 && input_.empty())) {
                closeClient();
                return;
            }
            input_.append(chunk, static_cast<size_t>(size));
            if (!requestReady(input_, size == 0)) return;
            const auto lf = input_.find('\n');
            // Detect trailing bytes already queued even when the newline lands on a recv boundary.
            if (lf != std::string::npos && lf + 1 == input_.size() && input_.size() <= kMaxFrame) {
                char trailing;
                if (recv(client_, &trailing, 1, MSG_PEEK) > 0) input_.push_back(trailing);
            }
            output_ = reply(input_, readDrawing, drawLine, listDrawing, getEntity, listLayers, scopedMetadata, listApprovals,
                            previewOperation, applyOperation);
            if (output_.empty() || output_.size() > kMaxFrame) {
                closeClient();
                return;
            }
        }
        const auto size = send(client_, output_.data() + sent_, output_.size() - sent_, 0);
        if (size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return;
        if (size <= 0) {
            closeClient();
            return;
        }
        sent_ += static_cast<size_t>(size);
        if (sent_ == output_.size()) closeClient();
    }

    int listener_ = -1;
    int client_ = -1;
    bool ownsEndpoint_ = false;
    struct stat identity_{};
    std::string path_;
    std::string input_;
    std::string output_;
    size_t sent_ = 0;
    Clock::time_point deadline_{};
    NSTimer* timer_ = nil;
};

class SaveObserver final : public AcEditorReactor {
public:
    void beginDwgOpen(const ACHAR* path) override { liveDrawing.beginOpen(fromAcad(path)); }
    void endDwgOpen(const ACHAR* path, AcDbDatabase* db) override { liveDrawing.endOpen(fromAcad(path), db); }
    void beginSave(AcDbDatabase* db, const ACHAR* path) override {
        liveDrawing.save(db, true, false);
        note(db, @"beginSave", fromAcad(path));
    }
    void abortSave(AcDbDatabase* db) override {
        liveDrawing.save(db, false, false);
        note(db, @"abortSave", nil);
    }
    void saveComplete(AcDbDatabase* db, const ACHAR* path) override {
        liveDrawing.save(db, false, true);
        note(db, @"saveComplete", fromAcad(path));
    }

private:
    void note(AcDbDatabase* db, NSString* event, NSString* savePath) const {
        if (!NSThread.isMainThread || !db) return;
        auto* manager = acDocManager;
        auto* document = manager ? manager->document(db) : nullptr;
        NSString* path = document ? fromAcad(document->fileName()) : nil;
        if ([path isEqualToString:[NSString stringWithUTF8String:kTarget]]) {
            recordDiagnostic(@{@"event": event, @"timestamp": @(NSDate.date.timeIntervalSince1970)});
        } else if (NSString* drawingId = registeredId(path)) {
            recordDiagnostic(@{@"event": event, @"timestamp": @(NSDate.date.timeIntervalSince1970),
                               @"drawing_id": drawingId, @"target_matches": @([path isEqual:savePath])}, true);
        }
    }
};

Listener listener;
SaveObserver saveObserver;
AcEditor* observedEditor = nullptr;
}

extern "C" __attribute__((visibility("default")))
AcRx::AppRetCode acrxEntryPoint(AcRx::AppMsgCode message, void* application) {
    if (message == AcRx::kInitAppMsg) {
        if (!listener.start()) {
            acutPrintf(L"\nWriteMVPBridge: private socket initialization failed.");
            return AcRx::kRetError;
        }
        observedEditor = acedEditor;
        if (observedEditor) observedEditor->addReactor(&saveObserver);
        liveDrawing.start(acDocManager);
        liveCursor = std::make_unique<LiveCursor>();
        recordDiagnostic(@{@"event": @"bridge_loaded", @"save_reactor_registered": @(observedEditor != nullptr),
                           @"timestamp": @(NSDate.date.timeIntervalSince1970)});
        acrxDynamicLinker->unlockApplication(application);
        acrxDynamicLinker->registerAppMDIAware(application);
        acutPrintf(L"\nWriteMVPBridge: private fixed-operation socket ready.");
    } else if (message == AcRx::kUnloadAppMsg) {
        if (!liveDrawing.stop()) {
            acrxDynamicLinker->lockApplication(application);
            acutPrintf(L"\nWriteMVPBridge: unable to detach the database reactor.");
            return AcRx::kRetError;
        }
        listener.stop();
        liveCursor.reset();
        writePreviews.clear();
        if (observedEditor) observedEditor->removeReactor(&saveObserver);
        observedEditor = nullptr;
    }
    return AcRx::kRetOK;
}
