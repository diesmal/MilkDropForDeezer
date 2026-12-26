// Native host for Butterchurn on Apple TV, where apps have no web view.
#import <UIKit/UIKit.h>

@interface DZRenderView : UIView
@property (nonatomic, copy) void (^onLog)(NSString *message);
// Fills 1024 left and 1024 right unsigned samples. Called on the render thread.
@property (nonatomic, copy) void (^onSamples)(uint8_t samples[2048]);
- (instancetype)initWithFrame:(CGRect)frame bundle:(NSBundle *)bundle size:(CGSize)pixels;
- (void)start;
- (void)stop;                                 // ends the render thread and frees the GPU
- (void)evaluate:(NSString *)script;          // runs on the render thread
- (void)saveFrameTo:(NSString *)path;         // PNG of the next frame, for debugging
@end
