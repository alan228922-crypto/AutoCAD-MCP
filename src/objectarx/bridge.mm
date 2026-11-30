// Socket lifecycle and Model Space read adapted from chronista-club/autocad-mcp.
// See LICENSE-upstream. The sole write path is the fixed, independently authorized LINE.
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
#include <dbtrans.h>
#include <dbhandle.h>
#import <CommonCrypto/CommonDigest.h>
#include <rxregsvc.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <codecvt>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <locale>
#include <limits.h>
#include <memory>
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

    void save(AcDbDatabase* db, bool inProgress, bool completed) {
        if (!onMainThread() || db != database_) return;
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

NSDictionary* listDrawing(NSString* identifier, NSDictionary* fields) {
    const auto started = Clock::now();
    if (!NSThread.isMainThread) return @{@"error": @"MAIN_THREAD_REQUIRED"};
    auto* manager = acDocManager;
    auto* document = manager ? manager->mdiActiveDocument() : nullptr;
    if (!document) return @{@"error": fields[@"cursor"] ? @"CURSOR_STALE" : @"NO_ACTIVE_DRAWING"};
    if (manager->curDocument() != document || !manager->isApplicationContext() ||
        !document->isQuiescent() || NSApp.modalWindow) return @{@"error": @"DRAWING_BUSY"};

    NSString* target = [NSString stringWithUTF8String:kTarget];
    auto* db = document->database();
    if (!db) return @{@"error": @"DRAWING_STATE_UNAVAILABLE"};
    const ACHAR* databasePath = nullptr;
    if (![fromAcad(document->fileName()) isEqual:target] ||
        db->getFilename(databasePath) != Acad::eOk || ![fromAcad(databasePath) isEqual:target]) {
        return @{@"error": fields[@"cursor"] ? @"CURSOR_STALE" : @"ACTIVE_DRAWING_MISMATCH"};
    }
    struct stat identity{};
    if (!readTargetIdentity(identity)) return @{@"error": @"UNSAFE_DRAWING_FILE"};
    if (NSString* error = liveDrawing.bind(document, db, identity)) return @{@"error": error};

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
    const LiveScope scope{liveDrawing.token(), liveDrawing.revision(), owner, liveFilter(fields[@"types"])};
    const auto now = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::seconds>(
        started.time_since_epoch()).count());

    AcDbBlockTableRecordIterator* rawIterator = nullptr;
    if (model->newIterator(rawIterator) != Acad::eOk || !rawIterator) return @{@"error": @"MODEL_SPACE_UNAVAILABLE"};
    std::unique_ptr<AcDbBlockTableRecordIterator> iterator(rawIterator);
    if (id token = fields[@"cursor"]) {
        NSString* position = nil;
        if (NSString* error = liveCursor->resume(token, scope, now, &position)) return @{@"error": error};
        AcDbObjectId id;
        const AcDbHandle handle(static_cast<Adesk::UInt64>(std::strtoull(position.UTF8String, nullptr, 16)));
        if (db->getAcDbObjectId(id, false, handle, 0) != Acad::eOk ||
            id.isNull() || !id.isValid() || id.isErased() || id.isEffectivelyErased() || id.database() != db ||
            iterator->seek(id) != Acad::eOk || iterator->done()) return @{@"error": @"CURSOR_STALE"};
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
        NSString* handle = handleFor(id).uppercaseString;
        auto* entityClass = entity->isA();
        NSString* type = entityClass ? fromAcad(db->classDxfName(entityClass)) : nil;
        if (!validEntityType(type) && entityClass) type = fromAcad(entityClass->dxfName());
        if (!validEntityType(type)) type = @"UNKNOWN";
        AcString layerName;
        if (entity->layer(layerName) != Acad::eOk) return nil;
        NSString* layer = fromAcad(layerName.kACharPtr());
        if (!validHandle(handle) || !validLayerName(layer)) return nil;
        return @{@"handle":handle, @"owner_handle":owner, @"type":type, @"layer":layer};
    };
    NSDictionary* result = livePage(identifier, scope, *liveCursor, now, [fields[@"limit"] unsignedIntegerValue],
        started + std::chrono::milliseconds(25), [&] { return iterator->done(); }, read, [&] { iterator->step(); });
    iterator.reset();
    model.reset();
    table.reset();
    struct stat after{};
    if (!liveDrawing.unchanged(scope) || manager->mdiActiveDocument() != document ||
        manager->curDocument() != document) return @{@"error": @"CURSOR_STALE"};
    if (!readTargetIdentity(after) || !sameTarget(identity, after)) return @{@"error": @"UNSAFE_DRAWING_FILE"};
    return result;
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
void recordDiagnostic(NSDictionary* event) {
    NSData* json = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
    if (!json) return;
    NSMutableData* record = [json mutableCopy];
    [record appendBytes:"\n" length:1];
    int fd = open(runtimeFile(@"qsave-diagnostics.jsonl").fileSystemRepresentation,
                  O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return;
    struct stat info{};
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_uid == getuid() &&
        info.st_nlink == 1 && (info.st_mode & 07777) == 0600) {
        // A short append on the local regular file. No prompt or CAD operation.
        (void)write(fd, record.bytes, record.length);
    }
    close(fd);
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
            output_ = reply(input_, readDrawing, drawLine, listDrawing);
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
    void beginSave(AcDbDatabase* db, const ACHAR*) override {
        liveDrawing.save(db, true, false);
        note(db, @"beginSave");
    }
    void abortSave(AcDbDatabase* db) override {
        liveDrawing.save(db, false, false);
        note(db, @"abortSave");
    }
    void saveComplete(AcDbDatabase* db, const ACHAR*) override {
        liveDrawing.save(db, false, true);
        note(db, @"saveComplete");
    }

private:
    void note(AcDbDatabase* db, NSString* event) const {
        if (!NSThread.isMainThread || !db) return;
        auto* manager = acDocManager;
        auto* document = manager ? manager->document(db) : nullptr;
        if (document && [fromAcad(document->fileName()) isEqualToString:[NSString stringWithUTF8String:kTarget]]) {
            recordDiagnostic(@{@"event": event, @"timestamp": @(NSDate.date.timeIntervalSince1970)});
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
        if (observedEditor) observedEditor->removeReactor(&saveObserver);
        observedEditor = nullptr;
    }
    return AcRx::kRetOK;
}
