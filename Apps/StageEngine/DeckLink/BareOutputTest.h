// `StageEngine --bare-outputs`: a DeckLink output test with no compositor, no video and no render loop.
//
// Each output pre-creates 24 frames with IDeckLinkOutput::CreateVideoFrame, fills them once with a
// moving test pattern and schedules them cyclically, so the only things running are the card, the driver
// and the scheduling pattern under test. It shares nothing with DeckLinkOutputBridge, DeckLinkOutputSink
// or the runners. Used to tell "our pipeline" apart from "the card/driver" for the per-card output limit.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BareOutputOptions : NSObject
/// DeckLink device indexes (see --list-decklink). Output 1 is the first index.
@property (nonatomic, copy) NSArray<NSNumber *> *indexes;
/// "2vuy" (8-bit 4:2:2) or "v210" (10-bit 4:2:2).
@property (nonatomic, copy) NSString *format;
/// "5994", "2997" or "30" (1080p59.94, 1080p29.97, 1080p30).
@property (nonatomic, copy) NSString *rate;
/// NO: every output schedules its next frame from its own completion callback (the SDK sample pattern).
/// YES: one thread paced by output 1's queue submits one frame to every output per tick (the engine's shape).
@property (nonatomic) BOOL leaderDrive;
@property (nonatomic) NSInteger depth;
@property (nonatomic) double seconds;
@property (nonatomic) double warmup;
@property (nonatomic) double reportEvery;
@end

@interface BareOutputTest : NSObject
/// Run the whole test and print the report. Returns the process exit status: 0 after a PASS, a FAIL or a
/// SKIP (unsupported mode/format), 1 on an error (no such device, enable failed, ...).
+ (int)runWithOptions:(BareOutputOptions *)options;
@end

NS_ASSUME_NONNULL_END
