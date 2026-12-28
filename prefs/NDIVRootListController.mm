//
//  NDIVRootListController.mm
//  NDIVCam preferences
//
//  Settings → NDIVCam: the single place where the virtual camera is switched on,
//  the NDI stream is discovered/selected and the live status is inspected.
//  Same layout pattern as Crane (PreferenceLoader entry + PreferenceBundle).
//

#import "NDIVRootListController.h"

#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#import <UIKit/UIKit.h>

#import "NDIVService.h"
#import "NDIVCam.h"
#import "NDIVStreamStatusCell.h"

// Specifier keys (literals — Preferences.framework has no stable constants for these).
static NSString *const kKeyName = @"name";
static NSString *const kKeyDefaults = @"defaults";
static NSString *const kKeyDefault = @"default";
static NSString *const kKeyFooter = @"footerText";
static NSString *const kKeyButtonAction = @"action";
static NSString *const kKeyCellClass = @"cellClass";
static NSString *const kKeyEnabled = @"enabled";
static NSString *const kKeyDomain = @"domain";

static NSString *const kActionEnabled = @"virtualCamera";
static NSString *const kActionMirror = @"mirrorStream";
static NSString *const kActionExtraIPs = @"extraIPs";
static NSString *const kActionStatus = @"streamStatus";
static NSString *const kActionPreview = @"streamPreview";
static NSString *const kActionSearch = @"searchNetwork";
static NSString *const kActionSource = @"selectedStream";
static NSString *const kActionSourcesGroup = @"foundStreamsGroup";

@interface NDIVRootListController ()
@property (nonatomic, assign) BOOL searching;
@property (nonatomic, assign) NSTimeInterval searchStartedAt;
@property (nonatomic, copy) NSString *hint;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) NSTimer *refreshTimer;
@end

@implementation NDIVRootListController

#pragma mark - Specifiers

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specifiers = [NSMutableArray array];
        NSString *domain = @"com.ndivcam.tweak";

        PSSpecifier *switchGroup = [PSSpecifier groupSpecifierWithName:@""];
        [switchGroup setProperty:@YES forKey:kKeyEnabled];
        [specifiers addObject:switchGroup];

        PSSpecifier *enabled = [PSSpecifier
            preferenceSpecifierNamed:@"Virtual Camera"
                              target:self
                                 set:@selector(setPreferenceValue:specifier:)
                                 get:@selector(readPreferenceValue:)
                              detail:Nil
                                cell:PSSwitchCell
                                edit:Nil];
        [enabled setProperty:kActionEnabled forKey:kKeyName];
        [enabled setProperty:domain forKey:kKeyDomain];
        [enabled setProperty:@NO forKey:kKeyDefault];
        [specifiers addObject:enabled];

        PSSpecifier *mirror = [PSSpecifier
            preferenceSpecifierNamed:@"Mirror Stream"
                              target:self
                                 set:@selector(setPreferenceValue:specifier:)
                                 get:@selector(readPreferenceValue:)
                              detail:Nil
                                cell:PSSwitchCell
                                edit:Nil];
        [mirror setProperty:kActionMirror forKey:kKeyName];
        [mirror setProperty:domain forKey:kKeyDomain];
        [mirror setProperty:@NO forKey:kKeyDefault];
        [specifiers addObject:mirror];

        // Manual discovery: a Personal Hotspot (and most routers with client isolation)
        // drops the mDNS traffic NDI uses to advertise sources, so the sender has to be
        // named by IP. Comma separated list, e.g. "192.168.1.42" or "10.0.0.5,10.0.0.6".
        PSSpecifier *extraIPs = [PSSpecifier
            preferenceSpecifierNamed:@"Sender IP (manual)"
                              target:self
                                 set:@selector(setPreferenceValue:specifier:)
                                 get:@selector(readPreferenceValue:)
                              detail:Nil
                                cell:PSEditTextCell
                                edit:Nil];
        [extraIPs setProperty:kActionExtraIPs forKey:kKeyName];
        [extraIPs setProperty:@"" forKey:kKeyDefault];
        [extraIPs setProperty:@"192.168.1.10" forKey:@"placeholder"];
        [extraIPs setProperty:@(UIKeyboardTypeNumbersAndPunctuation) forKey:@"keyboardType"];
        [specifiers addObject:extraIPs];

        PSSpecifier *search = [PSSpecifier
            preferenceSpecifierNamed:@"Search Network"
                              target:self
                                 set:nil
                                 get:nil
                              detail:Nil
                                cell:PSButtonCell
                                edit:Nil];
        [search setProperty:kActionSearch forKey:kKeyName];
        [search setProperty:NSStringFromSelector(@selector(startSearch)) forKey:kKeyButtonAction];
        [specifiers addObject:search];

        PSSpecifier *sourcesGroup = [PSSpecifier groupSpecifierWithName:@""];
        [sourcesGroup setProperty:self.hint ?: @"No stream selected — tap Search Network"
                          forKey:kKeyFooter];
        [specifiers addObject:sourcesGroup];

        PSSpecifier *source = [PSSpecifier
            preferenceSpecifierNamed:[[NDIVService shared] selectedSourceName].length
                                     ? [[NDIVService shared] selectedSourceName]
                                     : @"No stream selected"
                              target:self
                                 set:nil
                                 get:nil
                              detail:Nil
                                cell:PSButtonCell
                                edit:Nil];
        [source setProperty:kActionSource forKey:kKeyName];
        [source setProperty:NSStringFromSelector(@selector(reloadStreams)) forKey:kKeyButtonAction];
        [specifiers addObject:source];

        PSSpecifier *statusGroup = [PSSpecifier groupSpecifierWithName:@"Stream status"];
        [specifiers addObject:statusGroup];

        // cellClass must be a Class object (PSListController calls
        // [(Class)value isSubclassOfClass:PSTableCell]; a string value crashes with
        // "-[__NSCFString isSubclassOfClass:]: unrecognized selector" and an empty
        // class crashes as well when the cell is reused).
        PSSpecifier *preview = [PSSpecifier preferenceSpecifierNamed:@""
                                                              target:self
                                                                 set:nil
                                                                 get:nil
                                                              detail:nil
                                                                cell:PSStaticTextCell
                                                                edit:nil];
        [preview setProperty:[NDIVStreamStatusCell class] forKey:kKeyCellClass];
        [specifiers addObject:preview];

        _specifiers = specifiers;
    }
    return _specifiers;
}

