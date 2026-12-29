#import "bridging_header.h"
#import "bulk_session_lease.h"
#import "demo_target.h"
#import "remotecall/duo_milestone.h"
#import "remotecall/duo_worker_io.h"
#import "krw.h"
#import "rc_compat.h"
#import "remotecall.h"

#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>
#import <zlib.h>

static void DemoLog(NSString *line)
{
    NSLog(@"[Demo] %@", line);
    static NSFileHandle *handle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/Demo.log"];
        [NSFileManager.defaultManager createFileAtPath:path
                                              contents:nil
                                            attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
        [handle seekToEndOfFile];
    });

    NSData *data = [[line stringByAppendingString:@"\n"]
        dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [handle writeData:data];
    } @catch (__unused NSException *exception) {
    }
}

static void ReportRemoteCallStage(void (^report)(DemoPhase), NSInteger stage)
{
    switch (stage) {
        case 0: report(DemoPhaseFind); break;
        case 1: report(DemoPhaseRemoteCall); break;
        case 2: report(DemoPhaseRemoteCall2); break;
        case 3: report(DemoPhaseRemoteCall3); break;
        case 4: report(DemoPhaseFindBridge); break;
        case 5: report(DemoPhaseFindAttach); break;
        case 6: report(DemoPhaseFindVerify); break;
        case 7: report(DemoPhaseFindSession); break;
        default: break;
    }
}

static BOOL RunDuo(void (^report)(DemoPhase))
{
    RCDuoWorkerIOPrepareLocalToken();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RCDuoWorkerIOServer();
    });

    RCDuoWorkerIO io = {.fd = -1};
    NSError *error = nil;
    BOOL connected = RCDuoWorkerIOConnect(&io, NULL, &error);
    BOOL attached = connected && krw_duo_attach_worker_io(&io, &error);
    BOOL passed = attached && krw_duo_remote_call(^(NSInteger stage) {
        ReportRemoteCallStage(report, stage);
    }, ^(NSString *line) {
        DemoLog(line);
    }, &error);

    if (attached) krw_duo_detach_worker_io();
    if (io.fd >= 0 && !krw_duo_worker_io_quarantined()) {
        RCDuoWorkerIOQuiesce(&io, NULL);
        RCDuoWorkerIOClose(&io);
    }
    if (!passed) {
        DemoLog([NSString stringWithFormat:@"Duo RemoteCall failed: %@",
            error.localizedDescription ?: @"unknown error"]);
    }
    return passed;
}

static BOOL RunLegacy(KRWInfo info, void (^report)(DemoPhase))
{
    rc_compat_init(info.kernelSlide);

    NSString *error = nil;
    if (!RCBulkSessionBegin(&error)) {
        DemoLog([NSString stringWithFormat:
            @"bulk session begin failed; reboot before retrying: %@", error]);
        return NO;
    }

    int status = rc_run(^(NSInteger stage) {
        ReportRemoteCallStage(report, stage);
    });

    NSString *endError = nil;
    if (!RCBulkSessionEnd(&endError)) {
        DemoLog([NSString stringWithFormat:
            @"bulk session end failed; reboot before retrying: %@", endError]);
        return NO;
    }
    if (status != 0) {
        DemoLog([NSString stringWithFormat:@"RemoteCall failed: %d", status]);
        return NO;
    }
    return YES;
}

static void RunRemoteCallFlow(void (^phase)(DemoPhase))
{
    void (^report)(DemoPhase) = [phase copy];
    {
        NSString *machine = nil;
        NSString *build = nil;
        RCDemoTarget target = RCDemoCurrentTarget(&machine, &build);
        if (target == RCDemoTargetUnsupported) {
            DemoLog([NSString stringWithFormat:@"unsupported target %@/%@",
                machine, build]);
            report(DemoPhaseFailed);
            return;
        }

        if (target == RCDemoTargetLegacy24B156) {
            NSString *error = nil;
            if (!RCBulkSessionAdmit(&error)) {
                DemoLog(error);
                report(DemoPhaseFailed);
                return;
            }
        }

        report(DemoPhaseKASLR);
        int status = krw_init(^(NSString *line) {
            DemoLog(line);
            if ([line containsString:@"KASLR RESOLVED"] ||
                [line containsString:@"KASLR CACHE HIT"]) {
                report(DemoPhaseExploit);
            }
        });
        if (status != KRWStatusOK) {
            DemoLog([NSString stringWithFormat:@"krw_init failed: %@",
                krw_last_error()]);
            report(DemoPhaseFailed);
            return;
        }

        KRWInfo info = krw_info();
        DemoLog([NSString stringWithFormat:@"krw ready slide=%#llx base=%#llx",
            info.kernelSlide, info.kernelBase]);

        BOOL x1RemoteCall = target == RCDemoTargetDuo24A94425 ||
            target == RCDemoTargetX1Phone24A446;
        BOOL passed = x1RemoteCall ? RunDuo(report) :
            RunLegacy(info, report);
        report(passed ? DemoPhaseDone : DemoPhaseFailed);
    }
}

static int gDriftServerFD = -1;

static void StopDriftVideoServer(void)
{
    int fd = gDriftServerFD;
    gDriftServerFD = -1;
    if (fd >= 0) {
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }
}

