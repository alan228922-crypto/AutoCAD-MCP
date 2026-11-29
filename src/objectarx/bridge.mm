// Socket lifecycle and Model Space read adapted from chronista-club/autocad-mcp.
// See LICENSE-upstream. The sole write path is the fixed, independently authorized LINE.
#include "wire.h"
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

#include <cerrno>
#include <chrono>
#include <codecvt>
#include <cstring>
#include <fcntl.h>
#include <locale>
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
            const auto size = recv(client_, chunk, sizeof(chunk), 0);
            if (size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return;
            if (size <= 0) {
                closeClient();
                return;
            }
            input_.append(chunk, static_cast<size_t>(size));
            if (input_.find('\n') == std::string::npos && input_.size() <= kMaxFrame) return;
            output_ = reply(input_, readDrawing, drawLine);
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
    void beginSave(AcDbDatabase* db, const ACHAR*) override { note(db, @"beginSave"); }
    void abortSave(AcDbDatabase* db) override { note(db, @"abortSave"); }
    void saveComplete(AcDbDatabase* db, const ACHAR*) override { note(db, @"saveComplete"); }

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
        recordDiagnostic(@{@"event": @"bridge_loaded", @"save_reactor_registered": @(observedEditor != nullptr),
                           @"timestamp": @(NSDate.date.timeIntervalSince1970)});
        acrxDynamicLinker->unlockApplication(application);
        acrxDynamicLinker->registerAppMDIAware(application);
        acutPrintf(L"\nWriteMVPBridge: private fixed-operation socket ready.");
    } else if (message == AcRx::kUnloadAppMsg) {
        if (observedEditor) observedEditor->removeReactor(&saveObserver);
        observedEditor = nullptr;
        listener.stop();
    }
    return AcRx::kRetOK;
}
