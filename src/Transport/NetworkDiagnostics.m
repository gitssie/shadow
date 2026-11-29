#import "NetworkDiagnostics.h"
#include "DiagnosticsConfig.h"
#if SHDW_TRANSPORT_DIAGNOSTICS
#import "../ShadowCore.dylib/SHDWHookSession.h"
#import "../Localization/FunctionHook.h"
#import "CurlDiagnostics.h"
#import <objc/runtime.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <dlfcn.h>
#include <ptrauth.h>

#ifndef SHDW_NETWORK_DIAGNOSTIC_BODY_LIMIT
#define SHDW_NETWORK_DIAGNOSTIC_BODY_LIMIT (1024 * 1024)
#endif
#define SHDW_NETWORK_DIAGNOSTIC_CHUNK_LIMIT (16 * 1024)

@interface SHDWNetworkBodyCapture : NSObject
@property(nonatomic, weak) NSURLSessionTask *task;
@property(nonatomic, copy) NSURLRequest *request;
@property(nonatomic, copy) NSString *taskID;
@property(nonatomic, copy) NSString *requestID;
@property(nonatomic) uint64_t requestBytes, responseBytes;
@property(nonatomic) NSUInteger requestCaptured, responseCaptured;
@property(nonatomic) NSUInteger requestSequence, responseSequence;
@property(nonatomic) BOOL requestObserved, responseObserved;
@property(nonatomic) BOOL requestTruncated, responseTruncated;
@property(nonatomic, strong) NSURLResponse *observedResponse;
@end
@implementation SHDWNetworkBodyCapture @end

typedef struct SHDWNetworkObservation {
    const void *task;
    SEL selector;
    struct SHDWNetworkObservation *previous;
} SHDWNetworkObservation;
static _Thread_local SHDWNetworkObservation *activeObservation;
static char taskIdentifierKey, uploadBodyKey, bodyCaptureKey, bodyHistoryKey, streamCaptureKey;
static void *nativeReadStream, *nativeStreamBuffer;
static SHDWHookSession *bodyHooks;
static _Thread_local const void *activeBodyStream;
static void SHDWNetworkEndCapture(SHDWNetworkBodyCapture *capture);