static BOOL StartDriftVideoServer(NSString *path, NSString *widgetPath,
                                  uint16_t *portOut)
{
    StopDriftVideoServer();
    struct stat st = {0};
    if (stat(path.fileSystemRepresentation, &st) != 0 || st.st_size <= 0) {
        return NO;
    }
     struct stat widgetSt = {0};
    BOOL hasWidget = widgetPath.length > 0 &&
        stat(widgetPath.fileSystemRepresentation, &widgetSt) == 0 &&
        widgetSt.st_size > 0;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 ||
        listen(fd, 4) != 0) {
        close(fd);
        return NO;
    }
    socklen_t len = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &len) != 0) {
        close(fd);
        return NO;
    }
    gDriftServerFD = fd;
    uint16_t port = ntohs(addr.sin_port);
    if (portOut) *portOut = port;
    NSString *servedPath = [path copy];
    NSString *servedWidgetPath = hasWidget ? [widgetPath copy] : nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (gDriftServerFD >= 0) {
            int client = accept(fd, NULL, NULL);
            if (client < 0) break;
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
            char request[2048] = {0};
            ssize_t received = recv(client, request, sizeof(request) - 1, 0);
            BOOL wantsWidget = received > 0 && servedWidgetPath &&
                strstr(request, "GET /widget.caar") != NULL;
            @autoreleasepool {
                NSString *filePath = wantsWidget ? servedWidgetPath : servedPath;
                NSString *mime = wantsWidget
                    ? @"application/octet-stream" : @"video/mp4";
                NSData *payload = [NSData dataWithContentsOfFile:filePath
                                                         options:NSDataReadingMappedIfSafe
                                                           error:nil];
                if (payload.length) {
                    NSString *header = [NSString stringWithFormat:
                        @"HTTP/1.0 200 OK\r\nContent-Type: %@\r\n"
                         "Content-Length: %lu\r\nConnection: close\r\n\r\n",
                        mime, (unsigned long)payload.length];
                    NSData *head = [header dataUsingEncoding:NSUTF8StringEncoding];
                    const uint8_t *bytes = head.bytes;
                    size_t remaining = head.length;
                    while (remaining) {
                        ssize_t sent = send(client, bytes, remaining, 0);
                        if (sent <= 0) break;
                        bytes += sent;
                        remaining -= (size_t)sent;
                    }
                    bytes = payload.bytes;
                    remaining = payload.length;
                    while (remaining) {
                        size_t chunk = remaining > 65536 ? 65536 : remaining;
                        ssize_t sent = send(client, bytes, chunk, 0);
                        if (sent <= 0) break;
                        bytes += sent;
                        remaining -= (size_t)sent;
                    }
                }
            }
            close(client);
        }
    });
    return YES;
}

void RemoteCallRunSetup(NSString *videoPath, NSString *widgetArchivePath,
                        BOOL hideDockPill, BOOL widgetsAboveIcons,
                        BOOL miniDock2x2,
                        void (^phase)(DemoPhase))
{
    void (^report)(DemoPhase) = [phase copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint16_t port = 0;
        NSString *ext = videoPath.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"mov"]) {
            if (report) report(DemoPhaseFailed);
            return;
        }
        if (!StartDriftVideoServer(videoPath, widgetArchivePath, &port)) {
            if (report) report(DemoPhaseFailed);
            return;
        }
        /* Always serve under a short ASCII name so NSURL URLWithString: in
         * SpringBoard never fails on Unicode or spaces in user/catalogue titles. */
        NSString *safeName = [@"clip." stringByAppendingString:ext];
        NSString *url = [NSString stringWithFormat:
            @"http://127.0.0.1:%u/%@", port, safeName];
        setenv("DRIFT_VIDEO_URL", url.UTF8String, 1);
        setenv("DRIFT_VIDEO_FILENAME", safeName.UTF8String, 1);
        if (widgetArchivePath.length > 0) {
            NSString *widgetURL = [NSString stringWithFormat:
                @"http://127.0.0.1:%u/widget.caar", port];
            setenv("DRIFT_WIDGET_ARCHIVE_URL", widgetURL.UTF8String, 1);
        } else {
            unsetenv("DRIFT_WIDGET_ARCHIVE_URL");
        }
        setenv("DRIFT_HIDE_DOCK_PILL", hideDockPill ? "1" : "0", 1);
        setenv("DRIFT_WIDGET_ABOVE_ICONS", widgetsAboveIcons ? "1" : "0", 1);
        setenv("DRIFT_MINI_DOCK_2X2", miniDock2x2 ? "1" : "0", 1);
        RunRemoteCallFlow(report);
        StopDriftVideoServer();
    });
}

void RemoteCallRunBackdrop(NSString *videoPath, NSString *widgetPath,
                          void (^phase)(DemoPhase))
{
    RemoteCallRunSetup(videoPath, widgetPath, NO, NO, NO, phase);
}

void RemoteCallRunVideo(NSString *videoPath, void (^phase)(DemoPhase))
{
    RemoteCallRunSetup(videoPath, nil, NO, NO, NO, phase);
}

NSData *DriftGunzipData(NSData *data)
{
    if (!data.length) return nil;
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;
    if (inflateInit2(&stream, 15 + 32) != Z_OK) {
        return nil;
    }
    NSMutableData *output = [NSMutableData dataWithCapacity:data.length * 4];
    uint8_t chunk[32768];
    int status = Z_OK;
    while (status == Z_OK) {
        stream.next_out = chunk;
        stream.avail_out = sizeof(chunk);
        status = inflate(&stream, Z_NO_FLUSH);
        size_t produced = sizeof(chunk) - stream.avail_out;
        if (produced > 0) {
            [output appendBytes:chunk length:produced];
        }
    }
    inflateEnd(&stream);
    return status == Z_STREAM_END ? output : nil;
}

void RemoteCallRun(void (^phase)(DemoPhase))
{
    void (^report)(DemoPhase) = [phase copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RunRemoteCallFlow(report);
    });
}
