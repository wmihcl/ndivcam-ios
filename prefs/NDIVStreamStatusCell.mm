//
//  NDIVStreamStatusCell.mm
//  NDIVCam preferences
//

#import "NDIVStreamStatusCell.h"

#import <Preferences/PSSpecifier.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#import "NDIVService.h"

@implementation NDIVStreamStatusCell {
    UILabel *_statusLabel;
    UIImageView *_previewView;
    NSTimer *_refreshTimer;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.backgroundColor = [UIColor clearColor];

        _statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _statusLabel.numberOfLines = 0;
        _statusLabel.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
        _statusLabel.textColor = [UIColor secondaryLabelColor];
        _statusLabel.text = @"reading status…";
        [self.contentView addSubview:_statusLabel];

        _previewView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _previewView.translatesAutoresizingMaskIntoConstraints = NO;
        _previewView.contentMode = UIViewContentModeScaleAspectFit;
        _previewView.backgroundColor = [UIColor blackColor];
        _previewView.layer.cornerRadius = 8.0;
        _previewView.layer.masksToBounds = YES;
        [self.contentView addSubview:_previewView];

        [NSLayoutConstraint activateConstraints:@[
            [_statusLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:8.0],
            [_statusLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
            [_statusLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],

            [_previewView.topAnchor constraintEqualToAnchor:_statusLabel.bottomAnchor constant:8.0],
            [_previewView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
            [_previewView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
            [_previewView.heightAnchor constraintEqualToConstant:160.0],
            [_previewView.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-8.0],
        ]];
    }
    return self;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) {
        [_refreshTimer invalidate];
        _refreshTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                        target:self
                                                      selector:@selector(refresh)
                                                      userInfo:nil
                                                       repeats:YES];
        [self refresh];
    } else {
        [_refreshTimer invalidate];
        _refreshTimer = nil;
    }
}

- (void)refresh {
    NDIVService *service = [NDIVService shared];
    _statusLabel.text = [service statusText];
    UIImage *image = [service previewImage];
    _previewView.image = image;
    _previewView.hidden = (image == nil);
}

- (void)dealloc {
    [_refreshTimer invalidate];
}

@end