static NSString *SHDWNetworkTaskIdentifier(NSURLSessionTask *task) {
    @synchronized(task) {
        NSString *identifier = objc_getAssociatedObject(task, &taskIdentifierKey);
        if (!identifier) {
            identifier = NSUUID.UUID.UUIDString;
            objc_setAssociatedObject(task, &taskIdentifierKey, identifier, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return identifier;
    }
}

static BOOL SHDWNetworkSameRequest(NSURLRequest *a, NSURLRequest *b) {
    return [a.URL.absoluteString isEqual:b.URL.absoluteString] &&
        [(a.HTTPMethod ?: @"GET") isEqual:(b.HTTPMethod ?: @"GET")];
}

static SHDWNetworkBodyCapture *SHDWNetworkCapture(NSURLSessionTask *task, NSURLRequest *request, BOOL newAttempt) {
    @synchronized(task) {
        SHDWNetworkBodyCapture *capture = objc_getAssociatedObject(task, &bodyCaptureKey);
        if (!capture || newAttempt || !SHDWNetworkSameRequest(capture.request, request)) {
            if (capture) SHDWNetworkEndCapture(capture);
            capture = [SHDWNetworkBodyCapture new];
            capture.task = task;
            capture.taskID = SHDWNetworkTaskIdentifier(task);
            capture.requestID = NSUUID.UUID.UUIDString;
            NSMutableURLRequest *snapshot = [request mutableCopy];
            snapshot.HTTPBody = nil; snapshot.HTTPBodyStream = nil;
            capture.request = snapshot;
            objc_setAssociatedObject(task, &bodyCaptureKey, capture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            NSMutableArray *history = objc_getAssociatedObject(task, &bodyHistoryKey);
            if (!history) {
                history = [NSMutableArray new];
                objc_setAssociatedObject(task, &bodyHistoryKey, history, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [history addObject:capture];
            if (history.count > 64) [history removeObjectAtIndex:0];
        }
        return capture;
    }
}

static NSDictionary *SHDWNetworkCaptureSummary(SHDWNetworkBodyCapture *capture, BOOL response) {
    @synchronized(capture) {
        return @{@"observed":@(response ? capture.responseObserved : capture.requestObserved),
            @"observedByteLength":@(response ? capture.responseBytes : capture.requestBytes),
            @"capturedByteLength":@(response ? capture.responseCaptured : capture.requestCaptured),
            @"sequence":@(response ? capture.responseSequence : capture.requestSequence),
            @"truncated":@(response ? capture.responseTruncated : capture.requestTruncated),
            @"limit":@(SHDW_NETWORK_DIAGNOSTIC_BODY_LIMIT),
            @"representation": response ? @"session-delivered" : @"stream-read"};
    }
}

static void SHDWNetworkEndCapture(SHDWNetworkBodyCapture *capture) {
    SHDWCurlTrace(@"task.exchange.end", capture.request, @{
        @"taskID":capture.taskID, @"requestID":capture.requestID,
        @"requestBodyCapture":SHDWNetworkCaptureSummary(capture, NO),
        @"responseBodyCapture":SHDWNetworkCaptureSummary(capture, YES), @"captureClosed":@YES});
}

static void SHDWNetworkCaptureBytes(SHDWNetworkBodyCapture *capture, BOOL response, const void *bytes, NSUInteger length) {
    int saved = errno;
    @try {
        if (!capture || !SHDWCurlDiagnosticsEnabled() || (!bytes && length)) return;
        @synchronized(capture) {
            NSUInteger captured = response ? capture.responseCaptured : capture.requestCaptured;
            uint64_t observed = response ? capture.responseBytes : capture.requestBytes;
            observed = UINT64_MAX - observed < length ? UINT64_MAX : observed + length;
            BOOL truncated = observed > SHDW_NETWORK_DIAGNOSTIC_BODY_LIMIT;
            BOOL wasTruncated = response ? capture.responseTruncated : capture.requestTruncated;
            if (response) { capture.responseObserved = YES; capture.responseBytes = observed; capture.responseTruncated = truncated; }
            else { capture.requestObserved = YES; capture.requestBytes = observed; capture.requestTruncated = truncated; }
            NSUInteger wanted = MIN(length, SHDW_NETWORK_DIAGNOSTIC_BODY_LIMIT - captured);
            // Emit a bounded prefix once, plus one notification when the limit is exceeded.
            NSUInteger at = 0;
            do {
                NSUInteger count = MIN(wanted - at, SHDW_NETWORK_DIAGNOSTIC_CHUNK_LIMIT);
                if (!count && (length == 0 || !truncated || wasTruncated)) break;
                NSData *chunk = [NSData dataWithBytes:count ? (const char *)bytes + at : NULL length:count];
                NSUInteger sequence = response ? ++capture.responseSequence : ++capture.requestSequence;
                NSDictionary *body = @{@"direction":response ? @"response" : @"request",
                    @"offset":@(captured + at), @"sequence":@(sequence),
                    @"observedByteLength":@(observed), @"truncated":@(truncated),
                    @"limit":@(SHDW_NETWORK_DIAGNOSTIC_BODY_LIMIT),
                    @"representation":response ? @"session-delivered" : @"stream-read",
                    @"encoding":@"base64", @"base64":[chunk base64EncodedStringWithOptions:0]};
                SHDWCurlTrace(@"task.body", capture.request, @{
                    @"taskID":capture.taskID, @"requestID":capture.requestID, @"bodyChunk":body});
                at += count;
                if (!count) break;
            } while (at < wanted);
            if (response) capture.responseCaptured = captured + wanted;
            else capture.requestCaptured = captured + wanted;
        }
    } @catch (__unused NSException *exception) { }
    @finally { errno = saved; }
}

static void SHDWNetworkCaptureDispatchData(SHDWNetworkBodyCapture *capture, dispatch_data_t data) {
    if (!data) return;
    if ([(id)data isKindOfClass:NSData.class]) {
        NSData *value = (id)data;
        SHDWNetworkCaptureBytes(capture, YES, value.bytes, value.length);
    } else {
        dispatch_data_apply(data, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
            (void)region; (void)offset;
            SHDWNetworkCaptureBytes(capture, YES, buffer, size);
            return true;
        });
    }
}

static CFIndex SHDWNetworkReadStream(CFReadStreamRef stream, UInt8 *bytes, CFIndex length) {
    const void *previous = activeBodyStream;
    BOOL nested = previous == stream;
    activeBodyStream = stream;
    CFIndex count;
    CFIndex (*readStream)(CFReadStreamRef, UInt8 *, CFIndex) =
        ptrauth_sign_unauthenticated(ptrauth_strip(nativeReadStream, ptrauth_key_function_pointer),
            ptrauth_key_function_pointer, 0);
    @try { count = readStream(stream, bytes, length); }
    @finally { activeBodyStream = previous; }
    int saved = errno;
    @try {
        if (!nested && count > 0 && SHDWCurlDiagnosticsEnabled())
            SHDWNetworkCaptureBytes(objc_getAssociatedObject((__bridge id)stream, &streamCaptureKey), NO, bytes, (NSUInteger)count);
    } @catch (__unused NSException *exception) { }
    errno = saved;
    return count;
}

static const UInt8 *SHDWNetworkStreamBuffer(CFReadStreamRef stream, CFIndex maximum, CFIndex *count) {
    const void *previous = activeBodyStream;
    BOOL nested = previous == stream;
    activeBodyStream = stream;
    const UInt8 *(*getBuffer)(CFReadStreamRef, CFIndex, CFIndex *) =
        ptrauth_sign_unauthenticated(ptrauth_strip(nativeStreamBuffer, ptrauth_key_function_pointer),
            ptrauth_key_function_pointer, 0);
    const UInt8 *bytes;
    @try { bytes = getBuffer(stream, maximum, count); }
    @finally { activeBodyStream = previous; }
    int saved = errno;
    @try {
        if (!nested && bytes && count && *count > 0 && SHDWCurlDiagnosticsEnabled())
            SHDWNetworkCaptureBytes(objc_getAssociatedObject((__bridge id)stream, &streamCaptureKey), NO, bytes, (NSUInteger)*count);
    } @catch (__unused NSException *exception) { }
    errno = saved;
    return bytes;
}

static void SHDWNetworkTrackStream(NSInputStream *stream, SHDWNetworkBodyCapture *capture) {
    if (!stream || !capture || !bodyHooks) return;
    objc_setAssociatedObject(stream, &streamCaptureKey, capture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @synchronized(NSInputStream.class) {
        static NSMutableSet *installed;
        if (!installed) installed = [NSMutableSet new];
        Class cls = object_getClass(stream);
        if ([installed containsObject:cls]) return;
        Method method = class_getInstanceMethod(cls, @selector(read:maxLength:));
        if (!method || method_getNumberOfArguments(method) != 4) return;
        char *result = method_copyReturnType(method), *buffer = method_copyArgumentType(method, 2),
            *length = method_copyArgumentType(method, 3);
        BOOL valid = result && !strcmp(result, @encode(NSInteger)) && buffer &&
            (!strcmp(buffer, "*") || !strcmp(buffer, "^C") || !strcmp(buffer, "^c")) &&
            length && !strcmp(length, @encode(NSUInteger));
        free(result); free(buffer); free(length);
        if (!valid) return;
        IMP *original = calloc(1, sizeof(*original));
        if (!original) return;
        IMP replacement = imp_implementationWithBlock(^NSInteger(NSInputStream *value, uint8_t *bytes, NSUInteger maximum) {
            const void *previous = activeBodyStream;
            BOOL nested = previous == (__bridge const void *)value;
            activeBodyStream = (__bridge const void *)value;
            NSInteger count;
            @try { count = ((NSInteger (*)(id, SEL, uint8_t *, NSUInteger))*original)(value, @selector(read:maxLength:), bytes, maximum); }
            @finally { activeBodyStream = previous; }
            int saved = errno;
            @try {
                if (!nested && count > 0 && SHDWCurlDiagnosticsEnabled())
                    SHDWNetworkCaptureBytes(objc_getAssociatedObject(value, &streamCaptureKey), NO, bytes, (NSUInteger)count);
            } @catch (__unused NSException *exception) { }
            errno = saved;
            return count;
        });
        if ([bodyHooks hookMessageInClass:cls withSelector:@selector(read:maxLength:) withReplacement:(void *)replacement outOldPtr:(void **)original])
            [installed addObject:cls];
    }
}

static BOOL SHDWNetworkNeedsStack(NSURLRequest *request) {
    NSString *path = request.URL.path;
    return [path isEqualToString:@"/interstitial"] || [path isEqualToString:@"/captcha"] ||
        [path isEqualToString:@"/captcha/"] || [path hasSuffix:@"/email_code"];
}

static NSDictionary *SHDWNetworkStack(void) {
    NSArray *symbols = NSThread.callStackSymbols;
    NSArray *addresses = NSThread.callStackReturnAddresses;
    return @{@"callStackSymbols":[symbols subarrayWithRange:NSMakeRange(0, MIN(symbols.count, 64))],
        @"callStackAddresses":[addresses subarrayWithRange:NSMakeRange(0, MIN(addresses.count, 64))]};
}

void SHDWNetworkDiagnosticsTraceRequestOrigin(NSURLRequest *request, NSString *stage) {
    int saved = errno;
    @try {
        if (SHDWCurlDiagnosticsEnabled() && SHDWNetworkNeedsStack(request))
            SHDWCurlTrace(stage, request, SHDWNetworkStack());
    } @catch (__unused NSException *exception) { }
    errno = saved;
}

void SHDWNetworkDiagnosticsTraceWebHTMLOrigin(NSString *html, NSURL *baseURL) {
    int saved = errno;
    @try {
        if (SHDWCurlDiagnosticsEnabled() && html.length &&
            ([html rangeOfString:@"captcha-delivery.com"].location != NSNotFound ||
             [html rangeOfString:@"/interstitial"].location != NSNotFound)) {
            NSMutableDictionary *details = [SHDWNetworkStack() mutableCopy];
            details[@"htmlLength"] = @(html.length);
            details[@"htmlTruncated"] = @(html.length > 32768);
            details[@"html"] = [html substringToIndex:MIN(html.length, 32768)];
            SHDWCurlTrace(@"webview.loadHTML.origin", baseURL ? [NSURLRequest requestWithURL:baseURL] : nil, details);
        }
    } @catch (__unused NSException *exception) { }
    errno = saved;
}

static void SHDWNetworkAttachUploadBody(NSURLSessionTask *task, NSDictionary *body, NSString *source) {
    if (!task) return;
    NSMutableDictionary *snapshot = [body mutableCopy]; snapshot[@"source"] = source;
    SHDWNetworkBodyCapture *capture = SHDWNetworkCapture(task, task.currentRequest ?: task.originalRequest, NO);
    snapshot[@"requestID"] = capture.requestID;
    @synchronized(task) {
        objc_setAssociatedObject(task, &uploadBodyKey, [snapshot copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

void SHDWNetworkDiagnosticsAttachUploadData(NSURLSessionTask *task, NSData *data) {
    int saved = errno;
    @try { SHDWNetworkAttachUploadBody(task, SHDWCurlDiagnosticBody(data), @"upload-data-snapshot"); }
    @catch (__unused NSException *exception) { }
    errno = saved;
}

void SHDWNetworkDiagnosticsAttachUploadFile(NSURLSessionTask *task, NSURL *fileURL) {
    int saved = errno;
    @try {
        NSDictionary *snapshot;
        if (!fileURL.isFileURL) snapshot = SHDWCurlDiagnosticBodyPrefix(nil, nil, @"invalid-file-url");
        else {
            int file = open(fileURL.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
            if (file < 0) snapshot = SHDWCurlDiagnosticBodyPrefix(nil, nil, @"file-unreadable");
            else {
                @try {
                    struct stat info;
                    if (fstat(file, &info) != 0) snapshot = SHDWCurlDiagnosticBodyPrefix(nil, nil, @"file-read-failed");
                    else if (!S_ISREG(info.st_mode) || info.st_size < 0)
                        snapshot = SHDWCurlDiagnosticBodyPrefix(nil, nil, @"file-not-regular");
                    else {
                        NSUInteger wanted = (NSUInteger)MIN((uint64_t)info.st_size, (uint64_t)SHDW_CURL_DIAGNOSTIC_BODY_LIMIT);
                        NSMutableData *prefix = [NSMutableData dataWithLength:wanted];
                        NSUInteger captured = 0; BOOL failed = NO;
                        while (captured < wanted) {
                            ssize_t count = read(file, (char *)prefix.mutableBytes + captured, wanted - captured);
                            if (count < 0 && errno == EINTR) continue;
                            if (count <= 0) { failed = count < 0; break; }
                            captured += (NSUInteger)count;
                        }
                        prefix.length = captured;
                        snapshot = SHDWCurlDiagnosticBodyPrefix(prefix, @(info.st_size), failed ? @"file-read-failed" : @"available");
                    }
                } @finally { close(file); }
            }
        }
        SHDWNetworkAttachUploadBody(task, snapshot, @"upload-file-snapshot");
    } @catch (__unused NSException *exception) {
        SHDWNetworkAttachUploadBody(task, SHDWCurlDiagnosticBodyPrefix(nil, nil, @"file-read-failed"), @"upload-file-snapshot");
    }
    errno = saved;
}

static BOOL SHDWNetworkObservationIsNested(NSURLSessionTask *task, SEL selector) {
    for (SHDWNetworkObservation *entry = activeObservation; entry; entry = entry->previous)
        if (entry->task == (__bridge const void *)task && sel_isEqual(entry->selector, selector)) return YES;
    return NO;
}

// Optional metrics getters are checked before messaging older runtime snapshots.
static BOOL SHDWNetworkMetricGetter(id object, SEL selector, char type) {
    if (![object respondsToSelector:selector]) return NO;
    NSMethodSignature *signature = [object methodSignatureForSelector:selector];
    return signature.numberOfArguments == 2 && signature.methodReturnType[0] == type;
}

static NSDictionary *SHDWNetworkTransactionTimings(NSURLSessionTaskTransactionMetrics *transaction) {
    NSMutableDictionary *timings = [NSMutableDictionary new];
#define SHDW_METRIC_DATE(key, getter) do { \
    NSDate *date = SHDWNetworkMetricGetter(transaction, @selector(getter), '@') ? transaction.getter : nil; \
    timings[@key] = [date isKindOfClass:NSDate.class] ? @([date timeIntervalSince1970]) : (id)NSNull.null; \
} while (0)
    SHDW_METRIC_DATE("fetchStart", fetchStartDate);
    SHDW_METRIC_DATE("domainLookupStart", domainLookupStartDate);
    SHDW_METRIC_DATE("domainLookupEnd", domainLookupEndDate);
    SHDW_METRIC_DATE("connectStart", connectStartDate);
    SHDW_METRIC_DATE("connectEnd", connectEndDate);
    SHDW_METRIC_DATE("secureConnectionStart", secureConnectionStartDate);
    SHDW_METRIC_DATE("secureConnectionEnd", secureConnectionEndDate);
    SHDW_METRIC_DATE("requestStart", requestStartDate);
    SHDW_METRIC_DATE("requestEnd", requestEndDate);
    SHDW_METRIC_DATE("responseStart", responseStartDate);
    SHDW_METRIC_DATE("responseEnd", responseEndDate);
#undef SHDW_METRIC_DATE
    return timings;
}

static NSArray *SHDWNetworkErrorChain(NSError *error) {
    NSMutableArray *chain = [NSMutableArray new];
    // Include the outer error; cycles and deep underlying chains stay bounded.
    for (unsigned i = 0; i < 4 && [error isKindOfClass:NSError.class]; i++) {
        NSMutableDictionary *entry = [@{@"domain":error.domain, @"code":@(error.code)} mutableCopy];
        for (NSString *key in @[@"_kCFStreamErrorDomainKey", @"_kCFStreamErrorCodeKey"]) {
            id value = error.userInfo[key];
            if ([value isKindOfClass:NSNumber.class]) entry[key] = value;
        }
        [chain addObject:entry];
        id underlying = error.userInfo[NSUnderlyingErrorKey];
        error = [underlying isKindOfClass:NSError.class] ? underlying : nil;
    }
    return chain;
}

static void SHDWNetworkObserve(NSString *stage, NSURLSessionTask *task, NSURLResponse *response, NSNumber *state) {
    int saved = errno;
    @try {
        if (SHDWCurlDiagnosticsEnabled()) {
            NSString *identifier = SHDWNetworkTaskIdentifier(task);
            NSURLRequest *request = task.currentRequest ?: task.originalRequest;
            SHDWNetworkBodyCapture *capture = SHDWNetworkCapture(task, request, NO);
            if ([stage isEqualToString:@"task.resume"] ||
                ([stage isEqualToString:@"task.state"] && state && state.integerValue == NSURLSessionTaskStateRunning)) {
                SHDWNetworkTrackStream(task.currentRequest.HTTPBodyStream, capture);
                if (SHDWNetworkSameRequest(task.originalRequest, request))
                    SHDWNetworkTrackStream(task.originalRequest.HTTPBodyStream, capture);
            }
            NSMutableDictionary *details = [@{@"taskID": identifier,
                @"requestID":capture.requestID,
                @"taskClass": NSStringFromClass(task.class), @"taskIdentifier": @(task.taskIdentifier),
                @"requestHeaders": request.allHTTPHeaderFields ?: @{},
                @"requestTimeoutInterval": @(request.timeoutInterval),
                @"bytesReceived": @(task.countOfBytesReceived), @"bytesSent": @(task.countOfBytesSent)} mutableCopy];
            details[@"currentRequestBody"] = SHDWCurlDiagnosticRequestBody(task.currentRequest);
            details[@"originalRequestBody"] = SHDWCurlDiagnosticRequestBody(task.originalRequest);
            details[@"requestBodyCapture"] = SHDWNetworkCaptureSummary(capture, NO);
            details[@"responseBodyCapture"] = SHDWNetworkCaptureSummary(capture, YES);
            @synchronized(task) {
                NSDictionary *upload = objc_getAssociatedObject(task, &uploadBodyKey);
                if ([upload[@"requestID"] isEqual:capture.requestID]) details[@"uploadBody"] = upload;
            }
            if (state) details[@"state"] = state;
            if ([stage isEqualToString:@"task.complete"]) {
                SEL selector = NSSelectorFromString(@"_incompleteTaskMetrics");
                if ([task respondsToSelector:selector]) {
                    NSURLSessionTaskMetrics *metrics = ((id (*)(id, SEL))[task methodForSelector:selector])(task, selector);
                    if ([metrics isKindOfClass:NSURLSessionTaskMetrics.class]) {
                        NSMutableArray *transactions = [NSMutableArray new];
                        NSArray *history;
                        @synchronized(task) { history = [objc_getAssociatedObject(task, &bodyHistoryKey) copy]; }
                        for (NSURLSessionTaskTransactionMetrics *transaction in metrics.transactionMetrics) {
                            NSURLRequest *transactionRequest = transaction.request;
                            NSDictionary *headers = transactionRequest.allHTTPHeaderFields ?: @{};
                            NSString *cookie = nil;
                            for (NSString *name in headers)
                                if ([name caseInsensitiveCompare:@"Cookie"] == NSOrderedSame) {
                                    cookie = headers[name]; break;
                                }
                            NSMutableDictionary *entry = [@{
                                @"fetchType":@(transaction.resourceFetchType),
                                @"protocol":transaction.networkProtocolName ?: @"",
                                @"url":transactionRequest.URL.absoluteString ?: @"",
                                @"method":transactionRequest.HTTPMethod ?: @"",
                                @"requestHeaders":headers,
                                @"headerSource":@"transaction-metrics",
                                @"cookieHeaderPresent":@(cookie != nil)
                            } mutableCopy];
                            entry[@"timings"] = SHDWNetworkTransactionTimings(transaction);
                            // These flags explain absent connection timings for a reused connection.
                            if (SHDWNetworkMetricGetter(transaction, @selector(isProxyConnection), @encode(BOOL)[0]))
                                entry[@"proxyConnection"] = @(transaction.isProxyConnection);
                            if (SHDWNetworkMetricGetter(transaction, @selector(isReusedConnection), @encode(BOOL)[0]))
                                entry[@"reusedConnection"] = @(transaction.isReusedConnection);
                            if (cookie) entry[@"cookieHeader"] = cookie;
                            if ([transaction.response isKindOfClass:NSHTTPURLResponse.class]) {
                                NSHTTPURLResponse *http = (NSHTTPURLResponse *)transaction.response;
                                entry[@"httpStatus"] = @(http.statusCode);
                                entry[@"responseHeaders"] = http.allHeaderFields ?: @{};
                            }
                            [transactions addObject:entry];
                            NSMutableDictionary *transactionDetails = [entry mutableCopy];
                            transactionDetails[@"taskID"] = identifier;
                            NSUInteger index = transactions.count - 1;
                            SHDWNetworkBodyCapture *matched = nil;
                            if (history.count == metrics.transactionMetrics.count && index < history.count &&
                                SHDWNetworkSameRequest([history[index] request], transactionRequest)) matched = history[index];
                            if (!matched) {
                                NSUInteger captures = 0, occurrences = 0;
                                for (SHDWNetworkBodyCapture *candidate in history)
                                    if (SHDWNetworkSameRequest(candidate.request, transactionRequest)) { captures++; matched = candidate; }
                                for (NSURLSessionTaskTransactionMetrics *candidate in metrics.transactionMetrics)
                                    if (SHDWNetworkSameRequest(candidate.request, transactionRequest)) occurrences++;
                                if (captures != 1 || occurrences != 1) matched = nil;
                            }
                            if (!matched && transactions.count == metrics.transactionMetrics.count && SHDWNetworkSameRequest(transactionRequest, capture.request))
                                matched = capture;
                            // Ambiguous historical attempts must not inherit another body's identity.
                            transactionDetails[@"requestID"] = matched.requestID ?: [NSString stringWithFormat:@"metrics-%@-%lu", identifier, (unsigned long)index];
                            transactionDetails[@"transactionIndex"] = @(transactions.count - 1);
                            if (details[@"trace"]) transactionDetails[@"trace"] = details[@"trace"];
                            // Metrics expose a system request snapshot, not raw wire bytes.
                            SHDWCurlTrace(@"task.transaction", transactionRequest, transactionDetails);
                        }
                        details[@"transactions"] = transactions;
                    }
                }
            }
            NSURLResponse *observed = response ?: task.response;
            if (observed) capture.observedResponse = observed;
            if (SHDWNetworkNeedsStack(request) &&
                ([stage isEqualToString:@"task.resume"] || [stage isEqualToString:@"task.response"]))
                [details addEntriesFromDictionary:SHDWNetworkStack()];
            if ([observed isKindOfClass:NSHTTPURLResponse.class]) {
                details[@"httpStatus"] = @([(NSHTTPURLResponse *)observed statusCode]);
                details[@"responseHeaders"] = [(NSHTTPURLResponse *)observed allHeaderFields] ?: @{};
            }
            NSError *error = task.error;
            if (error) {
                details[@"errorDomain"] = error.domain; details[@"errorCode"] = @(error.code);
                details[@"errorChain"] = SHDWNetworkErrorChain(error);
            }
            SHDWCurlTrace(stage, request, details);
        }
    } @catch (__unused NSException *exception) {
    }
    errno = saved;
}

typedef struct { IMP original; SEL selector; } SHDWNetworkTaskHook;

static BOOL SHDWNetworkDeclaredMethod(Class cls, SEL selector) {
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned i = 0; i < count; i++)
        if (sel_isEqual(method_getName(methods[i]), selector)) { found = methods[i]; break; }
    free(methods);
    if (!found) return NO;
    char *result = method_copyReturnType(found);
    BOOL valid = result && !strcmp(result, "v");
    free(result);
    BOOL resume = sel_isEqual(selector, @selector(resume));
    BOOL completion = sel_isEqual(selector, NSSelectorFromString(@"_onqueue_didReceiveDispatchData:completion:")) ||
        sel_isEqual(selector, NSSelectorFromString(@"_onqueue_needNewBodyStream:withCompletion:"));
    if (method_getNumberOfArguments(found) != (resume ? 2u : completion ? 4u : 3u)) return NO;
    if (!resume) {
        char *argument = method_copyArgumentType(found, 2);
        valid &= argument && ((completion || sel_isEqual(selector, NSSelectorFromString(@"setResponse:"))) ? argument[0] == '@' : !strcmp(argument, @encode(NSInteger)));
        free(argument);
    }
    if (completion) {
        char *argument = method_copyArgumentType(found, 3);
        valid &= argument && !strcmp(argument, "@?");
        free(argument);
    }
    return valid;
}

static BOOL SHDWNetworkInstallMethod(SHDWHookSession *hooks, Class cls, SEL selector) {
    if (!SHDWNetworkDeclaredMethod(cls, selector)) return NO;
    SHDWNetworkTaskHook *hook = calloc(1, sizeof(*hook));
    if (!hook) return NO;
    hook->selector = selector;
    id replacement;
    if (sel_isEqual(selector, @selector(resume))) {
        replacement = ^(NSURLSessionTask *task) {
            BOOL nested = SHDWNetworkObservationIsNested(task, hook->selector);
            SHDWNetworkObservation observation = {(__bridge const void *)task, hook->selector, activeObservation};
            activeObservation = &observation;
            @try {
                if (!nested) SHDWNetworkObserve(@"task.resume", task, nil, nil);
                ((void (*)(id, SEL))hook->original)(task, hook->selector);
            } @finally { activeObservation = observation.previous; }
        };
    } else if (sel_isEqual(selector, NSSelectorFromString(@"_onqueue_didReceiveDispatchData:completion:"))) {
        replacement = ^(NSURLSessionTask *task, dispatch_data_t data, id completion) {
            BOOL nested = SHDWNetworkObservationIsNested(task, hook->selector);
            SHDWNetworkObservation observation = {(__bridge const void *)task, hook->selector, activeObservation};
            activeObservation = &observation;
            @try {
                int saved = errno;
                @try {
                    if (!nested && SHDWCurlDiagnosticsEnabled())
                        SHDWNetworkCaptureDispatchData(SHDWNetworkCapture(task, task.currentRequest ?: task.originalRequest, NO), data);
                } @catch (__unused NSException *exception) { }
                errno = saved;
                ((void (*)(id, SEL, id, id))hook->original)(task, hook->selector, data, completion);
            } @finally { activeObservation = observation.previous; }
        };
    } else if (sel_isEqual(selector, NSSelectorFromString(@"_onqueue_needNewBodyStream:withCompletion:"))) {
        replacement = ^(NSURLSessionTask *task, id request, void (^completion)(NSInputStream *)) {
            int saved = errno;
            void (^forward)(NSInputStream *) = completion;
            if (completion && SHDWCurlDiagnosticsEnabled()) {
                forward = ^(NSInputStream *stream) {
                    int saved = errno;
                    @try {
                        NSURLRequest *current = task.currentRequest ?: task.originalRequest;
                        SHDWNetworkBodyCapture *previous = objc_getAssociatedObject(task, &bodyCaptureKey);
                        BOOL retry = previous.requestObserved;
                        SHDWNetworkTrackStream(stream, SHDWNetworkCapture(task, current, retry));
                    } @catch (__unused NSException *exception) { }
                    errno = saved;
                    completion(stream);
                };
            }
            errno = saved;
            ((void (*)(id, SEL, id, id))hook->original)(task, hook->selector, request, forward);
        };
    } else if (sel_isEqual(selector, NSSelectorFromString(@"setResponse:"))) {
        replacement = ^(NSURLSessionTask *task, NSURLResponse *response) {
            BOOL nested = SHDWNetworkObservationIsNested(task, hook->selector);
            SHDWNetworkObservation observation = {(__bridge const void *)task, hook->selector, activeObservation};
            activeObservation = &observation;
            @try {
                ((void (*)(id, SEL, id))hook->original)(task, hook->selector, response);
                if (!nested) {
                    int saved = errno;
                    @try {
                        if (SHDWCurlDiagnosticsEnabled()) {
                            SHDWNetworkBodyCapture *previous = objc_getAssociatedObject(task, &bodyCaptureKey);
                            NSURLResponse *priorResponse = previous.observedResponse;
                            NSInteger status = [priorResponse isKindOfClass:NSHTTPURLResponse.class]
                                ? [(NSHTTPURLResponse *)priorResponse statusCode] : 0;
                            if (priorResponse && priorResponse != response &&
                                (previous.responseObserved || (status >= 300 && status < 400) || status == 401 || status == 407))
                                SHDWNetworkCapture(task, task.currentRequest ?: task.originalRequest, YES);
                        }
                    } @catch (__unused NSException *exception) { }
                    errno = saved;
                    SHDWNetworkObserve(@"task.response", task, response, nil);
                }
            } @finally { activeObservation = observation.previous; }
        };
    } else {
        replacement = ^(NSURLSessionTask *task, NSInteger state) {
            BOOL nested = SHDWNetworkObservationIsNested(task, hook->selector);
            SHDWNetworkObservation observation = {(__bridge const void *)task, hook->selector, activeObservation};
            activeObservation = &observation;
            @try {
                ((void (*)(id, SEL, NSInteger))hook->original)(task, hook->selector, state);
                if (!nested) SHDWNetworkObserve(state == NSURLSessionTaskStateCompleted ? @"task.complete" : @"task.state", task, nil, @(state));
            } @finally { activeObservation = observation.previous; }
        };
    }
    IMP implementation = imp_implementationWithBlock(replacement);
    return [hooks hookMessageInClass:cls withSelector:selector withReplacement:(void *)implementation outOldPtr:(void **)&hook->original];
}

static BOOL SHDWNetworkInstallBodyDelegate(SHDWHookSession *hooks, Class cls) {
    SEL selector = @selector(URLSession:task:needNewBodyStream:);
    unsigned count = 0; Method found = NULL;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned i = 0; i < count; i++)
        if (sel_isEqual(method_getName(methods[i]), selector)) { found = methods[i]; break; }
    free(methods);
    if (!found || method_getNumberOfArguments(found) != 5) return NO;
    char *result = method_copyReturnType(found), *sessionType = method_copyArgumentType(found, 2),
        *taskType = method_copyArgumentType(found, 3), *blockType = method_copyArgumentType(found, 4);
    BOOL valid = result && !strcmp(result, "v") && sessionType && sessionType[0] == '@' &&
        taskType && taskType[0] == '@' && blockType && !strcmp(blockType, "@?");
    free(result); free(sessionType); free(taskType); free(blockType);
    if (!valid) return NO;
    IMP *original = calloc(1, sizeof(*original));
    if (!original) return NO;
    IMP replacement = imp_implementationWithBlock(^(id delegate, id session, NSURLSessionTask *task, void (^completion)(NSInputStream *)) {
        int saved = errno;
        void (^forward)(NSInputStream *) = completion;
        if (completion && SHDWCurlDiagnosticsEnabled()) {
            forward = ^(NSInputStream *stream) {
                int incoming = errno;
                @try {
                    SHDWNetworkBodyCapture *previous = objc_getAssociatedObject(task, &bodyCaptureKey);
                    SHDWNetworkTrackStream(stream, SHDWNetworkCapture(task, task.currentRequest ?: task.originalRequest, previous.requestObserved));
                } @catch (__unused NSException *exception) { }
                errno = incoming;
                completion(stream);
            };
        }
        errno = saved;
        ((void (*)(id, SEL, id, id, id))*original)(delegate, selector, session, task, forward);
    });
    return [hooks hookMessageInClass:cls withSelector:selector withReplacement:(void *)replacement outOldPtr:(void **)original];
}

void SHDWNetworkDiagnosticsInstall(SHDWHookSession *hooks) {
    int saved = errno;
    if (!hooks) { errno = saved; return; }
    @synchronized(NSURLSessionTask.class) {
        if (!bodyHooks) {
            bodyHooks = hooks;
            SHDWLocalizationHookFunction("CFReadStreamRead",
                ptrauth_strip(dlsym(RTLD_DEFAULT, "CFReadStreamRead"), ptrauth_key_function_pointer),
                ptrauth_strip((void *)&SHDWNetworkReadStream, ptrauth_key_function_pointer), &nativeReadStream);
            SHDWLocalizationHookFunction("CFReadStreamGetBuffer",
                ptrauth_strip(dlsym(RTLD_DEFAULT, "CFReadStreamGetBuffer"), ptrauth_key_function_pointer),
                ptrauth_strip((void *)&SHDWNetworkStreamBuffer, ptrauth_key_function_pointer), &nativeStreamBuffer);
        }
        static NSMutableSet<NSString *> *installed;
        if (!installed) installed = [NSMutableSet new];
        static NSMutableSet *delegates;
        if (!delegates) delegates = [NSMutableSet new];
        unsigned count = 0;
        Class *classes = objc_copyClassList(&count);
        for (unsigned i = 0; i < count; i++) {
            Class cls = classes[i], parent = cls;
            NSString *className = NSStringFromClass(cls);
            if (![delegates containsObject:className] && SHDWNetworkInstallBodyDelegate(hooks, cls)) [delegates addObject:className];
            while (parent && parent != NSURLSessionTask.class) parent = class_getSuperclass(parent);
            if (!parent) continue;
            for (NSString *name in @[@"resume", @"setResponse:", @"setState:",
                @"_onqueue_didReceiveDispatchData:completion:", @"_onqueue_needNewBodyStream:withCompletion:"]) {
                SEL selector = NSSelectorFromString(name);
                NSString *key = [NSStringFromClass(cls) stringByAppendingFormat:@"/%@", name];
                if ([installed containsObject:key]) continue;
                if (SHDWNetworkInstallMethod(hooks, cls, selector)) [installed addObject:key];
            }
        }
        free(classes);
    }
    errno = saved;
}

#else
void SHDWNetworkDiagnosticsInstall(SHDWHookSession *hooks) { (void)hooks; }
void SHDWNetworkDiagnosticsTraceRequestOrigin(NSURLRequest *request, NSString *stage) { (void)request; (void)stage; }
void SHDWNetworkDiagnosticsTraceWebHTMLOrigin(NSString *html, NSURL *url) { (void)html; (void)url; }
void SHDWNetworkDiagnosticsAttachUploadData(NSURLSessionTask *task, NSData *data) { (void)task; (void)data; }
void SHDWNetworkDiagnosticsAttachUploadFile(NSURLSessionTask *task, NSURL *url) { (void)task; (void)url; }
#endif
