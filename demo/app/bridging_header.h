#import <Foundation/Foundation.h>

// UI phases reported to SwiftUI. Keep in sync with content_view.swift.
typedef NS_ENUM(NSInteger, DemoPhase) {
    DemoPhaseIdle = 0,
    DemoPhaseKASLR = 1,
    DemoPhaseExploit = 2,
    DemoPhaseFind = 3,
    DemoPhaseRemoteCall = 4,   // remotecall'ing... (1/3)
    DemoPhaseDone = 5,
    DemoPhaseFailed = 6,
    DemoPhaseRemoteCall2 = 7,  // remotecall'ing... (2/3)
    DemoPhaseRemoteCall3 = 8,  // remotecall'ing... (3/3)
    DemoPhaseFindBridge = 9,   // preparing kernel bridge
    DemoPhaseFindAttach = 10,  // attaching to SpringBoard trap
    DemoPhaseFindVerify = 11,  // verifying SpringBoard access
    DemoPhaseFindSession = 12, // opening fast transfer session
};

/// Runs KASLR + the kernel exploit (via the KRW engine) and then the RemoteCall
/// overlay demo.  Executes on a background queue; the block is called on that
/// queue and must hop to the main queue itself.
void RemoteCallRun(void (^phase)(DemoPhase phase));

/// Runs Terminus and installs the selected local video as a Drift wallpaper
/// through SpringBoard RemoteCall.
void RemoteCallRunVideo(NSString *videoPath, void (^phase)(DemoPhase phase));

/// Runs Terminus and installs the selected local video plus an optional HTML
/// widget overlay (empty/nil widgetPath skips the widget) in one RemoteCall run.
void RemoteCallRunBackdrop(NSString *videoPath, NSString *widgetPath,
                           void (^phase)(DemoPhase phase));

/// Runs Terminus with full Home Screen setup options: local video, optional
/// native CoreAnimation widget archive (.caar), dock pill hide toggle,
/// widget z-order, and native 2x2 mini-dock layout toggle.
void RemoteCallRunSetup(NSString *videoPath, NSString *widgetArchivePath,
                        BOOL hideDockPill, BOOL widgetsAboveIcons,
                        BOOL miniDock2x2,
                        void (^phase)(DemoPhase phase));

/// Decompresses a gzip-formatted NSData payload (used by the Frame catalogue API).
NSData *DriftGunzipData(NSData *data);