- (PSSpecifier *)specifierForAction:(NSString *)action {
    for (PSSpecifier *specifier in self.specifiers) {
        if ([[specifier propertyForKey:kKeyName] isEqual:action]) {
            return specifier;
        }
    }
    return nil;
}

#pragma mark - Preferences read/write

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *action = [specifier propertyForKey:kKeyName];
    if ([action isEqualToString:kActionEnabled]) {
        return @([[NDIVService shared] enabled]);
    }
    if ([action isEqualToString:kActionMirror]) {
        return @([[NDIVService shared] mirror]);
    }
    if ([action isEqualToString:kActionExtraIPs]) {
        return [[NDIVService shared] extraIPs] ?: @"";
    }
    return nil;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *action = [specifier propertyForKey:kKeyName];
    if ([action isEqualToString:kActionEnabled]) {
        [[NDIVService shared] setEnabled:[value boolValue]];
        if ([[NDIVService shared] selectedSourceName].length == 0) {
            self.hint = @"Pick an NDI stream first (Search Network), otherwise a “no signal” frame is shown";
        } else {
            self.hint = nil;
        }
        [self reloadSpecifiers];
        return;
    }
    if ([action isEqualToString:kActionMirror]) {
        [[NDIVService shared] setMirror:[value boolValue]];
        return;
    }
    if ([action isEqualToString:kActionExtraIPs]) {
        [[NDIVService shared] setExtraIPs:[value isKindOfClass:[NSString class]] ? value : @""];
        return;
    }
}

#pragma mark - Actions

- (void)reloadStreams {
    [self startSearch];
}

- (void)startSearch {
    if (self.searching) {
        return;
    }
    self.searching = YES;
    self.searchStartedAt = CACurrentMediaTime();
    self.hint = @"Looking for NDI sources on the local network…";
    [self.spinner startAnimating];
    [[NDIVService shared] startSearch];
    [self reloadSpecifiers];
}

- (void)presentSources:(NSArray<NSDictionary *> *)sources {
    self.searching = NO;
    [self.spinner stopAnimating];

    if (sources.count == 0) {
        self.hint = @"No sources found. Check Wi-Fi / NDI sender. Sources only appear after the sender has been running for a few seconds.";
        [self reloadSpecifiers];
        return;
    }

    self.hint = [NSString stringWithFormat:@"Found %lu source(s)", (unsigned long)sources.count];
    [self reloadSpecifiers];

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"NDI streams"
                         message:@"Pick the stream to feed the camera"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak NDIVRootListController *weakSelf = self;
    for (NSDictionary *source in sources) {
        NSString *name = source[@"name"] ?: @"";
        NSString *url = source[@"url"] ?: @"";
        if (name.length == 0) {
            continue;
        }
        [alert addAction:[UIAlertAction actionWithTitle:name
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [[NDIVService shared] selectSourceWithName:name url:url];
            [[NDIVService shared] setEnabled:YES];
            weakSelf.hint = nil;
            [weakSelf reloadSpecifiers];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];

    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = self.view;
        alert.popoverPresentationController.sourceRect =
            CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    }
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"NDIVCam";

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:self.spinner];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[NDIVService shared] start];
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                        target:self
                                                      selector:@selector(refreshStatus)
                                                      userInfo:nil
                                                       repeats:YES];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)refreshStatus {
    [self reloadSpecifierID:kActionSource animated:NO];

    if (!self.searching) {
        return;
    }
    NSArray<NSDictionary *> *results = [[NDIVService shared] pollSearchResults];
    if (results) {
        [self presentSources:results];
        return;
    }
    // The daemon spends up to 5 s inside the NDI finder, so give the UI a little more
    // headroom before declaring the daemon unresponsive.
    if (CACurrentMediaTime() - self.searchStartedAt > 12.0) {
        self.searching = NO;
        [self.spinner stopAnimating];
        self.hint = @"Receiver daemon did not answer (is ndivcamrecv running?)";
        [self reloadSpecifiers];
    }
}

@end
